import Foundation
import Observation
import DiskPulseCore

@MainActor @Observable
final class CleanupSession: Identifiable {
    enum Step { case loading, choose, checking, review, confirming, working, trash, finished }
    private let store: any CleanupStore
    private let queued: Set<UUID>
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
    var change: Int64? { after?.change(since: before) }

    init(store: any CleanupStore, category: CleanupCategory = .installers, queued: Set<UUID> = []) {
        self.store = store
        self.queued = queued
        self.category = category
        simulated = store is CleanupDemo
        if simulated {
            inventory = CleanupDemo.sample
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
        guard step == .loading else { return }
        inventory = await store.discover()
        filterExcluded()
        selectQueuedFiles()
        step = .choose
    }

    private func selectQueuedFiles() {
        guard !queued.isEmpty else { return }
        selection = queued.intersection(inventory.files.map(\.id))
        if selection.count != queued.count {
            inventory.notices.append("Some queued files changed or are unavailable. They were left unselected.")
        }
        inventory.files = selected + inventory.files.filter { !selection.contains($0.id) }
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
            let notice = "Exclusions changed. Review your selection again."
            if !inventory.notices.contains(notice) { inventory.notices.append(notice) }
            if step != .checking { step = .choose }
        } else if step != .checking {
            step = .finished
        }
    }

    func toggle(_ id: UUID) {
        guard step == .choose, inventory.files.contains(where: { $0.id == id }) else { return }
        if !selection.insert(id).inserted { selection.remove(id) }
    }

    func clear() {
        guard step == .choose else { return }
        selection.removeAll()
    }

    func review() async {
        guard !closing, step == .choose, !selection.isEmpty else { return }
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
        var checkedIssues = issues
        // Bound simultaneous process walks. Reassemble the original review order below.
        await withTaskGroup(of: (UUID, String?).self) { group in
            var remaining = files.makeIterator()
            for _ in 0..<min(files.count, 4) {
                guard let file = remaining.next() else { break }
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
    }

    func beginShutdown() {
        closing = true
        stop()
    }

    func waitForCompletion() async {
        guard step == .working else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    func execute(_ action: CleanupAction) async {
        guard !closing, !ready.isEmpty else { return }
        switch (step, action) {
        case (.review, .trash), (.trash, .restore): break
        case (.confirming, .delete) where operation == nil: break
        case (.confirming, .deleteFromTrash) where !pendingTrash.isEmpty: break
        default: return
        }
        // Consume consent before suspending. A second click cannot enter this batch.
        step = .working
        defer {
            for waiter in drainWaiters { waiter.resume() }
            drainWaiters.removeAll()
        }
        operation = action
        let batch = ready
        succeeded.removeAll()
        progress = 0
        total = batch.count
        stopping = false
        if action.permanent { before = await store.reading() }
        for file in batch {
            if stopping || Task.isCancelled { issues[file.id] = "Not attempted"; continue }
            if let error = await store.perform(action, id: file.id) { issues[file.id] = error }
            else { succeeded.append(file) }
            progress += 1
        }
        if action == .trash {
            pendingTrash = succeeded
        } else if action.fromTrash {
            let completed = Set(succeeded.map(\.id))
            pendingTrash.removeAll { completed.contains($0.id) }
        }
        if action.permanent { after = await store.reading() }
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
    func discover() -> CleanupInventory { Self.sample }
    func check(_ id: UUID) -> String? { nil }
    func perform(_ action: CleanupAction, id: UUID) -> String? {
        if action.permanent, let file = Self.sample.files.first(where: { $0.id == id }) { free += file.bytes * 4 / 5 }
        return nil
    }
    func reading() async -> CleanupReading? {
        CleanupReading(container: "demo", capacity: 1_000_000_000_000, free: free)
    }
}
