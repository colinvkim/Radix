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
        fileTreeStore: FileTreeStore? = nil
    ) -> [FileNodeRecord] {
        filteredAndSortedCurrentContents(
            nodes,
            query: query,
            sortOrder: sortOrder,
            fileTreeStore: fileTreeStore,
            cancellationCheck: {}
        )
    }

    nonisolated static func filteredAndSortedCurrentContents(
        _ nodes: [FileNodeRecord],
        query: FileBrowserQuery,
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore? = nil,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> [FileNodeRecord] {
        guard query.isActive else {
            try cancellationCheck()
            return try sorted(
                nodes,
                sortOrder: sortOrder,
                fileTreeStore: fileTreeStore,
                cancellationCheck: cancellationCheck
            )
        }

        let preparedQuery = query.prepared()
        var filteredNodes: [FileNodeRecord] = []
        filteredNodes.reserveCapacity(min(nodes.count, 256))

        for (offset, node) in nodes.enumerated() {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }

            if preparedQuery.matches(node) {
                filteredNodes.append(node)
            }
        }

        try cancellationCheck()
        return try sorted(
            filteredNodes,
            sortOrder: sortOrder,
            fileTreeStore: fileTreeStore,
            cancellationCheck: cancellationCheck
        )
    }

    nonisolated static func sorted(
        _ nodes: [FileNodeRecord],
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore? = nil
    ) -> [FileNodeRecord] {
        sorted(
            nodes,
            sortOrder: sortOrder,
            fileTreeStore: fileTreeStore,
            cancellationCheck: {}
        )
    }

    nonisolated static func sorted(
        _ nodes: consuming [FileNodeRecord],
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore? = nil,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> [FileNodeRecord] {
        try cancellationCheck()
        guard !sortOrder.isEmpty else { return nodes }

        let sortedOffsets = try sortedOffsets(
            nodes,
            sortOrder: sortOrder,
            fileTreeStore: fileTreeStore,
            cancellationCheck: cancellationCheck
        )
        try cancellationCheck()
        try permuteBySwapping(&nodes, sourceOffsets: sortedOffsets, cancellationCheck: cancellationCheck)
        try cancellationCheck()
        return nodes
    }

    private nonisolated static func permuteBySwapping(
        _ nodes: inout [FileNodeRecord],
        sourceOffsets: consuming [Int],
        cancellationCheck: () throws -> Void
    ) rethrows {
        try nodes.withUnsafeMutableBufferPointer { buffer in
            var step = 0
            for start in sourceOffsets.indices where sourceOffsets[start] >= 0 {
                var current = start
                while true {
                    if step.isMultiple(of: 256) {
                        try cancellationCheck()
                    }
                    step += 1
                    let source = sourceOffsets[current]
                    sourceOffsets[current] = -1
                    if source == start { break }
                    buffer.swapAt(current, source)
                    current = source
                }
            }
        }
    }

    private nonisolated static func sortedOffsets(
        _ nodes: [FileNodeRecord],
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore?,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> [Int] {
        let preparesItemKind = sortOrder.contains { $0.field == .itemKind }
        let preparesDescendantFileCount = sortOrder.contains { $0.field == .descendantFileCount }
        var indices: [Int] = []
        indices.reserveCapacity(nodes.count)
        var keys = PreparedSortKeys()
        if preparesItemKind {
            keys.itemKinds.reserveCapacity(nodes.count)
        }
        if preparesDescendantFileCount {
            keys.descendantFileCounts.reserveCapacity(nodes.count)
        }

        for (offset, node) in nodes.enumerated() {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            indices.append(offset)
            if preparesItemKind {
                keys.itemKinds.append(node.itemKind)
            }
            if preparesDescendantFileCount {
                keys.descendantFileCounts.append(
                    FileBrowserPackageContents.areHidden(for: node, fileTreeStore: fileTreeStore)
                        ? 0
                        : node.descendantFileCount
                )
            }
        }
        try cancellationCheck()

        return try CancellableSort.sorted(
            &indices,
            cancellationCheck: cancellationCheck
        ) { lhs, rhs in
            keys.isOrderedBefore(lhs, rhs, in: nodes, using: sortOrder)
        }
    }

    private struct PreparedSortKeys {
        var itemKinds: [String] = []
        var descendantFileCounts: [Int] = []

        nonisolated func compare(
            _ lhs: Int,
            _ rhs: Int,
            in nodes: [FileNodeRecord],
            using comparator: FileNodeTableComparator
        ) -> ComparisonResult {
            let result: ComparisonResult = switch comparator.field {
            case .name:
                nodes[lhs].displayName.localizedStandardCompare(nodes[rhs].displayName)
            case .allocatedSize:
                FileNodeSortComparison.compare(nodes[lhs].allocatedSize, nodes[rhs].allocatedSize)
            case .itemKind:
                itemKinds[lhs].localizedStandardCompare(itemKinds[rhs])
            case .descendantFileCount:
                FileNodeSortComparison.compare(descendantFileCounts[lhs], descendantFileCounts[rhs])
            case .lastModified:
                FileNodeSortComparison.compareOptional(nodes[lhs].lastModified, nodes[rhs].lastModified)
            }

            return FileNodeSortComparison.applying(comparator.order, to: result)
        }

        nonisolated func isOrderedBefore(
            _ lhs: Int,
            _ rhs: Int,
            in nodes: [FileNodeRecord],
            using sortOrder: [FileNodeTableComparator]
        ) -> Bool {
            for comparator in sortOrder {
                switch compare(lhs, rhs, in: nodes, using: comparator) {
                case .orderedAscending:
                    return true
                case .orderedDescending:
                    return false
                case .orderedSame:
                    continue
                @unknown default:
                    continue
                }
            }
            return FileNodeSortComparison.fallback(
                lhsName: nodes[lhs].displayName,
                lhsID: nodes[lhs].id,
                rhsName: nodes[rhs].displayName,
                rhsID: nodes[rhs].id
            ) == .orderedAscending
        }
    }
}
