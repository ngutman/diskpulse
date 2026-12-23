import DiskPulseBloodC
import DiskPulseCore
import Foundation

public enum BloodRuntime {
    public static var coreVersion: UInt32 {
        withThread { dp_blood_core_version() }
    }

    @inline(__always)
    public static func withThread<T>(_ body: () -> T) -> T {
        _ = blood_thread_enter()
        defer { blood_thread_leave() }
        return body()
    }

    static func invokeJSON<Req: Encodable, Res: Decodable>(
        _ request: Req,
        call: (UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<UInt64>) -> UInt64
    ) throws -> Res {
        let data = try JSONEncoder().encode(request)
        var outLen: UInt64 = 0
        let addr: UInt64 = withThread {
            data.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                return call(ptr, data.count, &outLen)
            }
        }
        guard addr != 0, outLen > 0 else {
            throw NSError(domain: "DiskPulseBlood", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Blood C-ABI returned empty buffer"
            ])
        }
        defer {
            withThread { dp_blood_free_bytes(addr) }
        }
        let ptr = UnsafeRawPointer(bitPattern: UInt(addr))!
        let outData = Data(bytes: ptr, count: Int(outLen))
        return try JSONDecoder().decode(Res.self, from: outData)
    }
}

// MARK: - Blood File Scanner

private struct BloodScanOptionsDTO: Encodable {
    let root_path: String
    let volume_name: String
    let max_detail_depth: Int64
    let min_separate_node_bytes: Int64
    let max_tracked_large_files: Int64
    let excluded_prefixes: [String]
    let throttle_io: Bool
    let expected_root_device: Int32
    let shallow_direct_files_only: Bool
    let parallelize: Bool
}

private struct BloodScannedNodeDTO: Decodable {
    let path: String
    let display_name: String
    let allocated_bytes: Int64
    let logical_bytes: Int64
    let file_count: Int64
    let is_directory: Bool
    let modified_epoch_sec: Int64
    let has_modified: Bool
    let flags: UInt32
    let volume_name: String
    let dataless_placeholder_count: Int64
    let dataless_logical_bytes: Int64

    func toScannedNode() -> ScannedNode {
        ScannedNode(
            path: path,
            displayName: display_name,
            allocatedBytes: allocated_bytes,
            logicalBytes: logical_bytes,
            fileCount: Int(file_count),
            isDirectory: is_directory,
            modifiedAt: has_modified ? Date(timeIntervalSince1970: TimeInterval(modified_epoch_sec)) : nil,
            flags: APFSFlags(rawValue: flags),
            volumeName: volume_name,
            datalessPlaceholderCount: Int(dataless_placeholder_count),
            datalessLogicalBytes: dataless_logical_bytes
        )
    }
}

private struct BloodPermissionLimitedDTO: Decodable {
    let path: String
    let errno_code: Int32
    let is_likely_fda_fixable: Bool
}

private struct BloodScanSummaryDTO: Decodable {
    let root_path: String
    let nodes: [BloodScannedNodeDTO]
    let tracked_large_files: [BloodScannedNodeDTO]
    let permission_limited: [BloodPermissionLimitedDTO]
    let total_allocated_bytes: Int64
    let total_logical_bytes: Int64
    let hard_link_saved_bytes: Int64
    let dataless_file_count: Int64
    let dataless_logical_bytes: Int64
    let total_files_visited: Int64
}

private struct BloodProbeEntryDTO: Encodable {
    let path: String
    let expected_device: Int32
}

private struct BloodProbeRequestDTO: Encodable {
    let entries: [BloodProbeEntryDTO]
}

private struct BloodProbeResultDTO: Decodable {
    let path: String
    let allocated_bytes: Int64
    let logical_bytes: Int64
    let modified_epoch_sec: Int64
    let has_modified: Bool
}

public final class BloodFileScanner: FileScanning, Sendable {
    public init() {}

    public func scan(
        options: FileScanOptions,
        onProgress: (@Sendable (Int, Int64) -> Void)?
    ) async throws -> ScanSummary {
        let startedAt = Date()
        let req = BloodScanOptionsDTO(
            root_path: options.rootPath,
            volume_name: options.volumeName,
            max_detail_depth: Int64(options.maxDetailDepth),
            min_separate_node_bytes: options.minSeparateNodeBytes,
            max_tracked_large_files: Int64(options.maxTrackedLargeFiles),
            excluded_prefixes: options.excludedPrefixes,
            throttle_io: options.throttleIO,
            expected_root_device: options.expectedRootDevice ?? 0,
            shallow_direct_files_only: false,
            parallelize: true
        )
        let dto: BloodScanSummaryDTO = try await Task.detached(priority: .utility) {
            try BloodRuntime.invokeJSON(req) { ptr, len, outLen in
                dp_blood_scan_volume_json(ptr, len, outLen)
            }
        }.value

        onProgress?(Int(dto.total_files_visited), dto.total_allocated_bytes)
        let completedAt = Date()
        return ScanSummary(
            startedAt: startedAt,
            completedAt: completedAt,
            rootPath: dto.root_path,
            nodes: dto.nodes.map { $0.toScannedNode() },
            trackedLargeMutableFiles: dto.tracked_large_files.map { $0.toScannedNode() },
            permissionLimited: dto.permission_limited.map {
                PermissionLimitedEntry(path: $0.path, errnoCode: $0.errno_code, isLikelyFDAFixable: $0.is_likely_fda_fixable)
            },
            totalAllocatedBytes: dto.total_allocated_bytes,
            totalLogicalBytes: dto.total_logical_bytes,
            hardLinkSavedBytes: dto.hard_link_saved_bytes,
            datalessFileCount: Int(dto.dataless_file_count),
            datalessLogicalBytes: dto.dataless_logical_bytes,
            totalFilesVisited: Int(dto.total_files_visited)
        )
    }

    public func probeFiles(paths: [String]) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        await probeFiles(paths: paths, expectedDevices: [:])
    }

    public func probeFiles(
        paths: [String],
        expectedDevices: [String: Int32]
    ) async -> [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] {
        guard !paths.isEmpty else { return [:] }
        let req = BloodProbeRequestDTO(entries: paths.map {
            BloodProbeEntryDTO(path: $0, expected_device: expectedDevices[$0] ?? 0)
        })
        let results: [BloodProbeResultDTO] = (try? await Task.detached(priority: .utility) {
            try BloodRuntime.invokeJSON(req) { ptr, len, outLen in
                dp_blood_probe_files_json(ptr, len, outLen)
            }
        }.value) ?? []
        var out: [String: (allocatedBytes: Int64, logicalBytes: Int64, modifiedAt: Date?)] = [:]
        out.reserveCapacity(results.count)
        for r in results {
            out[r.path] = (
                allocatedBytes: r.allocated_bytes,
                logicalBytes: r.logical_bytes,
                modifiedAt: r.has_modified ? Date(timeIntervalSince1970: TimeInterval(r.modified_epoch_sec)) : nil
            )
        }
        return out
    }
}

// MARK: - Blood Rule Engine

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

public final class BloodRuleEngine: RuleClassifying, Sendable {
    private let home: String
    private let fallback: RuleEngine

    public init(homeDirectory: String = NSHomeDirectory(), enableGitContentInspection: Bool = false) {
        self.home = homeDirectory
        self.fallback = RuleEngine(homeDirectory: homeDirectory, enableGitContentInspection: enableGitContentInspection)
    }

    public func classify(node: ScannedNode, observedProcess: ProcessAttribution? = nil) -> ClassifiedItem {
        let req = BloodClassifyRequestDTO(
            path: node.path,
            display_name: node.displayName,
            node_flags: node.flags.rawValue,
            dataless_count: Int64(node.datalessPlaceholderCount),
            home: home
        )
        guard let res: BloodClassifyResultDTO = try? BloodRuntime.invokeJSON(req, call: { ptr, len, outLen in
            dp_blood_classify_node_json(ptr, len, outLen)
        }) else {
            return fallback.classify(node: node, observedProcess: observedProcess)
        }
        let purpose = PurposeCategory(rawValue: res.purpose) ?? .otherData
        let cleanup = CleanupTier(rawValue: res.cleanup) ?? .keepByDefault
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
            flags: APFSFlags(rawValue: res.flags),
            attribution: observedProcess ?? ProcessAttribution(confidence: .pathOwner, ownerLabel: res.software),
            gitMetadata: nil,
            modifiedAt: node.modifiedAt,
            isRemainder: res.is_remainder,
            isDirectory: node.isDirectory
        )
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
            return nodes.map { fallback.classify(node: $0, observedProcess: nil) }
        }
        return zip(nodes, results).map { node, res in
            ClassifiedItem(
                id: res.id,
                name: res.name,
                path: res.path,
                allocatedBytes: node.allocatedBytes,
                logicalBytes: node.logicalBytes,
                purpose: PurposeCategory(rawValue: res.purpose) ?? .otherData,
                software: res.software,
                location: res.location,
                cleanup: CleanupTier(rawValue: res.cleanup) ?? .keepByDefault,
                volume: node.volumeName,
                safetyNote: res.safety_note,
                apfsCaveat: res.apfs_caveat,
                flags: APFSFlags(rawValue: res.flags),
                attribution: ProcessAttribution(confidence: .pathOwner, ownerLabel: res.software),
                gitMetadata: nil,
                modifiedAt: node.modifiedAt,
                isRemainder: res.is_remainder,
                isDirectory: node.isDirectory
            )
        }
    }

    public func classifyVolume(_ volume: APFSVolumeInfo) -> ClassifiedItem {
        fallback.classifyVolume(volume)
    }

    public func makeReconciliationItem(unattributedBytes: Int64) -> ClassifiedItem {
        fallback.makeReconciliationItem(unattributedBytes: unattributedBytes)
    }
}

// MARK: - Blood Delta & Alert Bridge

public struct BloodDeltaResult: Decodable, Sendable {
    public let id: String
    public let delta_bytes: Int64
    public let previous_bytes: Int64
    public let is_missing: Bool
    public let became_restricted: Bool
}

public enum BloodDeltaAlertBridge {
    private struct DeltaReq: Encodable {
        struct Item: Encodable { let id: String; let allocated_bytes: Int64 }
        struct Base: Encodable { let id: String; let bytes: Int64 }
        let current: [Item]
        let baseline: [Base]
        let has_omitted: Bool
        let omitted_bytes: Int64
        let permission_limited_paths: [String]
        let home: String
        let include_unchanged: Bool
    }

    public static func computeDeltas(
        current: [ClassifiedItem],
        baseline: [String: Int64],
        omittedBytes: Int64? = nil,
        permissionLimitedPaths: [PermissionLimitedEntry] = [],
        home: String = NSHomeDirectory(),
        includeUnchanged: Bool = true
    ) throws -> [BloodDeltaResult] {
        let req = DeltaReq(
            current: current.map { .init(id: $0.id, allocated_bytes: $0.allocatedBytes) },
            baseline: baseline.map { .init(id: $0.key, bytes: $0.value) },
            has_omitted: omittedBytes != nil,
            omitted_bytes: omittedBytes ?? 0,
            permission_limited_paths: permissionLimitedPaths.map(\.path),
            home: home,
            include_unchanged: includeUnchanged
        )
        return try BloodRuntime.invokeJSON(req) { ptr, len, outLen in
            dp_blood_compute_deltas_json(ptr, len, outLen)
        }
    }
}
