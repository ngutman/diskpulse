import Foundation

// MARK: - Modular Engine Protocols

public protocol VolumeCollecting: Sendable {
    func collectContainerSnapshot() async throws -> APFSContainerSnapshot
    func collectQuickFreeSpace() async throws -> (totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64)
}

public struct FileScanOptions: Sendable {
    public let rootPath: String
    public let volumeName: String
    public let maxDetailDepth: Int
    public let minSeparateNodeBytes: Int64
    public let maxTrackedLargeFiles: Int
    public let excludedPrefixes: [String]
    public let throttleIO: Bool
    public let expectedRootDevice: Int32?
    // Only the live index needs to recognize previously single-link files.
    var retainInodes = false
    var filesystemRoot: String?
    /// When true, enumerate only direct regular files inside `rootPath` without
    /// recursing into subdirectories (used for FSEvents on mega-parent folders).
    var shallowDirectFilesOnly = false
    /// Use multi-worker TaskGroup parallelism for full volume walks; disable for
    /// small incremental subtree rescans to avoid thread-pool churn.
    var parallelize = true

    public init(
        rootPath: String,
        volumeName: String = "Data",
        maxDetailDepth: Int = 4,
        minSeparateNodeBytes: Int64 = 50_000_000, // 50 MB
        maxTrackedLargeFiles: Int = 50,
        excludedPrefixes: [String] = [
            "/dev",
            "/Volumes",
            "/System/Volumes/Data/System/Volumes",
            "/System/Volumes/Data/dev",
            "/System/Volumes/Data/Volumes",
            "/System/Volumes/Data/net",
            "/System/Volumes/Data/home",
            "/.Spotlight-V100",
            "/.fseventsd"
        ],
        throttleIO: Bool = true,
        expectedRootDevice: Int32? = nil
    ) {
        self.rootPath = rootPath
        self.volumeName = volumeName
        self.maxDetailDepth = maxDetailDepth
        self.minSeparateNodeBytes = minSeparateNodeBytes
        self.maxTrackedLargeFiles = maxTrackedLargeFiles
        self.excludedPrefixes = excludedPrefixes
        self.throttleIO = throttleIO
        self.expectedRootDevice = expectedRootDevice
    }
}

public protocol FileScanning: Sendable {
    func scan(
        options: FileScanOptions,
        onProgress: (@Sendable (Int, Int64) -> Void)?
    ) async throws -> ScanSummary

    func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)]
    func probeFiles(
        paths: [String],
        expectedDevices: [String: Int32]
    ) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)]
}

public extension FileScanning {
    func probeFiles(
        paths: [String],
        expectedDevices: [String: Int32]
    ) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        await probeFiles(paths: paths)
    }
}

public struct FileSystemBatchEvent: Sendable {
    public let affectedRoots: [String]
    public let requiresFullRescan: Bool
    public let lastEventId: UInt64
    public let rawEventCount: Int
    public let timestamp: Date

    public init(
        affectedRoots: [String],
        requiresFullRescan: Bool,
        lastEventId: UInt64,
        rawEventCount: Int,
        timestamp: Date = Date()
    ) {
        self.affectedRoots = affectedRoots
        self.requiresFullRescan = requiresFullRescan
        self.lastEventId = lastEventId
        self.rawEventCount = rawEventCount
        self.timestamp = timestamp
    }
}

public protocol FileWatching: Sendable {
    func start(
        paths: [String],
        sinceEventId: UInt64?,
        onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void
    ) throws
    func stop()
}

public protocol ProcessSampling: Sendable {
    func sampleOpenProcesses(forPaths targetPaths: [String]) async -> [String: ProcessAttribution]
}

public protocol RuleClassifying: Sendable {
    func classify(
        node: ScannedNode,
        observedProcess: ProcessAttribution?
    ) -> ClassifiedItem

    func classifyVolume(_ volume: APFSVolumeInfo) -> ClassifiedItem
    func makeReconciliationItem(unattributedBytes: Int64) -> ClassifiedItem
}

public protocol StoragePersisting: Sendable {
    func saveContainerSample(_ snapshot: APFSContainerSnapshot) throws
    func loadTrendPoints(window: TimeWindow, now: Date) throws -> [TrendPoint]
    func saveBucketSnapshot(timestamp: Date, items: [ClassifiedItem]) throws
    func loadBaselineBytes(window: TimeWindow, now: Date) throws -> [String: Int64]
    func loadBaselineWithTimestamp(window: TimeWindow, now: Date) throws -> (bytesById: [String: Int64], timestamp: Date?)
    func loadOmittedBucketBytes(at timestamp: Date) throws -> Int64?
    func saveCurrentItems(_ items: [ClassifiedItem]) throws
    func loadCurrentItems() throws -> [ClassifiedItem]
    func saveLastFSEventId(_ eventId: UInt64) throws
    func loadLastFSEventId() throws -> UInt64?
    func saveAlertRules(_ rules: [AlertRule]) throws
    func loadAlertRules() throws -> [AlertRule]
    func saveAlertEvent(_ event: AlertEvent) throws
    func loadRecentAlertEvents(limit: Int) throws -> [AlertEvent]
    func saveTrendAnnotation(_ annotation: TrendAnnotation) throws
    func loadTrendAnnotations(window: TimeWindow, now: Date) throws -> [TrendAnnotation]
    func compactOldSamples(now: Date) throws
    func clearBucketHistory(before timestamp: Date) throws
}

public extension StoragePersisting {
    func clearBucketHistory(before timestamp: Date) throws {}
    func loadOmittedBucketBytes(at timestamp: Date) throws -> Int64? { nil }

    func loadBaselineWithTimestamp(window: TimeWindow, now: Date) throws -> (bytesById: [String: Int64], timestamp: Date?) {
        (try loadBaselineBytes(window: window, now: now), nil)
    }
}
