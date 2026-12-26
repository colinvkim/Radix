import Darwin
import Foundation

/// What few nodes have. A record without it has one link, and as much storage as it
/// is shown with.
nonisolated fileprivate final class FileNodeExtras: Sendable {
    let unduplicatedAllocatedSize: Int64
    let dataAllocatedSize: Int64
    let linkCount: UInt64
    let cloneIdentity: CloneIdentity
    let uncommon: Uncommon?

    /// What hardly any node has.
    final class Uncommon: Sendable {
        let url: URL?
        /// An identity that does not fit into the record.
        let fileIdentity: FileIdentity?

        init(url: URL?, fileIdentity: FileIdentity?) {
            self.url = url
            self.fileIdentity = fileIdentity
        }
    }

    init(
        unduplicatedAllocatedSize: Int64,
        dataAllocatedSize: Int64,
        linkCount: UInt64,
        cloneIdentity: CloneIdentity?,
        uncommon: Uncommon?
    ) {
        self.unduplicatedAllocatedSize = unduplicatedAllocatedSize
        self.dataAllocatedSize = dataAllocatedSize
        self.linkCount = linkCount
        self.cloneIdentity = cloneIdentity ?? CloneIdentity(device: 0, cloneID: 0)
        self.uncommon = uncommon
    }
}

/// A scan keeps one of these for every file, so its size decides how much memory the
/// app needs. The stored properties hold what every node has in 96 bytes.
nonisolated struct FileNodeRecord: Equatable, Identifiable, Sendable {
    fileprivate struct Flags: OptionSet {
        let rawValue: UInt16

        static let isDirectory = Flags(rawValue: 1 << 0)
        static let isSymbolicLink = Flags(rawValue: 1 << 1)
        static let mayShareDataBlocks = Flags(rawValue: 1 << 2)
        static let isPackage = Flags(rawValue: 1 << 3)
        static let isAccessible = Flags(rawValue: 1 << 4)
        static let isSelfAccessible = Flags(rawValue: 1 << 5)
        static let isSynthetic = Flags(rawValue: 1 << 6)
        static let isAutoSummarized = Flags(rawValue: 1 << 7)
        static let hasModificationTime = Flags(rawValue: 1 << 8)
        static let hasDeviceAndInode = Flags(rawValue: 1 << 9)
        static let hasBirthTime = Flags(rawValue: 1 << 10)
        static let hasCloneIdentity = Flags(rawValue: 1 << 11)
        static let isBelowBasePath = Flags(rawValue: 1 << 12)

        /// How equal values are stored, which can differ between equal records.
        static let storage: Flags = [.hasDeviceAndInode, .hasBirthTime, .isBelowBasePath]
    }

    /// The ID, or with `isBelowBasePath` the ID of the parent. Siblings share that string.
    fileprivate var basePath: String
    private(set) var name: String
    private(set) var allocatedSize: Int64
    private(set) var logicalSize: Int64
    private(set) var descendantFileCount: Int
    fileprivate let modificationTime: Double
    fileprivate let inode: UInt64
    fileprivate let birthTime: Double
    fileprivate var extras: FileNodeExtras?
    fileprivate let device: UInt32
    fileprivate var flags: Flags

    /// Directories with children return a stored string. For other nodes this makes one.
    var id: String { withUnsafePointer(to: self) { $0.id } }

    var url: URL {
        explicitURL ?? URL(filePath: id, directoryHint: isDirectory ? .isDirectory : .notDirectory)
    }

    /// The URL this record was created with, or `nil` when `url` derives from `id`.
    var explicitURL: URL? { extras?.uncommon?.url }

    var unduplicatedAllocatedSize: Int64 { extras?.unduplicatedAllocatedSize ?? allocatedSize }
    var dataAllocatedSize: Int64 { extras?.dataAllocatedSize ?? max(allocatedSize, 0) }
    var linkCount: UInt64 { extras?.linkCount ?? 1 }

    var cloneIdentity: CloneIdentity? { withUnsafePointer(to: self) { $0.cloneIdentity } }
    var lastModified: Date? { withUnsafePointer(to: self) { $0.lastModified } }
    var fileIdentity: FileIdentity? { withUnsafePointer(to: self) { $0.fileIdentity } }

    var isDirectory: Bool { flags.contains(.isDirectory) }
    var isSymbolicLink: Bool { flags.contains(.isSymbolicLink) }
    var mayShareDataBlocks: Bool { flags.contains(.mayShareDataBlocks) }
    var isPackage: Bool { flags.contains(.isPackage) }
    var isAccessible: Bool { flags.contains(.isAccessible) }
    var isSelfAccessible: Bool { flags.contains(.isSelfAccessible) }
    var isSynthetic: Bool { flags.contains(.isSynthetic) }
    var isAutoSummarized: Bool { flags.contains(.isAutoSummarized) }

    /// Pass a `nil` URL only when `id` is the node's absolute path.
    init(
        id: String,
        url: URL?,
        name: String,
        isDirectory: Bool,
        isSymbolicLink: Bool,
        allocatedSize: Int64,
        unduplicatedAllocatedSize: Int64? = nil,
        dataAllocatedSize: Int64? = nil,
        logicalSize: Int64,
        descendantFileCount: Int,
        lastModified: Date?,
        fileIdentity: FileIdentity? = nil,
        linkCount: UInt64 = 1,
        cloneIdentity: CloneIdentity? = nil,
        mayShareDataBlocks: Bool = false,
        isPackage: Bool,
        isAccessible: Bool,
        isSelfAccessible: Bool,
        isSynthetic: Bool,
        isAutoSummarized: Bool
    ) {
        var flags: Flags = []
        if isDirectory { flags.insert(.isDirectory) }
        if isSymbolicLink { flags.insert(.isSymbolicLink) }
        if mayShareDataBlocks { flags.insert(.mayShareDataBlocks) }
        if isPackage { flags.insert(.isPackage) }
        if isAccessible { flags.insert(.isAccessible) }
        if isSelfAccessible { flags.insert(.isSelfAccessible) }
        if isSynthetic { flags.insert(.isSynthetic) }
        if isAutoSummarized { flags.insert(.isAutoSummarized) }
        if lastModified != nil { flags.insert(.hasModificationTime) }
        if cloneIdentity != nil { flags.insert(.hasCloneIdentity) }

        var device: UInt32 = 0
        var inode: UInt64 = 0
        var birthTime: Double = 0
        switch fileIdentity {
        case .fileSystem(let fullDevice, let fileNumber, nil, let birthDate)?
        where UInt64(truncatingIfNeeded: Int32(truncatingIfNeeded: fullDevice)) == fullDevice:
            device = UInt32(truncatingIfNeeded: fullDevice)
            inode = fileNumber
            flags.insert(.hasDeviceAndInode)
            if let birthDate {
                birthTime = birthDate.timeIntervalSinceReferenceDate
                flags.insert(.hasBirthTime)
            }
        default:
            break
        }

        basePath = id
        self.name = name
        // Reads of the bytes rely on this. Only strings from Objective-C are not contiguous.
        basePath.makeContiguousUTF8()
        self.name.makeContiguousUTF8()
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.descendantFileCount = descendantFileCount
        modificationTime = lastModified?.timeIntervalSinceReferenceDate ?? 0
        self.inode = inode
        self.birthTime = birthTime
        self.device = device
        self.flags = flags

        // Binding the URL is far cheaper than comparing it with `nil`.
        var uncommon: FileNodeExtras.Uncommon?
        if let url {
            uncommon = .init(url: url, fileIdentity: flags.contains(.hasDeviceAndInode) ? nil : fileIdentity)
        } else if !flags.contains(.hasDeviceAndInode), let fileIdentity {
            uncommon = .init(url: nil, fileIdentity: fileIdentity)
        }
        if uncommon != nil || cloneIdentity != nil || linkCount != 1 {
            extras = FileNodeExtras(
                unduplicatedAllocatedSize: allocatedSize, dataAllocatedSize: allocatedSize,
                linkCount: linkCount, cloneIdentity: cloneIdentity, uncommon: uncommon
            )
        }
        setSharedSizes(
            unduplicated: unduplicatedAllocatedSize ?? allocatedSize,
            data: dataAllocatedSize ?? unduplicatedAllocatedSize ?? allocatedSize
        )
    }

    /// A record from an archive, made without the identity and the date that the other
    /// initializer takes apart again. That takes most of the time for opening a snapshot.
    ///
    /// - Parameters:
    ///   - id: The ID of the parent if `sharesParentID`. This node's own ID must then be
    ///     that and `name` with one "/" between them.
    init(
        archivedID id: String,
        sharesParentID: Bool,
        name: String,
        flags archivedFlags: ScanArchiveNodeFlags,
        allocatedSize: Int64,
        logicalSize: Int64,
        descendantFileCount: Int,
        modificationTime: Double,
        device: UInt32,
        inode: UInt64,
        sharedStorage: SharedStorage?
    ) {
        // Both kinds of flags start with the same eight.
        var flags = Flags(rawValue: UInt16(truncatingIfNeeded: archivedFlags.rawValue & 0xFF))
        if archivedFlags.contains(.hasDate) { flags.insert(.hasModificationTime) }
        if archivedFlags.contains(.hasFileSystemIdentity) { flags.insert(.hasDeviceAndInode) }
        if archivedFlags.contains(.hasCloneIdentity) { flags.insert(.hasCloneIdentity) }
        if sharesParentID { flags.insert(.isBelowBasePath) }
        basePath = id
        self.name = name
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.descendantFileCount = descendantFileCount
        self.modificationTime = modificationTime
        self.inode = inode
        birthTime = 0
        extras = sharedStorage.map {
            FileNodeExtras(
                unduplicatedAllocatedSize: $0.unduplicatedAllocatedSize, dataAllocatedSize: $0.dataAllocatedSize,
                linkCount: $0.linkCount, cloneIdentity: $0.cloneIdentity, uncommon: nil
            )
        }
        self.device = device
        self.flags = flags
    }

    struct SharedStorage {
        let unduplicatedAllocatedSize: Int64
        /// Neither negative nor larger than the unduplicated size.
        let dataAllocatedSize: Int64
        let linkCount: UInt64
        let cloneIdentity: CloneIdentity?
    }

    /// Call this after every change of `allocatedSize`, which stands for both sizes otherwise.
    private mutating func setSharedSizes(unduplicated: Int64, data: Int64) {
        let data = min(max(data, 0), max(unduplicated, 0))
        if let extras {
            guard extras.unduplicatedAllocatedSize != unduplicated || extras.dataAllocatedSize != data else { return }
        } else {
            guard unduplicated != allocatedSize || data != max(allocatedSize, 0) else { return }
        }
        extras = FileNodeExtras(
            unduplicatedAllocatedSize: unduplicated, dataAllocatedSize: data,
            linkCount: linkCount, cloneIdentity: cloneIdentity, uncommon: extras?.uncommon
        )
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.allocatedSize == rhs.allocatedSize
            && lhs.logicalSize == rhs.logicalSize
            && lhs.descendantFileCount == rhs.descendantFileCount
            && lhs.flags.subtracting(.storage) == rhs.flags.subtracting(.storage)
            && lhs.name == rhs.name
            && lhs.lastModified == rhs.lastModified
            && lhs.fileIdentity == rhs.fileIdentity
            && (lhs.extras === rhs.extras
                || lhs.unduplicatedAllocatedSize == rhs.unduplicatedAllocatedSize
                && lhs.dataAllocatedSize == rhs.dataAllocatedSize
                && lhs.linkCount == rhs.linkCount
                && lhs.cloneIdentity == rhs.cloneIdentity)
            && hasSameLocation(lhs, rhs)
    }

    private static func hasSameLocation(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.explicitURL == nil, rhs.explicitURL == nil,
           lhs.flags.contains(.isBelowBasePath) == rhs.flags.contains(.isBelowBasePath),
           lhs.basePath.utf8.elementsEqual(rhs.basePath.utf8), lhs.name.utf8.elementsEqual(rhs.name.utf8) {
            return true
        }
        return lhs.id == rhs.id && lhs.url == rhs.url
    }

    /// The same record with its ID stored as a part of `parentID`, which it then shares
    /// with its siblings. That is only possible for a path right below `parentID`.
    func sharingPath(ofParent parentID: String) -> Self {
        guard !flags.contains(.isBelowBasePath), !name.isEmpty, !parentID.isEmpty else { return self }
        var result = self
        result.basePath = parentID
        result.basePath.makeContiguousUTF8()
        result.flags.insert(.isBelowBasePath)
        return withUnsafePointer(to: result) { $0.hasIDBytes(of: basePath) } ? result : self
    }

    /// Whether `id` is this node's ID, usually without making a string for it.
    func hasID(_ id: String) -> Bool { withUnsafePointer(to: self) { $0.hasID(id) } }

    /// The URL to create a record with: `nil` when its ID and directory flag already
    /// determine `url`. The ID must be `url.path`.
    static func explicitURL(_ url: URL, id: String, isDirectory: Bool) -> URL? {
        guard url.hasDirectoryPath == isDirectory else { return url }
        var path = id
        if path.withUTF8(isOrdinaryPath) { return nil }
        let derived = URL(filePath: id, directoryHint: isDirectory ? .isDirectory : .notDirectory)
        return derived == url && derived.path.utf8.elementsEqual(id.utf8) ? nil : url
    }

    /// Whether the path is plain ASCII without anything a URL could treat specially:
    /// empty, "." and ".." components, and characters with a meaning in URLs.
    static func isOrdinaryPath(_ path: UnsafeBufferPointer<UInt8>) -> Bool {
        guard path.first == 0x2F else { return false }
        var componentStart = 1
        for (position, byte) in path.enumerated().dropFirst() {
            if byte == 0x2F {
                guard isOrdinaryComponent(path[componentStart..<position]) else { return false }
                componentStart = position + 1
            } else if !isOrdinaryByte(byte) {
                return false
            }
        }
        return isOrdinaryComponent(path[componentStart...])
    }

    /// Whether a path stays ordinary when "/" and this name follow it.
    static func isOrdinaryName(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        isOrdinaryComponent(name[...]) && name.allSatisfy { $0 != 0x2F && isOrdinaryByte($0) }
    }

    private static func isOrdinaryByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0..<0x20, 0x7F..., 0x25, 0x3F, 0x23, 0x3B:  // Control, not ASCII, "%", "?", "#", ";"
            false
        default:
            true
        }
    }

    private static func isOrdinaryComponent(_ component: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        switch component.count {
        case 0: false
        case 1: component.first != 0x2E
        case 2: component.first != 0x2E || component.last != 0x2E
        default: true
        }
    }

    /// Keep names used by archives and exclusion accounting stable, and localize only presentation.
    var displayName: String {
        guard isSynthetic else { return name }
        switch name {
        case "Excluded & Unattributed":
            return String(localized: "Excluded & Unattributed", comment: "Storage excluded from the scan or not attributable to a file.")
        case "System & Unattributed":
            return String(localized: "System & Unattributed", comment: "System storage and other used space not attributable to a file.")
        default:
            return name
        }
    }

    var itemKind: String { kindLabel.title }

    var kindLabel: FileNodeKindLabel { withUnsafePointer(to: self) { $0.kindLabel } }

    func itemKind(activeTarget: ScanTarget?) -> String {
        if let activeTarget,
           activeTarget.kind == .volume,
           isDirectory,
           !isSynthetic,
           url.standardizedFileURL.path == activeTarget.url.standardizedFileURL.path {
            return String(localized: "Volume", comment: "Kind label for the root of a scanned disk volume.")
        }
        return itemKind
    }

    var supportsFileActions: Bool {
        !isSynthetic
    }

    /// Pass a `nil` URL only when `id` is the node's absolute path.
    static func directory(
        id: String,
        url: URL?,
        name: String,
        children: [FileNodeRecord],
        lastModified: Date?,
        fileIdentity: FileIdentity? = nil,
        linkCount: UInt64 = 1,
        isPackage: Bool,
        isAccessible: Bool
    ) -> FileNodeRecord {
        let totals = FileNodeChildTotals(children)
        return FileNodeRecord(
            id: id,
            url: url,
            name: name,
            isDirectory: true,
            isSymbolicLink: false,
            allocatedSize: totals.allocatedSize,
            logicalSize: totals.logicalSize,
            descendantFileCount: totals.descendantFileCount,
            lastModified: lastModified,
            fileIdentity: fileIdentity,
            linkCount: linkCount,
            isPackage: isPackage,
            isAccessible: isAccessible && totals.childrenAreAccessible,
            isSelfAccessible: isAccessible,
            isSynthetic: false,
            isAutoSummarized: false
        )
    }
}

nonisolated struct FileNodeChildTotals {
    private(set) var allocatedSize: Int64 = 0
    private(set) var logicalSize: Int64 = 0
    private(set) var descendantFileCount = 0
    private(set) var childrenAreAccessible = true

    init() {}

    init<Children: Sequence>(_ children: Children) where Children.Element == FileNodeRecord {
        for child in children { withUnsafePointer(to: child) { add($0) } }
    }

    mutating func add(_ child: UnsafePointer<FileNodeRecord>) {
        allocatedSize = ScanIntegerMath.saturatingAdd(allocatedSize, child.pointee.allocatedSize)
        logicalSize = ScanIntegerMath.saturatingAdd(logicalSize, child.pointee.logicalSize)
        childrenAreAccessible = childrenAreAccessible && child.pointee.isAccessible
        descendantFileCount = ScanIntegerMath.saturatingAdd(
            descendantFileCount,
            Self.fileCount(
                isDirectory: child.isDirectory,
                isSymbolicLink: child.pointee.isSymbolicLink,
                isSynthetic: child.pointee.isSynthetic,
                descendantFileCount: child.pointee.descendantFileCount
            )
        )
    }

    /// How many files a child adds to its parent's descendant count.
    @inline(__always)
    static func fileCount(
        isDirectory: Bool,
        isSymbolicLink: Bool,
        isSynthetic: Bool,
        descendantFileCount: Int
    ) -> Int {
        if isDirectory { return descendantFileCount }
        return isSymbolicLink || isSynthetic ? 0 : 1
    }
}

extension FileNodeRecord {
    nonisolated func replacingAllocatedSize(
        _ allocatedSize: Int64, unduplicated unduplicatedAllocatedSize: Int64? = nil,
        data dataAllocatedSize: Int64? = nil
    ) -> FileNodeRecord {
        var result = self
        result.allocatedSize = allocatedSize
        result.setSharedSizes(
            unduplicated: unduplicatedAllocatedSize ?? self.unduplicatedAllocatedSize,
            data: dataAllocatedSize ?? self.dataAllocatedSize
        )
        return result
    }

    /// This directory with the totals of its current children.
    nonisolated func replacingTotals(
        allocatedSize: Int64,
        logicalSize: Int64,
        descendantFileCount: Int,
        childrenAreAccessible: Bool
    ) -> FileNodeRecord {
        var result = self
        result.allocatedSize = allocatedSize
        result.logicalSize = logicalSize
        result.descendantFileCount = descendantFileCount
        result.setSharedSizes(unduplicated: allocatedSize, data: allocatedSize)
        if isSelfAccessible, childrenAreAccessible {
            result.flags.insert(.isAccessible)
        } else {
            result.flags.remove(.isAccessible)
        }
        return result
    }

    nonisolated var systemImageName: String {
        if isSynthetic {
            return "internaldrive.fill"
        }
        if isSymbolicLink {
            return "arrowshape.turn.up.right.circle.fill"
        }
        if isPackage {
            return "shippingbox.fill"
        }
        return isDirectory ? "folder.fill" : "doc.fill"
    }

    nonisolated var secondaryStatusText: String? {
        if isSynthetic {
            return String(localized: "Estimated from volume usage", comment: "Secondary status shown for system storage estimated from volume usage.")
        }
        if isAutoSummarized {
            return String(localized: "Summarized (\(descendantFileCount) files)", comment: "Secondary status showing how many files are represented by a summarized directory.")
        }
        if !isAccessible {
            return String(localized: "Limited access", comment: "Secondary status for a file or folder that could not be fully read.")
        }
        return sharedStorageStatusText
    }

    nonisolated var sharedStorageStatusText: String? {
        if cloneIdentity != nil {
            return String(localized: "APFS clone · shared storage", comment: "Secondary status for a full APFS clone whose data storage is shared with another file.")
        }
        if mayShareDataBlocks {
            return String(localized: "May share APFS storage", comment: "Secondary status for a file that may still share some APFS data blocks with another file.")
        }
        return nil
    }

    nonisolated var sharedStorageDescription: String? {
        if cloneIdentity != nil {
            return String(
                localized: "APFS lets files share storage, but Finder may show the full file size for every clone. Radix counts shared bytes once, so one file carries the allocated size and the others may show zero. That file is only an accounting representative, not an original. Deleting one clone may not free the displayed amount.",
                comment: "Inspector explanation for a full APFS clone, Finder's size display, and Radix's shared-storage accounting."
            )
        }
        if mayShareDataBlocks {
            return String(
                localized: "Parts of this file may share APFS storage. macOS does not expose enough information for Radix to calculate exact shared or reclaimable bytes.",
                comment: "Inspector explanation for a file that may still share some APFS data blocks."
            )
        }
        return nil
    }

}

/// The properties of a record that take more than reading one stored property, without
/// copying all of it. Going through `pointee` makes that copy, which dominates loops
/// over millions of records.
nonisolated extension UnsafePointer<FileNodeRecord> {
    var id: String {
        guard pointee.flags.contains(.isBelowBasePath) else { return pointee.basePath }
        return withParts { parent, name in
            String(unsafeUninitializedCapacity: parent.count + 1 + name.count) { id in
                Self.join(parent, name, into: id)
                return parent.count + 1 + name.count
            }
        }
    }

    /// The UTF-8 bytes of the ID, without making a string for it.
    func withIDBytes<Value>(_ body: (UnsafeBufferPointer<UInt8>) -> Value) -> Value {
        guard pointee.flags.contains(.isBelowBasePath) else {
            return pointee.basePath.utf8.withContiguousStorageIfAvailable(body)!
        }
        return withParts { parent, name in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: parent.count + 1 + name.count) { id in
                Self.join(parent, name, into: id)
                return body(UnsafeBufferPointer(id))
            }
        }
    }

    /// The ID of the parent, if this node shares the string of it.
    var sharedParentID: String? { pointee.flags.contains(.isBelowBasePath) ? pointee.basePath : nil }

    func hasID(_ id: String) -> Bool {
        guard pointee.flags.contains(.isBelowBasePath) else { return pointee.basePath == id }
        // Strings with other bytes can still be equal, but not if both are ASCII.
        return hasIDBytes(of: id) || !(id.isASCII && pointee.name.isASCII && pointee.basePath.isASCII) && self.id == id
    }

    func hasSameID(as other: Self) -> Bool {
        guard pointee.flags.contains(.isBelowBasePath), other.pointee.flags.contains(.isBelowBasePath),
              pointee.name == other.pointee.name, pointee.basePath == other.pointee.basePath else {
            return hasID(other.id)
        }
        return true
    }

    /// Whether the ID is `parentID`, a "/", and one more component.
    func isRightBelow(_ parentID: String) -> Bool {
        if pointee.flags.contains(.isBelowBasePath) {
            return pointee.basePath == parentID && pointee.name.utf8.withContiguousStorageIfAvailable {
                memchr($0.baseAddress!, 0x2F, $0.count) == nil
            }!
        }
        guard let start = FilePathContainment.exactPrefixLength(of: pointee.basePath, below: parentID) else { return false }
        return pointee.basePath.utf8.withContiguousStorageIfAvailable {
            $0.count > start && memchr($0.baseAddress! + start, 0x2F, $0.count - start) == nil
        }!
    }

    /// Whether this node shares its parent's ID, `parentID`, and only adds a name that
    /// keeps an ordinary path ordinary.
    func hasOrdinaryName(below parentID: String) -> Bool {
        pointee.flags.contains(.isBelowBasePath) && !pointee.isSynthetic && pointee.explicitURL == nil
            && pointee.basePath == parentID
            && pointee.name.utf8.withContiguousStorageIfAvailable(FileNodeRecord.isOrdinaryName)!
    }

    /// Where the last component starts in the IDs of nodes right below this one.
    var childNameStart: Int { withIDBytes { $0.last == 0x2F ? $0.count : $0.count + 1 } }

    /// `start` must be the `childNameStart` of a node that this one is right below.
    @inline(__always)
    func withLastPathComponent<Value>(
        from start: Int,
        _ body: (UnsafeBufferPointer<UInt8>) -> Value
    ) -> Value {
        if pointee.flags.contains(.isBelowBasePath) {
            return pointee.name.utf8.withContiguousStorageIfAvailable(body)!
        }
        return pointee.basePath.utf8.withContiguousStorageIfAvailable {
            body(UnsafeBufferPointer(rebasing: $0[start...]))
        }!
    }

    /// Whether both nodes share the ID of their parent.
    func hasSameParentPath(as other: Self) -> Bool {
        pointee.flags.contains(.isBelowBasePath) && other.pointee.flags.contains(.isBelowBasePath)
            && pointee.basePath == other.pointee.basePath
    }

    /// The parent's path without a final "/" and the name, or `nil` and the ID if this
    /// node does not share the ID of its parent.
    @inline(__always)
    func withPathParts<Value>(
        _ body: (_ parent: UnsafeBufferPointer<UInt8>?, _ name: UnsafeBufferPointer<UInt8>) -> Value
    ) -> Value {
        guard pointee.flags.contains(.isBelowBasePath) else {
            return pointee.basePath.utf8.withContiguousStorageIfAvailable { body(nil, $0) }!
        }
        return withParts { body($0, $1) }
    }

    fileprivate func hasIDBytes(of id: String) -> Bool {
        var id = id
        return id.withUTF8 { id in
            withParts { parent, name in
                id.count == parent.count + 1 + name.count
                    && id[parent.count] == 0x2F
                    && (parent.isEmpty || memcmp(id.baseAddress!, parent.baseAddress!, parent.count) == 0)
                    && memcmp(id.baseAddress! + parent.count + 1, name.baseAddress!, name.count) == 0
            }
        }
    }

    /// The parent's path without a final "/", and the name.
    @inline(__always)
    private func withParts<Value>(
        _ body: (_ parent: UnsafeBufferPointer<UInt8>, _ name: UnsafeBufferPointer<UInt8>) -> Value
    ) -> Value {
        pointee.basePath.utf8.withContiguousStorageIfAvailable { parent in
            pointee.name.utf8.withContiguousStorageIfAvailable { name in
                body(parent.last == 0x2F ? UnsafeBufferPointer(rebasing: parent.dropLast()) : parent, name)
            }!
        }!
    }

    private static func join(
        _ parent: UnsafeBufferPointer<UInt8>, _ name: UnsafeBufferPointer<UInt8>,
        into id: UnsafeMutableBufferPointer<UInt8>
    ) {
        memcpy(id.baseAddress!, parent.baseAddress!, parent.count)
        id[parent.count] = 0x2F
        memcpy(id.baseAddress! + parent.count + 1, name.baseAddress!, name.count)
    }

    var isDirectory: Bool { pointee.isDirectory }

    var cloneIdentity: CloneIdentity? {
        pointee.flags.contains(.hasCloneIdentity) ? pointee.extras?.cloneIdentity : nil
    }

    var lastModified: Date? { modificationTime.map(Date.init(timeIntervalSinceReferenceDate:)) }

    /// `lastModified` without a `Date`, which takes much longer to make than to use.
    var modificationTime: TimeInterval? {
        pointee.flags.contains(.hasModificationTime) ? pointee.modificationTime : nil
    }

    /// The inode number, unless only `fileIdentity` has it.
    var inode: UInt64? { pointee.flags.contains(.hasDeviceAndInode) ? pointee.inode : nil }

    /// The device of `inode`. Such an identity has no volume token.
    var device: UInt64 {
        // Device IDs are signed 32-bit numbers in a wider field.
        UInt64(truncatingIfNeeded: Int32(bitPattern: pointee.device))
    }

    /// Whether the ID and the name alone say where the node is.
    var isLocatedByID: Bool { !pointee.isSynthetic && pointee.extras?.uncommon == nil }

    var fileIdentity: FileIdentity? {
        guard pointee.flags.contains(.hasDeviceAndInode) else { return pointee.extras?.uncommon?.fileIdentity }
        return FileIdentity(
            device: device,
            inode: pointee.inode,
            birthTime: pointee.flags.contains(.hasBirthTime)
                ? Date(timeIntervalSinceReferenceDate: pointee.birthTime)
                : nil
        )
    }

    var displayName: String {
        pointee.isSynthetic ? pointee.displayName : pointee.name
    }

    var displayNameByteCount: Int { pointee.isSynthetic ? pointee.displayName.utf8.count : pointee.name.utf8.count }

    @inline(__always)
    func withDisplayNameBytes<Value>(_ body: (UnsafeBufferPointer<UInt8>) -> Value) -> Value {
        guard pointee.isSynthetic else { return pointee.name.utf8.withContiguousStorageIfAvailable(body)! }
        var name = pointee.displayName
        return name.withUTF8(body)
    }

    var kindLabel: FileNodeKindLabel {
        if pointee.isSynthetic { return .systemData }
        if pointee.isAutoSummarized { return .summarized }
        if pointee.isSymbolicLink { return .alias }
        if pointee.isPackage { return .package }
        return isDirectory ? .folder : .file
    }
}

nonisolated enum FileNodeKindLabel: Int, CaseIterable, Sendable {
    case systemData, summarized, alias, package, folder, file

    var title: String {
        switch self {
        case .systemData:
            String(localized: "System Data", comment: "Kind label for storage that cannot be attributed to a regular file.")
        case .summarized:
            String(localized: "Summarized", comment: "Kind label for a directory whose contents are summarized for performance.")
        case .alias:
            String(localized: "Alias", comment: "Kind label for a symbolic link.")
        case .package:
            String(localized: "Package", comment: "Kind label for an app bundle or package.")
        case .folder:
            String(localized: "Folder", comment: "Kind label for a directory.")
        case .file:
            String(localized: "File", comment: "Kind label for a regular file.")
        }
    }
}

private extension String {
    nonisolated var isASCII: Bool {
        utf8.withContiguousStorageIfAvailable { $0.reduce(UInt8(0), |) < 0x80 } ?? utf8.allSatisfy { $0 < 0x80 }
    }
}
