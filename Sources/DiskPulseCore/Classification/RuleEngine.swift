import Darwin
import DiskPulseBloodC
import Foundation

/// Path classification engine backed by BloodCore (`BloodCore/src/rules.blood`).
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
        let req = BloodClassifyRequestDTO(
            path: node.path,
            display_name: node.displayName,
            node_flags: node.flags.rawValue,
            dataless_count: Int64(node.datalessPlaceholderCount),
            home: home
        )
        let res: BloodClassifyResultDTO
        do {
            res = try BloodRuntime.invokeJSON(req) { ptr, len, outLen in
                dp_blood_classify_node_json(ptr, len, outLen)
            }
        } catch {
            return fallbackUnclassified(node: node, observedProcess: observedProcess)
        }
        return materialize(node: node, res: res, observedProcess: observedProcess)
    }

    public func classifyBatch(_ nodes: [ScannedNode]) -> [ClassifiedItem] {
        guard !nodes.isEmpty else { return [] }
        let reqs = nodes.map {
            BloodClassifyRequestDTO(
                path: $0.path,
                display_name: $0.displayName,
                node_flags: $0.flags.rawValue,
                dataless_count: Int64($0.datalessPlaceholderCount),
                home: home
            )
        }
        guard let results: [BloodClassifyResultDTO] = try? BloodRuntime.invokeJSON(reqs, call: { ptr, len, outLen in
            dp_blood_classify_batch_json(ptr, len, outLen)
        }), results.count == nodes.count else {
            return nodes.map { classify(node: $0, observedProcess: nil) }
        }
        return zip(nodes, results).map { materialize(node: $0, res: $1, observedProcess: nil) }
    }

    private func materialize(
        node: ScannedNode,
        res: BloodClassifyResultDTO,
        observedProcess: ProcessAttribution?
    ) -> ClassifiedItem {
        let purpose = PurposeCategory(rawValue: res.purpose) ?? .otherData
        let cleanup = CleanupTier(rawValue: res.cleanup) ?? .keepByDefault
        var flags = APFSFlags(rawValue: res.flags)
        var git: GitWorktreeMetadata?
        if inspectGit, node.isDirectory, cleanup == .reviewProjects, !flags.contains(.datalessCloud) {
            git = detectGitWorktreeMetadata(at: node.path)
            if git?.isLinkedWorktree == true { flags.insert(.gitWorktree) }
        }
        return ClassifiedItem(
            id: res.id,
            name: res.name,
            path: res.path,
            allocatedBytes: node.allocatedBytes,
            logicalBytes: node.logicalBytes,
            purpose: purpose,
            software: res.software,
            location: res.location,
            cleanup: cleanup,
            volume: node.volumeName,
            safetyNote: res.safety_note,
            apfsCaveat: res.apfs_caveat,
            flags: flags,
            attribution: observedProcess ?? ProcessAttribution(confidence: .pathOwner, ownerLabel: res.software),
            gitMetadata: git,
            modifiedAt: node.modifiedAt,
            isRemainder: res.is_remainder,
            isDirectory: node.isDirectory
        )
    }

    private func fallbackUnclassified(node: ScannedNode, observedProcess: ProcessAttribution?) -> ClassifiedItem {
        ClassifiedItem(
            id: node.path,
            name: node.displayName,
            path: node.path,
            allocatedBytes: node.allocatedBytes,
            logicalBytes: node.logicalBytes,
            purpose: .otherData,
            software: "Other files",
            location: "Other data paths",
            cleanup: .keepByDefault,
            volume: node.volumeName,
            safetyNote: CleanupTier.keepByDefault.defaultGuidance,
            apfsCaveat: "",
            flags: node.flags,
            attribution: observedProcess ?? ProcessAttribution(confidence: .pathOwner, ownerLabel: "Other files"),
            gitMetadata: nil,
            modifiedAt: node.modifiedAt,
            isRemainder: node.displayName.hasSuffix(" · other"),
            isDirectory: node.isDirectory
        )
    }

    public func classifyVolume(_ volume: APFSVolumeInfo) -> ClassifiedItem {
        let nix = volume.name == "Nix Store" || volume.mountPoint == "/nix"
        let swap = volume.role == "VM" || volume.name == "VM"
        let purpose: PurposeCategory = nix ? .development : .systemAndCaches
        let software = nix ? "Nix" : "macOS & services"
        let cleanup: CleanupTier = nix ? .manageInApp : .systemManaged
        let safetyNote = swap
            ? "Virtual memory managed by macOS. Separate from Docker and Parallels disks."
            : (nix ? "Review generations and dependencies through Nix. Never remove store paths by hand." : cleanup.defaultGuidance)
        return ClassifiedItem(
            id: "volume:\(volume.id)",
            name: swap ? "APFS · VM (Swap)" : volume.name,
            path: "APFS · \(volume.name)",
            allocatedBytes: volume.capacityConsumedBytes,
            logicalBytes: volume.capacityConsumedBytes,
            purpose: purpose,
            software: software,
            location: "Other APFS volumes",
            cleanup: cleanup,
            volume: volume.name,
            safetyNote: safetyNote,
            apfsCaveat: volume.isSealed ? "Sealed macOS system volume." : "APFS volumes share the container's free space.",
            attribution: ProcessAttribution(confidence: .volumeTelemetry, ownerLabel: volume.name)
        )
    }

    public func makeReconciliationItem(unattributedBytes: Int64) -> ClassifiedItem {
        let overlap = unattributedBytes < 0
        return ClassifiedItem(
            id: "reconciliation:data",
            name: overlap ? "APFS shared-block overlap" : "Data volume difference",
            path: "Data · reconciliation",
            allocatedBytes: unattributedBytes,
            logicalBytes: unattributedBytes,
            purpose: .unattributed,
            software: "Unattributed",
            location: "Unattributed",
            cleanup: .unclassified,
            volume: "Data",
            safetyNote: CleanupTier.unclassified.defaultGuidance,
            apfsCaveat: overlap
                ? "File allocations exceed physical container usage. APFS clones and hard links can share blocks, so these bytes are not separately recoverable."
                : "Difference between APFS usage and readable totals, including protected paths, snapshots and filesystem accounting.",
            attribution: ProcessAttribution(confidence: .volumeTelemetry, ownerLabel: "APFS"),
            isRemainder: true
        )
    }

    public func detectGitWorktreeMetadata(at path: String) -> GitWorktreeMetadata? {
        Self.detectGitWorktreeMetadata(at: path.under("~") ? home + path.dropFirst() : path)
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

private struct BloodClassifyRequestDTO: Encodable {
    let path: String
    let display_name: String
    let node_flags: UInt32
    let dataless_count: Int64
    let home: String
}

private struct BloodClassifyResultDTO: Decodable {
    let id: String
    let name: String
    let path: String
    let purpose: String
    let software: String
    let location: String
    let cleanup: String
    let safety_note: String
    let apfs_caveat: String
    let flags: UInt32
    let is_remainder: Bool
}

extension String {
    /// Match whole components, so e.g. ~/projects-old is outside a ~/projects budget.
    func under(_ roots: String...) -> Bool {
        roots.contains { self == $0 || hasPrefix($0 == "/" ? "/" : $0 + "/") }
    }
}
