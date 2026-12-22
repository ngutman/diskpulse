import Darwin
import Foundation
import os

public enum DiagnosticCategory: String, Codable, Sendable, CaseIterable {
    case scan = "Scan"
    case fsEvent = "FSEvents"
    case persistence = "SQLite"
    case volume = "Volume"
    case attribution = "Process"
    case alert = "Alert"
    case error = "Error"
}

public struct DiagnosticEvent: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let category: DiagnosticCategory
    public let summary: String
    public let detail: String?
    public let durationMs: Double?
    public let path: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: DiagnosticCategory,
        summary: String,
        detail: String? = nil,
        durationMs: Double? = nil,
        path: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.summary = summary
        self.detail = detail
        self.durationMs = durationMs
        self.path = path
    }
}

public struct DiagnosticsCounters: Codable, Sendable, Equatable {
    public var fullScansCompleted: Int = 0
    public var fullScansFailed: Int = 0
    public var lastFullScanDurationSec: Double?
    public var lastFullScanFiles: Int = 0

    public var incrementalScansCompleted: Int = 0
    public var incrementalScansFailed: Int = 0
    public var lastIncrementalDurationMs: Double?
    public var lastIncrementalFiles: Int = 0
    public var lastIncrementalTarget: String?

    public var fsEventBatchesReceived: Int = 0
    public var fsEventsRawTotal: Int = 0
    public var fsEventsCoalescedTargets: Int = 0
    public var fsEventsFullRescanTriggers: Int = 0

    public var sqliteWrites: Int = 0
    public var sqliteBytesWritten: Int64 = 0
    public var sqliteCompactions: Int = 0

    public var volumeQuickPolls: Int = 0
    public var volumeFullSubprocessPolls: Int = 0

    public var processAttributionCalls: Int = 0
    public var fileProbeCalls: Int = 0

    public init() {}
}

public struct DiagnosticsSnapshot: Codable, Sendable, Equatable {
    public let capturedAt: Date
    public let uptimeSeconds: TimeInterval
    public let memoryFootprintBytes: Int64
    public let residentSizeBytes: Int64
    public let cpuPercent: Double
    public let databaseFileBytes: Int64
    public let databaseWALBytes: Int64
    public let databasePath: String?
    public let trackedNodesCount: Int
    public let trackedLargeFilesCount: Int
    public let permissionLimitedCount: Int
    public let watcherHealth: WatcherHealth
    public let isScanning: Bool
    public let verboseLoggingEnabled: Bool
    public let counters: DiagnosticsCounters
    public let recentEvents: [DiagnosticEvent]

    public init(
        capturedAt: Date = Date(),
        uptimeSeconds: TimeInterval,
        memoryFootprintBytes: Int64,
        residentSizeBytes: Int64,
        cpuPercent: Double,
        databaseFileBytes: Int64,
        databaseWALBytes: Int64,
        databasePath: String?,
        trackedNodesCount: Int,
        trackedLargeFilesCount: Int,
        permissionLimitedCount: Int,
        watcherHealth: WatcherHealth,
        isScanning: Bool,
        verboseLoggingEnabled: Bool,
        counters: DiagnosticsCounters,
        recentEvents: [DiagnosticEvent]
    ) {
        self.capturedAt = capturedAt
        self.uptimeSeconds = uptimeSeconds
        self.memoryFootprintBytes = memoryFootprintBytes
        self.residentSizeBytes = residentSizeBytes
        self.cpuPercent = cpuPercent
        self.databaseFileBytes = databaseFileBytes
        self.databaseWALBytes = databaseWALBytes
        self.databasePath = databasePath
        self.trackedNodesCount = trackedNodesCount
        self.trackedLargeFilesCount = trackedLargeFilesCount
        self.permissionLimitedCount = permissionLimitedCount
        self.watcherHealth = watcherHealth
        self.isScanning = isScanning
        self.verboseLoggingEnabled = verboseLoggingEnabled
        self.counters = counters
        self.recentEvents = recentEvents
    }
}

/// Lightweight, thread-safe in-memory flight recorder and telemetry sampler.
/// Zero disk writes. Verbose `os.Logger` output is off by default to avoid overhead.
public final class DiagnosticsRecorder: @unchecked Sendable {
    public static let defaultMaxEvents = 200

    private let lock = NSLock()
    private let maxEvents: Int
    private let startedAt: Date
    private let logger = Logger(subsystem: "com.diskpulse.app", category: "diagnostics")

    private var _verboseLoggingEnabled = false
    private var counters = DiagnosticsCounters()
    private var events: [DiagnosticEvent] = []

    public init(maxEvents: Int = DiagnosticsRecorder.defaultMaxEvents, startedAt: Date = Date()) {
        self.maxEvents = max(1, maxEvents)
        self.startedAt = startedAt
    }

    public var verboseLoggingEnabled: Bool {
        get { lock.withLock { _verboseLoggingEnabled } }
        set {
            lock.withLock { _verboseLoggingEnabled = newValue }
            if newValue {
                logger.notice("Diagnostics verbose logging enabled")
            }
        }
    }

    public func record(
        category: DiagnosticCategory,
        summary: String,
        detail: String? = nil,
        durationMs: Double? = nil,
        path: String? = nil,
        timestamp: Date = Date()
    ) {
        let event = DiagnosticEvent(
            timestamp: timestamp,
            category: category,
            summary: summary,
            detail: detail,
            durationMs: durationMs,
            path: path
        )
        let shouldLog: Bool = lock.withLock {
            events.append(event)
            if events.count > maxEvents {
                events.removeFirst(events.count - maxEvents)
            }
            return _verboseLoggingEnabled
        }
        if shouldLog {
            let safeSummary = Self.redactPath(summary)
            let safeDetail = detail.map(Self.redactPath) ?? ""
            let timing = durationMs.map { String(format: " (%.1f ms)", $0) } ?? ""
            logger.info("[\(category.rawValue, privacy: .public)] \(safeSummary, privacy: .public)\(timing, privacy: .public) \(safeDetail, privacy: .public)")
        }
    }

    public func recordFullScan(files: Int, bytes: Int64, durationSec: Double, error: String? = nil) {
        lock.withLock {
            if error == nil {
                counters.fullScansCompleted += 1
                counters.lastFullScanDurationSec = durationSec
                counters.lastFullScanFiles = files
            } else {
                counters.fullScansFailed += 1
            }
        }
        if let error {
            record(
                category: .error,
                summary: "Full scan failed",
                detail: error,
                durationMs: durationSec * 1000
            )
        } else {
            record(
                category: .scan,
                summary: "Full scan completed",
                detail: "\(files.formatted()) files · \(ByteFormatting.decimalString(bytes))",
                durationMs: durationSec * 1000
            )
        }
    }

    public func recordIncrementalScan(targets: [String], files: Int, bytes: Int64, durationMs: Double, error: String? = nil) {
        let primaryTarget = targets.first
        lock.withLock {
            if error == nil {
                counters.incrementalScansCompleted += 1
                counters.lastIncrementalDurationMs = durationMs
                counters.lastIncrementalFiles = files
                counters.lastIncrementalTarget = primaryTarget
            } else {
                counters.incrementalScansFailed += 1
            }
        }
        if let error {
            record(
                category: .error,
                summary: "Incremental scan failed",
                detail: error,
                durationMs: durationMs,
                path: primaryTarget
            )
        } else {
            let suffix = targets.count > 1 ? " (+\(targets.count - 1) more)" : ""
            record(
                category: .scan,
                summary: "Incremental scan (\(targets.count) target\(targets.count == 1 ? "" : "s"))\(suffix)",
                detail: "\(files.formatted()) files · \(ByteFormatting.decimalString(bytes))",
                durationMs: durationMs,
                path: primaryTarget
            )
        }
    }

    public func recordFSEventBatch(rawCount: Int, affectedCount: Int, requiresFullRescan: Bool, firstPath: String?) {
        lock.withLock {
            counters.fsEventBatchesReceived += 1
            counters.fsEventsRawTotal += rawCount
            counters.fsEventsCoalescedTargets += affectedCount
            if requiresFullRescan { counters.fsEventsFullRescanTriggers += 1 }
        }
        record(
            category: .fsEvent,
            summary: requiresFullRescan
                ? "FSEvents requested full rescan"
                : "FSEvents batch: \(rawCount) raw → \(affectedCount) target\(affectedCount == 1 ? "" : "s")",
            detail: firstPath,
            path: firstPath
        )
    }

    public func recordSQLiteWrite(table: String, payloadBytes: Int64) {
        let shouldLog: Bool = lock.withLock {
            counters.sqliteWrites += 1
            counters.sqliteBytesWritten += max(0, payloadBytes)
            return _verboseLoggingEnabled
        }
        if shouldLog || payloadBytes >= 16_384 {
            record(
                category: .persistence,
                summary: "SQLite write (\(table))",
                detail: ByteFormatting.decimalString(max(0, payloadBytes))
            )
        }
    }

    public func recordSQLiteCompaction(durationMs: Double) {
        lock.withLock { counters.sqliteCompactions += 1 }
        record(category: .persistence, summary: "SQLite history compacted", durationMs: durationMs)
    }

    public func recordVolumePoll(full: Bool, durationMs: Double, usedBytes: Int64) {
        let shouldLog: Bool = lock.withLock {
            if full { counters.volumeFullSubprocessPolls += 1 }
            else { counters.volumeQuickPolls += 1 }
            return _verboseLoggingEnabled
        }
        if full || shouldLog {
            record(
                category: .volume,
                summary: full ? "Full APFS volume probe (diskutil/tmutil)" : "Quick statfs poll",
                detail: "\(ByteFormatting.decimalString(usedBytes)) used",
                durationMs: durationMs
            )
        }
    }

    public func recordProcessAttribution(pathCount: Int, matchedCount: Int, durationMs: Double) {
        lock.withLock { counters.processAttributionCalls += 1 }
        record(
            category: .attribution,
            summary: "Process attribution (\(matchedCount)/\(pathCount) matched)",
            durationMs: durationMs
        )
    }

    public func recordFileProbe(count: Int, changedCount: Int, durationMs: Double) {
        let shouldLog: Bool = lock.withLock {
            counters.fileProbeCalls += 1
            return _verboseLoggingEnabled
        }
        if changedCount > 0 || shouldLog {
            record(
                category: .scan,
                summary: "Large-file stat probe (\(changedCount)/\(count) changed)",
                durationMs: durationMs
            )
        }
    }

    public func reset() {
        lock.withLock {
            counters = DiagnosticsCounters()
            events.removeAll(keepingCapacity: true)
        }
    }

    public func snapshot(
        cpuPercent: Double,
        trackedNodesCount: Int,
        trackedLargeFilesCount: Int,
        permissionLimitedCount: Int,
        watcherHealth: WatcherHealth,
        isScanning: Bool,
        databasePath: String?,
        now: Date = Date()
    ) -> DiagnosticsSnapshot {
        let mem = Self.sampleMemory()
        let dbSizes = Self.sampleDatabaseSizes(at: databasePath)
        let (copiedCounters, copiedEvents, verbose) = lock.withLock {
            (counters, Array(events.reversed()), _verboseLoggingEnabled)
        }
        return DiagnosticsSnapshot(
            capturedAt: now,
            uptimeSeconds: max(0, now.timeIntervalSince(startedAt)),
            memoryFootprintBytes: mem.footprint,
            residentSizeBytes: mem.resident,
            cpuPercent: cpuPercent,
            databaseFileBytes: dbSizes.db,
            databaseWALBytes: dbSizes.wal,
            databasePath: databasePath,
            trackedNodesCount: trackedNodesCount,
            trackedLargeFilesCount: trackedLargeFilesCount,
            permissionLimitedCount: permissionLimitedCount,
            watcherHealth: watcherHealth,
            isScanning: isScanning,
            verboseLoggingEnabled: verbose,
            counters: copiedCounters,
            recentEvents: copiedEvents
        )
    }

    public static func redact(_ snapshot: DiagnosticsSnapshot) -> DiagnosticsSnapshot {
        var c = snapshot.counters
        c.lastIncrementalTarget = c.lastIncrementalTarget.map(redactPath)
        let redactedEvents = snapshot.recentEvents.map { event in
            DiagnosticEvent(
                id: event.id,
                timestamp: event.timestamp,
                category: event.category,
                summary: redactPath(event.summary),
                detail: event.detail.map(redactPath),
                durationMs: event.durationMs,
                path: event.path.map(redactPath)
            )
        }
        return DiagnosticsSnapshot(
            capturedAt: snapshot.capturedAt,
            uptimeSeconds: snapshot.uptimeSeconds,
            memoryFootprintBytes: snapshot.memoryFootprintBytes,
            residentSizeBytes: snapshot.residentSizeBytes,
            cpuPercent: snapshot.cpuPercent,
            databaseFileBytes: snapshot.databaseFileBytes,
            databaseWALBytes: snapshot.databaseWALBytes,
            databasePath: snapshot.databasePath.map(redactPath),
            trackedNodesCount: snapshot.trackedNodesCount,
            trackedLargeFilesCount: snapshot.trackedLargeFilesCount,
            permissionLimitedCount: snapshot.permissionLimitedCount,
            watcherHealth: snapshot.watcherHealth,
            isScanning: snapshot.isScanning,
            verboseLoggingEnabled: snapshot.verboseLoggingEnabled,
            counters: c,
            recentEvents: redactedEvents
        )
    }

    public static func exportJSON(_ snapshot: DiagnosticsSnapshot, redactPersonalPaths: Bool = true) -> Data {
        let payload = redactPersonalPaths ? redact(snapshot) : snapshot
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(payload)) ?? Data()
    }

    public static func formatSummary(_ snapshot: DiagnosticsSnapshot, redactPersonalPaths: Bool = true) -> String {
        let s = redactPersonalPaths ? redact(snapshot) : snapshot
        let c = s.counters
        var lines: [String] = [
            "DiskPulse Diagnostics Summary",
            "Captured: \(ISO8601DateFormatter().string(from: s.capturedAt)) · Uptime: \(formatUptime(s.uptimeSeconds))",
            "Health: \(s.watcherHealth.rawValue) (scanning=\(s.isScanning)) · CPU: \(String(format: "%.1f%%", s.cpuPercent))",
            "Memory: \(ByteFormatting.decimalString(s.memoryFootprintBytes)) footprint / \(ByteFormatting.decimalString(s.residentSizeBytes)) RSS",
            "Inventory: \(s.trackedNodesCount) nodes · \(s.trackedLargeFilesCount) tracked large files · \(s.permissionLimitedCount) limited paths",
            "Scans: \(c.fullScansCompleted) full (\(c.fullScansFailed) failed, last \(c.lastFullScanDurationSec.map { String(format: "%.1fs", $0) } ?? "—"), \(c.lastFullScanFiles.formatted()) files) · \(c.incrementalScansCompleted) incremental (last \(c.lastIncrementalDurationMs.map { String(format: "%.1fms", $0) } ?? "—"))",
            "FSEvents: \(c.fsEventBatchesReceived) batches · \(c.fsEventsRawTotal) raw events · \(c.fsEventsCoalescedTargets) targets · \(c.fsEventsFullRescanTriggers) full triggers",
            "SQLite: \(c.sqliteWrites) writes (\(ByteFormatting.decimalString(c.sqliteBytesWritten)) session) · DB \(ByteFormatting.decimalString(s.databaseFileBytes)) + WAL \(ByteFormatting.decimalString(s.databaseWALBytes)) · \(c.sqliteCompactions) compactions",
            "Probes: \(c.volumeQuickPolls) statfs · \(c.volumeFullSubprocessPolls) diskutil/tmutil · \(c.fileProbeCalls) file probes · \(c.processAttributionCalls) libproc"
        ]
        if let target = c.lastIncrementalTarget {
            lines.append("Last incremental target: \(target)")
        }
        return lines.joined(separator: "\n")
    }

    public static func formatUptime(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h)h \(m)m \(s)s" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    public static func redactPath(_ input: String) -> String {
        let home = NSHomeDirectory()
        var out = input
        if !home.isEmpty && home != "/" {
            out = out.replacingOccurrences(of: "/System/Volumes/Data" + home, with: "~")
            out = out.replacingOccurrences(of: home, with: "~")
        }
        // Catch any other /Users/<name> segments cleanly.
        if let regex = try? NSRegularExpression(pattern: #"(?:/System/Volumes/Data)?/Users/[^/\s,)]+"#) {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "~")
        }
        return out
    }

    private static func sampleMemory() -> (footprint: Int64, resident: Int64) {
        var footprint: Int64 = 0
        var resident: Int64 = 0

        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if vmResult == KERN_SUCCESS {
            footprint = Int64(vmInfo.phys_footprint)
        }

        var basicInfo = mach_task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let basicResult = withUnsafeMutablePointer(to: &basicInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        if basicResult == KERN_SUCCESS {
            resident = Int64(basicInfo.resident_size)
        }
        return (footprint > 0 ? footprint : resident, resident)
    }

    private static func sampleDatabaseSizes(at path: String?) -> (db: Int64, wal: Int64) {
        guard let path, path != ":memory:" else { return (0, 0) }
        func sizeOf(_ p: String) -> Int64 {
            var st = stat()
            return stat(p, &st) == 0 ? st.st_size : 0
        }
        return (sizeOf(path), sizeOf(path + "-wal"))
    }
}
