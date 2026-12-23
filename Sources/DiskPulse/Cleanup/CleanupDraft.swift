import Foundation
import Observation
import DiskPulseCore

/// Holds Explore selections until an action starts. Only the store handles file identities.
@MainActor @Observable final class CleanupDraft {
    let store: any CleanupStore
    private(set) var files = [String: CleanupFile]()
    private(set) var adding = Set<String>()
    private var revision = 0
    private var unqueueTask: Task<Void, Never>?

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
            let previous = unqueueTask
            unqueueTask = Task { [store] in
                await previous?.value
                for file in removed { await store.unqueue(file.id) }
            }
        }
    }

    func drainUnqueues() async {
        while let pending = unqueueTask {
            await pending.value
            if unqueueTask == pending { unqueueTask = nil }
        }
    }

    func clear() {
        revision &+= 1
        retain([])
    }

    func add(_ item: ClassifiedItem) async -> String? {
        guard let path = CleanupCategory.candidate(item)?.path else { return nil }
        if files[path] != nil { return nil }
        return await toggle(item)
    }

    /// Atomically holds `adding` across the whole batch so toolbar/tray actions stay disabled until all picks settle.
    func addAll(_ items: [ClassifiedItem]) async -> String? {
        var targets = [(item: ClassifiedItem, path: String)]()
        var seen = Set<String>()
        for item in items {
            guard let path = CleanupCategory.candidate(item)?.path,
                  files[path] == nil,
                  !adding.contains(path),
                  seen.insert(path).inserted else { continue }
            targets.append((item, path))
        }
        guard !targets.isEmpty else { return nil }
        for entry in targets { adding.insert(entry.path) }
        defer { for entry in targets { adding.remove(entry.path) } }
        var lastError: String?
        for entry in targets {
            if let error = await queueOne(entry.item, path: entry.path) {
                lastError = error
            }
        }
        return lastError
    }

    func toggle(_ item: ClassifiedItem) async -> String? {
        guard let path = CleanupCategory.candidate(item)?.path, adding.insert(path).inserted else { return nil }
        defer { adding.remove(path) }
        if let old = files.removeValue(forKey: path) {
            await store.unqueue(old.id)
            return nil
        }
        return await queueOne(item, path: path)
    }

    private func queueOne(_ item: ClassifiedItem, path: String) async -> String? {
        guard !store.exclusions.contains(path) else { return "Excluded in Settings." }
        let start = revision
        let file = await store.queue(item)
        guard revision == start, !store.exclusions.contains(path) else {
            if let file { await store.unqueue(file.id) }
            return "Exclusions or queue changed. Check your selection and try again."
        }
        guard let file, file.path == path else { return "File changed or unavailable. Refresh and try again." }
        files[path] = file
        return nil
    }
}
