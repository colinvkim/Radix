nonisolated enum FilePathContainment {
    static func isSafeSubpath(_ path: String, of rootPath: String) -> Bool {
        guard path != rootPath else { return true }
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(rootPrefix) else { return false }

        var componentLength = 0
        var componentIsAllDots = true
        for byte in path.dropFirst(rootPrefix.count).utf8 {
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
