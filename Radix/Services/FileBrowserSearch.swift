import Foundation

nonisolated protocol FileSearching: Sendable {
    /// Returns matching nodes with at most one row per node ID.
    func search(
        snapshotID: UUID,
        treeStore: FileTreeStore,
        query: FileBrowserQuery,
        sortOrder: [FileNodeTableComparator],
        excludingSubtreesRootedAt hiddenNodeIDs: Set<FileNodeRecord.ID>
    ) async throws -> FileNodeList

    func pruneIndexes(keeping snapshotID: UUID?) async
}

actor FileBrowserDisplayService {
    func children(in treeStore: FileTreeStore, directoryID: String) throws -> [FileNodeRecord] {
        try treeStore.children(of: directoryID, cancellationCheck: { try Task.checkCancellation() })
    }

    func currentContentsProjection(
        _ nodes: [FileNodeRecord],
        query: FileBrowserQuery,
        sortOrder: [FileNodeTableComparator],
        hiddenNodeIDs: Set<FileNodeRecord.ID>,
        fileTreeStore: FileTreeStore?,
        debounceDuration: Duration
    ) async throws -> FileBrowserDisplayProjection {
        try await Task.sleep(for: debounceDuration)
        let cancellation = ParallelCancellation()
        return try await withTaskCancellationHandler {
            let visibleNodes = try FileBrowserResults.visibleNodes(
                nodes,
                hiddenNodeIDs: hiddenNodeIDs,
                fileTreeStore: fileTreeStore,
                cancellationCheck: cancellation.check
            )
            let refreshedNodes = try FileBrowserResults.filteredAndSortedCurrentContents(
                visibleNodes,
                query: query,
                sortOrder: sortOrder,
                fileTreeStore: fileTreeStore,
                cancellation: cancellation
            )
            return try FileBrowserDisplayProjection(
                nodes: FileNodeList(refreshedNodes),
                cancellationCheck: cancellation.check
            )
        } onCancel: {
            cancellation.cancel()
        }
    }
}

actor FileSearchService: FileSearching {
    private struct CachedIndex {
        let snapshotID: UUID
        let treeContentID: UUID
        let index: FileSearchIndex
        var paths: FileSearchPaths?
    }

    private var cachedIndex: CachedIndex?

    func search(
        snapshotID: UUID,
        treeStore: FileTreeStore,
        query: FileBrowserQuery,
        sortOrder: [FileNodeTableComparator],
        excludingSubtreesRootedAt hiddenNodeIDs: Set<FileNodeRecord.ID> = []
    ) async throws -> FileNodeList {
        guard query.isActive else { return FileNodeList([]) }
        let cancellation = ParallelCancellation()
        return try await withTaskCancellationHandler {
            let hiddenNodes = try treeStore.subtreeMembership(
                rootedAt: hiddenNodeIDs,
                cancellationCheck: cancellation.check
            )
            let nodeIndices = treeStore.indexedNodeIndices()
            let matches = try treeStore.withRecords(at: nodeIndices) { records in
                try matches(
                    for: query.prepared(),
                    in: records,
                    nodeIndices: nodeIndices,
                    snapshotID: snapshotID,
                    treeStore: treeStore,
                    cancellation: cancellation
                ) { offset in
                    // The root of the scan is never a result.
                    !hiddenNodes.contains(nodeIndices[offset])
                        && treeStore.parentIndex(of: nodeIndices[offset]) != nil
                }
            }.map { nodeIndices[Int($0)] }
            let sortedOffsets = try treeStore.withRecords(at: matches) { records in
                try FileNodeSorting.sortedOffsets(
                    of: records,
                    sortOrder: sortOrder,
                    fileTreeStore: treeStore,
                    cancellation: cancellation
                )
            }
            return FileNodeList(sortedOffsets.map { matches[Int($0)] }, in: treeStore)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func matches(
        for query: PreparedFileBrowserQuery,
        in records: FileNodeRecords,
        nodeIndices: [FileTreeNodeIndex],
        snapshotID: UUID,
        treeStore: FileTreeStore,
        cancellation: ParallelCancellation,
        where isIncluded: @Sendable (Int) -> Bool
    ) throws -> [UInt32] {
        let folding = SearchFolding()
        if cachedIndex?.snapshotID != snapshotID || cachedIndex?.treeContentID != treeStore.contentID
            || cachedIndex?.index.folding != folding {
            cachedIndex = nil
        }
        guard query.hasText else {
            return try ParallelWork.mapRanges(of: records.count, cancellation: cancellation) { range in
                range.compactMap { offset in
                    query.matchesMetadata(of: records[offset]) && isIncluded(offset) ? UInt32(offset) : nil
                }
            }.flatMap { $0 }
        }

        var cached = try cachedIndex ?? CachedIndex(
            snapshotID: snapshotID,
            treeContentID: treeStore.contentID,
            index: FileSearchIndex(records: records, folding: folding, cancellation: cancellation)
        )
        cachedIndex = cached
        if query.includesPath, cached.paths == nil {
            cached.paths = try FileSearchPaths(
                records: records,
                nodeIndices: nodeIndices,
                treeStore: treeStore,
                cancellation: cancellation
            )
            cachedIndex = cached
        }
        return try cached.index.matches(
            for: query,
            in: records,
            paths: cached.paths,
            cancellation: cancellation,
            where: isIncluded
        )
    }

    func pruneIndexes(keeping snapshotID: UUID?) {
        if cachedIndex?.snapshotID != snapshotID { cachedIndex = nil }
    }
}
