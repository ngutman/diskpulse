import AppKit
import SwiftUI
import XCTest
@testable import DiskPulseCore
@testable import DiskPulse

// MARK: - Deterministic Seeded PRNG (Reproducible via SETTINGS_FUZZ_SEED)

private struct SettingsRNG: Sendable {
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

    mutating func nextBool(probabilityTrue: Double = 0.5) -> Bool {
        Double(nextUInt64() >> 11) / Double(1 << 53) < probabilityTrue
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(items.count)]
    }
}

// MARK: - Recording DataSource with Artificial Jitter (Exposes Ordering Races)

@MainActor @Observable
private final class JitteredRecordingDataSource: DiskPulseDataSource {
    struct AppliedSettings: Equatable, Sendable {
        var incrementalInterval: TimeInterval
        var excludedPaths: [String]
        var enableGitInspection: Bool
    }

    var reportWindow: TimeWindow = .h2
    var snapshot = APFSContainerSnapshot(
        timestamp: .now,
        containerReference: "disk3",
        capacityCeilingBytes: 1_000_000_000_000,
        capacityInUseBytes: 750_000_000_000,
        strictFreeBytes: 250_000_000_000,
        availableImportantBytes: 268_000_000_000,
        volumes: []
    )
    var items: [ClassifiedItem] = []
    var deltas: [TimeWindow: [DeltaEntry]] = [:]
    var trendPoints: [TrendPoint] = []
    var trendAnnotations: [TrendAnnotation] = []
    var alertRules: [AlertRule] = []
    var alertEvents: [AlertEvent] = []
    var coverage = CoverageReport(
        hasFullDiskAccess: false, attributedFraction: 0.9, unattributedBytes: 1_000_000_000,
        permissionLimitedPaths: [], localSnapshotCount: 0, datalessPlaceholderCount: 0,
        hardLinkSavedBytes: 0, lastReconciledAt: .now
    )
    var watcherHealth: WatcherHealth = .live
    var monitoringMode: MonitoringMode = .readOnly
    var estimatedCPUPercent: Double = 0.1
    var isScanning = false
    var scanProgressText: String? = nil
    var lastError: String? = nil
    var lastSuccessfulScanAt: Date? = .now
    var baselineElapsedByWindow: [TimeWindow: TimeInterval] = [:]
    var inventoryRevision = 0

    var lastAppliedSettings: AppliedSettings?
    var lastDiagnosticsLogging: Bool?
    var applyCallCount = 0
    var inFlightCount = 0
    var maxConcurrentApplies = 0
    var injectJitter = false
    var callDelaysNs: [UInt64] = []

    func refreshNow() async {}
    func resetBaseline() async {}
    func updateAlertRule(_ rule: AlertRule) async {}
    func addAlertRule(_ rule: AlertRule) async {}
    func snoozeAlert(ruleId: String, minutes: Int) async {}
    func exportReport(format: String, redactPersonalPaths: Bool, to url: URL) async throws {}
    func fetchDiagnostics() async -> DiagnosticsSnapshot? { nil }
    func resetDiagnostics() async {}
    func exportDiagnostics(redactPersonalPaths: Bool, to url: URL) async throws {}

    func setDiagnosticsLogging(_ enabled: Bool) async {
        if injectJitter {
            // Make earlier `false` or `true` calls take variable time to surface ordering races
            let delay: UInt64 = enabled ? 5_000_000 : 1_000_000
            try? await Task.sleep(nanoseconds: delay)
        }
        lastDiagnosticsLogging = enabled
    }

    func applyMonitoringSettings(incrementalInterval: TimeInterval, excludedPaths: [String], enableGitInspection: Bool) async {
        let idx = applyCallCount
        applyCallCount += 1
        inFlightCount += 1
        maxConcurrentApplies = max(maxConcurrentApplies, inFlightCount)
        if injectJitter {
            // Deliberately invert latency so earlier calls finish AFTER later calls if unserialized!
            let delay = idx < callDelaysNs.count ? callDelaysNs[idx] : UInt64(max(1, 20 - (idx % 20))) * 1_500_000
            try? await Task.sleep(nanoseconds: delay)
        }
        inFlightCount -= 1
        lastAppliedSettings = AppliedSettings(
            incrementalInterval: incrementalInterval,
            excludedPaths: excludedPaths,
            enableGitInspection: enableGitInspection
        )
    }
}

// MARK: - In-Memory Coordinator Test Doubles (Zero SSD Writes)

private actor MockSettingsWorld {
    var observedOptions: [FileScanOptions] = []
    var files: [String: Int64] = [
        "/System/Volumes/Data/Users/alice/Projects/app.bin": 500_000_000,
        "/System/Volumes/Data/Users/alice/Scratch/temp.bin": 900_000_000,
        "/System/Volumes/Data/Users/alice/Scratch2/keep.bin": 300_000_000,
        "/System/Volumes/Data/Users/alice/Repo/.git": 100_000_000
    ]

    func record(options: FileScanOptions) {
        observedOptions.append(options)
    }

    func lastOptions() -> FileScanOptions? { observedOptions.last }

    func scan(options: FileScanOptions) -> ScanSummary {
        observedOptions.append(options)
        let exclusions = options.excludedPrefixes.filter { !$0.isEmpty }.map {
            $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0
        }
        func isExcluded(_ p: String) -> Bool {
            exclusions.contains { $0 == "/" || p == $0 || p.hasPrefix($0 + "/") }
        }
        let root = options.rootPath
        var nodes: [ScannedNode] = []
        var total: Int64 = 0
        for (path, bytes) in files.sorted(by: { $0.key < $1.key }) {
            guard path == root || path.hasPrefix(root + "/") else { continue }
            guard !isExcluded(path) else { continue }
            total += bytes
            nodes.append(ScannedNode(
                path: path,
                displayName: (path as NSString).lastPathComponent,
                allocatedBytes: bytes,
                logicalBytes: bytes,
                fileCount: 1,
                isDirectory: false,
                modifiedAt: .now,
                flags: [],
                volumeName: "Data"
            ))
        }
        return ScanSummary(
            startedAt: .now, completedAt: .now, rootPath: root,
            nodes: nodes, trackedLargeMutableFiles: [], permissionLimited: [],
            totalAllocatedBytes: total, totalLogicalBytes: total,
            hardLinkSavedBytes: 0, totalFilesVisited: nodes.count
        )
    }
}

private struct MockSettingsVolumeCollector: VolumeCollecting {
    func collectContainerSnapshot() async throws -> APFSContainerSnapshot {
        APFSContainerSnapshot(
            timestamp: .now, containerReference: "disk3",
            capacityCeilingBytes: 1_000_000_000_000,
            capacityInUseBytes: 500_000_000_000,
            strictFreeBytes: 500_000_000_000,
            availableImportantBytes: 512_000_000_000,
            volumes: [
                APFSVolumeInfo(id: "disk3s5", name: "Data", role: "Data",
                               mountPoint: "/System/Volumes/Data", capacityConsumedBytes: 490_000_000_000)
            ]
        )
    }
    func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64) {
        (1_000_000_000_000, 500_000_000_000, 512_000_000_000)
    }
}

private struct MockSettingsScanner: FileScanning {
    let world: MockSettingsWorld
    func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
        await world.scan(options: options)
    }
    func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] { [:] }
}

private final class MockSettingsWatcher: FileWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var cb: (@Sendable (FileSystemBatchEvent) -> Void)?
    private var seq: UInt64 = 1

    func start(paths: [String], sinceEventId: UInt64?, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void) throws {
        lock.withLock { cb = onBatch }
    }
    func stop() { lock.withLock { cb = nil } }
    func fire(_ roots: [String], full: Bool = false) {
        let (handler, id) = lock.withLock { () -> ((@Sendable (FileSystemBatchEvent) -> Void)?, UInt64) in
            seq += 1
            return (cb, seq)
        }
        handler?(FileSystemBatchEvent(affectedRoots: roots, requiresFullRescan: full, lastEventId: id, rawEventCount: roots.count))
    }
}

private struct MockNullSampler: ProcessSampling {
    func sampleOpenProcesses(forPaths targetPaths: [String]) async -> [String: ProcessAttribution] { [:] }
}

// MARK: - Settings Fuzz & Property Test Suite

final class SettingsFuzzTests: XCTestCase {
    private var baseSeed: UInt64 {
        if let raw = ProcessInfo.processInfo.environment["SETTINGS_FUZZ_SEED"], let parsed = UInt64(raw) {
            return parsed
        }
        return 0x5E77_1A65_F022_2026
    }

    @MainActor
    private static let allSettingsKeys = [
        AppViewModel.diagnosticsEnabledKey,
        AppViewModel.appearanceKey,
        AppViewModel.showInDockKey,
        AppViewModel.openDashboardOnLaunchKey,
        AppViewModel.defaultWindowKey,
        AppViewModel.menuBarReadoutKey,
        AppViewModel.menuBarIncludePurgeableKey,
        AppViewModel.menuBarSurgeThresholdKey,
        AppViewModel.scanPacingKey,
        AppViewModel.excludedPathsKey,
        AppViewModel.gitInspectionKey,
        AppViewModel.redactExportsKey
    ]

    @MainActor private var savedDefaults: [String: Any] = [:]

    @MainActor
    override func setUp() async throws {
        savedDefaults = [:]
        for key in Self.allSettingsKeys {
            if let existing = UserDefaults.standard.object(forKey: key) {
                savedDefaults[key] = existing
            }
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @MainActor
    override func tearDown() async throws {
        for key in Self.allSettingsKeys {
            if let existing = savedDefaults[key] {
                UserDefaults.standard.set(existing, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    // 1. Adversarial / Corrupted UserDefaults Fuzzing (1,500 iterations)
    @MainActor
    func testAdversarialUserDefaultsFuzz() {
        var rng = SettingsRNG(seed: baseSeed ^ 0x1001)
        let weirdStrings = [
            "", " ", "\n", "Dark", "Light", "System", "30d", "1h", "15m", "2h", "24h", "7d",
            "Icon Only", "Icon + Free", "Stacked 2-Line", "Responsive (5s)", "Balanced (12s)", "Low Power (30s)",
            "garbage", "🔥", "\0", "/", "///", "~", "~/", "~baduser/x", "../etc/passwd"
        ]
        let weirdNumbers: [Double] = [
            0.0, -0.0, -1.0, -9999.0, 0.0001, 0.5, 1.0, 2.0, 3.7, 5.0, 100.0, 1e12, 1e20, 1e300,
            .nan, .infinity, -.infinity, .greatestFiniteMagnitude, .leastNormalMagnitude
        ]
        let weirdArrays: [[String]] = [
            [],
            ["/"],
            ["///", "/.", "/a/..", "relative/path", "~", "~/", "~nope/foo"],
            ["/tmp/a", "/tmp/a/", "/tmp//a", "/tmp/a/b/.."],
            ["~/Caches", NSHomeDirectory() + "/Caches", "~/Caches/"],
            ["/tmp/with\0nul", "/tmp/line\nbreak", "   /tmp/padded   "],
            ["/System/Volumes/Data", "/System/Volumes/Data/Users/x"]
        ]

        let source = JitteredRecordingDataSource()

        for iter in 0..<1_500 {
            for key in Self.allSettingsKeys { UserDefaults.standard.removeObject(forKey: key) }

            // Randomly corrupt every key with either plausible, boundary, or wrong-typed plist values
            for key in Self.allSettingsKeys {
                switch rng.nextInt(7) {
                case 0: break // missing
                case 1: UserDefaults.standard.set(rng.pick(weirdStrings), forKey: key)
                case 2: UserDefaults.standard.set(rng.pick(weirdNumbers), forKey: key)
                case 3: UserDefaults.standard.set(rng.nextBool(), forKey: key)
                case 4: UserDefaults.standard.set(rng.pick(weirdArrays), forKey: key)
                case 5: UserDefaults.standard.set(Data([0xDE, 0xAD, 0xBE, 0xEF]), forKey: key)
                default: UserDefaults.standard.set(["nested": rng.nextInt(100)], forKey: key)
                }
            }

            let model = AppViewModel(source: source)

            // Invariant 1: defaultWindow must be one of the picker's toolbarWindows
            XCTAssertTrue(
                TimeWindow.toolbarWindows.contains(model.defaultWindow),
                "iter \(iter): defaultWindow \(model.defaultWindow.rawValue) is not in toolbarWindows"
            )
            XCTAssertEqual(model.window, model.defaultWindow)

            // Invariant 2: menuBarSurgeThresholdGB must be finite and safely convertible to bytes
            XCTAssertTrue(model.menuBarSurgeThresholdGB.isFinite, "iter \(iter): non-finite surge threshold")
            XCTAssertGreaterThanOrEqual(model.menuBarSurgeThresholdGB, 0.5, "iter \(iter): threshold too small")
            XCTAssertLessThanOrEqual(model.menuBarSurgeThresholdGB, 100.0, "iter \(iter): threshold can overflow Int64 bytes")
            let thresholdBytes = Int64(model.menuBarSurgeThresholdGB * 1_000_000_000)
            XCTAssertGreaterThan(thresholdBytes, 0)

            // Invariant 3: excludedPaths must be sanitized, deduplicated, and never include "/" or invalid paths
            XCTAssertEqual(Set(model.excludedPaths).count, model.excludedPaths.count, "iter \(iter): duplicate excludedPaths: \(model.excludedPaths)")
            for path in model.excludedPaths {
                XCTAssertFalse(path.isEmpty, "iter \(iter): empty excluded path")
                XCTAssertNotEqual(path, "/", "iter \(iter): root '/' must not be in excludedPaths")
                XCTAssertFalse(path.contains("\0"), "iter \(iter): NUL byte in excludedPaths")
                XCTAssertFalse(path.split(separator: "/").contains(".."), "iter \(iter): '..' in excludedPaths: \(path)")
                if path.hasPrefix("~") {
                    XCTAssertTrue(path.hasPrefix("~/"), "iter \(iter): bare or foreign-user tilde path: \(path)")
                } else {
                    XCTAssertTrue(path.hasPrefix("/"), "iter \(iter): relative excluded path: \(path)")
                }
            }

            // Invariant 4: MenuBarLabel body evaluation must never trap on loaded settings
            _ = MenuBarLabel(model: model).body
        }
    }

    // 2. Adversarial Excluded-Path Input Fuzzing (3,000 strings)
    @MainActor
    func testExcludedPathInputFuzz() {
        var rng = SettingsRNG(seed: baseSeed ^ 0x2002)
        let source = JitteredRecordingDataSource()
        let model = AppViewModel(source: source)

        let corpus = [
            "", "   ", "\t\n", ".", "..", "relative/path", "foo/bar",
            "/", "///", "/.", "/..", "/a/..", "/a/b/../..", "/System/Volumes/Data", "/System/Volumes/Data/",
            "~", "~/", "~//", "~root", "~root/Desktop", "~notarealuser/dir", "~/..", "~/../etc",
            "~/Library/Caches", "~/Library/Caches/", NSHomeDirectory() + "/Library/Caches",
            NSHomeDirectory() + "/Library/Caches/", "/System/Volumes/Data" + NSHomeDirectory() + "/Library/Caches",
            "/tmp/test", "/tmp/test/", "/tmp//test", "/private/tmp/test",
            "/tmp/bad\0null", "/tmp/bad\nline", "/tmp/bad\rcarriage",
            "/tmp/space dir/sub dir", "/tmp/café\u{0301}/🚀",
            "/" + String(repeating: "a/", count: 200)
        ]

        // Deterministic corpus pass
        for raw in corpus {
            model.addExcludedPath(raw)
        }

        // Verify strict invariants on corpus results
        XCTAssertFalse(model.excludedPaths.contains("/"), "Root '/' must be rejected")
        XCTAssertFalse(model.excludedPaths.contains("~"), "Bare home '~' must be rejected")
        XCTAssertFalse(model.excludedPaths.contains("~/"), "Bare home '~/' must be rejected")
        XCTAssertFalse(model.excludedPaths.contains("/System/Volumes/Data"), "Data volume root must be rejected")
        XCTAssertFalse(model.excludedPaths.contains { $0.hasPrefix("~root") || $0.hasPrefix("~notarealuser") }, "Foreign tilde paths must be rejected")
        XCTAssertFalse(model.excludedPaths.contains { $0.contains("\0") || $0.contains("\n") || $0.contains("\r") }, "Control chars must be rejected")

        // Check canonical deduplication: ~/Library/Caches and /Users/<me>/Library/Caches should only appear ONCE!
        let cachesMatches = model.excludedPaths.filter {
            (($0 as NSString).expandingTildeInPath as NSString).standardizingPath == NSHomeDirectory() + "/Library/Caches"
        }
        XCTAssertEqual(cachesMatches.count, 1, "Duplicate canonical paths for ~/Library/Caches: \(model.excludedPaths)")
        XCTAssertEqual(AppViewModel.sanitizeExcludedPaths(["~/Library/Caches", "~/library/caches",
            "/System/Volumes/Data/Users/demo/LIBRARY/Caches"], homeDirectory: "/Users/demo"), ["~/Library/Caches"])

        // Randomized path fuzzer (3,000 inputs)
        let tokens = ["", "/", "~", "~/", "~bob", "..", ".", "Library", "Caches", "tmp", "private", "a\0b", "a\nb", "dir ", "🚀", "System", "Volumes", "Data"]
        for _ in 0..<3_000 {
            let parts = (0..<(rng.nextInt(6) + 1)).map { _ in rng.pick(tokens) }
            let candidate = parts.joined(separator: rng.nextBool(probabilityTrue: 0.7) ? "/" : "")
            if rng.nextBool(probabilityTrue: 0.8) {
                model.addExcludedPath(candidate)
            } else if let existing = model.excludedPaths.first {
                model.removeExcludedPath(existing)
            }

            // Every accepted path must obey all invariants
            XCTAssertEqual(Set(model.excludedPaths).count, model.excludedPaths.count)
            for p in model.excludedPaths {
                XCTAssertNotEqual(p, "/")
                XCTAssertNotEqual(p, "/System/Volumes/Data")
                XCTAssertFalse(p.contains("\0"))
                XCTAssertFalse(p.contains("\n"))
                XCTAssertFalse(p.split(separator: "/").contains(".."))
                XCTAssertTrue(p.hasPrefix("/") || p.hasPrefix("~/"))
            }
        }
    }

    // 3. Concurrency & Ordering Race Fuzzer for Monitoring Settings + Diagnostics Toggle
    @MainActor
    func testRapidSettingsToggleOrderingRaceFuzz() async {
        var rng = SettingsRNG(seed: baseSeed ^ 0x3003)
        let source = JitteredRecordingDataSource()
        source.injectJitter = true
        let model = AppViewModel(source: source)

        // Drain initial sync from init()
        try? await Task.sleep(for: .milliseconds(60))

        let pacings = ScanPacing.allCases
        let samplePaths = ["/tmp/fuzz-a", "/tmp/fuzz-b", "/tmp/fuzz-c", "~/Library/Caches/Fuzz"]

        for round in 0..<25 {
            source.applyCallCount = 0
            // Rapidly mutate settings 12 times in a single synchronous burst (simulates frantic clicking)
            for _ in 0..<12 {
                switch rng.nextInt(4) {
                case 0:
                    model.scanPacing = rng.pick(pacings)
                case 1:
                    model.enableGitInspection.toggle()
                case 2:
                    let p = rng.pick(samplePaths)
                    if model.excludedPaths.contains(p) {
                        model.removeExcludedPath(p)
                    } else {
                        model.addExcludedPath(p)
                    }
                default:
                    model.diagnosticsEnabled.toggle()
                }
            }

            let expectedSettings = JitteredRecordingDataSource.AppliedSettings(
                incrementalInterval: model.scanPacing.intervalSeconds,
                excludedPaths: model.excludedPaths,
                enableGitInspection: model.enableGitInspection
            )

            // Wait until all async sync tasks settle
            try? await Task.sleep(for: .milliseconds(120))

            XCTAssertEqual(
                source.lastAppliedSettings, expectedSettings,
                "Round \(round): async settings sync race! Coordinator ended up with stale settings \(String(describing: source.lastAppliedSettings)) instead of \(expectedSettings)"
            )
            XCTAssertLessThanOrEqual(
                source.maxConcurrentApplies, 1,
                "Round \(round): concurrent overlapping applyMonitoringSettings calls detected (\(source.maxConcurrentApplies))"
            )
        }
    }

    // 4. Bombadil Stateful Settings + Live Coordinator Fuzzer (Zero SSD Writes)
    @MainActor
    func testBombadilStatefulSettingsAndCoordinatorFuzz() async throws {
        var rng = SettingsRNG(seed: baseSeed ^ 0x4004)
        let world = MockSettingsWorld()
        let watcher = MockSettingsWatcher()
        let db = try StorageDatabase(path: ":memory:")
        let coordinator = DiskPulseCoordinator(
            volumeCollector: MockSettingsVolumeCollector(),
            scanner: MockSettingsScanner(world: world),
            watcher: watcher,
            processSampler: MockNullSampler(),
            database: db,
            scanRoots: ["/System/Volumes/Data"],
            persistenceInterval: 0,
            incrementalScanInterval: 0
        )

        await coordinator.start()
        try await Task.sleep(for: .milliseconds(50))

        // Fuzz adversarial values directly into updateMonitoringSettings
        let badIntervals: [TimeInterval] = [.nan, .infinity, -.infinity, -50, -0.001, 0, 0.01, 5, 12, 30, 1e9]
        for interval in badIntervals {
            await coordinator.updateMonitoringSettings(incrementalInterval: interval)
        }

        // Verify excluding /System/Volumes/Data/Users/alice/Scratch ALSO blocks plain FSEvent /Users/alice/Scratch/file
        await coordinator.updateMonitoringSettings(
            incrementalInterval: 0,
            excludedPaths: ["/System/Volumes/Data/Users/alice/Scratch"],
            enableGitInspection: false
        )
        await coordinator.refreshNow()
        let itemsAfterExclude = await coordinator.currentState?.items ?? []
        XCTAssertFalse(
            itemsAfterExclude.contains { $0.path.contains("/Users/alice/Scratch/") },
            "Excluded /Users/alice/Scratch must not appear in items"
        )
        XCTAssertTrue(
            itemsAfterExclude.contains { $0.path.contains("/Users/alice/Scratch2/") },
            "Sibling /Users/alice/Scratch2 must NOT be excluded by /Users/alice/Scratch"
        )

        // Fire plain-path FSEvent under Data-prefixed exclusion and ensure scanner is NOT invoked for it
        let scansBefore = await world.observedOptions.count
        watcher.fire(["/Users/alice/Scratch/temp.bin"])
        try await Task.sleep(for: .milliseconds(50))
        let scansAfter = await world.observedOptions.count
        XCTAssertEqual(
            scansBefore, scansAfter,
            "Plain FSEvent /Users/alice/Scratch/temp.bin bypassed /System/Volumes/Data/Users/alice/Scratch exclusion!"
        )

        // Test waking up a long pending incremental cooldown when pacing is tightened (30s -> 0s):
        // Fire a first event to establish `lastIncrementalScanAt`, wait for it to finish, then fire a second
        // event that enters the 30s sleep window.
        await coordinator.updateMonitoringSettings(incrementalInterval: 30, excludedPaths: [], enableGitInspection: false)
        watcher.fire(["/System/Volumes/Data/Users/alice/Projects/app.bin"])
        try await Task.sleep(for: .milliseconds(50))
        let scansAfterFirst = await world.observedOptions.count
        watcher.fire(["/System/Volumes/Data/Users/alice/Projects/app.bin"])
        try await Task.sleep(for: .milliseconds(30))
        let scansWhileSleeping = await world.observedOptions.count
        XCTAssertEqual(scansWhileSleeping, scansAfterFirst, "Second event should wait inside 30s pacing window")
        // Now tighten pacing to 0s (immediate) — pending event should wake up promptly instead of waiting 30s!
        await coordinator.updateMonitoringSettings(incrementalInterval: 0)
        try await Task.sleep(for: .milliseconds(80))
        let scansAfterTighten = await world.observedOptions.count
        XCTAssertGreaterThan(
            scansAfterTighten, scansWhileSleeping,
            "Tightening incremental scan pacing did not wake up a sleeping 30s incremental timer!"
        )

        // 150 randomized Bombadil state transitions across settings + events + baseline reset
        let candidateExclusions = [
            "/", "~", "~/", "/Users/alice/Scratch", "/System/Volumes/Data/Users/alice/Scratch",
            "~/Library/Caches", "/tmp/a\0b", "relative", "/Users/alice/Repo"
        ]
        for _ in 0..<150 {
            switch rng.nextInt(6) {
            case 0:
                await coordinator.updateMonitoringSettings(incrementalInterval: rng.pick([0, 0.01, 5, 12, 30, .nan, -1]))
            case 1:
                let count = rng.nextInt(4)
                let list = (0..<count).map { _ in rng.pick(candidateExclusions) }
                await coordinator.updateMonitoringSettings(excludedPaths: list)
            case 2:
                await coordinator.updateMonitoringSettings(enableGitInspection: rng.nextBool())
            case 3:
                watcher.fire([rng.pick([
                    "/Users/alice/Scratch/temp.bin",
                    "/System/Volumes/Data/Users/alice/Projects/app.bin",
                    "/Users/alice/Scratch2/keep.bin"
                ])])
            case 4:
                await coordinator.resetBaseline()
            default:
                _ = await coordinator.diagnosticsSnapshot()
            }
        }

        await coordinator.stop()
        let finalHealth = await coordinator.currentState?.watcherHealth
        XCTAssertEqual(finalHealth, .idle)
    }

    // 5. Real FastFileScanner Exclusion Boundary Fuzzer (tiny 6-file temp tree)
    func testFastFileScannerRealExclusionBoundaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dp-settings-fuzz-\(UUID().uuidString)")
        let fm = FileManager.default
        let dirs = [
            "keep",
            "skip",
            "skip/nested",
            "skip2",
            "café dir"
        ]
        defer { try? fm.removeItem(at: root) }
        for d in dirs {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: 4096).write(to: root.appendingPathComponent(d).appendingPathComponent("file.dat"))
        }

        let scanner = FastFileScanner()
        let skipPath = root.appendingPathComponent("skip").path
        let cafePath = root.appendingPathComponent("café dir").path

        // Test 5a: Excluding "skip" must skip "skip" and "skip/nested" but KEEP "skip2" and "keep"
        let s1 = try await scanner.scan(options: FileScanOptions(
            rootPath: root.path,
            minSeparateNodeBytes: 0,
            excludedPrefixes: [skipPath, cafePath + "/"],
            throttleIO: false
        ))
        let paths1 = s1.nodes.map(\.path)
        XCTAssertFalse(paths1.contains { $0.contains("/skip/") || $0.hasSuffix("/skip") }, "Excluded /skip leaked: \(paths1)")
        XCTAssertFalse(paths1.contains { $0.contains("/café dir") }, "Excluded Unicode dir leaked: \(paths1)")
        XCTAssertTrue(paths1.contains { $0.contains("/skip2/") }, "Sibling /skip2 was wrongly excluded: \(paths1)")
        XCTAssertTrue(paths1.contains { $0.contains("/keep/") }, "Sibling /keep was wrongly excluded: \(paths1)")

        // Test 5b: Scanning a child inside an excluded ancestor ("skip/nested" when "skip" is excluded)
        let nestedPath = root.appendingPathComponent("skip/nested").path
        let s2 = try await scanner.scan(options: FileScanOptions(
            rootPath: nestedPath,
            minSeparateNodeBytes: 0,
            excludedPrefixes: [skipPath],
            throttleIO: false
        ))
        XCTAssertTrue(s2.nodes.isEmpty, "Scanning descendant of excluded ancestor must return 0 nodes, got \(s2.nodes.map(\.path))")

        // Test 5c: /private/var vs /var alias (FileManager.default.temporaryDirectory is /var/folders/...)
        if root.path.hasPrefix("/var/") {
            let privateSkip = "/private" + skipPath
            let db = try StorageDatabase(path: ":memory:")
            let coordinator = DiskPulseCoordinator(
                volumeCollector: MockSettingsVolumeCollector(),
                scanner: scanner,
                watcher: MockSettingsWatcher(),
                processSampler: MockNullSampler(),
                database: db,
                scanRoots: [root.path],
                persistenceInterval: 0,
                incrementalScanInterval: 0
            )
            await coordinator.updateMonitoringSettings(excludedPaths: [privateSkip])
            await coordinator.start()
            await coordinator.refreshNow()
            let items = await coordinator.currentState?.items ?? []
            await coordinator.stop()
            XCTAssertFalse(
                items.contains { $0.path.contains("/skip/") || $0.path.hasSuffix("/skip") },
                "Excluding /private/var/... alias failed to exclude /var/... scan path!"
            )
        }
    }

    // 6. Extreme Numeric Fuzzing for SectorPieIcon + MenuBarLabel (2,000 iterations)
    @MainActor
    func testMenuBarAndSectorPieExtremeNumericFuzz() {
        var rng = SettingsRNG(seed: baseSeed ^ 0x6006)
        let floats: [Double] = [
            -.infinity, -1e9, -1.0, -0.0, 0.0, 1e-9, 0.01, 0.5, 0.999, 1.0, 1.5, 1e9, .infinity, .nan
        ]
        let states: [SectorPieIcon.State] = [.calm, .surging, .lowSpace]
        let labels = ["", "0G", "175G", "999999G", "…", "+0.0G", "+999.9G", "LOW", "FREE", "🚀"]

        for _ in 0..<2_000 {
            let used = rng.pick(floats)
            let growth = rng.pick(floats)
            let state = rng.pick(states)
            let img = SectorPieIcon.image(usedFraction: used, growthFraction: growth, state: state)
            XCTAssertEqual(img.size, NSSize(width: 16, height: 16))
            XCTAssertEqual(img.isTemplate, state == .calm)

            let stacked = SectorPieIcon.stackedTextImage(top: rng.pick(labels), bottom: rng.pick(labels), state: state)
            XCTAssertGreaterThanOrEqual(stacked.size.width, 0)
            XCTAssertEqual(stacked.size.height, 18)
        }

        // Extreme snapshots through MenuBarLabel
        let source = JitteredRecordingDataSource()
        let model = AppViewModel(source: source)
        let ceilings: [Int64] = [0, -1, 1, 1_000_000_000, Int64.max]
        for ceiling in ceilings {
            for free in [Int64(0), -100, ceiling / 2, ceiling] {
                for readout in MenuBarReadout.allCases {
                    for purgeable in [false, true] {
                        source.snapshot = APFSContainerSnapshot(
                            timestamp: .now, containerReference: "disk3",
                            capacityCeilingBytes: ceiling,
                            capacityInUseBytes: max(0, ceiling &- max(0, free)),
                            strictFreeBytes: free,
                            availableImportantBytes: free == Int64.max ? Int64.max : free &+ 1_000_000,
                            volumes: []
                        )
                        model.menuBarReadout = readout
                        model.menuBarIncludePurgeable = purgeable
                        _ = MenuBarLabel(model: model).body
                    }
                }
            }
        }
    }

    // 7. Offscreen SwiftUI Render Fuzz across SettingsView, MenuBarPopoverView & MenuBarLabel
    @MainActor
    func testOffscreenSettingsViewRenderFuzz() {
        _ = NSApplication.shared
        let source = JitteredRecordingDataSource()
        let model = AppViewModel(source: source)

        // Populate a stress list of 35 excluded paths (including long + Unicode)
        for i in 0..<35 {
            model.addExcludedPath("/Users/demo/very-long-workspace-folder-\(i)/café-\(i)/build/artifacts")
        }

        for appearance in Appearance.allCases {
            for readout in MenuBarReadout.allCases {
                model.appearance = appearance
                model.menuBarReadout = readout
                model.menuBarIncludePurgeable.toggle()
                model.diagnosticsEnabled.toggle()

                let scheme: ColorScheme = appearance == .light ? .light : .dark
                var views: [(AnyView, CGSize)] = SettingsTab.allCases.map { tab in
                    (AnyView(SettingsView(model: model, initialTab: tab)), CGSize(width: 540, height: 470))
                }
                views.append((AnyView(MenuBarLabel(model: model)), CGSize(width: 120, height: 22)))
                views.append((AnyView(MenuBarPopoverView(model: model)), CGSize(width: 356, height: 430)))
                for (view, size) in views {
                    let bounds = CGRect(origin: .zero, size: size)
                    let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme))
                    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = host
                    host.frame = bounds
                    host.layoutSubtreeIfNeeded()
                    host.displayIfNeeded()
                    window.close()
                }
            }
        }
    }
}
