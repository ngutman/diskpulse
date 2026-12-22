import Darwin
import Foundation
import XCTest
@testable import DiskPulseCore

private actor TestVolume: VolumeCollecting {
    private var used: Int64 = 20_000_000_000
    private let total: Int64 = 500_000_000_000
    private(set) var fullCount = 0
    private(set) var quickCount = 0

    func grow(by bytes: Int64) { used += bytes }

    func collectContainerSnapshot() async throws -> APFSContainerSnapshot {
        fullCount += 1
        return .init(containerReference: "test", capacityCeilingBytes: total, capacityInUseBytes: used,
                     strictFreeBytes: total - used, availableImportantBytes: total - used, volumes: [
                        .init(id: "test1", name: "Data", role: "Data", mountPoint: "/System/Volumes/Data",
                              capacityConsumedBytes: used - 1_000_000_000),
                        .init(id: "test2", name: "VM", role: "VM", mountPoint: nil, capacityConsumedBytes: 1_000_000_000)
                     ])
    }

    func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64) {
        quickCount += 1
        return (total, total - used, total - used)
    }
}

private final class TestWatcher: FileWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (FileSystemBatchEvent) -> Void)?
    private var startID: UInt64?
    var cursor: UInt64? { lock.withLock { startID } }
    var running: Bool { lock.withLock { handler != nil } }

    func start(paths: [String], sinceEventId: UInt64?, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void) throws {
        lock.withLock {
            startID = sinceEventId
            handler = onBatch
        }
    }

    func stop() { lock.withLock { handler = nil } }

    func send(_ path: String, id: UInt64, full: Bool = false) {
        let callback = lock.withLock { handler }
        callback?(.init(affectedRoots: [path], requiresFullRescan: full, lastEventId: id, rawEventCount: 1))
    }
}

private actor RecordingScanner: FileScanning {
    private(set) var paths: [String] = []
    private(set) var probes: [[String]] = []

    func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
        paths.append(options.rootPath)
        XCTAssertTrue(options.throttleIO)
        return try await FastFileScanner().scan(options: options, onProgress: onProgress)
    }

    func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        probes.append(paths)
        return await FastFileScanner().probeFiles(paths: paths)
    }
}

private struct WaitingScanner: FileScanning {
    let started: XCTestExpectation
    let cancelled: XCTestExpectation

    func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
        started.fulfill()
        do {
            try await Task.sleep(for: .seconds(30))
            throw POSIXError(.ETIMEDOUT)
        } catch is CancellationError {
            cancelled.fulfill()
            throw CancellationError()
        }
    }

    func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        [:]
    }
}

private actor DelayedSampler: ProcessSampling {
    let started: XCTestExpectation
    private var gate: CheckedContinuation<Void, Never>?
    private var first = true

    init(started: XCTestExpectation) { self.started = started }

    func sampleOpenProcesses(forPaths targetPaths: [String]) async -> [String: ProcessAttribution] {
        if first {
            first = false
            await withCheckedContinuation { continuation in
                gate = continuation
                started.fulfill()
            }
        }
        return [:]
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}

final class CoordinatorIntegrationTests: XCTestCase {
    private func waitForState(_ coordinator: DiskPulseCoordinator,
                              where matches: (CoordinatorSnapshotState) -> Bool) async throws -> CoordinatorSnapshotState {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if let state = await coordinator.currentState, !state.isScanning, matches(state) { return state }
            try await Task.sleep(for: .milliseconds(20))
        }
        let message = await coordinator.lastError ?? "No matching snapshot"
        throw NSError(domain: "CoordinatorIntegrationTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func testCleanupRefreshesOnlyAffectedFoldersAndAPFS() async throws {
        actor VirtualScanner: FileScanning {
            var calls = [String]()
            let home = NSHomeDirectory()
            func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
                calls.append(options.rootPath)
                if calls.count > 1 { XCTAssertTrue(options.shallowDirectFilesOnly) }
                let nodes = calls.count == 1 ? [
                    ScannedNode(path: home + "/Downloads/Old.pkg", displayName: "Old.pkg",
                                allocatedBytes: 4096, logicalBytes: 7, isDirectory: false),
                    ScannedNode(path: home + "/Downloads/Keep", displayName: "Keep",
                                allocatedBytes: 4096, logicalBytes: 7)
                ] : []
                return .init(startedAt: .now, completedAt: .now, rootPath: options.rootPath, nodes: nodes,
                             totalAllocatedBytes: Int64(nodes.count * 4096), totalLogicalBytes: Int64(nodes.count * 7))
            }
            func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] { [:] }
        }
        let scanner = VirtualScanner()
        let volume = TestVolume()
        let home = NSHomeDirectory()
        let coordinator = DiskPulseCoordinator(volumeCollector: volume, scanner: scanner, watcher: TestWatcher(),
            database: try StorageDatabase(path: ":memory:"), scanRoots: [home], incrementalScanInterval: 3600)
        await coordinator.refreshNow()
        let before = await volume.fullCount
        let file = CleanupFile(category: .installers, path: "~/Downloads/Old.pkg", bytes: 4096, modified: .now)
        await coordinator.refreshAfterCleanup([file, file])
        let state = try await waitForState(coordinator) { state in
            !state.items.contains { $0.path == home + "/Downloads/Old.pkg" }
        }
        XCTAssertTrue(state.items.contains { $0.path == home + "/Downloads/Keep" })
        let calls = await scanner.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(Set(calls.dropFirst()), [home + "/Downloads", home + "/.Trash"])
        let polls = await volume.fullCount
        XCTAssertGreaterThan(polls, before)
        await coordinator.stop()
    }

    func testLiveFileGrowthAlertReportAndStop() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("watched.bin")
        try Data(repeating: 1, count: 4096).write(to: file)
        let db = try StorageDatabase(path: ":memory:")
        let coordinator = DiskPulseCoordinator(volumeCollector: TestVolume(), database: db, scanRoots: [root.path])
        let stream = await coordinator.states()
        await coordinator.start()
        let initial = try await waitForState(coordinator) { $0.coverage.lastReconciledAt != nil }
        XCTAssertEqual(initial.monitoringMode, .readOnly)
        XCTAssertEqual(initial.watcherHealth, .live)
        XCTAssertEqual(try db.loadAlertRules(), AlertEngine.defaultRules)
        XCTAssertEqual(initial.items.filter { $0.name == "Data volume difference" }.count, 1)
        XCTAssertEqual(initial.items.filter { $0.id == "volume:test2" }.count, 1)
        XCTAssertEqual(initial.items.reduce(0) { $0 + $1.allocatedBytes }, initial.container.capacityInUseBytes)
        let before = try XCTUnwrap(initial.items.first { $0.path == file.path })
        var rule = AlertRule(id: "watched", title: "Test budget", kind: .pathBudget,
                             thresholdBytes: 1_000_000, targetMatch: file.path)
        await coordinator.addAlertRule(rule)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 2, count: 2_000_000))
        try handle.close()
        let grown = try await waitForState(coordinator) { state in
            state.alertEvents.contains { $0.ruleId == rule.id && $0.isActive }
        }
        let after = try XCTUnwrap(grown.items.first { $0.path == file.path })
        XCTAssertEqual(after.logicalBytes - before.logicalBytes, 2_000_000)
        XCTAssertGreaterThanOrEqual(after.allocatedBytes - before.allocatedBytes, 1_990_000)
        for window in TimeWindow.allCases {
            let change = try XCTUnwrap(grown.deltasByWindow[window]?.first { $0.id == file.path })
            XCTAssertEqual(change.deltaBytes, after.allocatedBytes - before.allocatedBytes)
            XCTAssertEqual(change.previousBytes, before.allocatedBytes)
        }
        XCTAssertGreaterThan(try XCTUnwrap(db.loadLastFSEventId()), 0)
        XCTAssertEqual(try db.loadCurrentItems(), grown.items)
        XCTAssertEqual(try db.loadRecentAlertEvents(limit: 1).first?.ruleId, rule.id)
        let export = await coordinator.exportReport(format: .json, redactPersonalPaths: true, window: .m15)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: export) as? [String: Any])
        XCTAssertEqual(report["window"] as? String, "15m")
        XCTAssertFalse(String(decoding: export, as: UTF8.self).contains(file.path))
        rule.thresholdBytes = 10_000_000
        await coordinator.updateAlertRule(rule)
        XCTAssertEqual(try db.loadRecentAlertEvents(limit: 1).first?.isActive, false)
        await coordinator.snoozeAlert(ruleId: rule.id, minutes: 30)
        XCTAssertGreaterThan(try XCTUnwrap(db.loadAlertRules().last?.snoozedUntil), Date())
        await coordinator.stop()
        var last: CoordinatorSnapshotState?
        for await state in stream { last = state }
        XCTAssertEqual(last?.watcherHealth, .idle)
        XCTAssertEqual(last?.isScanning, false)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [file.lastPathComponent])
    }

    func testResumeCursorSubtreeAttributionAndDroppedEvents() async throws {
        let root = try temporaryDirectory()
        let subdir = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: false)
        let file = subdir.appendingPathComponent("growing")
        let other = root.appendingPathComponent("sibling")
        try Data(repeating: 1, count: 4096).write(to: other)
        try Data(repeating: 1, count: 4096).write(to: file)
        let db = try StorageDatabase(path: ":memory:")
        try db.saveLastFSEventId(99)
        let watcher = TestWatcher()
        let scanner = RecordingScanner()
        let coordinator = DiskPulseCoordinator(volumeCollector: TestVolume(), scanner: scanner, watcher: watcher,
                                               database: db, scanRoots: [root.path])
        await coordinator.start()
        _ = try await waitForState(coordinator) { $0.coverage.lastReconciledAt != nil }
        XCTAssertEqual(watcher.cursor, 99)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let block = Data(repeating: 2, count: 1_000_000)
        for _ in 0..<51 { try handle.write(contentsOf: block) }
        watcher.send(subdir.path, id: 100)
        let state = try await waitForState(coordinator) { $0.items.contains { $0.path == file.path && $0.logicalBytes == 51_000_000 } }
        let observed = try XCTUnwrap(state.items.first { $0.path == file.path })
        XCTAssertEqual(observed.attribution.confidence, .observedOpen)
        XCTAssertEqual(observed.attribution.pid, getpid())
        XCTAssertEqual(state.items.first { $0.path == other.path }?.logicalBytes, 4096)
        XCTAssertEqual(try db.loadLastFSEventId(), 100)
        let paths = await scanner.paths
        XCTAssertEqual(paths, [root.path, subdir.path])
        try FileManager.default.removeItem(at: other)
        watcher.send(subdir.path, id: 101, full: true)
        _ = try await waitForState(coordinator) { !$0.items.contains { $0.path == other.path } }
        let rescans = await scanner.paths
        XCTAssertEqual(rescans.last, root.path)
        XCTAssertEqual(try db.loadLastFSEventId(), 101)
        await coordinator.stop()
        XCTAssertFalse(watcher.running)
    }

    func testFileHintsRequireCurrentChangesAndStayInMemory() async throws {
        struct TrackedFile: FileScanning, ProcessSampling {
            let path = "/Users/demo/build/image"
            let stale: Bool

            func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
                let file = ScannedNode(path: path, displayName: "image", allocatedBytes: 1_000_000_000,
                                       logicalBytes: 1_000_000_000, isDirectory: false)
                return .init(startedAt: .now, completedAt: .now, rootPath: options.rootPath,
                             nodes: [file], trackedLargeMutableFiles: [file],
                             totalAllocatedBytes: file.allocatedBytes, totalLogicalBytes: file.logicalBytes)
            }

            func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
                [path: (6_000_000_000, 6_000_000_000, stale ? .distantPast : .now)]
            }

            func sampleOpenProcesses(forPaths paths: [String]) async -> [String: ProcessAttribution] {
                [path: .init(confidence: .observedOpen, processName: "Editor", ownerLabel: "Editor", observedAt: .now)]
            }
        }

        for stale in [true, false] {
            let file = TrackedFile(stale: stale)
            let volume = TestVolume()
            let db = try StorageDatabase(path: ":memory:")
            let coordinator = DiskPulseCoordinator(volumeCollector: volume, scanner: file, watcher: TestWatcher(),
                                                   processSampler: file, database: db, scanRoots: ["/Users/demo/build"])
            await coordinator.refreshNow()
            await volume.grow(by: 5_000_000_000)
            await coordinator.poll(tick: 2)
            let state = await coordinator.currentState
            XCTAssertEqual(state?.items.first { $0.path == file.path }?.attribution.processName, "Editor")
            await volume.grow(by: 5_000_000_000)
            await coordinator.poll(tick: 3)
            let updated = await coordinator.currentState
            XCTAssertEqual(updated?.annotationsByWindow[.m15]?.last?.label,
                           stale ? "Storage growth" : "File open in Editor (+5.0 GB)")
            await coordinator.stop()
            let notes = try db.loadTrendAnnotations(window: .m15, now: .now)
            XCTAssertEqual(notes.map(\.label), ["Storage growth", "Storage growth"])
        }
    }

    func testQuickPollMutableFileDriftAndAnnotations() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("Docker.raw")
        try Data(repeating: 1, count: 4096).write(to: file)
        let db = try StorageDatabase(path: ":memory:")
        let volume = TestVolume()
        let scanner = RecordingScanner()
        let coordinator = DiskPulseCoordinator(volumeCollector: volume, scanner: scanner, watcher: TestWatcher(),
                                               database: db, scanRoots: [root.path])
        await coordinator.refreshNow()
        try Data(repeating: 2, count: 2_000_000).write(to: file)
        await volume.grow(by: 2_500_000_000)
        await coordinator.poll(tick: 1)
        await coordinator.poll(tick: 2)
        let probes = await scanner.probes
        XCTAssertEqual(probes, [[file.path]])
        let probed = await coordinator.currentState
        XCTAssertEqual(probed?.items.first { $0.path == file.path }?.logicalBytes, 2_000_000)
        XCTAssertEqual(probed?.annotationsByWindow[.m15]?.last?.deltaBytes, 2_500_000_000)
        let beforeDrift = await scanner.paths
        XCTAssertEqual(beforeDrift.count, 1)
        await coordinator.poll(tick: 3)
        _ = try await waitForState(coordinator) { state in
            state.coverage.lastReconciledAt != probed?.coverage.lastReconciledAt
        }
        let afterDrift = await scanner.paths
        XCTAssertEqual(afterDrift.count, 2)
        await volume.grow(by: -2_000_000_000)
        await coordinator.poll(tick: 4)
        let quick = await volume.quickCount
        let full = await volume.fullCount
        XCTAssertEqual(quick, 4)
        // Full snapshot runs on initial scan, >=100 MB quickShift on tick 1, drift rescan, and >=100 MB quickShift on tick 4.
        XCTAssertEqual(full, 4)
        let marks = try db.loadTrendAnnotations(window: .h2, now: Date())
        XCTAssertEqual(marks.map(\.isPositiveGrowth), [true, false])
        XCTAssertEqual(marks.last?.deltaBytes, -2_000_000_000)
        XCTAssertEqual(marks.map(\.usedBytes), [22_500_000_000, 20_500_000_000])
        await coordinator.stop()
    }

    func testCachedStateReplaysBeforeReconciliationAndRestarts() async throws {
        let root = try temporaryDirectory()
        let db = try StorageDatabase(path: ":memory:")
        let past = Date().addingTimeInterval(-60)
        let volume = TestVolume()
        let sample = try await volume.collectContainerSnapshot()
        try db.saveContainerSample(sample)
        let cached = RuleEngine().classify(node: .init(path: root.path, displayName: "Cached",
                                                       allocatedBytes: 1000, logicalBytes: 1000))
        try db.saveCurrentItems([cached])
        let rule = AlertRule(id: "custom", title: "Custom", kind: .lowFreeSpace, thresholdBytes: 100)
        try db.saveAlertRules([rule])
        let mark = TrendAnnotation(timestamp: past, label: "Earlier", deltaBytes: -10, isPositiveGrowth: false)
        try db.saveTrendAnnotation(mark)
        let watcher = TestWatcher()
        let coordinator = DiskPulseCoordinator(volumeCollector: volume, watcher: watcher, database: db, scanRoots: [root.path])
        var stream = await coordinator.states().makeAsyncIterator()
        await coordinator.start()
        let first = await stream.next()
        XCTAssertEqual(first?.items, [cached])
        XCTAssertEqual(first?.isScanning, true)
        XCTAssertEqual(first?.alertRules, [rule])
        XCTAssertEqual(first?.annotationsByWindow[.m15], [mark])
        XCTAssertEqual(first?.trendPointsByWindow[.m15]?.first?.usedBytes, sample.capacityInUseBytes)
        _ = try await waitForState(coordinator) { $0.coverage.lastReconciledAt != nil }
        await coordinator.stop()
        XCTAssertFalse(watcher.running)
        await coordinator.refreshNow()
        XCTAssertTrue(watcher.running)
        let current = await coordinator.currentState
        XCTAssertEqual(current?.watcherHealth, .live)
        XCTAssertEqual(current?.alertRules, [rule])
        await coordinator.stop()
    }

    func testStopCancelsActiveScanAndFinishesStream() async throws {
        let root = try temporaryDirectory()
        let watcher = TestWatcher()
        let db = try StorageDatabase(path: ":memory:")
        let scanner = WaitingScanner(started: expectation(description: "Scan began"),
                                     cancelled: expectation(description: "Scan cancelled"))
        let coordinator = DiskPulseCoordinator(volumeCollector: TestVolume(), scanner: scanner, watcher: watcher,
                                               database: db, scanRoots: [root.path])
        let stream = await coordinator.states()
        await coordinator.start()
        await fulfillment(of: [scanner.started], timeout: 2)
        let scanning = await coordinator.currentState
        XCTAssertEqual(scanning?.isScanning, true)
        XCTAssertNotNil(scanning?.scanProgressText)
        await coordinator.stop()
        await fulfillment(of: [scanner.cancelled], timeout: 2)
        XCTAssertFalse(watcher.running)
        var final: CoordinatorSnapshotState?
        for await state in stream { final = state }
        XCTAssertEqual(final?.watcherHealth, .idle)
        XCTAssertNil(final?.scanProgressText)
        XCTAssertTrue(try db.loadCurrentItems().isEmpty)
    }

    func testDelayedProbeCannotOverwriteNewerScan() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("growing")
        try Data(repeating: 1, count: 4096).write(to: file)
        let db = try StorageDatabase(path: ":memory:")
        let started = expectation(description: "Sampling the probe's growth")
        let sampler = DelayedSampler(started: started)
        let coordinator = DiskPulseCoordinator(volumeCollector: TestVolume(), watcher: TestWatcher(),
                                               processSampler: sampler, database: db, scanRoots: [root.path])
        await coordinator.refreshNow()
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let block = Data(repeating: 2, count: 1_000_000)
        for _ in 0..<51 { try handle.write(contentsOf: block) }
        let poll = Task { await coordinator.poll(tick: 2) }
        await fulfillment(of: [started], timeout: 2)
        do {
            try handle.truncate(atOffset: 8192)
            await coordinator.refreshNow()
        } catch {
            await sampler.release()
            throw error
        }
        await sampler.release()
        await poll.value
        let state = await coordinator.currentState
        XCTAssertEqual(state?.items.first { $0.path == file.path }?.logicalBytes, 8192)
        XCTAssertEqual(try db.loadCurrentItems().first { $0.path == file.path }?.logicalBytes, 8192)
        await coordinator.stop()
    }
}

private actor ControlledScanner: FileScanning {
    let failures: Int
    let blocked: XCTestExpectation?
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var attempts = 0
    private(set) var probeCount = 0
    private(set) var delays: [Duration] = []

    init(failures: Int = 0, blocked: XCTestExpectation? = nil) {
        self.failures = failures
        self.blocked = blocked
    }

    func retry(_ duration: Duration) async throws {
        delays.append(duration)
        if failures == 1 { try await Task.sleep(for: .milliseconds(200)) }
    }

    func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
        attempts += 1
        if attempts <= failures { throw POSIXError(.EIO) }
        if attempts == 2, let blocked {
            await withCheckedContinuation { gate = $0; blocked.fulfill() }
        }
        return try await FastFileScanner().scan(options: options, onProgress: onProgress)
    }

    func release() { gate?.resume(); gate = nil }

    func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        probeCount += 1
        return await FastFileScanner().probeFiles(paths: paths)
    }
}

extension CoordinatorIntegrationTests {
    func testStartupFailureRetriesWithTelemetryAndYoungBaseline() async throws {
        let root = try temporaryDirectory()
        let database = try StorageDatabase(path: ":memory:")
        try database.saveBucketSnapshot(timestamp: Date().addingTimeInterval(-720), items: [])
        let scanner = ControlledScanner(failures: 1)
        let volume = TestVolume()
        let coordinator = DiskPulseCoordinator(volumeCollector: volume, scanner: scanner, watcher: TestWatcher(),
            database: database, scanRoots: [root.path], retrySleep: scanner.retry)
        await coordinator.refreshNow()
        let failed = await coordinator.currentState
        XCTAssertEqual(failed?.watcherHealth, .idle)
        XCTAssertNotNil(failed?.lastError)
        XCTAssertNil(failed?.lastSuccessfulScanAt)
        await volume.grow(by: 6_000_000_000)
        await coordinator.poll(tick: 1)
        let updated = await coordinator.currentState
        XCTAssertEqual(updated?.container.capacityInUseBytes, 26_000_000_000)
        XCTAssertEqual(updated?.alertEvents.first?.ruleId, "growth")
        let healthy = try await waitForState(coordinator) { $0.watcherHealth == .live }
        XCTAssertNotNil(healthy.lastSuccessfulScanAt)
        XCTAssertNil(healthy.lastError)
        XCTAssertEqual(try XCTUnwrap(healthy.baselineElapsedByWindow[.d7]), 720, accuracy: 3)
        let delays = await scanner.delays
        XCTAssertEqual(delays, [.seconds(15)])
        await coordinator.stop()
    }

    func testPersistentStartupFailureStopsAfterFiveAttempts() async throws {
        let scanner = ControlledScanner(failures: 10)
        let coordinator = DiskPulseCoordinator(volumeCollector: TestVolume(), scanner: scanner, watcher: TestWatcher(),
            database: try StorageDatabase(path: ":memory:"), scanRoots: ["/unused"], retrySleep: scanner.retry)
        await coordinator.start()
        let deadline = ContinuousClock.now + .seconds(2)
        while await scanner.attempts < 5 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let failed = try await waitForState(coordinator) { $0.lastError != nil }
        XCTAssertEqual(failed.watcherHealth, .idle)
        let delays = await scanner.delays
        let attempts = await scanner.attempts
        XCTAssertEqual(delays, [.seconds(15), .seconds(30), .seconds(60), .seconds(60)])
        XCTAssertEqual(attempts, 5)
        await coordinator.stop()
    }

    func testDatabaseFailureSurvivesSuccessfulScan() async throws {
        let root = try temporaryDirectory()
        let coordinator = DiskPulseCoordinator(volumeCollector: TestVolume(), watcher: TestWatcher(),
            scanRoots: [root.path], databasePath: root.path)
        await coordinator.refreshNow()
        let state = await coordinator.currentState
        XCTAssertNotNil(state?.lastSuccessfulScanAt)
        XCTAssertNotNil(state?.lastError)
        await coordinator.stop()
    }

    func testProbeUpdatesWhileFullWalkIsBlocked() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("mutable")
        try Data(repeating: 1, count: 4096).write(to: file)
        let blocked = expectation(description: "second full scan blocked")
        let scanner = ControlledScanner(blocked: blocked)
        let volume = TestVolume()
        let coordinator = DiskPulseCoordinator(volumeCollector: volume, scanner: scanner, watcher: TestWatcher(),
            database: try StorageDatabase(path: ":memory:"), scanRoots: [root.path])
        await coordinator.refreshNow()
        let refresh = Task { await coordinator.refreshNow() }
        await fulfillment(of: [blocked], timeout: 2)
        try Data(repeating: 2, count: 16384).write(to: file)
        await volume.grow(by: 1234)
        await coordinator.poll(tick: 2)
        let probing = await coordinator.currentState
        let count = await scanner.probeCount
        XCTAssertEqual(count, 1)
        XCTAssertEqual(probing?.isScanning, true)
        XCTAssertEqual(probing?.container.capacityInUseBytes, 20_000_001_234)
        XCTAssertEqual(probing?.items.first { $0.path == file.path }?.logicalBytes, 16384)
        await scanner.release()
        await refresh.value
        await coordinator.stop()
    }

    func testNewLinkInSiblingAndOwnerRemovalDoNotRescanVolume() async throws {
        let root = try temporaryDirectory()
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        for dir in [a, b] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        let file = a.appendingPathComponent("original")
        let copy = b.appendingPathComponent("copy")
        try Data(repeating: 1, count: 16384).write(to: file)
        var st = stat()
        XCTAssertEqual(lstat(file.path, &st), 0)
        let physical = Int64(st.st_blocks) * 512
        let watcher = TestWatcher()
        let scanner = RecordingScanner()
        let coordinator = DiskPulseCoordinator(volumeCollector: TestVolume(), scanner: scanner, watcher: watcher,
            database: try StorageDatabase(path: ":memory:"), scanRoots: [root.path])
        await coordinator.refreshNow()
        XCTAssertEqual(link(file.path, copy.path), 0)
        watcher.send(b.path, id: 1)
        let linked = try await waitForState(coordinator) { $0.coverage.hardLinkSavedBytes == physical }
        func total(_ state: CoordinatorSnapshotState) -> Int64 {
            state.items.filter { $0.path.hasPrefix(root.path) }.reduce(0) { $0 + $1.allocatedBytes }
        }
        XCTAssertEqual(total(linked), physical)
        watcher.send(b.path, id: 2)
        let repeated = try await waitForState(coordinator) { $0.lastSuccessfulScanAt != linked.lastSuccessfulScanAt }
        XCTAssertEqual(total(repeated), physical)
        XCTAssertEqual(repeated.coverage.hardLinkSavedBytes, physical)
        try FileManager.default.removeItem(at: file)
        watcher.send(a.path, id: 3)
        let removed = try await waitForState(coordinator) { $0.coverage.hardLinkSavedBytes == 0 }
        XCTAssertEqual(total(removed), physical)
        let paths = await scanner.paths
        XCTAssertEqual(paths, [root.path, b.path, b.path, a.path])
        await coordinator.stop()
    }
}

extension CoordinatorIntegrationTests {
    func testExpiredProcessIsRemovedBeforeCachedInventoryIsPublished() async throws {
        let root = try temporaryDirectory()
        let database = try StorageDatabase(path: ":memory:")
        let volume = TestVolume()
        try database.saveContainerSample(try await volume.collectContainerSnapshot())
        let cached = RuleEngine().classify(node: .init(path: root.path, displayName: "Cached",
            allocatedBytes: 8000, logicalBytes: 8000), observedProcess: .init(confidence: .observedOpen,
                processName: "stale", pid: 123, ownerLabel: "stale", observedAt: Date().addingTimeInterval(-601)))
        try database.saveCurrentItems([cached])
        let coordinator = DiskPulseCoordinator(volumeCollector: volume, scanner: ControlledScanner(failures: 1),
            watcher: TestWatcher(), database: database, scanRoots: [root.path])
        var states = await coordinator.states().makeAsyncIterator()
        await coordinator.start()
        let first = await states.next()
        XCTAssertEqual(first?.items.first?.attribution.confidence, .pathOwner)
        XCTAssertNil(first?.items.first?.attribution.pid)
        await coordinator.stop()
    }
}
