import Darwin
import DiskPulseBloodC
import Foundation

/// High-performance APFS file scanner backed by BloodCore (`BloodCore/src/scanner.blood`).
/// Performs metadata-only `getattrlistbulk` traversal with `IOPOL_THROTTLE`, zero cloud hydration
/// (`SF_DATALESS`), `(dev, ino)` hard-link deduplication, and atomic depth-2 work-stealing.
public final class FastFileScanner: FileScanning, Sendable {
    public init() {}

    public func scan(
        options: FileScanOptions,
        onProgress: (@Sendable (Int, Int64) -> Void)? = nil
    ) async throws -> ScanSummary {
        let startedAt = Date()
        let rootPath = options.filesystemRoot ?? options.rootPath

        // Validate root path exists, is readable, and matches expected device.
        let noFollowFlag = options.expectedRootDevice != nil ? O_NOFOLLOW_ANY : O_NOFOLLOW
        let rootFd = open(rootPath, O_RDONLY | O_DIRECTORY | noFollowFlag | O_CLOEXEC)
        if rootFd < 0 {
            let code = errno
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .ENOENT)
        }
        var st = stat()
        let fstatRC = fstat(rootFd, &st)
        let fstatErr = errno
        close(rootFd)
        if fstatRC != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: fstatErr) ?? .EIO)
        }
        if let expected = options.expectedRootDevice, st.st_dev != expected {
            throw POSIXError(.EXDEV)
        }

        let req = BloodScanOptionsDTO(
            root_path: rootPath,
            volume_name: options.volumeName,
            max_detail_depth: Int64(options.maxDetailDepth),
            min_separate_node_bytes: options.minSeparateNodeBytes,
            max_tracked_large_files: Int64(options.maxTrackedLargeFiles),
            excluded_prefixes: options.excludedPrefixes,
            throttle_io: options.throttleIO,
            expected_root_device: options.expectedRootDevice ?? 0,
            shallow_direct_files_only: options.shallowDirectFilesOnly,
            parallelize: options.parallelize
        )

        let dto: BloodScanSummaryDTO = try await Task.detached(priority: .utility) {
            try BloodRuntime.invokeJSON(req) { ptr, len, outLen in
                dp_blood_scan_volume_json(ptr, len, outLen)
            }
        }.value

        onProgress?(Int(dto.total_files_visited), dto.total_allocated_bytes)
        let completedAt = Date()
        func remap(_ path: String) -> String {
            guard let fsRoot = options.filesystemRoot, fsRoot != options.rootPath else { return path }
            if path == fsRoot { return options.rootPath }
            if path.hasPrefix(fsRoot + "/") {
                return options.rootPath + path.dropFirst(fsRoot.count)
            }
            return path
        }
        var summary = ScanSummary(
            startedAt: startedAt,
            completedAt: completedAt,
            rootPath: options.rootPath,
            nodes: dto.nodes.map { $0.toScannedNode(path: remap($0.path)) },
            trackedLargeMutableFiles: dto.tracked_large_files.map { $0.toScannedNode(path: remap($0.path)) },
            permissionLimited: dto.permission_limited.map {
                PermissionLimitedEntry(
                    path: remap($0.path),
                    errnoCode: $0.errno_code,
                    isLikelyFDAFixable: $0.is_likely_fda_fixable
                )
            },
            totalAllocatedBytes: dto.total_allocated_bytes,
            totalLogicalBytes: dto.total_logical_bytes,
            hardLinkSavedBytes: dto.hard_link_saved_bytes,
            datalessFileCount: Int(dto.dataless_file_count),
            datalessLogicalBytes: dto.dataless_logical_bytes,
            totalFilesVisited: Int(dto.total_files_visited)
        )
        summary.rootDevice = st.st_dev
        return summary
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
            let modDate: Date? = r.has_modified
                ? Date(timeIntervalSince1970: TimeInterval(r.modified_epoch_sec) + TimeInterval(r.modified_epoch_nsec) / 1_000_000_000.0)
                : nil
            out[r.path] = (
                allocatedBytes: r.allocated_bytes,
                logicalBytes: r.logical_bytes,
                modifiedAt: modDate
            )
        }
        return out
    }

    static func isLikelyFDAFixable(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        let home: ArraySlice<Substring>
        if components.first == "~" {
            home = components.dropFirst()
        } else if components.first == "Users" {
            home = components.dropFirst(2)
        } else if path.hasPrefix("/System/Volumes/Data/Users/") {
            home = components.dropFirst(5)
        } else {
            return false
        }
        if home.contains(where: { $0.hasPrefix("Photos Library") || $0.hasSuffix(".photoslibrary") }) { return true }
        guard home.first == "Library", let folder = home.dropFirst().first else { return false }
        return ["Mail", "Messages", "Safari", "Application Support", "Containers", "Group Containers",
                "Calendars", "Cookies"].contains(folder)
    }
}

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

    func toScannedNode(path overridePath: String? = nil) -> ScannedNode {
        ScannedNode(
            path: overridePath ?? path,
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
    let modified_epoch_nsec: Int64
    let has_modified: Bool
}
