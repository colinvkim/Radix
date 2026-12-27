/// Records that several threads can read without copying them. Valid only inside
/// the call that provided it.
nonisolated struct FileNodeRecords: @unchecked Sendable {
    private enum Source {
        case contiguous(UnsafePointer<FileNodeRecord>?)
        case indexed(UnsafePointer<FileNodeRecord>, UnsafePointer<FileTreeNodeIndex>)
        case scattered(UnsafePointer<UnsafePointer<FileNodeRecord>>)
        case joined(
            UnsafePointer<FileNodeRecord>, UnsafePointer<FileTreeNodeIndex>,
            UnsafePointer<UnsafePointer<FileNodeRecord>>, start: Int
        )
    }

    private let source: Source
    let count: Int

    init(_ records: UnsafeBufferPointer<FileNodeRecord>) {
        source = .contiguous(records.baseAddress)
        count = records.count
    }

    init(base: UnsafePointer<FileNodeRecord>, indices: UnsafeBufferPointer<FileTreeNodeIndex>) {
        source = .indexed(base, indices.baseAddress!)
        count = indices.count
    }

    init(pointers: UnsafeBufferPointer<UnsafePointer<FileNodeRecord>>) {
        source = .scattered(pointers.baseAddress!)
        count = pointers.count
    }

    /// The first records must come from a tree's arrays. Nothing is at the offsets between
    /// the end of those and `start`.
    init(
        _ first: FileNodeRecords,
        followedBy pointers: UnsafeBufferPointer<UnsafePointer<FileNodeRecord>>,
        at start: Int
    ) {
        guard case .indexed(let base, let indices) = first.source, start >= first.count else {
            preconditionFailure("The first records must come from a tree's arrays.")
        }
        source = .joined(base, indices, pointers.baseAddress!, start: start)
        count = start + pointers.count
    }

    @inline(__always)
    subscript(offset: Int) -> UnsafePointer<FileNodeRecord> {
        switch source {
        case .contiguous(let base): base! + offset
        case .indexed(let base, let indices): base + Int(indices[offset].rawValue)
        case .scattered(let pointers): pointers[offset]
        case .joined(let base, let indices, let pointers, let start):
            offset < start ? base + Int(indices[offset].rawValue) : pointers[offset - start]
        }
    }
}
