import Foundation

struct FileBrowserDisplayRequest: Sendable {
    let generation: Int
    let displayContext: FileBrowserDisplayContext
}

struct FileBrowserDisplayContext: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case currentContents(contentID: String, revision: Int)
        case entireScan
    }

    let source: Source
    let snapshotID: UUID?
    let treeContentID: UUID?
    let query: FileBrowserQuery
    let sortOrder: [FileNodeTableComparator]
    let hiddenNodeIDs: Set<FileNodeRecord.ID>

    static let empty = FileBrowserDisplayContext(
        source: .currentContents(contentID: "", revision: 0),
        snapshotID: nil,
        treeContentID: nil,
        query: FileBrowserQuery(),
        sortOrder: [],
        hiddenNodeIDs: []
    )

    func differsOnlyInQueryOrSortOrder(from other: Self) -> Bool {
        source == other.source && snapshotID == other.snapshotID && treeContentID == other.treeContentID
            && hiddenNodeIDs == other.hiddenNodeIDs
    }
}

nonisolated struct FileBrowserDisplayProjection: Sendable {
    let nodes: FileNodeList
    let rowsByNodeID: FileNodeList.RowLookup

    init(nodes: [FileNodeRecord]) {
        self.init(nodes: FileNodeList(nodes), cancellationCheck: {})
    }

    init(
        nodes: FileNodeList,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows {
        self.nodes = nodes
        rowsByNodeID = try FileNodeList.RowLookup(nodes, cancellationCheck: cancellationCheck)
    }
}

struct FileBrowserDisplayState {
    /// SwiftUI takes seconds to work out what changed between long lists of rows, and
    /// far longer as they grow, but shows a new table quickly.
    private static let maximumRowCountToUpdate = 5_000

    let nodes: FileNodeList
    /// Changes when the table should be replaced instead of updated.
    let tableGeneration: Int
    let context: FileBrowserDisplayContext
    let rowsByNodeID: FileNodeList.RowLookup
    let displayValueCache: FileBrowserDisplayValueCache

    init(
        nodes: [FileNodeRecord] = [],
        context: FileBrowserDisplayContext = .empty
    ) {
        self.init(
            projection: FileBrowserDisplayProjection(nodes: nodes),
            context: context,
            replacing: nil
        )
    }

    init(
        projection: FileBrowserDisplayProjection,
        context: FileBrowserDisplayContext,
        replacing previous: FileBrowserDisplayState?
    ) {
        self.nodes = projection.nodes
        let previousGeneration = previous?.tableGeneration ?? 0
        let rowCount = max(projection.nodes.count, previous?.nodes.count ?? 0)
        tableGeneration = rowCount > Self.maximumRowCountToUpdate ? previousGeneration + 1 : previousGeneration
        self.context = context
        self.rowsByNodeID = projection.rowsByNodeID
        self.displayValueCache = FileBrowserDisplayValueCache()
    }

    func node(id: FileNodeRecord.ID) -> FileNodeRecord? {
        rowsByNodeID[id].map { nodes[$0] }
    }

    func firstNodeID(in ids: Set<FileNodeRecord.ID>) -> FileNodeRecord.ID? {
        ids.lazy.compactMap { rowsByNodeID[$0] }.min().map { nodes[$0].id }
    }

    func nodes(ids: Set<FileNodeRecord.ID>) -> [FileNodeRecord] {
        ids.compactMap { rowsByNodeID[$0] }.sorted().map { nodes[$0] }
    }

    func displayValues(
        for node: FileNodeRecord,
        hidesPackageContents: Bool = false
    ) -> FileBrowserNodeDisplayValues {
        let cacheKey = FileBrowserDisplayValueCacheKey(
            nodeID: node.id,
            hidesPackageContents: hidesPackageContents
        )
        if let cachedValues = displayValueCache.valuesByKey[cacheKey] {
            return cachedValues
        }

        let values = FileBrowserNodeDisplayValues(
            node: node,
            hidesPackageContents: hidesPackageContents
        )
        displayValueCache.valuesByKey[cacheKey] = values
        return values
    }
}

final class FileBrowserDisplayValueCache {
    var valuesByKey: [FileBrowserDisplayValueCacheKey: FileBrowserNodeDisplayValues] = [:]
}

struct FileBrowserDisplayValueCacheKey: Hashable {
    let nodeID: FileNodeRecord.ID
    let hidesPackageContents: Bool
}

enum FileBrowserPackageContents {
    nonisolated static func areHidden(
        for node: FileNodeRecord,
        fileTreeStore: FileTreeStore?
    ) -> Bool {
        node.isPackage &&
            node.isDirectory &&
            !node.isAutoSummarized &&
            (node.descendantFileCount > 0 || node.allocatedSize > 0 || node.logicalSize > 0) &&
            fileTreeStore?.containsChildren(id: node.id) != true
    }
}

struct FileBrowserNodeDisplayValues: Equatable, Sendable {
    let allocatedSize: String
    let descendantCount: String
    let modifiedDate: String

    init(node: FileNodeRecord, hidesPackageContents: Bool = false) {
        allocatedSize = RadixFormatters.size(node.allocatedSize)
        descendantCount = Self.descendantCountText(
            for: node,
            hidesPackageContents: hidesPackageContents
        )
        modifiedDate = RadixFormatters.date(node.lastModified)
    }

    private static func descendantCountText(
        for node: FileNodeRecord,
        hidesPackageContents: Bool
    ) -> String {
        if hidesPackageContents && node.isPackage {
            return "—"
        }
        if node.isDirectory {
            return "\(node.descendantFileCount)"
        }
        if node.isSynthetic || node.isSymbolicLink {
            return "—"
        }
        return "1"
    }
}
