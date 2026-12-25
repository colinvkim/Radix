import Foundation

/// The searchable text of a scan, in traversal order.
///
/// Almost all names are ASCII. Those are stored folded, one after another, so that a
/// search compares bytes. Every other name is matched as a `String`.
nonisolated struct FileSearchIndex: Sendable {
    static let chunkSize = 32_768
    private static let batchSize = 256

    struct Chunk: Sendable {
        /// Folded names, each followed by a line feed. Names that are not plain are empty.
        var text: [UInt8] = []
        var ends: [UInt32] = []
        var traits: [Traits] = []
        /// Folded names that are not plain, by position in the chunk.
        var otherNames: [(position: Int, name: String)] = []

        func otherName(at position: Int) -> String {
            otherNames[otherNames.partitioningIndex { $0.position >= position }].name
        }

        func nameRange(at position: Int) -> Range<Int> {
            (position == 0 ? 0 : Int(ends[position - 1]))..<Int(ends[position]) - 1
        }
    }

    struct Traits: Sendable {
        let kindLabel: FileNodeKindLabel
        let hasPlainName: Bool
    }

    let chunks: [Chunk]
    let folding: SearchFolding

    init(records: FileNodeRecords, folding: SearchFolding, cancellation: ParallelCancellation) throws {
        self.folding = folding
        chunks = try ParallelWork.mapRanges(
            of: records.count,
            size: Self.chunkSize,
            cancellation: cancellation
        ) { range in
            try folding.bytes.withUnsafeBufferPointer { foldedBytes in
                var chunk = Chunk()
                chunk.text.reserveCapacity(range.count * 24)
                chunk.ends.reserveCapacity(range.count)
                chunk.traits.reserveCapacity(range.count)
                for start in stride(from: range.lowerBound, to: range.upperBound, by: Self.batchSize) {
                    try cancellation.check()
                    let batch = start..<min(start + Self.batchSize, range.upperBound)
                    if !Self.appendPlain(batch, of: records, to: &chunk, foldedBytes: foldedBytes) {
                        Self.append(batch, of: records, to: &chunk, foldedBytes: foldedBytes)
                    }
                }
                return chunk
            }
        }
    }

    /// Adds the names if all of them are plain, which takes a tenth of the time.
    private static func appendPlain(
        _ batch: Range<Int>,
        of records: FileNodeRecords,
        to chunk: inout Chunk,
        foldedBytes: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        let start = chunk.text.count
        let byteCount = batch.reduce(batch.count) { $0 + records[$1].displayNameByteCount }
        chunk.text.append(contentsOf: repeatElement(0x0A, count: byteCount))
        let isPlain = chunk.text.withUnsafeMutableBufferPointer { text in
            var end = start
            for offset in batch {
                let isPlain = records[offset].withDisplayNameBytes { name in
                    var foundOther = false
                    for (position, byte) in name.enumerated() {
                        let folded = foldedBytes[Int(byte)]
                        foundOther = foundOther || folded == SearchFolding.notPlain
                        text[end + position] = folded
                    }
                    end += name.count + 1
                    return !foundOther
                }
                guard isPlain else { return false }
                chunk.ends.append(UInt32(end))
            }
            return true
        }
        guard isPlain else {
            chunk.text.removeSubrange(start...)
            chunk.ends.removeSubrange(chunk.traits.count...)
            return false
        }
        for offset in batch {
            chunk.traits.append(Traits(kindLabel: records[offset].kindLabel, hasPlainName: true))
        }
        return true
    }

    static func chunkCount(for nodeCount: Int) -> Int { (nodeCount + chunkSize - 1) / chunkSize }

    private init(chunks: [Chunk], folding: SearchFolding) {
        self.chunks = chunks
        self.folding = folding
    }

    /// Adds records whose offsets start in the next chunk.
    func adding(_ records: FileNodeRecords, cancellation: ParallelCancellation) throws -> Self {
        let addition = try Self(records: records, folding: folding, cancellation: cancellation)
        return Self(chunks: chunks + addition.chunks, folding: folding)
    }

    private static func append(
        _ batch: Range<Int>,
        of records: FileNodeRecords,
        to chunk: inout Chunk,
        foldedBytes: UnsafeBufferPointer<UInt8>
    ) {
        let otherNames = batch.compactMap { offset -> String? in
            var name = records[offset].displayName
            let isPlain = name.withUTF8 { $0.allSatisfy { foldedBytes[Int($0)] != SearchFolding.notPlain } }
            return isPlain ? nil : name
        }
        var foldedNames = SearchNormalizer.normalize(otherNames).makeIterator()
        for offset in batch {
            let record = records[offset]
            if !append(record.displayName, to: &chunk, foldedBytes: foldedBytes) {
                // Most accented names are plain once folded.
                let name = foldedNames.next()!
                if !append(name, to: &chunk, foldedBytes: foldedBytes) {
                    chunk.otherNames.append((chunk.ends.count, name))
                }
            }
            let isPlain = chunk.otherNames.last?.position != chunk.ends.count
            chunk.text.append(0x0A)
            chunk.ends.append(UInt32(chunk.text.count))
            chunk.traits.append(Traits(kindLabel: record.kindLabel, hasPlainName: isPlain))
        }
    }

    /// Adds the name to the text if it is plain.
    private static func append(
        _ name: String,
        to chunk: inout Chunk,
        foldedBytes: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        let start = chunk.text.count
        var name = name
        let isPlain = name.withUTF8 { name in
            for byte in name {
                let folded = foldedBytes[Int(byte)]
                guard folded != SearchFolding.notPlain else { return false }
                chunk.text.append(folded)
            }
            return true
        }
        if !isPlain { chunk.text.removeLast(chunk.text.count - start) }
        return isPlain
    }

    // MARK: - Matching

    /// Returns the offsets of matching records that `isIncluded` accepts. The records
    /// must be those the index was made from. Without `paths`, a path search builds
    /// the path of every record.
    func matches(
        for query: PreparedFileBrowserQuery,
        in records: FileNodeRecords,
        paths: FileSearchPaths? = nil,
        cancellation: ParallelCancellation,
        where isIncluded: @Sendable (Int) -> Bool = { _ in true }
    ) throws -> [UInt32] {
        let textQuery = TextQuery(query.normalizedText, folding: folding)
        let pathQuery = query.includesPath ? FileSearchPathQuery(query.normalizedPathText, paths: paths) : nil
        return try ParallelWork.map(count: chunks.count, cancellation: cancellation) { chunkIndex in
            let chunk = chunks[chunkIndex]
            let range = chunkIndex * Self.chunkSize..<chunkIndex * Self.chunkSize + chunk.traits.count
            var isMatch = [Bool](repeating: false, count: range.count)
            try textQuery.markMatches(in: chunk, &isMatch, cancellation: cancellation)
            try pathQuery?.markMatches(in: range, of: self, records: records, &isMatch, cancellation: cancellation)
            return range.compactMap { offset in
                isMatch[offset - range.lowerBound]
                    && query.matchesMetadata(of: records[offset])
                    && isIncluded(offset) ? UInt32(offset) : nil
            }
        }.flatMap { $0 }
    }

    private struct TextQuery: Sendable {
        let text: String
        /// The text as bytes if plain names can match it.
        let bytes: [UInt8]?
        /// By raw value of `FileNodeKindLabel`.
        let matchesKind: [Bool]
        let crossesLines: Bool
        let folding: SearchFolding

        init(_ text: String, folding: SearchFolding) {
            self.text = text
            self.folding = folding
            crossesLines = text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
            matchesKind = folding.kindLabels.map { $0.contains(text) }
            // Some characters outside ASCII are canonically equivalent to one in it.
            let composed = Array(text.precomposedStringWithCanonicalMapping.utf8)
            bytes = composed.allSatisfy { $0 < 0x80 } ? composed : nil
        }

        func markMatches(
            in chunk: Chunk,
            _ isMatch: inout [Bool],
            cancellation: ParallelCancellation
        ) throws {
            guard !crossesLines else {
                // Rare enough to build the text that joins the name and the kind.
                for (position, traits) in chunk.traits.enumerated() {
                    if position.isMultiple(of: 1_024) { try cancellation.check() }
                    let name = traits.hasPlainName
                        ? String(decoding: chunk.text[chunk.nameRange(at: position)], as: UTF8.self)
                        : chunk.otherName(at: position)
                    let label = folding.kindLabels[traits.kindLabel.rawValue]
                    isMatch[position] = "\(name)\n\(label)".contains(text)
                }
                return
            }
            if matchesKind.contains(true) {
                for (position, traits) in chunk.traits.enumerated() where matchesKind[traits.kindLabel.rawValue] {
                    isMatch[position] = true
                }
            }
            if let bytes { markNames(containing: bytes, in: chunk, &isMatch) }
            for (offset, other) in chunk.otherNames.enumerated() {
                if offset.isMultiple(of: 1_024) { try cancellation.check() }
                if !isMatch[other.position], other.name.contains(text) { isMatch[other.position] = true }
            }
        }

        private func markNames(containing bytes: [UInt8], in chunk: Chunk, _ isMatch: inout [Bool]) {
            chunk.text.withUnsafeBytes { text in
                guard let base = text.baseAddress else { return }
                var start = 0
                var position = 0
                while let hit = memmem(base + start, text.count - start, bytes, bytes.count) {
                    let hitOffset = base.distance(to: UnsafeRawPointer(hit))
                    while Int(chunk.ends[position]) <= hitOffset { position += 1 }
                    isMatch[position] = true
                    start = Int(chunk.ends[position])
                }
            }
        }
    }
}
