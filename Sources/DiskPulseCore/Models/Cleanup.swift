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

    private static let blockedRootPaths: Set<String> = [
        "/", "~", "/system", "/system/volumes", "/system/volumes/data",
        "/users", "/applications", "/library", "/private", "/var",
        "/usr", "/bin", "/sbin", "/etc", "/volumes"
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

    /// Match auto-discovered cleanup locations first, then any concrete file or folder on disk.
    package static func candidate(_ item: ClassifiedItem, home: String = NSHomeDirectory()) -> (category: Self, path: String)? {
        guard !item.isRemainder, item.cleanup != .unclassified, item.allocatedBytes > 0, !item.path.isEmpty else {
            return nil
        }
        let normalized = RuleEngine.normalizedPath(item.path, home: home)
        if item.isDirectory == false,
           item.flags.intersection([.hardLinked, .datalessCloud, .permissionLimited, .gitWorktree]).isEmpty,
           let discoverable = discoverableLocation(normalized, home: home),
           accepts(discoverable) {
            return discoverable
        }
        let selected: (category: Self, path: String) = (.selected, normalized)
        return accepts(selected) ? selected : nil
    }

    package static func accepts(_ location: (category: Self, path: String)) -> Bool {
        if location.category == .selected {
            let path = location.path
            guard !blockedRootPaths.contains(path.lowercased()) else { return false }
            let parts: [String]
            if path.hasPrefix("~/") {
                parts = path.dropFirst(2)
                    .split(separator: "/", omittingEmptySubsequences: false)
                    .map(String.init)
            } else if path.hasPrefix("/") {
                parts = path.dropFirst(1)
                    .split(separator: "/", omittingEmptySubsequences: false)
                    .map(String.init)
            } else {
                return false
            }
            guard !parts.isEmpty else { return false }
            return parts.allSatisfy(safeDirectorySegment)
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

    /// Returns a caution warning when an eligible item is protected, outside `~/`, a directory/bundle, or has special flags.
    package static func caution(_ item: ClassifiedItem, isDirectoryOverride: Bool? = nil, home: String = NSHomeDirectory()) -> CleanupCaution? {
        guard candidate(item, home: home) != nil else { return nil }
        let isDir = isDirectoryOverride ?? (item.isDirectory == true)
        let normalized = RuleEngine.normalizedPath(item.path, home: home)
        let isOutsideHome = !normalized.hasPrefix("~/")
        let lowerLeaf = (normalized as NSString).lastPathComponent.lowercased()
        let parts: [String] = normalized.hasPrefix("~/")
            ? normalized.dropFirst(2).split(separator: "/").map(String.init)
            : normalized.dropFirst(1).split(separator: "/").map(String.init)

        var tags = [String]()
        var reasons = [String]()

        if isOutsideHome {
            tags.append("Outside ~/")
            reasons.append("Lives outside your home folder. macOS permissions or SIP may block removal.")
        }
        if item.cleanup == .systemManaged {
            tags.append("Managed by macOS")
            reasons.append("Managed by macOS — removing directly can disrupt system features.")
        } else if item.cleanup == .manageInApp {
            tags.append("App-managed")
            reasons.append("Managed by \(item.software) — prefer managing it inside the app.")
        }

        let inGit = parts.dropLast().contains { $0.lowercased() == ".git" } || lowerLeaf == ".git"
        let isOpaqueBundle = isDir && opaqueBundleSuffixes.contains { lowerLeaf.hasSuffix($0) }
        let inOpaqueBundle = parts.dropLast().contains { seg in
            opaqueBundleSuffixes.contains { seg.lowercased().hasSuffix($0) }
        }
        if inGit {
            tags.append("Protected (.git)")
            reasons.append("Inside a .git folder — deleting can corrupt repository history.")
        } else if isOpaqueBundle {
            tags.append(lowerLeaf.hasSuffix(".app") ? "App bundle" : "Protected bundle")
            reasons.append("Removes the entire \(lowerLeaf.hasSuffix(".app") ? "application" : "package") bundle.")
        } else if inOpaqueBundle {
            tags.append("Protected bundle")
            reasons.append("Inside a protected app, VM, or archive bundle.")
        } else if !isOutsideHome && isProtectedUserPath(normalized) {
            tags.append("Protected folder")
            reasons.append("Inside a protected folder under ~/.")
        }

        if isDir, !isOpaqueBundle {
            tags.append("Folder")
            reasons.append("Removes this entire folder and everything inside it.")
        }
        if item.flags.contains(.datalessCloud) {
            tags.append("Cloud placeholder")
            reasons.append("Cloud-backed placeholder — deleting may affect synced copies.")
        }
        if item.flags.contains(.hardLinked) {
            tags.append("Hard-linked")
            reasons.append("Shares blocks with other links — space may not be freed until all links are removed.")
        }
        if item.flags.contains(.gitWorktree) {
            tags.append("Git worktree")
            reasons.append("Part of an active Git worktree.")
        }
        if item.flags.contains(.permissionLimited) {
            tags.append("Limited access")
            reasons.append("Access is limited; removal may be blocked by macOS permissions.")
        }

        guard !tags.isEmpty else { return nil }

        let title: String
        if isOutsideHome && item.cleanup == .manageInApp {
            title = "Outside your home folder & app-managed"
        } else if isOutsideHome && item.cleanup == .systemManaged {
            title = "Outside your home folder & managed by macOS"
        } else if isOutsideHome && isOpaqueBundle {
            title = lowerLeaf.hasSuffix(".app") ? "Application bundle outside ~/" : "Protected bundle outside ~/"
        } else if isOutsideHome {
            title = "Outside your home folder"
        } else if inGit {
            title = "Protected Git repository data"
        } else if item.cleanup == .systemManaged {
            title = "Managed by macOS"
        } else if item.cleanup == .manageInApp {
            title = "App-managed item"
        } else if isOpaqueBundle {
            title = lowerLeaf.hasSuffix(".app") ? "Application bundle" : "Protected bundle"
        } else if isDir {
            title = "Folder and contents"
        } else {
            title = "Protected item"
        }

        let message = reasons.prefix(2).joined(separator: " ")
        return CleanupCaution(tags: tags, title: title, message: message, isOutsideHome: isOutsideHome)
    }

    package static func protectionReason(_ item: ClassifiedItem, home: String = NSHomeDirectory()) -> String? {
        guard candidate(item, home: home) == nil else { return nil }
        if item.isRemainder {
            return "Grouped remainder entry — reveal in Finder or drill down to select individual items."
        }
        if item.cleanup == .unclassified { return "Accounting entry. Unavailable for cleanup." }
        if item.allocatedBytes <= 0 { return "Empty or zero-allocation items can’t be cleaned up." }
        let normalized = RuleEngine.normalizedPath(item.path, home: home)
        if blockedRootPaths.contains(normalized.lowercased()) {
            return "Root or top-level system folder can’t be deleted."
        }
        return "Path contains invalid or unsafe folder names."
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
        switch self {
        case .selected:
            return Self.safeDirectorySegment(name)
        case .installers:
            return Self.safeName(name) && (name.lowercased().hasSuffix(".dmg") || name.lowercased().hasSuffix(".pkg"))
        case .packages:
            return Self.safeName(name) && name.range(of: #"^[a-f0-9]{64}--[A-Za-z0-9_+.-]+\.bottle(?:\.[0-9]+)?\.tar\.gz$"#,
                              options: .regularExpression) != nil
        case .logs:
            let suffix = ".xcactivitylog"
            return Self.safeName(name) && name.hasSuffix(suffix) && UUID(uuidString: String(name.dropLast(suffix.count))) != nil
        }
    }
}

package struct CleanupCaution: Sendable, Equatable {
    package let tags: [String]
    package let title: String
    package let message: String
    package let isOutsideHome: Bool

    package init(tags: [String], title: String, message: String, isOutsideHome: Bool) {
        self.tags = tags
        self.title = title
        self.message = message
        self.isOutsideHome = isOutsideHome
    }
}

/// Opaque identity scoped to one picker. Display paths never authorize filesystem operations.
package struct CleanupFile: Identifiable, Sendable, Equatable {
    package let id: UUID
    package let category: CleanupCategory
    package let path: String
    package let bytes: Int64
    package let modified: Date
    package let isDirectory: Bool
    package let caution: CleanupCaution?
    package var project: String? {
        guard category == .logs else { return nil }
        return path.split(separator: "/").dropLast(3).last.map(String.init)
    }
    package var name: String { (path as NSString).lastPathComponent }

    package init(category: CleanupCategory, path: String, bytes: Int64, modified: Date,
                 isDirectory: Bool = false, caution: CleanupCaution? = nil) {
        self.id = UUID()
        self.category = category
        self.path = path
        self.bytes = bytes
        self.modified = modified
        self.isDirectory = isDirectory
        self.caution = caution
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

    package func contains(_ path: String, includesSubtrees: Bool = false) -> Bool {
        allowing([path], includesSubtrees: includesSubtrees) { true } == nil
    }

    func allowing<T>(_ targets: [String], includesSubtrees: Bool = false, _ perform: () throws -> T) rethrows -> T? {
        let full = targets.map(expanded)
        return try paths.withLockUnchecked { excluded in
            for path in full where excluded.contains(where: {
                path == $0 || path.hasPrefix($0 + "/") || (includesSubtrees && $0.hasPrefix(path + "/"))
            }) {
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
