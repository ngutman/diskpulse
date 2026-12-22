import Foundation

/// Match specific stores before their parent folders. No file content is needed to assign an owner.
enum DefaultRulePack {
    struct Rule {
        let purpose: PurposeCategory
        let software: String
        let cleanup: CleanupTier
        let note: String
        let flags: APFSFlags
        let caveat: String

        init(_ purpose: PurposeCategory, _ software: String, _ cleanup: CleanupTier,
             _ note: String? = nil, flags: APFSFlags = [], caveat: String = "") {
            self.purpose = purpose
            self.software = software
            self.cleanup = cleanup
            self.note = note ?? cleanup.defaultGuidance
            self.flags = flags
            self.caveat = caveat
        }
    }

    static let nix = Rule(.development, "Nix", .manageInApp,
                          "Review generations and dependencies through Nix. Never remove store paths by hand.")
    static let system = Rule(.systemAndCaches, "macOS & services", .systemManaged)
    static let shared = "APFS clones can share blocks with active projects. Allocated size can exceed recoverable space."
    static let projectNote = "Check active sessions, local changes, untracked files and unpublished branches before removing a checkout."

    static func location(for path: String) -> String {
        switch path {
        case _ where path.under("/applications", "~/applications"): "Applications"
        case _ where path.under("~/library"): "User Library"
        case _ where path.under("~/workspace", "~/projects", "~/developer", "~/code"): "Projects & workspace"
        case _ where path.hasPrefix("~/."): "Hidden home folders"
        case _ where path.under("~"): "Other home folders"
        case _ where path.under("/library"): "Shared Library"
        case _ where path.under("/private", "/var", "/tmp"): "Private & temporary"
        case _ where path.under("/system"): "System assets"
        default: "Other data paths"
        }
    }

    static func match(_ path: String) -> Rule {
        let p = path.lowercased()
        if p.under("/nix") || p == "nix store" || p.hasSuffix("/nix store") { return nix }
        if let location = CleanupCategory.location(path), CleanupCategory.accepts(location) {
            switch location.category {
            case .logs:
                return Rule(.development, "Xcode & developer tools", .reviewCaches,
                            "This is a build report. Removing it can leave a missing report in Xcode’s history.")
            case .packages:
                return Rule(.development, "Homebrew", .reviewCaches,
                            "Homebrew may need to download this bottle again. Cache links may stop working.")
            case .installers: break
            }
        }
        if p.under("/applications/xcode.app", "~/applications/xcode.app", "/library/developer", "~/library/developer")
            || p.contains("simulatorruntime") {
            return Rule(.development, "Xcode & developer tools", .manageInApp,
                        p.contains("simulatorruntime") ? "Manage runtimes in Xcode. Removing one affects every simulator using that version." :
                        "Manage Xcode components and project data in Xcode.",
                        flags: .cloneHeavy, caveat: shared)
        }
        if p.under("/system", "/private/var", "/var") { return system }
        if p.under("/applications", "~/applications") {
            let parts = path.split(separator: "/").dropFirst(p.hasPrefix("~") ? 2 : 1)
            let app = parts.first(where: { $0.lowercased().hasSuffix(".app") }) ?? parts.first
            let name = app.map { (String($0) as NSString).deletingPathExtension } ?? "Other apps & support"
            return Rule(.appsAndSupport, vendor(parts.joined(separator: "/").lowercased()) ?? name, .manageInApp,
                        "Use the app's uninstaller if unused. Settings and personal data may be stored separately.")
        }
        if p == "docker.raw" || p.hasSuffix("/docker.raw") || p.split(separator: "/").contains("com.docker.docker") {
            return Rule(.containersAndVMs, "Docker", .manageInApp,
                        "Inspect images and volumes in Docker Desktop. Never delete Docker.raw directly, as it can contain databases.",
                        flags: .sparse, caveat: "Allocated blocks inside Docker disk image. Compact in Docker Desktop. Never delete Docker.raw directly.")
        }
        if p.under("~/parallels") || p.hasSuffix(".pvm") || p.contains(".pvm/") {
            return Rule(.containersAndVMs, "Parallels", .manageInApp,
                        "Shut down the VM and verify a backup before moving it. Manage snapshots in Parallels.",
                        flags: .sparse, caveat: "Sparse virtual disks can use fewer blocks than their logical capacity.")
        }
        if p.hasSuffix(".photoslibrary") || p.contains(".photoslibrary/") {
            return Rule(.personal, "Photos", .manageInApp,
                        "Includes originals, previews and a photo database. Manage the library in Photos and leave its contents intact.")
        }
        if p.under("~/library/cloudstorage", "~/library/mobile documents", "~/dropbox") {
            let owner = p.contains("dropbox") ? "Dropbox" : (p.contains("onedrive") ? "Microsoft" : "Cloud storage")
            return Rule(.backupsAndSync, owner, .archiveOrOffload,
                        "Confirm sync and verify the cloud copy before making files online-only through \(owner).",
                        caveat: "Dataless placeholders occupy little or no local space. Logical size includes online-only content.")
        }
        if p.under("/library/backblaze.bzpkg") {
            return Rule(.backupsAndSync, "Backblaze", .keepByDefault, "Leave backup history and working data under Backblaze control.")
        }
        if p.under("~/.cache/huggingface", "~/.cache/whisper", "~/.ollama", "~/.lmstudio") || p.contains("gguf") {
            return Rule(.aiAndModels, "Local AI models", .manageInApp,
                        "Model weights may be shared by local launchers. Removing weights requires another download before offline use.")
        }
        if p.hasPrefix("/private/tmp/claude-") || p.hasPrefix("/tmp/claude-") {
            return Rule(.systemAndCaches, "Claude", .keepByDefault, "Temporary directories may contain active work and session artifacts.")
        }
        if p.under("~/.claude", "~/library/application support/claude", "~/.local/share/claude") {
            return Rule(.aiAndModels, "Claude", p.under("~/.claude") ? .keepByDefault : .manageInApp,
                        "Review local bundles in Claude. Preserve settings, projects and conversation history.")
        }
        if p.under("~/documents/codex", "~/.codex/worktrees") { return Rule(.development, "Codex", .reviewProjects, projectNote) }
        if p.under("~/.codex", "~/library/application support/codex") {
            return Rule(.aiAndModels, "Codex", .keepByDefault, "Preserve session history, archived conversations and local configuration.")
        }
        if p.under("~/workspace", "~/projects", "~/developer", "~/code") {
            let owner = p.contains("worktree") ? "Git worktrees" : "Projects & workspaces"
            if p.split(separator: "/").contains(".git") {
                return Rule(.development, owner, .keepByDefault, "Git objects and references may be shared by multiple worktrees.")
            }
            return Rule(.development, owner, .reviewProjects, projectNote)
        }
        if p.under("~/library/pnpm/store", "~/.pnpm-store") {
            return Rule(.development, "pnpm", .manageInApp, "Review unused packages with pnpm. Projects may still reference the store.",
                        flags: .cloneHeavy, caveat: shared)
        }
        if p.under("~/.cache/uv", "~/.local/share/uv") {
            return Rule(p.under("~/.cache/uv") ? .systemAndCaches : .development, "uv", .reviewCaches,
                        "Review with uv. Preserve installed tools and active environments.", flags: .cloneHeavy, caveat: shared)
        }
        if p.under("/opt/homebrew", "~/library/caches/homebrew") {
            return Rule(.development, "Homebrew", .manageInApp, "Review packages through Homebrew to preserve active dependencies.")
        }
        for (root, name) in toolchains where p.under(root) { return Rule(.development, name, .manageInApp) }
        if p.under("~/desktop", "~/documents", "~/downloads", "~/movies", "~/pictures", "~/music") {
            return Rule(.personal, "Other personal files", .archiveOrOffload)
        }
        if p.under("~/library/caches", "~/.cache", "/library/caches", "/private/tmp", "/tmp") {
            return Rule(.systemAndCaches, vendor(p) ?? "Other apps & support", .reviewCaches)
        }
        if p.under("~/library", "/library") {
            let owner = vendor(p) ?? "Other apps & support"
            if owner == "Steam" { return Rule(.appsAndSupport, owner, .manageInApp, "Review installed games in Steam and verify saved games first.") }
            return Rule(.appsAndSupport, owner, .keepByDefault, "May include profiles, settings, or personal records. Keep separate from disposable caches.")
        }
        return Rule(.otherData, "Other files", .keepByDefault)
    }

    private static let toolchains = [("~/.cargo", "Rust & Cargo"), ("~/.rustup", "Rust & Cargo"),
                                     ("~/.nvm", "nvm"), ("~/.pyenv", "pyenv"), ("~/.gradle", "Gradle"), ("~/.bun", "Bun")]
    private static let vendors: [(String, [String])] = [
        ("Adobe", ["adobe"]), ("JetBrains", ["jetbrains", "intellij", "pycharm", "webstorm", "goland", "datagrip", "clion", "rider"]),
        ("Google & Chrome", ["google", "chrome", "chromium"]), ("VS Code", ["visual studio code", "vscode", "application support/code/"]),
        ("Cursor", ["cursor"]), ("Microsoft", ["microsoft", "onedrive", "office365"]), ("DaVinci Resolve", ["davinci", "blackmagic"]),
        ("Firefox", ["mozilla", "firefox"]), ("Logitech", ["logioptions", "logitech"])
    ] + ["Slack", "Discord", "Steam", "Zoom", "WhatsApp", "Autodesk", "Spotify",
         "Docker", "Claude", "Codex", "Parallels", "Dropbox"].map { ($0, [$0.lowercased()]) }

    private static func vendor(_ path: String) -> String? {
        vendors.first { $0.1.contains(where: path.contains) }?.0
    }
}

extension String {
    /// Match whole components, so e.g. ~/projects-old is outside a ~/projects budget.
    func under(_ roots: String...) -> Bool {
        roots.contains { self == $0 || hasPrefix($0 == "/" ? "/" : $0 + "/") }
    }
}
