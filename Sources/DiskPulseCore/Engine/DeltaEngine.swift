import Foundation

public struct TrendMetrics: Sendable {
    public let netChangeBytes: Int64
    public let hasHistory: Bool
    public let fastestGrowerName: String?
    public let fastestGrowerDeltaBytes: Int64
    public let estimatedRunwayDays: Double?
}

public enum DeltaEngine {
    public static func computeDeltas(
        current: [ClassifiedItem],
        baseline: [String: Int64],
        window: TimeWindow,
        omittedBytes: Int64? = nil,
        permissionLimitedPaths: [PermissionLimitedEntry] = [],
        includeUnchanged: Bool = true
    ) -> [DeltaEntry] {
        // No recorded baseline on first launch. Do not report the entire SSD as new growth.
        var missing = baseline
        var outside: Int64 = 0
        var result: [DeltaEntry] = []
        result.reserveCapacity(includeUnchanged ? current.count : 32)
        for item in current {
            let recorded = missing.removeValue(forKey: item.id)
            if omittedBytes != nil && recorded == nil { outside += item.allocatedBytes }
            let previous = recorded ?? (baseline.isEmpty || omittedBytes != nil ? item.allocatedBytes : 0)
            let delta = item.allocatedBytes - previous
            if includeUnchanged || delta != 0 {
                result.append(DeltaEntry(item: item, window: window, deltaBytes: delta, previousBytes: previous))
            }
        }
        // The tail has a known total but no individual history. Keep current
        // allocations on their real rows and expose only the aggregate change.
        if let omittedBytes, outside != omittedBytes {
            let item = ClassifiedItem(
                id: "history:outside-baseline", name: "Other changes outside the saved top 500",
                path: "History · other changes", allocatedBytes: 0, logicalBytes: 0,
                purpose: .unattributed, software: "Previous snapshot", location: "Previous snapshot",
                cleanup: .unclassified, volume: "Unknown",
                safetyNote: "Current allocations are listed on their individual rows.",
                apfsCaveat: "Only the combined allocation of smaller items was retained in this snapshot.",
                attribution: ProcessAttribution(confidence: .shortLivedUnknown, ownerLabel: "Previous snapshot"))
            result.append(DeltaEntry(item: item, window: window, deltaBytes: outside - omittedBytes, previousBytes: omittedBytes))
        }
        let limitedNormalized = permissionLimitedPaths.map { RuleEngine.normalizedPath($0.path).lowercased() }
        // A disappeared bucket offsets growth. Check whether it became permission-limited
        // (e.g. after a TCC/signing change) rather than actually deleted.
        for (id, previous) in missing where previous != 0 {
            let normalizedID = RuleEngine.normalizedPath(id).lowercased()
            let becameRestricted = !limitedNormalized.isEmpty && limitedNormalized.contains { limited in
                normalizedID == limited || normalizedID.under(limited) || limited.under(normalizedID)
            }
            let item = ClassifiedItem(
                id: id,
                name: (id as NSString).lastPathComponent,
                path: id,
                allocatedBytes: 0,
                logicalBytes: 0,
                purpose: becameRestricted ? .unattributed : .otherData,
                software: becameRestricted ? "Permission changed" : "Previous snapshot",
                location: becameRestricted ? "Coverage" : "Previous snapshot",
                cleanup: .unclassified,
                volume: "Unknown",
                safetyNote: becameRestricted
                    ? "This folder became unreadable since the baseline snapshot due to macOS folder permissions. It was not deleted — grant access in Coverage or reset the baseline."
                    : "Absent from the latest scan. A missing item does not confirm deletion.",
                apfsCaveat: becameRestricted
                    ? "Unreadable bytes moved into Data volume difference (Unattributed) rather than being freed."
                    : "A change in permissions or grouping can also account for this difference.",
                flags: becameRestricted ? [.permissionLimited] : [],
                attribution: ProcessAttribution(confidence: .shortLivedUnknown,
                                                ownerLabel: becameRestricted ? "Permission limited" : "Previous snapshot"))
            result.append(DeltaEntry(item: item, window: window, deltaBytes: -previous, previousBytes: previous))
        }
        return result.sorted {
            $0.deltaBytes.magnitude == $1.deltaBytes.magnitude ? $0.id < $1.id : $0.deltaBytes.magnitude > $1.deltaBytes.magnitude
        }
    }

    private static func key(_ item: ClassifiedItem, _ dimension: ExploreDimension) -> String {
        switch dimension {
        case .purpose: item.purpose.rawValue
        case .software: item.software
        case .location: item.location
        case .items: item.id
        case .cleanup: item.cleanup.rawValue
        case .volume: item.volume
        }
    }

    public static func filterItems(_ items: [ClassifiedItem], filters: [ExploreFilter], searchQuery: String) -> [ClassifiedItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            guard filters.allSatisfy({ key(item, $0.dimension) == $0.value }) else { return false }
            return query.isEmpty || [item.name, item.path, item.purpose.rawValue, item.software, item.location,
                                    item.cleanup.rawValue, item.volume, item.gitMetadata?.branchName ?? "",
                                    item.attribution.processName ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private static func dominantPurpose(_ items: [ClassifiedItem]) -> PurposeCategory {
        var sizes = [PurposeCategory: Int64]()
        for item in items { sizes[item.purpose, default: 0] += item.allocatedBytes }
        return sizes.max { $0.value == $1.value ? $0.key.rawValue > $1.key.rawValue : $0.value < $1.value }?.key ?? .otherData
    }

    public static func groupItems(_ changes: [DeltaEntry], dimension: ExploreDimension) -> [StorageGroup] {
        groupItems(changes.map(\.item), deltasById: Dictionary(changes.map { ($0.id, $0.deltaBytes) },
                                                              uniquingKeysWith: +), dimension: dimension)
    }

    public static func groupItems(_ items: [ClassifiedItem], deltasById: [String: Int64], dimension: ExploreDimension) -> [StorageGroup] {
        Dictionary(grouping: items) { key($0, dimension) }.map { label, members in
            var top: [ClassifiedItem] = []
            top.reserveCapacity(6)
            var allocated: Int64 = 0
            var delta: Int64 = 0
            for item in members {
                allocated += item.allocatedBytes
                delta += deltasById[item.id] ?? 0
                if top.count < 5 || item.allocatedBytes > top[top.count - 1].allocatedBytes
                    || (item.allocatedBytes == top[top.count - 1].allocatedBytes && item.id < top[top.count - 1].id) {
                    let pos = top.firstIndex {
                        item.allocatedBytes == $0.allocatedBytes ? item.id < $0.id : item.allocatedBytes > $0.allocatedBytes
                    } ?? top.endIndex
                    top.insert(item, at: pos)
                    if top.count > 5 { top.removeLast() }
                }
            }
            return StorageGroup(dimension: dimension, key: label, allocatedBytes: allocated,
                                deltaBytes: delta, itemCount: members.count,
                                dominantPurpose: dominantPurpose(members), topItems: top)
        }.sorted {
            $0.allocatedBytes == $1.allocatedBytes ? $0.key < $1.key : $0.allocatedBytes > $1.allocatedBytes
        }
    }

    public static func buildHierarchyTree(items: [ClassifiedItem], deltasById: [String: Int64]) -> [HierarchyTreeNode] {
        // Scanner rows are disjoint. A directory may have a residual allocation of its own
        // alongside individually measured children, so keep both on the same node.
        typealias Entry = (item: ClassifiedItem, parts: [String])
        func build(_ entries: [Entry], depth: Int, parent: String) -> [HierarchyTreeNode] {
            Dictionary(grouping: entries) { $0.parts[depth] }.map { part, rows in
                let path = parent.isEmpty ? part : parent + "/" + part
                let direct = rows.first { $0.parts.count == depth + 1 }?.item
                let descendants = rows.filter { $0.parts.count > depth + 1 }
                let children = descendants.isEmpty ? [] : build(descendants, depth: depth + 1, parent: path)
                return HierarchyTreeNode(
                    name: direct?.name ?? part, path: path,
                    allocatedBytes: rows.reduce(0) { $0 + $1.item.allocatedBytes },
                    deltaBytes: rows.reduce(0) { $0 + (deltasById[$1.item.id] ?? 0) },
                    purpose: dominantPurpose(rows.map(\.item)), item: direct, children: children)
            }.sorted {
                $0.allocatedBytes == $1.allocatedBytes ? $0.path < $1.path : $0.allocatedBytes > $1.allocatedBytes
            }
        }
        let entries: [Entry] = items.map { item in
            var parts = item.path.split(separator: "/").map(String.init)
            if parts.isEmpty { parts = [item.path] }
            else if item.path.hasPrefix("/") { parts[0] = "/" + parts[0] }
            return (item, parts)
        }
        return build(entries, depth: 0, parent: "")
    }

    public static func computeTrendMetrics(trendPoints: [TrendPoint], deltas7d: [DeltaEntry], strictFreeBytes: Int64,
                                           annotations: [TrendAnnotation] = [], asOf: Date? = nil) -> TrendMetrics {
        // After compaction an annotation may be the first or last APFS measurement
        // in the chart. Use that same interval for the seven-day net and runway.
        let lastPoll = trendPoints.max { $0.timestamp < $1.timestamp }
        let lastMark = annotations.lazy.filter { $0.usedBytes != nil }.max { $0.timestamp < $1.timestamp }
        let end = max(lastPoll?.timestamp ?? .distantPast, lastMark?.timestamp ?? .distantPast)
        let cutoff = (asOf ?? end).addingTimeInterval(-TimeWindow.d7.durationSeconds)
        var first = trendPoints.lazy.filter { $0.timestamp >= cutoff }.min { $0.timestamp < $1.timestamp }
            .map { (time: $0.timestamp, bytes: $0.usedBytes) }
        for mark in annotations where mark.timestamp >= cutoff && mark.timestamp < (first?.time ?? .distantFuture) {
            if let bytes = mark.usedBytes { first = (mark.timestamp, bytes) }
        }
        let latest = lastPoll?.timestamp == end ? lastPoll?.usedBytes : lastMark?.usedBytes
        let net = first.map { (latest ?? $0.bytes) - $0.bytes } ?? 0
        let elapsed = first.map { end.timeIntervalSince($0.time) } ?? 0
        let fastest = deltas7d.filter { $0.deltaBytes > 0 && $0.item.purpose != .unattributed }.max { $0.deltaBytes < $1.deltaBytes }
        let days = net > 0 && elapsed >= 6 * 3600 ? Double(max(0, strictFreeBytes)) / Double(net) * elapsed / 86_400 : nil
        return TrendMetrics(netChangeBytes: net, hasHistory: elapsed > 0, fastestGrowerName: fastest?.item.name,
                            fastestGrowerDeltaBytes: fastest?.deltaBytes ?? 0, estimatedRunwayDays: days)
    }

    public static func computeCoverage(container: APFSContainerSnapshot, items: [ClassifiedItem],
                                       permissionLimited: [PermissionLimitedEntry], datalessCount: Int,
                                       hardLinkSavedBytes: Int64, hasFDA: Bool, lastReconciledAt: Date?) -> CoverageReport {
        let used = container.capacityInUseBytes
        let attributed = items.reduce(Int64(0)) { $0 + ($1.purpose == .unattributed ? 0 : $1.allocatedBytes) }
        let gap = used - attributed
        return CoverageReport(hasFullDiskAccess: hasFDA, attributedFraction: used > 0 ? Double(attributed) / Double(used) : (attributed == 0 ? 1 : 0),
                              unattributedBytes: gap, permissionLimitedPaths: permissionLimited,
                              localSnapshotCount: container.localSnapshots.count, datalessPlaceholderCount: datalessCount,
                              hardLinkSavedBytes: hardLinkSavedBytes, lastReconciledAt: lastReconciledAt)
    }
}

/// Deterministic decimal-GB preview data. No telemetry, disk scans or Git reads.
public enum DiskPulseFixtures {
    private static func gb(_ value: Double) -> Int64 { Int64((value * 1e9).rounded()) }

    public static func container(now: Date = Date()) -> APFSContainerSnapshot {
        APFSContainerSnapshot(timestamp: now, containerReference: "disk3", capacityCeilingBytes: gb(1000.0),
                              capacityInUseBytes: gb(680.0), strictFreeBytes: gb(320.0), availableImportantBytes: gb(336.0),
                              volumes: [
                                .init(id: "disk3s5", name: "Data", role: "Data", mountPoint: "/System/Volumes/Data", capacityConsumedBytes: gb(636.0)),
                                .init(id: "disk3s1", name: "Macintosh HD", role: "System", mountPoint: "/", capacityConsumedBytes: gb(14.0), isSealed: true),
                                .init(id: "disk3s2", name: "Preboot", role: "Preboot", mountPoint: "/System/Volumes/Preboot", capacityConsumedBytes: gb(9.5)),
                                .init(id: "disk3s3", name: "Recovery", role: "Recovery", mountPoint: nil, capacityConsumedBytes: gb(1.5)),
                                .init(id: "disk3s6", name: "VM", role: "VM", mountPoint: "/System/Volumes/VM", capacityConsumedBytes: gb(11.2)),
                                .init(id: "disk3s7", name: "Nix Store", role: "None", mountPoint: "/nix", capacityConsumedBytes: gb(7.8))
                              ])
    }

    private static let docker = "~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
    private static let modelWeights = "~/.cache/huggingface/hub/models--demo--Llama-3-70B-GGUF"

    public static func items(now: Date = Date()) -> [ClassifiedItem] {
        let engine = RuleEngine(inspectGit: false)
        var records = [ClassifiedItem]()
        func add(_ path: String, _ size: Double, _ name: String, logical: Double? = nil, flags: APFSFlags = []) {
            let node = ScannedNode(path: path, displayName: name, allocatedBytes: gb(size), logicalBytes: gb(logical ?? size),
                                   isDirectory: path != docker, modifiedAt: now, flags: flags)
            let process = path == docker ? ProcessAttribution(confidence: .observedOpen, processName: "com.docker.virtualization",
                                                              ownerLabel: "Docker", observedAt: now) : nil
            records.append(engine.classify(node: node, observedProcess: process))
        }
        add(docker, 84.5, "Docker.raw", logical: 128)
        add("~/Library/Developer/Xcode/DerivedData", 22.0, "Xcode DerivedData")
        add("~/Developer/worktrees", 16.4, "Git worktrees", flags: .gitWorktree)
        add("/private/var/folders", 15.2, "macOS temporary folders")
        add("~/.cache/uv", 3.4, "uv cache")
        add("~/Library/pnpm/store", 12.6, "pnpm package store", flags: .hardLinked)
        add("~/projects/web-app", 24.8, "Web app workspace")
        add("~/projects/mobile-sdk", 18.2, "Mobile SDK")
        add("~/projects/cli-tools", 9.5, "CLI tools")
        add("~/workspace", 31.4, "Workspace · other")
        add("/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime", 9.0, "iOS simulator runtime")
        add("/opt/homebrew/Cellar", 11.4, "Homebrew packages")
        add("~/.rustup/toolchains", 5.2, "Rust toolchains")
        add("/Applications/Xcode.app", 12.5, "Xcode")
        add("/Library/Developer/CoreSimulator", 8.4, "CoreSimulator")
        add("/Applications/Adobe", 18.6, "Adobe apps")
        add("~/Library/Application Support/Google", 14.2, "Chrome profiles")
        add("/Applications/JetBrains", 11.8, "JetBrains IDEs")
        add("/Applications", 58.4, "Applications · other")
        add(modelWeights, 42.0, "Local LLM weights")
        add("~/Library/Application Support/Claude", 7.4, "Claude app data")
        add("~/.codex", 6.2, "Codex sessions")
        add("~/Pictures/Photos Library.photoslibrary", 46.0, "Photos Library")
        add("~/Movies/Exports", 18.5, "Video exports")
        add("~/Documents", 21.4, "Documents")
        add("~/Parallels/Linux Dev.pvm", 28.0, "Linux VM", logical: 64)
        add("/Library/Backblaze.bzpkg", 14.5, "Backblaze backup state")
        add("~/Library/CloudStorage/Dropbox", 16.0, "Dropbox local copies", logical: 112, flags: .datalessCloud)
        add("/private/var/db", 47.0, "macOS system data")
        records += container(now: now).volumes.filter { $0.role != "Data" }.map(engine.classifyVolume)
        records.append(engine.makeReconciliationItem(unattributedBytes: gb(1.5)))
        return records
    }

    public static func deltas(window: TimeWindow, now: Date = Date()) -> [DeltaEntry] {
        let changes: [String: [TimeWindow: Double]] = [
            docker: [.m15: 2.1, .h1: 5.8, .h2: 9.4, .h24: 14.8, .d7: 24.5],
            "~/Library/Developer/Xcode/DerivedData": [.m15: 0.6, .h1: 1.8, .h2: 3.2, .h24: 5.4, .d7: 8.2],
            "~/Developer/worktrees": [.m15: 0.4, .h1: 1.2, .h2: 2.4, .h24: -18.5, .d7: -14.2],
            "~/.cache/uv": [.m15: 0.2, .h1: 0.5, .h2: 1.1, .h24: 1.4, .d7: 1.8],
            "/private/var/folders": [.h24: 1.5, .d7: 2.9],
            "volume:disk3s6": [.h2: 0.4, .h24: 1.8, .d7: 1.1],
            "~/Library/pnpm/store": [.h2: -0.1, .h24: 0.4, .d7: 1.6],
            "~/workspace": [.h24: -12.4, .d7: -8.2, .d30: 6.5],
            "/opt/homebrew/Cellar": [.h24: 0.2, .d7: 1.2],
            "/Applications": [.h24: 0.3, .d7: 2.0, .d30: 18.0],
            modelWeights: [.d7: 42.0],
            "~/.codex": [.h24: 0.4, .d7: 1.8],
            "~/Pictures/Photos Library.photoslibrary": [.h24: 0.2, .d7: 1.1],
            "~/Parallels/Linux Dev.pvm": [.d7: 0.5],
            "~/Library/CloudStorage/Dropbox": [.h24: 0.1, .d7: -0.3]
        ]
        let records = items(now: now)
        let baseline = Dictionary(uniqueKeysWithValues: records.map { item in
            let values = changes[item.id] ?? [:]
            let change = values[window] ?? (window == .d30 ? values[.d7] ?? 0 : 0)
            return (item.id, item.allocatedBytes - gb(change))
        })
        return DeltaEngine.computeDeltas(current: records, baseline: baseline, window: window)
    }

    public static func trendPoints(now: Date = Date()) -> [TrendPoint] {
        let anchors: [(hours: Double, used: Double)] = [
            (720, 610), (480, 645), (300, 632), (168, 656.6), (110, 650), (109, 692),
            (72, 694), (24, 706), (12, 712), (6, 720), (5.75, 678), (3, 665),
            (2, 665.6), (1, 672), (0.25, 677), (0, 680.0)
        ]
        func point(_ hours: Double, _ used: Double) -> TrendPoint {
            TrendPoint(timestamp: now.addingTimeInterval(-hours * 3600), usedBytes: gb(used),
                       strictFreeBytes: gb(1000.0 - used), availableImportantBytes: gb(1016.0 - used),
                       vmSwapBytes: gb(hours >= 2 ? 10.8 : 11.2))
        }
        var points = [TrendPoint]()
        for (a, b) in zip(anchors, anchors.dropFirst()) {
            let count = max(1, Int((a.hours - b.hours) / (a.hours > 24 ? 3 : 0.25)))
            for index in 0..<count {
                let f = Double(index) / Double(count)
                let variation = sin(f * .pi * 4) * min(1.5, Double(count) / 20)
                points.append(point(a.hours + (b.hours - a.hours) * f, a.used + (b.used - a.used) * f + variation))
            }
        }
        points.append(point(0, 680.0))
        return points
    }

    public static func annotations(now: Date = Date()) -> [TrendAnnotation] {
        [
            .init(id: "llm", timestamp: now.addingTimeInterval(-109 * 3600), label: "Local LLM download", deltaBytes: gb(42.0), isPositiveGrowth: true),
            .init(id: "cleanup", timestamp: now.addingTimeInterval(-5.75 * 3600), label: "Worktree & build cleanup", deltaBytes: gb(-42.0), isPositiveGrowth: false),
            .init(id: "build", timestamp: now, label: "Docker builds & DerivedData", deltaBytes: gb(14.4), isPositiveGrowth: true)
        ]
    }

    public static func coverage(now: Date = Date()) -> CoverageReport {
        DeltaEngine.computeCoverage(container: container(now: now), items: items(now: now),
            permissionLimited: ["~/Library/Mail", "~/Library/Messages"].map {
                PermissionLimitedEntry(path: $0, errnoCode: EPERM, isLikelyFDAFixable: true)
            }, datalessCount: 8420, hardLinkSavedBytes: gb(5.4), hasFDA: false, lastReconciledAt: now)
    }
}
