import Darwin
import Foundation

public final class ProcessAttributionSampler: ProcessSampling, Sendable {
    public init() {}

    private struct Identity: Hashable {
        let device: UInt32
        let inode: UInt64
    }

    public func sampleOpenProcesses(forPaths targetPaths: [String]) async -> [String: ProcessAttribution] {
        // Leave a few milliseconds for the last kernel call and buffer cleanup.
        let deadline = ContinuousClock.now + .milliseconds(395)
        var pending: [String: [String]] = [:]
        var aliases: [Identity: [String]] = [:]
        for path in targetPaths where path.hasPrefix("/") {
            guard !Task.isCancelled, .now < deadline else { return [:] }
            let key = Self.normalized(path)
            pending[key, default: []].append(path)
            // A vnode can report a different hard link from the one the caller opened.
            var st = stat()
            if lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink > 1 {
                let identity = Identity(device: UInt32(bitPattern: st.st_dev), inode: st.st_ino)
                aliases[identity, default: []].append(key)
            }
        }
        guard !pending.isEmpty else { return [:] }
        let uid = geteuid()
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 128)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [:] }
        var matches: [String: ProcessAttribution] = [:]
        var vnode = vnode_fdinfowithpath()
        let vnodeSize = Int32(MemoryLayout.size(ofValue: vnode))
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo]()
        // Check the caller first, then follow the kernel’s process list.
        let current = getpid()
        let candidates = [current] + pids.prefix(Int(count)).filter { $0 > 0 && $0 != current }
        for pid in candidates {
            guard !Task.isCancelled, .now < deadline, !pending.isEmpty else { break }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == uid else { continue }
            let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard bytes > 0 else { continue }
            let capacity = min(Int(bytes) / stride + 32, 65_536)
            if descriptors.count < capacity { descriptors = Array(repeating: proc_fdinfo(), count: capacity) }
            let returned = descriptors.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard returned > 0 else { continue }
            var attribution: ProcessAttribution?
            for descriptor in descriptors.prefix(Int(returned) / stride) where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
                guard !Task.isCancelled, .now < deadline, !pending.isEmpty else { return matches }
                guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, vnodeSize) == vnodeSize else {
                    continue
                }
                let path = withUnsafeBytes(of: &vnode.pvip.vip_path) { Self.string($0) }
                guard let path, path.hasPrefix("/") else { continue }
                let metadata = vnode.pvip.vip_vi.vi_stat
                let identity = Identity(device: metadata.vst_dev, inode: metadata.vst_ino)
                var keys = aliases[identity] ?? []
                // Test whole components so /tmp/app never matches /tmp/apple.
                var ancestor = Self.normalized(path)[...]
                while true {
                    let key = String(ancestor)
                    if pending[key] != nil { keys.append(key) }
                    guard ancestor != "/", let slash = ancestor.lastIndex(of: "/") else { break }
                    ancestor = slash == ancestor.startIndex ? ancestor.prefix(1) : ancestor[..<slash]
                }
                guard !keys.isEmpty else { continue }
                if attribution == nil {
                    guard let name = Self.processName(pid) else { break }
                    attribution = ProcessAttribution(
                        confidence: .observedOpen, processName: name, pid: pid, ownerLabel: name, observedAt: Date()
                    )
                }
                // libproc returns kernel flags. FWRITE covers both write-only and
                // read/write descriptors. A reader is a fallback until the deadline.
                let writable = vnode.pfi.fi_openflags & UInt32(FWRITE) != 0
                for key in keys {
                    for target in pending[key] ?? [] where writable || matches[target] == nil {
                        matches[target] = attribution
                    }
                    if writable { pending[key] = nil }
                }
            }
        }
        return matches
    }

    private static func normalized(_ path: String) -> String {
        var value = path
        let data = "/System/Volumes/Data"
        if value.hasPrefix(data + "/") { value.removeFirst(data.count) }
        if value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        for prefix in ["/tmp", "/var", "/etc"] where value == prefix || value.hasPrefix(prefix + "/") {
            return "/private" + value
        }
        return value
    }

    private static func string(_ bytes: UnsafeRawBufferPointer) -> String? {
        guard let end = bytes.firstIndex(of: 0), end > 0 else { return nil }
        return String(bytes: bytes[..<end], encoding: .utf8)
    }

    private static func processName(_ pid: pid_t) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE is a compound C macro unavailable to Swift.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return buffer.withUnsafeMutableBytes { bytes in
            guard proc_pidpath(pid, bytes.baseAddress, UInt32(bytes.count)) > 0,
                  let path = string(UnsafeRawBufferPointer(bytes)) else { return nil }
            return (path as NSString).lastPathComponent
        }
    }
}
