import Foundation
import Observation
import DiskPulseCore

@MainActor @Observable
final class CleanupSession: Identifiable {
    enum Step { case loading, choose, checking, review, confirming, working, trash, finished }
    private let store: any CleanupStore
    private let queued: Set<UUID>
    private let beforeLoad: (@MainActor () async -> Void)?
    private let didChange: ([CleanupFile]) -> Void
    private(set) var trashIssue: String?
    private(set) var trashPaths = [UUID: String]()
    private(set) var groups = [CleanupCategory: [CleanupFile]]()
    private(set) var counts = [CleanupCategory: Int]()
    private var byID = [UUID: CleanupFile]()
    private var checkingTask: Task<Void, Never>?
    private var loadingTask: Task<CleanupInventory, Never>?
    let simulated: Bool
    var category: CleanupCategory
    private(set) var step = Step.loading
    private(set) var inventory = CleanupInventory()
    private(set) var selection = Set<UUID>()
    private(set) var ready = [CleanupFile]()
    private(set) var pendingTrash = [CleanupFile]()
    private(set) var issues = [UUID: String]()
    private(set) var succeeded = [CleanupFile]()
    private(set) var operation: CleanupAction?
    private(set) var progress = 0
    private(set) var total = 0
    private(set) var stopping = false
    private var closing = false
    private var drainWaiters = [CheckedContinuation<Void, Never>]()
    private(set) var before: CleanupReading?
    private(set) var after: CleanupReading?
    private(set) var measuring = false
    var busy: Bool { step == .working || step == .checking || step == .loading }
    var selected: [CleanupFile] { inventory.files.filter { selection.contains($0.id) } }
    var summaryFiles: [CleanupFile] { selection.compactMap { byID[$0] } }
    var canDismiss: Bool { !busy || step == .loading }
    var retainedQueue: Set<UUID> {
        guard operation == nil else { return [] }
        return step == .loading ? queued : queued.intersection(selection)
    }
    var change: Int64? { after?.change(since: before) }

    var visibleCategories: [CleanupCategory] {
        CleanupCategory.allCases.filter { $0.isDiscoverable || !(groups[$0] ?? []).isEmpty }
    }

    init(store: any CleanupStore, category: CleanupCategory = .installers, queued: Set<UUID> = [],
         queuedFiles: [CleanupFile] = [],
         didChange: @escaping ([CleanupFile]) -> Void = { _ in },
         beforeLoad: (@MainActor () async -> Void)? = nil) {
        self.beforeLoad = beforeLoad
        self.didChange = didChange
        self.store = store
        self.queued = queued
        self.category = category
        simulated = store is CleanupDemo
        if simulated {
            var base = CleanupDemo.sample
            let knownPaths = Set(base.files.map(\.path))
            let extra = queuedFiles
                .filter { queued.contains($0.id) && !knownPaths.contains($0.path) }
                .sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
            base.files = extra + base.files
            inventory = base
            filterExcluded()
            selectQueuedFiles()
            step = .choose
        }
    }

    static func demoConfirmation() -> CleanupSession {
        let session = CleanupSession(store: CleanupDemo())
        session.ready = Array(session.inventory.files.prefix(3))
        session.selection = Set(session.ready.map(\.id))
        session.step = .confirming
        return session
    }

    func load() async {
        guard !closing, step == .loading, loadingTask == nil else { return }
        if let beforeLoad { await beforeLoad() }
        guard !closing else { return }
        let task = Task { [store] in await store.discover() }
        loadingTask = task
        defer { loadingTask = nil; drain() }
        let result = await task.value
        guard !closing, !task.isCancelled else { return }
        inventory = result
        filterExcluded()
        selectQueuedFiles()
        step = .choose
    }

    private func selectQueuedFiles() {
        defer { indexFiles() }
        guard !queued.isEmpty else { return }
        selection = queued.intersection(inventory.files.map(\.id))
        if selection.count != queued.count {
            inventory.notices.append("Some queued files changed or are unavailable. They were left unselected.")
        }
        inventory.files = selected + inventory.files.filter { !selection.contains($0.id) }
    }

    private func indexFiles() {
        groups = Dictionary(grouping: inventory.files, by: \.category)
        byID = Dictionary(uniqueKeysWithValues: inventory.files.map { ($0.id, $0) })
        counts = Dictionary(grouping: summaryFiles, by: \.category).mapValues(\.count)
        if !visibleCategories.contains(category) {
            category = visibleCategories.first ?? .installers
        }
    }

    private func filterExcluded() {
        inventory.files.removeAll { store.exclusions.contains($0.path) }
        selection.formIntersection(inventory.files.map(\.id))
    }

    func updateExclusions(_ paths: [String]) {
        store.exclusions.update(paths)
        if step == .working { stop(); return }
        if step == .finished || step == .loading { return }
        stop()
        ready.removeAll()
        if pendingTrash.isEmpty {
            filterExcluded()
            indexFiles()
            let notice = "Exclusions changed. Review your selection again."
            if !inventory.notices.contains(notice) { inventory.notices.append(notice) }
            if step != .checking { step = .choose }
        } else if step != .checking {
            step = .finished
        }
    }

    func toggle(_ id: UUID) {
        guard step == .choose, let file = byID[id] else { return }
        let added = selection.insert(id).inserted
        if !added { selection.remove(id) }
        counts[file.category, default: 0] += added ? 1 : -1
    }

    func clear() {
        guard step == .choose else { return }
        selection.removeAll()
        counts.removeAll()
    }

    func review() async {
        guard !closing, !selection.isEmpty,
              step == .choose || (step == .review && trashIssue != nil) else { return }
        issues.removeAll()
        await check(selected, fromTrash: false)
    }

    func recheckTrash() async {
        guard !closing, step == .finished || step == .trash, !pendingTrash.isEmpty, !measuring else { return }
        await check(pendingTrash, fromTrash: true)
    }

    private func check(_ files: [CleanupFile], fromTrash: Bool) async {
        step = .checking
        ready.removeAll()
        progress = 0
        total = files.count
        stopping = false
        defer { checkingTask = nil; drain() }
        let task = Task { await runChecks(files, fromTrash: fromTrash) }
        checkingTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func runChecks(_ files: [CleanupFile], fromTrash: Bool) async {
        await store.invalidateReview()
        if !fromTrash { trashIssue = await store.trashIssue() }
        var checkedIssues = issues
        // Bound simultaneous process walks. Reassemble the original review order below.
        await withTaskGroup(of: (UUID, String?).self) { group in
            var remaining = files.makeIterator()
            for _ in 0..<min(files.count, 4) {
                guard !Task.isCancelled, let file = remaining.next() else { break }
                group.addTask { [store] in (file.id, await store.check(file.id)) }
            }
            for await (id, message) in group {
                if stopping || Task.isCancelled { group.cancelAll(); break }
                checkedIssues[id] = message
                progress += 1
                if let file = remaining.next() {
                    group.addTask { [store] in (file.id, await store.check(file.id)) }
                }
            }
        }
        if stopping || Task.isCancelled {
            await store.invalidateReview()
            ready.removeAll()
            step = fromTrash ? .finished : .choose
            return
        }
        issues = checkedIssues
        ready = files.filter { checkedIssues[$0.id] == nil }
        step = fromTrash ? (ready.isEmpty ? .finished : .trash) : .review
    }

    func back() {
        switch step {
        case .review: step = .choose
        case .confirming: step = pendingTrash.isEmpty ? .review : .trash
        default: break
        }
    }

    func confirmDeletion() {
        guard (step == .review || step == .trash), !ready.isEmpty else { return }
        step = .confirming
    }

    func stop() {
        if step == .working || step == .checking { stopping = true }
        checkingTask?.cancel()
    }

    func beginShutdown() {
        closing = true
        loadingTask?.cancel()
        stop()
    }

    func waitForCompletion() async {
        guard step == .working || checkingTask != nil || loadingTask != nil else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    private func drain() {
        for waiter in drainWaiters { waiter.resume() }
        drainWaiters.removeAll()
    }

    func execute(_ action: CleanupAction) async {
        guard !closing, !ready.isEmpty else { return }
        switch (step, action) {
        case (.review, .trash) where trashIssue == nil: break
        case (.trash, .restore): break
        case (.confirming, .delete) where operation == nil: break
        case (.confirming, .deleteFromTrash) where !pendingTrash.isEmpty: break
        default: return
        }
        // Consume consent before suspending. A second click cannot enter this batch.
        step = .working
        defer { drain() }
        operation = action
        let batch = ready
        succeeded.removeAll()
        progress = 0
        total = batch.count
        stopping = false
        var recovery = [CleanupFile]()
        if action.permanent { after = nil; before = await store.reading() }
        for file in batch {
            if stopping || Task.isCancelled { issues[file.id] = "Not attempted"; continue }
            if let error = await store.perform(action, id: file.id) {
                issues[file.id] = error
                if await store.requiresRecovery(file.id) { recovery.append(file) }
            } else {
                succeeded.append(file)
                if action == .trash { trashPaths[file.id] = await store.trashPath(file.id) }
            }
            progress += 1
        }
        if action == .trash {
            pendingTrash = succeeded
        } else if action.fromTrash {
            let completed = Set((succeeded + recovery).map(\.id))
            pendingTrash.removeAll { completed.contains($0.id) }
            for id in completed { trashPaths[id] = nil }
        }
        if !closing && action.permanent && progress > 0 { after = await store.reading() }
        if !closing && (!succeeded.isEmpty || !recovery.isEmpty) { didChange(succeeded + recovery) }
        ready = action == .trash && !stopping ? succeeded : []
        step = ready.isEmpty ? .finished : .trash
    }

    func retryReading() async {
        guard step == .finished, operation?.permanent == true, before != nil, !measuring else { return }
        measuring = true
        after = await store.reading()
        measuring = false
    }
}

/// No live executor is constructed in demo or screenshot mode.
actor CleanupDemo: CleanupStore {
    nonisolated let exclusions = CleanupExclusions()
    private static func daysAgo(_ days: TimeInterval) -> Date { .now.addingTimeInterval(-days * 86_400) }
    static let sample = CleanupInventory(files: [
        .init(category: .installers, path: "~/Downloads/Studio-4.1.dmg", bytes: 6_800_000_000, modified: daysAgo(185)),
        .init(category: .installers, path: "~/Downloads/Editor-2.0.dmg", bytes: 4_200_000_000, modified: daysAgo(146)),
        .init(category: .installers, path: "~/Downloads/AudioTools-3.2.pkg", bytes: 1_900_000_000, modified: daysAgo(90)),
        .init(category: .packages, path: "~/Library/Caches/Homebrew/downloads/demo--llvm.bottle.tar.gz", bytes: 2_100_000_000, modified: daysAgo(120)),
        .init(category: .logs, path: "~/Library/Developer/Xcode/DerivedData/Studio-demo/Logs/Build/demo.xcactivitylog", bytes: 800_000_000, modified: daysAgo(60))
    ])
    private var free: Int64 = 320_000_000_000
    private var extraQueued = [String: CleanupFile]()
    func queue(_ item: ClassifiedItem) -> CleanupFile? {
        guard let pick = CleanupCategory.candidate(item), !exclusions.contains(pick.path) else { return nil }
        if let existing = Self.sample.files.first(where: { $0.path == pick.path }) {
            return existing
        }
        let file = CleanupFile(category: pick.category, path: pick.path, bytes: item.allocatedBytes,
                               modified: item.modifiedAt ?? .now,
                               isDirectory: item.isDirectory == true,
                               caution: CleanupCategory.caution(item))
        extraQueued[pick.path] = file
        return file
    }
    func unqueue(_ id: UUID) {
        if let key = extraQueued.first(where: { $0.value.id == id })?.key { extraQueued[key] = nil }
    }
    func discover() -> CleanupInventory {
        var result = Self.sample
        let known = Set(result.files.map(\.path))
        result.files = extraQueued.values.filter { !known.contains($0.path) } + result.files
        return result
    }
    func check(_ id: UUID) -> String? { nil }
    func perform(_ action: CleanupAction, id: UUID) -> String? {
        if action.permanent,
           let file = (Self.sample.files + Array(extraQueued.values)).first(where: { $0.id == id }) {
            free += file.bytes * 4 / 5
        }
        return nil
    }
    func reading() async -> CleanupReading? {
        CleanupReading(container: "demo", capacity: 1_000_000_000_000, free: free)
    }
}
