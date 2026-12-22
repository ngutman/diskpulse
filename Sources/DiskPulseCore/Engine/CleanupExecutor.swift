import Foundation
import Darwin

/// The only writer of selected user files. A fresh actor is created for each explicit cleanup session.
package actor CleanupExecutor: CleanupStore {
    private enum DirectoryError: Error { case missing }

    private struct Blocked: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    private struct Fingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let blocks: blkcnt_t
        let modified, modifiedNS, born, bornNS: Int
        let flags: UInt32
        var changed, changedNS: Int

        init(_ s: stat) throws {
            guard s.st_mode & S_IFMT == S_IFREG, s.st_uid == geteuid(), s.st_nlink == 1,
                  s.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
                  s.st_size > 0, s.st_blocks > 0, s.st_blocks <= Int64.max / 512 else {
                throw Blocked("Not a single local, writable file.")
            }
            device = s.st_dev
            inode = s.st_ino
            size = s.st_size
            blocks = s.st_blocks
            modified = s.st_mtimespec.tv_sec
            modifiedNS = s.st_mtimespec.tv_nsec
            born = s.st_birthtimespec.tv_sec
            bornNS = s.st_birthtimespec.tv_nsec
            flags = s.st_flags
            changed = s.st_ctimespec.tv_sec
            changedNS = s.st_ctimespec.tv_nsec
        }

        func matchesMove(_ other: Self) -> Bool {
            var copy = self
            // A move changes ctime. All other metadata must still match.
            copy.changed = other.changed
            copy.changedNS = other.changedNS
            return copy == other
        }
    }

    private final class Directory {
        let fd: Int32
        let path: String
        let inode: ino_t
        let device: dev_t

        init(_ path: String, device: dev_t? = nil, inode: ino_t? = nil, relativeTo parent: Directory? = nil) throws {
            let descriptor = openat(parent?.fd ?? AT_FDCWD, path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
            guard descriptor >= 0 else {
                if errno == ENOENT { throw DirectoryError.missing }
                throw Blocked("Can’t access folder. Check privacy permissions.")
            }
            var s = stat()
            guard fstat(descriptor, &s) == 0, s.st_uid == geteuid(), s.st_flags & UInt32(SF_DATALESS) == 0,
                  device == nil || s.st_dev == device, inode == nil || s.st_ino == inode,
                  parent == nil || s.st_mode & 0o077 == 0 else {
                close(descriptor)
                throw Blocked("Folder changed or belongs to a different volume or user.")
            }
            self.fd = descriptor
            self.path = parent.map { $0.path + "/" + path } ?? path
            self.inode = s.st_ino
            self.device = s.st_dev
        }

        deinit { close(fd) }

        var currentPath: String? {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
            return buffer.withUnsafeBufferPointer { $0.baseAddress.flatMap { String(validatingCString: $0) } }
        }

        var stillAtPath: Bool {
            var s = stat()
            return fstatat(AT_FDCWD, path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0 &&
                s.st_ino == inode && s.st_dev == device
        }

        func file(_ name: String) throws -> Fingerprint {
            var s = stat()
            guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0, s.st_dev == device else {
                throw Blocked("Missing or inaccessible file.")
            }
            return try Fingerprint(s)
        }

        func names(limit: Int) throws -> [String] {
            let copy = dup(fd)
            guard let stream = fdopendir(copy) else {
                if copy >= 0 { close(copy) }
                throw Blocked("Directory listing unavailable.")
            }
            defer { closedir(stream) }
            var names = [String]()
            while names.count <= limit {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw Blocked("Incomplete directory listing.") }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
                if let name, CleanupCategory.safeName(name) { names.append(name) }
            }
            return names
        }
    }

    private struct Record {
        let file: CleanupFile
        let originalFolder: String
        let originalParent: ino_t
        var stamp: Fingerprint
        var trashParent: ino_t?
        var recoveryIssue: String?
    }

    private let home: String
    package nonisolated let exclusions: CleanupExclusions
    private var records = [UUID: Record]()
    private var queued = [String: Record]()
    private var reviewed = Set<UUID>()
    private let collector = APFSVolumeCollector()

    package init(excludedPaths: [String]) {
        home = NSHomeDirectory()
        exclusions = CleanupExclusions(home: home, paths: excludedPaths)
    }

    #if DEBUG
    private var beforeClaim: (@Sendable () throws -> Void)?
    private var afterMove: (@Sendable () -> Void)?
    func setAfterMove(_ hook: @escaping @Sendable () -> Void) { afterMove = hook }
    private var beforeUnlink: (@Sendable () -> Void)?
    func setBeforeUnlink(_ hook: @escaping @Sendable () -> Void) { beforeUnlink = hook }
    /// Isolated fixtures use the same descriptor operations, including their own .Trash.
    init(fixtureHome: String, exclusions: [String] = [], beforeClaim: (@Sendable () throws -> Void)? = nil) {
        self.beforeClaim = beforeClaim
        home = fixtureHome
        self.exclusions = CleanupExclusions(home: home, paths: exclusions)
    }
    #endif

    private func candidate(_ category: CleanupCategory, parent: Directory, name: String) -> Record? {
        let full = parent.path + "/" + name
        guard category.allows(name), !exclusions.contains(full), let stamp = try? parent.file(name) else { return nil }
        let file = CleanupFile(category: category, path: "~" + full.dropFirst(home.count),
                               bytes: stamp.blocks * 512, modified: Date(timeIntervalSince1970: Double(stamp.modified)))
        return Record(file: file, originalFolder: parent.path, originalParent: parent.inode, stamp: stamp)
    }

    /// Capture identity at the click. Only a fresh discovery can issue a reviewable ID.
    package func queue(_ item: ClassifiedItem) -> CleanupFile? {
        var data = stat()
        guard let location = CleanupCategory.candidate(item, home: home),
              lstat("/System/Volumes/Data", &data) == 0,
              let root = try? Directory(home, device: data.st_dev) else { return nil }
        let full = (home + location.path.dropFirst()) as NSString
        guard let parent = try? Directory(full.deletingLastPathComponent, device: root.device),
              let record = candidate(location.category, parent: parent, name: full.lastPathComponent),
              record.file.bytes == item.allocatedBytes, record.stamp.size == item.logicalBytes else { return nil }
        if let date = item.modifiedAt {
            let modified = Double(record.stamp.modified) + Double(record.stamp.modifiedNS) / 1e9
            guard abs(date.timeIntervalSince1970 - modified) < 0.000001 else { return nil }
        }
        queued[record.file.path] = record
        return record.file
    }

    package func discover() -> CleanupInventory {
        defer { queued.removeAll() }
        records.removeAll()
        reviewed.removeAll()
        var result = CleanupInventory()
        var data = stat()
        guard lstat("/System/Volumes/Data", &data) == 0, let root = try? Directory(home, device: data.st_dev) else {
            return CleanupInventory(notices: ["Cleanup requires a local home on the startup data volume."])
        }
        var remaining = 12_000
        for category in CleanupCategory.allCases {
            let path = home + "/" + category.root
            guard !exclusions.contains(path) else {
                result.notices.append(category.rawValue + " excluded in Settings.")
                continue
            }
            do {
                let base = try Directory(path, device: root.device)
                var folders = [path]
                if category == .logs {
                    let names = try base.names(limit: 200)
                    if names.count > 200 { result.notices.append("Showing up to 200 Xcode projects.") }
                    folders = names.prefix(200).filter { $0.contains("-") }.map { path + "/" + $0 + "/Logs/Build" }
                }
                for folder in folders where !exclusions.contains(folder) {
                    guard remaining > 0, !Task.isCancelled else { break }
                    let parent: Directory
                    do { parent = try Directory(folder, device: root.device) }
                    catch DirectoryError.missing { continue }
                    let names = try parent.names(limit: remaining)
                    for name in names.prefix(remaining) {
                        guard var record = candidate(category, parent: parent, name: name) else { continue }
                        if let pick = queued[record.file.path], pick.stamp == record.stamp,
                           pick.originalParent == parent.inode { record = pick }
                        records[record.file.id] = record
                        result.files.append(record.file)
                    }
                    remaining -= min(remaining, names.count)
                }
            } catch DirectoryError.missing {
                continue
            } catch { result.notices.append(category.rawValue + " could not be fully checked.") }
        }
        if remaining == 0 { result.notices.append("Listing limited to 12,000 entries.") }
        result.files.sort { $0.bytes > $1.bytes }
        return result
    }

    private func validate(_ record: Record) async throws -> Directory {
        if let issue = record.recoveryIssue { throw Blocked(issue) }
        let stamp = record.stamp
        let name = record.file.name
        let path = record.trashParent == nil ? record.originalFolder : home + "/.Trash"
        let full = path + "/" + name
        guard !exclusions.contains(record.file.path), !exclusions.contains(full) else {
            throw Blocked("Excluded in Settings.")
        }
        if name.lowercased().hasSuffix(".dmg") {
            guard let paths = await APFSVolumeCollector.attachedDiskImages() else {
                throw Blocked("Couldn’t verify mounted disk images.")
            }
            for image in paths {
                var s = stat()
                if image == full || (lstat(image, &s) == 0 && s.st_dev == stamp.device && s.st_ino == stamp.inode) {
                    throw Blocked("Eject the mounted image first.")
                }
            }
        }
        let dir = try Directory(path, device: stamp.device, inode: record.trashParent ?? record.originalParent)
        guard try dir.file(name) == stamp else { throw Blocked("File changed since selection.") }
        // The process walk is blocking. Independent reviews can run it off the store actor.
        try await Task.detached(priority: .userInitiated) { try Self.ensureIdle(full) }.value
        return dir
    }

    private static func ensureIdle(_ path: String) throws {
        var pid: pid_t = 0
        guard proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY),
                                &pid, Int32(MemoryLayout<pid_t>.size)) == 0 else {
            throw Blocked("File in use or activity could not be checked.")
        }
    }

    package func check(_ id: UUID) async -> String? {
        guard let record = records[id] else { return "Selection expired." }
        reviewed.remove(id)
        do {
            _ = try await validate(record)
            guard records[id]?.stamp == record.stamp else { return "Selection expired." }
            reviewed.insert(id)
            return nil
        } catch { return (error as? Blocked)?.reason ?? "Check failed." }
    }

    package func perform(_ action: CleanupAction, id: UUID) async -> String? {
        guard var record = records[id], action.fromTrash == (record.trashParent != nil),
              reviewed.remove(id) != nil else { return "Review this file again." }
        do {
            let source = try await validate(record)
            guard !Task.isCancelled, records[id]?.stamp == record.stamp else { return "Cancelled." }
            let name = record.file.name
            let pin = openat(source.fd, name, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard pin >= 0 else { throw Blocked("Unable to verify the selected file.") }
            defer { close(pin) }
            var s = stat()
            guard fstat(pin, &s) == 0, try Fingerprint(s) == record.stamp else { throw Blocked("File changed.") }
            if action.permanent {
                try commit(record, from: source, operation: .remove)
            } else {
                guard !exclusions.contains(home + "/.Trash/" + name) else { throw Blocked("Trash excluded in Settings.") }
                let destination = try Directory(action == .trash ? home + "/.Trash" : record.originalFolder,
                    device: record.stamp.device, inode: action == .restore ? record.originalParent : nil)
                try commit(record, from: source, operation: .move(destination))
                #if DEBUG
                afterMove?()
                #endif
                // A public path can already contain somebody else's file. Never move it back.
                guard destination.stillAtPath, let moved = try? destination.file(name),
                      record.stamp.matchesMove(moved) else {
                    let folder = destination.currentPath ?? destination.path
                    let issue = "Destination changed after the move. Check \(folder)/\(name)."
                    records[id]?.recoveryIssue = issue
                    throw Blocked(issue)
                }
                record.stamp = moved
                if action == .trash {
                    record.trashParent = destination.inode
                    records[id] = record
                    reviewed.insert(id)
                    return nil
                }
            }
            records[id] = nil
            return nil
        } catch DirectoryError.missing {
            return "Destination or original folder unavailable."
        } catch { return (error as? Blocked)?.reason ?? "Operation failed." }
    }

    private enum Operation {
        case move(Directory)
        case remove
    }

    // Only a private claim can be rolled back. Verify it before publishing to
    // Downloads or Trash, or permanently removing the selected file.
    private func commit(_ record: Record, from source: Directory, operation: Operation) throws {
        let name = record.file.name
        var paths = [record.file.path, source.path + "/" + name]
        if case .move(let destination) = operation {
            paths.append(destination.path + "/" + name)
            var existing = stat()
            guard fstatat(destination.fd, name, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw Blocked("Destination exists or cannot be checked. Nothing overwritten.")
            }
        }
        let folder = ".diskpulse-" + UUID().uuidString
        guard mkdirat(source.fd, folder, 0o700) == 0 else { throw Blocked("Can’t create a private working folder.") }
        defer { _ = unlinkat(source.fd, folder, AT_REMOVEDIR) }
        let holding = try Directory(folder, device: source.device, relativeTo: source)
        guard try source.file(name) == record.stamp else { throw Blocked("File changed.") }
        #if DEBUG
        try beforeClaim?()
        #endif
        let claimed = exclusions.allowing(paths) {
            source.stillAtPath && holding.stillAtPath &&
                renameatx_np(source.fd, name, holding.fd, name, UInt32(RENAME_EXCL)) == 0
        }
        guard claimed == true else {
            throw Blocked(claimed == nil ? "Excluded in Settings." : "Couldn’t secure the selected file.")
        }
        do {
            guard let captured = try? holding.file(name), record.stamp.matchesMove(captured) else {
                throw Blocked("File changed during the move.")
            }
            #if DEBUG
            if case .remove = operation { beforeUnlink?() }
            #endif
            // For permanent removal, the kernel can check for busy files atomically.
            // Moves and older systems still need the second process walk after the claim.
            var flags: Int32 = 0
            #if compiler(>=6.4)
            if #available(macOS 27, *), case .remove = operation { flags = AT_NODELETEBUSY }
            #endif
            if flags == 0 { try Self.ensureIdle(holding.path + "/" + name) }
            let committed: Void? = try exclusions.allowing(paths) {
                guard source.stillAtPath, holding.stillAtPath, (try? holding.file(name)) == captured else {
                    throw Blocked("File or folder changed during the move.")
                }
                switch operation {
                case .move(let destination):
                    guard destination.stillAtPath else { throw Blocked("Destination folder changed.") }
                    guard renameatx_np(holding.fd, name, destination.fd, name, UInt32(RENAME_EXCL)) == 0 else {
                        throw Blocked(errno == EEXIST ? "Destination already exists. Nothing overwritten." : "Move denied or unavailable.")
                    }
                case .remove:
                    guard unlinkat(holding.fd, name, flags) == 0 else {
                        throw Blocked(errno == EBUSY ? "File in use." : "Deletion failed.")
                    }
                }
            }
            guard committed != nil else { throw Blocked("Excluded in Settings.") }
        } catch {
            throw rollBack(record, source, holding, reason: (error as? Blocked)?.reason ?? "Operation failed.")
        }
    }

    private func rollBack(_ record: Record, _ source: Directory, _ holding: Directory, reason: String) -> Blocked {
        let name = record.file.name
        guard renameatx_np(holding.fd, name, source.fd, name, UInt32(RENAME_EXCL)) == 0 else {
            let location = holding.currentPath.map { "\($0)/\(name)" } ??
                "the relocated folder \((holding.path as NSString).lastPathComponent) for \(name)"
            let issue = "Couldn’t put back the file. Check \(location)."
            records[record.file.id]?.recoveryIssue = issue
            return Blocked(issue)
        }
        guard source.stillAtPath, let restored = try? source.file(name), record.stamp.matchesMove(restored) else {
            return Blocked(reason + " The entry was moved back, but its identity or location changed.")
        }
        // Only adopt the new ctime of the same object after a verified rollback.
        records[record.file.id]?.stamp = restored
        let location = record.trashParent == nil ? "its original folder" : "Trash"
        return Blocked(reason + " File returned to \(location).")
    }

    package func reading() async -> CleanupReading? {
        if let reading = await APFSVolumeCollector.cleanupReading() { return reading }
        guard let snapshot = try? await collector.collectContainerSnapshot() else { return nil }
        return CleanupReading(container: snapshot.containerReference, capacity: snapshot.capacityCeilingBytes,
                              free: snapshot.strictFreeBytes, timestamp: snapshot.timestamp)
    }
}
