import Foundation

/// Which nodes have a path that is their parent's path plus their own name.
///
/// A path search follows those from parent to child, so it reads each folder name
/// once instead of building millions of paths. All other nodes, such as synthetic
/// ones, are matched by their complete URL path.
nonisolated struct FileSearchPaths: Sendable {
    /// Marks nodes that need their complete URL path.
    static let noParent = UInt32.max

    /// Offset of the parent of each node.
    private let parents: [UInt32]
    /// The same for the nodes from `firstAddedOffset` on.
    private var addedParents: [UInt32] = []
    private var firstAddedOffset = Int.max

    /// The records must be those of `nodeIndices`.
    init(
        records: FileNodeRecords,
        nodeIndices: [FileTreeNodeIndex],
        treeStore: FileTreeStore,
        cancellation: ParallelCancellation
    ) throws {
        parents = try Self.parents(
            of: nodeIndices, at: 0, records: records, treeStore: treeStore, cancellation: cancellation
        )
    }

    /// Adds nodes to those of the tree that `treeStore` came from. The parents of all of
    /// them must be among them too.
    func adding(
        _ nodeIndices: [FileTreeNodeIndex],
        at firstOffset: Int,
        records: FileNodeRecords,
        treeStore: FileTreeStore,
        cancellation: ParallelCancellation
    ) throws -> Self {
        var result = self
        result.firstAddedOffset = firstOffset
        result.addedParents = try Self.parents(
            of: nodeIndices, at: firstOffset, records: records, treeStore: treeStore, cancellation: cancellation
        )
        return result
    }

    @inline(__always)
    func parent(of offset: Int) -> UInt32 {
        offset < firstAddedOffset ? parents[offset] : addedParents[offset - firstAddedOffset]
    }

    private static func parents(
        of nodeIndices: [FileTreeNodeIndex],
        at firstOffset: Int,
        records: FileNodeRecords,
        treeStore: FileTreeStore,
        cancellation: ParallelCancellation
    ) throws -> [UInt32] {
        let offsets = OffsetsByNode(nodeIndices, firstOffset: firstOffset, capacity: treeStore.nodeIndexUpperBound)
        return try ParallelWork.mapRanges(
            of: nodeIndices.count,
            size: FileSearchIndex.chunkSize,
            cancellation: cancellation
        ) { range in
            // Siblings often follow each other.
            var last: (parentOffset: UInt32, parentID: String, isOrdinary: Bool)?
            return try range.map { position in
                if position.isMultiple(of: 1_024) { try cancellation.check() }
                guard let parent = treeStore.parentIndex(of: nodeIndices[position]),
                      let parentOffset = offsets[parent] else { return Self.noParent }
                if last?.parentOffset != parentOffset {
                    var id = records[Int(parentOffset)].id
                    last = (parentOffset, id, id.withUTF8(FileNodeRecord.isOrdinaryPath))
                }
                let node = records[firstOffset + position]
                if let last, last.isOrdinary, node.hasOrdinaryName(below: last.parentID) { return parentOffset }
                return Self.isPath(of: node, below: records[Int(parentOffset)]) ? parentOffset : Self.noParent
            }
        }.flatMap { $0 }
    }

    /// The rule that decides for all nodes. For most of them, `hasOrdinaryName` is enough.
    ///
    /// Whether the node's path is `parent` plus "/" plus the node's name, with a "/"
    /// that is a character by itself.
    private static func isPath(
        of node: UnsafePointer<FileNodeRecord>,
        below parent: UnsafePointer<FileNodeRecord>
    ) -> Bool {
        guard !node.pointee.isSynthetic else { return false }
        var id = node.id
        var name = node.pointee.name
        var parentID = parent.id
        let isJoined = id.withUTF8 { id in
            name.withUTF8 { name in
                parentID.withUTF8 { parentID in
                    let prefixCount = parentID.last == 0x2F ? parentID.count - 1 : parentID.count
                    return !name.isEmpty
                        && !name.contains(0x2F)
                        && id.count == prefixCount + 1 + name.count
                        && id[prefixCount] == 0x2F
                        && memcmp(id.baseAddress!, parentID.baseAddress!, prefixCount) == 0
                        && memcmp(id.baseAddress! + prefixCount + 1, name.baseAddress!, name.count) == 0
                }
            }
        }
        // In an ID that ends with "/", that can still be part of a longer character.
        guard isJoined, parentID.utf8.last != 0x2F || parentID.hasSuffix("/"),
              hasPath(node, equalTo: &id) else { return false }
        // Between ASCII characters, a "/" is always a character by itself.
        let prefix = parentPathPrefix(for: parentID)
        let isAfterASCII = prefix.utf8.last.map { $0 < 0x80 } ?? true
        let isBeforeASCII = name.utf8.first.map { $0 < 0x80 } ?? true
        return (isAfterASCII || "\(prefix)/".last == "/") && (isBeforeASCII || "/\(name)".first == "/")
    }

    private static func hasPath(_ node: UnsafePointer<FileNodeRecord>, equalTo id: inout String) -> Bool {
        // A URL made from an ordinary absolute path has that path. Making one is slow.
        if node.pointee.explicitURL == nil, id.withUTF8(FileNodeRecord.isOrdinaryPath) { return true }
        // A URL can decompose accented letters, which makes no difference to a search.
        return node.pointee.url.path == id
    }
}

/// The part of a folder's ID that comes before the "/" in the IDs of its children.
nonisolated private func parentPathPrefix(for id: String) -> Substring {
    id.hasSuffix("/") ? id.dropLast() : id[...]
}

/// Maps node indices to offsets without storage for the whole backing scan when
/// only a small part of it is searched.
nonisolated private struct OffsetsByNode: Sendable {
    private var dense: [UInt32] = []
    private var sparse: [FileTreeNodeIndex: UInt32] = [:]

    init(_ nodeIndices: [FileTreeNodeIndex], firstOffset: Int, capacity: Int) {
        if capacity <= max(nodeIndices.count * 4, 4_096) {
            dense = [UInt32](repeating: .max, count: capacity)
            for (position, index) in nodeIndices.enumerated() {
                dense[Int(index.rawValue)] = UInt32(firstOffset + position)
            }
        } else {
            sparse.reserveCapacity(nodeIndices.count)
            for (position, index) in nodeIndices.enumerated() { sparse[index] = UInt32(firstOffset + position) }
        }
    }

    subscript(index: FileTreeNodeIndex) -> UInt32? {
        guard !dense.isEmpty else { return sparse[index] }
        let offset = dense[Int(index.rawValue)]
        return offset == .max ? nil : offset
    }
}

/// Finds a folded query with a "/" in it in the paths of nodes.
///
/// A path contains the query if its parent's path does, or if the query ends inside
/// the node's own name. The second needs the parent's path to end with the part of
/// the query before its last "/", and the name to start with the part after it.
nonisolated struct FileSearchPathQuery: Sendable {
    /// How much of each pattern the text so far ends with.
    fileprivate struct Progress: Sendable {
        var whole: Int32 = 0
        var parent: Int32 = 0
    }

    private let text: String
    private let paths: FileSearchPaths?
    private let alphabet: PathAlphabet
    private let whole: PathPattern
    private let parent: PathPattern
    private let namePrefix: String
    /// The prefix as plain names have it. Some characters outside ASCII are canonically
    /// equivalent to one in it.
    private let plainNamePrefix: [UInt8]

    /// The text must contain a "/". Without `paths`, this builds the path of every record.
    init(_ text: String, paths: FileSearchPaths?) {
        let separator = text.unicodeScalars.lastIndex(of: "/") ?? text.startIndex
        let parentText = String(text[..<separator])
        let alphabet = PathAlphabet([text, parentText])
        self.text = text
        self.paths = paths
        self.alphabet = alphabet
        whole = PathPattern(alphabet.symbols(of: text))
        parent = PathPattern(alphabet.symbols(of: parentText))
        namePrefix = String(text.unicodeScalars[separator...].dropFirst())
        plainNamePrefix = Array(namePrefix.precomposedStringWithCanonicalMapping.utf8)
    }

    func markMatches(
        in range: Range<Int>,
        of index: FileSearchIndex,
        records: FileNodeRecords,
        _ isMatch: inout [Bool],
        cancellation: ParallelCancellation
    ) throws {
        let chunk = index.chunks[range.lowerBound / FileSearchIndex.chunkSize]
        var memo = ProgressMemo(range: range)
        for (position, offset) in range.enumerated() {
            if position.isMultiple(of: 256) { try cancellation.check() }
            guard !isMatch[position] else { continue }
            guard let parentOffset = parentOffset(of: offset) else {
                isMatch[position] = matches(completePath: records[offset].pointee.url.path)
                continue
            }
            let progress = progress(at: parentOffset, of: index, records: records, memo: &memo)
            if whole.isComplete(progress.whole) {
                isMatch[position] = true
            } else if parent.isComplete(progress.parent) {
                isMatch[position] = chunk.traits[position].hasPlainName
                    ? chunk.text[chunk.nameRange(at: position)].starts(with: plainNamePrefix)
                    : chunk.otherName(at: position).hasPrefix(namePrefix)
            }
        }
    }

    /// Folding can join a "/" with the character before it. To match like the paths
    /// that are followed from parent to child, this folds each part by itself.
    private func matches(completePath path: String) -> Bool {
        guard paths != nil, let separator = path.lastIndex(of: "/"),
              separator == path.unicodeScalars.lastIndex(of: "/") else {
            return SearchNormalizer.normalize(path).contains(text)
        }
        var progress = Progress()
        for (offset, component) in path[..<separator].split(separator: "/", omittingEmptySubsequences: false).enumerated() {
            if offset > 0 { advance(&progress, by: 0x2F) }
            for symbol in alphabet.symbols(of: SearchNormalizer.normalize(String(component))) {
                advance(&progress, by: symbol)
            }
        }
        return whole.isComplete(progress.whole)
            || parent.isComplete(progress.parent)
            && SearchNormalizer.normalize(String(path[separator...].dropFirst())).hasPrefix(namePrefix)
    }

    private func parentOffset(of offset: Int) -> Int? {
        guard let parent = paths?.parent(of: offset), parent != FileSearchPaths.noParent else { return nil }
        return Int(parent)
    }

    /// The progress after the path of the folder at `offset`.
    private func progress(
        at offset: Int,
        of index: FileSearchIndex,
        records: FileNodeRecords,
        memo: inout ProgressMemo
    ) -> Progress {
        if let known = memo[offset] { return known }
        var pending: [Int] = []
        var current = offset
        var progress = Progress()
        while true {
            if let known = memo[current] {
                progress = known
                break
            }
            guard let parentOffset = parentOffset(of: current) else {
                let path = SearchNormalizer.normalize(String(parentPathPrefix(for: records[current].id)))
                for symbol in alphabet.symbols(of: path) { advance(&progress, by: symbol) }
                memo[current] = progress
                break
            }
            pending.append(current)
            current = parentOffset
        }
        for offset in pending.reversed() {
            let chunk = index.chunks[offset / FileSearchIndex.chunkSize]
            let position = offset % FileSearchIndex.chunkSize
            advance(&progress, by: 0x2F)
            if chunk.traits[position].hasPlainName {
                for byte in chunk.text[chunk.nameRange(at: position)] { advance(&progress, by: UInt32(byte)) }
            } else {
                for symbol in alphabet.symbols(of: chunk.otherName(at: position)) { advance(&progress, by: symbol) }
            }
            memo[offset] = progress
        }
        return progress
    }

    private func advance(_ progress: inout Progress, by symbol: UInt32) {
        guard !whole.isComplete(progress.whole) else { return }
        whole.advance(&progress.whole, by: symbol)
        parent.advance(&progress.parent, by: symbol)
    }
}

/// Progress for folders in one range, and for the few folders before it that
/// contain them.
nonisolated private struct ProgressMemo {
    private static let unknown = FileSearchPathQuery.Progress(whole: -1)
    private let range: Range<Int>
    private var inRange: [FileSearchPathQuery.Progress]
    private var outside: [Int: FileSearchPathQuery.Progress] = [:]

    init(range: Range<Int>) {
        self.range = range
        inRange = Array(repeating: Self.unknown, count: range.count)
    }

    subscript(offset: Int) -> FileSearchPathQuery.Progress? {
        get {
            guard range.contains(offset) else { return outside[offset] }
            let progress = inRange[offset - range.lowerBound]
            return progress.whole < 0 ? nil : progress
        }
        set {
            if range.contains(offset) {
                inRange[offset - range.lowerBound] = newValue ?? Self.unknown
            } else {
                outside[offset] = newValue
            }
        }
    }
}

/// Numbers the characters of a query. ASCII characters keep their value, so plain
/// names need no conversion. The others compare by canonical equivalence.
nonisolated private struct PathAlphabet: Sendable {
    private static let notInQuery = UInt32.max
    private var symbolsByCharacter: [Character: UInt32] = [:]

    init(_ texts: [String]) {
        // One text at a time, because joining them could join characters.
        for text in texts {
            for character in text where symbolsByCharacter[character] == nil {
                // Some characters outside ASCII are canonically equivalent to one in it.
                let composed = String(character).precomposedStringWithCanonicalMapping.utf8
                symbolsByCharacter[character] = composed.count == 1
                    ? UInt32(composed.first!)
                    : 0x80 + UInt32(symbolsByCharacter.count)
            }
        }
    }

    func symbols(of text: String) -> [UInt32] {
        text.map { character in
            character.utf8.count == 1
                ? UInt32(character.utf8.first!)
                : symbolsByCharacter[character] ?? Self.notInQuery
        }
    }
}

/// Finds a pattern in text that arrives in parts (Knuth–Morris–Pratt).
nonisolated private struct PathPattern: Sendable {
    private let symbols: [UInt32]
    /// For each prefix, the length of the longest shorter prefix it ends with.
    private let fallbacks: [Int32]

    init(_ symbols: [UInt32]) {
        self.symbols = symbols
        var fallbacks = [Int32](repeating: 0, count: symbols.count)
        var length = 0
        for offset in symbols.indices.dropFirst() {
            while length > 0, symbols[length] != symbols[offset] { length = Int(fallbacks[length - 1]) }
            if symbols[length] == symbols[offset] { length += 1 }
            fallbacks[offset] = Int32(length)
        }
        self.fallbacks = fallbacks
    }

    func isComplete(_ progress: Int32) -> Bool { Int(progress) == symbols.count }

    func advance(_ progress: inout Int32, by symbol: UInt32) {
        guard !symbols.isEmpty else { return }
        while progress > 0, isComplete(progress) || symbols[Int(progress)] != symbol {
            progress = fallbacks[Int(progress) - 1]
        }
        if symbols[Int(progress)] == symbol { progress += 1 }
    }
}
