import AppKit
import DiskPulseCore
import Observation
import UserNotifications

@MainActor @Observable final class LiveDataSource: NSObject, DiskPulseDataSource {
    private let onAlert: (AlertEvent) -> Void
    private let engine: Task<DiskPulseCoordinator, Never>
    @ObservationIgnored private var subscription: Task<Void, Never>?
    private var state: CoordinatorSnapshotState?
    private let pending = APFSContainerSnapshot(containerReference: "", capacityCeilingBytes: 0,
        capacityInUseBytes: 0, strictFreeBytes: 0, availableImportantBytes: 0, volumes: [])

    private(set) var inventoryRevision = 0
    var lastError: String? { state?.lastError }
    var lastSuccessfulScanAt: Date? { state?.lastSuccessfulScanAt }
    var baselineElapsedByWindow: [TimeWindow: TimeInterval] { state?.baselineElapsedByWindow ?? [:] }
    var reportWindow: TimeWindow = .h2
    var snapshot: APFSContainerSnapshot { state?.container ?? pending }
    var items: [ClassifiedItem] { state?.items ?? [] }
    var deltas: [TimeWindow: [DeltaEntry]] { state?.deltasByWindow ?? [:] }
    var trendPoints: [TrendPoint] { state?.trendPointsByWindow[.d30] ?? [] }
    var trendAnnotations: [TrendAnnotation] { state?.annotationsByWindow[.d30] ?? [] }
    var alertRules: [AlertRule] { state?.alertRules ?? [] }
    var alertEvents: [AlertEvent] { state?.alertEvents ?? [] }
    var coverage: CoverageReport {
        state?.coverage ?? CoverageReport(hasFullDiskAccess: false, attributedFraction: 0, unattributedBytes: 0,
            permissionLimitedPaths: [], localSnapshotCount: 0, datalessPlaceholderCount: 0,
            hardLinkSavedBytes: 0, lastReconciledAt: nil)
    }
    var watcherHealth: WatcherHealth { state?.watcherHealth ?? .indexing }
    var monitoringMode: MonitoringMode { state?.monitoringMode ?? .readOnly }
    var estimatedCPUPercent: Double { state?.estimatedCPUPercent ?? 0 }
    var isScanning: Bool { state?.isScanning ?? true }
    var scanProgressText: String? { state == nil ? "Checking storage…" : state?.scanProgressText }

    init(coordinator: DiskPulseCoordinator? = nil, onAlert: ((AlertEvent) -> Void)? = nil) {
        self.onAlert = onAlert ?? AlertNotifications().deliver
        // Opening SQLite can take a lock. Keep that work off the main actor too.
        engine = Task.detached(priority: .userInitiated) { coordinator ?? DiskPulseCoordinator() }
        super.init()
    }

    func start() {
        guard subscription == nil else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(willTerminate),
            name: NSApplication.willTerminateNotification, object: nil)
        subscription = Task { [weak self, engine] in
            let coordinator = await engine.value
            let stream = await coordinator.states()
            guard !Task.isCancelled else { return }
            let started = Date()
            await coordinator.start()
            var newestID: String?
            for await update in stream {
                guard let self, !Task.isCancelled else { break }
                apply(update)
                // History is newest first. The first uncached sample may already contain a new alert.
                let incoming = update.alertEvents.prefix { $0.id != newestID && $0.triggeredAt >= started }
                newestID = update.alertEvents.first?.id
                for event in incoming.reversed() where event.isActive { onAlert(event) }
            }
        }
    }

    @ObservationIgnored private var lastCoordinatorRevision = 0

    func apply(_ update: CoordinatorSnapshotState) {
        let changed: Bool
        if update.inventoryRevision > 0 {
            changed = update.inventoryRevision != lastCoordinatorRevision
            lastCoordinatorRevision = update.inventoryRevision
        } else {
            // Synthetic snapshots in unit tests leave inventoryRevision == 0.
            changed = items != update.items || deltas != update.deltasByWindow
        }
        state = update
        if changed { inventoryRevision += 1 }
    }

    @objc private func willTerminate(_ notification: Notification) {
        Task { await stop() }
    }

    func stop() async {
        NotificationCenter.default.removeObserver(self, name: NSApplication.willTerminateNotification, object: nil)
        guard let task = subscription else { return }
        task.cancel()
        await task.value
        await engine.value.stop()
        subscription = nil
    }

    func refreshAfterCleanup(_ files: [CleanupFile]) async {
        await engine.value.refreshAfterCleanup(files)
    }

    func refreshNow() async { await engine.value.refreshNow() }
    func resetBaseline() async { await engine.value.resetBaseline() }
    func updateAlertRule(_ rule: AlertRule) async { await engine.value.updateAlertRule(rule) }
    func addAlertRule(_ rule: AlertRule) async { await engine.value.addAlertRule(rule) }
    func snoozeAlert(ruleId: String, minutes: Int) async {
        await engine.value.snoozeAlert(ruleId: ruleId, minutes: minutes)
    }

    func exportReport(format: String, redactPersonalPaths: Bool, to url: URL) async throws {
        guard let format = ReportFormat(rawValue: format.lowercased()) else { throw CocoaError(.fileWriteUnknown) }
        let data = await engine.value.exportReport(format: format, redactPersonalPaths: redactPersonalPaths,
                                                   window: reportWindow)
        guard !data.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        try await Task.detached(priority: .userInitiated) { try data.write(to: url, options: .atomic) }.value
    }

    func fetchDiagnostics() async -> DiagnosticsSnapshot? {
        await engine.value.diagnosticsSnapshot()
    }

    func setDiagnosticsLogging(_ enabled: Bool) async {
        await engine.value.setDiagnosticsLogging(enabled: enabled)
    }

    func resetDiagnostics() async {
        await engine.value.resetDiagnostics()
    }

    func exportDiagnostics(redactPersonalPaths: Bool, to url: URL) async throws {
        let data = await engine.value.exportDiagnostics(redactPersonalPaths: redactPersonalPaths)
        guard !data.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        try await Task.detached(priority: .userInitiated) { try data.write(to: url, options: .atomic) }.value
    }

    func applyMonitoringSettings(incrementalInterval: TimeInterval, excludedPaths: [String], enableGitInspection: Bool) async {
        await engine.value.updateMonitoringSettings(
            incrementalInterval: incrementalInterval,
            excludedPaths: excludedPaths,
            enableGitInspection: enableGitInspection
        )
    }
}

@MainActor private final class AlertNotifications: NSObject, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter?

    override init() {
        // UserNotifications raises an Objective-C exception for unbundled SwiftPM binaries.
        if Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" {
            center = UNUserNotificationCenter.current()
        } else {
            center = nil
        }
        super.init()
        center?.delegate = self
    }

    func deliver(_ event: AlertEvent) {
        guard let center else { return }
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = event.title
            content.body = event.detail
            content.sound = .default
            try? await center.add(UNNotificationRequest(identifier: event.id, content: content, trigger: nil))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
