import SwiftUI
import XCTest
import DiskPulseCore
@testable import DiskPulse

final class LiveDataSourceTests: XCTestCase {
    @MainActor
    func testStreamAlertsReportsAndShutdown() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try StorageDatabase(path: ":memory:")
        let historical = AlertEvent(ruleId: "old", title: "Old alert", detail: "", observedBytes: 1)
        try db.saveAlertEvent(historical)
        var rule = AlertRule(id: "floor", title: "Floor", kind: .lowFreeSpace, thresholdBytes: Int64.max / 2)
        try db.saveAlertRules([rule])
        let coordinator = DiskPulseCoordinator(database: db, scanRoots: [directory.path])
        var alerts: [AlertEvent] = []
        let source = LiveDataSource(coordinator: coordinator) { alerts.append($0) }
        let model = AppViewModel(source: source)
        source.start()
        source.start()
        let deadline = ContinuousClock.now + .seconds(15)
        while source.isScanning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.hasSnapshot)
        XCTAssertFalse(source.isScanning)
        XCTAssertFalse(source.trendPoints.isEmpty)
        XCTAssertTrue(source.alertEvents.contains { $0.id == historical.id })
        XCTAssertEqual(alerts.map(\.ruleId), [rule.id])

        rule.thresholdBytes = 1
        await source.updateAlertRule(rule)
        await source.snoozeAlert(ruleId: rule.id, minutes: 5)
        let extra = AlertRule(id: "second", title: "Second", kind: .lowFreeSpace, thresholdBytes: 1)
        await source.addAlertRule(extra)
        await source.refreshNow()
        let rules = try db.loadAlertRules()
        XCTAssertNotNil(rules.first { $0.id == rule.id }?.snoozedUntil)
        XCTAssertTrue(rules.contains(extra))
        XCTAssertEqual(try db.loadRecentAlertEvents(limit: 1).first?.isActive, false)
        XCTAssertEqual(alerts.count, 1)

        model.window = .h24
        let url = directory.appendingPathComponent("report.json")
        try await source.exportReport(format: "json", redactPersonalPaths: true, to: url)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(json["window"] as? String, "24h")
        XCTAssertEqual(json["redacted"] as? Bool, true)
        await source.stop()
        let health = await coordinator.currentState?.watcherHealth
        XCTAssertEqual(health, .idle)
    }

    @MainActor
    func testDemoMarkdownRespectsRedactionAndWindow() async throws {
        let model = AppViewModel(source: DemoDataSource())
        model.window = .d7
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for redact in [true, false] {
            try await model.source.exportReport(format: "markdown", redactPersonalPaths: redact, to: url)
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(text.contains(TimeWindow.d7.longLabel))
            XCTAssertEqual(text.contains("Docker.raw"), !redact)
        }
    }

    @MainActor
    func testProgressAndDegradedHealthDoNotInvalidateInventory() throws {
        let demo = DemoDataSource()
        let source = LiveDataSource(coordinator: DiskPulseCoordinator(database: try StorageDatabase(path: ":memory:")))
        let model = AppViewModel(source: source)
        func apply(_ items: [ClassifiedItem], _ deltas: [TimeWindow: [DeltaEntry]], error: String? = nil,
                   progress: String? = nil, cpu: Double = 0) {
            source.apply(.init(container: demo.snapshot, items: items, deltasByWindow: deltas,
                trendPointsByWindow: [:], annotationsByWindow: [:], alertRules: [], alertEvents: [],
                coverage: demo.coverage, watcherHealth: .live, monitoringMode: .readOnly, estimatedCPUPercent: cpu,
                isScanning: progress != nil, scanProgressText: progress, lastUpdatedAt: .now,
                lastError: error, lastSuccessfulScanAt: demo.snapshot.timestamp, baselineElapsedByWindow: [.h2: 720]))
        }
        apply(demo.items, demo.deltas)
        let initial = model.inventoryRevision
        let movers = model.topMovers
        let groups = model.exploreGroups
        let roots = model.hierarchyRoots
        XCTAssertFalse(movers.isEmpty)
        XCTAssertEqual(model.windowLabel, "2h (12m observed)")
        XCTAssertEqual(TimeWindow.h2.label(observed: 5400), "2h")
        XCTAssertEqual(TimeWindow.h2.label(observed: nil), "2h")
        apply(demo.items, demo.deltas, progress: "Checking…", cpu: 7)
        XCTAssertEqual(model.inventoryRevision, initial)
        apply(demo.items, demo.deltas, error: "Scan failed")
        XCTAssertEqual(model.inventoryRevision, initial)
        XCTAssertEqual(source.lastError, "Scan failed")
        XCTAssertEqual(source.lastSuccessfulScanAt, demo.snapshot.timestamp)
        XCTAssertEqual(model.status, "Monitoring degraded")
        XCTAssertEqual(model.topMovers, movers)
        XCTAssertEqual(model.exploreGroups, groups)
        XCTAssertEqual(model.hierarchyRoots, roots)

        apply(demo.items, [:])
        XCTAssertEqual(model.inventoryRevision, initial + 1)
        XCTAssertTrue(model.topMovers.isEmpty)
        XCTAssertEqual(model.net, 0)
        XCTAssertTrue(model.hierarchyRoots.allSatisfy { $0.deltaBytes == 0 })
        apply([], [:])
        XCTAssertEqual(model.inventoryRevision, initial + 2)
        XCTAssertTrue(model.exploreGroups.isEmpty)
        XCTAssertTrue(model.hierarchyRoots.isEmpty)
    }

    @MainActor
    func testExploreWindowSearchAndBreadcrumbs() throws {
        let model = AppViewModel(source: DemoDataSource())
        let net = model.net
        model.window = .d7
        XCTAssertNotEqual(net, model.net)
        let group = try XCTUnwrap(model.exploreGroups.first)
        model.drill(group, by: .software)
        XCTAssertEqual(model.filteredExploreItems.count, group.itemCount)
        XCTAssertTrue(model.exploreGroups.allSatisfy { $0.dimension == .software })
        let software = try XCTUnwrap(model.exploreGroups.first)
        model.drill(software)
        model.popFilter()
        XCTAssertEqual(model.filters.count, 1)
        XCTAssertEqual(model.selectedGroup, software.id)
        model.popFilter()
        XCTAssertEqual(model.dimension, .purpose)
        XCTAssertEqual(model.selectedGroup, group.id)
        model.query = "Docker.raw"
        XCTAssertEqual(model.filteredExploreItems.count, 1)
        XCTAssertEqual(model.hierarchyRoots.first?.allocatedBytes, model.filteredExploreItems.first?.allocatedBytes)
        XCTAssertEqual(model.exploreGroups.first?.itemCount, 1)
    }

    func testChartRetainsEndpointsAndExtremaAndFindsNearestOriginalSample() {
        let points = (0..<1000).map { index in
            let value: Int64 = index == 391 ? 0 : index == 392 ? 99 : 20
            return TrendPoint(timestamp: Date(timeIntervalSince1970: Double(index)), usedBytes: value,
                       strictFreeBytes: 50, availableImportantBytes: 50)
        }
        let sampled = TrendSeries.downsample(points)
        XCTAssertLessThanOrEqual(sampled.count, 180)
        XCTAssertEqual(sampled.first, points.first)
        XCTAssertEqual(sampled.last, points.last)
        XCTAssertEqual(sampled.map(\.usedBytes).min(), 0)
        XCTAssertEqual(sampled.map(\.usedBytes).max(), 99)
        XCTAssertTrue(zip(sampled, sampled.dropFirst()).allSatisfy { $0.timestamp < $1.timestamp })
        XCTAssertEqual(TrendSeries.nearest(to: Date(timeIntervalSince1970: 2.7), in: points), points[3])
        XCTAssertEqual(TrendSeries.nearest(to: .distantPast, in: points), points.first)
        XCTAssertEqual(TrendSeries.nearest(to: .distantFuture, in: points), points.last)
        XCTAssertNil(TrendSeries.nearest(to: .now, in: []))
    }

    func testWatchlistRootsAndSignedOverlap() {
        XCTAssertEqual(WatchlistPath(" ~/ ")?.path, "~/")
        XCTAssertEqual(WatchlistPath("~")?.name, "Home")
        XCTAssertEqual(WatchlistPath("///")?.path, "/")
        XCTAssertEqual(WatchlistPath("/")?.name, "Root")
        XCTAssertEqual(WatchlistPath("~/Library//Caches/")?.path, "~/Library/Caches")
        XCTAssertNil(WatchlistPath("relative"))
        let report = CoverageReport(hasFullDiskAccess: true, attributedFraction: 1.1, unattributedBytes: -1_000_000_000,
            permissionLimitedPaths: [], localSnapshotCount: 0, datalessPlaceholderCount: 10, hardLinkSavedBytes: 0,
            lastReconciledAt: nil)
        XCTAssertEqual(report.overlapLabel, "APFS shared-block overlap (-1.0 GB)")
        XCTAssertNil(DiskPulseFixtures.coverage().overlapLabel)
    }

    @MainActor
    func testExploreSelectsOnFirstMouseUpAndDrillsOnDoubleClick() throws {
        _ = NSApplication.shared
        let model = AppViewModel(source: DemoDataSource())
        let group = try XCTUnwrap(model.exploreGroups.dropFirst().first)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 200, height: 80),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Color.blue.exploreGestures(model, group: group))
        window.orderFront(nil)
        window.display()

        func click(count: Int) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 100, y: 40),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: count,
                    clickCount: count, pressure: type == .leftMouseDown ? 1 : 0))
                window.sendEvent(event)
            }
        }
        try click(count: 1)
        XCTAssertEqual(model.selectedGroup, group.id)
        XCTAssertTrue(model.filters.isEmpty)
        try click(count: 2)
        XCTAssertEqual(model.filters, [ExploreFilter(dimension: group.dimension, value: group.key)])
        XCTAssertEqual(model.dimension, .items)
        XCTAssertNil(model.selectedGroup)
    }

    @MainActor
    func testExploreKeyEvents() async throws {
        _ = NSApplication.shared
        let model = AppViewModel(source: DemoDataSource())
        model.tab = .explore
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 940, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: DashboardView(model: model))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        func send(_ code: UInt16, _ char: String, _ flags: NSEvent.ModifierFlags = []) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: code))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(100))
        }
        let groups = model.exploreGroups
        try await send(125, "\u{f701}", [.numericPad, .function])
        XCTAssertEqual(model.selectedGroup, groups[1].id)
        try await send(126, "\u{f700}", [.numericPad, .function])
        XCTAssertEqual(model.selectedGroup, groups[0].id)
        try await send(36, "\r")
        XCTAssertEqual(model.filters.count, 1)
        try await send(53, "\u{1b}")
        XCTAssertEqual(model.filters.count, 0)
        try await send(36, "\r")
        XCTAssertEqual(model.filters.count, 1)
        try await send(51, "\u{7f}")
        XCTAssertEqual(model.filters.count, 0)
    }

    @MainActor
    func testDiagnosticsOffByDefaultAndToggleable() async throws {
        UserDefaults.standard.removeObject(forKey: AppViewModel.diagnosticsEnabledKey)
        defer { UserDefaults.standard.removeObject(forKey: AppViewModel.diagnosticsEnabledKey) }
        let model = AppViewModel(source: DemoDataSource())
        XCTAssertFalse(model.diagnosticsEnabled, "Developer diagnostics must be off by default")
        XCTAssertFalse(model.showingDiagnostics)

        model.toggleDiagnostics()
        XCTAssertTrue(model.diagnosticsEnabled)
        XCTAssertTrue(model.showingDiagnostics)

        let snap = await model.source.fetchDiagnostics()
        XCTAssertNotNil(snap)
        XCTAssertGreaterThanOrEqual(snap?.counters.fullScansCompleted ?? 0, 1)

        model.toggleDiagnostics()
        XCTAssertFalse(model.diagnosticsEnabled)
        XCTAssertFalse(model.showingDiagnostics)
    }

    @MainActor
    func testSettingsDefaultsAndPersistence() {
        let keys = [
            AppViewModel.showInDockKey, AppViewModel.openDashboardOnLaunchKey,
            AppViewModel.menuBarReadoutKey, AppViewModel.menuBarIncludePurgeableKey,
            AppViewModel.menuBarSurgeThresholdKey, AppViewModel.scanPacingKey,
            AppViewModel.excludedPathsKey, AppViewModel.gitInspectionKey,
            AppViewModel.redactExportsKey, AppViewModel.appearanceKey, AppViewModel.defaultWindowKey
        ]
        for k in keys { UserDefaults.standard.removeObject(forKey: k) }
        defer { for k in keys { UserDefaults.standard.removeObject(forKey: k) } }

        let model = AppViewModel(source: DemoDataSource())
        XCTAssertFalse(model.showInDock)
        XCTAssertEqual(model.menuBarReadout, .iconOnly)
        XCTAssertEqual(model.menuBarSurgeThresholdGB, 1.0)
        XCTAssertEqual(model.scanPacing, .balanced)
        XCTAssertTrue(model.redactExportsByDefault)

        model.showInDock = true
        model.menuBarReadout = .stacked
        model.menuBarSurgeThresholdGB = 5.0
        model.scanPacing = .lowPower
        model.addExcludedPath("~/Library/Caches/Scratch")
        model.addExcludedPath("relative/ignored")
        XCTAssertEqual(model.excludedPaths, ["~/Library/Caches/Scratch"])

        let reloaded = AppViewModel(source: DemoDataSource())
        XCTAssertTrue(reloaded.showInDock)
        XCTAssertEqual(reloaded.menuBarReadout, .stacked)
        XCTAssertEqual(reloaded.menuBarSurgeThresholdGB, 5.0)
        XCTAssertEqual(reloaded.scanPacing, .lowPower)
        XCTAssertEqual(reloaded.excludedPaths, ["~/Library/Caches/Scratch"])

        reloaded.removeExcludedPath("~/Library/Caches/Scratch")
        XCTAssertTrue(reloaded.excludedPaths.isEmpty)
        reloaded.showInDock = false
    }
}
