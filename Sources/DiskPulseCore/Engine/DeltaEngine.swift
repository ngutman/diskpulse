import DiskPulseBloodC
import Foundation

public struct TrendNetChange: Equatable, Sendable {
    public let baselineBytes: Int64
    public let latestBytes: Int64
    public let deltaBytes: Int64
    public let start: Date
    public let end: Date
    public var elapsed: TimeInterval { max(0, end.timeIntervalSince(start)) }

    public init(baselineBytes: Int64, latestBytes: Int64, start: Date, end: Date) {
        self.baselineBytes = baselineBytes
        self.latestBytes = latestBytes
        self.deltaBytes = latestBytes - baselineBytes
        self.start = start
        self.end = end
    }
}

public struct TrendMetrics: Sendable {
    public let netChangeBytes: Int64
    public let hasHistory: Bool
    public let fastestGrowerName: String?
    public let fastestGrowerDeltaBytes: Int64
    public let estimatedRunwayDays: Double?
}

public enum DeltaEngine {
    private struct BloodDeltaReq: Encodable {
        struct Item: Encodable { let id: String; let allocated_bytes: Int64 }
        struct Base: Encodable { let id: String; let bytes: Int64 }
        let current: [Item]
        let baseline: [Base]
        let has_omitted: Bool
        let omitted_bytes: Int64
        let has_baseline_cutoff: Bool
        let baseline_cutoff: Int64
        let permission_limited_paths: [String]
        let home: String
        let include_unchanged: Bool
    }

    private struct BloodDeltaOut: Decodable {
        let id: String
        let delta_bytes: Int64
        let previous_bytes: Int64
        let is_missing: Bool
        let became_restricted: Bool
        let is_estimated: Bool
    }

    static let opaquePackageSuffixes = [
        ".app", ".framework", ".photoslibrary", ".xcodeproj", ".xcarchive",
        ".bundle", ".kext", ".plugin", ".pvm", ".vmwarevm", ".sparsebundle"
    ]

    static func isOpaquePackageName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return opaquePackageSuffixes.contains { lower.hasSuffix($0) }
    }

    private static func normalizedForComparison(_ path: String, home: String) -> String {
        var value = path
        if value == "~" { value = home }
        else if value.hasPrefix("~/") { value = home + String(value.dropFirst()) }
        if value.hasPrefix("/System/Volumes/Data/") {
            value = String(value.dropFirst("/System/Volumes/Data".count))
        } else if value == "/System/Volumes/Data" {
            value = "/"
        }
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value.lowercased()
    }

    private static func isUnder(_ path: String, _ ancestor: String) -> Bool {
        path == ancestor || (ancestor == "/" ? path.hasPrefix("/") : path.hasPrefix(ancestor + "/"))
    }

    private static func lastPathComponentFast(_ path: String) -> Substring {
        let utf8 = path.utf8
        guard let slash = utf8.lastIndex(of: UInt8(ascii: "/")) else { return path[...] }
        let after = utf8.index(after: slash)
        return path[after...]
    }

    private static func parentPathFast(_ path: Substring) -> Substring? {
        let utf8 = path.utf8
        guard let slash = utf8.lastIndex(of: UInt8(ascii: "/")), slash > utf8.startIndex else { return nil }
        return path[..<slash]
    }

    /// Reconciles historical baseline descendants (e.g. `.../Foo.app.bundle/Contents/Frameworks/Bar.framework`)
    /// into a current whole-package row (`.../Foo.app.bundle`) when scanner granularity changed across snapshots.
    private static func reconcileOpaquePackageBaseline(
        current: [ClassifiedItem],
        baseline: [String: Int64],
        permissionLimitedPaths: [PermissionLimitedEntry],
        home: String
    ) -> [String: Int64] {
        guard !baseline.isEmpty, !current.isEmpty else { return baseline }
        let currentIds = Set(current.map(\.id))

        // Fast exit: only missing baseline entries can ever roll up into a current package.
        let missingBaseline = baseline.filter { !currentIds.contains($0.key) }
        guard !missingBaseline.isEmpty else { return baseline }

        var candidateIds = Set<String>()
        for item in current {
            guard item.isDirectory != false,
                  !item.isRemainder,
                  item.purpose != .unattributed,
                  item.id.hasPrefix("/") || item.id.hasPrefix("~/"),
                  isOpaquePackageName(String(lastPathComponentFast(item.id))) else { continue }
            candidateIds.insert(item.id)
        }
        guard !candidateIds.isEmpty else { return baseline }

        // First match only the <=500 missing baseline entries to candidate packages (O(|baseline| * depth)).
        let limitedNorm = permissionLimitedPaths.map { normalizedForComparison($0.path, home: home) }
        var provisionalMatch: [String: String] = [:]
        var matchedPackages = Set<String>()

        for baseId in missingBaseline.keys {
            if !limitedNorm.isEmpty {
                let normBase = normalizedForComparison(baseId, home: home)
                if limitedNorm.contains(where: { isUnder(normBase, $0) || isUnder($0, normBase) }) {
                    continue
                }
            }
            var cur: Substring = baseId[...]
            while let parent = parentPathFast(cur) {
                if parent == "~" { break }
                let parentStr = String(parent)
                if candidateIds.contains(parentStr) {
                    provisionalMatch[baseId] = parentStr
                    matchedPackages.insert(parentStr)
                    break
                }
                cur = parent
            }
        }
        guard !matchedPackages.isEmpty else { return baseline }

        // Only check whether the few matched packages have separately represented descendants in current.
        let prefixes = matchedPackages.map { ($0, $0 + "/") }
        var disqualified = Set<String>()
        for id in currentIds where !matchedPackages.contains(id) {
            for (pkg, prefix) in prefixes where !disqualified.contains(pkg) && id.hasPrefix(prefix) {
                disqualified.insert(pkg)
            }
            if disqualified.count == matchedPackages.count { return baseline }
        }

        var reconciled: [String: Int64] = [:]
        reconciled.reserveCapacity(baseline.count)
        for (baseId, baseBytes) in baseline {
            if let pkg = provisionalMatch[baseId], !disqualified.contains(pkg) {
                reconciled[pkg, default: 0] += baseBytes
            } else {
                reconciled[baseId, default: 0] += baseBytes
            }
        }
        return reconciled
    }

    public static func computeDeltas(
        current: [ClassifiedItem],
        baseline: [String: Int64],
        window: TimeWindow,
        omittedBytes: Int64? = nil,
        permissionLimitedPaths: [PermissionLimitedEntry] = [],
        includeUnchanged: Bool = true
    ) -> [DeltaEntry] {
        let home = NSHomeDirectory()
        // Compute truncated-baseline cutoff from the ORIGINAL retained baseline before any package rollup.
        let originalCutoff: Int64? = omittedBytes == nil ? nil : baseline.compactMap { id, bytes -> Int64? in
            bytes >= 0 && !id.hasPrefix("reconciliation:") ? bytes : nil
        }.min()
        let effectiveBaseline = reconcileOpaquePackageBaseline(
            current: current,
            baseline: baseline,
            permissionLimitedPaths: permissionLimitedPaths,
            home: home
        )
        let req = BloodDeltaReq(
            current: current.map { .init(id: $0.id, allocated_bytes: $0.allocatedBytes) },
            baseline: effectiveBaseline.map { .init(id: $0.key, bytes: $0.value) },
            has_omitted: omittedBytes != nil,
            omitted_bytes: omittedBytes ?? 0,
            has_baseline_cutoff: originalCutoff != nil,
            baseline_cutoff: originalCutoff ?? 0,
            permission_limited_paths: permissionLimitedPaths.map(\.path),
            home: home,
            include_unchanged: includeUnchanged
        )
        let rows: [BloodDeltaOut] = (try? BloodRuntime.invokeJSON(req) { ptr, len, outLen in
            dp_blood_compute_deltas_json(ptr, len, outLen)
        }) ?? []

        let itemsById = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.map { row in
            if let existing = itemsById[row.id] {
                return DeltaEntry(item: existing, window: window, deltaBytes: row.delta_bytes,
                                  previousBytes: row.previous_bytes, isEstimated: row.is_estimated)
            }
            if row.id == "history:outside-baseline" {
                let item = ClassifiedItem(
                    id: row.id, name: "Other changes outside the saved top 500",
                    path: "History · other changes", allocatedBytes: 0, logicalBytes: 0,
                    purpose: .unattributed, software: "Previous snapshot", location: "Previous snapshot",
                    cleanup: .unclassified, volume: "Unknown",
                    safetyNote: "Current allocations are listed on their individual rows.",
                    apfsCaveat: "Only the combined allocation of smaller items was retained in this snapshot.",
                    attribution: ProcessAttribution(confidence: .shortLivedUnknown, ownerLabel: "Previous snapshot"))
                return DeltaEntry(item: item, window: window, deltaBytes: row.delta_bytes, previousBytes: row.previous_bytes)
            }
            let restricted = row.became_restricted
            let item = ClassifiedItem(
                id: row.id,
                name: (row.id as NSString).lastPathComponent,
                path: row.id,
                allocatedBytes: 0,
                logicalBytes: 0,
                purpose: restricted ? .unattributed : .otherData,
                software: restricted ? "Permission changed" : "Not in latest scan",
                location: restricted ? "Coverage" : "Previous snapshot",
                cleanup: .unclassified,
                volume: "Unknown",
                safetyNote: restricted
                    ? "This folder became unreadable since the baseline snapshot due to macOS folder permissions. It was not deleted — grant access in Coverage or reset the baseline."
                    : "Absent from the latest scan. A missing item does not confirm deletion.",
                apfsCaveat: restricted
                    ? "Unreadable bytes moved into Data volume difference (Unattributed) rather than being freed."
                    : "A change in permissions or grouping can also account for this difference.",
                flags: restricted ? [.permissionLimited] : [],
                attribution: ProcessAttribution(confidence: .shortLivedUnknown,
                                                ownerLabel: restricted ? "Permission limited" : "Previous snapshot"))
            return DeltaEntry(item: item, window: window, deltaBytes: row.delta_bytes, previousBytes: row.previous_bytes,
                              isAbsentFromLatestScan: !restricted)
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

    /// Single source of truth for container net usage change over `[cutoff, asOf]`.
    /// Anchors the start to the median of readings in a short opening slice so a brief
    /// spike at the window boundary does not flip the delta, while keeping the end at
    /// the latest reading so real recent changes appear immediately.
    public static func computeNetChange(trendPoints: [TrendPoint], annotations: [TrendAnnotation] = [],
                                        since cutoff: Date, asOf: Date? = nil,
                                        openingSliceSeconds: TimeInterval? = nil) -> TrendNetChange? {
        var samples = trendPoints.filter { $0.timestamp >= cutoff }
            .map { (timestamp: $0.timestamp, bytes: $0.usedBytes) }
        samples.sort { $0.timestamp < $1.timestamp }
        var readings: [(timestamp: Date, bytes: Int64)] = []
        readings.reserveCapacity(samples.count)
        for sample in samples {
            if let last = readings.last, last.timestamp == sample.timestamp {
                readings[readings.count - 1] = sample
            } else {
                readings.append(sample)
            }
        }
        // Merge compacted annotation readings that no longer have a matching volume poll.
        let pollTimestamps = readings.map(\.timestamp)
        var extras: [(timestamp: Date, bytes: Int64)] = []
        for mark in annotations where mark.timestamp >= cutoff {
            guard let bytes = mark.usedBytes else { continue }
            if !hasExactSample(near: mark.timestamp, in: pollTimestamps) {
                extras.append((mark.timestamp, bytes))
            }
        }
        if !extras.isEmpty {
            readings.append(contentsOf: extras)
            readings.sort { $0.timestamp < $1.timestamp }
        }
        guard readings.count >= 2, let first = readings.first, let last = readings.last else { return nil }
        let elapsed = last.timestamp.timeIntervalSince(first.timestamp)
        guard elapsed > 0 else { return nil }

        let span = max(elapsed, (asOf ?? last.timestamp).timeIntervalSince(cutoff))
        let slice = min(openingSliceSeconds ?? defaultOpeningSlice(forSpan: span), elapsed * 0.25)
        let sliceEnd = first.timestamp.addingTimeInterval(slice)
        let opening = readings.dropLast().prefix { $0.timestamp <= sliceEnd }
        let baseline: Int64
        if opening.count >= 3 {
            let sorted = opening.map(\.bytes).sorted()
            let mid = sorted.count / 2
            baseline = sorted.count.isMultiple(of: 2)
                ? sorted[mid - 1] + (sorted[mid] - sorted[mid - 1]) / 2
                : sorted[mid]
        } else {
            baseline = first.bytes
        }
        return TrendNetChange(baselineBytes: baseline, latestBytes: last.bytes,
                              start: first.timestamp, end: last.timestamp)
    }

    private static func defaultOpeningSlice(forSpan span: TimeInterval) -> TimeInterval {
        switch span {
        case (14 * 86_400)...: return 4 * 3600
        case (3 * 86_400)...:  return 3600
        case (6 * 3600)...:    return 900
        case 3600...:          return 300
        default:               return 120
        }
    }

    private static func hasExactSample(near target: Date, in sorted: [Date]) -> Bool {
        guard !sorted.isEmpty else { return false }
        var low = 0, high = sorted.count
        while low < high {
            let mid = low + (high - low) / 2
            if sorted[mid] < target { low = mid + 1 } else { high = mid }
        }
        if low < sorted.count, abs(sorted[low].timeIntervalSince(target)) < 0.001 { return true }
        if low > 0, abs(sorted[low - 1].timeIntervalSince(target)) < 0.001 { return true }
        return false
    }

    public static func computeTrendMetrics(trendPoints: [TrendPoint], deltas7d: [DeltaEntry], strictFreeBytes: Int64,
                                           annotations: [TrendAnnotation] = [], asOf: Date? = nil) -> TrendMetrics {
        let lastPoll = trendPoints.max { $0.timestamp < $1.timestamp }?.timestamp
        let lastMark = annotations.lazy.filter { $0.usedBytes != nil }.max { $0.timestamp < $1.timestamp }?.timestamp
        let reference = asOf ?? max(lastPoll ?? .distantPast, lastMark ?? .distantPast)
        let cutoff = reference.addingTimeInterval(-TimeWindow.d7.durationSeconds)
        let change = computeNetChange(trendPoints: trendPoints, annotations: annotations,
                                      since: cutoff, asOf: reference)
        let net = change?.deltaBytes ?? 0
        let elapsed = change?.elapsed ?? 0
        let fastest = deltas7d.filter { $0.deltaBytes > 0 && $0.item.purpose != .unattributed }.max { $0.deltaBytes < $1.deltaBytes }
        let days = net > 0 && elapsed >= 6 * 3600 ? Double(max(0, strictFreeBytes)) / Double(net) * elapsed / 86_400 : nil
        return TrendMetrics(netChangeBytes: net, hasHistory: change != nil, fastestGrowerName: fastest?.item.name,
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
