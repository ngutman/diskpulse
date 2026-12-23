import XCTest
@testable import DiskPulse
@testable import DiskPulseCore

extension CoreRegressionTests {
    // MARK: - Bug A: Truncated baseline cutoff & conservation

    func testTruncatedBaselineSurfacesLargeNewFilesWithExactConservation() {
        let existing = makeItem("/Users/demo/existing", 10_000_000_000)
        let cutoffItem = makeItem("/Users/demo/cutoff", 230_000_000)
        let unchangedOmitted = makeItem("/Users/demo/item501", 200_000_000)
        let equalCutoff = makeItem("/Users/demo/at-cutoff", 230_000_000)
        let crossedByOne = makeItem("/Users/demo/crossed", 230_000_001)
        let tartCache = makeItem("/Users/demo/.tart/cache/disk.img", 33_370_000_000)
        let tartVM = makeItem("/Users/demo/.tart/vms/bench/disk.img", 33_370_000_000)
        let recon = makeItem("reconciliation:data", -35_000_000_000, purpose: .unattributed)

        let current = [existing, cutoffItem, unchangedOmitted, equalCutoff, crossedByOne, tartCache, tartVM, recon]
        let baseline: [String: Int64] = [
            existing.id: 10_000_000_000,
            cutoffItem.id: 230_000_000,
            "reconciliation:data": 500_000_000
        ]
        let omittedBytes: Int64 = 430_000_000

        let deltas = DeltaEngine.computeDeltas(
            current: current,
            baseline: baseline,
            window: .h24,
            omittedBytes: omittedBytes,
            includeUnchanged: false
        )
        let byId = Dictionary(uniqueKeysWithValues: deltas.map { ($0.id, $0) })

        // Unchanged items at or below cutoff stay hidden (delta = 0)
        XCTAssertNil(byId[unchangedOmitted.id])
        XCTAssertNil(byId[equalCutoff.id])

        // Item crossing cutoff by 1 byte reports +1 B estimated
        XCTAssertEqual(byId[crossedByOne.id]?.deltaBytes, 1)
        XCTAssertEqual(byId[crossedByOne.id]?.previousBytes, 230_000_000)
        XCTAssertEqual(byId[crossedByOne.id]?.isEstimated, true)

        // Large new files above cutoff surface as lower-bound growth
        XCTAssertEqual(byId[tartCache.id]?.deltaBytes, 33_370_000_000 - 230_000_000)
        XCTAssertEqual(byId[tartCache.id]?.isEstimated, true)
        XCTAssertEqual(byId[tartVM.id]?.deltaBytes, 33_370_000_000 - 230_000_000)
        XCTAssertEqual(byId[tartVM.id]?.isEstimated, true)

        // Exact conservation: sum(all deltas) == sum(current) - sum(retained baseline) - omittedBytes
        let totalDelta = deltas.reduce(Int64(0)) { $0 + $1.deltaBytes }
        let expectedNet = current.reduce(Int64(0)) { $0 + $1.allocatedBytes }
            - baseline.values.reduce(Int64(0), +)
            - omittedBytes
        XCTAssertEqual(totalDelta, expectedNet)
    }

    func testTruncatedBaselineHandlesZeroAndNegativeOmittedBytesWithExactConservation() {
        for omitted in [Int64(0), Int64(-500_000_000)] {
            let a = makeItem("/Users/demo/a", 1_000_000_000)
            let b = makeItem("/Users/demo/new-large", 5_000_000_000)
            let recon = makeItem("reconciliation:data", -2_000_000_000, purpose: .unattributed)
            let current = [a, b, recon]
            let baseline: [String: Int64] = [a.id: 1_000_000_000]

            let deltas = DeltaEngine.computeDeltas(
                current: current,
                baseline: baseline,
                window: .h24,
                omittedBytes: omitted,
                includeUnchanged: false
            )
            let byId = Dictionary(uniqueKeysWithValues: deltas.map { ($0.id, $0) })
            XCTAssertEqual(byId[b.id]?.deltaBytes, 4_000_000_000)
            XCTAssertEqual(byId[b.id]?.isEstimated, true)
            XCTAssertNil(byId[recon.id], "Unmatched negative reconciliation row stays in outside-baseline")

            let totalDelta = deltas.reduce(Int64(0)) { $0 + $1.deltaBytes }
            let expected = current.reduce(Int64(0)) { $0 + $1.allocatedBytes }
                - baseline.values.reduce(Int64(0), +)
                - omitted
            XCTAssertEqual(totalDelta, expected)
        }
    }

    // MARK: - Bug C: Opaque bundle historical rollup

    func testOpaqueBundleReconcilesHistoricalFrameworkDescendantsWithoutPhantomDeletion() {
        let bundlePath = "/System/Volumes/Data/private/var/folders/xx/code_sign_clone.1/Google Chrome.app.bundle"
        let siblingPath = "/System/Volumes/Data/private/var/folders/xx/code_sign_clone.1/Google Chrome.app.bundle2/child"
        let frameworkPath = bundlePath + "/Contents/Frameworks/Google Chrome Framework.framework"

        let bundle = makeItem(bundlePath, 1_580_000_000, isDirectory: true)
        let anchor = makeItem("/Users/demo/anchor", 200_000_000, isDirectory: true)
        let baseline: [String: Int64] = [
            frameworkPath: 1_570_000_000,
            siblingPath: 300_000_000,
            anchor.id: 200_000_000
        ]

        let deltas = DeltaEngine.computeDeltas(
            current: [bundle, anchor],
            baseline: baseline,
            window: .h24,
            omittedBytes: 100_000_000,
            includeUnchanged: false
        )
        let byId = Dictionary(uniqueKeysWithValues: deltas.map { ($0.id, $0) })

        // Framework rolled into bundle: +10 MB net, zero phantom -1.57 GB deletion
        XCTAssertEqual(byId[bundlePath]?.deltaBytes, 10_000_000)
        XCTAssertEqual(byId[bundlePath]?.isAbsentFromLatestScan, false)
        XCTAssertNil(byId[frameworkPath])

        // Sibling with shared string prefix is NOT collapsed into the bundle
        XCTAssertEqual(byId[siblingPath]?.deltaBytes, -300_000_000)
        XCTAssertEqual(byId[siblingPath]?.isAbsentFromLatestScan, true)
    }

    func testOpaqueBundleRollupSkipsPermissionLimitedAndExpandedPackages() {
        let restrictedPkg = "/Users/demo/Restricted.app"
        let restrictedChild = restrictedPkg + "/Contents/Secret"
        let expandedPkg = "/Users/demo/Expanded.app"
        let expandedCurrentChild = expandedPkg + "/Contents/Live"
        let expandedOldChild = expandedPkg + "/Contents/Old"

        let current = [
            makeItem(restrictedPkg, 1_000_000_000, isDirectory: true),
            makeItem(expandedPkg, 500_000_000, isDirectory: true),
            makeItem(expandedCurrentChild, 400_000_000, isDirectory: false)
        ]
        let baseline: [String: Int64] = [
            restrictedChild: 900_000_000,
            expandedOldChild: 300_000_000
        ]

        let deltas = DeltaEngine.computeDeltas(
            current: current,
            baseline: baseline,
            window: .h24,
            permissionLimitedPaths: [PermissionLimitedEntry(path: restrictedChild, errnoCode: EPERM, isLikelyFDAFixable: true)],
            includeUnchanged: false
        )
        let byId = Dictionary(uniqueKeysWithValues: deltas.map { ($0.id, $0) })

        // Permission-limited descendant stays separate and flagged
        XCTAssertEqual(byId[restrictedChild]?.item.flags.contains(.permissionLimited), true)
        XCTAssertEqual(byId[restrictedChild]?.deltaBytes, -900_000_000)

        // Expanded package (has live child) does not absorb old child
        XCTAssertEqual(byId[expandedOldChild]?.deltaBytes, -300_000_000)
        XCTAssertEqual(byId[expandedOldChild]?.isAbsentFromLatestScan, true)
    }

    // MARK: - Bug B: Tracked regular file never deleted by ENOTDIR or triggers full-rescan loop

    func testTrackedRegularFileChangesDuringScanNeverTriggerENOTDIRDeletionOrFullRescanLoop() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dp-docker-probe-\(UUID().uuidString)", isDirectory: true)
        let dataDir = root.appendingPathComponent("vms/0/data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dockerRaw = dataDir.appendingPathComponent("Docker.raw")
        try Data(repeating: 0x5A, count: 65_536).write(to: dockerRaw)

        let scanner = RecordingFileScanner()
        let watcher = SilentWatcher()
        let volume = StaticVolumeCollector(usedBytes: 100_000_000_000, freeBytes: 50_000_000_000)
        let coordinator = DiskPulseCoordinator(
            volumeCollector: volume,
            scanner: scanner,
            watcher: watcher,
            database: try StorageDatabase(path: ":memory:"),
            scanRoots: [root.path],
            driftRescanCooldown: 0,
            persistenceInterval: 0,
            incrementalScanInterval: 0
        )

        await coordinator.refreshNow()
        let initialFullScans = await scanner.fullScanCount
        XCTAssertEqual(initialFullScans, 1)

        // Simulate repeated Docker.raw size changes across multiple probe ticks
        for step in 1...4 {
            try Data(repeating: UInt8(step), count: 65_536 + step * 16_384).write(to: dockerRaw)
            await coordinator.poll(tick: step * 2)
        }

        // Also send a direct FSEvent for the file path itself
        watcher.emit([dockerRaw.path])
        try await Task.sleep(for: .milliseconds(150))

        let state = await coordinator.currentState
        let scannedTargets = await scanner.scannedTargets
        let finalFullScans = await scanner.fullScanCount

        // Docker.raw must still be present with its updated size, never scanned as a directory, and zero extra full scans
        let item = state?.items.first { $0.path == dockerRaw.path }
        XCTAssertNotNil(item, "Docker.raw must never vanish from ScanIndex")
        XCTAssertEqual(item?.logicalBytes, Int64(65_536 + 4 * 16_384))
        XCTAssertFalse(scannedTargets.contains(dockerRaw.path), "Regular file must never be passed to directory scanner")
        XCTAssertEqual(finalFullScans, 1, "Repeated Docker.raw probes must not trigger drift full rescans")
        await coordinator.stop()
    }

    private func makeItem(
        _ path: String,
        _ bytes: Int64,
        purpose: PurposeCategory = .otherData,
        isDirectory: Bool? = false
    ) -> ClassifiedItem {
        ClassifiedItem(
            id: path,
            name: (path as NSString).lastPathComponent,
            path: path,
            allocatedBytes: bytes,
            logicalBytes: bytes,
            purpose: purpose,
            software: "Test",
            location: "Home",
            cleanup: .unclassified,
            volume: "Data",
            safetyNote: "",
            apfsCaveat: "",
            attribution: ProcessAttribution(confidence: .pathOwner, ownerLabel: "Test"),
            isDirectory: isDirectory
        )
    }
}

private actor RecordingFileScanner: FileScanning {
    private let inner = FastFileScanner()
    private(set) var scannedTargets: [String] = []
    private(set) var fullScanCount = 0

    func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
        scannedTargets.append(options.rootPath)
        if options.parallelize { fullScanCount += 1 }
        return try await inner.scan(options: options, onProgress: onProgress)
    }

    func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        await inner.probeFiles(paths: paths)
    }

    func probeFiles(paths: [String], expectedDevices: [String: Int32]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        await inner.probeFiles(paths: paths, expectedDevices: expectedDevices)
    }
}

private final class SilentWatcher: FileWatching, @unchecked Sendable {
    private var handler: (@Sendable (FileSystemBatchEvent) -> Void)?
    func start(paths: [String], sinceEventId: UInt64?, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void) throws {
        handler = onBatch
    }
    func stop() { handler = nil }
    func emit(_ paths: [String]) {
        handler?(FileSystemBatchEvent(affectedRoots: paths, requiresFullRescan: false, lastEventId: 1, rawEventCount: paths.count))
    }
}

private final class StaticVolumeCollector: VolumeCollecting, @unchecked Sendable {
    let usedBytes: Int64
    let freeBytes: Int64
    init(usedBytes: Int64, freeBytes: Int64) { self.usedBytes = usedBytes; self.freeBytes = freeBytes }
    func collectContainerSnapshot() async throws -> APFSContainerSnapshot {
        APFSContainerSnapshot(containerReference: "disk3", capacityCeilingBytes: usedBytes + freeBytes,
                              capacityInUseBytes: usedBytes, strictFreeBytes: freeBytes,
                              availableImportantBytes: freeBytes, volumes: [])
    }
    func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64) {
        (usedBytes + freeBytes, freeBytes, freeBytes)
    }
}

@MainActor
final class TopMoversUITests: XCTestCase {
    func testOrderingPrioritizesNetDirectionAndPopoverExcludesMissing() {
        let now = Date()
        let grower = makeClassified("/Users/demo/tart.img", name: "disk.img", bytes: 33_000_000_000)
        let shrinker = makeClassified("/Users/demo/swap", name: "APFS · VM", bytes: 9_000_000_000)
        let missing = makeClassified("/Users/demo/old-chrome", name: "Chrome Framework", bytes: 0)
        let accounting = makeClassified("history:outside-baseline", name: "Outside top 500", bytes: 0, purpose: .unattributed)

        let deltas: [DeltaEntry] = [
            DeltaEntry(item: shrinker, window: .h24, deltaBytes: -5_000_000_000, previousBytes: 14_000_000_000),
            DeltaEntry(item: grower, window: .h24, deltaBytes: 3_000_000_000, previousBytes: 230_000_000, isEstimated: true),
            DeltaEntry(item: missing, window: .h24, deltaBytes: -8_000_000_000, previousBytes: 8_000_000_000, isAbsentFromLatestScan: true),
            DeltaEntry(item: accounting, window: .h24, deltaBytes: 10_000_000_000, previousBytes: 0)
        ]

        // Positive net (+40 GB): growers must lead presentMovers and popoverMovers even if shrinker has larger abs(delta)
        let positiveSource = SyntheticMoverSource(now: now, netDelta: 40_000_000_000, items: [grower, shrinker, accounting], deltas: deltas)
        let vm = AppViewModel(source: positiveSource)
        vm.window = .h24

        XCTAssertEqual(vm.presentMovers.map(\.id), [grower.id, shrinker.id])
        XCTAssertEqual(vm.missingMovers.map(\.id), [missing.id])
        XCTAssertEqual(vm.popoverMovers.map(\.id), [grower.id, shrinker.id])
        XCTAssertFalse(vm.popoverMovers.contains { $0.isAbsentFromLatestScan || $0.item.purpose == .unattributed })

        // Filter modes
        vm.moverFilter = .grew
        XCTAssertEqual(vm.filteredMovers.map(\.id), [grower.id])
        vm.moverFilter = .shrank
        XCTAssertEqual(vm.filteredMovers.map(\.id), [shrinker.id])
        vm.moverFilter = .missing
        XCTAssertEqual(vm.filteredMovers.map(\.id), [missing.id])

        // Clicking a grower from popover while filter is .shrank resets filter so it's visible
        vm.moverFilter = .shrank
        vm.selectMoverFromPopover(deltas[1])
        XCTAssertEqual(vm.selectedMover, grower.id)
        XCTAssertEqual(vm.moverFilter, .all)

        // Sort modes
        vm.moverSort = .name
        XCTAssertEqual(vm.presentMovers.map(\.id), [shrinker.id, grower.id])
        vm.moverSort = .onDiskSize
        XCTAssertEqual(vm.presentMovers.map(\.id), [grower.id, shrinker.id])

        // Negative net (-20 GB): shrinkers lead under default largestChange sort
        let negativeSource = SyntheticMoverSource(now: now, netDelta: -20_000_000_000, items: [grower, shrinker, accounting], deltas: deltas)
        let negVM = AppViewModel(source: negativeSource)
        negVM.window = .h24
        XCTAssertEqual(negVM.presentMovers.map(\.id), [shrinker.id, grower.id])
        XCTAssertEqual(negVM.popoverMovers.map(\.id), [shrinker.id, grower.id])
    }

    private func makeClassified(_ path: String, name: String, bytes: Int64, purpose: PurposeCategory = .otherData) -> ClassifiedItem {
        ClassifiedItem(
            id: path, name: name, path: path, allocatedBytes: bytes, logicalBytes: bytes,
            purpose: purpose, software: "Test", location: "Home", cleanup: .unclassified,
            volume: "Data", safetyNote: "", apfsCaveat: "",
            attribution: ProcessAttribution(confidence: .pathOwner, ownerLabel: "Test")
        )
    }
}

@MainActor @Observable
private final class SyntheticMoverSource: DiskPulseDataSource {
    var reportWindow: TimeWindow = .h24
    let snapshot: APFSContainerSnapshot
    let items: [ClassifiedItem]
    let deltas: [TimeWindow: [DeltaEntry]]
    let trendPoints: [TrendPoint]
    let trendAnnotations: [TrendAnnotation] = []
    let alertRules: [AlertRule] = []
    let alertEvents: [AlertEvent] = []
    let coverage = CoverageReport(hasFullDiskAccess: true, attributedFraction: 1, unattributedBytes: 0,
                                  permissionLimitedPaths: [], localSnapshotCount: 0,
                                  datalessPlaceholderCount: 0, hardLinkSavedBytes: 0, lastReconciledAt: Date())
    let watcherHealth: WatcherHealth = .live
    let monitoringMode: MonitoringMode = .readOnly
    let estimatedCPUPercent: Double = 0.2
    let isScanning = false
    let scanProgressText: String? = nil
    let lastError: String? = nil
    let lastSuccessfulScanAt: Date? = Date()
    let baselineElapsedByWindow: [TimeWindow: TimeInterval] = [.h24: 86_400]
    let inventoryRevision = 1

    init(now: Date, netDelta: Int64, items: [ClassifiedItem], deltas: [DeltaEntry]) {
        let startUsed: Int64 = 500_000_000_000
        let endUsed = startUsed + netDelta
        self.snapshot = APFSContainerSnapshot(timestamp: now, containerReference: "disk3",
                                              capacityCeilingBytes: 1_000_000_000_000,
                                              capacityInUseBytes: endUsed,
                                              strictFreeBytes: 1_000_000_000_000 - endUsed,
                                              availableImportantBytes: 1_000_000_000_000 - endUsed, volumes: [])
        self.items = items
        self.deltas = [.h24: deltas]
        self.trendPoints = [
            TrendPoint(timestamp: now.addingTimeInterval(-86_000), usedBytes: startUsed,
                       strictFreeBytes: 1_000_000_000_000 - startUsed,
                       availableImportantBytes: 1_000_000_000_000 - startUsed, vmSwapBytes: 0),
            TrendPoint(timestamp: now, usedBytes: endUsed,
                       strictFreeBytes: 1_000_000_000_000 - endUsed,
                       availableImportantBytes: 1_000_000_000_000 - endUsed, vmSwapBytes: 0)
        ]
    }

    func refreshNow() async {}
    func resetBaseline() async {}
    func updateAlertRule(_ rule: AlertRule) async {}
    func addAlertRule(_ rule: AlertRule) async {}
    func snoozeAlert(ruleId: String, minutes: Int) async {}
    func exportReport(format: String, redactPersonalPaths: Bool, to url: URL) async throws {}
    func fetchDiagnostics() async -> DiagnosticsSnapshot? { nil }
    func setDiagnosticsLogging(_ enabled: Bool) async {}
    func resetDiagnostics() async {}
    func exportDiagnostics(redactPersonalPaths: Bool, to url: URL) async throws {}
    func applyMonitoringSettings(incrementalInterval: TimeInterval, excludedPaths: [String], enableGitInspection: Bool) async {}
}
