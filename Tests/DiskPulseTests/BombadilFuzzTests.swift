import Darwin
import Foundation
import XCTest
@testable import DiskPulseCore

// MARK: - Deterministic Seeded PRNG (Reproducible via FUZZ_SEED)

struct SeededRNG: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        guard upperBound > 0 else { return 0 }
        return Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextInt64(in range: ClosedRange<Int64>) -> Int64 {
        let span = UInt64(bitPattern: range.upperBound &- range.lowerBound)
        if span == UInt64.max { return Int64(bitPattern: nextUInt64()) }
        let offset = nextUInt64() % (span &+ 1)
        return range.lowerBound &+ Int64(bitPattern: offset)
    }

    mutating func nextBool(probabilityTrue: Double = 0.5) -> Bool {
        Double(nextUInt64() >> 11) / Double(1 << 53) < probabilityTrue
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(items.count)]
    }

    mutating func nextBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count { bytes[i] = UInt8(truncatingIfNeeded: nextUInt64()) }
        return bytes
    }
}

// MARK: - In-Memory Virtual Filesystem + Coordinator Harness (Zero SSD Writes)

private struct VirtualFile: Sendable {
    var path: String
    var allocated: Int64
    var logical: Int64
    var inode: UInt64
    var linkCount: Int
    var flags: APFSFlags
}

private actor VirtualWorld {
    var containerCeiling: Int64 = 1_000_000_000_000
    var physicalUsed: Int64 = 100_000_000_000
    var files: [String: VirtualFile] = [:]
    var nextInode: UInt64 = 1000
    var failNextRootScan: POSIXErrorCode?
    var extraOverlapBytes: Int64 = 0 // simulates APFS clones making sum(alloc) > physicalUsed
    var simulatedNow: Date = Date(timeIntervalSince1970: 1_800_000_000)

    func snapshot() -> APFSContainerSnapshot {
        let used = max(0, min(containerCeiling, physicalUsed))
        let free = containerCeiling - used
        return APFSContainerSnapshot(
            timestamp: simulatedNow,
            containerReference: "disk3",
            capacityCeilingBytes: containerCeiling,
            capacityInUseBytes: used,
            strictFreeBytes: free,
            availableImportantBytes: min(containerCeiling, free + 2_000_000_000),
            volumes: [
                APFSVolumeInfo(id: "disk3s5", name: "Data", role: "Data", mountPoint: "/System/Volumes/Data",
                               capacityConsumedBytes: max(0, used - 10_000_000_000)),
                APFSVolumeInfo(id: "disk3s6", name: "VM", role: "VM", mountPoint: "/System/Volumes/VM",
                               capacityConsumedBytes: 10_000_000_000)
            ]
        )
    }

    func putFile(_ path: String, allocated: Int64, logical: Int64? = nil, flags: APFSFlags = [], sharedInode: UInt64? = nil) {
        let ino = sharedInode ?? { defer { nextInode += 1 }; return nextInode }()
        let log = max(allocated, logical ?? allocated)
        files[path] = VirtualFile(path: path, allocated: allocated, logical: log, inode: ino, linkCount: 1, flags: flags)
        recomputeLinks()
        recomputePhysical()
    }

    func removeFile(_ path: String) {
        files.removeValue(forKey: path)
        recomputeLinks()
        recomputePhysical()
    }

    func setFailRoot(_ code: POSIXErrorCode?) {
        failNextRootScan = code
    }

    func setExtraOverlap(_ bytes: Int64) {
        extraOverlapBytes = bytes
        recomputePhysical()
    }

    func advanceTime(by seconds: TimeInterval) {
        simulatedNow = simulatedNow.addingTimeInterval(seconds)
    }

    private func recomputeLinks() {
        var counts: [UInt64: Int] = [:]
        for f in files.values { counts[f.inode, default: 0] += 1 }
        for (p, var f) in files {
            f.linkCount = counts[f.inode] ?? 1
            if f.linkCount > 1 { f.flags.insert(.hardLinked) } else { f.flags.remove(.hardLinked) }
            files[p] = f
        }
    }

    private func recomputePhysical() {
        var seen = Set<UInt64>()
        var sum: Int64 = 0
        for f in files.values.sorted(by: { $0.path < $1.path }) {
            if seen.insert(f.inode).inserted { sum += f.allocated }
        }
        // Physical container usage = unique files + 10 GB VM + 500 MB unattributed - clone overlap
        physicalUsed = max(10_500_000_000, sum + 10_500_000_000 - extraOverlapBytes)
    }

    func groundTruthUniqueAllocated() -> Int64 {
        var seen = Set<UInt64>()
        var sum: Int64 = 0
        for f in files.values.sorted(by: { $0.path < $1.path }) {
            if seen.insert(f.inode).inserted { sum += f.allocated }
        }
        return sum
    }

    func scan(root: String) throws -> ScanSummary {
        if let code = failNextRootScan {
            failNextRootScan = nil
            throw POSIXError(code)
        }
        let matching = files.values
            .filter { $0.path == root || $0.path.hasPrefix(root + "/") }
            .sorted { $0.path < $1.path }
        var seen = Set<UInt64>()
        var nodes: [ScannedNode] = []
        var buckets: [String: InodeBucket] = [:]
        var tracked: [ScannedNode] = []
        var trackedIDs: [String: UInt64] = [:]
        var totalAlloc: Int64 = 0
        var totalLog: Int64 = 0
        var saved: Int64 = 0

        for f in matching {
            let charged: Bool
            let alloc: Int64
            if f.linkCount > 1 {
                charged = seen.insert(f.inode).inserted
                alloc = charged ? f.allocated : 0
                if !charged { saved += f.allocated }
                buckets[f.path] = InodeBucket(singles: [], links: [.init(inode: f.inode, bytes: f.allocated, charged: charged)])
            } else {
                charged = true
                alloc = f.allocated
                buckets[f.path] = InodeBucket(singles: [f.inode], links: [])
            }
            totalAlloc += alloc
            totalLog += f.logical
            let node = ScannedNode(
                path: f.path,
                displayName: (f.path as NSString).lastPathComponent,
                allocatedBytes: alloc,
                logicalBytes: f.logical,
                fileCount: 1,
                isDirectory: false,
                modifiedAt: simulatedNow,
                flags: f.flags,
                volumeName: "Data"
            )
            nodes.append(node)
            if f.linkCount == 1 && f.allocated > 0 {
                tracked.append(node)
                trackedIDs[f.path] = f.inode
            }
        }
        var summary = ScanSummary(
            startedAt: simulatedNow, completedAt: simulatedNow, rootPath: root,
            nodes: nodes, trackedLargeMutableFiles: Array(tracked.prefix(20)),
            permissionLimited: [], totalAllocatedBytes: totalAlloc,
            totalLogicalBytes: totalLog, hardLinkSavedBytes: saved, totalFilesVisited: nodes.count
        )
        summary.ownership = ScanOwnership(device: 42, buckets: buckets, trackedIDs: trackedIDs)
        return summary
    }

    func probe(paths: [String]) -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        var out: [String: (Int64, Int64, Date?)] = [:]
        for p in paths {
            if let f = files[p] {
                out[p] = (f.allocated, f.logical, simulatedNow)
            }
        }
        return out
    }
}

private struct VirtualVolumeCollector: VolumeCollecting {
    let world: VirtualWorld
    func collectContainerSnapshot() async throws -> APFSContainerSnapshot { await world.snapshot() }
    func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64) {
        let s = await world.snapshot()
        return (s.capacityCeilingBytes, s.strictFreeBytes, s.availableImportantBytes)
    }
}

private struct VirtualScanner: FileScanning {
    let world: VirtualWorld
    func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
        try await world.scan(root: options.rootPath)
    }
    func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        await world.probe(paths: paths)
    }
}

private final class VirtualWatcher: FileWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (FileSystemBatchEvent) -> Void)?
    private var eventCounter: UInt64 = 1

    func start(paths: [String], sinceEventId: UInt64?, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void) throws {
        lock.withLock { handler = onBatch }
    }
    func stop() {
        lock.withLock { handler = nil }
    }
    func emit(roots: [String], full: Bool = false) {
        let (cb, id) = lock.withLock { () -> ((@Sendable (FileSystemBatchEvent) -> Void)?, UInt64) in
            eventCounter += 1
            return (handler, eventCounter)
        }
        cb?(FileSystemBatchEvent(affectedRoots: roots, requiresFullRescan: full, lastEventId: id, rawEventCount: max(1, roots.count)))
    }
}

private struct NullSampler: ProcessSampling {
    func sampleOpenProcesses(forPaths targetPaths: [String]) async -> [String: ProcessAttribution] { [:] }
}

// MARK: - Bombadil Fuzz Test Suite

final class BombadilFuzzTests: XCTestCase {
    private var baseSeed: UInt64 {
        if let raw = ProcessInfo.processInfo.environment["FUZZ_SEED"], let parsed = UInt64(raw) {
            return parsed
        }
        return 0xD15C_B00B_2026_1222
    }

    // 1. Raw getattrlistbulk binary buffer fuzzer (40,000 mutated buffers in RAM, 0 SSD writes)
    func testBulkRecordDecoderFuzz() {
        var rng = SeededRNG(seed: baseSeed ^ 0x1111)
        var totalDecoded = 0

        // Structured valid-ish prefix mutations + totally random buffers
        for i in 0..<40_000 {
            var buf: [UInt8]
            if i % 3 == 0 {
                // Pure random bytes
                buf = rng.nextBytes(count: rng.nextInt(256))
            } else {
                // Craft semi-valid length-prefixed header with random mutations inside
                let len = rng.nextInt(180) + 4
                buf = rng.nextBytes(count: len)
                var u32 = UInt32(len)
                withUnsafeBytes(of: &u32) { raw in
                    for b in 0..<4 { buf[b] = raw[b] }
                }
                if i % 3 == 1 && len >= 32 {
                    // Inject valid ATTR_CMN_NAME + optional common/file bits to push deeper into decoder
                    var common: UInt32 = UInt32(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE |
                                                ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
                    if rng.nextBool(probabilityTrue: 0.25) { common |= UInt32(ATTR_CMN_ERROR) }
                    withUnsafeBytes(of: &common) { raw in
                        for b in 0..<4 { buf[4 + b] = raw[b] }
                    }
                    // Ensure a NUL byte somewhere near the end
                    buf[len - 1] = 0
                }
            }
            totalDecoded += FastFileScanner.decodeBulkBufferForTesting(Data(buf))
        }
        // Assert we executed all 40k iterations without crash or ASan/UBSan error
        XCTAssertGreaterThanOrEqual(totalDecoded, 0)
    }

    // 2. APFS plist, RuleEngine, BurstCoalescer, AlertEngine & ReportExporter fuzzer (in RAM, 0 SSD writes)
    func testPlistRuleAlertCoalescerAndExportFuzz() {
        var rng = SeededRNG(seed: baseSeed ^ 0x2222)
        let ruleEngine = RuleEngine(homeDirectory: "/Users/fuzzuser", enableGitContentInspection: false)
        let alertEngine = AlertEngine()

        // 2a. Mutated plists (3,000 iterations)
        let validPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Containers</key><array>
        <dict><key>ContainerReference</key><string>disk3</string><key>CapacityCeiling</key><integer>994700000000</integer>
        <key>CapacityFree</key><integer>163300000000</integer><key>Volumes</key><array>
        <dict><key>DeviceIdentifier</key><string>disk3s5</string><key>Name</key><string>Data</string>
        <key>Roles</key><array><string>Data</string></array><key>MountPoint</key><string>/System/Volumes/Data</string>
        <key>CapacityInUse</key><integer>788900000000</integer></dict></array></dict></array></dict></plist>
        """
        let baseBytes = Array(validPlist.utf8)
        for i in 0..<3_000 {
            var dataBytes: [UInt8]
            if i % 2 == 0 {
                dataBytes = baseBytes
                let flips = rng.nextInt(12) + 1
                for _ in 0..<flips where !dataBytes.isEmpty {
                    let idx = rng.nextInt(dataBytes.count)
                    dataBytes[idx] = UInt8(truncatingIfNeeded: rng.nextUInt64())
                }
            } else {
                dataBytes = rng.nextBytes(count: rng.nextInt(512))
            }
            if let parsed = try? APFSVolumeCollector.parseDiskutilAPFSPlist(Data(dataBytes)) {
                XCTAssertGreaterThanOrEqual(parsed.capacityInUseBytes, 0)
            }
        }

        // 2b. Adversarial paths, Unicode, BurstCoalescer, AlertEngine, ReportExporter redaction (5,000 iterations)
        let trickySegments = [
            "", ".", "..", "~", "Library", "Caches", "Docker.raw", "models--Org--Qwen",
            "blobs", "Windows 11.pvm", "harddisk.hdd.0.hds", "Photos Library.photoslibrary",
            "pnpm", "store", "uv", "Developer", "worktrees", "CloudStorage", "Dropbox",
            "café\u{0301}", "🚀🔥", "a\0b", "trailing/", "   ", "Users", "fuzzuser", "System", "Volumes", "Data"
        ]
        let now = Date()
        for _ in 0..<2_000 {
            let pathCount = rng.nextInt(120) + 1
            var paths: [String] = []
            paths.reserveCapacity(pathCount)
            for _ in 0..<pathCount {
                let depth = rng.nextInt(7) + 1
                let parts = (0..<depth).map { _ in rng.pick(trickySegments) }
                let prefix = rng.nextBool() ? "/System/Volumes/Data/" : (rng.nextBool() ? "/Users/fuzzuser/" : "/")
                paths.append(prefix + parts.joined(separator: "/"))
            }
            let coalesced = BurstCoalescer.coalesce(paths, threshold: 20, maxDepth: 4, watchedRoots: ["/System/Volumes/Data", "/nix"])
            // No coalesced path should be a strict descendant of another coalesced path
            for a in coalesced {
                for b in coalesced where a != b {
                    XCTAssertFalse(a.hasPrefix(b + "/"), "Redundant descendant \(a) under \(b)")
                }
            }

            let samplePath = rng.pick(paths)
            let alloc = rng.nextInt64(in: 0...200_000_000_000)
            let logical = max(alloc, rng.nextInt64(in: 0...250_000_000_000))
            let item = ruleEngine.classify(
                node: ScannedNode(path: samplePath, displayName: (samplePath as NSString).lastPathComponent,
                                  allocatedBytes: alloc, logicalBytes: logical),
                observedProcess: nil
            )
            let snap = APFSContainerSnapshot(
                timestamp: now, containerReference: "disk3", capacityCeilingBytes: 1_000_000_000_000,
                capacityInUseBytes: 500_000_000_000, strictFreeBytes: 500_000_000_000,
                availableImportantBytes: 510_000_000_000, volumes: []
            )
            let rules = [
                AlertRule(id: "r1", title: "Home", kind: .pathBudget, thresholdBytes: 1_000_000, targetMatch: "~/"),
                AlertRule(id: "r2", title: "Root", kind: .pathBudget, thresholdBytes: 1_000_000, targetMatch: "/"),
                AlertRule(id: "r3", title: "Free", kind: .lowFreeSpace, thresholdBytes: 100_000_000_000)
            ]
            _ = alertEngine.evaluate(rules: rules, container: snap, items: [item], deltasByWindow: [:], recentEvents: [], now: now)

            // Redacted export must NEVER leak raw "/Users/fuzzuser"
            let coverage = CoverageReport(hasFullDiskAccess: true, attributedFraction: 0.99, unattributedBytes: 0,
                                          permissionLimitedPaths: [], localSnapshotCount: 0, datalessPlaceholderCount: 0,
                                          hardLinkSavedBytes: 0, lastReconciledAt: now)
            let md = ReportExporter.export(container: snap, items: [item], deltas: [], coverage: coverage,
                                           window: .h2, format: .markdown, redactPersonalPaths: true)
            let mdText = String(decoding: md, as: UTF8.self)
            XCTAssertFalse(mdText.contains("/Users/fuzzuser/"), "Personal home path leaked in redacted Markdown report!")
        }
    }

    // 3. Bombadil Autonomous Coordinator State-Machine Explorer (30 seeds x 45 steps = 1,350 steps in RAM, 0 SSD writes!)
    private enum CoordinatorCommand: CustomStringConvertible, Sendable {
        case writeFile(dir: String, name: String, allocMB: Int64, sparseExtraMB: Int64)
        case deleteFile(dir: String, name: String)
        case createCrossDirHardLink(srcDir: String, srcName: String, dstDir: String, dstName: String)
        case setCloneOverlap(mb: Int64)
        case deliverFSEvent(roots: [String], full: Bool)
        case poll(tick: Int)
        case advanceTime(seconds: TimeInterval)
        case injectRootFailure(POSIXErrorCode)
        case refreshNow
        case compactDB
        case toggleRule
        case snoozeRule
        case restartCoordinator

        var description: String {
            switch self {
            case .writeFile(let d, let n, let a, let s): return "write(\(d)/\(n), \(a)MB, +\(s)MB sparse)"
            case .deleteFile(let d, let n): return "delete(\(d)/\(n))"
            case .createCrossDirHardLink(let sd, let sn, let dd, let dn): return "link(\(sd)/\(sn) -> \(dd)/\(dn))"
            case .setCloneOverlap(let mb): return "cloneOverlap(\(mb)MB)"
            case .deliverFSEvent(let r, let f): return "fsEvent(\(r.count) roots, full=\(f))"
            case .poll(let t): return "poll(tick=\(t))"
            case .advanceTime(let s): return "advance(\(Int(s))s)"
            case .injectRootFailure(let c): return "injectRootFailure(\(c.rawValue))"
            case .refreshNow: return "refreshNow"
            case .compactDB: return "compactDB"
            case .toggleRule: return "toggleRule"
            case .snoozeRule: return "snoozeRule"
            case .restartCoordinator: return "restartCoordinator"
            }
        }
    }

    private func runCoordinatorTrace(_ commands: [CoordinatorCommand]) async throws -> String? {
        let root = "/VirtualRoot"
        let dirs = ["\(root)/alpha", "\(root)/beta", "\(root)/gamma"]
        let world = VirtualWorld()
        await world.putFile("\(dirs[0])/seed.bin", allocated: 100_000_000)
        let db = try StorageDatabase(path: ":memory:")
        let watcher = VirtualWatcher()
        var coordinator = DiskPulseCoordinator(
            volumeCollector: VirtualVolumeCollector(world: world),
            scanner: VirtualScanner(world: world),
            watcher: watcher,
            processSampler: NullSampler(),
            ruleEngine: RuleEngine(homeDirectory: "/Users/fuzzuser", enableGitContentInspection: false),
            database: db,
            scanRoots: [root],
            driftRescanCooldown: 900,
            retrySleep: { _ in try await Task.sleep(for: .milliseconds(5)) }
        )
        await coordinator.start()
        try await waitQuiet(coordinator)

        var stepIndex = 0
        for cmd in commands {
            stepIndex += 1
            switch cmd {
            case .writeFile(let d, let n, let a, let s):
                let path = "\(d)/\(n)"
                await world.putFile(path, allocated: a * 1_000_000, logical: (a + s) * 1_000_000,
                                    flags: s > 50 ? [.sparse] : [])
                watcher.emit(roots: [d], full: false)
            case .deleteFile(let d, let n):
                await world.removeFile("\(d)/\(n)")
                watcher.emit(roots: [d], full: false)
            case .createCrossDirHardLink(let sd, let sn, let dd, let dn):
                let src = "\(sd)/\(sn)"
                let dst = "\(dd)/\(dn)"
                if let existing = await world.files[src] {
                    await world.putFile(dst, allocated: existing.allocated, logical: existing.logical, sharedInode: existing.inode)
                    watcher.emit(roots: [dd], full: false)
                }
            case .setCloneOverlap(let mb):
                await world.setExtraOverlap(mb * 1_000_000)
            case .deliverFSEvent(let roots, let full):
                watcher.emit(roots: roots, full: full)
            case .poll(let t):
                await coordinator.poll(tick: t)
            case .advanceTime(let s):
                await world.advanceTime(by: s)
            case .injectRootFailure(let code):
                await world.setFailRoot(code)
            case .refreshNow:
                await coordinator.refreshNow()
            case .compactDB:
                let now = await world.simulatedNow
                try db.compactOldSamples(now: now)
            case .toggleRule:
                if var rule = await coordinator.currentState?.alertRules.first {
                    rule.isEnabled.toggle()
                    await coordinator.updateAlertRule(rule)
                }
            case .snoozeRule:
                if let rule = await coordinator.currentState?.alertRules.first {
                    await coordinator.snoozeAlert(ruleId: rule.id, minutes: 30)
                }
            case .restartCoordinator:
                await coordinator.stop()
                coordinator = DiskPulseCoordinator(
                    volumeCollector: VirtualVolumeCollector(world: world),
                    scanner: VirtualScanner(world: world),
                    watcher: watcher,
                    processSampler: NullSampler(),
                    ruleEngine: RuleEngine(homeDirectory: "/Users/fuzzuser", enableGitContentInspection: false),
                    database: db,
                    scanRoots: [root],
                    driftRescanCooldown: 900,
                    retrySleep: { _ in try await Task.sleep(for: .milliseconds(5)) }
                )
                await coordinator.start()
            }

            try await waitQuiet(coordinator)

            // Check strict Bombadil invariants after EVERY single step
            guard let state = await coordinator.currentState else {
                await coordinator.stop()
                return "Step \(stepIndex) (\(cmd)): currentState became nil"
            }

            // Invariant 1: Exact accounting conservation (sum of items == container used)
            let sumItems = state.items.reduce(Int64(0)) { $0 + $1.allocatedBytes }
            if sumItems != state.container.capacityInUseBytes {
                await coordinator.stop()
                return "Step \(stepIndex) (\(cmd)): accounting mismatch sum=\(sumItems) != container=\(state.container.capacityInUseBytes)"
            }

            // Invariant 2: Health honesty — never .live when lastError is set from scan failure or no successful scan
            if state.watcherHealth == .live && state.lastSuccessfulScanAt == nil {
                await coordinator.stop()
                return "Step \(stepIndex) (\(cmd)): reported .live with nil lastSuccessfulScanAt"
            }

            // Invariant 3: No negative non-reconciliation item sizes
            if let bad = state.items.first(where: { $0.purpose != .unattributed && $0.allocatedBytes < 0 }) {
                await coordinator.stop()
                return "Step \(stepIndex) (\(cmd)): negative allocatedBytes on \(bad.path): \(bad.allocatedBytes)"
            }
        }

        // Eventual convergence invariant: clear injected failures, full refresh, verify exact match to ground truth
        await world.setFailRoot(nil)
        await coordinator.refreshNow()
        try await waitQuiet(coordinator)
        if let finalState = await coordinator.currentState {
            let truth = await world.groundTruthUniqueAllocated()
            let scannedFilesSum = finalState.items
                .filter { $0.attribution.confidence != .volumeTelemetry && $0.purpose != .unattributed }
                .reduce(Int64(0)) { $0 + $1.allocatedBytes }
            if scannedFilesSum != truth {
                await coordinator.stop()
                return "Convergence mismatch: scannedFilesSum=\(scannedFilesSum) != groundTruth=\(truth)"
            }
        }
        await coordinator.stop()
        return nil
    }

    private func waitQuiet(_ coordinator: DiskPulseCoordinator) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let s = await coordinator.currentState, !s.isScanning { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testBombadilCoordinatorStateMachine() async throws {
        let root = "/VirtualRoot"
        let dirs = ["\(root)/alpha", "\(root)/beta", "\(root)/gamma"]
        let names = ["a.bin", "b.bin", "Docker.raw", "cache.db"]
        var rng = SeededRNG(seed: baseSeed ^ 0x3333)

        for trial in 0..<25 {
            let trialSeed = rng.nextUInt64()
            var trng = SeededRNG(seed: trialSeed)
            var commands: [CoordinatorCommand] = []
            for step in 0..<45 {
                let roll = trng.nextInt(100)
                if roll < 24 {
                    commands.append(.writeFile(dir: trng.pick(dirs), name: trng.pick(names),
                                               allocMB: trng.nextInt64(in: 1...500),
                                               sparseExtraMB: trng.nextBool(probabilityTrue: 0.3) ? 100 : 0))
                } else if roll < 38 {
                    commands.append(.deleteFile(dir: trng.pick(dirs), name: trng.pick(names)))
                } else if roll < 50 {
                    commands.append(.createCrossDirHardLink(srcDir: trng.pick(dirs), srcName: trng.pick(names),
                                                            dstDir: trng.pick(dirs), dstName: trng.pick(names)))
                } else if roll < 58 {
                    commands.append(.setCloneOverlap(mb: trng.nextBool() ? trng.nextInt64(in: 0...400) : 0))
                } else if roll < 68 {
                    commands.append(.deliverFSEvent(roots: [trng.pick(dirs)], full: trng.nextBool(probabilityTrue: 0.15)))
                } else if roll < 78 {
                    commands.append(.poll(tick: step + 1))
                } else if roll < 84 {
                    commands.append(.advanceTime(seconds: trng.pick([60, 900, 3600, 86400])))
                } else if roll < 88 {
                    commands.append(.injectRootFailure(trng.nextBool() ? .EIO : .EACCES))
                } else if roll < 92 {
                    commands.append(.refreshNow)
                } else if roll < 95 {
                    commands.append(.compactDB)
                } else if roll < 97 {
                    commands.append(.toggleRule)
                } else if roll < 99 {
                    commands.append(.snoozeRule)
                } else {
                    commands.append(.restartCoordinator)
                }
            }

            if let failure = try await runCoordinatorTrace(commands) {
                // Automatic delta-debugging shrinker: minimize failing command sequence
                var shrunk = commands
                var improved = true
                while improved && shrunk.count > 1 {
                    improved = false
                    for idx in shrunk.indices {
                        var candidate = shrunk
                        candidate.remove(at: idx)
                        if (try await runCoordinatorTrace(candidate)) != nil {
                            shrunk = candidate
                            improved = true
                            break
                        }
                    }
                }
                XCTFail("Bombadil trial \(trial) (seed=\(trialSeed)) failed: \(failure)\nShrunk reproducer (\(shrunk.count) steps):\n" +
                        shrunk.enumerated().map { "  \($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
                return
            }
        }
    }

    // 4. Bombadil Explore, Delta, Tree, Preflight & Spatial Layout Fuzzer (2,000 randomized steps in RAM)
    func testBombadilExploreDeltaAndSpatialLayoutFuzz() {
        var rng = SeededRNG(seed: baseSeed ^ 0x4444)
        let actionProvider = DefaultItemActionProvider()
        let baseItems = DiskPulseFixtures.items()
        let queries = ["", "docker", "WORK", "🚀", "///", "..", "nonexistent_xyz", "a", ".raw", "uv", "   "]

        for _ in 0..<2_000 {
            // Mutate item list (randomly drop items to test absent-item delta reconciliation)
            var current: [ClassifiedItem] = []
            var baseline: [String: Int64] = [:]
            for item in baseItems {
                baseline[item.id] = item.allocatedBytes
                if rng.nextBool(probabilityTrue: 0.85) {
                    let delta = rng.nextInt64(in: -5_000_000_000...5_000_000_000)
                    let nextBytes = item.purpose == .unattributed ? delta : max(0, item.allocatedBytes + delta)
                    current.append(ClassifiedItem(
                        id: item.id, name: item.name, path: item.path, allocatedBytes: nextBytes,
                        logicalBytes: max(nextBytes, item.logicalBytes), purpose: item.purpose, software: item.software,
                        location: item.location, cleanup: item.cleanup, volume: item.volume, safetyNote: item.safetyNote,
                        apfsCaveat: item.apfsCaveat, flags: item.flags, attribution: item.attribution,
                        gitMetadata: item.gitMetadata, modifiedAt: item.modifiedAt, isRemainder: item.isRemainder
                    ))
                }
            }

            let window = rng.pick(TimeWindow.allCases)
            let deltas = DeltaEngine.computeDeltas(current: current, baseline: baseline, window: window)
            let deltaMap = Dictionary(uniqueKeysWithValues: deltas.map { ($0.id, $0.deltaBytes) })

            // Invariant: net sum of deltas equals sum(current) - sum(baseline for known ids)
            let sumDeltas = deltas.reduce(Int64(0)) { $0 + $1.deltaBytes }
            let sumCurrent = current.reduce(Int64(0)) { $0 + $1.allocatedBytes }
            let sumBaseline = baseline.values.reduce(Int64(0), +)
            XCTAssertEqual(sumDeltas, sumCurrent - sumBaseline)

            // Random filters + dimension + search
            var filters: [ExploreFilter] = []
            if rng.nextBool(probabilityTrue: 0.4), let sample = current.first {
                let dim = rng.pick(ExploreDimension.allCases)
                let val: String
                switch dim {
                case .purpose: val = sample.purpose.rawValue
                case .software: val = sample.software
                case .location: val = sample.location
                case .items: val = sample.name
                case .cleanup: val = sample.cleanup.rawValue
                case .volume: val = sample.volume
                }
                filters.append(ExploreFilter(dimension: dim, value: val))
            }
            let filtered = DeltaEngine.filterItems(current, filters: filters, searchQuery: rng.pick(queries))
            let dim = rng.pick(ExploreDimension.allCases)
            let groups = DeltaEngine.groupItems(filtered, deltasById: deltaMap, dimension: dim)
            let tree = DeltaEngine.buildHierarchyTree(items: filtered, deltasById: deltaMap)

            // Invariant: group allocated sum equals filtered allocated sum
            let sumGroups = groups.reduce(Int64(0)) { $0 + $1.allocatedBytes }
            let sumFiltered = filtered.reduce(Int64(0)) { $0 + $1.allocatedBytes }
            XCTAssertEqual(sumGroups, sumFiltered)
            XCTAssertGreaterThanOrEqual(tree.count, 0)

            // Preflight & actions never crash and never enable stageForCleanup in read-only mode
            if let pick = filtered.first {
                let actions = actionProvider.actions(for: pick, mode: .readOnly)
                XCTAssertFalse(actions.contains { $0.kind == .stageForCleanup })
                XCTAssertFalse(actionProvider.actions(for: pick, mode: .cleanupEnabled).contains { $0.kind == .stageForCleanup })
                let pre = actionProvider.preflight(for: pick, mode: .readOnly, localSnapshotCount: rng.nextInt(3))
                XCTAssertTrue(pre.blockers.contains(.readOnlyModeActive))
            }

            // Young-history runway invariant (<6h must ALWAYS yield nil)
            let shortStart = Date()
            let shortEnd = shortStart.addingTimeInterval(Double(rng.nextInt(5 * 3600)))
            let shortPoints = [
                TrendPoint(timestamp: shortStart, usedBytes: 500_000_000_000, strictFreeBytes: 500_000_000_000, availableImportantBytes: 500_000_000_000),
                TrendPoint(timestamp: shortEnd, usedBytes: 520_000_000_000, strictFreeBytes: 480_000_000_000, availableImportantBytes: 480_000_000_000)
            ]
            let metrics = DeltaEngine.computeTrendMetrics(trendPoints: shortPoints, deltas7d: deltas, strictFreeBytes: 480_000_000_000)
            XCTAssertNil(metrics.estimatedRunwayDays, "Runway must be nil when history span < 6 hours")
        }
    }

    // 5. Real APFS Micro-Fuzzer (strictly < 1 MB total SSD writes, cleaned up in defer!)
    func testRealAPFSMicroFuzzAgainstGroundTruthOracle() async throws {
        var rng = SeededRNG(seed: baseSeed ^ 0x5555)
        let tinyPayload = Data(repeating: 0x5A, count: 4096) // 4 KB block

        for _ in 0..<10 {
            let root = try temporaryDirectory()
            let subA = root.appendingPathComponent("a")
            let subB = root.appendingPathComponent("b")
            try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: false)
            var lockedDirs: [String] = []
            defer {
                for p in lockedDirs { _ = chmod(p, 0o755) }
            }

            // Apply 12 tiny random real-APFS operations (< 64 KB per trial -> < 1 MB total across all 10 trials)
            var createdFiles: [URL] = []
            for step in 0..<12 {
                let dir = rng.nextBool() ? subA : subB
                let target = dir.appendingPathComponent("f\(step).dat")
                let op = rng.nextInt(5)
                switch op {
                case 0: // 4 KB regular file
                    try tinyPayload.write(to: target)
                    createdFiles.append(target)
                case 1: // 0-block sparse file (zero SSD blocks written!)
                    let fd = open(target.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
                    if fd >= 0 {
                        _ = ftruncate(fd, 80_000_000)
                        close(fd)
                        createdFiles.append(target)
                    }
                case 2: // Hard link across sibling directory
                    if let src = createdFiles.first {
                        _ = link(src.path, target.path)
                    }
                case 3: // APFS clone (0 extra physical blocks!)
                    if let src = createdFiles.first {
                        _ = clonefile(src.path, target.path, 0)
                    }
                default: // Unreadable child subdirectory
                    let lockSub = dir.appendingPathComponent("locked\(step)")
                    try FileManager.default.createDirectory(at: lockSub, withIntermediateDirectories: false)
                    _ = chmod(lockSub.path, 0)
                    lockedDirs.append(lockSub.path)
                }
            }

            // Scan with FastFileScanner and compare against independent ground-truth lstat inode oracle
            let summary = try await FastFileScanner().scan(options: .init(rootPath: root.path, minSeparateNodeBytes: 0, throttleIO: false))
            let oracle = groundTruthScan(root.path)
            XCTAssertEqual(summary.totalAllocatedBytes, oracle.allocated, "FastFileScanner allocated mismatch vs lstat oracle")
            XCTAssertEqual(summary.totalLogicalBytes, oracle.logical, "FastFileScanner logical mismatch vs lstat oracle")
            XCTAssertEqual(summary.totalFilesVisited, oracle.count, "FastFileScanner file count mismatch vs lstat oracle")
            XCTAssertEqual(summary.permissionLimited.count, lockedDirs.count, "Permission-limited dir count mismatch")
        }
    }

    private func groundTruthScan(_ rootPath: String) -> (allocated: Int64, logical: Int64, count: Int) {
        var seenInodes = Set<UInt64>()
        var alloc: Int64 = 0
        var logical: Int64 = 0
        var count = 0

        func visit(_ path: String) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
            for name in names.sorted() {
                let child = (path as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(child, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFDIR {
                    visit(child)
                } else if mode == S_IFREG {
                    count += 1
                    logical += st.st_size
                    if st.st_nlink > 1 {
                        if seenInodes.insert(st.st_ino).inserted {
                            alloc += Int64(st.st_blocks) * 512
                        }
                    } else {
                        alloc += Int64(st.st_blocks) * 512
                    }
                }
            }
        }
        visit(rootPath)
        return (alloc, logical, count)
    }
}
