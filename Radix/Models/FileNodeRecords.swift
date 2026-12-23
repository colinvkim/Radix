/// Records that several threads can read without copying them. Valid only inside
/// the call that provided it.
nonisolated struct FileNodeRecords: @unchecked Sendable {
    private enum Source {
        case contiguous(UnsafePointer<FileNodeRecord>?)
        case indexed(UnsafePointer<FileNodeRecord>, UnsafePointer<FileTreeNodeIndex>)
        case scattered(UnsafePointer<UnsafePointer<FileNodeRecord>>)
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

    @inline(__always)
    subscript(offset: Int) -> UnsafePointer<FileNodeRecord> {
        switch source {
        case .contiguous(let base): base! + offset
        case .indexed(let base, let indices): base + Int(indices[offset].rawValue)
        case .scattered(let pointers): pointers[offset]
        }
    }
}
