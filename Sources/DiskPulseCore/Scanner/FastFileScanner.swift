import Darwin
import Foundation

// Only retry operations that cannot have succeeded on EINTR. Never retry close().
@inline(__always)
func retryInterrupted(_ operation: () -> Int32) throws -> Int32 {
    var result = operation()
    while result == -1 && errno == EINTR {
        try Task.checkCancellation()
        result = operation()
    }
    return result
}

public final class FastFileScanner: FileScanning, Sendable {
    public init() {}

    // Reserve room for the app, queued parents and each worker’s recursive walk.
    static func workerCount(processors: Int, openFiles: rlim_t) -> Int {
        min(6, max(2, processors / 2), max(1, Int(openFiles / 64)))
    }

    public func scan(
        options: FileScanOptions, onProgress: (@Sendable (Int, Int64) -> Void)? = nil
    ) async throws -> ScanSummary {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility) {
            guard let onProgress else { return try await Walker(options: options, progress: nil).run() }
            // Workers report batches rather than competing to publish their local
            // counters. Only the consumer calls the client, in order.
            let (stream, channel) = AsyncStream<(Int, Int64)>.makeStream()
            let consumer = Task {
                var files = 0, bytes: Int64 = 0
                for await batch in stream {
                    files += batch.0
                    bytes += batch.1
                    onProgress(files, bytes)
                }
            }
            do {
                let result = try await Walker(options: options) { count, bytes in
                    channel.yield((count, bytes))
                }.run()
                channel.finish()
                await consumer.value
                try Task.checkCancellation()
                onProgress(result.totalFilesVisited, result.totalAllocatedBytes)
                return result
            } catch {
                channel.finish()
                consumer.cancel()
                await consumer.value
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    public func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        await probeFiles(paths: paths, expectedDevices: [:])
    }

    public func probeFiles(
        paths: [String],
        expectedDevices: [String: Int32]
    ) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        var result: [String: (Int64, Int64, Date?)] = [:]
        for path in paths {
            if Task.isCancelled { break }
            let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path.hasPrefix("/etc/")
                ? "/private" + path : path
            if let expected = expectedDevices[path] {
                guard (try? Walker.validate(physical, expected: expected)) != nil else { continue }
            }
            var st = stat()
            guard (try? retryInterrupted { lstat(physical, &st) }) == 0, st.st_mode & S_IFMT == S_IFREG else { continue }
            if let expected = expectedDevices[path], st.st_dev != expected { continue }
            result[path] = (Int64(st.st_blocks) * 512, st.st_size, st.st_mtimespec.date)
        }
        return result
    }

    public static func isLikelyFDAFixable(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        let home: ArraySlice<Substring>
        if components.first == "~" {
            home = components.dropFirst()
        } else if components.first == "Users" {
            home = components.dropFirst(2)
        } else if path.hasPrefix("/System/Volumes/Data/Users/") {
            home = components.dropFirst(5)
        } else {
            return false
        }
        if home.contains(where: { $0.hasPrefix("Photos Library") || $0.hasSuffix(".photoslibrary") }) { return true }
        guard home.first == "Library", let folder = home.dropFirst().first else { return false }
        return ["Mail", "Messages", "Safari", "Application Support", "Containers", "Group Containers",
                "Calendars", "Cookies"].contains(folder)
    }

    /// Exposes the exact length-prefixed `getattrlistbulk` record framing and
    /// `BulkRecord.decode()` parser for property-based and sanitizer testing.
    internal static func decodeBulkBufferForTesting(_ data: Data) -> Int {
        data.withUnsafeBytes { raw in
            var offset = 0
            var decoded = 0
            while offset + 4 <= raw.count {
                let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard length >= 4, length <= raw.count - offset else { break }
                var record = BulkRecord(bytes: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + length)]))
                if (try? record.decode()) != nil { decoded += 1 }
                offset += length
            }
            return decoded
        }
    }
}

private extension timespec {
    var date: Date { Date(timeIntervalSince1970: Double(tv_sec) + Double(tv_nsec) / 1e9) }
}

private struct FileKey: Hashable {
    let device: dev_t
    let id: UInt64
}

private struct Metadata {
    let key: FileKey
    let directory: Bool
    let flags: UInt32
    let modified: Date
    let links: UInt32
    let allocated: Int64
    let logical: Int64

    static func read(_ path: String, parent: Int32 = AT_FDCWD) throws -> Metadata? {
        var st = stat()
        guard try retryInterrupted({ fstatat(parent, path, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let type = st.st_mode & S_IFMT
        guard type == S_IFDIR || type == S_IFREG else { return nil }
        return Metadata(
            key: FileKey(device: st.st_dev, id: st.st_ino), directory: type == S_IFDIR,
            flags: st.st_flags, modified: st.st_mtimespec.date, links: UInt32(st.st_nlink),
            allocated: Int64(st.st_blocks) * 512, logical: st.st_size
        )
    }
}

// Darwin packs fields on four-byte boundaries in attribute-bit order, even on arm64.
// A missing attribute occupies no space unless FSOPT_PACK_INVAL_ATTRS was requested.
private struct BulkRecord {
    static let common = UInt32(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE |
                               ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
    static let file = UInt32(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
    let bytes: UnsafeRawBufferPointer
    var offset = MemoryLayout<UInt32>.size

    mutating func take<T>(_ type: T.Type) throws -> T {
        guard offset + MemoryLayout<T>.size <= bytes.count else { throw POSIXError(.EIO) }
        defer { offset += MemoryLayout<T>.size }
        return bytes.loadUnaligned(fromByteOffset: offset, as: T.self)
    }

    mutating func decode() throws -> (name: String, error: Int32, metadata: Metadata?)? {
        let attrs = try take(attribute_set_t.self)
        let error = attrs.commonattr & UInt32(ATTR_CMN_ERROR) != 0 ? try take(Int32.self) : 0
        guard attrs.commonattr & UInt32(ATTR_CMN_NAME) != 0 else { return nil }
        let base = offset
        let ref = try take(attrreference_t.self)
        let start = base + Int(ref.attr_dataoffset)
        let end = start + Int(ref.attr_length)
        guard start >= offset, end > start, end <= bytes.count, bytes[end - 1] == 0 else { throw POSIXError(.EIO) }
        let name = String(decoding: bytes[start..<(end - 1)], as: UTF8.self)
        guard error == 0, attrs.commonattr & Self.common == Self.common else { return (name, error, nil) }
        let device = try take(dev_t.self)
        let type = try take(UInt32.self)
        guard type == VDIR.rawValue || type == VREG.rawValue else { return nil }
        let modified = try take(timespec.self)
        let flags = try take(UInt32.self)
        let id = try take(UInt64.self)
        let directory = type == VDIR.rawValue
        guard directory || attrs.fileattr & Self.file == Self.file else { return (name, 0, nil) }
        let info = try Metadata(
            key: FileKey(device: device, id: id), directory: directory, flags: flags, modified: modified.date,
            links: directory ? 0 : take(UInt32.self), allocated: directory ? 0 : take(off_t.self),
            logical: directory ? 0 : take(off_t.self)
        )
        return (name, 0, info)
    }
}

private struct Totals {
    var allocated: Int64 = 0
    var logical: Int64 = 0
    var count = 0
    var placeholders = 0
    var cloudBytes: Int64 = 0
    var flags: APFSFlags = []

    mutating func add(_ other: Totals) {
        allocated += other.allocated
        logical += other.logical
        count += other.count
        placeholders += other.placeholders
        cloudBytes += other.cloudBytes
        flags.formUnion(other.flags)
    }
}

private final class DirectoryHandle: Sendable {
    let fd: Int32
    init(taking fd: Int32) { self.fd = fd }
    deinit { close(fd) }
}

// Only queued and running jobs need the descriptor. A join can outlive
// every sibling that needs openat, so it retains only the directory metadata.
private struct QueuedDirectory: Sendable {
    let parent: DirectoryHandle
    let job: DirectoryJob
}

private struct DirectoryJob: Sendable {
    let path: String
    let name: String
    let info: Metadata
    let depth: Int
    let cloud: Bool

    var startsPartition: Bool { isPartitionBoundary(path, depth: depth) }
}

// Only start a new inode budget where the result is guaranteed its own row.
private func isPartitionBoundary(_ path: String, depth: Int) -> Bool {
    depth == 1 || (depth == 3 && path.hasPrefix("/System/Volumes/Data/Users/"))
}

// The single-inode cache budget belongs to the original scan partition.
// Splitting a large tree into more jobs must not multiply its allowance.
private final class InodeBudget {
    private var remaining = Walker.maxRetainedSingleInodes
    var keys: [String] = []
    var enabled: Bool { remaining >= 0 }

    func consume(_ count: Int, buckets: inout [String: InodeBucket]) {
        guard enabled else { return }
        remaining -= count
        if !enabled {
            for key in keys {
                if buckets[key]?.links.isEmpty == true { buckets[key] = nil }
                else { buckets[key]?.singles = [] }
            }
            keys = []
        }
    }
}

// Only the task-group consumer mutates a join. Workers receive a single child
// and return values. Keep unclaimed bytes with their parent until the last
// sibling finishes, regardless of which worker picked it up.
private final class DirectoryJoin {
    let directory: DirectoryJob?
    let parent: DirectoryJoin?
    var jobs: [QueuedDirectory]
    let budget: InodeBudget
    var outstanding: Int
    var directLinks = 0
    var hasRows = false
    var remainder = Totals()
    var inodes = InodeBucket()

    init(_ jobs: [QueuedDirectory], directory: DirectoryJob? = nil, parent: DirectoryJoin? = nil,
         budget: InodeBudget = InodeBudget()) {
        self.jobs = jobs
        self.outstanding = jobs.count
        self.directory = directory
        self.parent = parent
        self.budget = budget
    }
}

private struct RowParent: Sendable {
    let directLinks: Int
    let info: Metadata
    let depth: Int
}

private struct Subtree: Sendable {
    let parents: [String: RowParent]
    let slot: Int
    let job: DirectoryJob
    let singleCount: Int
    let unclaimed: Totals
    let jobs: [QueuedDirectory]
    let totals: Totals
    let nodes: [ScannedNode]
    let largest: [ScannedNode]
    let limited: [PermissionLimitedEntry]
    let buckets: [String: InodeBucket]
    let remainder: InodeBucket
    let trackedIDs: [String: UInt64]
}

// Reuse a bounded set of buffers across jobs. Never suspend while the
// calling thread has a modified I/O policy.
private actor ScanWorker {
    let walker: Walker

    init(options: FileScanOptions, device: dev_t, progress: (@Sendable (Int, Int64) -> Void)?) {
        walker = Walker(options: options, progress: progress)
        walker.rootDevice = device
    }

    func scan(_ queued: QueuedDirectory, slot: Int, split: Bool, keepSingles: Bool) throws -> Subtree {
        let job = queued.job
        walker.retainSingles = keepSingles
        walker.singleInodesTracked = 0
        walker.splitDepth = split ? job.depth : nil
        defer {
            walker.jobs = []
            walker.rootRemainder = Totals()
            walker.seen.removeAll(keepingCapacity: true)
            walker.buckets = [:]
            walker.pending = InodeBucket()
            walker.parents = [:]
            walker.nodes = []
            walker.largest = []
            walker.trackedIDs = [:]
            walker.limited = []
        }
        let totals = try walker.throttled {
            try walker.walk(job.path, name: job.name, parent: queued.parent.fd, info: job.info,
                            depth: job.depth, cloud: job.cloud)
        }
        return Subtree(parents: walker.parents, slot: slot, job: job, singleCount: walker.singleInodesTracked,
                       unclaimed: walker.rootRemainder, jobs: walker.jobs, totals: totals,
                       nodes: walker.nodes, largest: walker.largest, limited: walker.limited,
                       buckets: walker.buckets, remainder: walker.pending, trackedIDs: walker.trackedIDs)
    }
}

// Each worker owns its buffer, inode set and synchronous thread policy.
private final class Walker {
    let options: FileScanOptions
    let progress: (@Sendable (Int, Int64) -> Void)?
    let exclusions: [String]
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 * 1024, alignment: 8)
    var request = attrlist()
    var rootDevice: dev_t = 0
    var seen = Set<FileKey>()
    var buckets: [String: InodeBucket] = [:]
    var pending = InodeBucket()
    var trackedIDs: [String: UInt64] = [:]
    var jobs: [QueuedDirectory] = []
    var rootRemainder = Totals()
    var parents: [String: RowParent] = [:]
    var openedRoot = false
    var splitDepth: Int?
    var limited: [PermissionLimitedEntry] = []
    var nodes: [ScannedNode] = []
    var largest: [ScannedNode] = []
    var visited = 0
    var allocated: Int64 = 0
    var entries = 0
    private var extraCleanupRows = 0

    var retainSingles: Bool
    var singleInodesTracked = 0
    static let maxRetainedSingleInodes = 100_000
    static let maxRetainedHardLinks = 100_000

    init(options: FileScanOptions, progress: (@Sendable (Int, Int64) -> Void)?) {
        self.options = options
        self.retainSingles = options.retainInodes
        self.progress = progress
        self.exclusions = options.excludedPrefixes.filter { !$0.isEmpty }.map { $0.lowercased() }.map {
            $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0
        }
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_ERROR) | BulkRecord.common
        request.fileattr = BulkRecord.file
    }

    deinit {
        buffer.deallocate()
    }

    func throttled<T>(_ body: () throws -> T) rethrows -> T {
        let oldPolicy = options.throttleIO ? getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD) : -1
        let changed = oldPolicy >= 0 && setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE) == 0
        defer {
            if changed { setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, oldPolicy) }
        }
        return try body()
    }

    func run() async throws -> ScanSummary {
        let start = Date()
        if options.expectedRootDevice != nil && options.rootPath.split(separator: "/").contains("..") {
            throw POSIXError(.EINVAL)
        }
        let root = URL(fileURLWithPath: options.rootPath, isDirectory: true).path
        let physical = options.filesystemRoot ?? root
        var totals = Totals()
        if !excluded(root) {
            if let expected = options.expectedRootDevice { try Self.validate(physical, expected: expected) }
            if let info = try Metadata.read(physical) {
                if let expected = options.expectedRootDevice, info.key.device != expected { throw POSIXError(.EXDEV) }
                rootDevice = info.key.device
                let name = (root as NSString).lastPathComponent
                if info.directory {
                    totals = try throttled {
                        try walk(root, name: name, parent: AT_FDCWD, info: info, depth: 0, cloud: isCloud(root))
                    }
                    if openedRoot {
                        if !options.shallowDirectFilesOnly {
                            let directLinks = pending.links.count
                            try await traverseChildren(total: &totals)
                            if options.minSeparateNodeBytes > 0 {
                                parents[root] = RowParent(directLinks: directLinks, info: info, depth: 0)
                            }
                        }
                        if (!options.shallowDirectFilesOnly && nodes.isEmpty) || rootRemainder.count > 0 {
                            emitBucket(root, name: (nodes.isEmpty && !options.shallowDirectFilesOnly) ? name : name + " · other",
                                       info: info, totals: rootRemainder, singles: 0, links: 0)
                        }
                    }
                } else {
                    totals = record(info, path: root, name: name, cloud: isCloud(root), separate: true, root: true)
                }
            }
        }
        try Task.checkCancellation()
        let saved = try reconcileHardLinks()
        totals.allocated = nodes.reduce(0) { $0 + $1.allocatedBytes }
        var result = ScanSummary(
            startedAt: start, completedAt: Date(), rootPath: root, nodes: nodes,
            trackedLargeMutableFiles: largest, permissionLimited: limited,
            totalAllocatedBytes: totals.allocated, totalLogicalBytes: totals.logical,
            hardLinkSavedBytes: saved, datalessFileCount: totals.placeholders,
            datalessLogicalBytes: totals.cloudBytes, totalFilesVisited: totals.count
        )
        if options.retainInodes {
            let totalLinks = buckets.values.reduce(0) { $0 + $1.links.count }
            if totalLinks > Self.maxRetainedHardLinks {
                // Keep exact cross-worker totals above, but drop tiny <1 MB hard-link
                // records from long-lived ownership metadata so massive pnpm/Nix stores
                // don't pin hundreds of megabytes of RAM permanently.
                var pruned: [String: InodeBucket] = [:]
                var keptLinks = 0
                for (key, bucket) in buckets {
                    let bigLinks = bucket.links.filter { $0.bytes >= 1_048_576 }
                    if !bigLinks.isEmpty && keptLinks + bigLinks.count <= Self.maxRetainedHardLinks {
                        pruned[key] = InodeBucket(singles: bucket.singles, links: bigLinks)
                        keptLinks += bigLinks.count
                    } else if !bucket.singles.isEmpty {
                        pruned[key] = InodeBucket(singles: bucket.singles, links: [])
                    }
                }
                buckets = pruned
            }
            result.ownership = ScanOwnership(device: rootDevice, buckets: buckets, trackedIDs: trackedIDs)
        }
        return result
    }

    static func validate(_ path: String, expected: Int32) throws {
        var prefix = ""
        var enteredVolume = false
        for part in path.split(separator: "/") {
            prefix += "/" + part
            var st = stat()
            guard try retryInterrupted({ lstat(prefix, &st) }) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard st.st_mode & S_IFMT != S_IFLNK else { throw POSIXError(.ELOOP) }
            if enteredVolume && st.st_dev != expected { throw POSIXError(.EXDEV) }
            if st.st_dev == expected { enteredVolume = true }
        }
    }

    func traverseChildren(total: inout Totals) async throws {
        guard !jobs.isEmpty else { return }
        var limits = rlimit()
        let openFiles = getrlimit(RLIMIT_NOFILE, &limits) == 0 ? limits.rlim_cur : 256
        let workers = FastFileScanner.workerCount(processors: ProcessInfo.processInfo.activeProcessorCount,
                                                  openFiles: openFiles)
        let pool = (0..<workers).map { _ in ScanWorker(options: options, device: rootDevice, progress: progress) }
        let root = DirectoryJoin(jobs)
        jobs = []
        var ready = [root]
        var queuedJobs = root.jobs.count
        var running: [Int: DirectoryJoin] = [:]
        var idle = Array(pool.indices)
        try await withThrowingTaskGroup(of: Subtree.self) { group in
            while !ready.isEmpty || !running.isEmpty {
                try Task.checkCancellation()
                while let slot = idle.last, let batch = ready.last {
                    guard let queued = batch.jobs.popLast() else {
                        ready.removeLast()
                        continue
                    }
                    idle.removeLast()
                    running[slot] = batch
                    queuedJobs -= 1
                    // A single batch can already contain thousands of children.
                    // Keep the top levels shareable even when other roots are wide.
                    let depth = queued.job.depth
                    let split = depth < 7 && ready.count < 4 * workers
                        && (depth <= 2 || queued.job.startsPartition || queuedJobs < 8 * workers)
                    let keepSingles = options.retainInodes && (queued.job.startsPartition || batch.budget.enabled)
                    group.addTask(priority: .utility) {
                        try await pool[slot].scan(queued, slot: slot, split: split, keepSingles: keepSingles)
                    }
                }
                guard let part = try await group.next() else { break }
                guard let parent = running.removeValue(forKey: part.slot) else {
                    preconditionFailure("Completed directory without an active parent")
                }
                idle.append(part.slot)
                total.add(part.totals)
                if !part.parents.isEmpty { parents.merge(part.parents) { _, new in new } }
                nodes += part.nodes
                limited += part.limited
                mergeTracked(part)
                let budget = part.job.startsPartition ? InodeBudget() : parent.budget
                budget.consume(part.singleCount, buckets: &buckets)
                for (path, inodes) in part.buckets {
                    saveInodes(inodes, path: path, budget: budget)
                }
                if !part.jobs.isEmpty {
                    let join = DirectoryJoin(part.jobs, directory: part.job, parent: parent, budget: budget)
                    join.hasRows = !part.nodes.isEmpty
                    join.remainder = join.hasRows ? part.unclaimed : part.totals
                    join.inodes = part.remainder
                    join.directLinks = part.remainder.links.count
                    ready.append(join)
                    queuedJobs += part.jobs.count
                } else {
                    finish(parent, hasRows: !part.nodes.isEmpty, remainder: part.totals, inodes: part.remainder)
                }
            }
        }
        rootRemainder.add(root.remainder)
        if root.budget.enabled { pending.singles += root.inodes.singles }
        pending.links += root.inodes.links
    }

    private func saveInodes(_ inodes: InodeBucket, path: String, budget: InodeBudget) {
        if budget.enabled && !inodes.singles.isEmpty {
            budget.keys.append(path)
            buckets[path] = inodes
        } else if !inodes.links.isEmpty {
            buckets[path] = InodeBucket(links: inodes.links)
        }
    }

    private func finish(_ join: DirectoryJoin, hasRows: Bool, remainder: Totals, inodes: InodeBucket) {
        if hasRows {
            join.hasRows = true
        } else {
            join.remainder.add(remainder)
            if join.budget.enabled { join.inodes.singles += inodes.singles }
            join.inodes.links += inodes.links
        }
        join.outstanding -= 1
        guard join.outstanding == 0, let job = join.directory, let parent = join.parent else { return }
        if join.hasRows && options.minSeparateNodeBytes > 0 {
            parents[job.path] = RowParent(directLinks: join.directLinks, info: job.info, depth: job.depth)
        }
        let emit = shouldEmit(job.path, depth: job.depth, hasRows: join.hasRows, remainder: join.remainder)
        if emit {
            let name = join.hasRows ? job.name + " · other" : job.name
            nodes.append(node(job.path, name, job.info, join.remainder))
            if join.budget.enabled { join.inodes.singles.sort() }
            saveInodes(join.inodes, path: job.path, budget: join.budget)
        }
        finish(parent, hasRows: join.hasRows || emit, remainder: join.remainder, inodes: join.inodes)
    }

    private func reconcileHardLinks() throws -> Int64 {
        // Visit direct files before child rows, as in a serial walk. Defer
        // only the links rolled up from smaller child folders, which must not
        // take ownership away from a separately displayed sibling.
        var direct: [(Int, Range<Int>)] = []
        var rolledUp: [(Int, Range<Int>)] = []
        let linkedRows = nodes.indices.filter { buckets[nodes[$0].path]?.links.isEmpty == false }
        for i in linkedRows.sorted(by: { nodes[$0].path < nodes[$1].path }) {
            let path = nodes[i].path
            guard let count = buckets[path]?.links.count else { continue }
            let split = min(count, parents[path]?.directLinks ?? count)
            if split > 0 { direct.append((i, 0..<split)) }
            if split < count { rolledUp.append((i, split..<count)) }
        }
        var owners = Set<UInt64>()
        var dropped = Set<String>()
        var saved: Int64 = 0
        for (i, range) in direct + rolledUp {
            let row = nodes[i]
            guard var bucket = buckets[row.path], !bucket.links.isEmpty else { continue }
            var debit: Int64 = 0
            for j in range {
                let link = bucket.links[j]
                guard link.charged else { saved += link.bytes; continue }
                if !owners.insert(link.inode).inserted {
                    debit += link.bytes
                    saved += link.bytes
                    bucket.links[j] = .init(inode: link.inode, bytes: link.bytes, charged: false)
                }
            }
            if debit > 0 {
                buckets[row.path] = bucket
                let bytes = row.allocatedBytes - debit
                nodes[i] = row.resized(bytes, row.logicalBytes)
                if bytes < options.minSeparateNodeBytes, parents[row.path] == nil,
                   let parent = parents[(row.path as NSString).deletingLastPathComponent],
                   !row.isDirectory || !retainedBoundary(row.path, depth: parent.depth + 1) {
                    dropped.insert(row.path)
                }
            }
        }
        try Task.checkCancellation()
        if !dropped.isEmpty { regroup(dropped) }
        return saved
    }

    // A cross-job debit can push a file or a whole folder below the row
    // threshold. Fold those rows back into their parents using the metadata
    // from the walk, including directories that had no remainder of their own.
    private func regroup(_ dropped: Set<String>) {
        var hasRows = Set<String>()
        var remainders: [String: Totals] = [:]
        func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        func rollUp(_ path: String, _ totals: Totals) {
            let key = parent(path)
            remainders[key, default: Totals()].add(totals)
            if let bucket = buckets.removeValue(forKey: path) {
                buckets[key, default: InodeBucket()].singles += bucket.singles
                buckets[key, default: InodeBucket()].links += bucket.links
            }
        }

        var result: [ScannedNode] = []
        for row in nodes {
            if parents[row.path] == nil && !dropped.contains(row.path) {
                result.append(row)
                hasRows.insert(parent(row.path))
                continue
            }
            let totals = Totals(allocated: row.allocatedBytes, logical: row.logicalBytes, count: row.fileCount,
                                placeholders: row.datalessPlaceholderCount, cloudBytes: row.datalessLogicalBytes,
                                flags: row.flags)
            if dropped.contains(row.path) { rollUp(row.path, totals) }
            else { remainders[row.path, default: Totals()].add(totals) }
        }
        // A path sorts after its own prefix, so children finish first.
        for (path, folder) in parents.sorted(by: { $0.key > $1.key }) {
            let nested = hasRows.contains(path)
            if nested { hasRows.insert(parent(path)) }
            guard let totals = remainders[path] else { continue }
            if shouldEmit(path, depth: folder.depth, hasRows: nested, remainder: totals) {
                let name = (path as NSString).lastPathComponent + (nested ? " · other" : "")
                result.append(node(path, name, folder.info, totals))
                buckets[path]?.singles.sort()
                hasRows.insert(parent(path))
            } else {
                rollUp(path, totals)
            }
        }
        nodes = result
    }

    private func mergeTracked(_ part: Subtree) {
        let limit = max(0, options.maxTrackedLargeFiles)
        guard limit > 0, let first = part.largest.first,
              largest.count < limit || first.allocatedBytes > largest[limit - 1].allocatedBytes else { return }
        largest = Array((largest + part.largest).sorted { $0.allocatedBytes > $1.allocatedBytes }.prefix(limit))
        if options.retainInodes {
            trackedIDs.merge(part.trackedIDs) { _, last in last }
            let keys = Set(largest.map(\.path))
            trackedIDs = trackedIDs.filter { keys.contains($0.key) }
        }
    }

    private func retainedBoundary(_ path: String, depth: Int) -> Bool {
        options.retainInodes && isPartitionBoundary(path, depth: depth)
    }

    private func shouldEmit(_ path: String, depth: Int, hasRows: Bool, remainder: Totals) -> Bool {
        if hasRows { return remainder.count > 0 }
        if depth == 0 { return true }
        guard depth <= options.maxDetailDepth else { return false }
        return (retainedBoundary(path, depth: depth) && remainder.count > 0)
            || remainder.allocated >= options.minSeparateNodeBytes
    }

    // Descendant buckets consume their own suffix before the parent is emitted.
    func emitBucket(_ path: String, name: String, info: Metadata, totals: Totals, singles: Int, links: Int) {
        nodes.append(node(path, name, info, totals))
        let singleStart = retainSingles ? min(max(0, singles), pending.singles.count) : pending.singles.count
        let linkStart = min(max(0, links), pending.links.count)
        guard pending.singles.count > singleStart || pending.links.count > linkStart else { return }
        let singleSlice = pending.singles.count > singleStart ? pending.singles[singleStart...].sorted() : []
        let linkSlice = pending.links.count > linkStart ? Array(pending.links[linkStart...]) : []
        buckets[path] = InodeBucket(singles: singleSlice, links: linkSlice)
        if pending.singles.count > singleStart { pending.singles.removeSubrange(singleStart...) }
        if pending.links.count > linkStart { pending.links.removeSubrange(linkStart...) }
    }

    func excluded(_ path: String) -> Bool {
        let path = path.lowercased()
        return exclusions.contains { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") }
    }

    func isCloud(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == "CloudStorage" || $0 == "Mobile Documents" }
    }

    func isOpaquePackage(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix("models--") { return true }
        return lower.hasSuffix(".app") || lower.hasSuffix(".photoslibrary") || lower.hasSuffix(".pvm")
            || lower.hasSuffix(".bzpkg") || lower.hasSuffix(".vmwarevm") || lower.hasSuffix(".fcpbundle")
            || lower.hasSuffix(".musiclibrary") || lower.hasSuffix(".tvlibrary")
    }

    func denied(_ path: String, _ error: Int32) {
        guard error == EACCES || error == EPERM else { return }
        limited.append(PermissionLimitedEntry(
            path: path, errnoCode: error, isLikelyFDAFixable: FastFileScanner.isLikelyFDAFixable(path)
        ))
    }

    func node(_ path: String, _ name: String, _ info: Metadata, _ totals: Totals) -> ScannedNode {
        ScannedNode(
            path: path, displayName: name, allocatedBytes: totals.allocated, logicalBytes: totals.logical,
            fileCount: totals.count, isDirectory: info.directory, modifiedAt: info.modified,
            flags: totals.flags, volumeName: options.volumeName,
            datalessPlaceholderCount: totals.placeholders, datalessLogicalBytes: totals.cloudBytes
        )
    }

    func record(_ info: Metadata, path: String, name: String, cloud: Bool, separate: Bool, root: Bool = false, cleanupFolder: Bool = false) -> Totals {
        var totals = Totals(allocated: info.allocated, logical: info.logical, count: 1)
        if info.flags & UInt32(SF_DATALESS) != 0 || (cloud && info.allocated == 0 && info.logical > 0) {
            totals.placeholders = 1
            totals.cloudBytes = info.logical
            totals.flags.insert(.datalessCloud)
        }
        if info.allocated > 0 && info.logical - info.allocated > 50_000_000 { totals.flags.insert(.sparse) }
        if info.links > 1 {
            totals.flags.insert(.hardLinked)
            let charged = seen.insert(info.key).inserted
            pending.links.append(.init(inode: info.key.id, bytes: info.allocated, charged: charged))
            if !charged { totals.allocated = 0 }
        } else if retainSingles {
            singleInodesTracked += 1
            if singleInodesTracked > Self.maxRetainedSingleInodes {
                retainSingles = false
                pending.singles.removeAll(keepingCapacity: false)
                for key in buckets.keys { buckets[key]?.singles.removeAll(keepingCapacity: false) }
            } else {
                pending.singles.append(info.key.id)
            }
        }
        visited += 1
        allocated += totals.allocated
        if visited.isMultiple(of: 4096) {
            progress?(4096, allocated)
            allocated = 0
        }
        var emit = separate && (totals.allocated >= options.minSeparateNodeBytes || root)
        // Keep the normal threshold everywhere else. Reuse metadata already in the walk,
        // cap extra rows per worker, and charge each file to only one bucket.
        if !emit, separate, cleanupFolder, extraCleanupRows < 512, info.links == 1,
           totals.allocated > 0, !totals.flags.contains(.datalessCloud),
           let location = CleanupCategory.location(path), CleanupCategory.accepts(location) {
            emit = true
            extraCleanupRows += 1
        }
        let limit = options.maxTrackedLargeFiles
        let mutable = info.flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0
        let track = limit > 0 && mutable && totals.allocated > 0 && info.links <= 1 && !totals.flags.contains(.datalessCloud)
            && (largest.count < limit || totals.allocated > (largest.last?.allocatedBytes ?? 0))
        if emit || track {
            let item = node(path, name, info, totals)
            if emit {
                emitBucket(path, name: name, info: info, totals: totals,
                           singles: pending.singles.count - (retainSingles && info.links <= 1 ? 1 : 0),
                           links: pending.links.count - (info.links > 1 ? 1 : 0))
            }
            if track {
                let index = largest.firstIndex { $0.allocatedBytes < item.allocatedBytes } ?? largest.endIndex
                largest.insert(item, at: index)
                if options.retainInodes { trackedIDs[path] = info.key.id }
                if largest.count > limit { trackedIDs[largest.removeLast().path] = nil }
            }
        }
        return totals
    }

    func walk(_ path: String, name: String, parent: Int32, info: Metadata, depth: Int, cloud: Bool) throws -> Totals {
        try Task.checkCancellation()
        guard info.flags & UInt32(SF_DATALESS) == 0 else { return Totals(flags: .datalessCloud) }
        let noFollow = depth == 0 && options.expectedRootDevice != nil ? O_NOFOLLOW_ANY : O_NOFOLLOW
        let fd = try retryInterrupted {
            openat(parent, depth == 0 ? (options.filesystemRoot ?? path) : name,
                   O_RDONLY | O_DIRECTORY | noFollow | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let code = errno
            if depth == 0 && (code == EACCES || code == EPERM) {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EACCES)
            }
            denied(path, code)
            if code == EACCES || code == EPERM { return Totals(flags: .permissionLimited) }
            if code == ENOENT || code == ENOTDIR || code == ELOOP { return Totals() }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        var handedOff = false
        defer { if !handedOff { close(fd) } }
        var st = stat()
        guard try retryInterrupted({ fstat(fd, &st) }) == 0, st.st_dev == rootDevice, st.st_ino == info.key.id else { return Totals() }

        let prefix = path == "/" ? "/" : path + "/"
        let opaque = depth > 0 && isOpaquePackage(name)
        let detail = !opaque && depth < options.maxDetailDepth
        let cleanupFolder = (name == "Downloads" || name == "downloads" || name == "Build")
            && CleanupCategory.location(path) != nil
        let childDepth = opaque ? options.maxDetailDepth + 1 : depth + 1
        let firstNode = nodes.count
        let singles = pending.singles.count, links = pending.links.count
        var total = Totals()
        var remainder = Totals()
        var directories: [(String, Metadata)] = []
        let lowerPrefix = prefix.lowercased()
        let checkExclusions = exclusions.contains { $0.hasPrefix(lowerPrefix) }
        func consume(_ name: String, _ error: Int32, _ bulk: Metadata?) throws {
            entries += 1
            if entries.isMultiple(of: 2048) {
                try Task.checkCancellation()
                switch ProcessInfo.processInfo.thermalState {
                case .serious, .critical: usleep(10_000)
                default: break
                }
            }
            let child = prefix + name
            if checkExclusions && excluded(child) { return }
            if error != 0 {
                denied(child, error)
                return
            }
            do {
                guard let entry = try bulk ?? Metadata.read(name, parent: fd), entry.key.device == rootDevice else { return }
                if entry.directory {
                    directories.append((name, entry))
                } else {
                    let before = nodes.count
                    let file = record(entry, path: child, name: name, cloud: cloud, separate: detail, cleanupFolder: cleanupFolder)
                    total.add(file)
                    if nodes.count == before { remainder.add(file) }
                }
            } catch let failure as POSIXError {
                denied(child, failure.code.rawValue)
            }
        }
        do {
            try enumerate(fd, consume)
        } catch let error as POSIXError where error.code == .EACCES || error.code == .EPERM {
            denied(path, error.code.rawValue)
            total.flags.insert(.permissionLimited)
        }
        let split = depth == splitDepth && detail && !directories.isEmpty
        if (depth == 0 && ((options.parallelize && detail) || options.shallowDirectFilesOnly)) || split {
            openedRoot = depth == 0
            rootRemainder = remainder
            if !options.shallowDirectFilesOnly && !directories.isEmpty {
                let handle = DirectoryHandle(taking: fd)
                handedOff = true
                jobs = directories.map { child, metadata in
                    let job = DirectoryJob(path: prefix + child, name: child, info: metadata, depth: childDepth,
                                           cloud: cloud || child == "CloudStorage" || child == "Mobile Documents")
                    return QueuedDirectory(parent: handle, job: job)
                }
            }
            return total
        }
        let directLinks = pending.links.count - links
        // Reuse a single bulk buffer across the tree. Keep only pending directory metadata.
        for (childName, childInfo) in directories {
            let before = nodes.count
            let child = try walk(prefix + childName, name: childName, parent: fd, info: childInfo,
                                 depth: childDepth, cloud: cloud || childName == "CloudStorage" || childName == "Mobile Documents")
            total.add(child)
            if nodes.count == before { remainder.add(child) }
        }
        // The output is a partition: never emit a directory total alongside its own descendants.
        let hasRows = nodes.count != firstNode
        if hasRows && options.parallelize && options.minSeparateNodeBytes > 0 {
            parents[path] = RowParent(directLinks: directLinks, info: info, depth: depth)
        }
        if shouldEmit(path, depth: depth, hasRows: hasRows, remainder: remainder) {
            emitBucket(path, name: hasRows ? name + " · other" : name, info: info,
                       totals: hasRows ? remainder : total, singles: singles, links: links)
        }
        return total
    }

    func enumerate(_ fd: Int32, _ consume: (String, Int32, Metadata?) throws -> Void) throws {
        var first = true
        while true {
            try Task.checkCancellation()
            let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, 0)
            if count == 0 { return }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if first && (code == ENOTSUP || code == EINVAL || code == ENOSYS) {
                    return try enumerateFallback(fd, consume)
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            first = false
            var offset = 0
            for _ in 0..<count {
                guard offset + 4 <= buffer.count else { throw POSIXError(.EIO) }
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard length >= 4, length <= buffer.count - offset else { throw POSIXError(.EIO) }
                var record = BulkRecord(bytes: UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + length)]))
                if let entry = try record.decode() { try consume(entry.name, entry.error, entry.metadata) }
                offset += length
            }
        }
    }

    func enumerateFallback(_ fd: Int32, _ consume: (String, Int32, Metadata?) throws -> Void) throws {
        let copy = try retryInterrupted { dup(fd) }
        guard copy >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard let directory = fdopendir(copy) else {
            let code = errno
            close(copy)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { closedir(directory) }
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name != "." && name != ".." { try consume(name, 0, nil) }
        }
    }
}
