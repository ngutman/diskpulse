import Darwin
import Foundation

public struct CoordinatorSnapshotState: Sendable {
    public let container: APFSContainerSnapshot
    public let items: [ClassifiedItem]
    public let deltasByWindow: [TimeWindow: [DeltaEntry]]
    public let trendPointsByWindow: [TimeWindow: [TrendPoint]]
    public let annotationsByWindow: [TimeWindow: [TrendAnnotation]]
    public let alertRules: [AlertRule]
    public let alertEvents: [AlertEvent]
    public let coverage: CoverageReport
    public let watcherHealth: WatcherHealth
    public let monitoringMode: MonitoringMode
    public let estimatedCPUPercent: Double
    public let isScanning: Bool
    public let scanProgressText: String?
    public let lastUpdatedAt: Date
    public let lastError: String?
    public let lastSuccessfulScanAt: Date?
    public let baselineElapsedByWindow: [TimeWindow: TimeInterval]
    public let inventoryRevision: Int

    public init(container: APFSContainerSnapshot, items: [ClassifiedItem], deltasByWindow: [TimeWindow: [DeltaEntry]],
                trendPointsByWindow: [TimeWindow: [TrendPoint]], annotationsByWindow: [TimeWindow: [TrendAnnotation]],
                alertRules: [AlertRule], alertEvents: [AlertEvent], coverage: CoverageReport, watcherHealth: WatcherHealth,
                monitoringMode: MonitoringMode, estimatedCPUPercent: Double, isScanning: Bool, scanProgressText: String?,
                lastUpdatedAt: Date, lastError: String? = nil, lastSuccessfulScanAt: Date? = nil,
                baselineElapsedByWindow: [TimeWindow: TimeInterval] = [:], inventoryRevision: Int = 0) {
        self.container = container
        self.items = items
        self.deltasByWindow = deltasByWindow
        self.trendPointsByWindow = trendPointsByWindow
        self.annotationsByWindow = annotationsByWindow
        self.alertRules = alertRules
        self.alertEvents = alertEvents
        self.coverage = coverage
        self.watcherHealth = watcherHealth
        self.monitoringMode = monitoringMode
        self.estimatedCPUPercent = estimatedCPUPercent
        self.isScanning = isScanning
        self.scanProgressText = scanProgressText
        self.lastUpdatedAt = lastUpdatedAt
        self.lastError = lastError
        self.lastSuccessfulScanAt = lastSuccessfulScanAt
        self.baselineElapsedByWindow = baselineElapsedByWindow
        self.inventoryRevision = inventoryRevision
    }
}

public actor DiskPulseCoordinator {
    public static let defaultAppSupportPath = NSHomeDirectory() + "/Library/Application Support/DiskPulse/storage.sqlite"
    public static var defaultScanRoots: [String] {
        ["/System/Volumes/Data"] + (FileManager.default.fileExists(atPath: "/nix") ? ["/nix"] : [])
    }

    private let volumeCollector: any VolumeCollecting
    private let scanner: any FileScanning
    private let watcher: any FileWatching
    private let processSampler: any ProcessSampling
    private var ruleEngine: any RuleClassifying
    private let database: (any StoragePersisting)?
    private let alertEngine: AlertEngine
    private let roots: [String]
    private var customExcludedPaths: [String] = []
    private let ignoredDirectory: String?
    private let databasePath: String?
    public let diagnostics: DiagnosticsRecorder

    private var session: UUID?
    private var watching = false
    private var timer: Task<Void, Never>?
    private var incrementalWakeTask: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var pendingProbeRefresh = false
    private var probeInFlight = false
    private var isRunningFullScan = false
    private var pendingFullScan = false
    private var pendingRoots = Set<String>()
    private var cleanupRoots = Set<String>()
    private var targetCooldownUntil: [String: Date] = [:]
    private var scanID: UUID?
    private var progress: String?
    private var lastProgress = ContinuousClock.now
    private var lastReconciled: Date?
    private var lastDriftRescanAt: Date?
    private let driftRescanCooldown: TimeInterval
    private let persistenceInterval: TimeInterval
    private var incrementalScanInterval: TimeInterval
    private var lastIncrementalScanAt = Date.distantPast
    private var lastBucketPersistAt = Date.distantPast
    private var lastItemsPersistAt = Date.distantPast
    private var lastPersistedUsedBytes: Int64?
    private var lastVolumePersistAt = Date.distantPast
    private var lastVolumePersistedUsedBytes: Int64?
    private var lastCursorPersistAt = Date.distantPast
    private var pendingCursorId: UInt64?
    private var lastCompaction = Date.distantPast
    private var reconciledGap: Int64?
    private var driftChecks = 0
    private var cpu = CPUUsage()
    private var index = ScanIndex()
    private var revision = 0
    private var inventoryVersion = 0
    private var lastRebuiltRevision = -1
    private var lastRebuiltUsedBytes: Int64?
    private var lastRebuiltVolumesCount = -1
    private var lastDeltaVersion = -1
    private var lastDeltaComputedAt = Date.distantPast
    private var files: [String: ClassifiedItem] = [:]
    private var hasFDA = false
    private var container: APFSContainerSnapshot?
    private var items: [ClassifiedItem] = []
    private var savedItems: [ClassifiedItem] = []
    private var rules: [AlertRule] = []
    private var events: [AlertEvent] = []
    private var deltas: [TimeWindow: [DeltaEntry]] = [:]
    private var points: [TimeWindow: [TrendPoint]] = [:]
    private var annotations: [TimeWindow: [TrendAnnotation]] = [:]
    private var recentFileChanges: [ObservedFileChange] = []
    private var subscribers: [UUID: AsyncStream<CoordinatorSnapshotState>.Continuation] = [:]
    public private(set) var currentState: CoordinatorSnapshotState?
    private var scanError: String?
    private var serviceError: String?
    public var lastError: String? { scanError ?? serviceError }
    private var lastSuccessfulScanAt: Date?
    private var baselineElapsed: [TimeWindow: TimeInterval] = [:]
    private var retry: Task<Void, Never>?
    private var failedAttempts = 0
    private let retrySleep: @Sendable (Duration) async throws -> Void

    public init(
        volumeCollector: any VolumeCollecting = APFSVolumeCollector(),
        scanner: any FileScanning = FastFileScanner(),
        watcher: any FileWatching = FSEventsWatcher(),
        processSampler: any ProcessSampling = ProcessAttributionSampler(),
        ruleEngine: any RuleClassifying = RuleEngine(),
        database: (any StoragePersisting)? = nil,
        alertEngine: AlertEngine = AlertEngine(),
        scanRoots: [String] = DiskPulseCoordinator.defaultScanRoots,
        databasePath: String = DiskPulseCoordinator.defaultAppSupportPath,
        driftRescanCooldown: TimeInterval = 900,
        persistenceInterval: TimeInterval? = nil,
        incrementalScanInterval: TimeInterval? = nil,
        diagnostics: DiagnosticsRecorder = DiagnosticsRecorder(),
        retrySleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.driftRescanCooldown = driftRescanCooldown
        let isProductionOnDisk = database == nil && databasePath != ":memory:"
        // Coalesce on-disk SQLite writes to 5 minutes and incremental FSEvent rescans
        // to 12 seconds in production to keep idle CPU <1% and SSD writes minimal.
        self.persistenceInterval = persistenceInterval ?? (isProductionOnDisk ? 300 : 0)
        self.incrementalScanInterval = incrementalScanInterval ?? (isProductionOnDisk ? 12 : 0)
        self.diagnostics = diagnostics
        self.databasePath = database == nil ? (databasePath as NSString).expandingTildeInPath : nil
        self.retrySleep = retrySleep
        self.volumeCollector = volumeCollector
        self.scanner = scanner
        self.watcher = watcher
        self.processSampler = processSampler
        self.ruleEngine = ruleEngine
        self.alertEngine = alertEngine
        roots = BurstCoalescer.coalesce(scanRoots, maxDepth: 0)
        ignoredDirectory = database == nil ? (databasePath as NSString).deletingLastPathComponent : nil
        do {
            self.database = try database ?? StorageDatabase(path: databasePath, diagnostics: diagnostics)
        } catch {
            self.database = nil
            serviceError = error.localizedDescription
            diagnostics.record(category: .error, summary: "Database init failed", detail: error.localizedDescription)
        }
    }

    deinit {
        retry?.cancel()
        incrementalWakeTask?.cancel()
        worker?.cancel()
        timer?.cancel()
        watcher.stop()
        for stream in subscribers.values { stream.finish() }
    }

    /// Each subscriber gets the latest snapshot immediately, even if it attaches after start().
    public func states() -> AsyncStream<CoordinatorSnapshotState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<CoordinatorSnapshotState>.makeStream(bufferingPolicy: .bufferingNewest(4))
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        subscribers[id] = continuation
        if let currentState { continuation.yield(currentState) }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    public func start() {
        guard session == nil else { return }
        let id = UUID()
        session = id
        index = ScanIndex()
        lastRebuiltRevision = -1
        lastRebuiltUsedBytes = nil
        lastRebuiltVolumesCount = -1
        lastDeltaVersion = -1
        lastDeltaComputedAt = .distantPast
        lastReconciled = nil
        lastSuccessfulScanAt = nil
        failedAttempts = 0
        scanError = nil
        baselineElapsed.removeAll()
        recentFileChanges.removeAll()
        reconciledGap = nil
        hasFDA = false
        container = nil
        currentState = nil
        let now = Date()
        rules = stored { try $0.loadAlertRules() } ?? []
        if rules.isEmpty {
            rules = AlertEngine.defaultRules
            stored { try $0.saveAlertRules(rules) }
        }
        events = stored { try $0.loadRecentAlertEvents(limit: 500) } ?? []
        items = stored { try $0.loadCurrentItems() } ?? []
        savedItems = items
        items = items.map { $0.expiringObservation(at: now) }
        files = Dictionary(items.filter { $0.attribution.confidence != .volumeTelemetry }.map { ($0.id, $0) },
                           uniquingKeysWith: { _, last in last })
        let history = stored { try $0.loadTrendPoints(window: .d30, now: now) } ?? []
        let marks = stored { try $0.loadTrendAnnotations(window: .d30, now: now) } ?? []
        for window in TimeWindow.allCases {
            let from = now.addingTimeInterval(-window.durationSeconds)
            points[window] = history.filter { $0.timestamp >= from }
            annotations[window] = marks.filter { $0.timestamp >= from }
        }
        progress = "Checking storage…"
        if let last = history.last {
            container = APFSContainerSnapshot(timestamp: last.timestamp, containerReference: "Cached",
                capacityCeilingBytes: last.usedBytes + last.strictFreeBytes, capacityInUseBytes: last.usedBytes,
                strictFreeBytes: last.strictFreeBytes, availableImportantBytes: last.availableImportantBytes, volumes: [])
            computeDeltas(now)
            publish()
        }
        let cursor = stored { try $0.loadLastFSEventId() } ?? nil
        do {
            try watcher.start(paths: roots, sinceEventId: cursor) { [weak self] batch in
                Task { await self?.receive(batch, session: id) }
            }
            watching = true
        } catch { serviceError = error.localizedDescription }
        enqueueFullScan()
        timer = Task(priority: .utility) { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                tick += 1
                await self?.poll(tick: tick)
            }
        }
    }

    public func stop() {
        guard session != nil else { return }
        session = nil
        watcher.stop()
        watching = false
        timer?.cancel()
        timer = nil
        incrementalWakeTask?.cancel()
        incrementalWakeTask = nil
        retry?.cancel()
        worker?.cancel()
        worker = nil
        pendingRoots.removeAll()
        cleanupRoots.removeAll()
        pendingFullScan = false
        isRunningFullScan = false
        targetCooldownUntil.removeAll()
        scanID = nil
        progress = nil
        // Flush any coalesced in-memory state cleanly on shutdown.
        let now = Date()
        if let cursor = pendingCursorId {
            stored { try $0.saveLastFSEventId(cursor) }
            pendingCursorId = nil
        }
        if lastReconciled != nil && !items.isEmpty && items != savedItems {
            stored {
                try $0.saveCurrentItems(items)
                try $0.saveBucketSnapshot(timestamp: now, items: items)
                savedItems = items
                lastBucketPersistAt = now
                lastItemsPersistAt = now
            }
        }
        if let container {
            stored { try $0.saveContainerSample(container) }
            lastVolumePersistAt = now
        }
        publish()
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    /// Refresh only affected directories and container telemetry, even during target cooldown.
    package func refreshAfterCleanup(_ files: [CleanupFile]) async {
        guard let id = session, !files.isEmpty else { return }
        let folders = Set(files.compactMap { file -> String? in
            let location: (category: CleanupCategory, path: String)
            if file.category == .selected {
                location = (.selected, RuleEngine.normalizedPath(file.path))
            } else if let found = CleanupCategory.location(file.path), found.category == file.category {
                location = found
            } else {
                return nil
            }
            guard CleanupCategory.accepts(location) else { return nil }
            return (location.path as NSString).deletingLastPathComponent
        })
        guard !folders.isEmpty else { return }
        let paths = Set(folders.union(["~/.Trash"]).compactMap { watchedPath(($0 as NSString).expandingTildeInPath) })
        if !paths.isEmpty, lastReconciled != nil || isRunningFullScan {
            cleanupRoots.formUnion(paths)
            pendingRoots.formUnion(paths)
            startWorker()
        }
        await collectVolume(full: true)
        guard session == id, !Task.isCancelled else { return }
        rebuild(persist: false)
    }

    public func refreshNow() async {
        if session == nil { start() } else {
            failedAttempts = 0
            enqueueFullScan()
        }
        await worker?.value
    }

    /// Re-anchors What Changed baselines to the current snapshot without deleting
    /// volume trend history (useful after granting new folder permissions).
    public func resetBaseline() async {
        guard !items.isEmpty else { return }
        let now = Date()
        stored {
            try $0.clearBucketHistory(before: now)
            try $0.saveBucketSnapshot(timestamp: now, items: items)
            lastBucketPersistAt = now
        }
        diagnostics.record(category: .persistence, summary: "Baseline reset to current snapshot")
        computeDeltas(now)
        inventoryVersion += 1
        lastDeltaVersion = inventoryVersion
        lastDeltaComputedAt = now
        evaluateAlerts(now)
        publish()
    }

    public func updateAlertRule(_ rule: AlertRule) {
        guard let i = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[i] = rule
        saveRules()
    }

    public func addAlertRule(_ rule: AlertRule) {
        if rules.contains(where: { $0.id == rule.id }) { updateAlertRule(rule); return }
        rules.append(rule)
        saveRules()
    }

    public func snoozeAlert(ruleId: String, minutes: Int) {
        guard var rule = rules.first(where: { $0.id == ruleId }) else { return }
        rule.snoozedUntil = minutes > 0 ? Date().addingTimeInterval(Double(minutes) * 60) : nil
        updateAlertRule(rule)
    }

    private func saveRules() {
        stored { try $0.saveAlertRules(rules) }
        evaluateAlerts(Date())
        publish()
    }

    public func exportReport(format: ReportFormat, redactPersonalPaths: Bool = true, window: TimeWindow) -> Data {
        guard let state = currentState else { return Data() }
        return ReportExporter.export(container: state.container, items: state.items,
            deltas: state.deltasByWindow[window] ?? [], coverage: state.coverage, window: window,
            format: format, redactPersonalPaths: redactPersonalPaths)
    }

    public func diagnosticsSnapshot() -> DiagnosticsSnapshot {
        let health: WatcherHealth
        if progress != nil { health = lastReconciled == nil ? .indexing : .reconciling }
        else { health = watching && lastReconciled != nil && scanError == nil ? .live : .idle }
        return diagnostics.snapshot(
            cpuPercent: cpu.percent(),
            trackedNodesCount: index.nodes.count,
            trackedLargeFilesCount: index.tracked.count,
            permissionLimitedCount: index.limited.count,
            watcherHealth: health,
            isScanning: progress != nil,
            databasePath: databasePath
        )
    }

    public func setDiagnosticsLogging(enabled: Bool) {
        diagnostics.verboseLoggingEnabled = enabled
    }

    public func resetDiagnostics() {
        diagnostics.reset()
    }

    public func exportDiagnostics(redactPersonalPaths: Bool = true) -> Data {
        DiagnosticsRecorder.exportJSON(diagnosticsSnapshot(), redactPersonalPaths: redactPersonalPaths)
    }

    public func updateMonitoringSettings(
        incrementalInterval: TimeInterval? = nil,
        excludedPaths: [String]? = nil,
        enableGitInspection: Bool? = nil
    ) {
        if let incrementalInterval, incrementalInterval.isFinite {
            self.incrementalScanInterval = min(3600, max(0, incrementalInterval))
            if let id = session, incrementalWakeTask != nil, !pendingRoots.isEmpty {
                incrementalWakeTask?.cancel()
                incrementalWakeTask = nil
                scheduleIncrementalWorker(session: id)
            }
        }
        if let excludedPaths {
            self.customExcludedPaths = Self.normalizeCustomExcludedPaths(excludedPaths)
        }
        if let enableGitInspection, ruleEngine is RuleEngine {
            self.ruleEngine = RuleEngine(enableGitContentInspection: enableGitInspection)
        }
    }

    private static func normalizeCustomExcludedPaths(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in raw {
            guard let value = StorageExclusion.normalized(entry) else { continue }
            let path = StorageExclusion.absolute(value)
            if seen.insert(path.lowercased()).inserted { result.append(path) }
        }
        return result
    }

    private func isCustomExcluded(path: String, plain: String) -> Bool {
        guard !customExcludedPaths.isEmpty else { return false }
        var candidates = [plain, path]
        if plain.hasPrefix("/private/") {
            candidates.append(String(plain.dropFirst("/private".count)))
        } else if plain.under("/var", "/tmp", "/etc") {
            candidates.append("/private" + plain)
        }
        return customExcludedPaths.contains { excluded in
            var variants = [excluded]
            if excluded.hasPrefix("/private/") {
                variants.append(String(excluded.dropFirst("/private".count)))
            } else if excluded.under("/var", "/tmp", "/etc") {
                variants.append("/private" + excluded)
            }
            return candidates.contains { candidate in
                variants.contains { candidate.lowercased().under($0.lowercased()) }
            }
        }
    }

    @discardableResult
    private func stored<T>(_ operation: (any StoragePersisting) throws -> T) -> T? {
        guard let database else { return nil }
        do { return try operation(database) }
        catch { serviceError = error.localizedDescription; return nil }
    }

    private func scheduleRetry() {
        failedAttempts += 1
        guard failedAttempts < 5, let id = session else { return }
        let delay = Duration.seconds(min(60, 15 << (failedAttempts - 1)))
        retry = Task(priority: .utility) { [weak self, retrySleep] in
            do { try await retrySleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.retryStartup(id)
        }
    }

    private func retryStartup(_ id: UUID) {
        guard session == id, lastReconciled == nil, !Task.isCancelled else { return }
        enqueueFullScan()
    }

    private func enqueueFullScan() {
        retry?.cancel()
        retry = nil
        pendingFullScan = true
        startWorker()
    }

    private func receive(_ batch: FileSystemBatchEvent, session id: UUID) {
        guard session == id else { return }
        let paths = batch.affectedRoots.compactMap(watchedPath)
        guard batch.requiresFullRescan || !paths.isEmpty else { return }
        diagnostics.recordFSEventBatch(
            rawCount: batch.rawEventCount,
            affectedCount: paths.count,
            requiresFullRescan: batch.requiresFullRescan,
            firstPath: paths.first
        )
        if batch.lastEventId != 0 {
            let now = Date()
            if persistenceInterval <= 0 || now.timeIntervalSince(lastCursorPersistAt) >= min(60, persistenceInterval) {
                stored { try $0.saveLastFSEventId(batch.lastEventId) }
                lastCursorPersistAt = now
                pendingCursorId = nil
            } else {
                pendingCursorId = batch.lastEventId
            }
        }
        // Never replace a cached full inventory with a partial startup result.
        if lastReconciled == nil && scanError != nil && worker == nil { return }
        // While the initial startup full scan is already walking the entire disk,
        // ignore replayed history events so we don't immediately start a redundant
        // second full scan the moment startup completes.
        if lastReconciled == nil && isRunningFullScan { return }
        if batch.requiresFullRescan {
            incrementalWakeTask?.cancel()
            incrementalWakeTask = nil
            pendingFullScan = true
            startWorker()
        } else {
            pendingRoots.formUnion(paths)
            scheduleIncrementalWorker(session: id)
        }
    }

    private func scheduleIncrementalWorker(session id: UUID) {
        guard worker == nil else { return }
        if incrementalScanInterval <= 0 {
            startWorker()
            return
        }
        let elapsed = Date().timeIntervalSince(lastIncrementalScanAt)
        let remaining = incrementalScanInterval - elapsed
        if remaining <= 0 {
            incrementalWakeTask?.cancel()
            incrementalWakeTask = nil
            startWorker()
            return
        }
        guard incrementalWakeTask == nil else { return }
        incrementalWakeTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            await self?.fireIncrementalWake(session: id)
        }
    }

    private func fireIncrementalWake(session id: UUID) {
        incrementalWakeTask = nil
        guard session == id, !Task.isCancelled, pendingFullScan || !pendingRoots.isEmpty else { return }
        startWorker()
    }

    private func watchedPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let data = "/System/Volumes/Data"
        let plain = path.hasPrefix(data + "/") ? String(path.dropFirst(data.count)) : path
        if let ignoredDirectory, plain.under(ignoredDirectory) { return nil }
        if isCustomExcluded(path: path, plain: plain) { return nil }
        if roots.contains(data), path != data,
           plain.under("/.fseventsd", "/.Spotlight-V100", "/Volumes", "/dev", "/System/Volumes") { return nil }
        var candidates = [path, plain]
        if plain.hasPrefix("/private/") { candidates.append(String(plain.dropFirst("/private".count))) }
        if plain.under("/var", "/tmp", "/etc") { candidates.append("/private" + plain) }
        candidates.append(data + plain)
        return candidates.first { candidate in roots.contains { $0 == "/" || candidate.under($0) } }
    }

    // Events arriving during a scan are coalesced for the next pass.
    private func startWorker() {
        guard worker == nil else { return }
        worker = Task(priority: .utility) { [weak self] in await self?.drainScans() }
    }

    private final class ScanActivityGuard: @unchecked Sendable {
        private let token: NSObjectProtocol
        init(reason: String) {
            token = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: reason
            )
        }
        deinit {
            ProcessInfo.processInfo.endActivity(token)
        }
    }

    private func drainScans() async {
        let activityGuard = ScanActivityGuard(reason: "DiskPulse storage scan")
        defer { _ = activityGuard }
        while !Task.isCancelled && (pendingFullScan || !pendingRoots.isEmpty) {
            let full = pendingFullScan
            let nowStart = Date()
            let rawTargets = full ? roots : index.targets(for: pendingRoots, roots: roots)
            let targets = full ? rawTargets : rawTargets.filter { target in
                if cleanupRoots.contains(where: { $0.under(target) }) { return true }
                guard let until = targetCooldownUntil[target] else { return true }
                return nowStart >= until
            }
            let urgent = cleanupRoots
            cleanupRoots.removeAll()
            pendingRoots.removeAll()
            pendingFullScan = false
            if !full && targets.isEmpty { continue }
            isRunningFullScan = full
            defer { isRunningFullScan = false }
            let scanStart = ContinuousClock.now
            let token = UUID()
            scanID = token
            if full {
                progress = "Scanning storage…"
                publish()
                await collectVolume(full: true)
                guard !Task.isCancelled else { return }
                rebuild(persist: false)
            }
            do {
                var next = full ? ScanIndex() : index
                var completedFiles = 0
                var completedBytes: Int64 = 0
                for target in targets {
                    try Task.checkCancellation()
                    guard let root = roots.first(where: { $0 == "/" || target.under($0) }) else { continue }
                    let directCleanup = !full && urgent.contains(target) && BurstCoalescer.isProtectedBoundary(target)
                    let shallowOnly = directCleanup || (!full && BurstCoalescer.isProtectedBoundary(target) && next.hasChildNodes(under: target))
                    let baseExcluded = FileScanOptions(rootPath: target).excludedPrefixes
                    let extraExcluded = customExcludedPaths.flatMap { p -> [String] in
                        var list = [p, "/System/Volumes/Data" + p]
                        if p.hasPrefix("/private/") {
                            let stripped = String(p.dropFirst("/private".count))
                            list.append(stripped)
                            list.append("/System/Volumes/Data" + stripped)
                        } else if p.under("/var", "/tmp", "/etc") {
                            let priv = "/private" + p
                            list.append(priv)
                            list.append("/System/Volumes/Data" + priv)
                        }
                        return list
                    }
                    var options = FileScanOptions(rootPath: target, volumeName: target.under("/nix") ? "Nix Store" : "Data",
                                                  maxDetailDepth: shallowOnly ? 1 : 12,
                                                  excludedPrefixes: baseExcluded + extraExcluded,
                                                  throttleIO: true,
                                                  expectedRootDevice: full ? nil : index.devices[root])
                    options.retainInodes = !shallowOnly
                    options.shallowDirectFilesOnly = shallowOnly
                    options.parallelize = full
                    // Foundation exposes these system aliases even after resolving
                    // temporaryDirectory. Validate the physical path, keeping stable UI IDs.
                    if root.under("/var", "/tmp", "/etc") { options.filesystemRoot = "/private" + target }
                    let baseFiles = completedFiles
                    let baseBytes = completedBytes
                    do {
                        let summary = try await scanner.scan(options: options) { [weak self] count, bytes in
                            guard full else { return }
                            Task { await self?.updateProgress(token, baseFiles + count, baseBytes + bytes) }
                        }
                        completedFiles += summary.totalFilesVisited
                        completedBytes += summary.totalAllocatedBytes
                        if shallowOnly {
                            next.replaceDirectFiles(of: target, with: summary)
                        } else {
                            next.replace(target, root: root, with: summary)
                        }
                    } catch let error as POSIXError where !full && [.ENOENT, .ELOOP, .EXDEV].contains(error.code) {
                        next.replace(target, root: root, with: nil)
                    } catch let error as POSIXError where !full && error.code == .ENOTDIR {
                        // Never delete an existing regular file when a directory open returns ENOTDIR.
                        // If an indexed directory was replaced by a regular file, rescan its containing directory.
                        if next.nodes[target]?.isDirectory == true {
                            let parent = (target as NSString).deletingLastPathComponent
                            if !parent.isEmpty && parent != target, let watched = watchedPath(parent) {
                                pendingRoots.insert(watched)
                            }
                        } else if next.tracked.contains(target) {
                            pendingProbeRefresh = true
                        }
                    } catch let error as POSIXError where !full && [.EACCES, .EPERM].contains(error.code) {
                        // A TCC- or SIP-protected subdirectory receiving an FSEvent is expected
                        // without Full Disk Access; record it under Coverage instead of failing the scan.
                        let entry = PermissionLimitedEntry(
                            path: target,
                            errnoCode: error.code.rawValue,
                            isLikelyFDAFixable: FastFileScanner.isLikelyFDAFixable(target)
                        )
                        if !next.limited.contains(where: { $0.path == target }) {
                            next.limited.append(entry)
                        }
                    }
                }
                try Task.checkCancellation()
                await apply(next, sample: lastReconciled != nil || !files.isEmpty)
                try Task.checkCancellation()
                lastSuccessfulScanAt = Date()
                scanError = nil
                if full {
                    failedAttempts = 0
                    lastReconciled = lastSuccessfulScanAt
                    hasFDA = Self.checkFullDiskAccess()
                    driftChecks = 0
                }
                scanID = nil
                progress = nil
                rebuild(persist: true, forcePersist: full)
                if full { reconciledGap = gap }
                let elapsed = ContinuousClock.now - scanStart
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if full {
                    diagnostics.recordFullScan(files: completedFiles, bytes: completedBytes, durationSec: seconds)
                    targetCooldownUntil.removeAll()
                } else {
                    lastIncrementalScanAt = Date()
                    diagnostics.recordIncrementalScan(targets: targets, files: completedFiles, bytes: completedBytes, durationMs: seconds * 1000)
                    // Pace heavy/chatty incremental targets so background CPU stays near zero.
                    if seconds >= 0.25 || completedFiles >= 5_000 {
                        let cooldown = min(120.0, max(30.0, seconds * 12.0))
                        let until = Date().addingTimeInterval(cooldown)
                        for target in targets { targetCooldownUntil[target] = until }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let elapsed = ContinuousClock.now - scanStart
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if full {
                    diagnostics.recordFullScan(files: 0, bytes: 0, durationSec: seconds, error: error.localizedDescription)
                } else {
                    diagnostics.recordIncrementalScan(targets: targets, files: 0, bytes: 0, durationMs: seconds * 1000, error: error.localizedDescription)
                }
                scanError = error.localizedDescription
                if full && lastReconciled == nil {
                    pendingRoots.removeAll()
                    pendingFullScan = false
                    scheduleRetry()
                }
                scanID = nil
                progress = nil
                publish()
            }
        }
        if !Task.isCancelled {
            worker = nil
            if pendingProbeRefresh, let id = session {
                pendingProbeRefresh = false
                await runTrackedFileProbe(session: id)
            }
        }
    }

    private func updateProgress(_ token: UUID, _ count: Int, _ bytes: Int64) {
        guard scanID == token, ContinuousClock.now - lastProgress >= .seconds(1) else { return }
        lastProgress = .now
        let phase: WatcherHealth = lastReconciled == nil ? .indexing : .reconciling
        progress = "\(phase.rawValue) · \(count.formatted()) files · \(ByteFormatting.decimalString(bytes))"
        publish()
    }

    private func apply(_ next: ScanIndex, sample: Bool, fromProbe: Bool = false) async {
        let initialRevision = revision
        let id = session
        let spikes = sample ? next.nodes.values.compactMap { node -> String? in
            let change = node.allocatedBytes - (files[node.path]?.allocatedBytes ?? 0)
            return abs(change) >= 50_000_000 ? node.path : nil
        } : []
        let observed: [String: ProcessAttribution]
        if spikes.isEmpty {
            observed = [:]
        } else {
            let start = ContinuousClock.now
            observed = await processSampler.sampleOpenProcesses(forPaths: spikes)
            let elapsed = ContinuousClock.now - start
            let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            diagnostics.recordProcessAttribution(pathCount: spikes.count, matchedCount: observed.count, durationMs: ms)
        }
        // A rescan may have committed while a periodic probe awaited libproc.
        guard !Task.isCancelled, session == id else { return }
        if fromProbe && revision != initialRevision {
            pendingProbeRefresh = true
            return
        }
        // Reuse existing open-file samples. An open handle is context, never proof of a write.
        if !isRunningFullScan {
            for (path, attribution) in observed {
                guard let old = files[path], let node = next.nodes[path], !node.isDirectory,
                      attribution.confidence == .observedOpen, let process = attribution.processName,
                      let time = attribution.observedAt, let modified = node.modifiedAt,
                      modified <= time else { continue }
                let delta = node.allocatedBytes - old.allocatedBytes
                if abs(delta) >= 1_000_000_000 {
                    recentFileChanges.append(.init(modified: modified, observed: time, process: process, delta: delta))
                }
            }
        }
        var updated: [String: ClassifiedItem] = [:]
        for (path, node) in next.nodes {
            if index.nodes[path] == node, let previous = files[path], observed[path] == nil {
                updated[path] = previous
            } else {
                updated[path] = ruleEngine.classify(node: node, observedProcess: observed[path])
            }
        }
        let changed = next.nodes.count != index.nodes.count || next.nodes.contains { path, node in
            guard let old = index.nodes[path] else { return true }
            return old.allocatedBytes != node.allocatedBytes || old.logicalBytes != node.logicalBytes || old.fileCount != node.fileCount
        }
        files = updated
        index = next
        if changed || !observed.isEmpty || revision == 0 {
            revision += 1
        }
    }

    // The timer's tick number is also a deterministic way to exercise the cadence in tests.
    func poll(tick: Int) async {
        guard let id = session, !Task.isCancelled else { return }
        let previousUsed = container?.capacityInUseBytes
        await collectVolume(full: false)
        guard session == id, !Task.isCancelled else { return }
        let quickShift = previousUsed.map { abs((container?.capacityInUseBytes ?? $0) - $0) } ?? 0
        // Spawn full diskutil/tmutil snapshot every 5 minutes (20 ticks) or immediately on >=100 MB shift.
        if tick.isMultiple(of: 20) || quickShift >= 100_000_000 {
            await collectVolume(full: true)
            guard session == id, !Task.isCancelled else { return }
        }
        let now = Date()
        if now.timeIntervalSince(lastCompaction) >= 3600 {
            stored { try $0.compactOldSamples(now: now) }
            lastCompaction = now
        }
        if tick.isMultiple(of: 2), !index.tracked.isEmpty {
            await runTrackedFileProbe(session: id)
            guard session == id, !Task.isCancelled else { return }
        }
        rebuild(persist: lastReconciled != nil && worker == nil)
        guard worker == nil, let reconciledGap, let gap else { return }
        // Ignore transient <2 GB macOS VM swap / APFS purgeable swings so we don't
        // trigger unnecessary full-SSD walks.
        driftChecks = abs(gap - reconciledGap) > 2_000_000_000 ? driftChecks + 1 : 0
        if driftChecks > 2 {
            let cooledDown = lastDriftRescanAt.map { now.timeIntervalSince($0) >= driftRescanCooldown } ?? true
            if cooledDown {
                lastDriftRescanAt = now
                driftChecks = 0
                enqueueFullScan()
            }
        }
    }

    private func runTrackedFileProbe(session id: UUID) async {
        guard !index.tracked.isEmpty else { return }
        if probeInFlight {
            pendingProbeRefresh = true
            return
        }
        probeInFlight = true
        defer { probeInFlight = false }
        let initialRevision = revision
        let trackedList = Array(index.tracked)
        var expectedDevices: [String: Int32] = [:]
        for path in trackedList {
            if let root = roots.first(where: { $0 == "/" || path.under($0) }),
               let dev = index.devices[root] {
                expectedDevices[path] = dev
            }
        }
        let probeStart = ContinuousClock.now
        let probes = await scanner.probeFiles(paths: trackedList, expectedDevices: expectedDevices)
        guard session == id, !Task.isCancelled else { return }
        if revision != initialRevision {
            pendingProbeRefresh = true
            return
        }
        var next = index
        var changedCount = 0
        for path in next.tracked {
            guard let node = next.nodes[path] else { continue }
            guard let probe = probes[path] else {
                // Route missing probe to the file's containing directory (never the file path itself)
                // so a directory scan reconciles confirmed deletion without triggering ENOTDIR removal.
                let parent = (path as NSString).deletingLastPathComponent
                if !parent.isEmpty && parent != path, let watched = watchedPath(parent) {
                    pendingRoots.insert(watched)
                }
                continue
            }
            if node.allocatedBytes != probe.allocatedBytes || node.logicalBytes != probe.logicalBytes {
                changedCount += 1
                if worker != nil { pendingProbeRefresh = true }
                next.nodes[path] = node.resized(probe.allocatedBytes, probe.logicalBytes, modified: probe.modifiedAt)
            }
        }
        let elapsed = ContinuousClock.now - probeStart
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        diagnostics.recordFileProbe(count: trackedList.count, changedCount: changedCount, durationMs: ms)
        if next.nodes != index.nodes {
            await apply(next, sample: true, fromProbe: true)
            guard session == id, !Task.isCancelled else { return }
        }
        if !pendingRoots.isEmpty { startWorker() }
    }

    private func collectVolume(full: Bool) async {
        let id = session
        let start = ContinuousClock.now
        do {
            let snapshot: APFSContainerSnapshot
            if full {
                snapshot = try await volumeCollector.collectContainerSnapshot()
            } else {
                let quick = try await volumeCollector.collectQuickFreeSpace()
                snapshot = APFSContainerSnapshot(containerReference: container?.containerReference ?? "statfs",
                    capacityCeilingBytes: quick.totalBytes, capacityInUseBytes: max(0, quick.totalBytes - quick.strictFreeBytes),
                    strictFreeBytes: quick.strictFreeBytes, availableImportantBytes: quick.availableImportantBytes,
                    volumes: container?.volumes ?? [], localSnapshots: container?.localSnapshots ?? [])
            }
            guard session == id, !Task.isCancelled, snapshot.timestamp >= (container?.timestamp ?? .distantPast) else { return }
            let elapsed = ContinuousClock.now - start
            let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            diagnostics.recordVolumePoll(full: full, durationMs: ms, usedBytes: snapshot.capacityInUseBytes)
            record(snapshot)
        } catch {
            guard !Task.isCancelled, session == id else { return }
            serviceError = error.localizedDescription
            diagnostics.record(category: .error, summary: full ? "Full volume poll failed" : "Quick volume poll failed", detail: error.localizedDescription)
            if full && container == nil { await collectVolume(full: false) }
        }
    }

    private func record(_ snapshot: APFSContainerSnapshot) {
        let date = snapshot.timestamp
        // Include multi-poll surges, but never count a previously annotated change twice.
        let since = max(date.addingTimeInterval(-TrendAnnotation.window), annotations[.m15]?.last?.timestamp ?? .distantPast)
        recentFileChanges.removeAll { $0.modified <= since }
        let baseline = points[.m15]?.lazy.filter { $0.timestamp >= since && $0.timestamp <= date }
            .max { abs(snapshot.capacityInUseBytes - $0.usedBytes) < abs(snapshot.capacityInUseBytes - $1.usedBytes) }
        var annotation: TrendAnnotation?
        if let baseline, abs(snapshot.capacityInUseBytes - baseline.usedBytes) >= TrendAnnotation.thresholdBytes {
            let change = snapshot.capacityInUseBytes - baseline.usedBytes
            let match = recentFileChanges.last { $0.matches(change, after: baseline.timestamp, through: date) }
            let mark = TrendAnnotation(timestamp: date, label: change > 0 ? "Storage growth" : "Space reclaimed",
                                       deltaBytes: change, isPositiveGrowth: change > 0, usedBytes: snapshot.capacityInUseBytes)
            stored { try $0.saveTrendAnnotation(mark) }
            // Open-file hints are session-only. Annotation history has no expiry on disk.
            annotation = match.map { mark.withContext("File open in \($0.process) (\(ByteFormatting.signedDeltaString($0.delta)))") } ?? mark
        }
        container = snapshot
        let volShift = lastVolumePersistedUsedBytes.map { abs(snapshot.capacityInUseBytes - $0) } ?? Int64.max
        let volInterval = persistenceInterval > 0 ? min(60, persistenceInterval) : 0
        if volInterval <= 0 || volShift >= 50_000_000 || date.timeIntervalSince(lastVolumePersistAt) >= volInterval {
            stored { try $0.saveContainerSample(snapshot) }
            lastVolumePersistAt = date
            lastVolumePersistedUsedBytes = snapshot.capacityInUseBytes
        }
        let point = TrendPoint(timestamp: date, usedBytes: snapshot.capacityInUseBytes,
            strictFreeBytes: snapshot.strictFreeBytes, availableImportantBytes: snapshot.availableImportantBytes,
            vmSwapBytes: snapshot.volumes.first { $0.role == "VM" || $0.name == "VM" }?.capacityConsumedBytes ?? 0)
        for window in TimeWindow.allCases {
            let from = date.addingTimeInterval(-window.durationSeconds)
            points[window]?.removeAll { $0.timestamp < from || $0.timestamp == date }
            points[window, default: []].append(point)
            annotations[window]?.removeAll { $0.timestamp < from }
            if let annotation { annotations[window, default: []].append(annotation) }
        }
    }

    // Keep the signed residual for drift detection. Clones can make it negative.
    private var gap: Int64? {
        guard let container else { return nil }
        return container.capacityInUseBytes - items.reduce(0) { $0 + ($1.purpose == .unattributed ? 0 : $1.allocatedBytes) }
    }

    private func rebuild(persist: Bool, forcePersist: Bool = false) {
        guard let container else { return }
        let now = Date()
        var expiredAny = false
        for (path, item) in files where item.attribution.confidence == .observedOpen {
            let next = item.expiringObservation(at: now)
            if next != item {
                files[path] = next
                expiredAny = true
            }
        }
        let usedChanged = lastRebuiltUsedBytes != container.capacityInUseBytes
        let volumesChanged = lastRebuiltVolumesCount != container.volumes.count
        let inventoryChanged = forcePersist || expiredAny || revision != lastRebuiltRevision
            || usedChanged || volumesChanged || items.isEmpty

        if inventoryChanged {
            items = files.values.sorted { $0.id < $1.id }
            for volume in container.volumes where volume.role != "Data" {
                // For a separately scanned mount (notably /nix), only the allocation
                // outside the scanned rows belongs in the volume's telemetry row.
                if let mount = volume.mountPoint, roots.contains(mount), mount != "/" {
                    let scanned = files.values.reduce(Int64(0)) { $0 + ($1.path.under(mount) ? $1.allocatedBytes : 0) }
                    let remainder = max(0, volume.capacityConsumedBytes - scanned)
                    let residual = APFSVolumeInfo(id: volume.id, name: volume.name, role: volume.role, mountPoint: mount,
                        capacityConsumedBytes: remainder, isSealed: volume.isSealed, isFileVaultUnlocked: volume.isFileVaultUnlocked)
                    items.append(ruleEngine.classifyVolume(residual))
                } else {
                    items.append(ruleEngine.classifyVolume(volume))
                }
            }
            items.append(ruleEngine.makeReconciliationItem(unattributedBytes: gap ?? 0))
            lastRebuiltRevision = revision
            lastRebuiltUsedBytes = container.capacityInUseBytes
            lastRebuiltVolumesCount = container.volumes.count
            inventoryVersion += 1
        }
        if persist && (inventoryChanged || lastReconciled != currentState?.coverage.lastReconciledAt) && (items != savedItems || lastReconciled != currentState?.coverage.lastReconciledAt) {
            let usedShift = lastPersistedUsedBytes.map { abs(container.capacityInUseBytes - $0) } ?? Int64.max
            let bucketDue = forcePersist || persistenceInterval <= 0 || usedShift >= 500_000_000
                || now.timeIntervalSince(lastBucketPersistAt) >= persistenceInterval
            let itemsDue = forcePersist || persistenceInterval <= 0
                || now.timeIntervalSince(lastItemsPersistAt) >= max(3600, persistenceInterval * 12)
            if bucketDue || itemsDue {
                stored {
                    if itemsDue {
                        try $0.saveCurrentItems(items)
                        savedItems = items
                        lastItemsPersistAt = now
                    }
                    if bucketDue {
                        try $0.saveBucketSnapshot(timestamp: now, items: items)
                        lastBucketPersistAt = now
                        lastPersistedUsedBytes = container.capacityInUseBytes
                    }
                }
            }
        }
        let deltaDue = forcePersist || deltas.isEmpty || inventoryVersion != lastDeltaVersion
            || now.timeIntervalSince(lastDeltaComputedAt) >= 30
        if deltaDue {
            let previousDeltas = deltas
            computeDeltas(now)
            if !inventoryChanged && deltas != previousDeltas {
                inventoryVersion += 1
            }
            lastDeltaVersion = inventoryVersion
            lastDeltaComputedAt = now
        }
        evaluateAlerts(now)
        publish()
    }

    private func computeDeltas(_ now: Date) {
        for window in TimeWindow.allCases {
            let baseline = stored { try $0.loadBaselineWithTimestamp(window: window, now: now) }
            baselineElapsed[window] = baseline?.timestamp.map { max(0, now.timeIntervalSince($0)) } ?? 0
            let omitted = baseline?.timestamp.flatMap { stamp in
                stored { try $0.loadOmittedBucketBytes(at: stamp) } ?? nil
            }
            deltas[window] = DeltaEngine.computeDeltas(
                current: items,
                baseline: baseline?.bytesById ?? [:],
                window: window,
                omittedBytes: omitted,
                permissionLimitedPaths: index.limited,
                includeUnchanged: false
            )
        }
    }

    private func evaluateAlerts(_ now: Date) {
        guard let container else { return }
        // Volume alerts are independent of the inventory.
        let applicable = lastReconciled == nil && files.isEmpty ? rules.filter { $0.kind == .lowFreeSpace || $0.kind == .burnRateSpike } : rules
        let transitions = alertEngine.evaluate(rules: applicable, container: container, items: items,
            deltasByWindow: deltas, recentEvents: events, now: now, trendPointsByWindow: points)
        for event in transitions {
            stored { try $0.saveAlertEvent(event) }
            diagnostics.record(
                category: .alert,
                summary: "\(event.isActive ? "Triggered" : "Cleared"): \(event.title)",
                detail: event.detail
            )
        }
        events.insert(contentsOf: transitions, at: 0)
    }

    private func publish() {
        guard let container else { return }
        let coverage = DeltaEngine.computeCoverage(container: container, items: items,
            permissionLimited: index.limited, datalessCount: index.placeholders, hardLinkSavedBytes: index.saved,
            hasFDA: hasFDA && !index.limited.contains(where: \.isLikelyFDAFixable), lastReconciledAt: lastReconciled)
        let health: WatcherHealth
        if progress != nil { health = lastReconciled == nil ? .indexing : .reconciling }
        else { health = watching && lastReconciled != nil && scanError == nil ? .live : .idle }
        let state = CoordinatorSnapshotState(container: container, items: items, deltasByWindow: deltas,
            trendPointsByWindow: points, annotationsByWindow: annotations, alertRules: rules, alertEvents: events,
            coverage: coverage, watcherHealth: health, monitoringMode: .readOnly, estimatedCPUPercent: cpu.percent(),
            isScanning: progress != nil, scanProgressText: progress, lastUpdatedAt: Date(), lastError: lastError,
            lastSuccessfulScanAt: lastSuccessfulScanAt, baselineElapsedByWindow: baselineElapsed,
            inventoryRevision: inventoryVersion)
        currentState = state
        for stream in subscribers.values { stream.yield(state) }
    }

    private static func checkFullDiskAccess() -> Bool {
        var found = false
        for directory in ["Mail", "Safari", "Messages"] {
            let path = NSHomeDirectory() + "/Library/" + directory
            guard let handle = opendir(path) else {
                if errno == ENOENT { continue }
                return false
            }
            closedir(handle)
            found = true
        }
        return found
    }
}

extension ClassifiedItem {
    func expiringObservation(at now: Date) -> ClassifiedItem {
        guard attribution.confidence == .observedOpen,
              now.timeIntervalSince(attribution.observedAt ?? .distantPast) >= 600 else { return self }
        return ClassifiedItem(id: id, name: name, path: path, allocatedBytes: allocatedBytes, logicalBytes: logicalBytes,
            purpose: purpose, software: software, location: location, cleanup: cleanup, volume: volume,
            safetyNote: safetyNote, apfsCaveat: apfsCaveat, flags: flags,
            attribution: .init(confidence: .pathOwner, ownerLabel: software), gitMetadata: gitMetadata,
            modifiedAt: modifiedAt, isRemainder: isRemainder, isDirectory: isDirectory)
    }
}

private struct CPUUsage {
    private var previous: (uptime: Double, seconds: Double)?
    private var estimate = 0.0

    mutating func percent() -> Double {
        let uptime = ProcessInfo.processInfo.systemUptime
        if let previous, uptime - previous.uptime < 0.5 { return estimate }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return estimate }
        let seconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        if let previous { estimate = max(0, 100 * (seconds - previous.seconds) / (uptime - previous.uptime)) }
        previous = (uptime, seconds)
        return estimate
    }
}

private struct ScanIndex {
    var nodes: [String: ScannedNode] = [:]
    private var sortedKeys: [String] = []
    private var keysDirty = true
    var tracked = Set<String>()
    private var promoted = Set<String>()
    var limited: [PermissionLimitedEntry] = []
    private var savings: [String: Int64] = [:]
    private(set) var devices: [String: Int32] = [:]
    private var ownership: [String: RootOwnership] = [:]
    var saved: Int64 { savings.values.reduce(0, +) }
    var placeholders: Int { nodes.values.reduce(0) { $0 + $1.datalessPlaceholderCount } }

    mutating func rebuildKeyIndexIfNeeded() {
        guard keysDirty else { return }
        sortedKeys = nodes.keys.sorted()
        keysDirty = false
    }

    private func hasNonPromotedDescendant(under path: String) -> Bool {
        if let node = nodes[path], !promoted.contains(node.path) { return true }
        let prefix = path == "/" ? "/" : path + "/"
        var low = 0, high = sortedKeys.count
        while low < high {
            let mid = low + (high - low) / 2
            if sortedKeys[mid] < prefix { low = mid + 1 } else { high = mid }
        }
        var idx = low
        while idx < sortedKeys.count && sortedKeys[idx].hasPrefix(prefix) {
            if !promoted.contains(sortedKeys[idx]) { return true }
            idx += 1
        }
        return false
    }

    mutating func hasChildNodes(under path: String) -> Bool {
        rebuildKeyIndexIfNeeded()
        let prefix = path == "/" ? "/" : path + "/"
        var low = 0, high = sortedKeys.count
        while low < high {
            let mid = low + (high - low) / 2
            if sortedKeys[mid] < prefix { low = mid + 1 } else { high = mid }
        }
        return low < sortedKeys.count && sortedKeys[low].hasPrefix(prefix)
    }

    mutating func replaceDirectFiles(of path: String, with summary: ScanSummary) {
        keysDirty = true
        // Only replace the direct-files remainder bucket for `path` (plus any direct
        // large files emitted directly inside `path`), preserving all child subtrees.
        nodes.removeValue(forKey: path)
        let prefix = path == "/" ? "/" : path + "/"
        let direct = nodes.values.filter { node in
            !node.isDirectory && node.path.hasPrefix(prefix) && (node.path as NSString).deletingLastPathComponent == path
        }
        for file in direct {
            nodes[file.path] = nil
            promoted.remove(file.path)
            tracked.remove(file.path)
        }
        for node in summary.nodes where node.path == path || ((node.path as NSString).deletingLastPathComponent == path && !node.isDirectory) {
            nodes[node.path] = node
        }
        for file in summary.trackedLargeMutableFiles where !file.flags.contains(.hardLinked)
            && (file.path as NSString).deletingLastPathComponent == path {
            if nodes[file.path] != nil { tracked.insert(file.path) }
        }
    }

    // A small subtree may have been rolled into a parent. Replace its owning
    // bucket in that case, otherwise the original bytes would remain in the parent.
    // Directory-only: regular files are routed to their containing directory, and
    // descendants inside an indexed opaque package route to the package itself.
    mutating func targets(for paths: Set<String>, roots: [String]) -> [String] {
        rebuildKeyIndexIfNeeded()
        let targets = paths.map { rawPath -> String in
            let path: String
            if let node = nodes[rawPath], !node.isDirectory {
                let parent = (rawPath as NSString).deletingLastPathComponent
                path = (!parent.isEmpty && parent != rawPath) ? parent : rawPath
            } else {
                path = rawPath
            }
            if let packageAncestor = opaquePackageAncestor(of: path) {
                return packageAncestor
            }
            if hasNonPromotedDescendant(under: path) { return path }
            guard let bucket = owner(of: path) else { return path }
            // Never escalate a tiny subfolder change to a giant parent remainder
            // bucket (like ~/Library · other) or any large multi-thousand-file bucket.
            if let node = nodes[bucket],
               node.displayName.hasSuffix(" · other") || node.fileCount >= 5_000 { return path }
            // A retained root remainder contains direct files only. Its child
            // directories were partitioned independently during the full scan.
            if devices[bucket] != nil && !promoted.contains(path) { return path }
            return bucket
        }
        return BurstCoalescer.coalesce(targets, watchedRoots: roots, preserveProtectedBoundaryDescendants: true)
    }

    private func opaquePackageAncestor(of path: String) -> String? {
        var ancestor = (path as NSString).deletingLastPathComponent
        while !ancestor.isEmpty && ancestor != "/" {
            if let node = nodes[ancestor], node.isDirectory,
               DeltaEngine.isOpaquePackageName((ancestor as NSString).lastPathComponent) {
                return ancestor
            }
            let next = (ancestor as NSString).deletingLastPathComponent
            if next == ancestor { break }
            ancestor = next
        }
        return nil
    }

    private func owner(of path: String) -> String? {
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty {
            if nodes[parent]?.isDirectory == true { return parent }
            if parent == "/" { break }
            parent = (parent as NSString).deletingLastPathComponent
        }
        return nil
    }

    mutating func replace(_ path: String, root: String, with summary: ScanSummary?) {
        keysDirty = true
        if let device = summary?.ownership?.device ?? summary?.rootDevice, path == root { devices[root] = device }
        if summary?.ownership != nil || ownership[root] != nil {
            savings[root] = ownership[root, default: RootOwnership()].replace(path, root: root, nodes: &nodes, summary: summary)
        } else {
            savings = savings.filter { !$0.key.under(path) }
            savings[path] = summary?.hardLinkSavedBytes
            let toRemove = nodes.keys.filter { $0.under(path) }
            for key in toRemove { nodes.removeValue(forKey: key) }
            for node in summary?.nodes ?? [] { nodes[node.path] = node }
        }
        tracked = tracked.filter { !$0.under(path) }
        promoted = promoted.filter { !$0.under(path) }
        limited.removeAll { $0.path.under(path) }
        guard let summary else { return }
        limited += summary.permissionLimited
        // Expose mutable files even below the scanner's grouping threshold. Debit
        // the containing row once so a cheap stat probe only updates the file.
        for file in summary.trackedLargeMutableFiles where !file.flags.contains(.hardLinked) {
            if nodes[file.path] == nil {
                guard let key = owner(of: file.path), key.under(path), let parent = nodes[key],
                      parent.allocatedBytes >= file.allocatedBytes, parent.logicalBytes >= file.logicalBytes else { continue }
                nodes[key] = parent.fileCount == 1 ? nil : parent.resized(parent.allocatedBytes - file.allocatedBytes,
                    parent.logicalBytes - file.logicalBytes, count: parent.fileCount - 1)
                nodes[file.path] = file
                if let inode = summary.ownership?.trackedIDs[file.path] {
                    ownership[root]?.promote(inode, from: key, to: file.path)
                }
                promoted.insert(file.path)
            }
            tracked.insert(file.path)
        }
        if tracked.count > 50 {
            tracked = Set(tracked.sorted { (nodes[$0]?.allocatedBytes ?? 0) > (nodes[$1]?.allocatedBytes ?? 0) }.prefix(50))
        }
    }
}

// Each watch is confined to one device. Store sorted UInt64s per bucket for
// single-link files, reserving per-link allocation metadata for shared inodes.
private struct RootOwnership {
    var buckets: [String: InodeBucket] = [:]
    var singleOwners: [UInt64: String] = [:]
    var adjustments: [String: Int64] = [:]
    var lastSaved: Int64 = 0

    mutating func promote(_ inode: UInt64, from parent: String, to path: String) {
        if let index = buckets[parent]?.singles.indexOfInode(inode) {
            buckets[parent]?.singles.remove(at: index)
            buckets[path] = InodeBucket(singles: [inode])
            if singleOwners[inode] != nil { singleOwners[inode] = path }
        }
    }

    mutating func replace(_ path: String, root: String, nodes: inout [String: ScannedNode], summary: ScanSummary?) -> Int64 {
        let incoming = summary?.ownership?.buckets ?? [:]
        if path == root {
            adjustments.removeAll(keepingCapacity: true)
            let toRemove = nodes.keys.filter { $0.under(path) }
            for key in toRemove { nodes.removeValue(forKey: key) }
            for node in summary?.nodes ?? [] { nodes[node.path] = node }
            buckets = incoming
            singleOwners.removeAll()
            lastSaved = summary?.hardLinkSavedBytes ?? 0
            return lastSaved
        }

        // Fast O(k) incremental path when neither the replaced subtree nor the
        // incoming summary touches any hard links or cross-subtree adjustments.
        let incomingHasLinks = incoming.values.contains { !$0.links.isEmpty }
        var removedBucketKeys: [String] = []
        var removedHadLinks = false
        for (key, bucket) in buckets where key.under(path) {
            removedBucketKeys.append(key)
            if !bucket.links.isEmpty { removedHadLinks = true }
        }
        let touchesAdjustments = adjustments.keys.contains { $0.under(path) }
        let touchesSingleOwners = singleOwners.values.contains { $0.under(path) }

        if !incomingHasLinks && !removedHadLinks && !touchesAdjustments && !touchesSingleOwners {
            let toRemove = nodes.keys.filter { $0.under(path) }
            for key in toRemove { nodes.removeValue(forKey: key) }
            for node in summary?.nodes ?? [] { nodes[node.path] = node }
            for key in removedBucketKeys { buckets.removeValue(forKey: key) }
            for (key, bucket) in incoming { buckets[key] = bucket }
            return lastSaved
        }

        // Undo the prior cross-scan corrections. Each stored bucket describes
        // the allocation charged by its own independent walk.
        for (key, delta) in adjustments {
            if let node = nodes[key] { nodes[key] = node.resized(node.allocatedBytes - delta, node.logicalBytes) }
        }
        adjustments.removeAll(keepingCapacity: true)
        let toRemove = nodes.keys.filter { $0.under(path) }
        for key in toRemove { nodes.removeValue(forKey: key) }
        for node in summary?.nodes ?? [] { nodes[node.path] = node }

        for key in removedBucketKeys { buckets.removeValue(forKey: key) }
        if touchesSingleOwners {
            singleOwners = singleOwners.filter { !$0.value.under(path) }
        }
        // A new link can generate an event only at the destination. Find the
        // original even if it was a single-link file during the previous walk.
        let newLinks = Set(incoming.values.flatMap { $0.links.map(\.inode) })
        if !newLinks.isEmpty {
            for (key, bucket) in buckets where !bucket.singles.isEmpty {
                if newLinks.count < 64 {
                    for inode in newLinks where bucket.singles.indexOfInode(inode) != nil { singleOwners[inode] = key }
                } else {
                    for inode in bucket.singles where newLinks.contains(inode) { singleOwners[inode] = key }
                }
            }
        }
        for (key, bucket) in incoming { buckets[key] = bucket }
        var owners = Set(singleOwners.keys)
        var saved: Int64 = 0
        let linkKeys = buckets.compactMap { !$0.value.links.isEmpty ? $0.key : nil }.sorted()
        for key in linkKeys {
            guard let bucket = buckets[key], let node = nodes[key] else { continue }
            var delta: Int64 = 0
            for link in bucket.links {
                let owner = owners.insert(link.inode).inserted
                if !owner { saved += link.bytes }
                if owner != link.charged { delta += owner ? link.bytes : -link.bytes }
            }
            if delta != 0 {
                adjustments[key] = delta
                nodes[key] = node.resized(node.allocatedBytes + delta, node.logicalBytes)
            }
        }
        lastSaved = saved
        return saved
    }
}

private extension Array where Element == UInt64 {
    func indexOfInode(_ inode: UInt64) -> Int? {
        var low = 0, high = count
        while low < high {
            let mid = low + (high - low) / 2
            if self[mid] < inode { low = mid + 1 } else { high = mid }
        }
        return low < count && self[low] == inode ? low : nil
    }
}

struct ObservedFileChange {
    let modified: Date
    let observed: Date
    let process: String
    let delta: Int64

    func matches(_ change: Int64, after start: Date, through end: Date) -> Bool {
        // A probe may discover a previous poll's write after the APFS reading was saved.
        modified > start && observed <= end && (delta > 0) == (change > 0) && abs(change - delta) <= abs(change) / 5
    }
}
