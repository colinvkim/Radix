/// Folders by their paths, to find the ones a path is in without a tree that has them all.
nonisolated struct FolderPathIndex<Value> {
    private var values: [String: Value] = [:]
    /// Most paths above an item aren't in the index, and this tells without hashing them.
    private var lengths: Set<Int> = []

    var isEmpty: Bool { values.isEmpty }

    mutating func insert(_ value: Value, at path: String) {
        values[path] = value
        lengths.insert(path.utf8.count)
    }

    /// Whether `path` is somewhere below a folder that satisfies `predicate`.
    func contains(_ path: String, where predicate: (Value) -> Bool = { _ in true }) -> Bool {
        let bytes = path.utf8
        var length = 0
        for byte in bytes {
            if byte == UInt8(ascii: "/"), lengths.contains(length),
               let value = values[String(decoding: bytes.prefix(length), as: UTF8.self)], predicate(value) {
                return true
            }
            length += 1
        }
        return false
    }
}
