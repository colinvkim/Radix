import Foundation

/// Finds a node's offset from its ID. Scans hand over the dictionary they built
/// while discovering paths; bulk loads build a hash table on every core instead.
nonisolated enum FileTreeNodeIDIndex: Sendable {
    case dictionary([String: FileTreeNodeIndex])
    case table(FileTreeNodeIDTable)

    var count: Int {
        switch self {
        case .dictionary(let dictionary): dictionary.count
        case .table(let table): table.count
        }
    }

    /// `nodes` must be the records this index was built from, or replacements
    /// that keep every ID at the same offset.
    func index(of id: String, in nodes: [FileNodeRecord]) -> FileTreeNodeIndex? {
        switch self {
        case .dictionary(let dictionary): dictionary[id]
        case .table(let table): table.index(of: id, in: nodes)
        }
    }
}

/// An immutable open-addressing table that stores a hash tag and node offset per
/// slot and reads IDs from the node records, so it holds no strings of its own.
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
        UInt64(bitPattern: Int64(id.hashValue))
    }

    init(nodes: [FileNodeRecord], cancellation: ParallelCancellation) throws {
        let hashes = UnsafeMutableBufferPointer<UInt64>.allocate(capacity: nodes.count)
        defer { hashes.deallocate() }
        nonisolated(unsafe) let destination = hashes
        let chunkSize = Self.minimumNodeCountPerPartition
        try ParallelWork.run(count: (nodes.count + chunkSize - 1) / chunkSize, cancellation: cancellation) { chunk in
            for offset in chunk * chunkSize..<min((chunk + 1) * chunkSize, nodes.count) {
                destination.initializeElement(at: offset, to: Self.hash(nodes[offset].id))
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
        nonisolated(unsafe) let hashes = hashes
        self.slots = try nodes.withUnsafeBufferPointer { nodeBuffer in
            nonisolated(unsafe) let nodes = nodeBuffer
            return try Array(unsafeUninitializedCapacity: slotCount) { buffer, initializedCount in
                nonisolated(unsafe) let slots = buffer.baseAddress!
                try ParallelWork.run(count: partitionCount, cancellation: cancellation) { partition in
                    let partitionSlots = slots + partition * slotsPerPartition
                    partitionSlots.initialize(repeating: 0, count: slotsPerPartition)
                    var occupiedCount = 0
                    for offset in 0..<hashes.count {
                        let hash = hashes[offset]
                        guard Self.partition(of: hash, bits: partitionBits) == partition else { continue }
                        occupiedCount += 1
                        guard occupiedCount < slotsPerPartition else { throw PartitionOverflow() }
                        var slot = Int(truncatingIfNeeded: hash) & slotMask
                        while partitionSlots[slot] != 0 {
                            let entry = partitionSlots[slot]
                            if Self.tag(of: entry) == Self.tag(ofHash: hash),
                               nodes[Self.offset(of: entry)].id == nodes[offset].id {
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

    func index(of id: String, in nodes: [FileNodeRecord]) -> FileTreeNodeIndex? {
        let hash = Self.hash(id)
        let base = Self.partition(of: hash, bits: partitionBits) * (slotMask + 1)
        let tag = Self.tag(ofHash: hash)
        var slot = Int(truncatingIfNeeded: hash) & slotMask
        while true {
            let entry = slots[base + slot]
            guard entry != 0 else { return nil }
            if Self.tag(of: entry) == tag, nodes[Self.offset(of: entry)].id == id {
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
}
