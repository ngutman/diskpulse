import Foundation

// MARK: - Safe Handoff Actions & Future Cleanup Architecture

public enum ItemActionKind: String, Codable, Sendable {
    case revealInFinder
    case openOwningApp
    case copyPath
    case openInTerminal
    case copyDiagnosticCommand
    case openStorageSettings
    case stageForCleanup // Reserved for Phase 2 opt-in cleanup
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

public enum CleanupBlocker: String, Codable, Sendable, Hashable {
    case readOnlyModeActive = "App is currently in read-only monitoring mode"
    case openFileHandlesDetected = "Active process currently has open file handles"
    case uncommittedGitChanges = "Repository has local changes or untracked files"
    case systemManagedPath = "Path is managed by macOS and protected"
    case sharedAPFSBlocks = "APFS clones or hard links may prevent reclaiming full size"
    case localSnapshotsPresent = "Local APFS snapshots may pin deleted blocks"
    case manageInsideOwningApp = "Use the owning application to avoid corrupting state"
}

public struct CleanupPreflightResult: Codable, Sendable, Hashable {
    public let itemPath: String
    public let estimatedMaxReclaimBytes: Int64
    public let isExactReclaimCertain: Bool
    public let blockers: [CleanupBlocker]
    public let recommendedStrategy: String

    public var isEligibleWhenCleanupEnabled: Bool {
        !blockers.contains(.systemManagedPath) &&
        !blockers.contains(.openFileHandlesDetected) &&
        !blockers.contains(.uncommittedGitChanges) &&
        !blockers.contains(.manageInsideOwningApp)
    }

    public init(
        itemPath: String,
        estimatedMaxReclaimBytes: Int64,
        isExactReclaimCertain: Bool,
        blockers: [CleanupBlocker],
        recommendedStrategy: String
    ) {
        self.itemPath = itemPath
        self.estimatedMaxReclaimBytes = estimatedMaxReclaimBytes
        self.isExactReclaimCertain = isExactReclaimCertain
        self.blockers = blockers
        self.recommendedStrategy = recommendedStrategy
    }
}

public protocol ItemActionProviding: Sendable {
    func actions(for item: ClassifiedItem, mode: MonitoringMode) -> [ItemAction]
    func preflight(for item: ClassifiedItem, mode: MonitoringMode, localSnapshotCount: Int) -> CleanupPreflightResult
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

        // 4. Phase-2 expansion slot: Stage for cleanup (disabled in read-only MVP)
        let stageEnabled = mode == .cleanupEnabled && item.cleanup != .systemManaged && item.cleanup != .unclassified
        result.append(ItemAction(
            id: "stage-\(item.id)",
            kind: .stageForCleanup,
            title: mode == .readOnly ? "Stage clear (off)" : "Stage for Trash",
            detail: mode == .readOnly ? "Read-only monitoring active. Cleanup queue unlocks in opt-in mode." : "Runs preflight checks before moving to Trash.",
            payload: expandedPath,
            isPrimary: false,
            isEnabled: stageEnabled,
            disabledReason: mode == .readOnly ? "Read-only mode active" : nil
        ))

        return result
    }

    public func preflight(for item: ClassifiedItem, mode: MonitoringMode, localSnapshotCount: Int) -> CleanupPreflightResult {
        var blockers: [CleanupBlocker] = []
        if mode == .readOnly { blockers.append(.readOnlyModeActive) }
        if item.cleanup == .systemManaged { blockers.append(.systemManagedPath) }
        if item.cleanup == .manageInApp { blockers.append(.manageInsideOwningApp) }
        if item.attribution.confidence == .observedOpen { blockers.append(.openFileHandlesDetected) }
        if item.gitMetadata?.hasLocalChangesHint == true { blockers.append(.uncommittedGitChanges) }
        if item.flags.contains(.cloneHeavy) || item.flags.contains(.hardLinked) { blockers.append(.sharedAPFSBlocks) }
        if localSnapshotCount > 0 { blockers.append(.localSnapshotsPresent) }

        let exactCertain = !item.flags.contains(.cloneHeavy) &&
            !item.flags.contains(.hardLinked) &&
            !item.flags.contains(.sparse) &&
            localSnapshotCount == 0

        let strategy: String
        switch item.cleanup {
        case .manageInApp: strategy = "Manage or compact inside the owning app"
        case .reviewProjects: strategy = "Verify git status, open handles, and PR merge state before removing"
        case .reviewCaches: strategy = "Prune via owning tool or verify shared blocks first"
        case .archiveOrOffload: strategy = "Verify backup or cloud sync, then offload or move to Trash"
        case .keepByDefault: strategy = "Keep unless explicitly verified obsolete"
        case .systemManaged, .unclassified: strategy = "Leave managed by macOS"
        }

        return CleanupPreflightResult(
            itemPath: item.path,
            estimatedMaxReclaimBytes: item.allocatedBytes,
            isExactReclaimCertain: exactCertain,
            blockers: blockers,
            recommendedStrategy: strategy
        )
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
