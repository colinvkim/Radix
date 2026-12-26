import Compression
import Foundation

/// Binary layout of the version 6 tree section.
///
///     section := magic frame*
///     frame   := nodeCount:u32 (decodedByteCount:u32 storedByteCount:u32){column} payload{column}
///
/// Nodes are stored in preorder and only record how many children they have, so
/// the hierarchy needs no ordinals of its own. Each frame holds one run of nodes
/// split into columns of similar values. Delta state restarts at every frame, so
/// frames encode and decode independently. A column is LZFSE-compressed unless
/// that would not shrink it, in which case both byte counts match.
/// All fixed-width integers are little-endian; other integers are LEB128.
nonisolated enum ScanArchiveTreeLayout {
    static let magic = Data("RDXTREE\u{1}".utf8)
    static let nodeCountPerFrame = 16_384
    static let maximumNodeCountPerFrame = 65_536
    static let maximumColumnByteCount = 64 * 1_024 * 1_024
    static let frameHeaderByteCount = 4 + Column.allCases.count * 8
    static let allocationBlockByteCount: Int64 = 4_096

    /// Limits what an archive may expand to in memory, for columns and for paths.
    /// Compression and repeated parent paths could otherwise turn a small file
    /// into any amount. Ordinary scans need about a hundred bytes per node, and
    /// the fixed part leaves room for very deep trees.
    static func maximumExpandedByteCount(nodeCount: Int) -> Int {
        1_024 * 1_024 * 1_024 + nodeCount * 4_096
    }

    /// Holds an export to the limits of an import, so that it cannot succeed with
    /// an archive that would never open again.
    struct Expansion {
        private var nodeCount = 0
        private var columnByteCount = 0
        private var pathByteCount = 0

        mutating func addFrame(nodeCount: Int, columnByteCount: Int, pathByteCount: Int) throws {
            self.nodeCount += nodeCount
            self.columnByteCount += columnByteCount
            self.pathByteCount += pathByteCount
            guard max(self.columnByteCount, self.pathByteCount)
                    <= maximumExpandedByteCount(nodeCount: self.nodeCount) else {
                throw ScanArchiveError.nodes(localized: "node record is too large")
            }
        }
    }

    enum Column: Int, CaseIterable, Sendable {
        /// Three planes of `ScanArchiveNodeFlags` bytes.
        case flags
        case childCounts
        /// Sizes and descendant counts are omitted for directories with children,
        /// because an import always derives those from the children.
        case logicalSizes
        case allocatedSizes
        case descendantFileCounts
        /// Unduplicated and data allocations that differ from the allocated size.
        case sharedSizes
        /// Zigzag deltas between the bit patterns of reference-date seconds.
        case dates
        /// Zigzag deltas between inode numbers.
        case inodes
        /// Volume changes, opaque resource identifiers, link counts, and clones.
        case identities
        case nameLengths
        /// The path component, or the display name of a node with no component.
        case names
        /// IDs, paths, and names that do not follow from the parent.
        case explicitLocations
    }
}

nonisolated struct ScanArchiveNodeFlags: OptionSet, Sendable {
    let rawValue: UInt32

    static let isDirectory = Self(rawValue: 1 << 0)
    static let isSymbolicLink = Self(rawValue: 1 << 1)
    static let mayShareDataBlocks = Self(rawValue: 1 << 2)
    static let isPackage = Self(rawValue: 1 << 3)
    static let isAccessible = Self(rawValue: 1 << 4)
    static let isSelfAccessible = Self(rawValue: 1 << 5)
    static let isSynthetic = Self(rawValue: 1 << 6)
    static let isAutoSummarized = Self(rawValue: 1 << 7)

    static let hasChildren = Self(rawValue: 1 << 8)
    static let hasDate = Self(rawValue: 1 << 9)
    static let hasFileSystemIdentity = Self(rawValue: 1 << 10)
    static let hasResourceIdentity = Self(rawValue: 1 << 11)
    /// The identity's volume differs from the previous one in the frame.
    static let changesVolume = Self(rawValue: 1 << 12)
    static let hasCloneIdentity = Self(rawValue: 1 << 13)
    /// The clone's device differs from the current volume's device.
    static let hasCloneDevice = Self(rawValue: 1 << 14)
    static let hasLinkCount = Self(rawValue: 1 << 15)

    /// The allocated size is not the logical size rounded up to a block.
    static let hasAllocatedSize = Self(rawValue: 1 << 16)
    static let hasUnduplicatedSize = Self(rawValue: 1 << 17)
    static let hasDataSize = Self(rawValue: 1 << 18)
    static let hasDescendantFileCount = Self(rawValue: 1 << 19)
    static let hasExplicitLocation = Self(rawValue: 1 << 20)
    /// The display name differs from the path component.
    static let hasExplicitName = Self(rawValue: 1 << 21)
    /// The explicit URL names a directory although the node is none, or the
    /// other way around, as for synthetic nodes that point at the scan root.
    static let invertsURLDirectoryHint = Self(rawValue: 1 << 22)

    static let sharedStorage: Self = [.hasUnduplicatedSize, .hasDataSize, .hasLinkCount, .hasCloneIdentity]
}

nonisolated struct ScanArchiveVolume: Equatable {
    var device: UInt64
    var token: UInt64?

    /// The device as a record stores it, unless the identity needs storage of its own.
    var recordedDevice: UInt32? {
        let device = UInt32(truncatingIfNeeded: device)
        // Device IDs are signed 32-bit numbers in a wider field.
        return token == nil && UInt64(truncatingIfNeeded: Int32(bitPattern: device)) == self.device ? device : nil
    }
}

/// Appends column values. Reused between frames to keep its buffers.
nonisolated struct ScanArchiveColumnWriter {
    private(set) var bytes: [UInt8] = []

    mutating func appendUnsigned(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(truncatingIfNeeded: value) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func appendDelta(_ value: UInt64, from previous: UInt64) {
        let delta = Int64(bitPattern: value &- previous)
        appendUnsigned(UInt64(bitPattern: (delta << 1) ^ (delta >> 63)))
    }

    mutating func appendByte(_ byte: UInt8) {
        bytes.append(byte)
    }

    mutating func appendBytes<Bytes: Collection>(_ newBytes: Bytes) where Bytes.Element == UInt8 {
        bytes.append(contentsOf: newBytes)
    }

    mutating func appendString(_ string: String) {
        appendUnsigned(UInt64(string.utf8.count))
        bytes.append(contentsOf: string.utf8)
    }
}

/// Reads column values with bounds checks. The underlying memory must outlive it.
nonisolated struct ScanArchiveColumnReader {
    private var position: UnsafePointer<UInt8>?
    private var remaining: Int

    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        position = bytes.baseAddress
        remaining = bytes.count
    }

    var isAtEnd: Bool { remaining == 0 }

    @inline(__always)
    mutating func readByte() throws -> UInt8 {
        guard remaining > 0, let current = position else { throw ScanArchiveSectionStreamError.corrupted }
        position = current + 1
        remaining -= 1
        return current.pointee
    }

    @inline(__always)
    mutating func readUnsigned() throws -> UInt64 {
        let first = try readByte()
        if first < 0x80 { return UInt64(first) }
        var result = UInt64(first & 0x7F)
        var shift: UInt64 = 7
        while true {
            let byte = try readByte()
            // The tenth byte can only contribute the top bit.
            guard shift < 63 || byte <= 1 else { throw ScanArchiveSectionStreamError.corrupted }
            result |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return result }
            shift += 7
        }
    }

    @inline(__always)
    mutating func readInteger<Value: FixedWidthInteger>(as type: Value.Type = Value.self) throws -> Value {
        guard let value = Value(exactly: try readUnsigned()) else {
            throw ScanArchiveSectionStreamError.corrupted
        }
        return value
    }

    @inline(__always)
    mutating func readDelta(from previous: UInt64) throws -> UInt64 {
        let encoded = try readUnsigned()
        return previous &+ ((encoded >> 1) ^ (0 &- (encoded & 1)))
    }

    @inline(__always)
    mutating func readBytes(count: Int) throws -> UnsafeBufferPointer<UInt8> {
        guard count >= 0, count <= remaining else { throw ScanArchiveSectionStreamError.corrupted }
        defer {
            position = position.map { $0 + count }
            remaining -= count
        }
        return UnsafeBufferPointer(start: position, count: count)
    }

    mutating func readString() throws -> String {
        let bytes = try readBytes(count: readInteger())
        guard Self.isValidUTF8(bytes) else { throw ScanArchiveSectionStreamError.corrupted }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Decoding repairs invalid UTF-8, which would silently name another file.
    static func isValidUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var string = String(decoding: bytes, as: UTF8.self)
        return string.withUTF8 { decoded in
            decoded.count == bytes.count
                && (bytes.isEmpty || memcmp(decoded.baseAddress!, bytes.baseAddress!, bytes.count) == 0)
        }
    }
}

/// One frame's columns and sizes as found in the section, before decompression.
nonisolated struct ScanArchiveStoredFrame: Sendable {
    let nodeCount: Int
    /// Byte ranges in the section, by column.
    let storedRanges: [Range<Int>]
    let decodedByteCounts: [Int]

    /// Splits a section into frames, reading only the headers through `read`, so
    /// that a file is known to be plausible before any of it is loaded.
    static func frames(
        sectionByteCount: Int,
        expectedNodeCount: Int,
        read: (Range<Int>) throws -> Data
    ) throws -> [Self] {
        let columnCount = ScanArchiveTreeLayout.Column.allCases.count
        func bytes(at offset: Int, count: Int) throws -> Data {
            guard sectionByteCount - offset >= count else { throw ScanArchiveSectionStreamError.truncated }
            let data = try read(offset..<offset + count)
            guard data.count == count else { throw ScanArchiveSectionStreamError.truncated }
            return data
        }
        guard try bytes(at: 0, count: ScanArchiveTreeLayout.magic.count) == ScanArchiveTreeLayout.magic else {
            throw ScanArchiveSectionStreamError.corrupted
        }

        var frames: [Self] = []
        var totalNodeCount = 0
        var totalDecodedByteCount = 0
        var offset = ScanArchiveTreeLayout.magic.count
        while totalNodeCount < expectedNodeCount {
            let header = try bytes(at: offset, count: ScanArchiveTreeLayout.frameHeaderByteCount)
            func integer(at offset: Int) -> Int {
                header.withUnsafeBytes {
                    Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                }
            }
            let nodeCount = integer(at: 0)
            guard nodeCount > 0, nodeCount <= ScanArchiveTreeLayout.maximumNodeCountPerFrame else {
                throw ScanArchiveSectionStreamError.corrupted
            }
            totalNodeCount += nodeCount

            var payloadOffset = offset + ScanArchiveTreeLayout.frameHeaderByteCount
            var storedRanges: [Range<Int>] = []
            var decodedByteCounts: [Int] = []
            for column in 0..<columnCount {
                let decodedByteCount = integer(at: 4 + column * 8)
                let storedByteCount = integer(at: 8 + column * 8)
                guard decodedByteCount <= ScanArchiveTreeLayout.maximumColumnByteCount,
                      storedByteCount <= decodedByteCount else {
                    throw ScanArchiveSectionStreamError.corrupted
                }
                guard storedByteCount <= sectionByteCount - payloadOffset else {
                    throw ScanArchiveSectionStreamError.truncated
                }
                storedRanges.append(payloadOffset..<payloadOffset + storedByteCount)
                decodedByteCounts.append(decodedByteCount)
                payloadOffset += storedByteCount
            }
            // Every node has flags and a name length, which bounds a claimed node
            // count by real data before anything is allocated for it.
            guard decodedByteCounts[ScanArchiveTreeLayout.Column.flags.rawValue] == nodeCount * 3,
                  decodedByteCounts[ScanArchiveTreeLayout.Column.nameLengths.rawValue] >= nodeCount else {
                throw ScanArchiveSectionStreamError.corrupted
            }
            totalDecodedByteCount += decodedByteCounts.reduce(0, +)
            guard totalDecodedByteCount
                    <= ScanArchiveTreeLayout.maximumExpandedByteCount(nodeCount: totalNodeCount) else {
                throw ScanArchiveSectionStreamError.corrupted
            }
            frames.append(Self(nodeCount: nodeCount, storedRanges: storedRanges, decodedByteCounts: decodedByteCounts))
            offset = payloadOffset
        }
        guard offset == sectionByteCount else { throw ScanArchiveSectionStreamError.trailingData }
        guard totalNodeCount == expectedNodeCount else {
            throw ScanArchiveError.nodes(localized:
                "node count in manifest: \(expectedNodeCount), actual count: \(totalNodeCount)"
            )
        }
        return frames
    }
}

/// Owns one frame's decompressed columns.
nonisolated final class ScanArchiveDecodedFrame: @unchecked Sendable {
    private let storage: UnsafeMutableBufferPointer<UInt8>
    private let columns: [Range<Int>]

    init(_ frame: ScanArchiveStoredFrame, in section: UnsafeBufferPointer<UInt8>) throws {
        var columns: [Range<Int>] = []
        var byteCount = 0
        for decodedByteCount in frame.decodedByteCounts {
            columns.append(byteCount..<byteCount + decodedByteCount)
            byteCount += decodedByteCount
        }
        self.columns = columns
        // Stored properties are complete, so a throw below still runs deinit.
        storage = .allocate(capacity: max(byteCount, 1))

        for (stored, decoded) in zip(frame.storedRanges, columns) where !decoded.isEmpty {
            guard !stored.isEmpty else { throw ScanArchiveSectionStreamError.corrupted }
            let source = section.baseAddress! + stored.lowerBound
            let destination = storage.baseAddress! + decoded.lowerBound
            if stored.count == decoded.count {
                destination.initialize(from: source, count: stored.count)
            } else {
                guard Self.decompress(source, count: stored.count, into: destination, count: decoded.count) else {
                    throw ScanArchiveSectionStreamError.corrupted
                }
            }
        }
    }

    deinit {
        storage.deallocate()
    }

    /// Succeeds only when the source is one complete stream that decodes to exactly
    /// `destinationCount` bytes. `compression_decode_buffer` ignores what it cuts off.
    private static func decompress(
        _ source: UnsafePointer<UInt8>,
        count sourceCount: Int,
        into destination: UnsafeMutablePointer<UInt8>,
        count destinationCount: Int
    ) -> Bool {
        guard sourceCount > 0 else { return false }
        var stream = compression_stream(
            dst_ptr: destination, dst_size: 0, src_ptr: source, src_size: 0, state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE)
                == COMPRESSION_STATUS_OK else { return false }
        defer { compression_stream_destroy(&stream) }
        stream.dst_ptr = destination
        stream.dst_size = destinationCount
        stream.src_ptr = source
        // The decoder reads ahead, so it does not reveal bytes after the end marker.
        // Withholding the last byte does: no complete stream can end without it.
        stream.src_size = sourceCount - 1
        while stream.src_size > 0 {
            let (sourceSize, destinationSize) = (stream.src_size, stream.dst_size)
            guard compression_stream_process(&stream, 0) == COMPRESSION_STATUS_OK else { return false }
            guard stream.src_size < sourceSize || stream.dst_size < destinationSize else { break }
        }
        stream.src_size += 1
        // The destination may fill up before the decoder has read the end marker.
        while true {
            let (sourceSize, destinationSize) = (stream.src_size, stream.dst_size)
            switch compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue)) {
            case COMPRESSION_STATUS_END:
                return stream.dst_size == 0
            case COMPRESSION_STATUS_OK where stream.src_size < sourceSize || stream.dst_size < destinationSize:
                continue
            default:
                return false
            }
        }
    }

    func bytes(_ column: ScanArchiveTreeLayout.Column) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(rebasing: storage[columns[column.rawValue]])
    }

    func reader(_ column: ScanArchiveTreeLayout.Column) -> ScanArchiveColumnReader {
        ScanArchiveColumnReader(bytes(column))
    }
}

/// Encodes one run of preordered nodes into a frame.
nonisolated struct ScanArchiveFrameEncoder {
    private typealias Column = ScanArchiveTreeLayout.Column

    private var columns = Array(repeating: ScanArchiveColumnWriter(), count: Column.allCases.count)
    private var flags: [ScanArchiveNodeFlags] = []

    /// The size of the frame's columns before compression.
    var columnByteCount: Int { columns.reduce(flags.count * 3) { $0 + $1.bytes.count } }
    private var previousDate: UInt64 = 0
    private var previousInode: UInt64 = 0
    private var volume: ScanArchiveVolume?

    private subscript(column: Column) -> ScanArchiveColumnWriter {
        get { columns[column.rawValue] }
        _modify { yield &columns[column.rawValue] }
    }

    /// - Parameter parentPrefix: The parent's ID with a trailing slash, or `nil`
    ///   when the node cannot be located relative to its parent.
    mutating func append(
        _ record: UnsafePointer<FileNodeRecord>,
        childCount: Int,
        isRoot: Bool,
        parentPrefix: [UInt8]?
    ) {
        var flags: ScanArchiveNodeFlags = []
        let node = record.pointee
        if node.isDirectory { flags.insert(.isDirectory) }
        if node.isSymbolicLink { flags.insert(.isSymbolicLink) }
        if node.mayShareDataBlocks { flags.insert(.mayShareDataBlocks) }
        if node.isPackage { flags.insert(.isPackage) }
        if node.isAccessible { flags.insert(.isAccessible) }
        if node.isSelfAccessible { flags.insert(.isSelfAccessible) }
        if node.isSynthetic { flags.insert(.isSynthetic) }
        if node.isAutoSummarized { flags.insert(.isAutoSummarized) }

        if childCount > 0 {
            flags.insert(.hasChildren)
            self[.childCounts].appendUnsigned(UInt64(childCount))
        } else {
            appendSizes(of: node, flags: &flags)
        }
        if let bits = record.modificationTime?.bitPattern {
            flags.insert(.hasDate)
            self[.dates].appendDelta(bits, from: previousDate)
            previousDate = bits
        }
        appendIdentities(of: record, flags: &flags)
        appendLocation(of: record, isRoot: isRoot, parentPrefix: parentPrefix, flags: &flags)
        self.flags.append(flags)
    }

    private mutating func appendSizes(of node: FileNodeRecord, flags: inout ScanArchiveNodeFlags) {
        self[.logicalSizes].appendUnsigned(UInt64(bitPattern: node.logicalSize))
        if node.allocatedSize != Self.blockAlignedSize(node.logicalSize) {
            flags.insert(.hasAllocatedSize)
            self[.allocatedSizes].appendUnsigned(UInt64(bitPattern: node.allocatedSize))
        }
        if node.unduplicatedAllocatedSize != node.allocatedSize {
            flags.insert(.hasUnduplicatedSize)
            self[.sharedSizes].appendUnsigned(UInt64(bitPattern: node.unduplicatedAllocatedSize))
        }
        if node.dataAllocatedSize != node.unduplicatedAllocatedSize {
            flags.insert(.hasDataSize)
            self[.sharedSizes].appendUnsigned(UInt64(bitPattern: node.dataAllocatedSize))
        }
        if node.descendantFileCount != (node.isDirectory ? 0 : 1) {
            flags.insert(.hasDescendantFileCount)
            self[.descendantFileCounts].appendUnsigned(UInt64(bitPattern: Int64(node.descendantFileCount)))
        }
    }

    private mutating func appendIdentities(of node: UnsafePointer<FileNodeRecord>, flags: inout ScanArchiveNodeFlags) {
        if let inode = node.inode {
            append(inode: inode, on: ScanArchiveVolume(device: node.device, token: nil), flags: &flags)
        } else {
            let identity = node.fileIdentity
            switch identity {
            case .fileSystem(let device, let inode, _, _)?:
                let volume = ScanArchiveVolume(device: device, token: identity?.darwinIdentity?.volumeToken)
                append(inode: inode, on: volume, flags: &flags)
            case .resourceIdentifier(let identifier, _, _)?:
                flags.insert(.hasResourceIdentity)
                self[.identities].appendUnsigned(UInt64(identifier.count))
                self[.identities].appendBytes(identifier)
            case nil:
                break
            }
        }
        if node.pointee.linkCount != 1 {
            flags.insert(.hasLinkCount)
            self[.identities].appendUnsigned(node.pointee.linkCount)
        }
        if let clone = node.cloneIdentity {
            flags.insert(.hasCloneIdentity)
            if clone.device != volume?.device {
                flags.insert(.hasCloneDevice)
                self[.identities].appendUnsigned(clone.device)
            }
            self[.identities].appendDelta(clone.cloneID, from: previousInode)
        }
    }

    private mutating func append(
        inode: UInt64,
        on nodeVolume: ScanArchiveVolume,
        flags: inout ScanArchiveNodeFlags
    ) {
        flags.insert(.hasFileSystemIdentity)
        if nodeVolume != volume {
            flags.insert(.changesVolume)
            self[.identities].appendUnsigned(nodeVolume.device)
            self[.identities].appendByte(nodeVolume.token == nil ? 0 : 1)
            if let token = nodeVolume.token {
                self[.identities].appendUnsigned(token)
            }
            volume = nodeVolume
        }
        self[.inodes].appendDelta(inode, from: previousInode)
        previousInode = inode
    }

    private mutating func appendLocation(
        of record: UnsafePointer<FileNodeRecord>,
        isRoot: Bool,
        parentPrefix: [UInt8]?,
        flags: inout ScanArchiveNodeFlags
    ) {
        if isRoot {
            // The manifest holds the root's path.
            appendName(record.pointee.name.utf8)
            return
        }
        // Most nodes share the parent's ID, so there is no need to put theirs together.
        if let parentPrefix, record.isLocatedByID, record.withPathParts({ parent, name in
            guard let parent, parent.count + 1 == parentPrefix.count, Self.isSafeComponent(name),
                  memcmp(parent.baseAddress!, parentPrefix, parent.count) == 0 else { return false }
            appendName(name)
            return true
        }) {
            return
        }
        let node = record.pointee
        let didAppendComponent = record.withIDBytes { idBytes in
            guard let parentPrefix, !node.isSynthetic,
                  let component = Self.component(of: idBytes, after: parentPrefix),
                  Self.path(of: node, matches: idBytes) else { return false }
            appendName(component)
            var name = node.name
            let nameMatches = name.withUTF8 { $0.elementsEqual(component) }
            if !nameMatches {
                flags.insert(.hasExplicitName)
                self[.explicitLocations].appendString(name)
            }
            return true
        }
        if !didAppendComponent {
            flags.insert(.hasExplicitLocation)
            if node.url.hasDirectoryPath != node.isDirectory { flags.insert(.invertsURLDirectoryHint) }
            appendName(node.name.utf8)
            self[.explicitLocations].appendString(node.id)
            self[.explicitLocations].appendString(node.url.path)
        }
    }

    private mutating func appendName<Bytes: Collection>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        self[.nameLengths].appendUnsigned(UInt64(bytes.count))
        self[.names].appendBytes(bytes)
    }

    private static func component(
        of id: UnsafeBufferPointer<UInt8>,
        after prefix: [UInt8]
    ) -> UnsafeBufferPointer<UInt8>? {
        guard id.count > prefix.count, let baseAddress = id.baseAddress,
              memcmp(baseAddress, prefix, prefix.count) == 0 else { return nil }
        let component = UnsafeBufferPointer(rebasing: id[prefix.count...])
        return isSafeComponent(component) ? component : nil
    }

    private static func path(of node: FileNodeRecord, matches id: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let url = node.explicitURL else { return true }
        // An import derives this from the node, so any other hint must be explicit.
        guard url.hasDirectoryPath == node.isDirectory else { return false }
        var path = url.path
        return path.withUTF8 { path in
            path.count == id.count && (id.isEmpty || memcmp(path.baseAddress!, id.baseAddress!, id.count) == 0)
        }
    }

    static func isSafeComponent(_ component: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let baseAddress = component.baseAddress, !component.isEmpty,
              memchr(baseAddress, 0x2F, component.count) == nil,
              memchr(baseAddress, 0, component.count) == nil else { return false }
        return component.count > 2 || component.contains { $0 != UInt8(ascii: ".") }
    }

    static func blockAlignedSize(_ size: Int64) -> Int64 {
        let mask = ScanArchiveTreeLayout.allocationBlockByteCount - 1
        return (size &+ mask) & ~mask
    }

    /// Returns the frame and prepares for the next one.
    mutating func finish(scratch: inout [UInt8]) throws -> Data {
        for plane in 0..<3 {
            self[.flags].appendBytes(flags.lazy.map { UInt8(truncatingIfNeeded: $0.rawValue >> (plane * 8)) })
        }

        var header = Data()
        var payload = Data()
        func appendInteger(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { header.append(contentsOf: $0) }
        }
        appendInteger(flags.count)
        for column in columns {
            let bytes = column.bytes
            guard bytes.count <= ScanArchiveTreeLayout.maximumColumnByteCount else {
                throw ScanArchiveError.nodes(localized: "node record is too large")
            }
            // A result must be smaller than its input, or equal sizes would read as stored.
            var storedByteCount = 0
            if bytes.count > 1 {
                if scratch.count < bytes.count {
                    scratch = Array(repeating: 0, count: bytes.count)
                }
                storedByteCount = compression_encode_buffer(
                    &scratch, bytes.count - 1, bytes, bytes.count, nil, COMPRESSION_LZFSE
                )
            }
            appendInteger(bytes.count)
            appendInteger(storedByteCount == 0 ? bytes.count : storedByteCount)
            if storedByteCount == 0 {
                payload.append(contentsOf: bytes)
            } else {
                payload.append(contentsOf: scratch[..<storedByteCount])
            }
        }
        self = Self()
        return header + payload
    }
}
