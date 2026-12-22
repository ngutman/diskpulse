import Foundation

// MARK: - Safe Handoff Actions & Future Cleanup Architecture

public enum ItemActionKind: String, Codable, Sendable {
    case revealInFinder
    case openOwningApp
    case copyPath
    case openInTerminal
    case copyDiagnosticCommand
    case openStorageSettings
    case stageForCleanup // Legacy decoding only. Snapshot rows cannot authorize writes.
}

public struct ItemAction: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let kind: ItemActionKind
    public let title: String
    public let detail: String?
    public let payload: String?      // e.g. app bundle identifier, CLI command, or file path
    public let isPrimary: Bool
    public let isEnabled: Bool
    public let disabledReason: String?

    public init(
        id: String = UUID().uuidString,
        kind: ItemActionKind,
        title: String,
        detail: String? = nil,
        payload: String? = nil,
        isPrimary: Bool = false,
        isEnabled: Bool = true,
        disabledReason: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.payload = payload
        self.isPrimary = isPrimary
        self.isEnabled = isEnabled
        self.disabledReason = disabledReason
    }
}

public protocol ItemActionProviding: Sendable {
    func actions(for item: ClassifiedItem, mode: MonitoringMode) -> [ItemAction]
}

public struct DefaultItemActionProvider: ItemActionProviding {
    public init() {}

    public func actions(for item: ClassifiedItem, mode: MonitoringMode) -> [ItemAction] {
        var result: [ItemAction] = []
        let expandedPath = (item.path as NSString).expandingTildeInPath
        let isRealPath = expandedPath.hasPrefix("/")

        // 1. Primary contextual action
        if let appInfo = owningApp(for: item) {
            result.append(ItemAction(
                id: "open-app-\(item.id)",
                kind: .openOwningApp,
                title: "Open \(appInfo.name)",
                payload: appInfo.bundleOrAppName,
                isPrimary: true
            ))
        } else if item.cleanup == .systemManaged {
            result.append(ItemAction(
                id: "settings-\(item.id)",
                kind: .openStorageSettings,
                title: "Open Storage Settings",
                payload: "x-apple.systempreferences:com.apple.settings.Storage",
                isPrimary: true
            ))
        } else if isRealPath {
            result.append(ItemAction(
                id: "reveal-\(item.id)",
                kind: .revealInFinder,
                title: "Reveal in Finder",
                payload: expandedPath,
                isPrimary: true
            ))
        }

        // 2. Diagnostic CLI command (safe, read-only, copied—never auto-executed)
        if let cmd = safeDiagnosticCommand(for: item) {
            result.append(ItemAction(
                id: "cmd-\(item.id)",
                kind: .copyDiagnosticCommand,
                title: cmd.label,
                detail: "Copies safe read-only command to clipboard",
                payload: cmd.command,
                isPrimary: false
            ))
        } else if isRealPath {
            result.append(ItemAction(
                id: "copy-\(item.id)",
                kind: .copyPath,
                title: "Copy Path",
                payload: expandedPath,
                isPrimary: false
            ))
        }

        // 3. Reveal in Finder if not already primary
        if isRealPath && result.first?.kind != .revealInFinder {
            result.append(ItemAction(
                id: "reveal-sec-\(item.id)",
                kind: .revealInFinder,
                title: "Reveal",
                payload: expandedPath,
                isPrimary: false
            ))
        }

        // Only a fresh CleanupSession can offer actions on individual files.
        return result
    }

    private func owningApp(for item: ClassifiedItem) -> (name: String, bundleOrAppName: String)? {
        let lower = (item.software + " " + item.path).lowercased()
        if lower.contains("docker") { return ("Docker Desktop", "Docker") }
        if lower.contains("photos library") || item.software == "Photos" { return ("Photos", "Photos") }
        if lower.contains("parallels") { return ("Parallels Desktop", "Parallels Desktop") }
        if lower.contains("dropbox") { return ("Dropbox", "Dropbox") }
        if lower.contains("xcode") || lower.contains("coresimulator") { return ("Xcode", "Xcode") }
        if lower.contains("steam") { return ("Steam", "Steam") }
        if item.volume == "VM" { return ("Activity Monitor", "Activity Monitor") }
        return nil
    }

    private func safeDiagnosticCommand(for item: ClassifiedItem) -> (label: String, command: String)? {
        let lower = (item.software + " " + item.path).lowercased()
        if lower.contains("docker") { return ("Copy docker system df", "docker system df -v") }
        if lower.contains("worktree") || item.flags.contains(.gitWorktree) {
            return ("Copy git worktree list", "git -C ~/workspace/attribution worktree list")
        }
        if lower.contains("pnpm") { return ("Copy pnpm store status", "pnpm store status") }
        if lower.contains("homebrew") { return ("Copy brew cleanup -n", "brew cleanup -n") }
        if lower.contains("/nix") || lower.contains("nix store") { return ("Copy nix dead paths", "nix-store --gc --print-dead | head -n 40") }
        if lower.contains("/uv") || lower.contains("cache/uv") { return ("Copy uv cache dir", "uv cache dir") }
        if item.volume == "VM" || item.volume == "System" || item.path.hasPrefix("APFS") {
            return ("Copy diskutil apfs list", "diskutil apfs list")
        }
        return nil
    }
}
