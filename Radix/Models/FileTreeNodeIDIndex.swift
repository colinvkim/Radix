import Foundation

/// Finds a node's offset from its ID. This is an immutable open-addressing table that
/// stores a hash tag and node offset per slot. It compares IDs with the node records,
/// so it needs no strings of its own.
/// The top hash bits pick a partition that probing never leaves, which lets
/// partitions fill concurrently without synchronization.
nonisolated struct FileTreeNodeIDTable: Sendable {
    struct DuplicateID: Error {
        let offset: Int
    }

    private struct PartitionOverflow: Error {}

    private static let minimumNodeCountPerPartition = 8_192
    private static let maximumPartitionBits = 6

    let count: Int
    private let slots: [UInt64]
    private let partitionBits: Int
    private let slotMask: Int

    static func hash(_ id: String) -> UInt64 {
        var id = id
        return id.withUTF8 { FileTreeNodeIDHash().appending(path: $0).value }
    }

    init(nodes: [FileNodeRecord], cancellation: ParallelCancellation = ParallelCancellation()) throws {
        let hashes = UnsafeMutableBufferPointer<UInt64>.allocate(capacity: nodes.count)
        defer { hashes.deallocate() }
        nonisolated(unsafe) let destination = hashes
        let chunkSize = Self.minimumNodeCountPerPartition
        try nodes.withUnsafeBufferPointer { nodeBuffer in
            nonisolated(unsafe) let nodes = nodeBuffer
            _ = try ParallelWork.mapRanges(of: nodes.count, size: chunkSize, cancellation: cancellation) { range in
                var hasher = FileTreeNodeIDHash.Sequential()
                for offset in range {
                    destination.initializeElement(at: offset, to: hasher.hash(of: nodes.baseAddress! + offset))
                }
            }
        }
        try self.init(nodes: nodes, hashes: UnsafeBufferPointer(hashes), cancellation: cancellation)
    }

    /// `hashes[offset]` must equal `Self.hash(nodes[offset].id)`.
    init(
        nodes: [FileNodeRecord],
        hashes: UnsafeBufferPointer<UInt64>,
        cancellation: ParallelCancellation
    ) throws {
        precondition(hashes.count == nodes.count && nodes.count <= Int(UInt32.max))
        let partitionBits = (0..<Self.maximumPartitionBits).first {
            nodes.count >> ($0 + 1) < Self.minimumNodeCountPerPartition
        } ?? Self.maximumPartitionBits
        do {
            try self.init(nodes: nodes, hashes: hashes, partitionBits: partitionBits, cancellation: cancellation)
        } catch is PartitionOverflow {
            // Hashes this uneven are possible, if barely. One partition always fits.
            try self.init(nodes: nodes, hashes: hashes, partitionBits: 0, cancellation: cancellation)
        }
    }

    private init(
        nodes: [FileNodeRecord],
        hashes: UnsafeBufferPointer<UInt64>,
        partitionBits: Int,
        cancellation: ParallelCancellation
    ) throws {
        let partitionCount = 1 << partitionBits
        // Keep the load below two thirds so probe runs stay short.
        let minimumSlotsPerPartition = (nodes.count + nodes.count / 2) / partitionCount + 1
        let slotsPerPartition = max(8, 1 << (Int.bitWidth - minimumSlotsPerPartition.leadingZeroBitCount))
        let slotMask = slotsPerPartition - 1
        let slotCount = slotsPerPartition * partitionCount

        self.count = nodes.count
        self.partitionBits = partitionBits
        self.slotMask = slotMask
        let order = try PartitionOrder(hashes: hashes, partitionBits: partitionBits, cancellation: cancellation)
        nonisolated(unsafe) let hashes = hashes
        self.slots = try nodes.withUnsafeBufferPointer { nodeBuffer in
            nonisolated(unsafe) let nodes = nodeBuffer
            return try Array(unsafeUninitializedCapacity: slotCount) { buffer, initializedCount in
                nonisolated(unsafe) let slots = buffer.baseAddress!
                try ParallelWork.run(count: partitionCount, cancellation: cancellation) { partition in
                    let partitionSlots = slots + partition * slotsPerPartition
                    partitionSlots.initialize(repeating: 0, count: slotsPerPartition)
                    let offsets = order.offsets(in: partition)
                    guard offsets.count < slotsPerPartition else { throw PartitionOverflow() }
                    for offset in offsets.lazy.map({ Int($0) }) {
                        let hash = hashes[offset]
                        var slot = Int(truncatingIfNeeded: hash) & slotMask
                        while partitionSlots[slot] != 0 {
                            let entry = partitionSlots[slot]
                            if Self.tag(of: entry) == Self.tag(ofHash: hash),
                               nodes[Self.offset(of: entry)].hasID(nodes[offset].id) {
                                throw DuplicateID(offset: offset)
                            }
                            slot = (slot + 1) & slotMask
                        }
                        partitionSlots[slot] = UInt64(Self.tag(ofHash: hash)) << 32 | UInt64(offset + 1)
                    }
                }
                initializedCount = slotCount
            }
        }
    }

    /// `nodes` must be the records this table was built from, or replacements that keep
    /// every ID at the same offset.
    func index(of id: String, in nodes: [FileNodeRecord]) -> FileTreeNodeIndex? {
        let hash = Self.hash(id)
        let base = Self.partition(of: hash, bits: partitionBits) * (slotMask + 1)
        let tag = Self.tag(ofHash: hash)
        var slot = Int(truncatingIfNeeded: hash) & slotMask
        while true {
            let entry = slots[base + slot]
            guard entry != 0 else { return nil }
            if Self.tag(of: entry) == tag, nodes[Self.offset(of: entry)].hasID(id) {
                return FileTreeNodeIndex(rawValue: UInt32(Self.offset(of: entry)))
            }
            slot = (slot + 1) & slotMask
        }
    }

    @inline(__always)
    private static func partition(of hash: UInt64, bits: Int) -> Int {
        // A 64-bit smart shift yields zero for the single-partition case.
        Int(hash >> UInt64(64 - bits))
    }

    @inline(__always)
    private static func tag(ofHash hash: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: hash >> 24)
    }

    @inline(__always)
    private static func tag(of entry: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: entry >> 32)
    }

    @inline(__always)
    private static func offset(of entry: UInt64) -> Int {
        Int(UInt32(truncatingIfNeeded: entry)) - 1
    }

    /// The offsets of all hashes by partition, and in ascending order in each of them.
    private struct PartitionOrder: Sendable {
        private let offsets: [UInt32]
        private let ends: [Int]

        init(hashes: UnsafeBufferPointer<UInt64>, partitionBits: Int, cancellation: ParallelCancellation) throws {
            nonisolated(unsafe) let hashes = hashes
            let chunkSize = 65_536
            let counts = try ParallelWork.mapRanges(of: hashes.count, size: chunkSize, cancellation: cancellation) { range in
                var counts = Array(repeating: 0, count: 1 << partitionBits)
                for offset in range { counts[partition(of: hashes[offset], bits: partitionBits)] += 1 }
                return counts
            }
            var starts = counts
            var ends: [Int] = []
            var end = 0
            for partition in 0..<(1 << partitionBits) {
                for chunk in counts.indices {
                    starts[chunk][partition] = end
                    end += counts[chunk][partition]
                }
                ends.append(end)
            }
            self.ends = ends
            offsets = try Array(unsafeUninitializedCapacity: hashes.count) { [starts] buffer, initializedCount in
                nonisolated(unsafe) let offsets = buffer
                _ = try ParallelWork.mapRanges(of: hashes.count, size: chunkSize, cancellation: cancellation) { range in
                    var next = starts[range.lowerBound / chunkSize]
                    for offset in range {
                        let partition = partition(of: hashes[offset], bits: partitionBits)
                        offsets.initializeElement(at: next[partition], to: UInt32(offset))
                        next[partition] += 1
                    }
                }
                initializedCount = hashes.count
            }
        }

        func offsets(in partition: Int) -> ArraySlice<UInt32> {
            offsets[(partition == 0 ? 0 : ends[partition - 1])..<ends[partition]]
        }
    }
}

/// Hashes an ID part by part, split at the slashes, so that the nodes in a folder can
/// share the work for its path.
///
/// IDs that are canonically equivalent are equal and need the same hash. No character
/// combines with a slash, so it is enough that equivalent parts have the same hash.
nonisolated struct FileTreeNodeIDHash: Sendable {
    private static let seed = UInt64.random(in: 0...UInt64.max)

    private(set) var value = seed

    /// The hash after "/" and `path`, or for the first call the hash of `path`.
    func appending(path: UnsafeBufferPointer<UInt8>) -> Self {
        var result = self
        var rest = UnsafeRawBufferPointer(path)
        while let base = rest.baseAddress, let slash = memchr(base, 0x2F, rest.count) {
            let count = base.distance(to: UnsafeRawPointer(slash))
            result.append(UnsafeRawBufferPointer(start: base, count: count))
            rest = UnsafeRawBufferPointer(rebasing: rest[(count + 1)...])
        }
        result.append(rest)
        return result
    }

    private mutating func append(_ part: UnsafeRawBufferPointer) {
        var hash = value
        var allBits: UInt64 = 0
        var offset = 0
        while offset + 8 <= part.count {
            let word = part.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            allBits |= word
            hash = Self.mix(hash ^ word)
            offset += 8
        }
        var word: UInt64 = 0
        for byte in part[offset...] { word = word << 8 | UInt64(byte) }
        guard (allBits | word) & 0x8080_8080_8080_8080 == 0 else { return appendNonASCII(part) }
        // The top byte is free, and the length tells "a" from "a" after a zero byte.
        value = Self.mix(hash ^ (word | UInt64(part.count) << 56))
    }

    private mutating func appendNonASCII(_ part: UnsafeRawBufferPointer) {
        let text = String(decoding: part, as: UTF8.self)
        var ascii: [UInt8] = []
        for scalar in text.unicodeScalars {
            guard let equivalent = Self.equivalentASCII(scalar) else {
                value = Self.mix(value ^ UInt64(bitPattern: Int64(text.hashValue)))
                return
            }
            ascii.append(equivalent)
        }
        ascii.withUnsafeBytes { append($0) }
    }

    static func equivalentASCII(_ scalar: Unicode.Scalar) -> UInt8? {
        switch scalar {
        case "\u{037E}": UInt8(ascii: ";")
        case "\u{1FEF}": UInt8(ascii: "`")
        case "\u{212A}": UInt8(ascii: "K")
        default: scalar.isASCII ? UInt8(scalar.value) : nil
        }
    }

    private static func mix(_ value: UInt64) -> UInt64 {
        let product = value.multipliedFullWidth(by: 0x9E37_79B9_7F4A_7C15)
        return product.high ^ product.low
    }

    /// Hashes nodes one after another. Siblings that follow each other are fast.
    struct Sequential {
        private var previous: (node: UnsafePointer<FileNodeRecord>, parent: FileTreeNodeIDHash)?

        /// The node must stay in memory until the next call.
        mutating func hash(of node: UnsafePointer<FileNodeRecord>) -> UInt64 {
            node.withPathParts { parent, name in
                guard let parent else { return FileTreeNodeIDHash().appending(path: name).value }
                if previous.map({ !$0.node.hasSameParentPath(as: node) }) ?? true {
                    previous = (node, FileTreeNodeIDHash().appending(path: parent))
                }
                return previous!.parent.appending(path: name).value
            }
        }
    }
}
