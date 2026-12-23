import Foundation
import SQLite3
import XCTest
@testable import DiskPulseCore

final class EngineAndPersistenceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ path: String, _ bytes: Int64 = 100) -> ClassifiedItem {
        RuleEngine(inspectGit: false).classify(node: .init(path: path, displayName: (path as NSString).lastPathComponent,
                                                         allocatedBytes: bytes, logicalBytes: bytes))
    }

    func testRulesForStoresAndOwnerManagedPaths() {
        let docker = item("~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")
        XCTAssertEqual(docker.cleanup, .manageInApp)
        XCTAssertEqual(docker.software, "Docker")
        XCTAssertTrue(docker.flags.contains(.sparse))
        let trees = item("~/Developer/worktrees/feature-a")
        XCTAssertEqual(trees.cleanup, .reviewProjects)
        XCTAssertEqual(trees.software, "Git worktrees")
        XCTAssertTrue(item("~/Library/pnpm/store").flags.contains(.cloneHeavy))
        XCTAssertEqual(item("~/.cache/huggingface/hub/models--org--name").purpose, .aiAndModels)
        let photos = item("~/Pictures/Photos Library.photoslibrary")
        XCTAssertEqual(photos.purpose, .personal)
        XCTAssertEqual(photos.cleanup, .manageInApp)
        XCTAssertEqual(item("~/Library/CloudStorage/Dropbox").purpose, .backupsAndSync)
        XCTAssertEqual(item("/Applications/Xcode.app").software, "Xcode & developer tools")
        XCTAssertEqual(item("/private/var/folders").cleanup, .systemManaged)
        XCTAssertEqual(item("/nix").software, "Nix")
        XCTAssertEqual(item("/System/Volumes/Data" + NSHomeDirectory() + "/Developer/worktrees").software, trees.software)
    }

    func testRealLinkedGitWorktreeBranch() throws {
        let root = try temporaryDirectory()
        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = root
            // Scrub inherited GIT_* variables (e.g. GIT_INDEX_FILE when running inside a git pre-commit hook).
            process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            process.arguments = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                 "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null"] + arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
        }
        try git(["init", "-q", "-b", "main", "repo"])
        try git(["-C", "repo", "commit", "-q", "--allow-empty", "-m", "test: initialize fixture"])
        try git(["-C", "repo", "worktree", "add", "-q", "-b", "feature/storage", "../linked"])
        let metadata = try XCTUnwrap(RuleEngine.detectGitWorktreeMetadata(at: root.appendingPathComponent("linked").path))
        XCTAssertTrue(metadata.isLinkedWorktree)
        XCTAssertEqual(metadata.branchName, "feature/storage")
    }

    func testMemoryDatabaseHistoryAndWindowBaselines() throws {
        let db = try StorageDatabase(path: ":memory:")
        let windows: [TimeWindow] = [.m15, .h2, .h24, .d7]
        for window in windows {
            let timestamp = now.addingTimeInterval(-window.durationSeconds)
            try db.saveContainerSample(DiskPulseFixtures.container(now: timestamp))
            try db.saveBucketSnapshot(timestamp: timestamp, items: [item("/bucket", Int64(window.durationSeconds))])
            try db.saveBucketSnapshot(timestamp: timestamp.addingTimeInterval(1), items: [item("/bucket", 9)])
        }
        for (offset, window) in windows.enumerated() {
            let history = try db.loadTrendPoints(window: window, now: now)
            XCTAssertEqual(history.count, offset + 1)
            XCTAssertEqual(history.first?.timestamp, now.addingTimeInterval(-window.durationSeconds))
            XCTAssertEqual(history.last?.vmSwapBytes, 11_200_000_000)
            XCTAssertEqual(try db.loadBaselineBytes(window: window, now: now), ["/bucket": Int64(window.durationSeconds)])
        }
        XCTAssertEqual(try db.loadBaselineBytes(window: .d30, now: now), ["/bucket": 604_800])
    }

    func testWALReopensWithItemsRulesEventsAnnotationsAndCursor() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite").path
        let items = DiskPulseFixtures.items(now: now)
        let event = AlertEvent(ruleId: "free", triggeredAt: now, title: "Low", detail: "Floor", observedBytes: 1)
        let mark = TrendAnnotation(timestamp: now, label: "Growth", deltaBytes: 2_000_000_000, isPositiveGrowth: true)
        do {
            let db = try StorageDatabase(path: path)
            try db.saveCurrentItems(items)
            try db.saveAlertRules(AlertEngine.defaultRules)
            try db.saveAlertEvent(.init(ruleId: "old", triggeredAt: now.addingTimeInterval(-1), title: "Old",
                                        detail: "", observedBytes: 0))
            try db.saveAlertEvent(event)
            try db.saveTrendAnnotation(mark)
            try db.saveLastFSEventId(UInt64.max - 1)
            var connection: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
            defer { sqlite3_close(connection) }
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(connection, "PRAGMA journal_mode", -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
            XCTAssertEqual(String(cString: try XCTUnwrap(sqlite3_column_text(statement, 0))), "wal")
        }
        let reopened = try StorageDatabase(path: path)
        XCTAssertEqual(try reopened.loadCurrentItems(), items)
        XCTAssertEqual(try reopened.loadAlertRules(), AlertEngine.defaultRules)
        XCTAssertEqual(try reopened.loadRecentAlertEvents(limit: 1), [event])
        XCTAssertEqual(try reopened.loadTrendAnnotations(window: .m15, now: now), [mark])
        XCTAssertEqual(try reopened.loadLastFSEventId(), UInt64.max - 1)
    }

    func testRetentionPreservesNewestInEachIntervalAndDropsExpiredData() throws {
        let db = try StorageDatabase(path: ":memory:")
        for days in [0, 2, 10, 91] {
            let base = now.addingTimeInterval(-Double(days) * 86_400)
            for offset in [-400, -30, -1] {
                try db.saveContainerSample(DiskPulseFixtures.container(now: base.addingTimeInterval(Double(offset))))
            }
            try db.saveBucketSnapshot(timestamp: base, items: [item("/age", Int64(days))])
        }
        try db.compactOldSamples(now: now)
        let points = try db.loadTrendPoints(window: .d30, now: now)
        XCTAssertEqual(points.map { Int(now.timeIntervalSince($0.timestamp)) },
                       [10 * 86_400 + 1, 2 * 86_400 + 400, 2 * 86_400 + 1, 400, 30, 1])
        let past = now.addingTimeInterval(-90 * 86_400)
        XCTAssertTrue(try db.loadTrendPoints(window: .d7, now: past).isEmpty)
        XCTAssertTrue(try db.loadBaselineBytes(window: .m15, now: past).isEmpty)
    }

    func testDeltasAndCrossFiltering() {
        let a = item("~/Developer/worktrees/alpha", 120)
        let b = item("~/projects/beta", 20)
        let items = [a, b, item("~/Developer/worktrees/.git"), item("~/Pictures/alpha")]
        let changes = DeltaEngine.computeDeltas(current: [a, b], baseline: [a.id: 100, "/gone": 50], window: .h2)
        XCTAssertEqual(changes.map(\.deltaBytes), [-50, 20, 20])
        XCTAssertEqual(changes.first?.item.allocatedBytes, 0)
        XCTAssertEqual(changes.first?.isAbsentFromLatestScan, true)
        XCTAssertEqual(changes.first?.item.software, "Not in latest scan")
        XCTAssertEqual(changes.dropFirst().allSatisfy { !$0.isAbsentFromLatestScan }, true)
        XCTAssertTrue(DeltaEngine.computeDeltas(current: items, baseline: [:], window: .h2).allSatisfy { $0.deltaBytes == 0 })
        let filters = [ExploreFilter(dimension: .purpose, value: PurposeCategory.development.rawValue),
                       ExploreFilter(dimension: .software, value: a.software),
                       ExploreFilter(dimension: .cleanup, value: CleanupTier.reviewProjects.rawValue)]
        XCTAssertEqual(DeltaEngine.filterItems(items, filters: filters, searchQuery: "  ALPHA "), [a])
        XCTAssertEqual(DeltaEngine.filterItems(items, filters: filters, searchQuery: ""), [a])
        XCTAssertTrue(DeltaEngine.filterItems(items, filters: filters, searchQuery: "beta").isEmpty)
        for dimension in ExploreDimension.allCases {
            let groups = DeltaEngine.groupItems(items, deltasById: [a.id: 20], dimension: dimension)
            XCTAssertEqual(groups.reduce(0) { $0 + $1.allocatedBytes }, 340)
            XCTAssertEqual(groups.reduce(0) { $0 + $1.deltaBytes }, 20)
        }
    }

    func testTreeIncludesResidualAndChildren() throws {
        let parent = item("/workspace", 100)
        let child = item("/workspace/project", 150)
        let tree = DeltaEngine.buildHierarchyTree(items: [parent, child], deltasById: [parent.id: -20, child.id: 30])
        let root = try XCTUnwrap(tree.first)
        XCTAssertEqual(root.allocatedBytes, 250)
        XCTAssertEqual(root.deltaBytes, 10)
        XCTAssertEqual(root.item, parent)
        XCTAssertEqual(root.children.first?.item, child)
    }

    func testTrendRunwayCoverageAndFixtures() {
        let container = DiskPulseFixtures.container(now: now)
        let items = DiskPulseFixtures.items(now: now)
        let history = DiskPulseFixtures.trendPoints(now: now)
        let changes = DiskPulseFixtures.deltas(window: .d7, now: now)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
        XCTAssertEqual(history.last?.usedBytes, container.capacityInUseBytes)
        XCTAssertEqual(Set(changes.map(\.id)), Set(items.map(\.id)))
        let metrics = DeltaEngine.computeTrendMetrics(trendPoints: history, deltas7d: changes,
                                                       strictFreeBytes: container.strictFreeBytes)
        XCTAssertEqual(metrics.netChangeBytes, 23_400_000_000)
        XCTAssertEqual(metrics.fastestGrowerDeltaBytes, 42_000_000_000)
        XCTAssertEqual(metrics.estimatedRunwayDays ?? 0, 320.0 / 23.4 * 7, accuracy: 0.01)
        let limited = DiskPulseFixtures.coverage(now: now).permissionLimitedPaths
        let coverage = DeltaEngine.computeCoverage(container: container,
            items: [item("/a", 340_000_000_000), RuleEngine().makeReconciliationItem(unattributedBytes: 340_000_000_000)],
            permissionLimited: limited, datalessCount: 10, hardLinkSavedBytes: 50, hasFDA: false, lastReconciledAt: now)
        XCTAssertEqual(coverage.attributedFraction, 0.5)
        XCTAssertEqual(coverage.unattributedBytes, 340_000_000_000)
        XCTAssertEqual(coverage.permissionLimitedPaths, limited)
        XCTAssertEqual(coverage.datalessPlaceholderCount, 10)
        XCTAssertEqual(coverage.hardLinkSavedBytes, 50)
    }

    func testFreeSpaceBurnAndPathWatchlist() {
        let rules = AlertEngine.defaultRules
        let events = AlertEngine().evaluate(rules: rules, container: DiskPulseFixtures.container(now: now),
            items: DiskPulseFixtures.items(now: now), deltasByWindow: [.h1: DiskPulseFixtures.deltas(window: .h1, now: now)],
            recentEvents: [], now: now, trendPointsByWindow: [.h1: DiskPulseFixtures.trendPoints(now: now)])
        XCTAssertEqual(Set(events.map(\.ruleId)), ["growth", "docker"])
        XCTAssertEqual(events.first { $0.ruleId == "docker" }?.observedBytes, 84_500_000_000)
        XCTAssertTrue(events.allSatisfy(\.isActive))
    }

    func testLowSpaceHysteresisCooldownAndSnooze() throws {
        var rule = AlertRule(id: "floor", title: "Free", kind: .lowFreeSpace, thresholdBytes: 100, cooldownMinutes: 10)
        func evaluate(_ free: Int64, _ seconds: Double, _ events: [AlertEvent]) -> [AlertEvent] {
            let container = APFSContainerSnapshot(containerReference: "test", capacityCeilingBytes: 200,
                capacityInUseBytes: 200 - free, strictFreeBytes: free, availableImportantBytes: free, volumes: [])
            return AlertEngine().evaluate(rules: [rule], container: container, items: [], deltasByWindow: [:],
                                          recentEvents: events, now: now.addingTimeInterval(seconds))
        }
        let active = try XCTUnwrap(evaluate(99, 0, []).first)
        XCTAssertTrue(active.isActive)
        XCTAssertEqual(active.thresholdBytes, 100)
        XCTAssertTrue(evaluate(104, 1, [active]).isEmpty)
        let recovered = try XCTUnwrap(evaluate(105, 2, [active]).first)
        XCTAssertFalse(recovered.isActive)
        XCTAssertTrue(evaluate(90, 3, [active, recovered]).isEmpty)
        XCTAssertEqual(evaluate(90, 600, [active, recovered]).first?.isActive, true)
        rule.snoozedUntil = now.addingTimeInterval(800)
        XCTAssertTrue(evaluate(90, 700, []).isEmpty)
        XCTAssertEqual(evaluate(90, 800, []).count, 1)
    }

    func testBothReportFormatsRedactPersonalPathsAndNames() throws {
        let path = NSHomeDirectory() + "/Documents/private-project"
        let row = item(path, 200)
        let changes = DeltaEngine.computeDeltas(current: [row], baseline: [row.id: 100], window: .h2)
        for format in [ReportFormat.json, .markdown] {
            func report(_ redact: Bool) -> String {
                ReportExporter.exportString(container: DiskPulseFixtures.container(now: now), items: [row],
                    deltas: changes, coverage: DiskPulseFixtures.coverage(now: now), window: .h2,
                    format: format, redactPersonalPaths: redact)
            }
            XCTAssertTrue(report(false).contains(path))
            let text = report(true)
            XCTAssertTrue(text.contains("redacted"))
            for privateValue in [NSHomeDirectory(), NSUserName(), "private-project", "Library/Mail"] {
                XCTAssertFalse(text.contains(privateValue))
            }
            if format == .json {
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                XCTAssertEqual(json["netChangeBytes"] as? Int, 100)
                XCTAssertEqual(json["redacted"] as? Bool, true)
            } else {
                XCTAssertTrue(text.contains("# DiskPulse storage report"))
            }
        }
    }
}
