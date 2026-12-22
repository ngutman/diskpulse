import Darwin
import Foundation
import SQLite3
import XCTest
@testable import DiskPulseCore

final class CoreRegressionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ id: String, _ bytes: Int64) -> ClassifiedItem {
        RuleEngine().classify(node: ScannedNode(path: id, displayName: id, allocatedBytes: bytes, logicalBytes: bytes))
    }

    private func point(_ age: Double, _ used: Int64) -> TrendPoint {
        TrendPoint(timestamp: now.addingTimeInterval(-age), usedBytes: used, strictFreeBytes: 100, availableImportantBytes: 100)
    }

    func testClonesDoNotTriggerPhysicalBurnAndOverlapStaysSigned() throws {
        let container = DiskPulseFixtures.container(now: now)
        let used = container.capacityInUseBytes
        let files = [item("/clone", used + 10_000_000_000)]
        let changes = DeltaEngine.computeDeltas(current: files, baseline: ["/clone": used], window: .h1)
        func alerts(_ history: [TrendPoint]) -> [AlertEvent] {
            AlertEngine().evaluate(rules: AlertEngine.defaultRules, container: container, items: files,
                deltasByWindow: [.h1: changes], recentEvents: [], now: now, trendPointsByWindow: [.h1: history])
        }
        XCTAssertTrue(alerts([]).isEmpty)
        XCTAssertTrue(alerts([point(3600, used), point(0, used)]).isEmpty)
        XCTAssertEqual(alerts([point(3600, used - 6_000_000_000)]).first?.observedBytes, 6_000_000_000)
        let row = RuleEngine().makeReconciliationItem(unattributedBytes: -10_000_000_000)
        XCTAssertEqual(row.name, "APFS shared-block overlap")
        XCTAssertTrue(row.apfsCaveat.contains("clones") && row.apfsCaveat.contains("hard links"))
        XCTAssertEqual(files[0].allocatedBytes + row.allocatedBytes, used)
        let report = DeltaEngine.computeCoverage(container: container, items: files + [row], permissionLimited: [],
            datalessCount: 0, hardLinkSavedBytes: 0, hasFDA: true, lastReconciledAt: now)
        XCTAssertEqual(report.unattributedBytes, -10_000_000_000)
        XCTAssertGreaterThan(report.attributedFraction, 1)
    }

    func testYoungHistoryRequiresSixHoursAndUsesActualElapsed() {
        let changes = DeltaEngine.computeDeltas(current: [item("/big", 9000)], baseline: ["/big": 10], window: .d7)
        func metrics(_ age: Double) -> TrendMetrics {
            DeltaEngine.computeTrendMetrics(trendPoints: [point(0, 110), point(8 * 86400, 0), point(age, 100)],
                deltas7d: changes, strictFreeBytes: 100)
        }
        XCTAssertNil(metrics(21599).estimatedRunwayDays)
        XCTAssertEqual(metrics(21600).estimatedRunwayDays, 2.5)
        XCTAssertEqual(metrics(43200).estimatedRunwayDays, 5)
        XCTAssertEqual(metrics(43200).netChangeBytes, 10)
    }

    func testHomeAndFilesystemBudgetsMatchWholeComponents() {
        let files = [item("~/one", 10), item("/System/Volumes/Data" + NSHomeDirectory() + "/two", 20),
                     item("/outside", 40), item("/Users/another-user/name", 80)]
        let rules = ["~", "~/", "/"].map {
            AlertRule(id: $0, title: $0, kind: .pathBudget, thresholdBytes: 1, targetMatch: $0)
        }
        let events = AlertEngine().evaluate(rules: rules, container: DiskPulseFixtures.container(now: now),
            items: files, deltasByWindow: [:], recentEvents: [], now: now)
        XCTAssertEqual(events.map(\.observedBytes), [30, 30, 150])
    }

    func testAbsentRowsReconcileGroupsAndRedactedExports() throws {
        let current = [item("/today", 120)]
        let changes = DeltaEngine.computeDeltas(current: current, baseline: ["/today": 100, "/missing": 50], window: .h2)
        let absent = try XCTUnwrap(changes.first { $0.id == "/missing" })
        XCTAssertEqual(absent.item.cleanup, .unclassified)
        XCTAssertEqual(absent.item.allocatedBytes, 0)
        XCTAssertEqual(absent.deltaBytes, -50)
        for dimension in ExploreDimension.allCases {
            XCTAssertEqual(DeltaEngine.groupItems(changes, dimension: dimension).reduce(0) { $0 + $1.deltaBytes }, -30)
        }
        func report(_ format: ReportFormat, redact: Bool) -> String {
            ReportExporter.exportString(container: DiskPulseFixtures.container(now: now), items: current, deltas: changes,
                coverage: DiskPulseFixtures.coverage(now: now), window: .h2, format: format, redactPersonalPaths: redact)
        }
        let json = report(.json, redact: true)
        XCTAssertFalse(json.contains("missing"))
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let rows = try XCTUnwrap(data["items"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.compactMap { $0["deltaBytes"] as? Int }.reduce(0, +), -30)
        XCTAssertEqual(data["netChangeBytes"] as? Int, -30)
        XCTAssertTrue(report(.markdown, redact: false).contains("/missing"))
        XCTAssertFalse(report(.markdown, redact: true).contains("/missing"))
    }

    func testGitInspectionRequiresOptIn() throws {
        let home = try temporaryDirectory()
        let project = home.appendingPathComponent("projects/example")
        let git = project.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("ref: refs/heads/proof\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        let node = ScannedNode(path: project.path, displayName: "example", allocatedBytes: 0, logicalBytes: 0)
        XCTAssertNil(RuleEngine(homeDirectory: home.path).classify(node: node).gitMetadata)
        XCTAssertEqual(RuleEngine(homeDirectory: home.path, enableGitContentInspection: true)
            .classify(node: node).gitMetadata?.branchName, "proof")
    }

    func testVersionCompactionSnapshotLimitAndMovingBaselineCache() throws {
        let path = try temporaryDirectory().appendingPathComponent("history.sqlite").path
        let db = try StorageDatabase(path: path)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(connection) }
        func scalar(_ sql: String) -> Int32 {
            var query: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(connection, sql, -1, &query, nil), SQLITE_OK)
            defer { sqlite3_finalize(query) }
            XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
            return sqlite3_column_int(query, 0)
        }
        XCTAssertEqual(scalar("PRAGMA user_version"), 1)
        let first = now.addingTimeInterval(-900)
        try db.saveBucketSnapshot(timestamp: first, items: (1...520).map { item("/\($0)", Int64($0)) })
        let top = try db.loadBaselineWithTimestamp(window: .m15, now: now)
        XCTAssertEqual(top.timestamp, first)
        XCTAssertEqual(top.bytesById.count, 500)
        let omitted = try XCTUnwrap(db.loadOmittedBucketBytes(at: first))
        XCTAssertEqual(omitted, 210)
        let current = (1...520).map { item("/\($0)", Int64($0)) }
        let firstScan = DeltaEngine.computeDeltas(current: current, baseline: top.bytesById, window: .m15, omittedBytes: omitted)
        XCTAssertTrue(firstScan.allSatisfy { $0.deltaBytes == 0 })
        let afterDeletion = DeltaEngine.computeDeltas(current: Array(current.dropFirst(10)), baseline: top.bytesById,
                                                       window: .m15, omittedBytes: omitted)
        XCTAssertEqual(afterDeletion.reduce(0) { $0 + $1.deltaBytes }, -55)
        XCTAssertNil(top.bytesById["/20"])
        XCTAssertEqual(top.bytesById["/21"], 21)
        try db.saveBucketSnapshot(timestamp: first, items: [item("/changed", 8)])
        XCTAssertEqual(try db.loadBaselineBytes(window: .m15, now: now), ["/changed": 8])
        try db.saveBucketSnapshot(timestamp: first.addingTimeInterval(1), items: [item("/next", 9)])
        XCTAssertEqual(try db.loadBaselineBytes(window: .m15, now: now), ["/changed": 8])
        XCTAssertEqual(try db.loadBaselineBytes(window: .m15, now: now.addingTimeInterval(1)), ["/next": 9])
        for age in [2, 10, 91] {
            for offset in [1, 2, 1900, 21601] {
                let stamp = now.addingTimeInterval(Double(-age * 86400 + offset))
                try db.saveBucketSnapshot(timestamp: stamp, items: [item("/age", Int64(offset))])
            }
        }
        try db.compactOldSamples(now: now)
        // Two raw, three half-hour observations, two six-hour observations.
        XCTAssertEqual(scalar("SELECT COUNT(*) FROM bucket_history"), 7)
        XCTAssertEqual(try db.loadBaselineBytes(window: .d30, now: now), ["/age": 1900])
        try db.compactOldSamples(now: now.addingTimeInterval(100 * 86400))
        XCTAssertTrue(try db.loadBaselineBytes(window: .m15, now: now).isEmpty)
    }

    func testUnversionedBucketDatabaseMigratesWithoutLosingHistory() throws {
        let path = try temporaryDirectory().appendingPathComponent("legacy.sqlite").path
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &connection), SQLITE_OK)
        let sql = """
            CREATE TABLE bucket_history (timestamp REAL PRIMARY KEY, payload BLOB NOT NULL) WITHOUT ROWID;
            INSERT INTO bucket_history VALUES (1800000000, CAST('{"/legacy":17}' AS BLOB));
            """
        XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)
        for _ in 0..<2 {
            let db = try StorageDatabase(path: path)
            XCTAssertEqual(try db.loadBaselineBytes(window: .d7, now: now), ["/legacy": 17])
            XCTAssertNil(try db.loadOmittedBucketBytes(at: now))
        }
    }

    func testDeepBurstsRespectWatchBoundaries() {
        let root = "/System/Volumes/Data"
        let project = root + "/Users/someone/projects/demo/.build"
        let cache = root + "/Users/someone/Library/Caches/com.example"
        let paths = (0...40).flatMap { [project + "/\($0)/objects", cache + "/\($0)"] }
        XCTAssertEqual(BurstCoalescer.coalesce(paths, watchedRoots: [root]), [cache, project])
        XCTAssertEqual(BurstCoalescer.coalesce(paths, watchedRoots: [project, cache]), [cache, project])
    }

    func testScannerRetriesOnlyInterruptedSystemCalls() throws {
        var attempts = 0
        let fd = try retryInterrupted {
            attempts += 1
            errno = EINTR
            return attempts < 3 ? -1 : 0
        }
        XCTAssertEqual(fd, 0)
        XCTAssertEqual(attempts, 3)

        attempts = 0
        let failure = try retryInterrupted {
            attempts += 1
            errno = EACCES
            return -1
        }
        XCTAssertEqual(failure, -1)
        XCTAssertEqual(errno, EACCES)
        XCTAssertEqual(attempts, 1)
    }

    func testInterruptedCallHonorsCancellation() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try retryInterrupted {
                errno = EINTR
                return -1
            }
        }
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testWorkerCountReservesDescriptorHeadroom() {
        XCTAssertEqual(FastFileScanner.workerCount(processors: 14, openFiles: 256), 4)
        XCTAssertEqual(FastFileScanner.workerCount(processors: 14, openFiles: 128), 2)
        XCTAssertEqual(FastFileScanner.workerCount(processors: 14, openFiles: 1024), 6)
        XCTAssertEqual(FastFileScanner.workerCount(processors: 8, openFiles: 1024), 4)
    }

    func testDirectHardLinkKeepsPriorityOverChildRow() async throws {
        let root = try temporaryDirectory()
        let store = root.appendingPathComponent("store")
        let child = store.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let file = store.appendingPathComponent("direct")
        try Data(repeating: 1, count: 12288).write(to: file)
        try Data(repeating: 2, count: 12288).write(to: child.appendingPathComponent("pad"))
        try FileManager.default.linkItem(at: file, to: child.appendingPathComponent("copy"))
        var st = stat()
        XCTAssertEqual(lstat(file.path, &st), 0)
        let bytes = Int64(st.st_blocks) * 512
        let scanner = FastFileScanner()
        for depth in [0, 12] {
            var options = FileScanOptions(rootPath: root.path, maxDetailDepth: depth, minSeparateNodeBytes: bytes + 1)
            options.retainInodes = true
            options.parallelize = false
            let serial = try await scanner.scan(options: options)
            options.parallelize = true
            let parallel = try await scanner.scan(options: options)
            XCTAssertEqual(parallel.nodes, serial.nodes)
            XCTAssertEqual(parallel.nodes.map(\.path), [depth == 0 ? root.path : store.path])
            XCTAssertEqual(parallel.hardLinkSavedBytes, bytes)
            XCTAssertEqual(parallel.ownership?.buckets.mapValues(\.singles), serial.ownership?.buckets.mapValues(\.singles))
        }
    }

    func testParallelSubtreesKeepParentRowsAndInodes() async throws {
        let root = try temporaryDirectory()
        let project = root.appendingPathComponent("store/project")
        func write(_ path: String, _ size: Int) throws -> URL {
            let file = project.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 5, count: size).write(to: file)
            return file
        }
        let original = try write("a/small", 4096)
        _ = try write("b/small", 4096)
        try FileManager.default.linkItem(at: original, to: project.appendingPathComponent("b/link"))
        _ = try write("direct", 4096)
        _ = try write("c/large", 32768)
        _ = try write("c/tiny", 4096)
        _ = try write("Demo.app/Contents/file", 32768)
        _ = try write("d/e/f/g/h/i/j/k/deep", 4096)
        let excluded = try write("ignored/file", 4096)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("alias"), withDestinationURL: root)

        let scanner = FastFileScanner()
        var options = FileScanOptions(rootPath: root.path, maxDetailDepth: 12,
                                      minSeparateNodeBytes: 24_576, excludedPrefixes: [excluded.path])
        options.retainInodes = true
        options.parallelize = false
        let serial = try await scanner.scan(options: options)
        let rows = serial.nodes.sorted { $0.path < $1.path }
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.first?.path, project.path)
        XCTAssertEqual(rows.first?.displayName, "project · other")
        XCTAssertEqual(rows.first?.fileCount, 5)
        XCTAssertGreaterThan(serial.hardLinkSavedBytes, 0)
        options.parallelize = true
        for _ in 0..<4 {
            let parallel = try await scanner.scan(options: options)
            XCTAssertEqual(parallel.nodes.sorted { $0.path < $1.path }, rows)
            XCTAssertEqual(parallel.totalAllocatedBytes, serial.totalAllocatedBytes)
            XCTAssertEqual(parallel.totalLogicalBytes, serial.totalLogicalBytes)
            XCTAssertEqual(parallel.hardLinkSavedBytes, serial.hardLinkSavedBytes)
            XCTAssertEqual(parallel.totalFilesVisited, serial.totalFilesVisited)
            XCTAssertEqual(parallel.ownership?.trackedIDs, serial.ownership?.trackedIDs)
            XCTAssertEqual(parallel.ownership?.buckets.mapValues(\.singles), serial.ownership?.buckets.mapValues(\.singles))
            let links = try XCTUnwrap(parallel.ownership?.buckets[project.path]?.links)
            XCTAssertEqual(links.count, 2)
            XCTAssertEqual(links.filter(\.charged).count, 1)
            XCTAssertEqual(links.first?.inode, links.last?.inode)
        }
    }

    func testCrossJobLinksFoldBackBelowFileAndDirectoryThresholds() async throws {
        let root = try temporaryDirectory()
        let store = root.appendingPathComponent("store")
        let manager = FileManager.default
        for name in ["a", "b"] {
            let folder = store.appendingPathComponent(name)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 2, count: 4096).write(to: folder.appendingPathComponent("local"))
        }
        let file = store.appendingPathComponent("a/original")
        try Data(repeating: 1, count: 12288).write(to: file)
        try manager.linkItem(at: file, to: store.appendingPathComponent("b/copy"))
        let nested = store.appendingPathComponent("c/deeper")
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        try manager.linkItem(at: file, to: nested.appendingPathComponent("another"))
        var st = stat()
        XCTAssertEqual(lstat(file.path, &st), 0)
        let bytes = Int64(st.st_blocks) * 512
        XCTAssertGreaterThan(bytes, 0)

        // At the first threshold all aliases initially get their own row.
        // At the second, only the two folders with local files qualify.
        let scanner = FastFileScanner()
        for threshold in [bytes, bytes + 1] {
            var options = FileScanOptions(rootPath: root.path, minSeparateNodeBytes: threshold)
            options.retainInodes = true
            options.parallelize = false
            let serial = try await scanner.scan(options: options)
            options.parallelize = true
            let parallel = try await scanner.scan(options: options)
            XCTAssertEqual(parallel.nodes.sorted { $0.path < $1.path }, serial.nodes.sorted { $0.path < $1.path })
            XCTAssertEqual(parallel.hardLinkSavedBytes, 2 * bytes)
            XCTAssertEqual(parallel.ownership?.buckets.mapValues(\.singles), serial.ownership?.buckets.mapValues(\.singles))
            let remainder = try XCTUnwrap(parallel.ownership?.buckets[store.path])
            XCTAssertEqual(remainder.links.map(\.charged), [false, false])
        }
    }

    func testSplitLinksAreDeduplicatedBeforeChoosingRowSize() async throws {
        let root = try temporaryDirectory()
        let group = root.appendingPathComponent("parent/small")
        for name in ["a", "b"] {
            try FileManager.default.createDirectory(at: group.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let first = group.appendingPathComponent("a/file")
        try Data(repeating: 1, count: 4096).write(to: first)
        try FileManager.default.linkItem(at: first, to: group.appendingPathComponent("b/copy"))
        var st = stat()
        XCTAssertEqual(lstat(first.path, &st), 0)
        let allocated = Int64(st.st_blocks) * 512
        var options = FileScanOptions(rootPath: root.path, minSeparateNodeBytes: allocated + 1)
        options.retainInodes = true
        let scan = try await FastFileScanner().scan(options: options)
        XCTAssertEqual(scan.nodes.map(\.path), [group.deletingLastPathComponent().path])
        XCTAssertEqual(scan.totalAllocatedBytes, allocated)
        XCTAssertEqual(scan.hardLinkSavedBytes, allocated)
    }

    func testCrossWorkerLinksAndIncrementalBoundaries() async throws {
        let dir = try temporaryDirectory()
        let root = try XCTUnwrap(realpath(dir.path, nil))
        defer { free(root) }
        let path = String(cString: root)
        let origin = path + "/origin"
        try Data(repeating: 1, count: 8192).write(to: URL(fileURLWithPath: origin))
        var st = stat()
        XCTAssertEqual(lstat(origin, &st), 0)
        for i in 0..<8 {
            let folder = path + "/d\(i)"
            XCTAssertEqual(mkdir(folder, 0o700), 0)
            XCTAssertEqual(link(origin, folder + "/copy"), 0)
        }
        let scan = try await FastFileScanner().scan(options: .init(rootPath: path, minSeparateNodeBytes: 0))
        let physical = Int64(st.st_blocks) * 512
        XCTAssertEqual(scan.nodes.count, 9)
        XCTAssertEqual(scan.totalAllocatedBytes, physical)
        XCTAssertEqual(scan.hardLinkSavedBytes, 8 * physical)
        XCTAssertEqual(symlink(path, path + "/alias"), 0)
        for (target, device, expected) in [(path, st.st_dev + 1, POSIXErrorCode.EXDEV), (path + "/alias/d0", st.st_dev, .ELOOP)] {
            do {
                _ = try await FastFileScanner().scan(options: .init(rootPath: target, expectedRootDevice: device))
                XCTFail("unsafe incremental scan")
            } catch let error as POSIXError { XCTAssertEqual(error.code, expected) }
        }
    }

    func testWriterPreferredToEarlierReaderAndObservationExpires() async throws {
        let url = try temporaryDirectory().appendingPathComponent("open")
        try Data([1]).write(to: url)
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: url)
        let pipe = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        child.standardInput = pipe
        child.standardOutput = writer
        try child.run()
        defer { try? pipe.fileHandleForWriting.close(); child.waitUntilExit() }
        try writer.close()
        let matches = await ProcessAttributionSampler().sampleOpenProcesses(forPaths: [url.path])
        let attribution = try XCTUnwrap(matches[url.path])
        XCTAssertEqual(attribution.pid, child.processIdentifier)
        let observedAt = try XCTUnwrap(attribution.observedAt)
        let file = RuleEngine().classify(node: .init(path: url.path, displayName: "open",
            allocatedBytes: 1, logicalBytes: 1), observedProcess: attribution)
        XCTAssertEqual(file.expiringObservation(at: observedAt.addingTimeInterval(599)).attribution, attribution)
        let expired = file.expiringObservation(at: observedAt.addingTimeInterval(600))
        XCTAssertEqual(expired.attribution.confidence, .pathOwner)
        XCTAssertNil(expired.attribution.pid)
    }

    func testRootPermissionFailurePropagatesInsteadOfSucceeding() async throws {
        let lockedRoot = try temporaryDirectory().appendingPathComponent("locked-root")
        try FileManager.default.createDirectory(at: lockedRoot, withIntermediateDirectories: false)
        try Data([1, 2, 3]).write(to: lockedRoot.appendingPathComponent("child"))
        XCTAssertEqual(chmod(lockedRoot.path, 0), 0)
        defer { XCTAssertEqual(chmod(lockedRoot.path, 0o755), 0) }
        do {
            _ = try await FastFileScanner().scan(options: .init(rootPath: lockedRoot.path, minSeparateNodeBytes: 0))
            XCTFail("Expected EACCES/EPERM to propagate on unreadable scan root")
        } catch let error as POSIXError {
            XCTAssertTrue([.EACCES, .EPERM].contains(error.code))
        }
    }

    func testProbeFilesRejectsSymlinkedParentAndWrongDevice() async throws {
        let root = try temporaryDirectory()
        let realDir = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: false)
        let realFile = realDir.appendingPathComponent("disk.raw")
        try Data(repeating: 9, count: 65_536).write(to: realFile)
        var st = stat()
        XCTAssertEqual(lstat(realFile.path, &st), 0)
        let expectedDev = st.st_dev

        // Valid probe on matching device succeeds
        let ok = await FastFileScanner().probeFiles(paths: [realFile.path], expectedDevices: [realFile.path: expectedDev])
        XCTAssertNotNil(ok[realFile.path])

        // Wrong device is rejected
        let wrongDev = await FastFileScanner().probeFiles(paths: [realFile.path], expectedDevices: [realFile.path: expectedDev &+ 1])
        XCTAssertNil(wrongDev[realFile.path])

        // Symlinked ancestor directory is rejected
        let linkDir = root.appendingPathComponent("linked-parent")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        let symlinkedFile = linkDir.appendingPathComponent("disk.raw").path
        let rejected = await FastFileScanner().probeFiles(paths: [symlinkedFile], expectedDevices: [symlinkedFile: expectedDev])
        XCTAssertNil(rejected[symlinkedFile])
    }

    func testSSDWriteCoalescingSkipsSmallChurnAndFlushesOnStop() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("small.log")
        try Data(repeating: 1, count: 4096).write(to: file)

        final class CountingDB: StoragePersisting, @unchecked Sendable {
            private let inner: StorageDatabase
            private let lock = NSLock()
            var itemSaves = 0
            var bucketSaves = 0
            var cursorSaves = 0
            init() throws { inner = try StorageDatabase(path: ":memory:") }
            func saveContainerSample(_ snapshot: APFSContainerSnapshot) throws { try inner.saveContainerSample(snapshot) }
            func loadTrendPoints(window: TimeWindow, now: Date) throws -> [TrendPoint] { try inner.loadTrendPoints(window: window, now: now) }
            func saveBucketSnapshot(timestamp: Date, items: [ClassifiedItem]) throws {
                lock.withLock { bucketSaves += 1 }
                try inner.saveBucketSnapshot(timestamp: timestamp, items: items)
            }
            func loadBaselineBytes(window: TimeWindow, now: Date) throws -> [String: Int64] { try inner.loadBaselineBytes(window: window, now: now) }
            func saveCurrentItems(_ items: [ClassifiedItem]) throws {
                lock.withLock { itemSaves += 1 }
                try inner.saveCurrentItems(items)
            }
            func loadCurrentItems() throws -> [ClassifiedItem] { try inner.loadCurrentItems() }
            func saveLastFSEventId(_ eventId: UInt64) throws {
                lock.withLock { cursorSaves += 1 }
                try inner.saveLastFSEventId(eventId)
            }
            func loadLastFSEventId() throws -> UInt64? { try inner.loadLastFSEventId() }
            func saveAlertRules(_ rules: [AlertRule]) throws { try inner.saveAlertRules(rules) }
            func loadAlertRules() throws -> [AlertRule] { try inner.loadAlertRules() }
            func saveAlertEvent(_ event: AlertEvent) throws { try inner.saveAlertEvent(event) }
            func loadRecentAlertEvents(limit: Int) throws -> [AlertEvent] { try inner.loadRecentAlertEvents(limit: limit) }
            func saveTrendAnnotation(_ annotation: TrendAnnotation) throws { try inner.saveTrendAnnotation(annotation) }
            func loadTrendAnnotations(window: TimeWindow, now: Date) throws -> [TrendAnnotation] { try inner.loadTrendAnnotations(window: window, now: now) }
            func compactOldSamples(now: Date) throws { try inner.compactOldSamples(now: now) }
        }

        final class ManualWatcher: FileWatching, @unchecked Sendable {
            private let lock = NSLock()
            private var cb: (@Sendable (FileSystemBatchEvent) -> Void)?
            func start(paths: [String], sinceEventId: UInt64?, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void) throws {
                lock.withLock { cb = onBatch }
            }
            func stop() { lock.withLock { cb = nil } }
            func fire(_ path: String, id: UInt64) {
                let fn = lock.withLock { cb }
                fn?(FileSystemBatchEvent(affectedRoots: [path], requiresFullRescan: false, lastEventId: id, rawEventCount: 1))
            }
        }

        struct StaticVol: VolumeCollecting {
            func collectContainerSnapshot() async throws -> APFSContainerSnapshot {
                APFSContainerSnapshot(containerReference: "disk3", capacityCeilingBytes: 1_000_000_000,
                                      capacityInUseBytes: 100_000_000, strictFreeBytes: 900_000_000,
                                      availableImportantBytes: 900_000_000, volumes: [])
            }
            func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64) {
                (1_000_000_000, 900_000_000, 900_000_000)
            }
        }

        let db = try CountingDB()
        let watcher = ManualWatcher()
        let coordinator = DiskPulseCoordinator(
            volumeCollector: StaticVol(), watcher: watcher, database: db,
            scanRoots: [root.path], persistenceInterval: 300
        )
        await coordinator.start()
        for _ in 0..<200 {
            if let s = await coordinator.currentState, !s.isScanning, s.lastSuccessfulScanAt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(db.itemSaves, 1, "Initial full scan should persist once")

        // Small 8 KB write + FSEvent within the 300s coalescing window must NOT rewrite the full DB blob
        try Data(repeating: 2, count: 8192).write(to: file)
        watcher.fire(root.path, id: 500)
        for _ in 0..<100 {
            if let s = await coordinator.currentState, !s.isScanning,
               s.items.first(where: { $0.path == file.path })?.logicalBytes == 8192 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(db.itemSaves, 1, "Small churn within 300s must not amplify SSD writes")
        XCTAssertEqual(db.bucketSaves, 1)

        // Clean stop() MUST flush the coalesced inventory and pending cursor
        await coordinator.stop()
        XCTAssertEqual(db.itemSaves, 2)
        XCTAssertEqual(db.bucketSaves, 2)
        XCTAssertEqual(try db.loadLastFSEventId(), 500)
    }

    func testIncrementalSubtreePermissionDeniedRecordsCoverageInsteadOfScanError() async throws {
        let root = try temporaryDirectory()
        let okDir = root.appendingPathComponent("ok")
        let secretDir = root.appendingPathComponent("secret")
        try FileManager.default.createDirectory(at: okDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 4096).write(to: okDir.appendingPathComponent("a.bin"))
        try Data(repeating: 2, count: 4096).write(to: secretDir.appendingPathComponent("b.bin"))

        final class ManualWatcher: FileWatching, @unchecked Sendable {
            private let lock = NSLock()
            private var cb: (@Sendable (FileSystemBatchEvent) -> Void)?
            func start(paths: [String], sinceEventId: UInt64?, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void) throws {
                lock.withLock { cb = onBatch }
            }
            func stop() { lock.withLock { cb = nil } }
            func fire(_ path: String, id: UInt64) {
                let fn = lock.withLock { cb }
                fn?(FileSystemBatchEvent(affectedRoots: [path], requiresFullRescan: false, lastEventId: id, rawEventCount: 1))
            }
        }
        struct StaticVol: VolumeCollecting {
            func collectContainerSnapshot() async throws -> APFSContainerSnapshot {
                APFSContainerSnapshot(containerReference: "disk3", capacityCeilingBytes: 1_000_000_000,
                                      capacityInUseBytes: 100_000_000, strictFreeBytes: 900_000_000,
                                      availableImportantBytes: 900_000_000, volumes: [])
            }
            func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64) {
                (1_000_000_000, 900_000_000, 900_000_000)
            }
        }

        let watcher = ManualWatcher()
        let coordinator = DiskPulseCoordinator(
            volumeCollector: StaticVol(), watcher: watcher, database: try StorageDatabase(path: ":memory:"),
            scanRoots: [root.path]
        )
        await coordinator.start()
        for _ in 0..<200 {
            if let s = await coordinator.currentState, !s.isScanning, s.lastSuccessfulScanAt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Lock the subdirectory and fire an incremental FSEvent on it (simulating TCC EPERM on ~/Library/Messages)
        XCTAssertEqual(chmod(secretDir.path, 0), 0)
        defer { _ = chmod(secretDir.path, 0o755) }
        watcher.fire(secretDir.path, id: 77)
        try await Task.sleep(for: .milliseconds(150))
        for _ in 0..<100 {
            if let s = await coordinator.currentState, !s.isScanning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let current = await coordinator.currentState
        let state = try XCTUnwrap(current)
        XCTAssertNil(state.lastError, "Incremental EACCES/EPERM on a protected subfolder must not raise a global error banner")
        XCTAssertEqual(state.watcherHealth, .live)
        XCTAssertTrue(state.coverage.permissionLimitedPaths.contains { $0.path == secretDir.path })
        await coordinator.stop()
    }

    func testRemainderBucketDoesNotEscalateIncrementalSubfolderEvent() async throws {
        let root = try temporaryDirectory()
        let library = root.appendingPathComponent("Library")
        let prefs = library.appendingPathComponent("Preferences")
        try FileManager.default.createDirectory(at: prefs, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: prefs.appendingPathComponent("a.plist"))

        final class RecordingScanner: FileScanning, @unchecked Sendable {
            private let lock = NSLock()
            private var _scannedRoots: [String] = []
            var scannedRoots: [String] { lock.withLock { _scannedRoots } }
            func scan(options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)?) async throws -> ScanSummary {
                lock.withLock { _scannedRoots.append(options.rootPath) }
                if options.rootPath == rootPath {
                    return ScanSummary(
                        startedAt: Date(), completedAt: Date(), rootPath: rootPath,
                        nodes: [
                            ScannedNode(path: libraryPath, displayName: "Library · other", allocatedBytes: 500_000_000, logicalBytes: 500_000_000, fileCount: 1000, isDirectory: true, volumeName: "Data"),
                            ScannedNode(path: libraryPath + "/Caches", displayName: "Caches", allocatedBytes: 200_000_000, logicalBytes: 200_000_000, fileCount: 500, isDirectory: true, volumeName: "Data")
                        ],
                        totalAllocatedBytes: 700_000_000, totalLogicalBytes: 700_000_000, totalFilesVisited: 1500
                    )
                }
                return ScanSummary(
                    startedAt: Date(), completedAt: Date(), rootPath: options.rootPath,
                    nodes: [ScannedNode(path: options.rootPath, displayName: "Preferences", allocatedBytes: 4096, logicalBytes: 4096, fileCount: 1, isDirectory: true, volumeName: "Data")],
                    totalAllocatedBytes: 4096, totalLogicalBytes: 4096, totalFilesVisited: 1
                )
            }
            func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] { [:] }
            let rootPath: String
            let libraryPath: String
            init(rootPath: String, libraryPath: String) { self.rootPath = rootPath; self.libraryPath = libraryPath }
        }
        final class ManualWatcher: FileWatching, @unchecked Sendable {
            private let lock = NSLock()
            private var cb: (@Sendable (FileSystemBatchEvent) -> Void)?
            func start(paths: [String], sinceEventId: UInt64?, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void) throws {
                lock.withLock { cb = onBatch }
            }
            func stop() { lock.withLock { cb = nil } }
            func fire(_ path: String, id: UInt64) {
                let fn = lock.withLock { cb }
                fn?(FileSystemBatchEvent(affectedRoots: [path], requiresFullRescan: false, lastEventId: id, rawEventCount: 1))
            }
        }
        struct StaticVol: VolumeCollecting {
            func collectContainerSnapshot() async throws -> APFSContainerSnapshot {
                APFSContainerSnapshot(containerReference: "disk3", capacityCeilingBytes: 1_000_000_000,
                                      capacityInUseBytes: 700_000_000, strictFreeBytes: 300_000_000,
                                      availableImportantBytes: 300_000_000, volumes: [])
            }
            func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64) {
                (1_000_000_000, 300_000_000, 300_000_000)
            }
        }

        let scanner = RecordingScanner(rootPath: root.path, libraryPath: library.path)
        let watcher = ManualWatcher()
        let coordinator = DiskPulseCoordinator(
            volumeCollector: StaticVol(), scanner: scanner, watcher: watcher,
            database: try StorageDatabase(path: ":memory:"), scanRoots: [root.path]
        )
        await coordinator.start()
        for _ in 0..<200 {
            if let s = await coordinator.currentState, !s.isScanning, s.lastSuccessfulScanAt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scanner.scannedRoots, [root.path])

        // Trigger incremental FSEvent inside ~/Library/Preferences whose parent is "Library · other"
        watcher.fire(prefs.path, id: 101)
        for _ in 0..<200 {
            if scanner.scannedRoots.count >= 2, let s = await coordinator.currentState, !s.isScanning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scanner.scannedRoots, [root.path, prefs.path],
                       "Subfolder event must scan only Preferences and never escalate to 'Library · other'")
        await coordinator.stop()
    }

    func testDiagnosticsRecorderRingBufferCountersAndRedactedExport() throws {
        let recorder = DiagnosticsRecorder(maxEvents: 5)
        XCTAssertFalse(recorder.verboseLoggingEnabled, "Verbose diagnostics logging must be off by default")

        for i in 0..<8 {
            recorder.record(category: .scan, summary: "Event \(i)", detail: "/Users/alice/secret/\(i)", durationMs: Double(i))
        }
        recorder.recordFullScan(files: 1234, bytes: 9_000_000, durationSec: 1.5)
        recorder.recordIncrementalScan(targets: ["/Users/alice/Library/Caches/foo"], files: 12, bytes: 4096, durationMs: 3.2)
        recorder.recordFSEventBatch(rawCount: 10, affectedCount: 2, requiresFullRescan: false, firstPath: "/Users/alice/work")
        recorder.recordSQLiteWrite(table: "bucket_history", payloadBytes: 20_000)

        let snap = recorder.snapshot(
            cpuPercent: 0.4, trackedNodesCount: 42, trackedLargeFilesCount: 3,
            permissionLimitedCount: 1, watcherHealth: .live, isScanning: false,
            databasePath: "/Users/alice/Library/Application Support/DiskPulse/storage.sqlite"
        )
        XCTAssertEqual(snap.recentEvents.count, 5, "Ring buffer must cap retained events")
        XCTAssertEqual(snap.counters.fullScansCompleted, 1)
        XCTAssertEqual(snap.counters.incrementalScansCompleted, 1)
        XCTAssertEqual(snap.counters.fsEventsRawTotal, 10)
        XCTAssertEqual(snap.counters.sqliteWrites, 1)
        XCTAssertEqual(snap.counters.sqliteBytesWritten, 20_000)
        XCTAssertGreaterThan(snap.memoryFootprintBytes, 0)

        let redactedJSON = String(decoding: DiagnosticsRecorder.exportJSON(snap, redactPersonalPaths: true), as: UTF8.self)
        XCTAssertFalse(redactedJSON.contains("/Users/alice"), "Redacted diagnostics export must strip usernames")
        XCTAssertTrue(redactedJSON.contains("~/Library/Caches/foo"))

        let unredactedJSON = String(decoding: DiagnosticsRecorder.exportJSON(snap, redactPersonalPaths: false), as: UTF8.self)
        XCTAssertTrue(unredactedJSON.contains("/Users/alice/Library/Caches/foo"))

        let summary = DiagnosticsRecorder.formatSummary(snap, redactPersonalPaths: true)
        XCTAssertFalse(summary.contains("/Users/alice"))
        XCTAssertTrue(summary.contains("DiskPulse Diagnostics Summary"))

        recorder.reset()
        let cleared = recorder.snapshot(
            cpuPercent: 0, trackedNodesCount: 0, trackedLargeFilesCount: 0,
            permissionLimitedCount: 0, watcherHealth: .idle, isScanning: false, databasePath: nil
        )
        XCTAssertEqual(cleared.recentEvents.count, 0)
        XCTAssertEqual(cleared.counters.fullScansCompleted, 0)
        XCTAssertEqual(cleared.counters.sqliteWrites, 0)
    }

    func testCoordinatorDiagnosticsEndToEnd() async throws {
        let root = try temporaryDirectory()
        try Data(repeating: 7, count: 8192).write(to: root.appendingPathComponent("data.bin"))
        let dbPath = root.appendingPathComponent("diag.sqlite").path
        let coordinator = DiskPulseCoordinator(
            scanRoots: [root.path], databasePath: dbPath, persistenceInterval: 0
        )
        await coordinator.start()
        for _ in 0..<200 {
            if let s = await coordinator.currentState, !s.isScanning, s.lastSuccessfulScanAt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let diag = await coordinator.diagnosticsSnapshot()
        XCTAssertEqual(diag.counters.fullScansCompleted, 1)
        XCTAssertGreaterThanOrEqual(diag.counters.sqliteWrites, 2)
        XCTAssertGreaterThan(diag.counters.sqliteBytesWritten, 0)
        XCTAssertGreaterThan(diag.databaseFileBytes + diag.databaseWALBytes, 0)
        XCTAssertFalse(diag.verboseLoggingEnabled)

        await coordinator.setDiagnosticsLogging(enabled: true)
        let afterToggle = await coordinator.diagnosticsSnapshot()
        XCTAssertTrue(afterToggle.verboseLoggingEnabled)
        await coordinator.setDiagnosticsLogging(enabled: false)

        let exported = await coordinator.exportDiagnostics(redactPersonalPaths: true)
        XCTAssertFalse(exported.isEmpty)
        await coordinator.stop()
    }

    func testBurstCoalescerNeverCollapsesIntoHomeOrTopLevelUserDirs() {
        let root = "/System/Volumes/Data"
        let home = root + "/Users/alice"
        // 50 scattered changes across ~/Library, ~/projects, ~/.cache should NEVER collapse into /Users/alice or ~/Library
        let scattered = (0..<50).map { i in
            switch i % 3 {
            case 0: return "\(home)/Library/Caches/app-\(i)/data"
            case 1: return "\(home)/projects/repo-\(i)/src"
            default: return "\(home)/.cache/tool-\(i)/tmp"
            }
        }
        let result = BurstCoalescer.coalesce(scattered, watchedRoots: [root])
        XCTAssertFalse(result.contains(root), "Must never collapse into watched volume root")
        XCTAssertFalse(result.contains(home), "Must never collapse into home directory")
        XCTAssertFalse(result.contains("\(home)/Library"), "Must never collapse into ~/Library")
        XCTAssertFalse(result.contains("\(home)/projects"), "Must never collapse into ~/projects")
        XCTAssertEqual(result.count, 50)
    }

    func testShallowDirectFilesOnlySkipsSubdirectories() async throws {
        let root = try temporaryDirectory()
        let directFile = root.appendingPathComponent("dotfile")
        let nestedDir = root.appendingPathComponent("huge-subtree")
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: directFile)
        try Data(repeating: 2, count: 2_000_000).write(to: nestedDir.appendingPathComponent("big.bin"))

        var options = FileScanOptions(rootPath: root.path, maxDetailDepth: 0, minSeparateNodeBytes: 0)
        options.shallowDirectFilesOnly = true
        let summary = try await FastFileScanner().scan(options: options)
        XCTAssertEqual(summary.totalFilesVisited, 1, "Shallow direct-files scan must NOT recurse into subdirectories")
        XCTAssertEqual(summary.totalLogicalBytes, 4096)
        XCTAssertEqual(summary.nodes.count, 1)
        XCTAssertEqual(summary.nodes.first?.path, root.path)
    }

    func testSparseDeltasAndPermissionChangedClassification() {
        let unchanged = RuleEngine(inspectGit: false).classify(node: .init(
            path: "/Users/alice/stable", displayName: "stable", allocatedBytes: 500, logicalBytes: 500
        ))
        let grown = RuleEngine(inspectGit: false).classify(node: .init(
            path: "/Users/alice/grown", displayName: "grown", allocatedBytes: 900, logicalBytes: 900
        ))
        let baseline: [String: Int64] = [
            unchanged.id: 500,
            grown.id: 400,
            "/Users/alice/Pictures/Photos Library.photoslibrary": 38_000_000_000
        ]
        let limited = [PermissionLimitedEntry(path: "/Users/alice/Pictures/Photos Library.photoslibrary", errnoCode: EPERM, isLikelyFDAFixable: true)]
        let sparse = DeltaEngine.computeDeltas(
            current: [unchanged, grown],
            baseline: baseline,
            window: .h2,
            permissionLimitedPaths: limited,
            includeUnchanged: false
        )
        XCTAssertFalse(sparse.contains { $0.id == unchanged.id }, "Sparse mode must omit 0-byte unchanged rows")
        XCTAssertEqual(sparse.first { $0.id == grown.id }?.deltaBytes, 500)
        let restricted = sparse.first { $0.id == "/Users/alice/Pictures/Photos Library.photoslibrary" }
        XCTAssertEqual(restricted?.item.purpose, .unattributed)
        XCTAssertEqual(restricted?.item.software, "Permission changed")
        XCTAssertTrue(restricted?.item.flags.contains(.permissionLimited) == true)
    }

    func testResetBaselineClearsDeltasWhilePreservingTrends() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("grow.bin")
        try Data(repeating: 1, count: 4096).write(to: file)
        let db = try StorageDatabase(path: ":memory:")
        let coordinator = DiskPulseCoordinator(database: db, scanRoots: [root.path])
        await coordinator.start()
        for _ in 0..<200 {
            if let s = await coordinator.currentState, !s.isScanning, s.lastSuccessfulScanAt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Grow file and refresh so delta is non-zero
        try Data(repeating: 2, count: 65_536).write(to: file)
        await coordinator.refreshNow()
        let beforeReset = await coordinator.currentState
        XCTAssertFalse((beforeReset?.deltasByWindow[.h2] ?? []).isEmpty)

        await coordinator.resetBaseline()
        let afterReset = await coordinator.currentState
        XCTAssertTrue((afterReset?.deltasByWindow[.h2] ?? []).isEmpty, "Reset baseline must clear prior deltas")
        XCTAssertFalse((afterReset?.trendPointsByWindow[.d30] ?? []).isEmpty, "Reset baseline must preserve volume trend history")
        await coordinator.stop()
    }

    func testUpdateMonitoringSettingsExcludesCustomPaths() async throws {
        let root = try temporaryDirectory()
        let keepDir = root.appendingPathComponent("keep")
        let skipDir = root.appendingPathComponent("skip")
        try FileManager.default.createDirectory(at: keepDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skipDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: keepDir.appendingPathComponent("a.bin"))
        try Data(repeating: 2, count: 4096).write(to: skipDir.appendingPathComponent("b.bin"))

        let coordinator = DiskPulseCoordinator(
            database: try StorageDatabase(path: ":memory:"),
            scanRoots: [root.path]
        )
        await coordinator.updateMonitoringSettings(excludedPaths: [skipDir.path])
        await coordinator.start()
        for _ in 0..<200 {
            if let s = await coordinator.currentState, !s.isScanning, s.lastSuccessfulScanAt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let paths = (await coordinator.currentState?.items ?? []).map(\.path)
        XCTAssertFalse(paths.contains { $0.hasPrefix(skipDir.path) }, "Excluded folder must not appear in scanned items")
        await coordinator.stop()
    }
}
