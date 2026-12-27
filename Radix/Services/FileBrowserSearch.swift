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

    /// Drops everything that no search in this tree needs.
    func pruneIndexes(keeping treeStore: FileTreeStore?) async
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
        /// The tree whose nodes are in the index, whatever its updates changed.
        let sharedTreeID: UUID
        let index: FileSearchIndex
        var paths: FileSearchPaths?
        var update: Update?

        /// The index with the changed nodes of an updated tree.
        struct Update {
            let treeID: UUID
            let index: FileSearchIndex
            var paths: FileSearchPaths?
        }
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
            let nodes = FileSearchNodes(treeStore)
            let rootIndex = treeStore.nodeIndex(id: treeStore.rootID)
            let matches = try nodes.inTraversalOrder(
                nodes.withRecords { records in
                    try matches(
                        for: query.prepared(), in: records, nodes: nodes, treeStore: treeStore, cancellation: cancellation
                    ) { offset in
                        // The root of the scan is never a result.
                        let index = nodes[offset]
                        return nodes.isCurrent(offset) && index != rootIndex && !hiddenNodes.contains(index)
                    }
                },
                cancellation: cancellation
            )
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
        nodes: FileSearchNodes,
        treeStore: FileTreeStore,
        cancellation: ParallelCancellation,
        where isIncluded: @Sendable (Int) -> Bool
    ) throws -> [UInt32] {
        let folding = SearchFolding()
        if cachedIndex?.sharedTreeID != nodes.sharedTree.contentID || cachedIndex?.index.folding != folding {
            cachedIndex = nil
        }
        guard query.hasText else {
            return try nodes.offsets.flatMap { offsets in
                try ParallelWork.mapRanges(of: offsets.count, cancellation: cancellation) { range in
                    range.compactMap { position in
                        let offset = offsets.lowerBound + position
                        return query.matchesMetadata(of: records[offset]) && isIncluded(offset) ? UInt32(offset) : nil
                    }
                }.flatMap { $0 }
            }
        }

        let (index, paths) = try index(
            of: nodes, records: records, treeStore: treeStore, folding: folding,
            includingPaths: query.includesPath, cancellation: cancellation
        )
        return try index.matches(for: query, in: records, paths: paths, cancellation: cancellation, where: isIncluded)
    }

    private func index(
        of nodes: FileSearchNodes,
        records: FileNodeRecords,
        treeStore: FileTreeStore,
        folding: SearchFolding,
        includingPaths: Bool,
        cancellation: ParallelCancellation
    ) throws -> (FileSearchIndex, FileSearchPaths?) {
        var cached = try cachedIndex ?? CachedIndex(
            sharedTreeID: nodes.sharedTree.contentID,
            index: nodes.sharedTree.withRecords(at: nodes.sharedNodes) {
                try FileSearchIndex(records: $0, folding: folding, cancellation: cancellation)
            }
        )
        cachedIndex = cached
        if includingPaths, cached.paths == nil {
            cached.paths = try FileSearchPaths(
                records: records,
                nodeIndices: nodes.sharedNodes,
                treeStore: nodes.sharedTree,
                cancellation: cancellation
            )
            cachedIndex = cached
        }
        guard !nodes.changedNodes.isEmpty else { return (cached.index, cached.paths) }

        var update = try cached.update.flatMap { $0.treeID == treeStore.contentID ? $0 : nil } ?? CachedIndex.Update(
            treeID: treeStore.contentID,
            index: treeStore.withRecords(at: nodes.changedNodes) {
                try cached.index.adding($0, cancellation: cancellation)
            }
        )
        if includingPaths, update.paths == nil {
            update.paths = try cached.paths?.adding(
                nodes.changedNodes,
                at: nodes.firstChangedOffset,
                records: records,
                treeStore: treeStore,
                cancellation: cancellation
            )
        }
        cachedIndex?.update = update
        return (update.index, update.paths)
    }

    func pruneIndexes(keeping treeStore: FileTreeStore?) {
        let tree = treeStore.map { $0.sharedTree?.tree ?? $0 }
        if cachedIndex?.sharedTreeID != tree?.contentID { cachedIndex = nil }
    }
}
