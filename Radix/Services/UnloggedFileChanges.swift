import Darwin
import Foundation

/// Finds files that changed without a filesystem event. macOS reports a write only
/// once the file is closed, so a database or log that stays open can grow unnoticed.
nonisolated enum UnloggedFileChanges {
    /// Regular files that processes of this user have open for writing. Processes of
    /// other users don't reveal theirs.
    static func filesOpenForWriting(cancellation: ParallelCancellation) throws -> Set<String> {
        var processIDs = [pid_t](repeating: 0, count: max(Int(proc_listallpids(nil, 0)), 0) + 256)
        let processCount = proc_listallpids(&processIDs, Int32(processIDs.count * MemoryLayout<pid_t>.stride))
        var paths = Set<String>()
        for processID in processIDs.prefix(max(Int(processCount), 0)) {
            try cancellation.check()
            for descriptor in fileDescriptors(of: processID) where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
                try cancellation.check()
                var file = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(
                    processID, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, size
                ) == size,
                    file.pfi.fi_openflags & UInt32(FWRITE) != 0,
                    file.pvip.vip_vi.vi_stat.vst_mode & S_IFMT == S_IFREG else { continue }
                paths.insert(withUnsafeBytes(of: &file.pvip.vip_path) { bytes in
                    String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
                })
            }
        }
        return paths
    }

    private static func fileDescriptors(of processID: pid_t) -> ArraySlice<proc_fdinfo> {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let byteCount = proc_pidinfo(processID, PROC_PIDLISTFDS, 0, nil, 0)
        guard byteCount > 0 else { return [] }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(byteCount) / stride + 32)
        let filled = proc_pidinfo(processID, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        return descriptors.prefix(max(Int(filled), 0) / stride)
    }

    /// Whether a file's size or date on disk no longer matches its record.
    static func isOutdated(_ node: FileNodeRecord) -> Bool {
        var status = stat()
        guard lstat(node.id, &status) == 0 else { return true }
        let modified = TimeInterval(status.st_mtimespec.tv_sec) + TimeInterval(status.st_mtimespec.tv_nsec) / 1e9
        return Int64(status.st_size) != node.logicalSize
            || Int64(status.st_blocks) * 512 != node.unduplicatedAllocatedSize
            || abs(modified - (node.lastModified?.timeIntervalSince1970 ?? 0)) > 0.001
    }

    static func modificationDate(ofFileAt path: String) -> Date? {
        var status = stat()
        guard lstat(path, &status) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec))
    }
}
