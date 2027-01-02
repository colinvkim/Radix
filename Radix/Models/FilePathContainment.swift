import Darwin

/// Relates paths by their slash-separated components. Comparing by `Character`
/// would not do: a slash followed by a combining mark forms a single one, which
/// hides a file whose name starts with that mark from its own folder.
nonisolated enum FilePathContainment {
    /// The part of `path` below `rootPath`, or `nil` when it lies elsewhere. The
    /// two may spell the root differently, as long as it is canonically equivalent.
    static func remainder(of path: String, below rootPath: String) -> Substring? {
        if let length = exactPrefixLength(of: path, below: rootPath) {
            return Substring(path.utf8.dropFirst(length))
        }
        let slash = UInt8(ascii: "/")
        let root = Substring(rootPath.utf8.last == slash ? rootPath.utf8.dropLast() : rootPath.utf8[...])
        var remainingSlashCount = root.utf8.count(where: { $0 == slash })
        for index in path.utf8.indices where path.utf8[index] == slash {
            guard remainingSlashCount == 0 else {
                remainingSlashCount -= 1
                continue
            }
            guard Substring(path.utf8[..<index]) == root else { return nil }
            return Substring(path.utf8[path.utf8.index(after: index)...])
        }
        return nil
    }

    /// The path of the folder that an absolute path is in, or `nil` for "/" and names.
    static func parentPath(of path: String) -> String? {
        let bytes = path.utf8
        guard path != "/", let separator = bytes.lastIndex(of: UInt8(ascii: "/")) else { return nil }
        return separator == bytes.startIndex ? "/" : String(Substring(bytes[..<separator]))
    }

    /// The length of the root and its separator when `path` starts with those
    /// exact bytes. Paths may still match by equivalence when it doesn't.
    static func exactPrefixLength(of path: some StringProtocol, below rootPath: String) -> Int? {
        let slash = UInt8(ascii: "/")
        return path.utf8.withContiguousStorageIfAvailable { path in
            rootPath.utf8.withContiguousStorageIfAvailable { root -> Int? in
                guard let rootBytes = root.baseAddress, path.count >= root.count,
                      memcmp(path.baseAddress!, rootBytes, root.count) == 0 else { return nil }
                if root.last == slash { return root.count }
                return path.count > root.count && path[root.count] == slash ? root.count + 1 : nil
            } ?? nil
        } ?? nil
    }

    static func isSafeSubpath(_ path: String, of rootPath: String) -> Bool {
        guard path != rootPath else { return true }
        guard let remainder = remainder(of: path, below: rootPath) else { return false }

        var componentLength = 0
        var componentIsAllDots = true
        for byte in remainder.utf8 {
            if byte == UInt8(ascii: "/") {
                guard isSafeComponent(length: componentLength, isAllDots: componentIsAllDots) else {
                    return false
                }
                componentLength = 0
                componentIsAllDots = true
            } else {
                componentLength += 1
                componentIsAllDots = componentIsAllDots && byte == UInt8(ascii: ".")
            }
        }
        return isSafeComponent(length: componentLength, isAllDots: componentIsAllDots)
    }

    private static func isSafeComponent(length: Int, isAllDots: Bool) -> Bool {
        length > 0 && !(isAllDots && length <= 2)
    }
}
