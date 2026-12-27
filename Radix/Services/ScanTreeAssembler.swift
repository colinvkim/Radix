import Foundation

/// Collects the items of a scan in the order they are found and turns them into a
/// tree. An item's key is its position in that order, so parents come before their
/// children.
nonisolated struct ScanTreeAssembler {
    private struct SortEntry {
        let allocatedSize: Int64
        let name: String
        let index: FileTreeNodeIndex
    }

    /// Tells that only the localized comparison can order two names.
    private struct UncertainOrder: Error {}

    /// So few items are sorted soon enough without examining the locale first.
    private static let minimumCountForTextOrder = 2_048
    private static let noParent = UInt32.max
    private static let placeholder = FileNodeRecord(
        id: "", url: nil, name: "", isDirectory: false, isSymbolicLink: false,
        allocatedSize: 0, logicalSize: 0, descendantFileCount: 0, lastModified: nil,
        isPackage: false, isAccessible: false, isSelfAccessible: false,
        isSynthetic: false, isAutoSummarized: false
    )

    private var nodes: [FileNodeRecord] = []
    private var parents: [UInt32] = []
    /// Whether the item is a directory whose children were read.
    private var isExpanded: [Bool] = []
    private var recordedCount = 0

    var count: Int { nodes.count }

    /// Whether every item has its record, which `makeStore` requires.
    var isComplete: Bool { !nodes.isEmpty && recordedCount == nodes.count }

    /// Adds an item whose record follows later. `parentKey` is negative for the root.
    mutating func addItem(parentKey: Int) -> Int {
        nodes.append(Self.placeholder)
        return addKey(parentKey: parentKey)
    }

    /// Adds an item without children of its own.
    mutating func addLeaf(_ node: FileNodeRecord, parentKey: Int) {
        nodes.append(node)
        recordedCount += 1
        _ = addKey(parentKey: parentKey)
    }

    private mutating func addKey(parentKey: Int) -> Int {
        parents.append(parentKey < 0 ? Self.noParent : UInt32(parentKey))
        isExpanded.append(false)
        return nodes.count - 1
    }

    mutating func recordLeaf(_ node: FileNodeRecord, forKey key: Int) {
        nodes[key] = node
        recordedCount += 1
    }

    /// Records a directory by itself. Its sizes, file count and accessibility below it
    /// come from its children.
    mutating func recordExpandedDirectory(_ node: FileNodeRecord, forKey key: Int) {
        nodes[key] = node
        isExpanded[key] = true
        recordedCount += 1
    }

    func expandedDirectoryIdentities() -> Set<FileIdentity> {
        Set(nodes.indices.lazy.filter { isExpanded[$0] }.compactMap { nodes[$0].fileIdentity })
    }

    /// Leaves the assembler empty. `didFinishStep` receives how much of the work is done,
    /// below 1.
    mutating func makeStore(
        duplicateAllocatedSizeByOwner: [String: Int64],
        summarizedAllocations: [String: SharedAllocationDeduplicator.Summary],
        cancellation: ParallelCancellation,
        didFinishStep: (Double) -> Void
    ) throws -> FileTreeStore {
        precondition(isComplete, "Items of a scan are missing their records.")
        // The tree keeps these arrays, so leave their unused capacity behind.
        var nodes: [FileNodeRecord] = []
        nodes.reserveCapacity(self.nodes.count)
        nodes += self.nodes
        var parents: [UInt32] = []
        parents.reserveCapacity(self.parents.count)
        parents += self.parents
        let isExpanded = isExpanded
        self = ScanTreeAssembler()

        let nodeIDTable = try FileTreeNodeIDTable(nodes: nodes, cancellation: cancellation)
        for (offset, correction) in duplicateAllocatedSizeByOwner.enumerated() {
            if offset.isMultiple(of: 1_024) { try cancellation.check() }
            guard let index = nodeIDTable.index(of: correction.key, in: nodes),
                  !isExpanded[Int(index.rawValue)] else { continue }
            let key = Int(index.rawValue)
            nodes[key] = SharedAllocationDeduplicator.deduplicatedNode(
                nodes[key],
                duplicateAllocatedSize: correction.value,
                minimumAllocatedSize: summarizedAllocations[correction.key]?.minimumAllocatedSize ?? 0
            )
        }

        let (childSpans, unsortedChildren) = Self.children(ofParents: parents)
        try cancellation.check()
        let aggregateStats = try Self.addTotals(
            to: &nodes, parents: parents, childSpans: childSpans, isExpanded: isExpanded, cancellation: cancellation
        )
        didFinishStep(0.5)
        let childIndices = try Self.sortedChildren(
            unsortedChildren, spans: childSpans, nodes: nodes, cancellation: cancellation
        )
        didFinishStep(0.75)
        return try FileTreeStore(
            verifiedRootIndex: FileTreeNodeIndex(rawValue: 0),
            nodes: nodes,
            nodeIDIndex: nodeIDTable,
            parentRawIndices: parents,
            childSpans: childSpans,
            childIndices: childIndices,
            aggregateStats: aggregateStats,
            cancellationCheck: cancellation.check
        )
    }

    /// Groups the items by parent, each group in key order.
    private static func children(
        ofParents parents: [UInt32]
    ) -> (spans: [FileTreeChildSpan], indices: [FileTreeNodeIndex]) {
        var spans = Array(repeating: FileTreeChildSpan(), count: parents.count)
        for parent in parents where parent != noParent { spans[Int(parent)].count += 1 }
        var start: UInt32 = 0
        for key in spans.indices {
            spans[key].start = start
            start += spans[key].count
            spans[key].count = 0
        }
        var indices = Array(repeating: FileTreeNodeIndex(rawValue: 0), count: Int(start))
        for (key, parent) in parents.enumerated() where parent != noParent {
            let parent = Int(parent)
            indices[Int(spans[parent].start + spans[parent].count)] = FileTreeNodeIndex(rawValue: UInt32(key))
            spans[parent].count += 1
        }
        return (spans, indices)
    }

    private static func addTotals(
        to nodes: inout [FileNodeRecord],
        parents: [UInt32],
        childSpans: [FileTreeChildSpan],
        isExpanded: [Bool],
        cancellation: ParallelCancellation
    ) throws -> ScanAggregateStats {
        var totals = Array(repeating: FileNodeChildTotals(), count: nodes.count)
        var stats = ScanAggregateStats.Accumulator()
        try nodes.withUnsafeMutableBufferPointer { nodes in
            // Children have higher keys, so they are complete before their parent.
            for key in nodes.indices.reversed() {
                if key.isMultiple(of: 1_024) { try cancellation.check() }
                if isExpanded[key] {
                    nodes[key] = nodes[key].replacingTotals(
                        allocatedSize: totals[key].allocatedSize,
                        logicalSize: totals[key].logicalSize,
                        descendantFileCount: totals[key].descendantFileCount,
                        childrenAreAccessible: totals[key].childrenAreAccessible
                    )
                }
                let node = UnsafePointer(nodes.baseAddress! + key)
                stats.include(node, hasMaterializedChildren: childSpans[key].count > 0)
                guard parents[key] != noParent else { continue }
                totals[Int(parents[key])].add(node)
            }
        }
        return stats.stats(root: nodes[0])
    }

    /// Sorts like `FileTreeStore.areInDisplayOrder`. Items that tie stay in key order.
    private static func sortedChildren(
        _ children: [FileTreeNodeIndex],
        spans: [FileTreeChildSpan],
        nodes: [FileNodeRecord],
        cancellation: ParallelCancellation
    ) throws -> [FileTreeNodeIndex] {
        // Its answers when it is certain are those of the slower localized comparison.
        let textOrder = nodes.count < minimumCountForTextOrder ? nil : ApproximateTextOrder.current
        var children = children
        try children.withUnsafeMutableBufferPointer { childBuffer in
            nonisolated(unsafe) let children = childBuffer
            try nodes.withUnsafeBufferPointer { nodeBuffer in
                nonisolated(unsafe) let nodes = nodeBuffer

                // Each directory has a part of `children` for itself.
                @Sendable func sortChildren(of key: Int, byName precedes: (String, String) throws -> Bool) throws {
                    let start = Int(spans[key].start)
                    let range = start..<start + Int(spans[key].count)
                    var entries = range.map { position in
                        let node = nodes.baseAddress! + Int(children[position].rawValue)
                        return SortEntry(
                            allocatedSize: node.pointee.allocatedSize,
                            name: node.pointee.name,
                            index: children[position]
                        )
                    }
                    try CancellableSort.sort(&entries, cancellationCheck: cancellation.check) { lhs, rhs in
                        guard lhs.allocatedSize == rhs.allocatedSize else { return lhs.allocatedSize > rhs.allocatedSize }
                        return try precedes(lhs.name, rhs.name)
                    }
                    for (position, entry) in zip(range, entries) { children[position] = entry.index }
                }

                var remainingKeys = spans.indices.filter { spans[$0].count > 1 }
                if let textOrder {
                    remainingKeys = try ParallelWork.mapRanges(
                        of: spans.count, size: 4_096, cancellation: cancellation
                    ) { keys in
                        try keys.filter { key in
                            guard spans[key].count > 1 else { return false }
                            do {
                                try sortChildren(of: key) { lhs, rhs in
                                    let (order, isCertain) = textOrder.compare(lhs, rhs)
                                    guard isCertain else { throw UncertainOrder() }
                                    return order < 0
                                }
                                return false
                            } catch is UncertainOrder {
                                return true
                            }
                        }
                    }.flatMap(\.self)
                }
                // The localized comparison takes a process-wide lock, so threads would only
                // wait for each other.
                for key in remainingKeys {
                    try sortChildren(of: key) { lhs, rhs in
                        if let (order, isCertain) = textOrder?.compare(lhs, rhs), isCertain { return order < 0 }
                        return lhs.localizedStandardCompare(rhs) == .orderedAscending
                    }
                }
            }
        }
        return children
    }
}
