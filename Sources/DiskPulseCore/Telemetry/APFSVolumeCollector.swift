import Darwin
import Foundation

public actor APFSVolumeCollector: VolumeCollecting {
    private var importantEstimate: (purgeable: Int64, time: ContinuousClock.Instant)?

    public init() {}

    public func collectQuickFreeSpace() async throws -> (
        totalBytes: Int64, strictFreeBytes: Int64, availableImportantBytes: Int64
    ) {
        // Query the expensive ImportantUsage estimate at most once a minute. Each
        // intervening poll still measures current free blocks, including sudden drops.
        if let cached = importantEstimate, ContinuousClock.now - cached.time < .seconds(60) {
            let (total, free) = try Self.blockCapacity()
            return (total, free, min(total, free + cached.purgeable))
        }
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey
        ])
        if let total = values?.volumeTotalCapacity, let free = values?.volumeAvailableCapacity {
            let important = values?.volumeAvailableCapacityForImportantUsage ?? Int64(free)
            importantEstimate = (max(0, important - Int64(free)), .now)
            return (Int64(total), Int64(free), important)
        }
        let (total, free) = try Self.blockCapacity()
        return (total, free, values?.volumeAvailableCapacityForImportantUsage ?? free)
    }

    private static func blockCapacity() throws -> (Int64, Int64) {
        var fs = statfs()
        guard statfs("/", &fs) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let blockSize = Int64(fs.f_bsize)
        let free = blockSize * Int64(fs.f_bavail)
        return (blockSize * Int64(fs.f_blocks), free)
    }

    public func collectContainerSnapshot() async throws -> APFSContainerSnapshot {
        async let listing = Self.run("/usr/sbin/diskutil", ["apfs", "list", "-plist"])
        async let rootInfo = Self.run("/usr/sbin/diskutil", ["info", "-plist", "/"])
        async let snapshots = Self.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"])
        let quick = try await collectQuickFreeSpace()
        let (data, info, local) = await (listing, rootInfo, snapshots)
        try Task.checkCancellation()
        let root = info.flatMap { try? Self.plist($0) }
        let mounts = Self.mountPoints()
        let target = root?["APFSContainerReference"] as? String ?? mounts.first {
            $0.value == "/System/Volumes/Data" || $0.value == "/"
        }.map { "disk" + $0.key.dropFirst(4).prefix(while: \.isNumber) }
        let parsed = (root?["Internal"] as? Bool) == false ? nil : data.flatMap {
            try? Self.parseDiskutilAPFSPlist($0, targetContainerRef: target)
        }
        let fallback = parsed == nil ? try? Self.blockCapacity() : nil
        let total = parsed?.capacityCeilingBytes ?? fallback?.0 ?? quick.totalBytes
        let free = parsed?.strictFreeBytes ?? fallback?.1 ?? quick.strictFreeBytes
        let used = parsed?.capacityInUseBytes ?? max(0, total - free)
        let volumes = parsed?.volumes.map { volume in
            let mount = volume.mountPoint ?? mounts[volume.id]
            return APFSVolumeInfo(
                id: volume.id, name: volume.name, role: volume.role, mountPoint: mount,
                capacityConsumedBytes: volume.capacityConsumedBytes,
                isSealed: volume.isSealed || (mount == "/" && Self.yes(root?["Sealed"])),
                isFileVaultUnlocked: volume.isFileVaultUnlocked
            )
        } ?? [APFSVolumeInfo(id: "root", name: "Data", role: "Data", mountPoint: "/", capacityConsumedBytes: used)]
        return APFSContainerSnapshot(
            containerReference: parsed?.containerReference ?? "statfs",
            capacityCeilingBytes: total, capacityInUseBytes: used, strictFreeBytes: free,
            availableImportantBytes: quick.availableImportantBytes, volumes: volumes,
            localSnapshots: Self.localSnapshots(local)
        )
    }

    private typealias Plist = [String: Any]

    private static func plist(_ data: Data) throws -> Plist {
        guard let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? Plist else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        return result
    }

    private static func yes(_ value: Any?) -> Bool {
        (value as? Bool) == true || (value as? String)?.lowercased() == "yes"
    }

    public static func parseDiskutilAPFSPlist(
        _ data: Data, targetContainerRef: String? = nil
    ) throws -> APFSContainerSnapshot {
        let containers = try plist(data)["Containers"] as? [Plist] ?? []
        let selected: Plist?
        if let targetContainerRef {
            selected = containers.first { $0["ContainerReference"] as? String == targetContainerRef }
        } else {
            let candidates = containers.filter { ($0["Internal"] as? Bool) != false }
            // Some versions of diskutil omit mount points entirely.
            let boot = candidates.filter { container in
                let roles = (container["Volumes"] as? [Plist] ?? []).flatMap { $0["Roles"] as? [String] ?? [] }
                return roles.contains("Data") && roles.contains("System")
            }
            selected = candidates.first { container in
                (container["Volumes"] as? [Plist] ?? []).contains {
                    let path = $0["MountPoint"] as? String
                    return path == "/" || path == "/System/Volumes/Data"
                }
            } ?? (boot.count == 1 ? boot.first : nil)
        }
        guard let container = selected, let ref = container["ContainerReference"] as? String,
              let total = container["CapacityCeiling"] as? Int64, total > 0,
              let free = container["CapacityFree"] as? Int64, (0...total).contains(free),
              let entries = container["Volumes"] as? [Plist] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        let volumes = entries.compactMap { entry -> APFSVolumeInfo? in
            guard let id = entry["DeviceIdentifier"] as? String else { return nil }
            let roles = entry["Roles"] as? [String] ?? []
            let path = entry["MountPoint"] as? String
            return APFSVolumeInfo(
                id: id, name: entry["Name"] as? String ?? id, role: roles.first ?? "None",
                mountPoint: path?.isEmpty == false ? path : nil,
                capacityConsumedBytes: entry["CapacityInUse"] as? Int64 ?? 0,
                isSealed: yes(entry["Sealed"]),
                isFileVaultUnlocked: yes(entry["FileVault"]) && !yes(entry["Locked"])
            )
        }
        return APFSContainerSnapshot(
            containerReference: ref, capacityCeilingBytes: total,
            capacityInUseBytes: container["CapacityInUse"] as? Int64 ?? total - free,
            strictFreeBytes: free, availableImportantBytes: free, volumes: volumes
        )
    }

    private static func mountPoints() -> [String: String] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [:] }
        var entries = Array(repeating: statfs(), count: Int(count) + 8)
        let bytes = Int32(entries.count * MemoryLayout<statfs>.stride)
        let actual = getfsstat(&entries, bytes, MNT_NOWAIT)
        var mounts: [String: String] = [:]
        for entry in entries.prefix(max(0, Int(actual))) {
            let device = withUnsafeBytes(of: entry.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard device.hasPrefix("/dev/disk") else { continue }
            let path = withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            // The sealed root is a snapshot (disk3s1s1) of the System volume (disk3s1).
            let parts = device.dropFirst("/dev/disk".count).split(separator: "s")
            guard parts.count >= 2, parts.count == 2 || path == "/" else { continue }
            mounts["disk" + parts.prefix(2).joined(separator: "s")] = path
        }
        return mounts
    }

    private static func localSnapshots(_ data: Data?) -> [APFSSnapshotInfo] {
        guard let data else { return [] }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            let name = line.trimmingCharacters(in: .whitespaces)
            guard name.hasPrefix("com.apple.") else { return nil }
            let date = name.split(separator: ".").lazy.compactMap { formatter.date(from: String($0)) }.first
            return APFSSnapshotInfo(name: name, createdAt: date)
        }
    }

    /// Cleanup needs just the startup Data volume's container, not the inventory of every attached disk.
    static func cleanupReading() async -> CleanupReading? {
        guard let data = await run("/usr/sbin/diskutil", ["info", "-plist", "/System/Volumes/Data"]) else { return nil }
        return parseCleanupReading(data)
    }

    static func parseCleanupReading(_ data: Data) -> CleanupReading? {
        guard let info = try? plist(data), info["Internal"] as? Bool == true,
              let container = info["APFSContainerReference"] as? String,
              let capacity = info["APFSContainerSize"] as? Int64,
              let free = info["APFSContainerFree"] as? Int64 else { return nil }
        return CleanupReading(container: container, capacity: capacity, free: free)
    }

    package static func attachedDiskImages() async -> [String]? {
        guard let data = await run("/usr/bin/hdiutil", ["info", "-plist"]),
              let images = try? plist(data)["images"] as? [Plist] else { return nil }
        let paths = images.compactMap { $0["image-path"] as? String }
        return paths.count == images.count ? paths : nil
    }

    private static func run(_ path: String, _ arguments: [String]) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let task = Process()
                let pipe = Pipe()
                task.executableURL = URL(fileURLWithPath: path)
                task.arguments = arguments
                task.standardOutput = pipe
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch {
                    continuation.resume(returning: nil)
                    return
                }
                let timeout = DispatchWorkItem {
                    if task.isRunning { kill(task.processIdentifier, SIGKILL) }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
                // Drain concurrently with the child so large plists cannot fill the pipe.
                let output = try? pipe.fileHandleForReading.readToEnd()
                task.waitUntilExit()
                timeout.cancel()
                continuation.resume(returning: task.terminationStatus == 0 ? output : nil)
            }
        }
    }
}
