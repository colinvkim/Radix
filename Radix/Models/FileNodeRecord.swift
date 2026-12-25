import Foundation

/// Where a node lives. Building a URL costs more than the rest of a record, so
/// bulk loads omit one that the ID and directory flag already determine.
nonisolated private struct FileNodeLocation: Equatable, Sendable {
    let id: String
    let explicitURL: URL?
    let isDirectory: Bool

    var url: URL {
        explicitURL ?? URL(filePath: id, directoryHint: isDirectory ? .isDirectory : .notDirectory)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.id == rhs.id, lhs.isDirectory == rhs.isDirectory else { return false }
        if lhs.explicitURL == nil, rhs.explicitURL == nil, lhs.id.utf8.elementsEqual(rhs.id.utf8) {
            return true
        }
        return lhs.url == rhs.url
    }
}

nonisolated struct FileNodeRecord: Equatable, Identifiable, Sendable {
    fileprivate let location: FileNodeLocation
    let name: String
    let isSymbolicLink: Bool
    let allocatedSize: Int64
    let unduplicatedAllocatedSize: Int64
    let dataAllocatedSize: Int64
    let logicalSize: Int64
    let descendantFileCount: Int
    let lastModified: Date?
    let fileIdentity: FileIdentity?
    let linkCount: UInt64
    let cloneIdentity: CloneIdentity?
    let mayShareDataBlocks: Bool
    let isPackage: Bool
    let isAccessible: Bool
    let isSelfAccessible: Bool
    let isSynthetic: Bool
    let isAutoSummarized: Bool

    var id: String { location.id }
    var url: URL { location.url }
    var isDirectory: Bool { location.isDirectory }

    /// The URL this record was created with, or `nil` when `url` derives from `id`.
    var explicitURL: URL? { location.explicitURL }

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
        self.location = FileNodeLocation(id: id, explicitURL: url, isDirectory: isDirectory)
        self.name = name
        self.isSymbolicLink = isSymbolicLink
        self.allocatedSize = allocatedSize
        self.unduplicatedAllocatedSize = unduplicatedAllocatedSize ?? allocatedSize
        self.dataAllocatedSize = min(
            max(dataAllocatedSize ?? unduplicatedAllocatedSize ?? allocatedSize, 0),
            max(unduplicatedAllocatedSize ?? allocatedSize, 0)
        )
        self.logicalSize = logicalSize
        self.descendantFileCount = descendantFileCount
        self.lastModified = lastModified
        self.fileIdentity = fileIdentity
        self.linkCount = linkCount
        self.cloneIdentity = cloneIdentity
        self.mayShareDataBlocks = mayShareDataBlocks
        self.isPackage = isPackage
        self.isAccessible = isAccessible
        self.isSelfAccessible = isSelfAccessible
        self.isSynthetic = isSynthetic
        self.isAutoSummarized = isAutoSummarized
    }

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
            switch byte {
            case 0x2F:
                guard isOrdinaryComponent(path[componentStart..<position]) else { return false }
                componentStart = position + 1
            case 0..<0x20, 0x7F..., 0x25, 0x3F, 0x23, 0x3B:  // Control, not ASCII, "%", "?", "#", ";"
                return false
            default:
                break
            }
        }
        return isOrdinaryComponent(path[componentStart...])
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

    init<Children: Sequence>(_ children: Children) where Children.Element == FileNodeRecord {
        for child in children {
            allocatedSize = ScanIntegerMath.saturatingAdd(allocatedSize, child.allocatedSize)
            logicalSize = ScanIntegerMath.saturatingAdd(logicalSize, child.logicalSize)
            childrenAreAccessible = childrenAreAccessible && child.isAccessible
            descendantFileCount = ScanIntegerMath.saturatingAdd(
                descendantFileCount,
                Self.fileCount(
                    isDirectory: child.isDirectory,
                    isSymbolicLink: child.isSymbolicLink,
                    isSynthetic: child.isSynthetic,
                    descendantFileCount: child.descendantFileCount
                )
            )
        }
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
        FileNodeRecord(
            id: id,
            url: explicitURL,
            name: name,
            isDirectory: isDirectory,
            isSymbolicLink: isSymbolicLink,
            allocatedSize: allocatedSize,
            unduplicatedAllocatedSize: unduplicatedAllocatedSize ?? self.unduplicatedAllocatedSize,
            dataAllocatedSize: dataAllocatedSize ?? self.dataAllocatedSize,
            logicalSize: logicalSize,
            descendantFileCount: descendantFileCount,
            lastModified: lastModified,
            fileIdentity: fileIdentity,
            linkCount: linkCount,
            cloneIdentity: cloneIdentity,
            mayShareDataBlocks: mayShareDataBlocks,
            isPackage: isPackage,
            isAccessible: isAccessible,
            isSelfAccessible: isSelfAccessible,
            isSynthetic: isSynthetic,
            isAutoSummarized: isAutoSummarized
        )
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

/// The computed properties of a record, read without copying all of it. Going through
/// `pointee` makes that copy, which dominates loops over millions of records.
nonisolated extension UnsafePointer<FileNodeRecord> {
    var id: String { pointee.location.id }
    var isDirectory: Bool { pointee.location.isDirectory }

    var displayName: String {
        pointee.isSynthetic ? pointee.displayName : pointee.name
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
