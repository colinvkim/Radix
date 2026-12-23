import Foundation

enum FileBrowserResults {
    nonisolated static func visibleNodes(
        _ nodes: [FileNodeRecord],
        hiddenNodeIDs: Set<FileNodeRecord.ID>,
        fileTreeStore: FileTreeStore?
    ) -> [FileNodeRecord] {
        visibleNodes(
            nodes,
            hiddenNodeIDs: hiddenNodeIDs,
            fileTreeStore: fileTreeStore,
            cancellationCheck: {}
        )
    }

    nonisolated static func visibleNodes(
        _ nodes: [FileNodeRecord],
        hiddenNodeIDs: Set<FileNodeRecord.ID>,
        fileTreeStore: FileTreeStore?,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> [FileNodeRecord] {
        guard !hiddenNodeIDs.isEmpty,
              let fileTreeStore else {
            try cancellationCheck()
            return nodes
        }

        let hiddenNodes = fileTreeStore.preparedNodeSet(for: hiddenNodeIDs)
        var visibleNodes: [FileNodeRecord] = []
        visibleNodes.reserveCapacity(nodes.count)

        for (offset, node) in nodes.enumerated() {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            if !fileTreeStore.isNodeOrDescendant(node.id, of: hiddenNodes) {
                visibleNodes.append(node)
            }
        }
        try cancellationCheck()
        return visibleNodes
    }

    nonisolated static func filteredAndSortedCurrentContents(
        _ nodes: [FileNodeRecord],
        query: FileBrowserQuery,
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore? = nil,
        cancellation: ParallelCancellation = ParallelCancellation()
    ) throws -> [FileNodeRecord] {
        guard query.isActive else {
            return try sorted(nodes, sortOrder: sortOrder, fileTreeStore: fileTreeStore, cancellation: cancellation)
        }

        let preparedQuery = query.prepared()
        return try nodes.withUnsafeBufferPointer { nodes in
            guard let base = nodes.baseAddress else { return [] }
            let records = FileNodeRecords(nodes)
            let matches = if preparedQuery.hasText {
                try FileSearchIndex(records: records, folding: SearchFolding(), cancellation: cancellation)
                    .matches(for: preparedQuery, in: records, cancellation: cancellation)
            } else {
                nodes.indices.filter { preparedQuery.matchesMetadata(of: records[$0]) }.map { UInt32($0) }
            }
            guard !matches.isEmpty else { return [] }
            return try matches.map { FileTreeNodeIndex(rawValue: $0) }.withUnsafeBufferPointer { matches in
                try FileNodeSorting.sortedOffsets(
                    of: FileNodeRecords(base: base, indices: matches),
                    sortOrder: sortOrder,
                    fileTreeStore: fileTreeStore,
                    cancellation: cancellation
                ).map { nodes[Int(matches[Int($0)].rawValue)] }
            }
        }
    }

    nonisolated static func sorted(
        _ nodes: [FileNodeRecord],
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore? = nil,
        cancellation: ParallelCancellation = ParallelCancellation()
    ) throws -> [FileNodeRecord] {
        try nodes.withUnsafeBufferPointer { nodes in
            try FileNodeSorting.sortedOffsets(
                of: FileNodeRecords(nodes),
                sortOrder: sortOrder,
                fileTreeStore: fileTreeStore,
                cancellation: cancellation
            ).map { nodes[Int($0)] }
        }
    }
}
