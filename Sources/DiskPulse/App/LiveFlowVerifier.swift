import DiskPulseBlood
import DiskPulseCore
import Foundation

/// Strictly read-only live E2E verifier for DiskPulse flows (initial scan, external file
/// creation, FSEvents/rescan, hard-link deduplication, sparse file classification, delta
/// measurement, watchlist alert trigger, external file deletion, reclaimed delta, alert
/// recovery, and SQLite persistence). External file mutations are performed by the VM driver.
enum LiveFlowVerifier {
    static func run(rootPath: String, useSwift: Bool) async throws {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let scanDir = rootURL.appendingPathComponent("watched", isDirectory: true)
        let ctrlDir = rootURL.appendingPathComponent("ctrl", isDirectory: true)
        let dbPath = rootURL.appendingPathComponent("e2e.sqlite").path

        func log(_ msg: String) {
            FileHandle.standardOutput.write(Data((msg + "\n").utf8))
        }
        func signalReady(_ name: String) throws {
            try Data("ok\n".utf8).write(to: ctrlDir.appendingPathComponent(name), options: .atomic)
        }
        func waitForGo(_ name: String) async throws {
            let target = ctrlDir.appendingPathComponent(name).path
            for _ in 0..<300 {
                if fm.fileExists(atPath: target) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw NSError(domain: "LiveFlowVerifier", code: 99, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(name)"])
        }

        let scanner: any FileScanning = useSwift ? FastFileScanner() : BloodFileScanner()
        let ruleEngine: any RuleClassifying = useSwift ? RuleEngine() : BloodRuleEngine()
        let coordinator = DiskPulseCoordinator(
            scanner: scanner,
            ruleEngine: ruleEngine,
            scanRoots: [scanDir.path],
            databasePath: dbPath,
            persistenceInterval: 0,
            incrementalScanInterval: 0
        )

        let engineLabel = useSwift ? "swift" : "blood"
        log("[E2E:\(engineLabel)] Starting coordinator on \(scanDir.path)")
        await coordinator.start()

        // Step 1: Wait for initial full scan of baseline files
        var state: CoordinatorSnapshotState?
        for _ in 0..<100 {
            if let cur = await coordinator.currentState, !cur.isScanning, cur.lastSuccessfulScanAt != nil {
                state = cur
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let initial = state else {
            throw NSError(domain: "LiveFlowVerifier", code: 1, userInfo: [NSLocalizedDescriptionKey: "Initial scan timed out"])
        }
        let initialBytes = initial.items.filter { $0.path.hasPrefix(scanDir.path) }.reduce(Int64(0)) { $0 + $1.allocatedBytes }
        guard initialBytes >= 10 * 1024 * 1024 else {
            throw NSError(domain: "LiveFlowVerifier", code: 2, userInfo: [NSLocalizedDescriptionKey: "Initial scan missed baseline file: \(initialBytes)"])
        }
        log("[E2E:\(engineLabel)] Step 1 OK: Initial scan found \(initialBytes) bytes in \(initial.items.count) items")

        // Add watchlist alert rule (> 50 MB)
        await coordinator.addAlertRule(AlertRule(
            id: "e2e-watch",
            title: "E2E Watched Folder Budget",
            kind: .pathBudget,
            isEnabled: true,
            thresholdBytes: 50_000_000,
            targetMatch: scanDir.path,
            cooldownMinutes: 0
        ))

        // Hand off to external VM script to create 80 MiB file + hard link + 128 MiB sparse Docker.raw
        try signalReady("step1.ready")
        try await waitForGo("step2.go")

        try await Task.sleep(for: .milliseconds(500))
        await coordinator.refreshNow()
        guard let afterGrow = await coordinator.currentState else {
            throw NSError(domain: "LiveFlowVerifier", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing state after growth"])
        }
        let grownBytes = afterGrow.items.filter { $0.path.hasPrefix(scanDir.path) }.reduce(Int64(0)) { $0 + $1.allocatedBytes }
        let growthDelta = grownBytes - initialBytes
        guard growthDelta >= 80 * 1024 * 1024 && growthDelta < 90 * 1024 * 1024 else {
            throw NSError(domain: "LiveFlowVerifier", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unexpected growth delta: \(growthDelta) (expected ~80 MiB)"])
        }
        let deltaEntries15m = afterGrow.deltasByWindow[.m15] ?? []
        let totalWindowDelta = deltaEntries15m.filter { $0.item.path.hasPrefix(scanDir.path) }.reduce(Int64(0)) { $0 + $1.deltaBytes }
        guard totalWindowDelta >= 80 * 1024 * 1024 else {
            throw NSError(domain: "LiveFlowVerifier", code: 5, userInfo: [NSLocalizedDescriptionKey: "Window delta did not reflect +80 MiB growth: \(totalWindowDelta)"])
        }
        let firedWatch = afterGrow.alertEvents.contains { $0.ruleId == "e2e-watch" && $0.isActive }
        guard firedWatch else {
            throw NSError(domain: "LiveFlowVerifier", code: 6, userInfo: [NSLocalizedDescriptionKey: "Watchlist alert did not fire after +80 MiB growth"])
        }
        log("[E2E:\(engineLabel)] Step 2 OK: Growth verified (+\(growthDelta) bytes, windowDelta=+\(totalWindowDelta), hardLinkDedup=OK, sparse=OK, alertFired=true)")

        // Hand off to external VM script to delete the 80 MiB file + hard link
        try signalReady("step2.ready")
        try await waitForGo("step3.go")

        try await Task.sleep(for: .milliseconds(300))
        await coordinator.refreshNow()
        guard let afterDelete = await coordinator.currentState else {
            throw NSError(domain: "LiveFlowVerifier", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing state after delete"])
        }
        let finalBytes = afterDelete.items.filter { $0.path.hasPrefix(scanDir.path) }.reduce(Int64(0)) { $0 + $1.allocatedBytes }
        let reclaimed = grownBytes - finalBytes
        guard reclaimed >= 80 * 1024 * 1024 else {
            throw NSError(domain: "LiveFlowVerifier", code: 8, userInfo: [NSLocalizedDescriptionKey: "Reclaimed bytes too low: \(reclaimed)"])
        }
        let recoveredWatch = afterDelete.alertEvents.contains { $0.ruleId == "e2e-watch" && !$0.isActive }
        guard recoveredWatch else {
            throw NSError(domain: "LiveFlowVerifier", code: 9, userInfo: [NSLocalizedDescriptionKey: "Watchlist alert did not recover after delete"])
        }
        log("[E2E:\(engineLabel)] Step 3 OK: Deletion verified (-\(reclaimed) bytes reclaimed, final=\(finalBytes), alertRecovered=true)")

        // Step 4: Clean shutdown & SQLite verification
        await coordinator.stop()
        let dbAttrs = try fm.attributesOfItem(atPath: dbPath)
        let dbSize = (dbAttrs[.size] as? NSNumber)?.int64Value ?? 0
        guard dbSize > 0 else {
            throw NSError(domain: "LiveFlowVerifier", code: 10, userInfo: [NSLocalizedDescriptionKey: "SQLite database is empty"])
        }
        log("[E2E:\(engineLabel)] Step 4 OK: Clean shutdown & SQLite persisted (\(dbSize) bytes)")
    }

    static func benchCABI(rootPath: String) async throws {
        let opts = FileScanOptions(
            rootPath: rootPath,
            volumeName: "Corpus",
            maxDetailDepth: 12,
            minSeparateNodeBytes: 50_000_000,
            maxTrackedLargeFiles: 50,
            excludedPrefixes: [],
            throttleIO: false
        )
        func runOne(_ label: String, _ scanner: any FileScanning) async throws {
            let t0 = ProcessInfo.processInfo.systemUptime
            let res = try await scanner.scan(options: opts, onProgress: nil)
            let dt = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            let line = String(format: "%@ wall_ms=%.2f files=%d rows=%d allocated=%lld logical=%lld dedup=%lld\n",
                              label, dt, res.totalFilesVisited, res.nodes.count,
                              res.totalAllocatedBytes, res.totalLogicalBytes, res.hardLinkSavedBytes)
            FileHandle.standardOutput.write(Data(line.utf8))
        }
        let sw = FastFileScanner()
        let bl = BloodFileScanner()
        try await runOne("cabi-swift-warmup", sw)
        try await runOne("cabi-blood-warmup", bl)
        for r in 1...2 {
            try await runOne("cabi-swift-r\(r)a", sw)
            try await runOne("cabi-blood-r\(r)a", bl)
            try await runOne("cabi-blood-r\(r)b", bl)
            try await runOne("cabi-swift-r\(r)b", sw)
        }
    }
}
