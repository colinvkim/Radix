import Foundation

/// What the disk map says in words: the open folder and its size, or the item
/// that is pointed at or selected.
nonisolated struct DiskMapReadout: Equatable, Sendable {
    let title: String
    let size: String
    /// Share of the folder, file count or free space.
    var detail: String?
    /// Whether the item is in the Discard Pile.
    var status: String?
    /// Says that part of this item couldn't be read. Only VoiceOver says it here, because
    /// the window title shows the warnings.
    var coverage: String?

    var accessibilityDescription: String {
        [title, size, detail, status, coverage].compactMap { $0 }.joined(separator: ", ")
    }

    static func folder(
        _ folder: FileNodeRecord,
        in treeStore: DiskMapTreeStore
    ) -> DiskMapReadout {
        if let freeSpace = treeStore.freeSpace(inVisualRoot: folder.id) {
            let capacity = folder.allocatedSize
            return DiskMapReadout(
                title: folder.displayName,
                size: RadixFormatters.size(max(capacity - freeSpace, 0)),
                detail: String(
                    localized: "\(RadixFormatters.size(freeSpace)) free of \(RadixFormatters.size(capacity))",
                    comment: "Available and total capacity of a disk."
                ),
                coverage: coverageStatus(for: folder)
            )
        }
        return DiskMapReadout(
            title: folder.displayName,
            size: RadixFormatters.size(folder.allocatedSize),
            detail: folder.isDirectory
                ? String(localized: "\(folder.descendantFileCount) files", comment: "Tooltip metadata counting files in a directory.")
                : nil,
            coverage: coverageStatus(for: folder)
        )
    }

    static func item(
        _ node: FileNodeRecord,
        inFolder folder: FileNodeRecord,
        treeStore: DiskMapTreeStore,
        discardPileRole: DiscardPileVisualizationOverlayRole? = nil
    ) -> DiskMapReadout {
        DiskMapReadout(
            title: node.displayName,
            size: RadixFormatters.size(node.allocatedSize),
            detail: treeStore.freeSpaceDetail(for: node.id)
                ?? share(of: node.allocatedSize, inFolder: folder),
            status: discardPileRole?.statusText,
            coverage: coverageStatus(for: node)
        )
    }

    static func smallerItems(
        label: String,
        size: Int64,
        discardPileRole: DiscardPileVisualizationOverlayRole? = nil
    ) -> DiskMapReadout {
        DiskMapReadout(
            title: label,
            size: RadixFormatters.size(size),
            detail: String(localized: "Too small to show individually", comment: "Chart detail explaining why grouped items are combined."),
            status: discardPileRole?.statusText
        )
    }

    private static func share(of size: Int64, inFolder folder: FileNodeRecord) -> String? {
        guard let percentage = RadixFormatters.percentage(part: size, total: folder.allocatedSize) else {
            return nil
        }
        return String(
            localized: "\(percentage) of \(folder.displayName)",
            comment: "Disk map readout: an item's share of the open folder. First value is a percentage, second is the folder name."
        )
    }

    private static func coverageStatus(for node: FileNodeRecord) -> String? {
        guard !node.isAccessible, !node.isSynthetic else { return nil }
        guard node.isDirectory, node.isSelfAccessible else {
            return String(localized: "Limited access", comment: "Secondary status for a file or folder that could not be fully read.")
        }
        return String(
            localized: "Some contents couldn’t be read",
            comment: "Disk map readout for a folder whose size is incomplete because part of it was unreadable during the scan."
        )
    }
}
