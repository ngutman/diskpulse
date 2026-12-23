import AppKit
import Foundation
import Observation
import DiskPulseCore

@MainActor public protocol DiskPulseDataSource: AnyObject, Observable {
    var reportWindow: TimeWindow { get set }
    var snapshot: APFSContainerSnapshot { get }
    var items: [ClassifiedItem] { get }
    var deltas: [TimeWindow: [DeltaEntry]] { get }
    var trendPoints: [TrendPoint] { get }
    var trendAnnotations: [TrendAnnotation] { get }
    var alertRules: [AlertRule] { get }
    var alertEvents: [AlertEvent] { get }
    var coverage: CoverageReport { get }
    var watcherHealth: WatcherHealth { get }
    var monitoringMode: MonitoringMode { get }
    var estimatedCPUPercent: Double { get }
    var isScanning: Bool { get }
    var scanProgressText: String? { get }
    var lastError: String? { get }
    var lastSuccessfulScanAt: Date? { get }
    var baselineElapsedByWindow: [TimeWindow: TimeInterval] { get }
    var inventoryRevision: Int { get }

    func refreshNow() async
    func resetBaseline() async
    func updateAlertRule(_ rule: AlertRule) async
    func addAlertRule(_ rule: AlertRule) async
    func snoozeAlert(ruleId: String, minutes: Int) async
    func exportReport(format: String, redactPersonalPaths: Bool, to url: URL) async throws
    func fetchDiagnostics() async -> DiagnosticsSnapshot?
    func setDiagnosticsLogging(_ enabled: Bool) async
    func resetDiagnostics() async
    func exportDiagnostics(redactPersonalPaths: Bool, to url: URL) async throws
    func applyMonitoringSettings(incrementalInterval: TimeInterval, excludedPaths: [String], enableGitInspection: Bool) async
}

enum DashboardTab: String, CaseIterable {
    case changed = "What Changed", explore = "Explore", trends = "Trends", alerts = "Alerts"
}

enum MoverFilter: String, CaseIterable {
    case all = "All"
    case grew = "Grew"
    case shrank = "Shrank"
    case missing = "Missing"
}

enum MoverSort: String, CaseIterable {
    case largestChange = "Largest change"
    case onDiskSize = "On-disk size"
    case name = "Name"
}

enum MenuBarReadout: String, CaseIterable {
    case iconOnly = "Icon Only"
    case compact = "Icon + Free"
    case stacked = "Stacked 2-Line"
}

enum ScanPacing: String, CaseIterable {
    case responsive = "Responsive (5s)"
    case balanced = "Balanced (12s)"
    case lowPower = "Low Power (30s)"

    var intervalSeconds: TimeInterval {
        switch self {
        case .responsive: 5
        case .balanced: 12
        case .lowPower: 30
        }
    }
}

@MainActor @Observable final class AppViewModel {
    let source: any DiskPulseDataSource
    var tab: DashboardTab = .changed
    var window: TimeWindow {
        get { source.reportWindow }
        set { source.reportWindow = newValue }
    }

    var status: String {
        if source.lastError != nil { return "Monitoring degraded" }
        if let progress = source.scanProgressText { return progress }
        if source is DemoDataSource { return "Demo dataset" }
        return source.watcherHealth == .live ? "Live · FSEvents" : source.watcherHealth.rawValue
    }

    var hasSnapshot: Bool { source.snapshot.capacityCeilingBytes > 0 }

    var appearance: Appearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceKey) }
    }
    var showInDock: Bool {
        didSet {
            UserDefaults.standard.set(showInDock, forKey: Self.showInDockKey)
            applyDockPolicy()
        }
    }
    var openDashboardOnLaunch: Bool {
        didSet { UserDefaults.standard.set(openDashboardOnLaunch, forKey: Self.openDashboardOnLaunchKey) }
    }
    var defaultWindow: TimeWindow {
        didSet {
            if !TimeWindow.toolbarWindows.contains(defaultWindow) {
                defaultWindow = .h2
                return
            }
            UserDefaults.standard.set(defaultWindow.rawValue, forKey: Self.defaultWindowKey)
            window = defaultWindow
        }
    }
    var menuBarReadout: MenuBarReadout {
        didSet { UserDefaults.standard.set(menuBarReadout.rawValue, forKey: Self.menuBarReadoutKey) }
    }
    var menuBarIncludePurgeable: Bool {
        didSet { UserDefaults.standard.set(menuBarIncludePurgeable, forKey: Self.menuBarIncludePurgeableKey) }
    }
    var menuBarSurgeThresholdGB: Double {
        didSet {
            let clean = Self.sanitizeSurgeThresholdGB(menuBarSurgeThresholdGB)
            if clean != menuBarSurgeThresholdGB {
                menuBarSurgeThresholdGB = clean
                return
            }
            UserDefaults.standard.set(clean, forKey: Self.menuBarSurgeThresholdKey)
        }
    }
    var scanPacing: ScanPacing {
        didSet {
            UserDefaults.standard.set(scanPacing.rawValue, forKey: Self.scanPacingKey)
            syncMonitoringSettings()
        }
    }
    var excludedPaths: [String] {
        didSet {
            let clean = Self.sanitizeExcludedPaths(excludedPaths)
            if clean != excludedPaths { excludedPaths = clean }
            if clean != oldValue {
                cleanup?.updateExclusions(clean)
                draft?.updateExclusions(clean)
            }
            UserDefaults.standard.set(clean, forKey: Self.excludedPathsKey)
            syncMonitoringSettings()
        }
    }
    var enableGitInspection: Bool {
        didSet {
            UserDefaults.standard.set(enableGitInspection, forKey: Self.gitInspectionKey)
            syncMonitoringSettings()
        }
    }
    var redactExportsByDefault: Bool {
        didSet { UserDefaults.standard.set(redactExportsByDefault, forKey: Self.redactExportsKey) }
    }
    var dimension: ExploreDimension = .purpose
    var mode: ExploreVisualMode = .list
    var filters: [ExploreFilter] = []
    var query = ""
    var moverFilter: MoverFilter = .all
    var moverSort: MoverSort = .largestChange
    var selectedMover: String?
    var selectedGroup: String?
    private var terminating = false
    private var quitAfterDismissal: (() -> Void)?
    private var activeCleanup: CleanupSession?
    var cleanup: CleanupSession? {
        get { activeCleanup }
        set {
            guard activeCleanup?.canDismiss != false, !terminating, quitAfterDismissal == nil else { return }
            if let current = activeCleanup, current !== newValue {
                current.beginShutdown()
                draft?.retain(current.retainedQueue)
                if draft?.files.isEmpty == true { draft = nil }
            }
            activeCleanup = newValue
        }
    }

    func beginTermination() {
        terminating = true
        cleanup?.beginShutdown()
    }

    // AppKit can reject termination before consulting the delegate while a sheet is up.
    func requestQuit(terminate: @escaping () -> Void = { NSApp.terminate(nil) }) {
        guard !terminating, quitAfterDismissal == nil else { return }
        guard let session = cleanup else { terminate(); return }
        quitAfterDismissal = terminate
        session.beginShutdown()
        Task {
            await session.waitForCompletion()
            activeCleanup = nil
            // A closed or miniaturized parent may never deliver SwiftUI's onDismiss.
            try? await Task.sleep(for: .seconds(1))
            cleanupDidDismiss()
        }
    }

    func cleanupDidDismiss() {
        guard activeCleanup == nil, let terminate = quitAfterDismissal else { return }
        quitAfterDismissal = nil
        terminate()
    }

    private let makeCleanupStore: () -> any CleanupStore
    private var draft: CleanupDraft?
    var cleanupQueue: [String: CleanupFile] { draft?.files ?? [:] }
    var cleanupQueueBytes: Int64 { CleanupFile.total(Array(cleanupQueue.values)) }
    var addingToCleanup: Set<String> { draft?.adding ?? [] }

    private func cleanupDraft() -> CleanupDraft {
        if let draft { return draft }
        let created = CleanupDraft(store: makeCleanupStore(), exclusions: excludedPaths)
        draft = created
        return created
    }

    func toggleCleanup(_ item: ClassifiedItem) async -> String? {
        guard !terminating, quitAfterDismissal == nil, cleanup == nil else { return nil }
        return await cleanupDraft().toggle(item)
    }

    func addToCleanup(_ item: ClassifiedItem) async -> String? {
        guard !terminating, quitAfterDismissal == nil, cleanup == nil else { return nil }
        return await cleanupDraft().add(item)
    }

    func addAllToCleanup(_ items: [ClassifiedItem]) async -> String? {
        guard !terminating, quitAfterDismissal == nil, cleanup == nil else { return nil }
        return await cleanupDraft().addAll(items)
    }

    func clearCleanupQueue() {
        guard !terminating, quitAfterDismissal == nil, cleanup == nil, addingToCleanup.isEmpty else { return }
        draft?.clear()
        draft = nil
    }

    func openCleanup(_ category: CleanupCategory? = nil) {
        guard !terminating, quitAfterDismissal == nil, cleanup == nil, addingToCleanup.isEmpty else { return }
        let queue = cleanupDraft()
        let first = CleanupCategory.allCases.first { kind in queue.files.values.contains { $0.category == kind } }
        cleanup = CleanupSession(store: queue.store, category: category ?? first ?? .installers,
                                 queued: Set(queue.files.values.map(\.id)),
                                 queuedFiles: Array(queue.files.values),
                                 didChange: { [weak self] files in
                                     guard let source = self?.source as? LiveDataSource else { return }
                                     Task { await source.refreshAfterCleanup(files) }
                                 },
                                 beforeLoad: { [queue] in await queue.drainUnqueues() })
    }

    var showingCoverage = false
    var showingDiagnostics = false
    var diagnosticsEnabled: Bool {
        didSet {
            guard diagnosticsEnabled != oldValue else { return }
            UserDefaults.standard.set(diagnosticsEnabled, forKey: Self.diagnosticsEnabledKey)
            if !diagnosticsEnabled {
                showingDiagnostics = false
                syncDiagnosticsLogging(false)
            }
        }
    }

    @ObservationIgnored private var monitoringSyncTask: Task<Void, Never>?
    @ObservationIgnored private var monitoringSyncDirty = false
    @ObservationIgnored private var diagnosticsSyncTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDiagnosticsLogging: Bool?

    static let validSurgeThresholdsGB: [Double] = [1.0, 2.0, 5.0]
    static let diagnosticsEnabledKey = "diskpulse.diagnostics.enabled"
    static let appearanceKey = "diskpulse.general.appearance"
    static let showInDockKey = "diskpulse.general.showInDock"
    static let openDashboardOnLaunchKey = "diskpulse.general.openDashboardOnLaunch"
    static let defaultWindowKey = "diskpulse.general.defaultWindow"
    static let menuBarReadoutKey = "diskpulse.menubar.readout"
    static let menuBarIncludePurgeableKey = "diskpulse.menubar.includePurgeable"
    static let menuBarSurgeThresholdKey = "diskpulse.menubar.surgeThresholdGB"
    static let scanPacingKey = "diskpulse.monitoring.pacing"
    static let excludedPathsKey = "diskpulse.monitoring.excludedPaths"
    static let gitInspectionKey = "diskpulse.monitoring.gitInspection"
    static let redactExportsKey = "diskpulse.privacy.redactExports"

    init(source: any DiskPulseDataSource, diagnosticsEnabled: Bool? = nil,
         cleanupStore: (() -> any CleanupStore)? = nil) {
        self.source = source
        if let cleanupStore { makeCleanupStore = cleanupStore }
        else if source is LiveDataSource { makeCleanupStore = { CleanupExecutor(excludedPaths: []) } }
        else { makeCleanupStore = { CleanupDemo() } }
        let defaults = UserDefaults.standard
        let verboseFlag = CommandLine.arguments.contains("--verbose-diagnostics")
        self.appearance = Appearance(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        self.showInDock = defaults.bool(forKey: Self.showInDockKey)
        self.openDashboardOnLaunch = defaults.object(forKey: Self.openDashboardOnLaunchKey) as? Bool ?? true
        let candidateWindow = TimeWindow(rawValue: defaults.string(forKey: Self.defaultWindowKey) ?? "") ?? .h2
        let storedWindow = TimeWindow.toolbarWindows.contains(candidateWindow) ? candidateWindow : .h2
        self.defaultWindow = storedWindow
        self.menuBarReadout = MenuBarReadout(rawValue: defaults.string(forKey: Self.menuBarReadoutKey) ?? "") ?? .iconOnly
        self.menuBarIncludePurgeable = defaults.bool(forKey: Self.menuBarIncludePurgeableKey)
        self.menuBarSurgeThresholdGB = Self.sanitizeSurgeThresholdGB(
            defaults.double(forKey: Self.menuBarSurgeThresholdKey),
            snapToPicker: true
        )
        self.scanPacing = ScanPacing(rawValue: defaults.string(forKey: Self.scanPacingKey) ?? "") ?? .balanced
        self.excludedPaths = Self.sanitizeExcludedPaths(defaults.stringArray(forKey: Self.excludedPathsKey) ?? [])
        self.enableGitInspection = defaults.bool(forKey: Self.gitInspectionKey)
        self.redactExportsByDefault = defaults.object(forKey: Self.redactExportsKey) as? Bool ?? true
        self.diagnosticsEnabled = diagnosticsEnabled
            ?? (verboseFlag || CommandLine.arguments.contains("--diagnostics") || defaults.bool(forKey: Self.diagnosticsEnabledKey))
        source.reportWindow = storedWindow
        if verboseFlag {
            syncDiagnosticsLogging(true)
        }
        syncMonitoringSettings()
    }

    static func sanitizeSurgeThresholdGB(_ raw: Double, snapToPicker: Bool = false) -> Double {
        guard raw.isFinite, raw > 0 else { return 1.0 }
        let clamped = min(100.0, max(0.5, raw))
        guard snapToPicker else { return clamped }
        return validSurgeThresholdsGB.min(by: { abs($0 - clamped) < abs($1 - clamped) }) ?? 1.0
    }

    /// Validates and canonicalizes a user-supplied folder exclusion path.
    /// Rejects relative paths, control characters, `..` traversal, foreign-user `~name` paths,
    /// root `/`, `/System/Volumes/Data`, `/System`, `/Users`, and bare home `~`.
    static func normalizeExcludedPath(_ raw: String, homeDirectory: String = NSHomeDirectory()) -> String? {
        StorageExclusion.normalized(raw, homeDirectory: homeDirectory)
    }

    static func sanitizeExcludedPaths(_ raw: [String], homeDirectory: String = NSHomeDirectory()) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in raw {
            guard let normalized = normalizeExcludedPath(entry, homeDirectory: homeDirectory) else { continue }
            if seen.insert(StorageExclusion.absolute(normalized, home: homeDirectory).lowercased()).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    func applyDockPolicy() {
        guard NSApp != nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
        if showInDock {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func syncMonitoringSettings() {
        monitoringSyncDirty = true
        guard monitoringSyncTask == nil else { return }
        monitoringSyncTask = Task { [weak self] in
            while let self, self.monitoringSyncDirty {
                self.monitoringSyncDirty = false
                let interval = self.scanPacing.intervalSeconds
                let excluded = self.excludedPaths
                let git = self.enableGitInspection
                await self.source.applyMonitoringSettings(
                    incrementalInterval: interval,
                    excludedPaths: excluded,
                    enableGitInspection: git
                )
            }
            self?.monitoringSyncTask = nil
        }
    }

    private func syncDiagnosticsLogging(_ enabled: Bool) {
        pendingDiagnosticsLogging = enabled
        guard diagnosticsSyncTask == nil else { return }
        diagnosticsSyncTask = Task { [weak self] in
            while let self, let desired = self.pendingDiagnosticsLogging {
                self.pendingDiagnosticsLogging = nil
                await self.source.setDiagnosticsLogging(desired)
            }
            self?.diagnosticsSyncTask = nil
        }
    }

    @discardableResult
    func addExcludedPath(_ raw: String) -> Bool {
        guard let normalized = Self.normalizeExcludedPath(raw) else { return false }
        if !excludedPaths.contains(where: { $0.lowercased() == normalized.lowercased() }) {
            excludedPaths.append(normalized)
        }
        return true
    }

    func removeExcludedPath(_ path: String) {
        let normalized = Self.normalizeExcludedPath(path)
        excludedPaths.removeAll { $0 == path || (normalized != nil && $0 == normalized) }
    }

    func toggleDiagnostics() {
        diagnosticsEnabled.toggle()
        if diagnosticsEnabled { showingDiagnostics = true }
    }

    var windowLabel: String {
        window.label(observed: source.baselineElapsedByWindow[window])
    }

    // Keep only the latest inventory and Explore selection. Read the observable
    // keys on every access, even when the derived value is already cached.
    @ObservationIgnored private var cachedInventory: Inventory?
    var inventoryRevision: Int { source.inventoryRevision }
    private var inventory: Inventory {
        let revision = inventoryRevision
        let selected = window
        if let cachedInventory, cachedInventory.revision == revision, cachedInventory.window == selected {
            return cachedInventory
        }
        let next = Inventory(revision: revision, window: selected, items: source.items, changes: source.deltas[selected] ?? [])
        cachedInventory = next
        return next
    }

    private var exploration: Exploration {
        let inventory = inventory
        let grouping = mode == .tree ? ExploreDimension.items : dimension
        if let cached = inventory.exploration, cached.dimension == grouping,
           cached.filters == filters, cached.query == query { return cached }
        let next = Exploration(inventory: inventory, dimension: grouping, filters: filters, query: query)
        inventory.exploration = next
        return next
    }

    var topMovers: [DeltaEntry] { inventory.topMovers }
    var accountingAdjustments: [DeltaEntry] { inventory.accountingAdjustments }

    var presentMovers: [DeltaEntry] {
        sortMovers(topMovers.filter { !$0.isAbsentFromLatestScan }, preferGrowth: net >= 0)
    }

    var missingMovers: [DeltaEntry] {
        sortMovers(topMovers.filter { $0.isAbsentFromLatestScan }, preferGrowth: false)
    }

    var filteredMovers: [DeltaEntry] {
        switch moverFilter {
        case .all:
            return presentMovers
        case .grew:
            return sortMovers(topMovers.filter { !$0.isAbsentFromLatestScan && $0.deltaBytes > 0 }, preferGrowth: true)
        case .shrank:
            return sortMovers(topMovers.filter { !$0.isAbsentFromLatestScan && $0.deltaBytes < 0 }, preferGrowth: false)
        case .missing:
            return missingMovers
        }
    }

    /// Popover shows up to 5 present movers, prioritizing entries matching the sign of `net`
    /// so a positive net header leads with growth rather than negative drops.
    var popoverMovers: [DeltaEntry] {
        let present = topMovers.filter { !$0.isAbsentFromLatestScan }
        let preferGrowth = net >= 0
        let primary = present.filter { preferGrowth ? $0.deltaBytes > 0 : $0.deltaBytes < 0 }
        let secondary = present.filter { preferGrowth ? $0.deltaBytes < 0 : $0.deltaBytes > 0 }
        return Array((primary + secondary).prefix(5))
    }

    func selectMoverFromPopover(_ entry: DeltaEntry) {
        selectedMover = entry.id
        let visible = switch moverFilter {
        case .all: !entry.isAbsentFromLatestScan
        case .grew: !entry.isAbsentFromLatestScan && entry.deltaBytes > 0
        case .shrank: !entry.isAbsentFromLatestScan && entry.deltaBytes < 0
        case .missing: entry.isAbsentFromLatestScan
        }
        if !visible { moverFilter = entry.isAbsentFromLatestScan ? .missing : .all }
    }

    private func sortMovers(_ entries: [DeltaEntry], preferGrowth: Bool) -> [DeltaEntry] {
        switch moverSort {
        case .largestChange:
            return entries.sorted { a, b in
                let aMatches = preferGrowth ? (a.deltaBytes > 0) : (a.deltaBytes < 0)
                let bMatches = preferGrowth ? (b.deltaBytes > 0) : (b.deltaBytes < 0)
                if aMatches != bMatches { return aMatches }
                if a.deltaBytes.magnitude != b.deltaBytes.magnitude {
                    return a.deltaBytes.magnitude > b.deltaBytes.magnitude
                }
                if a.item.allocatedBytes != b.item.allocatedBytes {
                    return a.item.allocatedBytes > b.item.allocatedBytes
                }
                return a.id < b.id
            }
        case .onDiskSize:
            return entries.sorted { a, b in
                if a.item.allocatedBytes != b.item.allocatedBytes {
                    return a.item.allocatedBytes > b.item.allocatedBytes
                }
                if a.deltaBytes.magnitude != b.deltaBytes.magnitude {
                    return a.deltaBytes.magnitude > b.deltaBytes.magnitude
                }
                return a.id < b.id
            }
        case .name:
            return entries.sorted { a, b in
                let cmp = a.item.name.localizedCaseInsensitiveCompare(b.item.name)
                return cmp == .orderedSame ? a.id < b.id : cmp == .orderedAscending
            }
        }
    }
    func netChange(since start: Date) -> TrendNetChange? {
        DeltaEngine.computeNetChange(
            trendPoints: source.trendPoints,
            annotations: source.trendAnnotations,
            since: start,
            asOf: source.snapshot.timestamp
        )
    }

    var net: Int64 {
        let start = source.snapshot.timestamp.addingTimeInterval(-window.durationSeconds)
        return netChange(since: start)?.deltaBytes ?? inventory.net
    }
    var capacityGroups: [StorageGroup] { inventory.capacityGroups }
    var filteredExploreItems: [ClassifiedItem] { exploration.items }
    var exploreGroups: [StorageGroup] { exploration.groups }
    var hierarchyRoots: [HierarchyTreeNode] { exploration.roots }

    func activeEvent(for rule: AlertRule, now: Date = .now) -> AlertEvent? {
        guard rule.isEnabled, (rule.snoozedUntil ?? .distantPast) <= now,
              let latest = source.alertEvents.filter({ $0.ruleId == rule.id }).max(by: { $0.triggeredAt < $1.triggeredAt }),
              latest.isActive else { return nil }
        return latest
    }

    func explore(_ category: PurposeCategory) {
        resetExplore()
        filters = [ExploreFilter(dimension: .purpose, value: category.rawValue)]
        dimension = .items
        tab = .explore
    }

    func resetExplore() {
        query = ""
        filters = []
        selectedGroup = nil
        dimension = .purpose
        mode = .list
    }

    func drill(_ group: StorageGroup, by next: ExploreDimension = .items) {
        guard group.dimension != .items else { return }
        filters.removeAll { $0.dimension == group.dimension }
        filters.append(ExploreFilter(dimension: group.dimension, value: group.key))
        dimension = next
        selectedGroup = nil
    }

    func popFilter() {
        guard let last = filters.popLast() else { return }
        dimension = last.dimension
        selectedGroup = last.id
    }

    private final class Inventory {
        let revision: Int
        let window: TimeWindow
        let items: [ClassifiedItem]
        let changes: [DeltaEntry]
        var exploration: Exploration?

        init(revision: Int, window: TimeWindow, items: [ClassifiedItem], changes: [DeltaEntry]) {
            self.revision = revision
            self.window = window
            self.items = items
            self.changes = changes
        }

        lazy var topMovers = changes.filter { $0.deltaBytes != 0 && $0.item.purpose != .unattributed }.sorted {
            if $0.deltaBytes.magnitude == $1.deltaBytes.magnitude {
                return $0.item.allocatedBytes > $1.item.allocatedBytes
            }
            return $0.deltaBytes.magnitude > $1.deltaBytes.magnitude
        }
        lazy var accountingAdjustments = changes.filter { $0.deltaBytes != 0 && $0.item.purpose == .unattributed }.sorted {
            $0.deltaBytes.magnitude > $1.deltaBytes.magnitude
        }
        lazy var net = changes.reduce(Int64(0)) { $0 + $1.deltaBytes }
        lazy var deltaByID = Dictionary(changes.map { ($0.id, $0.deltaBytes) }, uniquingKeysWith: +)
        lazy var capacityGroups = DeltaEngine.groupItems(items, deltasById: deltaByID, dimension: .purpose)
    }

    private final class Exploration {
        let dimension: ExploreDimension
        let filters: [ExploreFilter]
        let query: String
        let items: [ClassifiedItem]
        let deltas: [String: Int64]

        init(inventory: Inventory, dimension: ExploreDimension, filters: [ExploreFilter], query: String) {
            self.dimension = dimension
            self.filters = filters
            self.query = query
            items = filters.isEmpty && query.isEmpty ? inventory.items :
                DeltaEngine.filterItems(inventory.items, filters: filters, searchQuery: query)
            deltas = inventory.deltaByID
        }

        lazy var groups = DeltaEngine.groupItems(items, deltasById: deltas, dimension: dimension)
        lazy var roots = DeltaEngine.buildHierarchyTree(items: items, deltasById: deltas)
    }
}

extension TimeWindow {
    func label(observed elapsed: TimeInterval?) -> String {
        guard let elapsed, elapsed < durationSeconds * 0.75 else { return rawValue }
        let minutes = Int(max(0, elapsed) / 60)
        let observed = minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" :
            minutes > 0 ? "\(minutes)m" : "\(Int(max(0, elapsed)))s"
        return "\(rawValue) (\(observed) observed)"
    }
}

extension StorageGroup {
    var item: ClassifiedItem? { dimension == .items ? topItems.first : nil }
    var title: String { item?.name ?? key }
}

private func gb(_ value: Double) -> Int64 { Int64((value * 1e9).rounded()) }

@MainActor @Observable final class DemoDataSource: DiskPulseDataSource {
    var reportWindow: TimeWindow = .h2
    private(set) var snapshot: APFSContainerSnapshot
    let items: [ClassifiedItem]
    let deltas: [TimeWindow: [DeltaEntry]]
    let trendPoints: [TrendPoint]
    let trendAnnotations: [TrendAnnotation]
    private(set) var alertRules: [AlertRule]
    private(set) var alertEvents: [AlertEvent]
    let coverage: CoverageReport
    let inventoryRevision = 0
    let lastError: String? = nil
    var lastSuccessfulScanAt: Date? { snapshot.timestamp }
    let baselineElapsedByWindow = Dictionary(uniqueKeysWithValues: TimeWindow.allCases.map { ($0, $0.durationSeconds) })
    let watcherHealth = WatcherHealth.live
    let monitoringMode = MonitoringMode.readOnly
    let estimatedCPUPercent = 0.3
    private(set) var isScanning = false
    var scanProgressText: String? { isScanning ? "Refreshing snapshot…" : nil }

    init(now: Date = .now) {
        let volumes: [APFSVolumeInfo] = [
            .init(id: "disk3s5", name: "Data", role: "Data", mountPoint: "/System/Volumes/Data", capacityConsumedBytes: gb(636.0)),
            .init(id: "disk3s1", name: "Macintosh HD", role: "System", mountPoint: "/", capacityConsumedBytes: gb(14.0), isSealed: true),
            .init(id: "disk3s6", name: "VM", role: "VM", mountPoint: "/System/Volumes/VM", capacityConsumedBytes: gb(11.2)),
            .init(id: "disk3s2", name: "Preboot", role: "Preboot", mountPoint: "/System/Volumes/Preboot", capacityConsumedBytes: gb(9.5)),
            .init(id: "disk3s7", name: "Nix Store", role: "None", mountPoint: "/nix", capacityConsumedBytes: gb(7.8)),
            .init(id: "disk3s3", name: "Recovery", role: "Recovery", mountPoint: nil, capacityConsumedBytes: gb(1.5))
        ]
        snapshot = APFSContainerSnapshot(timestamp: now, containerReference: "disk3", capacityCeilingBytes: gb(1000.0),
            capacityInUseBytes: gb(680.0), strictFreeBytes: gb(320.0), availableImportantBytes: gb(336.0), volumes: volumes)
        coverage = CoverageReport(hasFullDiskAccess: false, attributedFraction: 1 - 1.5 / 680.0,
            unattributedBytes: gb(1.5), permissionLimitedPaths: [
                .init(path: "~/Library/Mail", errnoCode: EPERM, isLikelyFDAFixable: true),
                .init(path: "~/Library/Messages", errnoCode: EPERM, isLikelyFDAFixable: true)
            ], localSnapshotCount: 0, datalessPlaceholderCount: 8420, hardLinkSavedBytes: gb(5.4), lastReconciledAt: now)

        var records = [ClassifiedItem]()
        var changes = [TimeWindow: [DeltaEntry]]()
        func add(_ name: String, _ path: String, _ size: Double, _ purpose: PurposeCategory, _ owner: String,
                 _ location: String, _ tier: CleanupTier, isDirectory: Bool? = true, volume: String = "Data", cap: Double? = nil,
                 flags: APFSFlags = [], process: String? = nil, note: String? = nil,
                 caveat: String = "Allocated blocks", change: [TimeWindow: Double] = [:]) {
            let item = ClassifiedItem(id: path, name: name, path: path, allocatedBytes: gb(size),
                logicalBytes: gb(cap ?? size), purpose: purpose, software: owner, location: location,
                cleanup: tier, volume: volume, safetyNote: note ?? tier.defaultGuidance, apfsCaveat: caveat, flags: flags,
                attribution: .init(confidence: process != nil ? .observedOpen :
                    (volume != "Data" || purpose == .unattributed ? .volumeTelemetry : .pathOwner),
                    processName: process, ownerLabel: owner), isDirectory: isDirectory)
            records.append(item)
            for window in TimeWindow.allCases {
                let delta = gb(change[window] ?? 0)
                changes[window, default: []].append(.init(item: item, window: window, deltaBytes: delta,
                                                          previousBytes: item.allocatedBytes - delta))
            }
        }
        add("Docker virtual disk", "~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", 84.5,
            .containersAndVMs, "Docker", "User Library", .manageInApp, isDirectory: false, cap: 128, flags: .sparse,
            process: "com.docker.virtualization",
            note: "Docker.raw is a sparse virtual disk. Review images and build caches in Docker Desktop before compacting it. Deleting the file directly can destroy containers and volumes.",
            caveat: "Sparse allocated blocks", change: [.m15: 2.1, .h1: 5.8, .h2: 9.4, .h24: 14.8, .d7: 24.5])
        add("Xcode DerivedData", "~/Library/Developer/Xcode/DerivedData", 22.0, .development, "Xcode & developer tools",
            "User Library", .manageInApp, flags: .cloneHeavy,
            note: "Build intermediates and indexes. Safe to clean from Xcode Settings → Storage when builds are idle.",
            caveat: "Shared APFS clones", change: [.m15: 0.6, .h1: 1.8, .h2: 3.2, .h24: 5.4, .d7: 8.2])
        add("Git worktrees", "~/Developer/worktrees", 16.4, .development, "Git worktrees", "Projects & workspace",
            .reviewProjects, flags: .gitWorktree, note: "Check checkouts for local changes and unpublished branches before pruning.",
            caveat: "Includes build caches", change: [.m15: 0.4, .h1: 1.2, .h2: 2.4, .h24: -18.5, .d7: -14.2])
        add("macOS & uv caches", "/private/var/folders", 18.6, .systemAndCaches, "macOS & uv", "Private & temp",
            .reviewCaches, flags: .cloneHeavy, note: "Leave system sandboxes to macOS. Cached wheels may share blocks with active environments.",
            caveat: "Shared APFS clones", change: [.m15: 0.2, .h1: 0.5, .h2: 1.1, .h24: 2.9, .d7: 4.7])
        add("APFS · VM (Swap)", "/System/Volumes/VM", 11.2, .systemAndCaches, "macOS", "APFS volumes",
            .systemManaged, volume: "VM", caveat: "Dynamic swap volume", change: [.h2: 0.4, .h24: 1.8, .d7: 1.1])
        add("pnpm package store", "~/Library/pnpm/store", 12.6, .development, "pnpm", "User Library", .manageInApp,
            flags: [.hardLinked, .cloneHeavy], caveat: "Clones and hard links", change: [.h2: -0.1, .h24: 0.4, .d7: 1.6])
        add("Workspace & projects", "~/workspace", 83.9, .development, "Projects & workspaces", "Projects & workspace",
            .reviewProjects, change: [.h24: -12.4, .d7: -8.2])
        add("Xcode, Homebrew & Rust", "/opt/homebrew", 46.5, .development, "Developer tools", "Shared & /opt",
            .manageInApp, change: [.h24: 0.2, .d7: 1.2])
        add("Nix Store", "/nix/store", 7.8, .development, "Nix", "APFS volumes", .manageInApp, volume: "Nix Store")
        add("Installed apps & support", "/Applications", 103.0, .appsAndSupport, "Applications", "Applications",
            .keepByDefault, change: [.h24: 0.3, .d7: 2.0])
        add("Local LLM model weights", "~/.cache/huggingface/hub/models--demo--Llama-3-70B-GGUF", 42.0, .aiAndModels,
            "Local AI models", "Hidden home", .manageInApp, change: [.d7: 42.0])
        add("AI coding tools data", "~/Library/Application Support/Claude", 13.6, .aiAndModels, "AI tools",
            "User Library", .keepByDefault, change: [.h24: 0.4, .d7: 1.8])
        add("Photos Library", "~/Pictures/Photos Library.photoslibrary", 46.0, .personal, "Photos", "Home folders",
            .archiveOrOffload, change: [.h24: 0.2, .d7: 1.1])
        add("Movies & media", "~/Movies", 28.9, .personal, "Media", "Home folders", .archiveOrOffload)
        for file in CleanupDemo.sample.files.prefix(2) {
            add(file.name, file.path, Double(file.bytes) / 1e9, .personal, "Downloads", "Home folders", .archiveOrOffload, isDirectory: false)
        }
        add("Linux Dev · Parallels", "~/Parallels/Linux Dev.pvm", 28.0, .containersAndVMs, "Parallels",
            "Home folders", .manageInApp, cap: 64, flags: .sparse, change: [.d7: 0.5])
        add("Backblaze", "/Library/Backblaze.bzpkg", 14.5, .backupsAndSync, "Backblaze", "Shared & Library", .keepByDefault)
        add("Dropbox local", "~/Library/CloudStorage/Dropbox", 16.0, .backupsAndSync, "Dropbox", "User Library",
            .keepByDefault, flags: .datalessCloud, caveat: "Cloud placeholders skipped", change: [.h24: 0.1, .d7: -0.3])
        add("macOS & system data", "/private/var/db", 47.0, .systemAndCaches, "macOS", "Private & temp", .systemManaged)
        for volume in volumes where ["System", "Preboot", "Recovery"].contains(volume.role) {
            add(volume.name, "APFS · " + volume.name, Double(volume.capacityConsumedBytes) / 1e9,
                .systemAndCaches, "macOS", "APFS volumes", .systemManaged, isDirectory: nil, volume: volume.name)
        }
        add("Data volume difference", "APFS · Data", 1.5, .unattributed, "APFS", "APFS volumes",
            .unclassified, isDirectory: nil, caveat: "Unattributed allocation")
        items = records
        deltas = changes

        func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }
        let anchors: [(Double, Double)] = [(720, 610), (480, 645), (300, 632), (168, 656.6), (72, 694),
            (24, 706), (12, 712), (7, 719), (5.8, 720), (5.75, 678), (3, 665), (2, 665.6),
            (1.95, 680), (1, 679), (0.52, 680), (0.51, 697), (0.5, 680.2), (0, 680.0)]
        var points: [TrendPoint] = []
        for (start, end) in zip(anchors, anchors.dropFirst()) {
            let count = max(1, Int((start.0 - end.0) / (start.0 > 168 ? 1 : 0.25)))
            for index in 0..<count {
                let fraction = Double(index) / Double(count)
                let used = start.1 + (end.1 - start.1) * fraction + sin(fraction * .pi * 4) * min(1.5, Double(count) / 20)
                points.append(.init(timestamp: ago(start.0 + (end.0 - start.0) * fraction),
                    usedBytes: gb(used), strictFreeBytes: gb(1000.0 - used), availableImportantBytes: gb(1016.0 - used)))
            }
        }
        points.append(.init(timestamp: now, usedBytes: gb(680.0), strictFreeBytes: gb(320.0), availableImportantBytes: gb(336.0)))
        trendPoints = points
        trendAnnotations = [
            .init(timestamp: ago(5.75), label: "Worktree & build cleanup", deltaBytes: gb(-42.0), isPositiveGrowth: false),
            .init(timestamp: ago(1.95), label: "Docker builds", deltaBytes: gb(14.4), isPositiveGrowth: true),
            .init(timestamp: ago(0.51), label: "File open in Xcode (+17.0 GB)", deltaBytes: gb(17), isPositiveGrowth: true),
            .init(timestamp: ago(0.5), label: "Space reclaimed", deltaBytes: gb(-16.8), isPositiveGrowth: false)
        ]
        let growth = AlertRule(id: "growth", title: "Rapid storage burn", kind: .burnRateSpike, thresholdBytes: gb(5), window: .h1)
        let docker = AlertRule(id: "docker", title: "Docker.raw", kind: .pathBudget, thresholdBytes: gb(80), targetMatch: records[0].path)
        let derived = AlertRule(id: "derived-data", title: "Xcode DerivedData", kind: .pathBudget, thresholdBytes: gb(25),
                                targetMatch: "~/Library/Developer/Xcode/DerivedData")
        let floor = AlertRule(id: "floor", title: "Low free space", kind: .lowFreeSpace, thresholdBytes: gb(100))
        alertRules = [growth, docker, derived, floor]
        func event(_ rule: AlertRule, _ hoursAgo: Double, _ value: Double, recovered: Bool = false) -> AlertEvent {
            AlertEvent(ruleId: rule.id, triggeredAt: ago(hoursAgo), title: rule.title,
                       detail: "\(recovered ? "Recovered" : "Triggered") at \(value) GB", observedBytes: gb(value),
                       isActive: !recovered, thresholdBytes: rule.thresholdBytes)
        }
        alertEvents = [
            event(growth, 0.3, 8), event(docker, 0.55, 84.5),
            event(derived, 1.2, 22, recovered: true), event(derived, 1.8, 31.2),
            event(floor, 18, 112, recovered: true), event(floor, 18.3, 94),
            event(growth, 20, 3.2, recovered: true), event(growth, 20.5, 6.1),
            event(docker, 26, 72, recovered: true), event(docker, 27, 82),
            event(derived, 28, 18, recovered: true), event(derived, 28.2, 27),
            event(growth, 34, 4, recovered: true), event(growth, 34.8, 7.5),
            event(floor, 48, 130, recovered: true), event(floor, 48.7, 91)
        ]
    }

    func refreshNow() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        try? await Task.sleep(for: .milliseconds(500))
        snapshot = .init(containerReference: snapshot.containerReference, capacityCeilingBytes: snapshot.capacityCeilingBytes,
            capacityInUseBytes: snapshot.capacityInUseBytes, strictFreeBytes: snapshot.strictFreeBytes,
            availableImportantBytes: snapshot.availableImportantBytes, volumes: snapshot.volumes)
    }

    func resetBaseline() async {}

    func updateAlertRule(_ rule: AlertRule) async {
        guard let index = alertRules.firstIndex(where: { $0.id == rule.id }) else { return }
        alertRules[index] = rule
        let observed: Int64
        switch rule.kind {
        case .lowFreeSpace: observed = snapshot.strictFreeBytes
        case .burnRateSpike: observed = deltas[rule.window ?? .h1]?.reduce(0) { $0 + $1.deltaBytes } ?? 0
        case .pathBudget, .softwareBudget:
            let target = rule.targetMatch ?? ""
            let prefix = ((target as NSString).expandingTildeInPath as NSString).standardizingPath
            observed = items.filter { item in
                if rule.kind == .softwareBudget { return item.software.localizedCaseInsensitiveContains(target) }
                let path = (item.path as NSString).expandingTildeInPath
                return path == prefix || path.hasPrefix(prefix == "/" ? "/" : prefix + "/")
            }.reduce(0) { $0 + $1.allocatedBytes }
        }
        guard rule.isEnabled, (rule.snoozedUntil ?? .distantPast) <= Date.now else { return }
        let triggered = rule.kind == .lowFreeSpace ? observed < rule.thresholdBytes : observed > rule.thresholdBytes
        if (alertEvents.first { $0.ruleId == rule.id }?.isActive ?? false) != triggered {
            alertEvents.insert(.init(ruleId: rule.id, title: rule.title,
                detail: "\(triggered ? "Triggered" : "Cleared") at \(ByteFormatting.decimalString(observed))",
                observedBytes: observed, isActive: triggered, thresholdBytes: rule.thresholdBytes), at: 0)
        }
    }

    func addAlertRule(_ rule: AlertRule) async {
        alertRules.append(rule)
        await updateAlertRule(rule)
    }

    func snoozeAlert(ruleId: String, minutes: Int) async {
        guard let i = alertRules.firstIndex(where: { $0.id == ruleId }) else { return }
        alertRules[i].snoozedUntil = Date().addingTimeInterval(Double(minutes) * 60)
    }

    func exportReport(format: String, redactPersonalPaths: Bool, to url: URL) async throws {
        guard let format = ReportFormat(rawValue: format.lowercased()) else { throw CocoaError(.fileWriteUnknown) }
        let data = ReportExporter.export(container: snapshot, items: items, deltas: deltas[reportWindow] ?? [],
            coverage: coverage, window: reportWindow, format: format, redactPersonalPaths: redactPersonalPaths)
        try data.write(to: url, options: .atomic)
    }

    @ObservationIgnored private let demoDiagnostics: DiagnosticsRecorder = {
        let recorder = DiagnosticsRecorder()
        recorder.recordFullScan(files: 1_840_000, bytes: 680_000_000_000, durationSec: 28.4)
        recorder.recordFSEventBatch(rawCount: 14, affectedCount: 2, requiresFullRescan: false, firstPath: "~/Developer/worktrees")
        recorder.recordIncrementalScan(targets: ["~/Developer/worktrees"], files: 1_840, bytes: 16_400_000_000, durationMs: 42.6)
        recorder.recordSQLiteWrite(table: "bucket_history", payloadBytes: 24_800)
        return recorder
    }()

    func fetchDiagnostics() async -> DiagnosticsSnapshot? {
        demoDiagnostics.snapshot(
            cpuPercent: estimatedCPUPercent,
            trackedNodesCount: items.count,
            trackedLargeFilesCount: 12,
            permissionLimitedCount: coverage.permissionLimitedPaths.count,
            watcherHealth: watcherHealth,
            isScanning: isScanning,
            databasePath: nil
        )
    }

    func setDiagnosticsLogging(_ enabled: Bool) async {
        demoDiagnostics.verboseLoggingEnabled = enabled
    }

    func resetDiagnostics() async {
        demoDiagnostics.reset()
    }

    func exportDiagnostics(redactPersonalPaths: Bool, to url: URL) async throws {
        guard let snapshot = await fetchDiagnostics() else { throw CocoaError(.fileNoSuchFile) }
        let data = DiagnosticsRecorder.exportJSON(snapshot, redactPersonalPaths: redactPersonalPaths)
        try data.write(to: url, options: .atomic)
    }

    func applyMonitoringSettings(incrementalInterval: TimeInterval, excludedPaths: [String], enableGitInspection: Bool) async {}
}
