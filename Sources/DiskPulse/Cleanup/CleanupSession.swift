import Foundation
import Observation
import DiskPulseCore

@MainActor @Observable
final class CleanupSession: Identifiable {
    enum Step { case loading, choose, checking, review, confirming, working, trash, finished }
    private let store: any CleanupStore
    let simulated: Bool
    var category: CleanupCategory
    private(set) var step = Step.loading
    private(set) var inventory = CleanupInventory()
    private(set) var selection = Set<UUID>()
    private(set) var ready = [CleanupFile]()
    private(set) var issues = [UUID: String]()
    private(set) var succeeded = [CleanupFile]()
    private(set) var operation: CleanupAction?
    private(set) var progress = 0
    private(set) var stopping = false
    private(set) var before: CleanupReading?
    private(set) var after: CleanupReading?
    private(set) var measuring = false
    var busy: Bool { step == .working || step == .checking || step == .loading }
    var selected: [CleanupFile] { inventory.files.filter { selection.contains($0.id) } }
    var change: Int64? { after?.change(since: before) }

    init(store: any CleanupStore, category: CleanupCategory = .installers) {
        self.store = store
        self.category = category
        simulated = store is CleanupDemo
        if simulated {
            inventory = CleanupDemo.sample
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
        step = .choose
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
        guard step == .choose, !selection.isEmpty else { return }
        step = .checking
        issues.removeAll()
        ready.removeAll()
        progress = 0
        stopping = false
        for file in selected {
            if stopping || Task.isCancelled { step = .choose; return }
            if let message = await store.check(file.id) { issues[file.id] = message }
            else { ready.append(file) }
            progress += 1
        }
        step = stopping ? .choose : .review
    }

    func back() {
        switch step {
        case .review: step = .choose
        case .confirming: step = operation == .trash ? .trash : .review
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

    func execute(_ action: CleanupAction) async {
        guard !ready.isEmpty else { return }
        switch (step, action) {
        case (.review, .trash), (.trash, .restore): break
        case (.confirming, .delete) where operation == nil: break
        case (.confirming, .deleteFromTrash) where operation == .trash: break
        default: return
        }
        // Consume consent before suspending. A second click cannot enter this batch.
        step = .working
        operation = action
        let batch = ready
        succeeded.removeAll()
        progress = 0
        stopping = false
        if action.permanent { before = await store.reading() }
        for file in batch {
            if stopping || Task.isCancelled { issues[file.id] = "Not attempted"; continue }
            if let error = await store.perform(action, id: file.id) { issues[file.id] = error }
            else { succeeded.append(file) }
            progress += 1
        }
        ready = action == .trash ? succeeded : []
        if action.permanent { after = await store.reading() }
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
    static let sample = CleanupInventory(files: [
        .init(category: .installers, path: "~/Downloads/Studio-4.1.dmg", bytes: 6_800_000_000, modified: .now.addingTimeInterval(-185 * 86400)),
        .init(category: .installers, path: "~/Downloads/Editor-2.0.dmg", bytes: 4_200_000_000, modified: .now.addingTimeInterval(-146 * 86400)),
        .init(category: .installers, path: "~/Downloads/AudioTools-3.2.pkg", bytes: 1_900_000_000, modified: .now.addingTimeInterval(-90 * 86400)),
        .init(category: .packages, path: "~/Library/Caches/Homebrew/downloads/demo--llvm.bottle.tar.gz", bytes: 2_100_000_000, modified: .now.addingTimeInterval(-120 * 86400)),
        .init(category: .logs, path: "~/Library/Developer/Xcode/DerivedData/Studio-demo/Logs/Build/demo.xcactivitylog", bytes: 800_000_000, modified: .now.addingTimeInterval(-60 * 86400))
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
