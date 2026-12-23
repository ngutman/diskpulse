import DiskPulseCore
import Foundation

/// Strictly read-only live E2E verifier for Blood-powered DiskPulse flows.
enum LiveFlowVerifier {
    static func run(rootPath: String) async throws {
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

        let coordinator = DiskPulseCoordinator(
            scanRoots: [scanDir.path],
            databasePath: dbPath,
            persistenceInterval: 0,
            incrementalScanInterval: 0
        )

        log("[E2E:blood] Starting coordinator on \(scanDir.path)")
        await coordinator.start()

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
        log("[E2E:blood] Step 1 OK: Initial scan found \(initialBytes) bytes in \(initial.items.count) items")

        await coordinator.addAlertRule(AlertRule(
            id: "e2e-watch",
            title: "E2E Watched Folder Budget",
            kind: .pathBudget,
            isEnabled: true,
            thresholdBytes: 50_000_000,
            targetMatch: scanDir.path,
            cooldownMinutes: 0
        ))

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
            throw NSError(domain: "LiveFlowVerifier", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unexpected growth delta: \(growthDelta)"])
        }
        let firedWatch = afterGrow.alertEvents.contains { $0.ruleId == "e2e-watch" && $0.isActive }
        guard firedWatch else {
            throw NSError(domain: "LiveFlowVerifier", code: 6, userInfo: [NSLocalizedDescriptionKey: "Watchlist alert did not fire"])
        }
        log("[E2E:blood] Step 2 OK: Growth verified (+\(growthDelta) bytes, hardLinkDedup=OK, sparse=OK, alertFired=true)")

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
            throw NSError(domain: "LiveFlowVerifier", code: 9, userInfo: [NSLocalizedDescriptionKey: "Watchlist alert did not recover"])
        }
        log("[E2E:blood] Step 3 OK: Deletion verified (-\(reclaimed) bytes reclaimed, alertRecovered=true)")

        await coordinator.stop()
        let dbAttrs = try fm.attributesOfItem(atPath: dbPath)
        let dbSize = (dbAttrs[.size] as? NSNumber)?.int64Value ?? 0
        guard dbSize > 0 else {
            throw NSError(domain: "LiveFlowVerifier", code: 10, userInfo: [NSLocalizedDescriptionKey: "SQLite database is empty"])
        }
        log("[E2E:blood] Step 4 OK: Clean shutdown & SQLite persisted (\(dbSize) bytes)")
    }
}
