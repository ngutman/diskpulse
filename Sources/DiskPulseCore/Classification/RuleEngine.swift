import Foundation
import Darwin

public final class RuleEngine: RuleClassifying, Sendable {
    private let home: String
    private let inspectGit: Bool

    public init(homeDirectory: String = NSHomeDirectory(), enableGitContentInspection: Bool = false) {
        home = homeDirectory
        inspectGit = enableGitContentInspection
    }

    public convenience init(homeDirectory: String = NSHomeDirectory(), inspectGit: Bool) {
        self.init(homeDirectory: homeDirectory, enableGitContentInspection: inspectGit)
    }

    /// Compare the same paths whether reported from the Data mount or the synthetic root.
    static func normalizedPath(_ path: String, home: String = NSHomeDirectory()) -> String {
        var value = path
        let data = "/System/Volumes/Data"
        if value.under(data) { value.removeFirst(data.count) }
        while value.count > 1 && value.last == "/" { value.removeLast() }
        if value.under(home) { return "~" + value.dropFirst(home.count) }
        return value.isEmpty ? "/" : value
    }

    public func classify(node: ScannedNode, observedProcess: ProcessAttribution? = nil) -> ClassifiedItem {
        let path = Self.normalizedPath(node.path, home: home)
        // Keep other users' IDs distinct even when using the same home-relative rules.
        var rulePath = path
        if path.hasPrefix("/Users/"), let user = path.dropFirst(7).split(separator: "/").first, user != "Shared" {
            rulePath = "~" + path.dropFirst(7 + user.count)
        }
        let rule = DefaultRulePack.match(rulePath)
        var flags = node.flags.union(rule.flags)
        if node.datalessPlaceholderCount > 0 { flags.insert(.datalessCloud) }
        var git: GitWorktreeMetadata?
        if inspectGit, node.isDirectory, rule.cleanup == .reviewProjects, !flags.contains(.datalessCloud) {
            git = detectGitWorktreeMetadata(at: node.path)
            if git?.isLinkedWorktree == true { flags.insert(.gitWorktree) }
        }

        var notes = [rule.caveat].filter { !$0.isEmpty }
        if flags.contains(.cloneHeavy), !rule.flags.contains(.cloneHeavy) { notes.append(DefaultRulePack.shared) }
        if flags.contains(.sparse), !rule.flags.contains(.sparse) { notes.append("Sparse files can allocate fewer blocks than their logical size.") }
        if flags.contains(.hardLinked) { notes.append("Hard links share storage until the last link is removed.") }
        if flags.contains(.datalessCloud), rule.caveat.isEmpty { notes.append("Dataless cloud files may have no locally allocated blocks.") }
        if flags.contains(.permissionLimited) { notes.append("Some contents could not be measured.") }
        if flags.contains(.snapshotPinnedRisk) { notes.append("Snapshots may retain blocks after removal.") }

        let friendlyName = Self.friendlyDisplayName(for: node, rulePath: rulePath)
        return ClassifiedItem(
            id: node.path, name: friendlyName, path: node.path, allocatedBytes: node.allocatedBytes,
            logicalBytes: node.logicalBytes, purpose: rule.purpose, software: rule.software,
            location: DefaultRulePack.location(for: rulePath.lowercased()), cleanup: rule.cleanup,
            volume: node.volumeName, safetyNote: rule.note, apfsCaveat: notes.joined(separator: " "), flags: flags,
            attribution: observedProcess ?? ProcessAttribution(confidence: .pathOwner, ownerLabel: rule.software),
            gitMetadata: git, modifiedAt: node.modifiedAt, isRemainder: node.displayName.hasSuffix(" · other"),
            isDirectory: node.isDirectory)
    }

    public func classifyVolume(_ volume: APFSVolumeInfo) -> ClassifiedItem {
        let nix = volume.name == "Nix Store" || volume.mountPoint == "/nix"
        let swap = volume.role == "VM" || volume.name == "VM"
        let rule = nix ? DefaultRulePack.nix : DefaultRulePack.system
        return ClassifiedItem(
            id: "volume:\(volume.id)", name: swap ? "APFS · VM (Swap)" : volume.name,
            path: "APFS · \(volume.name)", allocatedBytes: volume.capacityConsumedBytes,
            logicalBytes: volume.capacityConsumedBytes, purpose: rule.purpose, software: rule.software,
            location: "Other APFS volumes", cleanup: rule.cleanup, volume: volume.name,
            safetyNote: swap ? "Virtual memory managed by macOS. Separate from Docker and Parallels disks." : rule.note,
            apfsCaveat: volume.isSealed ? "Sealed macOS system volume." : "APFS volumes share the container's free space.",
            attribution: ProcessAttribution(confidence: .volumeTelemetry, ownerLabel: volume.name))
    }

    public func makeReconciliationItem(unattributedBytes: Int64) -> ClassifiedItem {
        let overlap = unattributedBytes < 0
        return ClassifiedItem(
            id: "reconciliation:data", name: overlap ? "APFS shared-block overlap" : "Data volume difference", path: "Data · reconciliation",
            allocatedBytes: unattributedBytes, logicalBytes: unattributedBytes, purpose: .unattributed, software: "Unattributed",
            location: "Unattributed", cleanup: .unclassified, volume: "Data",
            safetyNote: CleanupTier.unclassified.defaultGuidance,
            apfsCaveat: overlap
                ? "File allocations exceed physical container usage. APFS clones and hard links can share blocks, so these bytes are not separately recoverable."
                : "Difference between APFS usage and readable totals, including protected paths, snapshots and filesystem accounting.",
            attribution: ProcessAttribution(confidence: .volumeTelemetry, ownerLabel: "APFS"), isRemainder: true)
    }

    public func detectGitWorktreeMetadata(at path: String) -> GitWorktreeMetadata? {
        Self.detectGitWorktreeMetadata(at: path.under("~") ? home + path.dropFirst() : path)
    }

    private static func friendlyDisplayName(for node: ScannedNode, rulePath: String) -> String {
        let lower = rulePath.lowercased()
        if lower.hasSuffix("/docker.raw") { return "Docker virtual disk" }
        if lower.hasSuffix(".photoslibrary") { return "Photos Library" }
        let parts = rulePath.split(separator: "/")
        if let pvm = parts.first(where: { $0.lowercased().hasSuffix(".pvm") }), lower.hasSuffix(".hds") {
            return "\(pvm.dropLast(4)) · Parallels disk"
        }
        if let model = parts.first(where: { $0.hasPrefix("models--") }),
           let blobIdx = parts.firstIndex(of: "blobs"), blobIdx + 1 < parts.count {
            let clean = model.dropFirst("models--".count).split(separator: "--").last.map(String.init) ?? String(model)
            return "\(clean) · weights"
        }
        return node.displayName
    }

    public static func detectGitWorktreeMetadata(at path: String) -> GitWorktreeMetadata? {
        let root = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let marker = root.appendingPathComponent(".git", isDirectory: false)
        var info = stat()
        guard lstat(marker.path, &info) == 0 else { return nil }
        let linked = info.st_mode & S_IFMT == S_IFREG
        let git: URL
        if linked {
            guard let line = readMetadata(marker), line.hasPrefix("gitdir:") else { return nil }
            let directory = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
            guard !directory.isEmpty else { return nil }
            git = URL(fileURLWithPath: directory, isDirectory: true, relativeTo: root).standardizedFileURL
        } else {
            guard info.st_mode & S_IFMT == S_IFDIR else { return nil }
            git = marker
        }
        guard let head = readMetadata(git.appendingPathComponent("HEAD", isDirectory: false)) else { return nil }
        let prefix = "ref: refs/heads/"
        if head.hasPrefix(prefix), head.count > prefix.count {
            return GitWorktreeMetadata(branchName: String(head.dropFirst(prefix.count)), headShortSHA: nil, isLinkedWorktree: linked)
        }
        guard (7...64).contains(head.count), head.allSatisfy(\.isHexDigit) else { return nil }
        return GitWorktreeMetadata(branchName: nil, headShortSHA: String(head.prefix(7)), isLinkedWorktree: linked)
    }

    // Git pointers can refer outside the project. Skip placeholders, symlinks, devices and oversized files.
    private static func readMetadata(_ file: URL) -> String? {
        let path = file.path
        var info = stat()
        guard !path.contains("/Library/CloudStorage/"), !path.contains("/Library/Mobile Documents/"),
              lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0,
              (1...8192).contains(info.st_size) else { return nil }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard read(fd, &bytes, bytes.count) == bytes.count else { return nil }
        return String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
