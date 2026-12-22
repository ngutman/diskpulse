import Foundation
import Observation
import DiskPulseCore

/// Holds Explore selections until an action starts. Only the store handles file identities.
@MainActor @Observable final class CleanupDraft {
    let store: any CleanupStore
    private(set) var files = [String: CleanupFile]()
    private(set) var adding = Set<String>()
    private var revision = 0

    init(store: any CleanupStore, exclusions: [String]) {
        self.store = store
        store.exclusions.update(exclusions)
    }

    func updateExclusions(_ paths: [String]) {
        revision &+= 1
        store.exclusions.update(paths)
        retain(Set(files.values.filter { !store.exclusions.contains($0.path) }.map(\.id)))
    }

    func retain(_ ids: Set<UUID>) {
        let removed = files.values.filter { !ids.contains($0.id) }
        for file in removed { files[file.path] = nil }
        if !removed.isEmpty {
            Task { [store] in
                for file in removed { await store.unqueue(file.id) }
            }
        }
    }

    func toggle(_ item: ClassifiedItem) async -> String? {
        guard let path = CleanupCategory.candidate(item)?.path, adding.insert(path).inserted else { return nil }
        defer { adding.remove(path) }
        if let old = files.removeValue(forKey: path) {
            await store.unqueue(old.id)
            return nil
        }
        guard !store.exclusions.contains(path) else { return "Excluded in Settings." }
        let start = revision
        let file = await store.queue(item)
        guard revision == start, !store.exclusions.contains(path) else {
            if let file { await store.unqueue(file.id) }
            return "Exclusions changed. Check Settings and try again."
        }
        guard let file, file.path == path else { return "File changed or unavailable. Refresh Explore and try again." }
        files[path] = file
        return nil
    }
}
