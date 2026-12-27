import Foundation

/// Avoids `URL.standardizedFileURL` where its result is known. That costs microseconds per
/// path, and for some paths it also asks the file system whether they exist.
nonisolated enum StandardizedFilePath {
    /// `URL(filePath: path).standardizedFileURL.path`, or an equivalent spelling of it.
    static func path(for path: String) -> String {
        isStandard(path) ? path : URL(filePath: path).standardizedFileURL.path
    }

    /// Whether standardizing cannot change the path. Many other paths don't change either.
    static func isStandard(_ path: String) -> Bool {
        var path = path
        return path.withUTF8 { path in
            lastComponent(of: path) != nil && !path.starts(with: "/private".utf8) && !path.starts(with: "/var/automount".utf8)
        }
    }

    /// The name at the end of an absolute path, or `nil` if the path has empty, "." or ".."
    /// components. Otherwise standardizing can only remove components from its start, such
    /// as "/private", so the name stays.
    static func lastComponent(of path: UnsafeBufferPointer<UInt8>) -> Slice<UnsafeBufferPointer<UInt8>>? {
        // Foundation cannot handle a null character, or a path above the system's limit.
        guard path.count > 1, path.count < Int(PATH_MAX), path[0] == 0x2F else { return nil }
        var componentStart = 1
        for position in 1...path.count {
            if position < path.count {
                if path[position] == 0 { return nil }
                guard path[position] == 0x2F else { continue }
            }
            switch position - componentStart {
            case 0: return nil
            case 1 where path[componentStart] == 0x2E: return nil
            case 2 where path[componentStart] == 0x2E && path[componentStart + 1] == 0x2E: return nil
            default: break
            }
            if position < path.count { componentStart = position + 1 }
        }
        return path[componentStart...]
    }
}
