import CoreServices
import Foundation

public enum BurstCoalescer {
    /// Prefer the most specific qualifying ancestor. Unrelated changes stay separate.
    public static func coalesce(
        _ paths: [String],
        threshold: Int = 40,
        maxDepth: Int = 4,
        watchedRoots: [String] = [],
        preserveProtectedBoundaryDescendants: Bool = false
    ) -> [String] {
        var remaining = Set(paths.filter { !$0.isEmpty }.map(trim))
        let roots = Set(watchedRoots.map(trim))
        var collapsed = Set<String>()
        if maxDepth > 0 && remaining.count > threshold {
            // Walk upward from each leaf, stopping at its own watch boundary.
            // Process deepest groups first so separate bursts stay independent.
            var groups: [String: [String]] = [:]
            for path in remaining {
                let boundary = roots.filter { $0 == "/" || path.under($0) }.max { $0.count < $1.count }
                guard roots.isEmpty || boundary != nil else { continue }
                var ancestor = path[...]
                for _ in 0..<maxDepth {
                    guard String(ancestor) != boundary, let slash = ancestor.lastIndex(of: "/"),
                          slash != ancestor.startIndex else { break }
                    ancestor = ancestor[..<slash]
                    let candidate = String(ancestor)
                    if isProtectedBoundary(candidate) { break }
                    groups[candidate, default: []].append(path)
                }
            }
            for parent in groups.keys.sorted(by: { $0.utf8.count > $1.utf8.count }) {
                guard let candidates = groups[parent], candidates.count > threshold else { continue }
                let children = candidates.filter(remaining.contains)
                if children.count > threshold {
                    remaining.subtract(children)
                    collapsed.insert(parent)
                }
            }
        }
        // An explicit ancestor event covers every descendant, EXCEPT protected
        // mega-parent boundaries (~, ~/Library, /System/Volumes/Data, etc.) when
        // preserveProtectedBoundaryDescendants is set, because DiskPulse scans
        // those boundaries shallowly (direct files only) and does not recurse into children.
        var result: [String] = []
        var covered = Set<String>()
        for path in remaining.union(collapsed).sorted() {
            var ancestor = path[...]
            var redundant = covered.contains("/") && !preserveProtectedBoundaryDescendants
            while !redundant, let separator = ancestor.lastIndex(of: "/") {
                ancestor = ancestor[..<separator]
                let candidate = String(ancestor)
                if covered.contains(candidate) && !(preserveProtectedBoundaryDescendants && isProtectedBoundary(candidate)) {
                    redundant = true
                }
            }
            if !redundant {
                result.append(path)
                covered.insert(path)
            }
        }
        return result
    }

    fileprivate static func trim(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Never collapse scattered incremental events into whole-volume, home-root,
    /// or top-level user directories (e.g. `/Users/<name>`, `~/Library`, `~/projects`).
    public static func isProtectedBoundary(_ path: String) -> Bool {
        let dataPrefix = "/System/Volumes/Data"
        let normalized: String
        if path == dataPrefix { return true }
        else if path.hasPrefix(dataPrefix + "/") { normalized = String(path.dropFirst(dataPrefix.count)) }
        else { normalized = path }
        let parts = normalized.split(separator: "/")
        // Root, top-level dirs (/Users, /Library, /Applications, /private, /nix, /opt),
        // /private/var, /nix/store, /Library/Application Support, /Library/Caches,
        // /Users/<user>, /Users/<user>/<topFolder>, and /Users/<user>/Library/<containerDir>.
        if parts.count <= 1 { return true }
        if parts[0] == "Users" {
            if parts.count <= 3 { return true }
            if parts.count == 4 && parts[2] == "Library" { return true }
        }
        if parts[0] == "Library" && parts.count <= 2 { return true }
        if parts[0] == "private" && parts.count <= 3 && (parts.count <= 2 || parts[1] == "var") { return true }
        if parts[0] == "nix" && parts.count <= 2 { return true }
        return false
    }
}

// The stream retains only this context. It never owns the watcher or its stream.
// All mutable state, including the debounce work item, is confined to the stream queue.
private final class EventSink: @unchecked Sendable {
    let queue: DispatchQueue
    let roots: [String]
    let debounceSeconds: TimeInterval
    let handler: @Sendable (FileSystemBatchEvent) -> Void
    var pending: DispatchWorkItem?
    var paths = Set<String>()
    var rawCount = 0
    var lastID: UInt64
    var rescan = false
    var active = true

    init(queue: DispatchQueue, roots: [String], since: UInt64?, debounceSeconds: TimeInterval, handler: @escaping @Sendable (FileSystemBatchEvent) -> Void) {
        self.queue = queue
        self.roots = roots
        self.debounceSeconds = debounceSeconds
        self.handler = handler
        self.lastID = since ?? 0
    }

    func receive(
        _ count: Int, _ rawPaths: UnsafeMutableRawPointer, _ flags: UnsafePointer<UInt32>, _ ids: UnsafePointer<UInt64>
    ) {
        guard active else { return }
        let strings = Unmanaged<CFArray>.fromOpaque(rawPaths).takeUnretainedValue() as NSArray
        // MustScanSubDirs is a per-path flag; adding that path to `paths` already
        // triggers a recursive subtree scan without escalating to the whole SSD.
        let lost = UInt32(kFSEventStreamEventFlagUserDropped |
                          kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged |
                          kFSEventStreamEventFlagEventIdsWrapped)
        for index in 0..<count {
            if flags[index] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { continue }
            rawCount += 1
            if ids[index] != 0 { lastID = ids[index] }
            if flags[index] & lost != 0 { rescan = true }
            if index < strings.count, let path = strings[index] as? String {
                paths.insert(BurstCoalescer.trim(path))
            }
        }
        guard rawCount > 0 else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pending = work
        queue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }

    func flush() {
        guard active, rawCount > 0 else { return }
        let batch = FileSystemBatchEvent(
            affectedRoots: BurstCoalescer.coalesce(Array(paths), watchedRoots: roots, preserveProtectedBoundaryDescendants: true),
            requiresFullRescan: rescan, lastEventId: lastID, rawEventCount: rawCount
        )
        pending = nil
        paths.removeAll()
        rawCount = 0
        rescan = false
        handler(batch)
    }
}

public final class FSEventsWatcher: FileWatching, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.diskpulse.fsevents", qos: .utility)
    private let key = DispatchSpecificKey<Bool>()
    private let debounceSeconds: TimeInterval
    private let streamLatency: TimeInterval
    private var stream: FSEventStreamRef?
    private var sink: EventSink?

    public convenience init(debounceSeconds: TimeInterval = 2.0) {
        self.init(debounceSeconds: debounceSeconds, streamLatency: 3.0)
    }

    public init(debounceSeconds: TimeInterval, streamLatency: TimeInterval) {
        self.debounceSeconds = max(0.05, debounceSeconds)
        self.streamLatency = max(0.05, streamLatency)
        queue.setSpecific(key: key, value: true)
    }
    deinit { stop() }

    // A client may stop or restart monitoring synchronously from its batch callback.
    private func synchronized(_ body: () throws -> Void) rethrows {
        if DispatchQueue.getSpecific(key: key) == true { try body() }
        else { try queue.sync(execute: body) }
    }

    public func start(
        paths: [String], sinceEventId: UInt64? = nil, onBatch: @escaping @Sendable (FileSystemBatchEvent) -> Void
    ) throws {
        try synchronized {
            guard !paths.isEmpty, paths.allSatisfy({ $0.hasPrefix("/") }) else { throw POSIXError(.EINVAL) }
            stopOnQueue()
            let target = EventSink(queue: queue, roots: paths, since: sinceEventId, debounceSeconds: debounceSeconds, handler: onBatch)
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(target).toOpaque(),
                retain: { info in
                    guard let info else { return nil }
                    return UnsafeRawPointer(Unmanaged<EventSink>.fromOpaque(info).retain().toOpaque())
                },
                release: { info in
                    if let info { Unmanaged<EventSink>.fromOpaque(info).release() }
                }, copyDescription: nil
            )
            let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
            guard let created = FSEventStreamCreate(nil, { _, info, count, paths, flags, ids in
                guard let info else { return }
                Unmanaged<EventSink>.fromOpaque(info).takeUnretainedValue().receive(count, paths, flags, ids)
            }, &context, paths as CFArray, sinceEventId ?? UInt64(kFSEventStreamEventIdSinceNow), streamLatency, flags)
            else { throw POSIXError(.EIO) }
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                throw POSIXError(.EIO)
            }
            sink = target
            stream = created
        }
    }

    public func stop() { synchronized { stopOnQueue() } }

    private func stopOnQueue() {
        sink?.active = false
        sink?.pending?.cancel()
        sink = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }
}
