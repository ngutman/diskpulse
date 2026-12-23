import Foundation

// MARK: - Core Enums

public enum TimeWindow: String, CaseIterable, Codable, Sendable, Identifiable {
    case m15 = "15m"
    case h1 = "1h"
    case h2 = "2h"
    case h24 = "24h"
    case d7 = "7d"
    case d30 = "30d"

    public var id: String { rawValue }

    public var durationSeconds: TimeInterval {
        switch self {
        case .m15: return 15 * 60
        case .h1: return 60 * 60
        case .h2: return 2 * 60 * 60
        case .h24: return 24 * 60 * 60
        case .d7: return 7 * 24 * 60 * 60
        case .d30: return 30 * 24 * 60 * 60
        }
    }

    public var displayLabel: String { rawValue }

    public var longLabel: String {
        switch self {
        case .m15: return "Last 15 minutes"
        case .h1: return "Last hour"
        case .h2: return "Last 2 hours"
        case .h24: return "Last 24 hours"
        case .d7: return "Last 7 days"
        case .d30: return "Last 30 days"
        }
    }

    public static var toolbarWindows: [TimeWindow] {
        [.m15, .h2, .h24, .d7]
    }
}

public enum PurposeCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case development = "Development"
    case containersAndVMs = "Containers & VMs"
    case appsAndSupport = "Apps & support"
    case aiAndModels = "AI & models"
    case personal = "Personal"
    case backupsAndSync = "Backups & sync"
    case systemAndCaches = "System & caches"
    case otherData = "Other data"
    case unattributed = "Unattributed"

    public var id: String { rawValue }
}

public enum CleanupTier: String, CaseIterable, Codable, Sendable, Identifiable {
    case keepByDefault = "Keep by default"
    case manageInApp = "Manage in app"
    case reviewProjects = "Review projects"
    case archiveOrOffload = "Archive or offload"
    case reviewCaches = "Review caches"
    case systemManaged = "System managed"
    case unclassified = "Unclassified"

    public var id: String { rawValue }

    public var defaultGuidance: String {
        switch self {
        case .keepByDefault:
            return "May include unique records, settings, or backup history. Keep unless you know it is obsolete."
        case .manageInApp:
            return "Review and prune inside the owning application or package manager."
        case .reviewProjects:
            return "Check for unpublished changes, open files, and active branches before removing."
        case .archiveOrOffload:
            return "Verify another copy or completed cloud sync before moving originals off the SSD."
        case .reviewCaches:
            return "Caches can refill automatically or share APFS blocks with active projects. Check before clearing."
        case .systemManaged:
            return "Managed by macOS. Do not delete directly."
        case .unclassified:
            return "Accounting difference or unclassified path; not a cleanup estimate."
        }
    }
}

public enum ExploreDimension: String, CaseIterable, Codable, Sendable, Identifiable {
    case purpose = "Purpose"
    case software = "Software"
    case location = "Location"
    case items = "Items"
    case cleanup = "Cleanup"
    case volume = "Volumes"

    public var id: String { rawValue }
}

public enum ExploreVisualMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case list = "List"
    case map = "Map"
    case tree = "Tree"

    public var id: String { rawValue }
}

public enum AttributionConfidence: String, Codable, Sendable {
    case observedOpen = "Observed open"
    case pathOwner = "Path owner"
    case volumeTelemetry = "APFS telemetry"
    case shortLivedUnknown = "Short-lived / inferred"
}

public enum MonitoringMode: String, Codable, Sendable {
    case readOnly = "Read-Only"
    case cleanupEnabled = "Cleanup Opt-In" // Legacy decoding only. Never authorizes a file operation.
}

public enum WatcherHealth: String, Codable, Sendable {
    case live = "Live"
    case indexing = "Indexing"
    case reconciling = "Reconciling"
    case pausedBattery = "Throttled"
    case idle = "Idle"
}

// MARK: - APFS & Volume Telemetry

public struct APFSVolumeInfo: Codable, Sendable, Identifiable, Hashable {
    public let id: String            // e.g. "disk3s5"
    public let name: String          // e.g. "Data", "Macintosh HD", "VM", "Nix Store"
    public let role: String          // e.g. "Data", "System", "VM", "Preboot", "Recovery", "None"
    public let mountPoint: String?   // e.g. "/System/Volumes/Data", "/nix", nil if unmounted
    public let capacityConsumedBytes: Int64
    public let isSealed: Bool
    public let isFileVaultUnlocked: Bool

    public init(
        id: String,
        name: String,
        role: String,
        mountPoint: String?,
        capacityConsumedBytes: Int64,
        isSealed: Bool = false,
        isFileVaultUnlocked: Bool = false
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.mountPoint = mountPoint
        self.capacityConsumedBytes = capacityConsumedBytes
        self.isSealed = isSealed
        self.isFileVaultUnlocked = isFileVaultUnlocked
    }
}

public struct APFSSnapshotInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    public let createdAt: Date?
    public let volumeName: String

    public init(name: String, createdAt: Date?, volumeName: String = "Data") {
        self.name = name
        self.createdAt = createdAt
        self.volumeName = volumeName
    }
}

public struct APFSContainerSnapshot: Codable, Sendable, Hashable {
    public let timestamp: Date
    public let containerReference: String     // e.g. "disk3"
    public let capacityCeilingBytes: Int64    // Total physical SSD container bytes
    public let capacityInUseBytes: Int64      // Used across all volumes in container
    public let strictFreeBytes: Int64         // Unallocated container bytes
    public let availableImportantBytes: Int64 // macOS NSURLVolumeAvailableCapacityForImportantUsageKey
    public let volumes: [APFSVolumeInfo]
    public let localSnapshots: [APFSSnapshotInfo]

    public var purgeableBytes: Int64 {
        max(0, availableImportantBytes - strictFreeBytes)
    }

    public var usedFraction: Double {
        guard capacityCeilingBytes > 0 else { return 0 }
        return Double(capacityInUseBytes) / Double(capacityCeilingBytes)
    }

    public init(
        timestamp: Date = Date(),
        containerReference: String,
        capacityCeilingBytes: Int64,
        capacityInUseBytes: Int64,
        strictFreeBytes: Int64,
        availableImportantBytes: Int64,
        volumes: [APFSVolumeInfo],
        localSnapshots: [APFSSnapshotInfo] = []
    ) {
        self.timestamp = timestamp
        self.containerReference = containerReference
        self.capacityCeilingBytes = capacityCeilingBytes
        self.capacityInUseBytes = capacityInUseBytes
        self.strictFreeBytes = strictFreeBytes
        self.availableImportantBytes = availableImportantBytes
        self.volumes = volumes
        self.localSnapshots = localSnapshots
    }
}

// MARK: - Scanner & Classified Items

public struct APFSFlags: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let sparse = APFSFlags(rawValue: 1 << 0)
    public static let cloneHeavy = APFSFlags(rawValue: 1 << 1)
    public static let hardLinked = APFSFlags(rawValue: 1 << 2)
    public static let datalessCloud = APFSFlags(rawValue: 1 << 3)
    public static let permissionLimited = APFSFlags(rawValue: 1 << 4)
    public static let gitWorktree = APFSFlags(rawValue: 1 << 5)
    public static let snapshotPinnedRisk = APFSFlags(rawValue: 1 << 6)
}

public struct GitWorktreeMetadata: Codable, Sendable, Hashable {
    public let branchName: String?
    public let headShortSHA: String?
    public let isLinkedWorktree: Bool
    public let hasLocalChangesHint: Bool

    public init(
        branchName: String?,
        headShortSHA: String?,
        isLinkedWorktree: Bool,
        hasLocalChangesHint: Bool = false
    ) {
        self.branchName = branchName
        self.headShortSHA = headShortSHA
        self.isLinkedWorktree = isLinkedWorktree
        self.hasLocalChangesHint = hasLocalChangesHint
    }
}

public struct ProcessAttribution: Codable, Sendable, Hashable {
    public let confidence: AttributionConfidence
    public let processName: String?
    public let pid: Int32?
    public let ownerLabel: String
    public let observedAt: Date?

    public var badgeText: String {
        switch confidence {
        case .observedOpen:
            if let proc = processName {
                return "Observed open · \(proc)"
            }
            return "Observed open"
        case .pathOwner:
            return "Path owner · \(ownerLabel)"
        case .volumeTelemetry:
            return "APFS telemetry · \(ownerLabel)"
        case .shortLivedUnknown:
            return "Inferred · \(ownerLabel) (process exited)"
        }
    }

    public init(
        confidence: AttributionConfidence,
        processName: String? = nil,
        pid: Int32? = nil,
        ownerLabel: String,
        observedAt: Date? = nil
    ) {
        self.confidence = confidence
        self.processName = processName
        self.pid = pid
        self.ownerLabel = ownerLabel
        self.observedAt = observedAt
    }
}

public struct ScannedNode: Codable, Sendable, Hashable {
    public let path: String
    public let displayName: String
    public let allocatedBytes: Int64
    public let logicalBytes: Int64
    public let fileCount: Int
    public let isDirectory: Bool
    public let modifiedAt: Date?
    public let flags: APFSFlags
    public let volumeName: String
    public let datalessPlaceholderCount: Int
    public let datalessLogicalBytes: Int64

    public init(
        path: String,
        displayName: String,
        allocatedBytes: Int64,
        logicalBytes: Int64,
        fileCount: Int = 1,
        isDirectory: Bool = true,
        modifiedAt: Date? = nil,
        flags: APFSFlags = [],
        volumeName: String = "Data",
        datalessPlaceholderCount: Int = 0,
        datalessLogicalBytes: Int64 = 0
    ) {
        self.path = path
        self.displayName = displayName
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.fileCount = fileCount
        self.isDirectory = isDirectory
        self.modifiedAt = modifiedAt
        self.flags = flags
        self.volumeName = volumeName
        self.datalessPlaceholderCount = datalessPlaceholderCount
        self.datalessLogicalBytes = datalessLogicalBytes
    }
}

extension ScannedNode {
    func resized(_ allocated: Int64, _ logical: Int64, count: Int? = nil, modified: Date? = nil) -> ScannedNode {
        ScannedNode(path: path, displayName: displayName, allocatedBytes: allocated, logicalBytes: logical,
            fileCount: count ?? fileCount, isDirectory: isDirectory, modifiedAt: modified ?? modifiedAt,
            flags: flags, volumeName: volumeName, datalessPlaceholderCount: datalessPlaceholderCount,
            datalessLogicalBytes: datalessLogicalBytes)
    }
}

public struct PermissionLimitedEntry: Codable, Sendable, Identifiable, Hashable {
    public var id: String { path }
    public let path: String
    public let errnoCode: Int32
    public let isLikelyFDAFixable: Bool

    public init(path: String, errnoCode: Int32, isLikelyFDAFixable: Bool) {
        self.path = path
        self.errnoCode = errnoCode
        self.isLikelyFDAFixable = isLikelyFDAFixable
    }
}

// Live index only. Do not encode inode lists in reports or persisted snapshots.
struct InodeBucket: Sendable {
    struct Link: Sendable {
        let inode: UInt64
        let bytes: Int64
        let charged: Bool
    }
    var singles: [UInt64] = []
    var links: [Link] = []
}

struct ScanOwnership: Sendable {
    var device: Int32
    var buckets: [String: InodeBucket]
    var trackedIDs: [String: UInt64]
}

public struct ScanSummary: Codable, Sendable {
    var ownership: ScanOwnership?
    var rootDevice: Int32?

    private enum CodingKeys: CodingKey {
        case startedAt, completedAt, rootPath, nodes, trackedLargeMutableFiles, permissionLimited
        case totalAllocatedBytes, totalLogicalBytes, hardLinkSavedBytes, datalessFileCount, datalessLogicalBytes, totalFilesVisited
    }

    public let startedAt: Date
    public let completedAt: Date
    public let rootPath: String
    public let nodes: [ScannedNode]
    public let trackedLargeMutableFiles: [ScannedNode]
    public let permissionLimited: [PermissionLimitedEntry]
    public let totalAllocatedBytes: Int64
    public let totalLogicalBytes: Int64
    public let hardLinkSavedBytes: Int64
    public let datalessFileCount: Int
    public let datalessLogicalBytes: Int64
    public let totalFilesVisited: Int

    public init(
        startedAt: Date,
        completedAt: Date,
        rootPath: String,
        nodes: [ScannedNode],
        trackedLargeMutableFiles: [ScannedNode] = [],
        permissionLimited: [PermissionLimitedEntry] = [],
        totalAllocatedBytes: Int64,
        totalLogicalBytes: Int64,
        hardLinkSavedBytes: Int64 = 0,
        datalessFileCount: Int = 0,
        datalessLogicalBytes: Int64 = 0,
        totalFilesVisited: Int = 0
    ) {
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.rootPath = rootPath
        self.nodes = nodes
        self.trackedLargeMutableFiles = trackedLargeMutableFiles
        self.permissionLimited = permissionLimited
        self.totalAllocatedBytes = totalAllocatedBytes
        self.totalLogicalBytes = totalLogicalBytes
        self.hardLinkSavedBytes = hardLinkSavedBytes
        self.datalessFileCount = datalessFileCount
        self.datalessLogicalBytes = datalessLogicalBytes
        self.totalFilesVisited = totalFilesVisited
    }
}

public struct ClassifiedItem: Codable, Sendable, Identifiable, Hashable {
    public let id: String             // stable canonical path or volume key
    public let name: String
    public let path: String
    public let allocatedBytes: Int64
    public let logicalBytes: Int64
    public let purpose: PurposeCategory
    public let software: String
    public let location: String
    public let cleanup: CleanupTier
    public let volume: String
    public let safetyNote: String
    public let apfsCaveat: String
    public let flags: APFSFlags
    public let attribution: ProcessAttribution
    public let gitMetadata: GitWorktreeMetadata?
    public let modifiedAt: Date?
    // Older stored snapshots have no file type. Unknown types cannot be queued.
    public let isDirectory: Bool?
    public let isRemainder: Bool

    public var isSparseSignificant: Bool {
        flags.contains(.sparse) || (logicalBytes > allocatedBytes + 50_000_000 && allocatedBytes > 0)
    }

    public init(
        id: String,
        name: String,
        path: String,
        allocatedBytes: Int64,
        logicalBytes: Int64,
        purpose: PurposeCategory,
        software: String,
        location: String,
        cleanup: CleanupTier,
        volume: String,
        safetyNote: String,
        apfsCaveat: String,
        flags: APFSFlags = [],
        attribution: ProcessAttribution,
        gitMetadata: GitWorktreeMetadata? = nil,
        modifiedAt: Date? = nil,
        isRemainder: Bool = false,
        isDirectory: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.purpose = purpose
        self.software = software
        self.location = location
        self.cleanup = cleanup
        self.volume = volume
        self.safetyNote = safetyNote
        self.apfsCaveat = apfsCaveat
        self.flags = flags
        self.attribution = attribution
        self.gitMetadata = gitMetadata
        self.modifiedAt = modifiedAt
        self.isRemainder = isRemainder
        self.isDirectory = isDirectory
    }
}

// MARK: - Deltas, Groups, Trees, Trends & Alerts

public struct DeltaEntry: Codable, Sendable, Identifiable, Hashable {
    public var id: String { item.id }
    public let item: ClassifiedItem
    public let window: TimeWindow
    public let deltaBytes: Int64
    public let previousBytes: Int64
    public let isAbsentFromLatestScan: Bool
    public let isEstimated: Bool

    private enum CodingKeys: String, CodingKey {
        case item, window, deltaBytes, previousBytes, isAbsentFromLatestScan, isEstimated
    }

    public init(
        item: ClassifiedItem,
        window: TimeWindow,
        deltaBytes: Int64,
        previousBytes: Int64,
        isAbsentFromLatestScan: Bool = false,
        isEstimated: Bool = false
    ) {
        self.item = item
        self.window = window
        self.deltaBytes = deltaBytes
        self.previousBytes = previousBytes
        self.isAbsentFromLatestScan = isAbsentFromLatestScan
        self.isEstimated = isEstimated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        item = try c.decode(ClassifiedItem.self, forKey: .item)
        window = try c.decode(TimeWindow.self, forKey: .window)
        deltaBytes = try c.decode(Int64.self, forKey: .deltaBytes)
        previousBytes = try c.decode(Int64.self, forKey: .previousBytes)
        isAbsentFromLatestScan = try c.decodeIfPresent(Bool.self, forKey: .isAbsentFromLatestScan) ?? false
        isEstimated = try c.decodeIfPresent(Bool.self, forKey: .isEstimated) ?? false
    }
}

public struct StorageGroup: Codable, Sendable, Identifiable, Hashable {
    public var id: String { "\(dimension.rawValue)::\(key)" }
    public let dimension: ExploreDimension
    public let key: String
    public let allocatedBytes: Int64
    public let deltaBytes: Int64
    public let itemCount: Int
    public let dominantPurpose: PurposeCategory
    public let topItems: [ClassifiedItem]

    public init(
        dimension: ExploreDimension,
        key: String,
        allocatedBytes: Int64,
        deltaBytes: Int64,
        itemCount: Int,
        dominantPurpose: PurposeCategory,
        topItems: [ClassifiedItem]
    ) {
        self.dimension = dimension
        self.key = key
        self.allocatedBytes = allocatedBytes
        self.deltaBytes = deltaBytes
        self.itemCount = itemCount
        self.dominantPurpose = dominantPurpose
        self.topItems = topItems
    }
}

public struct HierarchyTreeNode: Codable, Sendable, Identifiable, Hashable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let allocatedBytes: Int64
    public let deltaBytes: Int64
    public let purpose: PurposeCategory
    public let item: ClassifiedItem?
    public let children: [HierarchyTreeNode]

    public init(
        name: String,
        path: String,
        allocatedBytes: Int64,
        deltaBytes: Int64,
        purpose: PurposeCategory,
        item: ClassifiedItem? = nil,
        children: [HierarchyTreeNode] = []
    ) {
        self.name = name
        self.path = path
        self.allocatedBytes = allocatedBytes
        self.deltaBytes = deltaBytes
        self.purpose = purpose
        self.item = item
        self.children = children
    }
}

public struct TrendPoint: Codable, Sendable, Identifiable, Hashable {
    public var id: Date { timestamp }
    public let timestamp: Date
    public let usedBytes: Int64
    public let strictFreeBytes: Int64
    public let availableImportantBytes: Int64
    public let vmSwapBytes: Int64

    public init(
        timestamp: Date,
        usedBytes: Int64,
        strictFreeBytes: Int64,
        availableImportantBytes: Int64,
        vmSwapBytes: Int64 = 0
    ) {
        self.timestamp = timestamp
        self.usedBytes = usedBytes
        self.strictFreeBytes = strictFreeBytes
        self.availableImportantBytes = availableImportantBytes
        self.vmSwapBytes = vmSwapBytes
    }
}

public struct TrendAnnotation: Codable, Sendable, Identifiable, Hashable {
    public static let window: TimeInterval = 300
    public static let thresholdBytes: Int64 = 2_000_000_000

    public let id: String
    public let timestamp: Date
    public let label: String
    public let deltaBytes: Int64
    public let isPositiveGrowth: Bool
    // The matching volume sample can be compacted away independently.
    public let usedBytes: Int64?

    public init(id: String = UUID().uuidString, timestamp: Date, label: String, deltaBytes: Int64, isPositiveGrowth: Bool,
                usedBytes: Int64? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.label = label
        self.deltaBytes = deltaBytes
        self.isPositiveGrowth = isPositiveGrowth
        self.usedBytes = usedBytes
    }

    func withContext(_ label: String) -> Self {
        Self(id: id, timestamp: timestamp, label: label, deltaBytes: deltaBytes,
             isPositiveGrowth: isPositiveGrowth, usedBytes: usedBytes)
    }
}

public enum AlertRuleKind: String, Codable, Sendable, CaseIterable {
    case lowFreeSpace = "Low Free Space"
    case burnRateSpike = "Rapid Growth"
    case pathBudget = "Path Watchlist"
    case softwareBudget = "Software Budget"
}

public struct AlertRule: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public var title: String
    public var kind: AlertRuleKind
    public var isEnabled: Bool
    public var thresholdBytes: Int64
    public var window: TimeWindow?
    public var targetMatch: String?   // path prefix or software name
    public var cooldownMinutes: Int
    public var snoozedUntil: Date?

    public init(
        id: String,
        title: String,
        kind: AlertRuleKind,
        isEnabled: Bool = true,
        thresholdBytes: Int64,
        window: TimeWindow? = nil,
        targetMatch: String? = nil,
        cooldownMinutes: Int = 60,
        snoozedUntil: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.isEnabled = isEnabled
        self.thresholdBytes = thresholdBytes
        self.window = window
        self.targetMatch = targetMatch
        self.cooldownMinutes = cooldownMinutes
        self.snoozedUntil = snoozedUntil
    }
}

public struct AlertEvent: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let ruleId: String
    public let triggeredAt: Date
    public let title: String
    public let detail: String
    public let observedBytes: Int64
    public let isActive: Bool
    /// The limit when this transition was recorded. Older events only have it in detail.
    public let thresholdBytes: Int64?

    public init(
        id: String = UUID().uuidString,
        ruleId: String,
        triggeredAt: Date = Date(),
        title: String,
        detail: String,
        observedBytes: Int64,
        isActive: Bool = true,
        thresholdBytes: Int64? = nil
    ) {
        self.id = id
        self.ruleId = ruleId
        self.triggeredAt = triggeredAt
        self.title = title
        self.detail = detail
        self.observedBytes = observedBytes
        self.isActive = isActive
        self.thresholdBytes = thresholdBytes
    }
}

public struct CoverageReport: Codable, Sendable, Hashable {
    public let hasFullDiskAccess: Bool
    public let attributedFraction: Double
    public let unattributedBytes: Int64
    public let permissionLimitedPaths: [PermissionLimitedEntry]
    public let localSnapshotCount: Int
    public let datalessPlaceholderCount: Int
    public let hardLinkSavedBytes: Int64
    public let lastReconciledAt: Date?

    public init(
        hasFullDiskAccess: Bool,
        attributedFraction: Double,
        unattributedBytes: Int64,
        permissionLimitedPaths: [PermissionLimitedEntry],
        localSnapshotCount: Int,
        datalessPlaceholderCount: Int,
        hardLinkSavedBytes: Int64,
        lastReconciledAt: Date?
    ) {
        self.hasFullDiskAccess = hasFullDiskAccess
        self.attributedFraction = attributedFraction
        self.unattributedBytes = unattributedBytes
        self.permissionLimitedPaths = permissionLimitedPaths
        self.localSnapshotCount = localSnapshotCount
        self.datalessPlaceholderCount = datalessPlaceholderCount
        self.hardLinkSavedBytes = hardLinkSavedBytes
        self.lastReconciledAt = lastReconciledAt
    }
}

public struct ExploreFilter: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(dimension.rawValue)::\(value)" }
    public let dimension: ExploreDimension
    public let value: String

    public init(dimension: ExploreDimension, value: String) {
        self.dimension = dimension
        self.value = value
    }
}

// MARK: - Formatting Helpers (Decimal GB matching macOS & prototype)

public enum ByteFormatting {
    public static func decimalString(_ bytes: Int64) -> String {
        let absBytes = Double(abs(bytes))
        let sign = bytes < 0 ? "−" : ""
        if absBytes >= 1_000_000_000_000 {
            return String(format: "%@%.2f TB", sign, absBytes / 1_000_000_000_000)
        } else if absBytes >= 1_000_000_000 {
            let gb = absBytes / 1_000_000_000
            return gb >= 100 ? String(format: "%@%.1f GB", sign, gb) : String(format: "%@%.1f GB", sign, gb)
        } else if absBytes >= 1_000_000 {
            return String(format: "%@%.0f MB", sign, absBytes / 1_000_000)
        } else if absBytes >= 1_000 {
            return String(format: "%@%.0f KB", sign, absBytes / 1_000)
        } else if absBytes == 0 {
            return "0 B"
        } else {
            return "\(sign)\(Int(absBytes)) B"
        }
    }

    public static func compactDecimalString(_ bytes: Int64) -> String {
        let absBytes = Double(abs(bytes))
        let sign = bytes < 0 ? "−" : ""
        if absBytes >= 1_000_000_000 {
            let gb = absBytes / 1_000_000_000
            return gb >= 100 ? String(format: "%@%.0fG", sign, gb) : String(format: "%@%.1fG", sign, gb)
        } else if absBytes >= 1_000_000 {
            return String(format: "%@%.0fM", sign, absBytes / 1_000_000)
        } else if absBytes == 0 {
            return "0B"
        }
        return "<1M"
    }

    public static func signedDeltaString(_ deltaBytes: Int64) -> String {
        if abs(deltaBytes) < 1_000_000 { return "0 B" }
        let prefix = deltaBytes > 0 ? "+" : "−"
        return prefix + decimalString(abs(deltaBytes))
    }

    public static func percentString(part: Int64, total: Int64) -> String {
        guard total > 0, part > 0 else { return "0.0%" }
        let pct = Double(part) * 100.0 / Double(total)
        if pct < 0.1 { return "<0.1%" }
        return String(format: "%.1f%%", pct)
    }
}
