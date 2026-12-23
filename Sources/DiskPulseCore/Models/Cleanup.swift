import Foundation
import os

package enum CleanupCategory: String, CaseIterable, Sendable {
    case selected = "Added by you"
    case installers = "Downloaded installers"
    case packages = "Package downloads"
    case logs = "Xcode build logs"

    package static var discoverableCases: [Self] { [.installers, .packages, .logs] }
    package var isDiscoverable: Bool { self != .selected }

    package var root: String {
        switch self {
        case .selected: ""
        case .installers: "Downloads"
        case .packages: "Library/Caches/Homebrew/downloads"
        case .logs: "Library/Developer/Xcode/DerivedData"
        }
    }

    private static let protectedTopLevelHomeDirs: Set<String> = [
        ".trash", ".ssh", ".gnupg", ".aws", ".kube", "dropbox"
    ]

    private static let allowedLibrarySubdirs: Set<String> = [
        "caches", "logs"
    ]

    private static let opaqueBundleSuffixes: [String] = [
        ".app", ".sparsebundle", ".vmwarevm", ".pvm", ".photoslibrary",
        ".xcarchive", ".xcodeproj", ".xcworkspace", ".framework", ".bundle",
        ".kext", ".plugin", ".pkg"
    ]

    package static func isProtectedUserPath(_ normalizedPath: String) -> Bool {
        guard normalizedPath.hasPrefix("~/") else { return true }
        let parts = normalizedPath.dropFirst(2)
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard let first = parts.first?.lowercased() else { return true }
        if protectedTopLevelHomeDirs.contains(first) { return true }
        if first == "library" {
            guard parts.count >= 3, allowedLibrarySubdirs.contains(parts[1].lowercased()) else {
                return true
            }
        }
        for folder in parts.dropLast() {
            let lower = folder.lowercased()
            if lower == ".git" { return true }
            if opaqueBundleSuffixes.contains(where: { lower.hasSuffix($0) }) { return true }
        }
        return false
    }

    package static func discoverableLocation(_ path: String, home: String = NSHomeDirectory()) -> (category: Self, path: String)? {
        let path = RuleEngine.normalizedPath(path, home: home)
        guard let category = discoverableCases.first(where: {
            path == "~/" + $0.root || path.hasPrefix("~/" + $0.root + "/")
        }) else { return nil }
        return (category, path)
    }

    package static func location(_ path: String, home: String = NSHomeDirectory()) -> (category: Self, path: String)? {
        let normalized = RuleEngine.normalizedPath(path, home: home)
        if let discoverable = discoverableLocation(normalized, home: home),
           discoverable.path == "~/" + discoverable.category.root || accepts(discoverable) {
            return discoverable
        }
        if accepts((.selected, normalized)) {
            return (.selected, normalized)
        }
        return discoverableLocation(normalized, home: home)
    }

    /// Match auto-discovered cleanup locations first, then eligible user-owned regular files under `~`.
    package static func candidate(_ item: ClassifiedItem, home: String = NSHomeDirectory()) -> (category: Self, path: String)? {
        guard item.isDirectory == false, !item.isRemainder, !item.path.hasSuffix("/"), item.allocatedBytes > 0,
              item.flags.intersection([.hardLinked, .datalessCloud, .permissionLimited, .gitWorktree]).isEmpty else {
            return nil
        }
        let normalized = RuleEngine.normalizedPath(item.path, home: home)
        if let discoverable = discoverableLocation(normalized, home: home), accepts(discoverable) {
            return discoverable
        }
        guard item.cleanup != .systemManaged, item.cleanup != .manageInApp, item.cleanup != .unclassified else {
            return nil
        }
        let selected: (category: Self, path: String) = (.selected, normalized)
        return accepts(selected) ? selected : nil
    }

    package static func accepts(_ location: (category: Self, path: String)) -> Bool {
        if location.category == .selected {
            guard location.path.hasPrefix("~/"), !isProtectedUserPath(location.path) else { return false }
            let parts = location.path.dropFirst(2)
                .split(separator: "/", omittingEmptySubsequences: false)
                .map(String.init)
            guard let name = parts.last, safeName(name) else { return false }
            for folder in parts.dropLast() {
                guard safeDirectorySegment(folder) else { return false }
            }
            return true
        }
        let prefix = "~/" + location.category.root + "/"
        guard location.path.hasPrefix(prefix) else { return false }
        let parts = location.path.dropFirst(prefix.count)
            .split(separator: "/", omittingEmptySubsequences: false)
        guard let name = parts.last, location.category.allows(String(name)) else { return false }
        if location.category == .logs {
            guard parts.count == 4, parts[0].contains("-"), safeName(String(parts[0])),
                  parts[1] == "Logs", parts[2] == "Build" else { return false }
        } else if parts.count != 1 { return false }
        return true
    }

    package static func protectionReason(_ item: ClassifiedItem, home: String = NSHomeDirectory()) -> String? {
        guard candidate(item, home: home) == nil else { return nil }
        if item.flags.contains(.datalessCloud) { return "Cloud placeholders are protected." }
        if item.flags.contains(.hardLinked) { return "Files with multiple links are protected." }
        if item.flags.contains(.gitWorktree) { return "Git worktrees are protected." }
        if item.flags.contains(.permissionLimited) { return "Access is limited. This item can’t be verified." }
        if item.cleanup == .systemManaged { return "Managed by macOS. Unavailable for cleanup." }
        if item.cleanup == .manageInApp { return "App-managed item. Unavailable for cleanup." }
        if item.cleanup == .unclassified { return "Accounting entry. Unavailable for cleanup." }
        if item.isDirectory != false || item.isRemainder || item.path.hasSuffix("/") {
            return "Only individual files can be added."
        }
        if item.allocatedBytes <= 0 { return "Empty or zero-allocation files can’t be cleaned up." }
        let normalized = RuleEngine.normalizedPath(item.path, home: home)
        if !normalized.hasPrefix("~/") { return "Files outside your home folder are protected." }
        if isProtectedUserPath(normalized) { return "Protected folder or bundle. Unavailable for cleanup." }
        let parts = normalized.dropFirst(2)
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        if parts.dropLast().contains(where: { !safeDirectorySegment($0) }) {
            return "Path contains invalid or unsafe folder names."
        }
        if let last = parts.last, !safeName(last) {
            return "Hidden or special files are protected."
        }
        return "This file isn’t eligible for cleanup."
    }

    private static func safeDirectorySegment(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":") &&
        name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) &&
            !CharacterSet.illegalCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
    }

    package static func safeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":") &&
        name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) &&
            !CharacterSet.illegalCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
    }

    package func allows(_ name: String) -> Bool {
        guard Self.safeName(name) else { return false }
        switch self {
        case .selected:
            return true
        case .installers:
            return name.lowercased().hasSuffix(".dmg") || name.lowercased().hasSuffix(".pkg")
        case .packages:
            return name.range(of: #"^[a-f0-9]{64}--[A-Za-z0-9_+.-]+\.bottle(?:\.[0-9]+)?\.tar\.gz$"#,
                              options: .regularExpression) != nil
        case .logs:
            let suffix = ".xcactivitylog"
            return name.hasSuffix(suffix) && UUID(uuidString: String(name.dropLast(suffix.count))) != nil
        }
    }
}

/// Opaque identity scoped to one picker. Display paths never authorize filesystem operations.
package struct CleanupFile: Identifiable, Sendable, Equatable {
    package let id: UUID
    package let category: CleanupCategory
    package let path: String
    package let bytes: Int64
    package let modified: Date
    package var project: String? {
        guard category == .logs else { return nil }
        return path.split(separator: "/").dropLast(3).last.map(String.init)
    }
    package var name: String { (path as NSString).lastPathComponent }

    package init(category: CleanupCategory, path: String, bytes: Int64, modified: Date) {
        self.id = UUID()
        self.category = category
        self.path = path
        self.bytes = bytes
        self.modified = modified
    }

    package static func total(_ files: [Self]) -> Int64 {
        files.reduce(0) { $0 + min(max(0, $1.bytes), Int64.max - $0) }
    }
}

package struct CleanupInventory: Sendable {
    package var files: [CleanupFile]
    package var notices: [String]
    package init(files: [CleanupFile] = [], notices: [String] = []) {
        self.files = files
        self.notices = notices
    }
}

package enum CleanupAction: Sendable {
    case trash, restore, delete, deleteFromTrash
    package var fromTrash: Bool { self == .restore || self == .deleteFromTrash }
    package var permanent: Bool { self == .delete || self == .deleteFromTrash }
}

/// Settings changes and the final filesystem call share a lock. No work can
/// start under an old exclusion list while the executor is suspended.
package final class CleanupExclusions: Sendable {
    private let home: String
    private let paths = OSAllocatedUnfairLock(initialState: [String]())

    package init(home: String = NSHomeDirectory(), paths: [String] = []) {
        self.home = home
        update(paths)
    }

    private func expanded(_ path: String) -> String {
        StorageExclusion.absolute(path, home: home).lowercased()
    }

    package func update(_ values: [String]) {
        let normalized = values.map { expanded(StorageExclusion.normalized($0, homeDirectory: home) ?? $0) }
        paths.withLock { $0 = normalized }
    }

    package func contains(_ path: String) -> Bool {
        allowing([path]) { true } == nil
    }

    func allowing<T>(_ targets: [String], _ perform: () throws -> T) rethrows -> T? {
        let full = targets.map(expanded)
        return try paths.withLockUnchecked { excluded in
            for path in full where excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                return nil
            }
            return try perform()
        }
    }
}

package protocol CleanupStore: Actor {
    nonisolated var exclusions: CleanupExclusions { get }
    func queue(_ item: ClassifiedItem) async -> CleanupFile?
    func unqueue(_ id: UUID)
    func discover() -> CleanupInventory
    func trashIssue() -> String?
    func invalidateReview()
    func requiresRecovery(_ id: UUID) -> Bool
    func trashPath(_ id: UUID) -> String?
    /// Records an approved identity only for the current review. Returns the reason when blocked.
    func check(_ id: UUID) async -> String?
    func perform(_ action: CleanupAction, id: UUID) async -> String?
    func reading() async -> CleanupReading?
}

// In-memory simulations have no system Trash or outstanding file authorizations.
extension CleanupStore {
    package func unqueue(_ id: UUID) {}
    package func trashIssue() -> String? { nil }
    package func invalidateReview() {}
    package func requiresRecovery(_ id: UUID) -> Bool { false }
    package func trashPath(_ id: UUID) -> String? { nil }
}

package struct CleanupReading: Sendable {
    package let container: String
    package let capacity: Int64
    package let free: Int64
    package let timestamp: Date

    package init?(container: String, capacity: Int64, free: Int64, timestamp: Date = .now) {
        guard !container.isEmpty, container != "statfs", capacity > 0, (0...capacity).contains(free) else { return nil }
        self.container = container
        self.capacity = capacity
        self.free = free
        self.timestamp = timestamp
    }

    package func change(since before: Self?) -> Int64? {
        guard let before, container == before.container, capacity == before.capacity,
              timestamp >= before.timestamp else { return nil }
        return free - before.free
    }
}
