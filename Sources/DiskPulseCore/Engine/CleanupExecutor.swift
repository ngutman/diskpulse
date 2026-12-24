import Foundation
import Darwin
import CleanupPlatform

/// The only writer of selected user files. A fresh actor is created for each explicit cleanup session.
package actor CleanupExecutor: CleanupStore {
    private enum DirectoryError: Error { case missing }

    private struct Blocked: Error {
        let reason: String
        let partial: Bool
        init(_ reason: String, partial: Bool = false) {
            self.reason = reason
            self.partial = partial
        }
    }

    private struct Fingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let isDirectory: Bool
        let size: off_t
        let blocks: blkcnt_t
        let modified, modifiedNS, born, bornNS: Int
        let flags: UInt32
        let mode: mode_t
        let group: gid_t
        var changed, changedNS: Int

        init(_ s: stat, allowProtected: Bool = false) throws {
            let type = s.st_mode & S_IFMT
            if allowProtected {
                guard type == S_IFREG || type == S_IFDIR else {
                    throw Blocked("Only regular files and folders can be cleaned up.")
                }
                guard s.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
                    throw Blocked("Item is locked or protected by macOS flags.")
                }
                if type == S_IFREG {
                    guard s.st_blocks <= Int64.max / 512 else {
                        throw Blocked("Invalid file size.")
                    }
                }
            } else {
                guard type == S_IFREG, s.st_uid == geteuid(), s.st_nlink == 1,
                      s.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
                      s.st_size > 0, s.st_blocks > 0, s.st_blocks <= Int64.max / 512 else {
                    throw Blocked("Not a single local, writable file.")
                }
            }
            device = s.st_dev
            inode = s.st_ino
            isDirectory = (type == S_IFDIR)
            size = s.st_size
            blocks = s.st_blocks
            modified = s.st_mtimespec.tv_sec
            modifiedNS = s.st_mtimespec.tv_nsec
            born = s.st_birthtimespec.tv_sec
            bornNS = s.st_birthtimespec.tv_nsec
            flags = s.st_flags
            mode = s.st_mode
            group = s.st_gid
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

    private final class Directory: @unchecked Sendable {
        let fd: Int32
        let path: String
        let inode: ino_t
        let device: dev_t

        init(_ path: String, device: dev_t? = nil, inode: ino_t? = nil, relativeTo parent: Directory? = nil,
             searchOnly: Bool = false, allowExternalOwner: Bool = false) throws {
            // Trash operations only address individual names. Never request a directory listing there.
            let access = searchOnly ? O_SEARCH : O_RDONLY
            let descriptor = openat(parent?.fd ?? AT_FDCWD, path, access | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
            guard descriptor >= 0 else {
                if errno == ENOENT { throw DirectoryError.missing }
                throw Blocked("Can’t access folder. Check privacy permissions.")
            }
            var s = stat()
            guard fstat(descriptor, &s) == 0,
                  allowExternalOwner || s.st_uid == geteuid(),
                  s.st_flags & UInt32(SF_DATALESS) == 0,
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

        func file(_ name: String, allowProtected: Bool = false) throws -> Fingerprint {
            var s = stat()
            guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0, s.st_dev == device else {
                throw Blocked("Missing or inaccessible file.")
            }
            return try Fingerprint(s, allowProtected: allowProtected)
        }

        func names(limit: Int) throws -> [String] {
            let copy = dup(fd)
            guard let stream = fdopendir(copy) else {
                if copy >= 0 { close(copy) }
                throw Blocked("Directory listing unavailable.")
            }
            defer { closedir(stream) }
            var names = [String]()
            while names.count <= limit && !Task.isCancelled {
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
        var trashName: String?
        var trashGeneration: UInt32?
        var currentName: String { trashName ?? file.name }
        var recoveryIssue: String?
    }

    private let home: String
    package nonisolated let exclusions: CleanupExclusions
    private var records = [UUID: Record]()
    private var queued = [String: Record]()
    private var reviewed = Set<UUID>()
    private let collector = APFSVolumeCollector()
    private var reviewGeneration = UUID()
    private var imageCheck: Task<[String]?, Never>?
    private var imageProbe: @Sendable () async -> [String]? = { await APFSVolumeCollector.attachedDiskImages() }
    private var readingProbe: (@Sendable () async -> CleanupReading?)?
    private var idleCheck: @Sendable (String) throws -> Void = { try CleanupExecutor.ensureIdle($0) }
    private var entryLimit = 12_000
    private var projectLimit = 200

    private var removalFlags: Int32 {
        #if DEBUG
        if forceLegacyCheck { return 0 }
        #endif
        if #available(macOS 27, *) { return diskPulseBusyFlag() }
        return 0
    }

    package init(excludedPaths: [String]) {
        home = NSHomeDirectory()
        exclusions = CleanupExclusions(home: home, paths: excludedPaths)
    }

    #if DEBUG
    private var forceLegacyCheck = false
    func useLegacyCheck() { forceLegacyCheck = true }
    func useRealIdleCheck() { idleCheck = { try Self.ensureIdle($0) } }
    func setImageProbe(_ probe: @escaping @Sendable () async -> [String]?) { imageProbe = probe }
    func setLimits(entries: Int, projects: Int) { entryLimit = entries; projectLimit = projects }
    private var beforeClaim: (@Sendable () throws -> Void)?
    private var afterMove: (@Sendable () -> Void)?
    func setAfterMove(_ hook: @escaping @Sendable () -> Void) { afterMove = hook }
    private var beforeUnlink: (@Sendable () -> Void)?
    func setBeforeUnlink(_ hook: @escaping @Sendable () -> Void) { beforeUnlink = hook }
    /// Isolated fixtures use the same descriptor operations, including their own .Trash.
    /// Avoid spawning external `hdiutil`/`diskutil` subprocesses and system-wide `PROC_ALL_PIDS`
    /// scans by default in unit fixtures; dedicated tests override `imageProbe` or call `useRealIdleCheck()`.
    init(fixtureHome: String, exclusions: [String] = [], beforeClaim: (@Sendable () throws -> Void)? = nil) {
        self.beforeClaim = beforeClaim
        home = fixtureHome
        self.exclusions = CleanupExclusions(home: home, paths: exclusions)
        imageProbe = { [] }
        readingProbe = { CleanupReading(container: "fixture", capacity: 1_000_000_000_000, free: 500_000_000_000) }
        idleCheck = { try Self.ensureIdleInCurrentProcess($0) }
    }

    /// Fast current-process open-FD check for isolated temp fixtures (avoids 400ms system-wide `PROC_ALL_PIDS` walks).
    private static func ensureIdleInCurrentProcess(_ path: String) throws {
        var target = stat()
        guard lstat(path, &target) == 0 else {
            throw Blocked("File in use or activity could not be checked.")
        }
        let pid = getpid()
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize >= 0 else {
            throw Blocked("File in use or activity could not be checked.")
        }
        let count = Int(bufferSize) / MemoryLayout<proc_fdinfo>.stride
        guard count > 0 else { return }
        // Add headroom so concurrent parallel tests opening FDs between calls don't cut the list short.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count + 64)
        let bytesRead = fds.withUnsafeMutableBytes { buf in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count))
        }
        guard bytesRead >= 0 else {
            throw Blocked("File in use or activity could not be checked.")
        }
        let actualCount = Int(bytesRead) / MemoryLayout<proc_fdinfo>.stride
        for i in 0..<actualCount where fds[i].proc_fdtype == PROX_FDTYPE_VNODE {
            var vnodeInfo = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            let got = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDVNODEPATHINFO, &vnodeInfo, size)
            guard got == size else { continue }
            if (vnodeInfo.pfi.fi_openflags & UInt32(O_EVTONLY)) != 0 { continue }
            let vi = vnodeInfo.pvip.vip_vi.vi_stat
            if dev_t(vi.vst_dev) == target.st_dev && ino_t(vi.vst_ino) == target.st_ino {
                throw Blocked("File in use or activity could not be checked.")
            }
        }
    }
    #endif

    private func candidate(_ category: CleanupCategory, parent: Directory, name: String) -> Record? {
        let full = parent.path + "/" + name
        guard category.allows(name), !exclusions.contains(full), let stamp = try? parent.file(name) else { return nil }
        let file = CleanupFile(category: category, path: "~" + full.dropFirst(home.count),
                               bytes: stamp.blocks * 512, modified: Date(timeIntervalSince1970: Double(stamp.modified)))
        return Record(file: file, originalFolder: parent.path, originalParent: parent.inode, stamp: stamp)
    }

    private func selectedCandidate(parent: Directory, name: String, displayPath: String,
                                   bytes: Int64, caution: CleanupCaution?,
                                   precomputedStamp: Fingerprint? = nil) -> Record? {
        let full = parent.path + "/" + name
        guard CleanupCategory.selected.allows(name),
              let stamp = precomputedStamp ?? (try? parent.file(name, allowProtected: true)),
              !exclusions.contains(displayPath, includesSubtrees: stamp.isDirectory),
              !exclusions.contains(full, includesSubtrees: stamp.isDirectory) else { return nil }
        let file = CleanupFile(
            category: .selected,
            path: displayPath,
            bytes: stamp.isDirectory ? bytes : stamp.blocks * 512,
            modified: Date(timeIntervalSince1970: Double(stamp.modified)),
            isDirectory: stamp.isDirectory,
            caution: caution
        )
        return Record(file: file, originalFolder: parent.path, originalParent: parent.inode, stamp: stamp)
    }

    private static func matchesModified(_ date: Date?, stamp: Fingerprint) -> Bool {
        guard let date else { return true }
        let observed = date.timeIntervalSince1970
        guard observed.isFinite else { return false }
        let modified = Double(stamp.modified) + Double(stamp.modifiedNS) / 1e9
        // Full directory scans report whole-second mtime; probeFiles reports sub-second mtime.
        return observed.truncatingRemainder(dividingBy: 1) == 0
            ? observed == Double(stamp.modified)
            : abs(observed - modified) < 0.000001
    }

    private func resolvedFilesystemPath(for locationPath: String, rawItemPath: String) -> String {
        if locationPath.hasPrefix("~/") {
            return home + locationPath.dropFirst()
        }
        var st = stat()
        if lstat(locationPath, &st) == 0 {
            return locationPath
        }
        if rawItemPath.hasPrefix("/System/Volumes/Data/"), lstat(rawItemPath, &st) == 0 {
            return rawItemPath
        }
        return locationPath
    }

    /// Capture identity at the click. Only a fresh discovery can issue a reviewable ID.
    package func queue(_ item: ClassifiedItem) -> CleanupFile? {
        guard let location = CleanupCategory.candidate(item, home: home) else { return nil }
        if location.category != .selected {
            var data = stat()
            guard lstat("/System/Volumes/Data", &data) == 0,
                  let root = try? Directory(home, device: data.st_dev) else { return nil }
            let full = (home + location.path.dropFirst()) as NSString
            guard let parent = try? Directory(full.deletingLastPathComponent, device: root.device),
                  let record = candidate(location.category, parent: parent, name: full.lastPathComponent),
                  record.file.bytes == item.allocatedBytes, record.stamp.size == item.logicalBytes,
                  Self.matchesModified(item.modifiedAt, stamp: record.stamp) else { return nil }
            queued[record.file.path] = record
            return record.file
        }

        let full = resolvedFilesystemPath(for: location.path, rawItemPath: item.path) as NSString
        guard let parent = try? Directory(full.deletingLastPathComponent, allowExternalOwner: true),
              let stamp = try? parent.file(full.lastPathComponent, allowProtected: true) else { return nil }
        if let expectedDir = item.isDirectory, stamp.isDirectory != expectedDir { return nil }
        let resolvedCaution = CleanupCategory.caution(item, isDirectoryOverride: stamp.isDirectory, home: home)
        guard let record = selectedCandidate(parent: parent, name: full.lastPathComponent,
                                             displayPath: location.path, bytes: item.allocatedBytes,
                                             caution: resolvedCaution, precomputedStamp: stamp) else { return nil }
        if !stamp.isDirectory {
            let isDataless = (stamp.flags & UInt32(SF_DATALESS)) != 0
            if !isDataless {
                guard record.file.bytes == item.allocatedBytes, stamp.size == item.logicalBytes else { return nil }
            }
            guard Self.matchesModified(item.modifiedAt, stamp: stamp) else { return nil }
        }
        queued[record.file.path] = record
        return record.file
    }

    package func unqueue(_ id: UUID) {
        if let path = queued.first(where: { $0.value.file.id == id })?.key { queued[path] = nil }
    }

    package func requiresRecovery(_ id: UUID) -> Bool { records[id]?.recoveryIssue != nil }
    package func trashPath(_ id: UUID) -> String? { records[id]?.trashName.map { "~/.Trash/" + $0 } }

    package func trashIssue() -> String? {
        let path = home + "/.Trash"
        guard !exclusions.contains(path) else { return "Trash is excluded in Settings." }
        var data = stat()
        guard lstat("/System/Volumes/Data", &data) == 0,
              let directory = try? Directory(path, device: data.st_dev, searchOnly: true),
              faccessat(directory.fd, ".", W_OK | X_OK, 0) == 0 else {
            return "DiskPulse can’t write to ~/.Trash. Check folder permissions and try again."
        }
        return nil
    }

    package func invalidateReview() {
        reviewed.removeAll()
        reviewGeneration = UUID()
        imageCheck?.cancel()
        imageCheck = nil
    }

    package func discover() -> CleanupInventory {
        records.removeAll()
        invalidateReview()
        var result = CleanupInventory()
        var data = stat()
        guard lstat("/System/Volumes/Data", &data) == 0, let root = try? Directory(home, device: data.st_dev) else {
            return CleanupInventory(notices: ["Cleanup requires a local home on the startup data volume."])
        }
        // Explicit picks are not subject to directory order or browsing limits.
        for pick in queued.values {
            guard !Task.isCancelled else { return CleanupInventory() }
            if pick.file.category == .selected {
                guard let parent = try? Directory(pick.originalFolder, device: pick.stamp.device,
                                                  inode: pick.originalParent, allowExternalOwner: true),
                      let fresh = selectedCandidate(parent: parent, name: pick.file.name,
                                                    displayPath: pick.file.path, bytes: pick.file.bytes,
                                                    caution: pick.file.caution),
                      fresh.stamp == pick.stamp else { continue }
            } else {
                guard let parent = try? Directory(pick.originalFolder, device: root.device, inode: pick.originalParent),
                      let fresh = candidate(pick.file.category, parent: parent, name: pick.file.name),
                      fresh.stamp == pick.stamp else { continue }
            }
            records[pick.file.id] = pick
            result.files.append(pick.file)
        }
        for category in CleanupCategory.discoverableCases {
            var remaining = entryLimit
            let path = home + "/" + category.root
            guard !exclusions.contains(path) else {
                result.notices.append(category.rawValue + " excluded in Settings.")
                continue
            }
            do {
                let base = try Directory(path, device: root.device)
                var folders = [path]
                if category == .logs {
                    let names = try base.names(limit: entryLimit)
                    let projects = names.prefix(entryLimit).filter { $0.contains("-") }
                    if names.count > entryLimit || projects.count > projectLimit {
                        result.notices.append("Xcode project list limited. Queued files are checked separately.")
                    }
                    folders = projects.prefix(projectLimit).map { path + "/" + $0 + "/Logs/Build" }
                }
                for folder in folders where !exclusions.contains(folder) {
                    guard !Task.isCancelled else { break }
                    let parent: Directory
                    do { parent = try Directory(folder, device: root.device) }
                    catch DirectoryError.missing { continue }
                    let names = try parent.names(limit: remaining)
                    for name in names.prefix(remaining) {
                        guard let record = candidate(category, parent: parent, name: name) else { continue }
                        if let pick = queued[record.file.path], records[pick.file.id] != nil { continue }
                        records[record.file.id] = record
                        result.files.append(record.file)
                    }
                    // names reads one extra entry to distinguish an exact fit from truncation.
                    if names.count > remaining {
                        result.notices.append("\(category.rawValue) limited to \(entryLimit) entries. Queued files are checked separately.")
                        break
                    }
                    remaining -= names.count
                }
            } catch DirectoryError.missing {
                continue
            } catch { result.notices.append(category.rawValue + " could not be fully checked.") }
        }
        result.files.sort { $0.bytes > $1.bytes }
        return result
    }

    private func mountedImages(review: Bool) async -> [String]? {
        // Only concurrent, read-only checks may share a probe. Execution always probes afresh.
        guard review else { return await imageProbe() }
        if let imageCheck { return await imageCheck.value }
        let generation = reviewGeneration
        let task = Task { [imageProbe] in await imageProbe() }
        imageCheck = task
        let paths = await task.value
        if generation == reviewGeneration { imageCheck = nil }
        return paths
    }

    // APFS increments this counter on data writes, even if size and mtime are restored.
    // Ask for returned attributes so an unsupported counter is never treated as zero.
    private static func writeGeneration(_ fd: Int32) -> UInt32? {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_GEN_COUNT)
        // Packed response: length, attribute_set_t, generation.
        var values = [UInt32](repeating: 0, count: 7)
        let length = values.count * MemoryLayout<UInt32>.size
        guard fgetattrlist(fd, &request, &values, length, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0,
              values[0] == length, values[1] & UInt32(ATTR_CMN_GEN_COUNT) != 0 else { return nil }
        return values[6]
    }

    private func validate(_ record: Record, review: Bool = false) async throws -> (Directory, Fingerprint) {
        try Task.checkCancellation()
        if let issue = record.recoveryIssue { throw Blocked(issue) }
        let stamp = record.stamp
        let name = record.currentName
        let path = record.trashParent == nil ? record.originalFolder : home + "/.Trash"
        let full = path + "/" + name
        guard !exclusions.contains(record.file.path, includesSubtrees: stamp.isDirectory),
              !exclusions.contains(full, includesSubtrees: stamp.isDirectory) else {
            throw Blocked("Excluded in Settings.")
        }
        let checkMounted = record.file.category == .selected || record.file.name.lowercased().hasSuffix(".dmg")
        if checkMounted {
            guard let paths = await mountedImages(review: review) else {
                throw Blocked("Couldn’t verify mounted disk images.")
            }
            let normalizedFull = RuleEngine.normalizedPath(full, home: home)
            for image in paths {
                var s = stat()
                let normalizedImage = RuleEngine.normalizedPath(image, home: home)
                if image == full || normalizedImage == normalizedFull ||
                    (stamp.isDirectory && (image.hasPrefix(full + "/") || normalizedImage.hasPrefix(normalizedFull + "/"))) ||
                    (stat(image, &s) == 0 && s.st_dev == stamp.device && s.st_ino == stamp.inode) {
                    throw Blocked("Eject the mounted image first.")
                }
            }
        }
        try Task.checkCancellation()
        let allowProtected = record.file.category == .selected
        let dir = try Directory(path, device: stamp.device, inode: record.trashParent ?? record.originalParent,
                                searchOnly: record.trashParent != nil, allowExternalOwner: allowProtected)
        guard faccessat(dir.fd, ".", W_OK | X_OK, 0) == 0 else {
            throw Blocked("Folder is read-only or not writable.")
        }
        let fresh = try dir.file(name, allowProtected: allowProtected)
        // macOS can update ctime asynchronously after a move into Trash. Only accept
        // that difference for our own move, with the original write generation.
        if record.trashParent != nil, record.trashGeneration != nil {
            guard stamp.matchesMove(fresh) else { throw Blocked("File changed since selection.") }
            if review { close(try verifiedPin(record, in: dir, matching: fresh).fd) }
        } else if fresh != stamp {
            throw Blocked("File changed since selection.")
        }
        // The process walk is blocking. Independent reviews can run it off the store actor.
        let checkIdle = idleCheck
        try await Task.detached(priority: .userInitiated) { try checkIdle(full) }.value
        return (dir, fresh)
    }

    private func verifiedPin(_ record: Record, in directory: Directory, matching stamp: Fingerprint) throws -> (fd: Int32, generation: UInt32?) {
        let pin = openat(directory.fd, record.currentName, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard pin >= 0 else { throw Blocked("Unable to verify the selected file.") }
        let generation = Self.writeGeneration(pin)
        var info = stat()
        let allowProtected = record.file.category == .selected
        guard record.trashGeneration == nil || record.trashGeneration == generation,
              fstat(pin, &info) == 0, (try? Fingerprint(info, allowProtected: allowProtected)) == stamp else {
            close(pin)
            throw Blocked("File changed since selection.")
        }
        return (pin, generation)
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
            let generation = reviewGeneration
            _ = try await validate(record, review: true)
            guard !Task.isCancelled, generation == reviewGeneration, records[id]?.stamp == record.stamp else { return "Selection expired." }
            reviewed.insert(id)
            return nil
        } catch { return (error as? Blocked)?.reason ?? "Check failed." }
    }

    package func perform(_ action: CleanupAction, id: UUID) async -> String? {
        guard var record = records[id], action.fromTrash == (record.trashParent != nil),
              reviewed.remove(id) != nil else { return "Review this file again." }
        do {
            let (source, fresh) = try await validate(record)
            guard !Task.isCancelled, records[id]?.stamp == record.stamp else { return "Cancelled." }
            let (pin, generation) = try verifiedPin(record, in: source, matching: fresh)
            defer { close(pin) }
            record.stamp = fresh
            let name = record.currentName
            if action.permanent {
                try commit(record, from: source, pin: pin, generation: generation, operation: .remove)
            } else {
                guard !exclusions.contains(home + "/.Trash/" + name) else { throw Blocked("Trash excluded in Settings.") }
                let destination: Directory
                let allowProtected = record.file.category == .selected
                if action == .trash {
                    if let trash = try? Directory(home + "/.Trash", device: record.stamp.device, searchOnly: true) {
                        destination = trash
                    } else if (try? Directory(home + "/.Trash", searchOnly: true)) != nil {
                        throw Blocked("Can’t move items from another volume to ~/.Trash. Use Delete permanently instead.")
                    } else {
                        throw Blocked("Can’t access ~/.Trash. Check folder permissions and try again.")
                    }
                } else {
                    destination = try Directory(record.originalFolder, device: record.stamp.device,
                                                inode: record.originalParent, allowExternalOwner: allowProtected)
                }
                let target = try destinationName(record.file.name, in: destination, trash: action == .trash)
                try commit(record, from: source, pin: pin, generation: generation, operation: .move(destination, target))
                #if DEBUG
                afterMove?()
                #endif
                // A public path can already contain somebody else's file. Never move it back.
                guard destination.stillAtPath, let moved = try? destination.file(target, allowProtected: allowProtected),
                      record.stamp.matchesMove(moved) else {
                    let folder = destination.currentPath ?? destination.path
                    let issue = "Destination changed after the move. Check \(folder)/\(target)."
                    records[id]?.recoveryIssue = issue
                    throw Blocked(issue)
                }
                record.stamp = moved
                if action == .trash {
                    record.trashGeneration = generation
                    record.trashParent = destination.inode
                    record.trashName = target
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

    // Never overwrite. A racing arrival after this probe still fails RENAME_EXCL.
    private func destinationName(_ name: String, in directory: Directory, trash: Bool) throws -> String {
        var existing = stat()
        if fstatat(directory.fd, name, &existing, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Blocked("Destination cannot be checked.") }
            return name
        }
        guard trash else { throw Blocked("Destination already exists. Nothing overwritten.") }
        let ext = (name as NSString).pathExtension
        var stem = (name as NSString).deletingPathExtension
        if stem.utf8.count > 200 { stem = String(stem.prefix(45)) }
        if stem.utf8.count > 200 { stem = "DiskPulse" }
        return ext.isEmpty ? (stem + "-" + UUID().uuidString) : (stem + "-" + UUID().uuidString + "." + ext)
    }

    private enum Operation {
        case move(Directory, String)
        case remove
    }

    // Only a private claim can be rolled back. Verify it before publishing to
    // Downloads or Trash, or permanently removing the selected file.
    private func commit(_ record: Record, from source: Directory, pin: Int32,
                        generation: UInt32?, operation: Operation) throws {
        let name = record.currentName
        var paths = [record.file.path, source.path + "/" + name]
        if case .move(let destination, let target) = operation {
            paths.append(destination.path + "/" + target)
            paths.append(destination.path + "/" + record.file.name)
        }
        let folder = ".diskpulse-" + UUID().uuidString
        guard mkdirat(source.fd, folder, 0o700) == 0 else { throw Blocked("Can’t create a private working folder.") }
        defer { _ = unlinkat(source.fd, folder, AT_REMOVEDIR) }
        let allowProtected = record.file.category == .selected
        let holding = try Directory(folder, device: source.device, relativeTo: source)
        guard try source.file(name, allowProtected: allowProtected) == record.stamp else { throw Blocked("File changed.") }
        #if DEBUG
        try beforeClaim?()
        #endif
        let claimed = exclusions.allowing(paths, includesSubtrees: record.stamp.isDirectory) {
            source.stillAtPath && holding.stillAtPath &&
                renameatx_np(source.fd, name, holding.fd, name, UInt32(RENAME_EXCL)) == 0
        }
        guard claimed == true else {
            throw Blocked(claimed == nil ? "Excluded in Settings." : "Couldn’t secure the selected file.")
        }
        do {
            guard let captured = try? holding.file(name, allowProtected: allowProtected), record.stamp.matchesMove(captured) else {
                throw Blocked("File changed during the move.")
            }
            #if DEBUG
            if case .remove = operation { beforeUnlink?() }
            #endif
            // For permanent removal, the kernel can check for busy files atomically.
            // Moves and older systems still need the second process walk after the claim.
            let flags: Int32
            if case .remove = operation {
                flags = record.stamp.isDirectory ? AT_REMOVEDIR : removalFlags
            } else {
                flags = 0
            }
            if flags == 0 || record.stamp.isDirectory { try idleCheck(holding.path + "/" + name) }
            let committed: Void? = try exclusions.allowing(paths, includesSubtrees: record.stamp.isDirectory) {
                if let generation, Self.writeGeneration(pin) != generation {
                    throw Blocked("File changed during the move.")
                }
                guard source.stillAtPath, holding.stillAtPath,
                      (try? holding.file(name, allowProtected: allowProtected)) == captured else {
                    throw Blocked("File or folder changed during the move.")
                }
                switch operation {
                case .move(let destination, let target):
                    guard destination.stillAtPath else { throw Blocked("Destination folder changed.") }
                    guard renameatx_np(holding.fd, name, destination.fd, target, UInt32(RENAME_EXCL)) == 0 else {
                        throw Blocked(errno == EEXIST ? "Destination already exists. Nothing overwritten." : "Move denied or unavailable.")
                    }
                case .remove:
                    var didUnlink = false
                    if record.stamp.isDirectory {
                        try Self.preflightDirectoryTree(in: holding.fd, name: name, expectedDevice: source.device, depth: 0)
                        try Self.removeDirectoryContents(in: holding.fd, name: name, expectedDevice: source.device,
                                                         fileRemovalFlags: removalFlags, didUnlink: &didUnlink)
                    }
                    guard unlinkat(holding.fd, name, flags) == 0 else {
                        throw Blocked(errno == EBUSY ? "File in use." : "Deletion failed.", partial: didUnlink)
                    }
                }
            }
            guard committed != nil else { throw Blocked("Excluded in Settings.") }
        } catch {
            let blocked = error as? Blocked
            throw rollBack(record, source, holding,
                           reason: blocked?.reason ?? "Operation failed.",
                           partiallyRemoved: blocked?.partial == true)
        }
    }

    private static let maxDirectoryDepth = 128

    /// Lists a claimed directory on `expectedDevice` and closes its stream before returning to avoid
    /// FD exhaustion and readdir/removal races.
    private static func listClaimedDirectory(in parentFD: Int32, name: String, expectedDevice: dev_t,
                                             verifyWritableAndFlags: Bool) throws -> [(name: String, isSubdir: Bool, isRegularFile: Bool)] {
        let listFD = openat(parentFD, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard listFD >= 0 else { throw Blocked("Can’t open folder for removal.") }
        var dirStat = stat()
        guard fstat(listFD, &dirStat) == 0, dirStat.st_dev == expectedDevice else {
            close(listFD)
            throw Blocked("Folder contains a mounted volume or filesystem.")
        }
        if verifyWritableAndFlags, faccessat(listFD, ".", W_OK | X_OK, 0) != 0 {
            close(listFD)
            throw Blocked("Permission denied while checking folder contents.")
        }
        guard let stream = fdopendir(listFD) else {
            close(listFD)
            throw Blocked("Can’t read folder contents for removal.")
        }
        defer { closedir(stream) }
        var collected = [(name: String, isSubdir: Bool, isRegularFile: Bool)]()
        while true {
            errno = 0
            guard let entryPtr = readdir(stream) else {
                if errno != 0 { throw Blocked("Incomplete folder listing.") }
                break
            }
            let length = Int(entryPtr.pointee.d_namlen)
            guard let entry = withUnsafeBytes(of: entryPtr.pointee.d_name, {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }) else {
                throw Blocked("Folder contains an unreadable filename.")
            }
            if entry == "." || entry == ".." { continue }
            var st = stat()
            guard fstatat(listFD, entry, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Blocked("Folder contents changed.")
            }
            guard st.st_dev == expectedDevice else {
                throw Blocked("Folder contains a mounted volume or filesystem.")
            }
            if verifyWritableAndFlags,
               st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) != 0 {
                throw Blocked("Folder contains a locked or macOS-protected item.")
            }
            let type = st.st_mode & S_IFMT
            collected.append((entry, type == S_IFDIR, type == S_IFREG))
        }
        return collected
    }

    /// Verifies mount boundaries, writability, and flags across a claimed directory tree before removing anything.
    private static func preflightDirectoryTree(in parentFD: Int32, name: String, expectedDevice: dev_t, depth: Int) throws {
        guard depth <= maxDirectoryDepth else { throw Blocked("Folder nesting is too deep to remove safely.") }
        let entries = try listClaimedDirectory(in: parentFD, name: name, expectedDevice: expectedDevice,
                                               verifyWritableAndFlags: true)
        let subdirs = entries.filter(\.isSubdir)
        guard !subdirs.isEmpty else { return }
        let reopenFD = openat(parentFD, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard reopenFD >= 0 else { throw Blocked("Folder changed during check.") }
        defer { close(reopenFD) }
        for sub in subdirs {
            try preflightDirectoryTree(in: reopenFD, name: sub.name, expectedDevice: expectedDevice, depth: depth + 1)
        }
    }

    /// Recursively empties a directory that has already been privately claimed inside `holding.fd`.
    private static func removeDirectoryContents(in parentFD: Int32, name: String, expectedDevice: dev_t,
                                                fileRemovalFlags: Int32, didUnlink: inout Bool, depth: Int = 0) throws {
        do {
            guard depth <= maxDirectoryDepth else { throw Blocked("Folder nesting is too deep to remove safely.") }
            let entries = try listClaimedDirectory(in: parentFD, name: name, expectedDevice: expectedDevice,
                                                   verifyWritableAndFlags: false)
            guard !entries.isEmpty else { return }
            let dirFD = openat(parentFD, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard dirFD >= 0 else { throw Blocked("Can’t open folder for removal.") }
            defer { close(dirFD) }
            for item in entries {
                let entry = item.name
                if item.isSubdir {
                    try removeDirectoryContents(in: dirFD, name: entry, expectedDevice: expectedDevice,
                                                fileRemovalFlags: fileRemovalFlags, didUnlink: &didUnlink, depth: depth + 1)
                }
                let entryFlags: Int32 = item.isSubdir ? AT_REMOVEDIR : (item.isRegularFile ? fileRemovalFlags : 0)
                guard unlinkat(dirFD, entry, entryFlags) == 0 else {
                    throw Blocked(errno == EBUSY ? "File in use inside folder." :
                        (errno == EACCES || errno == EPERM
                            ? "Permission denied while removing folder contents."
                            : "Deletion failed while removing folder contents."))
                }
                didUnlink = true
            }
        } catch let blocked as Blocked where didUnlink && !blocked.partial {
            throw Blocked(blocked.reason, partial: true)
        }
    }

    private func rollBack(_ record: Record, _ source: Directory, _ holding: Directory, reason: String,
                          partiallyRemoved: Bool = false) -> Blocked {
        let name = record.currentName
        guard renameatx_np(holding.fd, name, source.fd, name, UInt32(RENAME_EXCL)) == 0 else {
            let location = holding.currentPath.map { "\($0)/\(name)" } ??
                "the relocated folder \((holding.path as NSString).lastPathComponent) for \(name)"
            let issue = "Couldn’t put back the file. Check \(location)."
            records[record.file.id]?.recoveryIssue = issue
            return Blocked(issue)
        }
        if partiallyRemoved {
            let folder = source.currentPath ?? source.path
            let issue = reason + " Some contents were removed before stopping. Check \(folder)/\(name)."
            records[record.file.id]?.recoveryIssue = issue
            return Blocked(issue)
        }
        guard source.stillAtPath,
              let restored = try? source.file(name, allowProtected: record.file.category == .selected),
              record.stamp.matchesMove(restored) else {
            let folder = source.currentPath ?? source.path
            let issue = reason + " The entry was moved back, but its identity or location changed. Check \(folder)/\(name)."
            records[record.file.id]?.recoveryIssue = issue
            return Blocked(issue)
        }
        // Only adopt the new ctime of the same object after a verified rollback.
        records[record.file.id]?.stamp = restored
        let location = record.trashParent == nil ? "its original folder" : "Trash"
        return Blocked(reason + " File returned to \(location).")
    }

    package func reading() async -> CleanupReading? {
        if let readingProbe { return await readingProbe() }
        if let reading = await APFSVolumeCollector.cleanupReading() { return reading }
        guard let snapshot = try? await collector.collectContainerSnapshot() else { return nil }
        return CleanupReading(container: snapshot.containerReference, capacity: snapshot.capacityCeilingBytes,
                              free: snapshot.strictFreeBytes, timestamp: snapshot.timestamp)
    }
}
