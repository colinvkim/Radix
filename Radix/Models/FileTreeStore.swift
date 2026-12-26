import Foundation
import os

nonisolated struct FileTreeNodeIndex: RawRepresentable, Hashable, Sendable {
    let rawValue: UInt32
}

nonisolated struct PreparedFileTreeNodeSet: Sendable {
    fileprivate let indices: Set<FileTreeNodeIndex>
}

/// The last two large sets of nodes that were prepared. Views ask for the selected nodes and
/// for the ones in the Discard Pile repeatedly.
nonisolated private final class PreparedFileTreeNodeSetCache: Sendable {
    private let recent = OSAllocatedUnfairLock<[(nodeIDs: Set<String>, prepared: PreparedFileTreeNodeSet)]>(
        initialState: []
    )

    func preparedNodeSet(
        for nodeIDs: Set<String>, prepare: () -> PreparedFileTreeNodeSet
    ) -> PreparedFileTreeNodeSet {
        if let match = recent.withLock({ $0 }).first(where: { $0.nodeIDs == nodeIDs }) { return match.prepared }
        let prepared = prepare()
        recent.withLock { $0 = [(nodeIDs, prepared)] + $0.prefix(1) }
        return prepared
    }
}

/// Nodes along with their places in a tree, which saves looking them up by ID again.
nonisolated struct FileTreeNodeSelection: Sendable {
    let nodes: [FileNodeRecord]
    /// Whether the largest nodes come first.
    let isInDisplayOrder: Bool
    fileprivate let indices: [FileTreeNodeIndex]
    fileprivate let treeContentID: UUID?

    fileprivate init(
        nodes: [FileNodeRecord], isInDisplayOrder: Bool, indices: [FileTreeNodeIndex], treeContentID: UUID
    ) {
        self.nodes = nodes
        self.isInDisplayOrder = isInDisplayOrder
        self.indices = indices
        self.treeContentID = treeContentID
    }

    /// Nodes that any tree has to look up.
    init(nodes: [FileNodeRecord]) {
        self.nodes = nodes
        isInDisplayOrder = false
        indices = []
        treeContentID = nil
    }
}

/// The current state of one folder of an existing tree, for `FileTreeStore.applying`.
nonisolated enum FileTreeFolderUpdate: Sendable {
    enum Child: Sendable {
        /// A folder of the existing tree, along with everything below it.
        case existing(FileTreeNodeIndex)
        case node(FileNodeRecord)
        case subtree(FileTreeStore)
    }

    /// The folder's record and its children, in any order.
    case listing(FileNodeRecord, children: [Child])
    case subtree(FileTreeStore)
}

nonisolated struct FileTreeChildSpan: Sendable {
    var start: UInt32 = 0
    var count: UInt32 = 0
}

nonisolated private struct FileTreeTopologyArena: Sendable {
    private static let noParent = UInt32.max

    let rootIndex: FileTreeNodeIndex
    let nodeIDIndex: FileTreeNodeIDTable
    let parentRawIndices: [UInt32]
    let childSpans: [FileTreeChildSpan]
    let childIndices: [FileTreeNodeIndex]
    let orderedNodeIndices: [FileTreeNodeIndex]

    init(
        rootID: String,
        nodesByID: [String: FileNodeRecord],
        childIDsByID: [String: [String]],
        orderedNodeIDs: [String]
    ) {
        precondition(orderedNodeIDs.count <= Int(UInt32.max), "FileTreeStore exceeds its node-index capacity.")
        var indexByNodeID: [String: FileTreeNodeIndex] = [:]
        indexByNodeID.reserveCapacity(orderedNodeIDs.count)
        for (offset, nodeID) in orderedNodeIDs.enumerated() {
            precondition(nodesByID[nodeID] != nil, "FileTreeStore order references a missing node.")
            indexByNodeID[nodeID] = FileTreeNodeIndex(rawValue: UInt32(offset))
        }
        guard let rootIndex = indexByNodeID[rootID] else {
            preconditionFailure("FileTreeStore root is missing from its node order.")
        }

        var parentRawIndices = Array(repeating: Self.noParent, count: orderedNodeIDs.count)
        var childSpans = Array(repeating: FileTreeChildSpan(), count: orderedNodeIDs.count)
        var childIndices: [FileTreeNodeIndex] = []
        childIndices.reserveCapacity(max(orderedNodeIDs.count - 1, 0))
        for parentID in orderedNodeIDs {
            guard let parentIndex = indexByNodeID[parentID],
                  let childIDs = childIDsByID[parentID],
                  !childIDs.isEmpty else {
                continue
            }
            let start = childIndices.count
            for childID in childIDs {
                guard let childIndex = indexByNodeID[childID] else { continue }
                childIndices.append(childIndex)
                parentRawIndices[Int(childIndex.rawValue)] = parentIndex.rawValue
            }
            childSpans[Int(parentIndex.rawValue)] = FileTreeChildSpan(
                start: UInt32(start),
                count: UInt32(childIndices.count - start)
            )
        }

        self.rootIndex = rootIndex
        self.nodeIDIndex = Self.nodeIDIndex(of: orderedNodeIDs.compactMap { nodesByID[$0] })
        self.parentRawIndices = parentRawIndices
        self.childSpans = childSpans
        self.childIndices = childIndices
        self.orderedNodeIndices = orderedNodeIDs.indices.map { FileTreeNodeIndex(rawValue: UInt32($0)) }
    }

    init(
        verifiedRootIndex rootIndex: FileTreeNodeIndex,
        nodes: [FileNodeRecord],
        childIndicesByIndex: [[FileTreeNodeIndex]],
        parentIndices: [FileTreeNodeIndex?],
        orderedNodeIndices: [FileTreeNodeIndex]
    ) {
        precondition(nodes.count <= Int(UInt32.max), "FileTreeStore exceeds its node-index capacity.")
        precondition(childIndicesByIndex.count == nodes.count, "Verified child topology count does not match nodes.")
        precondition(parentIndices.count == nodes.count, "Verified parent topology count does not match nodes.")
        precondition(Int(rootIndex.rawValue) < nodes.count, "Verified root index is out of range.")

        var parentRawIndices = Array(repeating: Self.noParent, count: nodes.count)
        for (offset, parentIndex) in parentIndices.enumerated() {
            guard let parentIndex else { continue }
            precondition(Int(parentIndex.rawValue) < nodes.count, "Verified parent index is out of range.")
            parentRawIndices[offset] = parentIndex.rawValue
        }

        var childSpans = Array(repeating: FileTreeChildSpan(), count: nodes.count)
        var childIndices: [FileTreeNodeIndex] = []
        childIndices.reserveCapacity(max(nodes.count - 1, 0))
        for (offset, children) in childIndicesByIndex.enumerated() {
            let start = childIndices.count
            for childIndex in children {
                precondition(Int(childIndex.rawValue) < nodes.count, "Verified child index is out of range.")
                childIndices.append(childIndex)
            }
            childSpans[offset] = FileTreeChildSpan(
                start: UInt32(start),
                count: UInt32(childIndices.count - start)
            )
        }
        for index in orderedNodeIndices {
            precondition(Int(index.rawValue) < nodes.count, "Verified node order index is out of range.")
        }

        self.rootIndex = rootIndex
        self.nodeIDIndex = Self.nodeIDIndex(of: nodes)
        self.parentRawIndices = parentRawIndices
        self.childSpans = childSpans
        self.childIndices = childIndices
        self.orderedNodeIndices = orderedNodeIndices
    }

    init(
        verifiedRootIndex rootIndex: FileTreeNodeIndex,
        nodes: [FileNodeRecord],
        nodeIDIndex verifiedNodeIDIndex: FileTreeNodeIDTable? = nil,
        parentRawIndices: [UInt32],
        childSpans: [FileTreeChildSpan],
        childIndices: [FileTreeNodeIndex],
        orderedNodeIndices: [FileTreeNodeIndex]
    ) {
        precondition(nodes.count <= Int(UInt32.max), "FileTreeStore exceeds its node-index capacity.")
        precondition(parentRawIndices.count == nodes.count, "Verified parent topology count does not match nodes.")
        precondition(childSpans.count == nodes.count, "Verified child topology count does not match nodes.")
        precondition(Int(rootIndex.rawValue) < nodes.count, "Verified root index is out of range.")
        precondition(orderedNodeIndices.count == nodes.count, "Verified node order count does not match nodes.")
        precondition(childIndices.count == max(nodes.count - 1, 0), "Verified child index count does not match nodes.")

        precondition(
            verifiedNodeIDIndex.map { $0.count == nodes.count } ?? true,
            "Verified node index count does not match nodes."
        )

        self.rootIndex = rootIndex
        self.nodeIDIndex = verifiedNodeIDIndex ?? Self.nodeIDIndex(of: nodes)
        self.parentRawIndices = parentRawIndices
        self.childSpans = childSpans
        self.childIndices = childIndices
        self.orderedNodeIndices = orderedNodeIndices
    }

    private init(
        rootIndex: FileTreeNodeIndex,
        nodeIDIndex: FileTreeNodeIDTable,
        parentRawIndices: [UInt32],
        childSpans: [FileTreeChildSpan],
        childIndices: [FileTreeNodeIndex],
        orderedNodeIndices: [FileTreeNodeIndex]
    ) {
        self.rootIndex = rootIndex
        self.nodeIDIndex = nodeIDIndex
        self.parentRawIndices = parentRawIndices
        self.childSpans = childSpans
        self.childIndices = childIndices
        self.orderedNodeIndices = orderedNodeIndices
    }

    private static func nodeIDIndex(of nodes: [FileNodeRecord]) -> FileTreeNodeIDTable {
        do {
            return try FileTreeNodeIDTable(nodes: nodes)
        } catch {
            preconditionFailure("Verified FileTreeStore contains duplicate node IDs.")
        }
    }

    func parentIndex(of index: FileTreeNodeIndex) -> FileTreeNodeIndex? {
        guard Int(index.rawValue) < parentRawIndices.count else { return nil }
        let rawValue = parentRawIndices[Int(index.rawValue)]
        return rawValue == Self.noParent ? nil : FileTreeNodeIndex(rawValue: rawValue)
    }

    func children(of index: FileTreeNodeIndex) -> ArraySlice<FileTreeNodeIndex> {
        guard Int(index.rawValue) < childSpans.count else { return [] }
        let span = childSpans[Int(index.rawValue)]
        let start = Int(span.start)
        return childIndices[start..<(start + Int(span.count))]
    }

    func replacingChildIndices(
        _ updatedChildIndices: [FileTreeNodeIndex],
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeTopologyArena {
        precondition(updatedChildIndices.count == childIndices.count)
        let updatedOrder = try Self.preorderNodeIndices(
            rootIndex: rootIndex,
            childSpans: childSpans,
            childIndices: updatedChildIndices,
            capacity: orderedNodeIndices.count,
            cancellationCheck: cancellationCheck
        )
        precondition(updatedOrder.count == orderedNodeIndices.count)
        return FileTreeTopologyArena(
            rootIndex: rootIndex,
            nodeIDIndex: nodeIDIndex,
            parentRawIndices: parentRawIndices,
            childSpans: childSpans,
            childIndices: updatedChildIndices,
            orderedNodeIndices: updatedOrder
        )
    }

    static func preorderNodeIndices(
        rootIndex: FileTreeNodeIndex,
        childSpans: [FileTreeChildSpan],
        childIndices: [FileTreeNodeIndex],
        capacity: Int,
        cancellationCheck: () throws -> Void
    ) rethrows -> [FileTreeNodeIndex] {
        var result: [FileTreeNodeIndex] = []
        result.reserveCapacity(capacity)
        var stack = [rootIndex]
        while let nodeIndex = stack.popLast() {
            if result.count.isMultiple(of: 256) {
                try cancellationCheck()
            }
            result.append(nodeIndex)
            let span = childSpans[Int(nodeIndex.rawValue)]
            let start = Int(span.start)
            let end = start + Int(span.count)
            stack.append(contentsOf: childIndices[start..<end].reversed())
        }
        return result
    }

    static func preorderNodeIndices(
        rootIndex: FileTreeNodeIndex,
        childSpans: [FileTreeChildSpan],
        childIndices: [FileTreeNodeIndex],
        includedByOffset: [Bool],
        capacity: Int,
        cancellationCheck: () throws -> Void
    ) rethrows -> [FileTreeNodeIndex] {
        precondition(includedByOffset.count == childSpans.count)
        guard includedByOffset[Int(rootIndex.rawValue)] else { return [] }

        var result: [FileTreeNodeIndex] = []
        result.reserveCapacity(capacity)
        var stack = [rootIndex]
        while let nodeIndex = stack.popLast() {
            try cancellationCheck()
            result.append(nodeIndex)

            let span = childSpans[Int(nodeIndex.rawValue)]
            let start = Int(span.start)
            let end = start + Int(span.count)
            for (offset, childIndex) in childIndices[start..<end].reversed().enumerated() {
                if offset.isMultiple(of: 256) {
                    try cancellationCheck()
                }
                if includedByOffset[Int(childIndex.rawValue)] {
                    stack.append(childIndex)
                }
            }
        }
        return result
    }
}

nonisolated struct FileTreeStore: Sendable {
    struct NodeMembership: Sendable {
        private var words: [UInt64]

        init(nodeCapacity: Int) {
            words = Array(repeating: 0, count: (nodeCapacity + 63) / 64)
        }

        mutating func grow(toNodeCapacity nodeCapacity: Int) {
            while words.count * 64 < nodeCapacity { words.append(0) }
        }

        @discardableResult
        mutating func insert(_ index: FileTreeNodeIndex) -> Bool {
            let offset = Int(index.rawValue)
            let wordIndex = offset >> 6
            let mask = UInt64(1) << UInt64(offset & 63)
            let inserted = words[wordIndex] & mask == 0
            words[wordIndex] |= mask
            return inserted
        }

        func contains(_ index: FileTreeNodeIndex) -> Bool {
            let offset = Int(index.rawValue)
            guard offset >= 0, offset >> 6 < words.count else { return false }
            return words[offset >> 6] & (UInt64(1) << UInt64(offset & 63)) != 0
        }
    }

    private struct LogicalScope: Sendable {
        let rootIndex: FileTreeNodeIndex
        let membership: NodeMembership
        let orderedNodeIndices: [FileTreeNodeIndex]
        let replacementRecords: [FileTreeNodeIndex: FileNodeRecord]
        let reorderedChildren: [FileTreeNodeIndex: [FileTreeNodeIndex]]
    }

    let contentID: UUID
    /// Shared by logical scopes that retain the same full node and topology buffers.
    let backingStorageID: UUID
    let rootID: String
    private let nodeRecords: [FileNodeRecord]
    private let topologyArena: FileTreeTopologyArena
    let aggregateStats: ScanAggregateStats
    /// Changes since the arrays above were made. A logical scope is a part of the changed tree.
    let overlay: FileTreeOverlay.Storage?
    private let logicalScope: LogicalScope?
    /// Covers the arrays above without the changes.
    let sharedAllocationIndex: SharedAllocationIndex
    private let preparedNodeSetCache = PreparedFileTreeNodeSetCache()
    var summarizedAllocations: [String: SharedAllocationDeduplicator.Summary] = [:]

    private nonisolated var activeRootIndex: FileTreeNodeIndex {
        logicalScope?.rootIndex ?? topologyArena.rootIndex
    }

    private nonisolated var activeOrderedNodeIndices: [FileTreeNodeIndex] {
        logicalScope?.orderedNodeIndices ?? overlay?.orderedNodeIndices ?? topologyArena.orderedNodeIndices
    }

    /// The tree whose arrays this one shares, and what is different here.
    nonisolated var sharedTree: (tree: FileTreeStore, overlay: FileTreeOverlay.Storage)? {
        logicalScope == nil ? overlay.map { ($0.value.base, $0) } : nil
    }

    nonisolated func childIndices(of index: FileTreeNodeIndex) -> ArraySlice<FileTreeNodeIndex> {
        if let logicalScope {
            guard logicalScope.membership.contains(index) else { return [] }
            if let children = logicalScope.reorderedChildren[index] {
                return children[...]
            }
        }
        return storedChildren(of: index)
    }

    nonisolated func parentIndex(
        of index: FileTreeNodeIndex
    ) -> FileTreeNodeIndex? {
        guard let logicalScope else {
            guard isStored(index), index != topologyArena.rootIndex else { return nil }
            return storedParentIndex(of: index)
        }
        guard logicalScope.membership.contains(index),
              index != logicalScope.rootIndex,
              let parentIndex = storedParentIndex(of: index),
              logicalScope.membership.contains(parentIndex) else {
            return nil
        }
        return parentIndex
    }

    // MARK: - Arrays and overlay without the logical scope

    private nonisolated func isStored(_ index: FileTreeNodeIndex) -> Bool {
        guard let overlay else { return Int(index.rawValue) < nodeRecords.count }
        return Int(index.rawValue) < overlay.value.nodeIndexUpperBound && !overlay.value.isRemoved(index)
    }

    /// The index must be a stored one.
    private nonisolated func storedRecord(at index: FileTreeNodeIndex) -> FileNodeRecord {
        overlay?.value.changedRecord(at: index) ?? nodeRecords[Int(index.rawValue)]
    }

    private nonisolated func storedChildren(of index: FileTreeNodeIndex) -> ArraySlice<FileTreeNodeIndex> {
        overlay?.value.children(of: index) ?? topologyArena.children(of: index)
    }

    private nonisolated func storedParentIndex(of index: FileTreeNodeIndex) -> FileTreeNodeIndex? {
        guard let overlay else { return topologyArena.parentIndex(of: index) }
        return overlay.value.parentIndex(of: index)
    }

    // MARK: -

    nonisolated var nodesByID: [String: FileNodeRecord] {
        var result: [String: FileNodeRecord] = [:]
        result.reserveCapacity(nodeCount)
        for index in activeOrderedNodeIndices {
            guard let node = node(at: index) else { continue }
            precondition(
                result.updateValue(node, forKey: node.id) == nil,
                "FileTreeStore contains duplicate node IDs"
            )
        }
        return result
    }

    nonisolated var childIDsByID: [String: [String]] {
        var result: [String: [String]] = [:]
        for parentIndex in activeOrderedNodeIndices {
            let children = childIndices(of: parentIndex)
            guard !children.isEmpty,
                  let parent = self.node(at: parentIndex) else {
                continue
            }
            result[parent.id] = children.compactMap { node(at: $0)?.id }
        }
        return result
    }

    private struct SanitizedTopology {
        let nodesByID: [String: FileNodeRecord]
        let childIDsByID: [String: [String]]
        let orderedNodeIDs: [String]
        let materializedDirectoryIDs: Set<String>
        let didDropReferences: Bool
    }

    nonisolated var root: FileNodeRecord {
        guard let root = node(at: activeRootIndex) else {
            preconditionFailure("FileTreeStore root is missing from its node records.")
        }
        return root
    }

    nonisolated var nodeCount: Int {
        logicalScope?.orderedNodeIndices.count ?? overlay?.value.nodeCount ?? nodeRecords.count
    }

    nonisolated var backingNodeCapacity: Int {
        nodeIndexUpperBound
    }

    nonisolated init(root: FileNodeRecord) {
        self.init(
            rootID: root.id,
            nodesByID: [root.id: root],
            childIDsByID: [:]
        )
    }

    nonisolated init(root: FileNodeRecord, childrenByID inputChildrenByID: [String: [FileNodeRecord]]) {
        var nodesByID = [root.id: root]
        var childIDsByID: [String: [String]] = [:]
        var seenNodeIDs: Set<String> = [root.id]
        var stack = [root]

        while let parent = stack.popLast() {
            guard let inputChildren = inputChildrenByID[parent.id] else { continue }
            let uniqueChildren = Self.uniqueChildren(
                inputChildren,
                seenNodeIDs: &seenNodeIDs
            )
            let children = Self.sortedChildren(uniqueChildren)
            childIDsByID[parent.id] = children.map(\.id)
            guard !children.isEmpty else { continue }

            for child in children {
                nodesByID[child.id] = child
                stack.append(child)
            }
        }

        self.init(
            rootID: root.id,
            nodesByID: nodesByID,
            childIDsByID: childIDsByID
        )
    }

    nonisolated init(
        rootID: String,
        nodesByID: [String: FileNodeRecord],
        childIDsByID: [String: [String]],
        aggregateStats: ScanAggregateStats? = nil
    ) {
        let topology = Self.sanitizedTopology(
            rootID: rootID,
            nodesByID: nodesByID,
            childIDsByID: childIDsByID
        )
        self.contentID = UUID()
        self.backingStorageID = contentID
        self.rootID = rootID
        let storedNodes = topology.didDropReferences || aggregateStats == nil
            ? Self.repairMaterializedDirectoryTotals(
                nodesByID: topology.nodesByID,
                childIDsByID: topology.childIDsByID,
                orderedNodeIDs: topology.orderedNodeIDs,
                materializedDirectoryIDs: topology.materializedDirectoryIDs
            )
            : topology.nodesByID
        self.nodeRecords = topology.orderedNodeIDs.compactMap { storedNodes[$0] }
        let topologyArena = FileTreeTopologyArena(
            rootID: rootID,
            nodesByID: storedNodes,
            childIDsByID: topology.childIDsByID,
            orderedNodeIDs: topology.orderedNodeIDs
        )
        self.topologyArena = topologyArena
        if let aggregateStats, !topology.didDropReferences {
            self.aggregateStats = aggregateStats
        } else {
            self.aggregateStats = Self.computedAggregateStats(
                nodeRecords: nodeRecords,
                topologyArena: topologyArena
            )
        }
        self.overlay = nil
        self.logicalScope = nil
        self.sharedAllocationIndex = SharedAllocationIndex()
    }

    private nonisolated static func computedAggregateStats(
        nodeRecords: [FileNodeRecord],
        topologyArena: FileTreeTopologyArena
    ) -> ScanAggregateStats {
        var accumulator = ScanAggregateStats.Accumulator()

        for nodeIndex in topologyArena.orderedNodeIndices {
            let offset = Int(nodeIndex.rawValue)
            guard offset < nodeRecords.count else { continue }
            accumulator.include(
                nodeRecords[offset],
                hasMaterializedChildren: topologyArena.childSpans[offset].count > 0
            )
        }

        return accumulator.stats(
            root: nodeRecords[Int(topologyArena.rootIndex.rawValue)]
        )
    }

    /// Fast construction for scanner output already represented by compact node indices.
    /// Node indices are stable array offsets and child lists must already be display-sorted.
    nonisolated init(
        verifiedRootIndex rootIndex: FileTreeNodeIndex,
        nodes: [FileNodeRecord],
        childIndicesByIndex: [[FileTreeNodeIndex]],
        parentIndices: [FileTreeNodeIndex?],
        orderedNodeIndices: [FileTreeNodeIndex],
        aggregateStats: ScanAggregateStats
    ) {
        let topologyArena = FileTreeTopologyArena(
            verifiedRootIndex: rootIndex,
            nodes: nodes,
            childIndicesByIndex: childIndicesByIndex,
            parentIndices: parentIndices,
            orderedNodeIndices: orderedNodeIndices
        )
        let rootOffset = Int(rootIndex.rawValue)
        precondition(nodes.indices.contains(rootOffset), "Verified FileTreeStore root is missing.")
        self.init(
            rootID: nodes[rootOffset].id,
            nodeRecords: nodes,
            topologyArena: topologyArena,
            aggregateStats: aggregateStats
        )
    }

    /// Fast construction for scanner output already assembled into the store's
    /// compact topology representation.
    nonisolated init(
        verifiedRootIndex rootIndex: FileTreeNodeIndex,
        nodes: [FileNodeRecord],
        nodeIDIndex: FileTreeNodeIDTable,
        parentRawIndices: [UInt32],
        childSpans: [FileTreeChildSpan],
        childIndices: [FileTreeNodeIndex],
        aggregateStats: ScanAggregateStats,
        cancellationCheck: () throws -> Void
    ) rethrows {
        let orderedNodeIndices = try FileTreeTopologyArena.preorderNodeIndices(
            rootIndex: rootIndex,
            childSpans: childSpans,
            childIndices: childIndices,
            capacity: nodes.count,
            cancellationCheck: cancellationCheck
        )
        self.init(
            verifiedRootIndex: rootIndex,
            nodes: nodes,
            nodeIDIndex: nodeIDIndex,
            parentRawIndices: parentRawIndices,
            childSpans: childSpans,
            childIndices: childIndices,
            orderedNodeIndices: orderedNodeIndices,
            aggregateStats: aggregateStats
        )
    }

    /// Fast construction for scanner output with a precomputed traversal order.
    nonisolated init(
        verifiedRootIndex rootIndex: FileTreeNodeIndex,
        nodes: [FileNodeRecord],
        nodeIDIndex: FileTreeNodeIDTable? = nil,
        parentRawIndices: [UInt32],
        childSpans: [FileTreeChildSpan],
        childIndices: [FileTreeNodeIndex],
        orderedNodeIndices: [FileTreeNodeIndex],
        aggregateStats: ScanAggregateStats
    ) {
        let topologyArena = FileTreeTopologyArena(
            verifiedRootIndex: rootIndex,
            nodes: nodes,
            nodeIDIndex: nodeIDIndex,
            parentRawIndices: parentRawIndices,
            childSpans: childSpans,
            childIndices: childIndices,
            orderedNodeIndices: orderedNodeIndices
        )
        let rootOffset = Int(rootIndex.rawValue)
        precondition(nodes.indices.contains(rootOffset), "Verified FileTreeStore root is missing.")
        self.init(
            rootID: nodes[rootOffset].id,
            nodeRecords: nodes,
            topologyArena: topologyArena,
            aggregateStats: aggregateStats
        )
    }

    /// Fast construction for imported compact archives whose ordinal topology
    /// and node index were validated while the records were materialized.
    nonisolated init(
        verifiedRootIndex rootIndex: FileTreeNodeIndex,
        nodes: inout [FileNodeRecord],
        nodeIDIndex: FileTreeNodeIDTable,
        parentRawIndices: [UInt32],
        childSpans: [FileTreeChildSpan],
        childIndices: [FileTreeNodeIndex],
        orderedNodeIndices: [FileTreeNodeIndex]
    ) {
        let topologyArena = FileTreeTopologyArena(
            verifiedRootIndex: rootIndex,
            nodes: nodes,
            nodeIDIndex: nodeIDIndex,
            parentRawIndices: parentRawIndices,
            childSpans: childSpans,
            childIndices: childIndices,
            orderedNodeIndices: orderedNodeIndices
        )
        let rootOffset = Int(rootIndex.rawValue)
        precondition(nodes.indices.contains(rootOffset), "Verified FileTreeStore root is missing.")

        var statsAccumulator = ScanAggregateStats.Accumulator()
        for nodeIndex in orderedNodeIndices.reversed() {
            let offset = Int(nodeIndex.rawValue)
            let span = childSpans[offset]
            if span.count > 0, nodes[offset].isDirectory {
                let start = Int(span.start)
                let end = start + Int(span.count)
                nodes[offset] = Self.repairingDirectoryRecord(
                    nodes[offset],
                    childIndices: childIndices[start..<end],
                    nodes: nodes
                )
            }
            statsAccumulator.include(
                nodes[offset],
                hasMaterializedChildren: span.count > 0
            )
        }

        self.contentID = UUID()
        self.backingStorageID = contentID
        self.rootID = nodes[rootOffset].id
        self.nodeRecords = nodes
        self.topologyArena = topologyArena
        self.aggregateStats = statsAccumulator.stats(root: nodes[rootOffset])
        self.overlay = nil
        self.logicalScope = nil
        self.sharedAllocationIndex = SharedAllocationIndex()
    }

    private nonisolated init(
        rootID: String,
        nodeRecords: [FileNodeRecord],
        topologyArena: FileTreeTopologyArena,
        aggregateStats: ScanAggregateStats,
        summarizedAllocations: [String: SharedAllocationDeduplicator.Summary] = [:],
        overlay: FileTreeOverlay.Storage? = nil,
        logicalScope: LogicalScope? = nil,
        backingStorageID: UUID? = nil,
        sharedAllocationIndex: SharedAllocationIndex = SharedAllocationIndex()
    ) {
        self.contentID = UUID()
        self.backingStorageID = backingStorageID ?? contentID
        self.rootID = rootID
        self.nodeRecords = nodeRecords
        self.topologyArena = topologyArena
        self.aggregateStats = aggregateStats
        self.summarizedAllocations = summarizedAllocations
        self.overlay = overlay
        self.logicalScope = logicalScope
        self.sharedAllocationIndex = sharedAllocationIndex
    }

    /// A tree that shares the arrays of `tree`.
    nonisolated init(
        updating tree: FileTreeStore,
        with overlay: consuming FileTreeOverlay,
        summarizedAllocations: [String: SharedAllocationDeduplicator.Summary],
        aggregateStats: ScanAggregateStats
    ) {
        self.init(
            rootID: tree.rootID,
            nodeRecords: tree.nodeRecords,
            topologyArena: tree.topologyArena,
            aggregateStats: aggregateStats,
            summarizedAllocations: summarizedAllocations,
            overlay: FileTreeOverlay.Storage(overlay),
            sharedAllocationIndex: tree.sharedAllocationIndex
        )
    }

    nonisolated static func sortedChildren(_ children: [FileNodeRecord]) -> [FileNodeRecord] {
        var sortedChildren = children
        sortChildren(&sortedChildren)
        return sortedChildren
    }

    nonisolated static func sortChildren(_ children: inout [FileNodeRecord]) {
        guard children.count > 1 else { return }
        children.sort(by: areInDisplayOrder)
    }

    nonisolated static func areInDisplayOrder(
        _ lhs: FileNodeRecord,
        _ rhs: FileNodeRecord
    ) -> Bool {
        if lhs.allocatedSize == rhs.allocatedSize {
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return lhs.allocatedSize > rhs.allocatedSize
    }

    private typealias DisplayOrderEntry = (
        nodeIndex: FileTreeNodeIndex,
        allocatedSize: Int64,
        originalPosition: Int
    )

    private nonisolated static func precedesInDisplayOrder(
        _ lhs: DisplayOrderEntry,
        _ rhs: DisplayOrderEntry,
        nodeAt: (FileTreeNodeIndex) -> FileNodeRecord
    ) -> Bool {
        if lhs.allocatedSize != rhs.allocatedSize { return lhs.allocatedSize > rhs.allocatedSize }
        switch nodeAt(lhs.nodeIndex).name.localizedStandardCompare(nodeAt(rhs.nodeIndex).name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return lhs.originalPosition < rhs.originalPosition
        }
    }

    nonisolated static func restoringDisplayOrderAfterChanges<Children>(
        _ childIndices: Children,
        isChanged: (FileTreeNodeIndex) -> Bool,
        nodeAt: (FileTreeNodeIndex) -> FileNodeRecord,
        cancellationCheck: () throws -> Void
    ) throws -> [FileTreeNodeIndex]
    where Children: Collection, Children.Element == FileTreeNodeIndex {
        var firstChangedPosition: Int?
        var changedCount = 0
        for (position, childIndex) in childIndices.enumerated() {
            if position.isMultiple(of: 256) {
                try cancellationCheck()
            }
            if isChanged(childIndex) {
                firstChangedPosition = firstChangedPosition ?? position
                changedCount += 1
            }
        }
        guard let firstChangedPosition else {
            return Array(childIndices)
        }
        if changedCount == 1 {
            var result = Array(childIndices)
            let changedIndex = result.remove(at: firstChangedPosition)
            let changedChild = DisplayOrderEntry(
                nodeIndex: changedIndex,
                allocatedSize: nodeAt(changedIndex).allocatedSize,
                originalPosition: firstChangedPosition
            )
            try cancellationCheck()
            var lowerBound = 0
            var upperBound = result.count
            while lowerBound < upperBound {
                try cancellationCheck()
                let candidatePosition = lowerBound + (upperBound - lowerBound) / 2
                let originalPosition = candidatePosition < firstChangedPosition
                    ? candidatePosition
                    : candidatePosition + 1
                let candidate = DisplayOrderEntry(
                    nodeIndex: result[candidatePosition],
                    allocatedSize: nodeAt(result[candidatePosition]).allocatedSize,
                    originalPosition: originalPosition
                )
                if precedesInDisplayOrder(changedChild, candidate, nodeAt: nodeAt) {
                    upperBound = candidatePosition
                } else {
                    lowerBound = candidatePosition + 1
                }
            }
            result.insert(changedChild.nodeIndex, at: lowerBound)
            try cancellationCheck()
            return result
        }

        var unchangedChildren: [DisplayOrderEntry] = []
        var changedChildren: [DisplayOrderEntry] = []
        unchangedChildren.reserveCapacity(childIndices.count - changedCount)
        changedChildren.reserveCapacity(changedCount)
        for (position, childIndex) in childIndices.enumerated() {
            if position.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let entry = DisplayOrderEntry(
                nodeIndex: childIndex, allocatedSize: nodeAt(childIndex).allocatedSize, originalPosition: position
            )
            if isChanged(childIndex) {
                changedChildren.append(entry)
            } else {
                unchangedChildren.append(entry)
            }
        }

        try CancellableSort.sort(&changedChildren, cancellationCheck: cancellationCheck) {
            precedesInDisplayOrder($0, $1, nodeAt: nodeAt)
        }

        var result: [FileTreeNodeIndex] = []
        result.reserveCapacity(childIndices.count)
        var unchangedOffset = 0
        var changedOffset = 0
        while unchangedOffset < unchangedChildren.count || changedOffset < changedChildren.count {
            if result.count.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let takesUnchanged = unchangedOffset < unchangedChildren.count
                && (changedOffset >= changedChildren.count || !precedesInDisplayOrder(
                    changedChildren[changedOffset],
                    unchangedChildren[unchangedOffset],
                    nodeAt: nodeAt
                ))
            if takesUnchanged {
                result.append(unchangedChildren[unchangedOffset].nodeIndex)
                unchangedOffset += 1
            } else {
                result.append(changedChildren[changedOffset].nodeIndex)
                changedOffset += 1
            }
        }
        return result
    }

    private nonisolated static func uniqueChildren(
        _ children: [FileNodeRecord],
        seenNodeIDs: inout Set<String>
    ) -> [FileNodeRecord] {
        var uniqueChildren: [FileNodeRecord] = []
        uniqueChildren.reserveCapacity(children.count)

        for child in children where seenNodeIDs.insert(child.id).inserted {
            uniqueChildren.append(child)
        }

        return uniqueChildren
    }

    private nonisolated struct AffectedDirectoryRepair {
        let index: FileTreeNodeIndex
        let source: FileNodeRecord
        let repaired: FileNodeRecord
        let orderedChildren: [FileTreeNodeIndex]
        let didReorderChildren: Bool
    }

    private nonisolated static func repairedAffectedDirectories(
        preorder directories: [FileTreeNodeIndex],
        isChanged: (FileTreeNodeIndex) -> Bool,
        shouldRepair: (FileTreeNodeIndex) -> Bool = { _ in true },
        baseRecordAt: (FileTreeNodeIndex) -> FileNodeRecord,
        currentChildren: (FileTreeNodeIndex) -> some Collection<FileTreeNodeIndex>,
        cancellationCheck: () throws -> Void
    ) throws -> [AffectedDirectoryRepair] {
        var appliedRepairs: [FileTreeNodeIndex: FileNodeRecord] = [:]
        func recordAt(_ nodeIndex: FileTreeNodeIndex) -> FileNodeRecord {
            appliedRepairs[nodeIndex] ?? baseRecordAt(nodeIndex)
        }

        var results: [AffectedDirectoryRepair] = []
        results.reserveCapacity(directories.count)
        for nodeIndex in directories.reversed() {
            try cancellationCheck()
            let source = recordAt(nodeIndex)
            guard source.isDirectory, shouldRepair(nodeIndex) else { continue }

            let originalChildren = currentChildren(nodeIndex)
            let orderedChildren = try restoringDisplayOrderAfterChanges(
                originalChildren,
                isChanged: { isChanged($0) || appliedRepairs[$0] != nil },
                nodeAt: recordAt,
                cancellationCheck: cancellationCheck
            )
            var childRecords: [FileNodeRecord] = []
            childRecords.reserveCapacity(orderedChildren.count)
            for (offset, childIndex) in orderedChildren.enumerated() {
                if offset.isMultiple(of: 256) {
                    try cancellationCheck()
                }
                childRecords.append(recordAt(childIndex))
            }
            let repaired = repairingDirectoryRecord(source, children: childRecords)
            let didReorderChildren = !orderedChildren.elementsEqual(originalChildren)
            appliedRepairs[nodeIndex] = repaired
            results.append(AffectedDirectoryRepair(
                index: nodeIndex,
                source: source,
                repaired: repaired,
                orderedChildren: orderedChildren,
                didReorderChildren: didReorderChildren
            ))
        }
        return results
    }

    nonisolated func node(id: String?) -> FileNodeRecord? {
        guard let index = nodeIndex(id: id) else { return nil }
        return node(at: index)
    }

    nonisolated func nodeIndex(id: String?) -> FileTreeNodeIndex? {
        guard let id else { return nil }
        let index = if let overlay {
            overlay.value.nodeIndex(id: id)
        } else {
            topologyArena.nodeIDIndex.index(of: id, in: nodeRecords)
        }
        guard let index else { return nil }
        guard let logicalScope else { return index }
        guard logicalScope.membership.contains(index) else { return nil }
        return index
    }

    /// Every node index is below this. A logical scope keeps its parent's indices,
    /// so this can exceed `nodeCount`.
    nonisolated var nodeIndexUpperBound: Int { overlay?.value.nodeIndexUpperBound ?? nodeRecords.count }

    nonisolated func node(at index: FileTreeNodeIndex) -> FileNodeRecord? {
        guard let logicalScope else { return isStored(index) ? storedRecord(at: index) : nil }
        guard logicalScope.membership.contains(index) else { return nil }
        return logicalScope.replacementRecords[index] ?? storedRecord(at: index)
    }

    /// Reads fields of a record in place. A whole record is expensive to copy, so
    /// loops over large trees should prefer this to `node(at:)`.
    @inline(__always)
    nonisolated func withNode<Value>(
        at index: FileTreeNodeIndex,
        _ body: (UnsafePointer<FileNodeRecord>) throws -> Value
    ) rethrows -> Value? {
        if let logicalScope {
            guard logicalScope.membership.contains(index) else { return nil }
            if let replacement = logicalScope.replacementRecords[index] {
                return try withUnsafePointer(to: replacement, body)
            }
        } else if !isStored(index) {
            return nil
        }
        if let overlay { return try overlay.value.withRecord(at: index, body) }
        return try nodeRecords.withUnsafeBufferPointer { try body($0.baseAddress! + Int(index.rawValue)) }
    }

    /// Gives threads direct access to many records at once. `withNode(at:)` updates
    /// reference counts that all threads share, which can cost more than the read.
    /// The indices must belong to this store.
    nonisolated func withRecords<Value>(
        at indices: [FileTreeNodeIndex],
        _ body: (FileNodeRecords) throws -> Value
    ) rethrows -> Value {
        try nodeRecords.withUnsafeBufferPointer { records in
            try indices.withUnsafeBufferPointer { indices in
                guard let base = records.baseAddress, !indices.isEmpty else {
                    return try body(FileNodeRecords([].withUnsafeBufferPointer { $0 }))
                }
                var changedIndices: [FileTreeNodeIndex] = []
                var changedRecords: [FileNodeRecord] = []
                func include(_ index: FileTreeNodeIndex, _ record: FileNodeRecord) {
                    changedIndices.append(index)
                    changedRecords.append(record)
                }
                overlay?.value.forEachChangedRecord(include)
                logicalScope?.replacementRecords.forEach { include($0, $1) }
                guard !changedIndices.isEmpty else {
                    return try body(FileNodeRecords(base: base, indices: indices))
                }
                return try changedRecords.withUnsafeBufferPointer { values in
                    var isChanged = NodeMembership(nodeCapacity: nodeIndexUpperBound)
                    var pointers: [FileTreeNodeIndex: UnsafePointer<FileNodeRecord>] = [:]
                    pointers.reserveCapacity(changedIndices.count)
                    for (offset, index) in changedIndices.enumerated() {
                        isChanged.insert(index)
                        pointers[index] = values.baseAddress! + offset
                    }
                    let resolved = indices.map { index in
                        isChanged.contains(index) ? pointers[index]! : base + Int(index.rawValue)
                    }
                    return try resolved.withUnsafeBufferPointer { try body(FileNodeRecords(pointers: $0)) }
                }
            }
        }
    }

    /// Replaces existing records while preserving node membership and parent links.
    /// The supplied child order must contain exactly the parent's current children.
    nonisolated func replacingRecordsPreservingTopology(
        _ replacements: [FileNodeRecord],
        orderedChildIDs: [String],
        of parentID: String,
        aggregateStats: ScanAggregateStats
    ) -> FileTreeStore? {
        guard !replacements.isEmpty,
              let parentIndex = nodeIndex(id: parentID) else {
            return nil
        }
        if logicalScope != nil {
            return try? materialized(cancellationCheck: {}).replacingRecordsPreservingTopology(
                replacements,
                orderedChildIDs: orderedChildIDs,
                of: parentID,
                aggregateStats: aggregateStats
            )
        }

        var indexedReplacements: [(index: FileTreeNodeIndex, record: FileNodeRecord)] = []
        indexedReplacements.reserveCapacity(replacements.count)
        for replacement in replacements {
            guard let index = nodeIndex(id: replacement.id) else { return nil }
            indexedReplacements.append((index, replacement))
        }
        let orderedChildren = orderedChildIDs.compactMap { nodeIndex(id: $0) }
        guard Set(indexedReplacements.map(\.index)).count == replacements.count,
              orderedChildren.count == orderedChildIDs.count,
              orderedChildren.count == childIndices(of: parentIndex).count,
              Set(orderedChildren) == Set(childIndices(of: parentIndex)) else {
            return nil
        }

        var edit = edit
        edit.replaceRecords(indexedReplacements)
        edit.setChildren(of: parentIndex, to: orderedChildren)
        return edit.tree(aggregateStats: aggregateStats)
    }

    /// Adds or removes one root-level leaf while preserving every unaffected
    /// subtree. This avoids dictionary projections for synthetic capacity nodes
    /// without exposing general topology mutation.
    nonisolated func replacingRootLeaf(
        removing removedLeafID: String?,
        adding addedLeaf: FileNodeRecord?,
        root replacementRoot: FileNodeRecord,
        orderedChildIDs: [String],
        aggregateStats: ScanAggregateStats
    ) -> FileTreeStore? {
        guard replacementRoot.id == rootID,
              let oldRootIndex = nodeIndex(id: rootID) else {
            return nil
        }
        if logicalScope != nil {
            return try? materialized(cancellationCheck: {}).replacingRootLeaf(
                removing: removedLeafID,
                adding: addedLeaf,
                root: replacementRoot,
                orderedChildIDs: orderedChildIDs,
                aggregateStats: aggregateStats
            )
        }

        let rootChildren = childIndices(of: oldRootIndex)
        var remainingChildren = Set(rootChildren)
        var removedIndex: FileTreeNodeIndex?
        if let removedLeafID {
            guard let index = nodeIndex(id: removedLeafID),
                  remainingChildren.remove(index) != nil,
                  childIndices(of: index).isEmpty else {
                return nil
            }
            removedIndex = index
        }
        if let addedLeaf {
            guard !addedLeaf.isDirectory,
                  addedLeaf.id != removedLeafID,
                  nodeIndex(id: addedLeaf.id) == nil else {
                return nil
            }
        }
        // The added leaf has no index yet.
        let orderedChildren = orderedChildIDs.map { $0 == addedLeaf?.id ? nil : nodeIndex(id: $0) }
        guard orderedChildren.count == rootChildren.count - (removedIndex == nil ? 0 : 1) + (addedLeaf == nil ? 0 : 1),
              orderedChildren.count(where: { $0 == nil }) == (addedLeaf == nil ? 0 : 1),
              Set(orderedChildren.compactMap(\.self)) == remainingChildren else {
            return nil
        }

        var edit = edit
        guard (try? edit.replaceRootLeaf(removedIndex, with: addedLeaf, orderedChildren: orderedChildren)) != nil else {
            return nil
        }
        edit.replaceRecords([(oldRootIndex, replacementRoot)])
        return edit.tree(aggregateStats: aggregateStats)
    }

    private nonisolated var edit: FileTreeEdit {
        FileTreeEdit(self, overlay: overlay?.value.copy() ?? FileTreeOverlay(base: self))
    }

    nonisolated func replacingAllocatedSizes(
        _ replacements: [(nodeIndex: FileTreeNodeIndex, allocatedSize: Int64)],
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeStore {
        guard !replacements.isEmpty else { return self }
        if logicalScope != nil || overlay != nil {
            var replacementsByID: [(String, Int64)] = []
            replacementsByID.reserveCapacity(replacements.count)
            for replacement in replacements {
                try cancellationCheck()
                guard let nodeID = node(at: replacement.nodeIndex)?.id else {
                    preconditionFailure("Allocated-size replacement index is out of range.")
                }
                replacementsByID.append((nodeID, replacement.allocatedSize))
            }
            let materializedStore = try compactedSubtree(
                rootedAt: activeRootIndex, excludingSubtreesAt: [], cancellationCheck: cancellationCheck
            )
            let remappedReplacements = replacementsByID.map { nodeID, allocatedSize in
                guard let nodeIndex = materializedStore.nodeIndex(id: nodeID) else {
                    preconditionFailure("Materialized scope is missing an allocated-size replacement.")
                }
                return (nodeIndex: nodeIndex, allocatedSize: allocatedSize)
            }
            return try materializedStore.replacingAllocatedSizes(
                remappedReplacements,
                cancellationCheck: cancellationCheck
            )
        }

        var updatedRecords = nodeRecords
        var updatedChildIndices = topologyArena.childIndices
        guard try Self.applyAllocatedSizeReplacements(
            replacements,
            to: &updatedRecords,
            rootIndex: topologyArena.rootIndex,
            parentRawIndices: topologyArena.parentRawIndices,
            childSpans: topologyArena.childSpans,
            childIndices: &updatedChildIndices,
            cancellationCheck: cancellationCheck
        ) else { return self }

        let existingStats = aggregateStats
        let updatedRoot = updatedRecords[Int(topologyArena.rootIndex.rawValue)]
        let updatedStats = ScanAggregateStats(
            totalAllocatedSize: updatedRoot.allocatedSize,
            totalLogicalSize: updatedRoot.logicalSize,
            fileCount: existingStats.fileCount,
            directoryCount: existingStats.directoryCount,
            accessibleItemCount: existingStats.accessibleItemCount,
            inaccessibleItemCount: existingStats.inaccessibleItemCount
        )
        return FileTreeStore(
            rootID: rootID,
            nodeRecords: updatedRecords,
            topologyArena: try topologyArena.replacingChildIndices(
                updatedChildIndices,
                cancellationCheck: cancellationCheck
            ),
            aggregateStats: updatedStats,
            summarizedAllocations: summarizedAllocations
        )
    }

    private nonisolated static func applyAllocatedSizeReplacements(
        _ replacements: [(nodeIndex: FileTreeNodeIndex, allocatedSize: Int64)],
        to nodes: inout [FileNodeRecord],
        rootIndex: FileTreeNodeIndex,
        parentRawIndices: [UInt32],
        childSpans: [FileTreeChildSpan],
        childIndices: inout [FileTreeNodeIndex],
        cancellationCheck: () throws -> Void
    ) throws -> Bool {
        precondition(parentRawIndices.count == nodes.count)
        precondition(childSpans.count == nodes.count)

        var changedByOffset = Array(repeating: false, count: nodes.count)
        var changedOffsets: [Int] = []
        changedOffsets.reserveCapacity(replacements.count)
        for replacement in replacements {
            try cancellationCheck()
            let offset = Int(replacement.nodeIndex.rawValue)
            precondition(
                offset < nodes.count,
                "Allocated-size replacement index is out of range."
            )
            precondition(
                childSpans[offset].count == 0,
                "Allocated-size replacement must target a leaf."
            )
            guard nodes[offset].allocatedSize != replacement.allocatedSize else { continue }
            nodes[offset] = nodes[offset].replacingAllocatedSize(replacement.allocatedSize)
            if !changedByOffset[offset] {
                changedByOffset[offset] = true
                changedOffsets.append(offset)
            }
        }
        guard !changedOffsets.isEmpty else { return false }

        var changedRecordCount = changedOffsets.count
        for changedOffset in changedOffsets {
            var rawAncestorIndex = parentRawIndices[changedOffset]
            while rawAncestorIndex != UInt32.max {
                try cancellationCheck()
                let ancestorOffset = Int(rawAncestorIndex)
                guard !changedByOffset[ancestorOffset] else { break }
                changedByOffset[ancestorOffset] = true
                changedRecordCount += 1
                rawAncestorIndex = parentRawIndices[ancestorOffset]
            }
        }

        let changedNodeIndices = try FileTreeTopologyArena.preorderNodeIndices(
            rootIndex: rootIndex,
            childSpans: childSpans,
            childIndices: childIndices,
            includedByOffset: changedByOffset,
            capacity: changedRecordCount,
            cancellationCheck: cancellationCheck
        )
        let repairs = try Self.repairedAffectedDirectories(
            preorder: changedNodeIndices,
            isChanged: { changedByOffset[Int($0.rawValue)] },
            shouldRepair: { childSpans[Int($0.rawValue)].count > 0 },
            baseRecordAt: { nodes[Int($0.rawValue)] },
            currentChildren: { nodeIndex in
                let span = childSpans[Int(nodeIndex.rawValue)]
                let start = Int(span.start)
                return childIndices[start..<start + Int(span.count)]
            },
            cancellationCheck: cancellationCheck
        )
        for repair in repairs {
            let offset = Int(repair.index.rawValue)
            nodes[offset] = repair.repaired
            if repair.didReorderChildren {
                let span = childSpans[offset]
                let start = Int(span.start)
                childIndices.replaceSubrange(start..<start + Int(span.count), with: repair.orderedChildren)
            }
        }
        return true
    }

    nonisolated func parentID(of id: String?) -> String? {
        guard let index = nodeIndex(id: id),
              let parentIndex = parentIndex(of: index) else {
            return nil
        }
        return node(at: parentIndex)?.id
    }

    nonisolated func childIDs(of id: String?) -> [String] {
        let resolvedID = id ?? rootID
        guard let parentIndex = nodeIndex(id: resolvedID) else { return [] }
        return childIndices(of: parentIndex).compactMap { node(at: $0)?.id }
    }

    nonisolated func parent(of id: String?) -> FileNodeRecord? {
        guard let index = nodeIndex(id: id),
              let parentIndex = parentIndex(of: index) else {
            return nil
        }
        return node(at: parentIndex)
    }

    nonisolated func children(of id: String?) -> [FileNodeRecord] {
        childrenPrefix(of: id, maxCount: .max)
    }

    nonisolated func children(
        of id: String?,
        cancellationCheck: () throws -> Void
    ) rethrows -> [FileNodeRecord] {
        try childrenPrefix(of: id, maxCount: .max, cancellationCheck: cancellationCheck)
    }

    nonisolated func childrenPrefix(of id: String?, maxCount: Int) -> [FileNodeRecord] {
        childrenPrefix(of: id, maxCount: maxCount, cancellationCheck: {})
    }

    nonisolated func childrenPrefix(
        of id: String?,
        maxCount: Int,
        cancellationCheck: () throws -> Void
    ) rethrows -> [FileNodeRecord] {
        guard maxCount > 0, let parentIndex = nodeIndex(id: id ?? rootID) else { return [] }
        let indices = childIndices(of: parentIndex)
        var children: [FileNodeRecord] = []
        children.reserveCapacity(min(maxCount, indices.count))
        if logicalScope == nil {
            for index in indices.prefix(maxCount) {
                try cancellationCheck()
                children.append(storedRecord(at: index))
            }
        } else {
            for index in indices {
                try cancellationCheck()
                guard let child = node(at: index) else { continue }
                children.append(child)
                if children.count == maxCount { break }
            }
        }
        return children
    }

    nonisolated func containsChildren(id: String?) -> Bool {
        let resolvedID = id ?? rootID
        guard let index = nodeIndex(id: resolvedID) else { return false }
        return !childIndices(of: index).isEmpty
    }

    nonisolated func childCount(of id: String?) -> Int {
        let resolvedID = id ?? rootID
        guard let index = nodeIndex(id: resolvedID) else { return 0 }
        return childIndices(of: index).count
    }

    nonisolated func subtreeNodeCount(
        rootedAt nodeID: String,
        upTo limit: Int
    ) -> Int {
        guard limit > 0 else { return 0 }
        guard let rootIndex = nodeIndex(id: nodeID) else { return 0 }
        var count = 0
        var stack = [rootIndex]
        while count < limit, let nodeIndex = stack.popLast() {
            count += 1
            // Enqueue only as many children as could still be counted within
            // the limit so huge fan-outs do not build an oversized frontier.
            let remainingCapacity = limit - count - stack.count
            guard remainingCapacity > 0 else { continue }
            stack.append(contentsOf: childIndices(of: nodeIndex).prefix(remainingCapacity))
        }
        return count
    }

    nonisolated func indexedNodeIndices() -> [FileTreeNodeIndex] {
        activeOrderedNodeIndices
    }

    nonisolated func path(to id: String?) -> [FileNodeRecord] {
        guard let index = nodeIndex(id: id), let record = node(at: index) else {
            return [root]
        }

        var result: [FileNodeRecord] = [record]
        var cursor = index
        while let parentIndex = parentIndex(of: cursor),
              let parent = self.node(at: parentIndex) {
            result.append(parent)
            cursor = parentIndex
        }
        return result.reversed()
    }

    nonisolated func isAncestor(_ ancestorID: String, of descendantID: String?) -> Bool {
        guard let ancestorIndex = nodeIndex(id: ancestorID),
              let descendantIndex = nodeIndex(id: descendantID) else {
            return false
        }
        var cursor = descendantIndex
        while true {
            if cursor == ancestorIndex {
                return true
            }
            guard let parentIndex = parentIndex(of: cursor) else { return false }
            cursor = parentIndex
        }
    }

    nonisolated func subtreeMembership(
        rootedAt nodeIDs: Set<String>,
        cancellationCheck: () throws -> Void
    ) rethrows -> NodeMembership {
        var stack = nodeIDs.compactMap { nodeIndex(id: $0) }
        var membership = NodeMembership(nodeCapacity: stack.isEmpty ? 0 : nodeIndexUpperBound)
        var visitedCount = 0
        while let index = stack.popLast() {
            if visitedCount.isMultiple(of: 256) {
                try cancellationCheck()
            }
            visitedCount += 1
            if membership.insert(index) {
                stack.append(contentsOf: childIndices(of: index))
            }
        }
        return membership
    }

    nonisolated func preparedNodeSet(for nodeIDs: Set<String>) -> PreparedFileTreeNodeSet {
        let prepare = {
            PreparedFileTreeNodeSet(indices: Set(nodeIDs.compactMap { nodeIndex(id: $0) }))
        }
        return nodeIDs.count < 100
            ? prepare()
            : preparedNodeSetCache.preparedNodeSet(for: nodeIDs, prepare: prepare)
    }

    nonisolated func containsAll(_ nodeIDs: Set<String>) -> Bool {
        preparedNodeSet(for: nodeIDs).indices.count == nodeIDs.count
    }

    /// Whether any of `nodes` is in `others`, below one of them or above one of them.
    nonisolated func overlap(_ nodes: [FileNodeRecord], _ others: PreparedFileTreeNodeSet) -> Bool {
        guard !others.indices.isEmpty else { return false }
        let indices = Set(nodes.compactMap { nodeIndex(id: $0.id) })
        return isAny(of: indices, inOrBelow: others.indices)
            || isAny(of: others.indices, inOrBelow: indices)
    }

    /// Whether any of `nodes` is below or above another of them that is also in `changed`.
    nonisolated func areNested(
        _ nodes: PreparedFileTreeNodeSet, changed: PreparedFileTreeNodeSet
    ) -> Bool {
        let changed = changed.indices.intersection(nodes.indices)
        return changed.contains { hasAncestor(in: nodes.indices, of: $0) }
            || isAny(of: nodes.indices.lazy.compactMap { parentIndex(of: $0) }, inOrBelow: changed)
    }

    private nonisolated func isAny(
        of indices: some Sequence<FileTreeNodeIndex>, inOrBelow ancestors: Set<FileTreeNodeIndex>
    ) -> Bool {
        guard !ancestors.isEmpty else { return false }
        var visited: Set<FileTreeNodeIndex> = []
        for index in indices {
            var cursor: FileTreeNodeIndex? = index
            while let current = cursor, visited.insert(current).inserted {
                if ancestors.contains(current) { return true }
                cursor = parentIndex(of: current)
            }
        }
        return false
    }

    /// The first node above each of `nodeIDs` that is in `containerIDs`, and whether any of
    /// them has none. Nodes in `excludedIDs` don't count as one of `nodeIDs`.
    nonisolated func nearestContainers(
        of nodeIDs: Set<String>, excluding excludedIDs: Set<String>, in containerIDs: Set<String>
    ) -> (nodeIDs: Set<String>, areMissing: Bool) {
        let excluded = Set(nodeIDs.intersection(excludedIDs).compactMap { nodeIndex(id: $0) })
        let containers = Set(containerIDs.compactMap { nodeIndex(id: $0) })
        var found: Set<FileTreeNodeIndex> = []
        var visited: Set<FileTreeNodeIndex> = []
        var areMissing = false
        for index in preparedNodeSet(for: nodeIDs).indices where !excluded.contains(index) {
            var cursor = index
            while true {
                guard let parent = parentIndex(of: cursor) else {
                    areMissing = true
                    break
                }
                guard visited.insert(parent).inserted else { break }
                if containers.contains(parent) {
                    found.insert(parent)
                    break
                }
                cursor = parent
            }
        }
        return (Set(found.compactMap { withNode(at: $0) { $0.id } }), areMissing)
    }

    nonisolated func hasAncestor(
        in ancestorNodes: PreparedFileTreeNodeSet,
        of nodeID: String
    ) -> Bool {
        guard let nodeIndex = nodeIndex(id: nodeID) else { return false }
        return hasAncestor(in: ancestorNodes.indices, of: nodeIndex)
    }

    nonisolated func hasAncestor(
        in ancestorIndices: Set<FileTreeNodeIndex>,
        of nodeIndex: FileTreeNodeIndex
    ) -> Bool {
        var cursor = nodeIndex
        while let parentIndex = parentIndex(of: cursor) {
            if ancestorIndices.contains(parentIndex) {
                return true
            }
            cursor = parentIndex
        }
        return false
    }

    nonisolated func isNodeOrDescendant(
        _ nodeID: String,
        of ancestorNodes: PreparedFileTreeNodeSet
    ) -> Bool {
        guard !ancestorNodes.indices.isEmpty, let nodeIndex = nodeIndex(id: nodeID) else { return false }
        return ancestorNodes.indices.contains(nodeIndex)
            || hasAncestor(in: ancestorNodes.indices, of: nodeIndex)
    }

    /// The nodes with these IDs: first the children of `directoryID` in display order, then
    /// the others by ID.
    nonisolated func selection(
        of nodeIDs: Set<String>, listing directoryID: String?
    ) -> FileTreeNodeSelection {
        // One node has no order to look up among what can be a million others.
        if nodeIDs.count <= 1 {
            let index = nodeIDs.first.flatMap { nodeIndex(id: $0) }
            return FileTreeNodeSelection(
                nodes: index.flatMap { node(at: $0) }.map { [$0] } ?? [], isInDisplayOrder: true,
                indices: index.map { [$0] } ?? [], treeContentID: contentID
            )
        }
        let selected = preparedNodeSet(for: nodeIDs).indices
        let directory = directoryID.flatMap { nodeIndex(id: $0) }
        var indices: [FileTreeNodeIndex] = []
        indices.reserveCapacity(selected.count)
        if let directory {
            for child in childIndices(of: directory) where selected.contains(child) {
                indices.append(child)
            }
        }
        let areSiblings = indices.count == selected.count
        if !areSiblings {
            indices += selected.lazy
                .filter { directory == nil || parentIndex(of: $0) != directory }
                .compactMap { index in withNode(at: index) { (id: $0.id, index: index) } }
                .sorted { $0.id < $1.id }
                .map(\.index)
        }
        return FileTreeNodeSelection(
            nodes: indices.compactMap { node(at: $0) }, isInDisplayOrder: areSiblings,
            indices: indices, treeContentID: contentID
        )
    }

    /// Which selected nodes are in this tree, and which of those are in none of the others.
    nonisolated func presence(of selection: FileTreeNodeSelection) -> (count: Int, topLevelOffsets: [Int]) {
        let indices: [FileTreeNodeIndex?] = selection.treeContentID == contentID
            ? selection.indices
            : selection.nodes.map { nodeIndex(id: $0.id) }
        let selected = Set(indices.compactMap { $0 })
        var topLevelOffsets: [Int] = []
        topLevelOffsets.reserveCapacity(selected.count)
        // Siblings have the same ancestors.
        var folder: (index: FileTreeNodeIndex, isSelected: Bool)?
        for (offset, index) in indices.enumerated() {
            guard let index else { continue }
            guard let parent = parentIndex(of: index) else {
                topLevelOffsets.append(offset)
                continue
            }
            if folder?.index != parent {
                folder = (parent, selected.contains(parent) || hasAncestor(in: selected, of: parent))
            }
            if folder?.isSelected == false { topLevelOffsets.append(offset) }
        }
        return (selected.count, topLevelOffsets)
    }

    nonisolated func topLevelNodeIDs(from nodeIDs: [String]) -> [String] {
        let candidateIDs = Set(nodeIDs.filter { nodeIndex(id: $0) != nil })
        let candidateNodes = preparedNodeSet(for: candidateIDs)
        var emittedIDs = Set<String>()
        var result: [String] = []
        result.reserveCapacity(nodeIDs.count)

        for nodeID in nodeIDs where candidateIDs.contains(nodeID) && !emittedIDs.contains(nodeID) {
            guard !hasAncestor(in: candidateNodes, of: nodeID) else {
                continue
            }
            emittedIDs.insert(nodeID)
            result.append(nodeID)
        }

        return result
    }

    nonisolated func removingSubtrees(
        rootedAt nodeIDs: [String],
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeStore {
        try cancellationCheck()
        let removalIDs = topLevelNodeIDs(from: nodeIDs)
        guard !removalIDs.isEmpty else { return self }
        if removalIDs.contains(rootID) {
            return FileTreeStore(root: emptyRootNode())
        }
        let removalRootIndices = removalIDs.compactMap { nodeIndex(id: $0) }
        if logicalScope != nil {
            return try compactedSubtree(
                rootedAt: activeRootIndex,
                excludingSubtreesAt: removalRootIndices,
                cancellationCheck: cancellationCheck
            )
        }
        var edit = edit
        try edit.removeSubtrees(at: removalRootIndices, cancellationCheck: cancellationCheck)
        let updated = try edit.updatedTree(cancellationCheck: cancellationCheck)
        guard updated.overlay?.value.isTooLarge == true else { return updated }
        return try updated.rebuilt(with: [:], cancellationCheck: cancellationCheck)
    }

    private nonisolated func emptyRootNode() -> FileNodeRecord {
        let root = root
        return FileNodeRecord(
            id: root.id,
            url: root.explicitURL,
            name: root.name,
            isDirectory: root.isDirectory,
            isSymbolicLink: root.isSymbolicLink,
            allocatedSize: 0,
            unduplicatedAllocatedSize: 0,
            dataAllocatedSize: 0,
            logicalSize: 0,
            descendantFileCount: 0,
            lastModified: root.lastModified,
            fileIdentity: root.fileIdentity,
            linkCount: root.linkCount,
            cloneIdentity: root.cloneIdentity,
            mayShareDataBlocks: root.mayShareDataBlocks,
            isPackage: root.isPackage,
            isAccessible: root.isSelfAccessible,
            isSelfAccessible: root.isSelfAccessible,
            isSynthetic: root.isSynthetic,
            isAutoSummarized: root.isAutoSummarized
        )
    }

    /// Applies many folder updates, including updates to folders inside other updated
    /// folders. Shared storage is assigned again across the whole tree.
    nonisolated func applying(
        _ updates: [FileTreeNodeIndex: FileTreeFolderUpdate],
        cancellation: ParallelCancellation,
        reportProgress: (Double) -> Void = { _ in }
    ) throws -> FileTreeStore {
        precondition(logicalScope == nil, "Folder updates refer to the indices of an unscoped tree.")
        guard !updates.isEmpty else { return self }

        reportProgress(0)
        var edit = edit
        if edit.hasRoom(for: updates.values), try edit.apply(updates, cancellationCheck: cancellation.check) {
            let updated = try edit.updatedTree(cancellationCheck: cancellation.check)
            if updated.overlay?.value.isTooLarge == false {
                reportProgress(0.75)
                return updated
            }
        }
        return try rebuilt(with: updates, cancellationCheck: cancellation.check, reportProgress: reportProgress)
    }

    /// Makes new arrays for the whole tree with the updates.
    nonisolated func rebuilt(
        with updates: [FileTreeNodeIndex: FileTreeFolderUpdate],
        cancellationCheck: () throws -> Void,
        reportProgress: (Double) -> Void = { _ in }
    ) throws -> FileTreeStore {
        enum Source {
            case existing(FileTreeNodeIndex)
            case node(FileNodeRecord)
            case replacement(Int, FileTreeNodeIndex)
        }
        var replacements: [FileTreeStore] = []
        func source(of child: FileTreeFolderUpdate.Child) -> Source {
            switch child {
            case .existing(let index): return .existing(index)
            case .node(let node): return .node(node)
            case .subtree(let store):
                replacements.append(store)
                return .replacement(replacements.count - 1, store.activeRootIndex)
            }
        }
        var isUpdated = NodeMembership(nodeCapacity: nodeIndexUpperBound)
        updates.keys.forEach { isUpdated.insert($0) }

        var nodes: [FileNodeRecord] = []
        var parentRawIndices: [UInt32] = []
        nodes.reserveCapacity(nodeCount)
        parentRawIndices.reserveCapacity(nodeCount)
        var changedIndices: [FileTreeNodeIndex] = []
        var statsAccumulator = ScanAggregateStats.Accumulator()
        var allocations = SharedAllocationDeduplicator.Rebalancer()
        // A changed entry may no longer be in its place among its siblings.
        var stack: [(source: Source, parent: UInt32, isChanged: Bool)] = [
            (.existing(topologyArena.rootIndex), UInt32.max, false)
        ]
        while var entry = stack.popLast() {
            if nodes.count.isMultiple(of: 1_024) { try cancellationCheck() }
            if nodes.count.isMultiple(of: 65_536) {
                // The shares of the three steps come from timing a disk with 4.7 million items.
                reportProgress(min(Double(nodes.count) / Double(nodeCount), 1) * 0.6)
            }
            let rawIndex = UInt32(nodes.count)
            var listing: (folder: FileNodeRecord, children: [FileTreeFolderUpdate.Child])?
            if case .existing(let index) = entry.source, isUpdated.contains(index), let update = updates[index] {
                entry.isChanged = true
                switch update {
                case .listing(let folder, let children): listing = (folder, children)
                case .subtree(let store): entry.source = source(of: .subtree(store))
                }
            }

            let node: FileNodeRecord
            let childCount: Int
            var summaries: [String: SharedAllocationDeduplicator.Summary] = [:]
            if let listing {
                node = listing.folder
                childCount = listing.children.count
                for child in listing.children.reversed() {
                    stack.append((source(of: child), rawIndex, true))
                }
            } else {
                switch entry.source {
                case .existing(let index):
                    node = storedRecord(at: index)
                    summaries = summarizedAllocations
                    let children = storedChildren(of: index)
                    childCount = children.count
                    for child in children.reversed() { stack.append((.existing(child), rawIndex, false)) }
                case .node(let leaf):
                    node = leaf
                    childCount = 0
                case .replacement(let ordinal, let index):
                    let store = replacements[ordinal]
                    guard let replacement = store.node(at: index) else { continue }
                    node = replacement
                    summaries = store.summarizedAllocations
                    let children = store.childIndices(of: index)
                    childCount = children.count
                    for child in children.reversed() {
                        stack.append((.replacement(ordinal, child), rawIndex, false))
                    }
                }
            }
            nodes.append(node)
            parentRawIndices.append(entry.parent)
            statsAccumulator.include(node, hasMaterializedChildren: childCount > 0)
            allocations.include(node, at: FileTreeNodeIndex(rawValue: rawIndex), summaries: summaries)
            if entry.isChanged { changedIndices.append(FileTreeNodeIndex(rawValue: rawIndex)) }
        }

        reportProgress(0.6)
        let allocatedSizes = try allocations.allocatedSizeReplacements(
            nodeAt: { nodes[Int($0.rawValue)] },
            cancellationCheck: cancellationCheck
        )
        for (index, allocatedSize) in allocatedSizes {
            let offset = Int(index.rawValue)
            nodes[offset] = nodes[offset].replacingAllocatedSize(allocatedSize)
            changedIndices.append(index)
        }

        reportProgress(0.75)
        // Every folder above a change needs its totals and child order again, and so
        // does an updated folder itself, whose children were listed in disk order.
        var isAffected = Array(repeating: false, count: nodes.count)
        for index in changedIndices {
            var rawIndex = parentRawIndices[Int(index.rawValue)]
            while rawIndex != UInt32.max, !isAffected[Int(rawIndex)] {
                isAffected[Int(rawIndex)] = true
                rawIndex = parentRawIndices[Int(rawIndex)]
            }
        }
        var orderedNodeIndices = nodes.indices.map { FileTreeNodeIndex(rawValue: UInt32($0)) }
        var updated = try Self.finalizedCompactedStore(
            nodes: &nodes,
            nodeIDIndex: FileTreeNodeIDTable(nodes: nodes),
            parentRawIndices: parentRawIndices,
            orderedNodeIndices: &orderedNodeIndices,
            affectedNodeIndices: orderedNodeIndices.filter { isAffected[Int($0.rawValue)] },
            changedNodeIndices: changedIndices,
            statsAccumulator: &statsAccumulator,
            cancellationCheck: cancellationCheck
        )
        updated.summarizedAllocations = allocations.summaries
        return updated
    }

    /// The nodes that satisfy `predicate`, which runs concurrently, in index order.
    nonisolated func nodeIndices(
        cancellation: ParallelCancellation,
        where predicate: @Sendable (UnsafePointer<FileNodeRecord>) -> Bool
    ) throws -> [FileTreeNodeIndex] {
        let chunkSize = 65_536
        return try ParallelWork.map(
            count: (nodeIndexUpperBound + chunkSize - 1) / chunkSize, cancellation: cancellation
        ) { chunk in
            let offsets = chunk * chunkSize..<min((chunk + 1) * chunkSize, nodeIndexUpperBound)
            guard overlay != nil || logicalScope != nil else {
                return nodeRecords.withUnsafeBufferPointer { records in
                    offsets.filter { predicate(records.baseAddress! + $0) }
                }.map { FileTreeNodeIndex(rawValue: UInt32($0)) }
            }
            return offsets.compactMap { offset in
                let index = FileTreeNodeIndex(rawValue: UInt32(offset))
                return withNode(at: index, predicate) == true ? index : nil
            }
        }.flatMap(\.self)
    }

    /// Returns an independently mutable compact store for the visible scope.
    /// Unscoped stores already own a complete backing arena and pass through.
    nonisolated func materialized(
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeStore {
        guard logicalScope != nil else { return self }
        guard let store = try subtree(
            rootedAt: rootID,
            cancellationCheck: cancellationCheck
        ) else {
            preconditionFailure("Logical scope root is missing from its backing store.")
        }
        return store
    }

    /// Creates an immutable view rooted inside the same compact backing store.
    /// Node and topology buffers remain shared; only membership, traversal order,
    /// and sparse shared-allocation corrections belong to the logical scope.
    nonisolated func logicalScope(
        rootedAt targetID: String,
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeStore? {
        try cancellationCheck()
        guard let targetIndex = nodeIndex(id: targetID) else { return nil }

        var membership = NodeMembership(nodeCapacity: nodeIndexUpperBound)
        var orderedNodeIndices: [FileTreeNodeIndex] = []
        let targetRecord = storedRecord(at: targetIndex)
        if !storedChildren(of: targetIndex).isEmpty {
            orderedNodeIndices.reserveCapacity(min(
                nodeCount,
                ScanIntegerMath.saturatingAdd(targetRecord.descendantFileCount, 1)
            ))
        }
        var statsAccumulator = ScanAggregateStats.Accumulator()
        var allocations = SharedAllocationDeduplicator.Rebalancer()
        var stack = [targetIndex]

        while let nodeIndex = stack.popLast() {
            if orderedNodeIndices.count.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let node = storedRecord(at: nodeIndex)
            let children = storedChildren(of: nodeIndex)
            membership.insert(nodeIndex)
            orderedNodeIndices.append(nodeIndex)
            statsAccumulator.include(node, hasMaterializedChildren: !children.isEmpty)
            allocations.include(node, at: nodeIndex, summaries: summarizedAllocations)
            guard !children.isEmpty else { continue }
            stack.reserveCapacity(stack.count + children.count)
            for (offset, childIndex) in children.reversed().enumerated() {
                if offset.isMultiple(of: 256) {
                    try cancellationCheck()
                }
                stack.append(childIndex)
            }
        }

        let allocationReplacements = try allocations.allocatedSizeReplacements(
            nodeAt: { storedRecord(at: $0) },
            cancellationCheck: cancellationCheck
        )
        var replacementRecords: [FileTreeNodeIndex: FileNodeRecord] = [:]
        replacementRecords.reserveCapacity(allocationReplacements.count)
        var changedRecordIndices = Set<FileTreeNodeIndex>()
        changedRecordIndices.reserveCapacity(allocationReplacements.count)
        var affectedDirectoryIndices = Set<FileTreeNodeIndex>()

        for replacement in allocationReplacements {
            try cancellationCheck()
            let source = storedRecord(at: replacement.nodeIndex)
            replacementRecords[replacement.nodeIndex] = source.replacingAllocatedSize(
                replacement.allocatedSize
            )
            changedRecordIndices.insert(replacement.nodeIndex)

            var ancestorIndex = storedParentIndex(of: replacement.nodeIndex)
            while let currentIndex = ancestorIndex, membership.contains(currentIndex) {
                try cancellationCheck()
                affectedDirectoryIndices.insert(currentIndex)
                guard currentIndex != targetIndex else { break }
                ancestorIndex = storedParentIndex(of: currentIndex)
            }
        }

        var reorderedChildren: [FileTreeNodeIndex: [FileTreeNodeIndex]] = [:]
        reorderedChildren.reserveCapacity(affectedDirectoryIndices.count)
        let affectedDirectories = orderedNodeIndices
            .filter { affectedDirectoryIndices.contains($0) }
        let repairs = try Self.repairedAffectedDirectories(
            preorder: affectedDirectories,
            isChanged: { changedRecordIndices.contains($0) },
            baseRecordAt: { nodeIndex in
                replacementRecords[nodeIndex] ?? storedRecord(at: nodeIndex)
            },
            currentChildren: { storedChildren(of: $0) },
            cancellationCheck: cancellationCheck
        )
        for repair in repairs {
            if repair.repaired != repair.source {
                replacementRecords[repair.index] = repair.repaired
                changedRecordIndices.insert(repair.index)
            }
            if repair.didReorderChildren {
                reorderedChildren[repair.index] = repair.orderedChildren
            }
        }

        if !reorderedChildren.isEmpty {
            orderedNodeIndices.removeAll(keepingCapacity: true)
            stack = [targetIndex]
            while let nodeIndex = stack.popLast() {
                if orderedNodeIndices.count.isMultiple(of: 256) {
                    try cancellationCheck()
                }
                orderedNodeIndices.append(nodeIndex)
                if let children = reorderedChildren[nodeIndex] {
                    stack.append(contentsOf: children.reversed())
                } else {
                    stack.append(contentsOf: storedChildren(of: nodeIndex).reversed())
                }
            }
        }

        let scopedRoot = replacementRecords[targetIndex]
            ?? storedRecord(at: targetIndex)
        let scope = LogicalScope(
            rootIndex: targetIndex,
            membership: membership,
            orderedNodeIndices: orderedNodeIndices,
            replacementRecords: replacementRecords,
            reorderedChildren: reorderedChildren
        )
        return FileTreeStore(
            rootID: targetID,
            nodeRecords: nodeRecords,
            topologyArena: topologyArena,
            aggregateStats: statsAccumulator.stats(root: scopedRoot),
            summarizedAllocations: allocations.summaries,
            overlay: overlay,
            logicalScope: scope,
            backingStorageID: backingStorageID,
            sharedAllocationIndex: sharedAllocationIndex
        )
    }

    nonisolated func subtree(
        rootedAt targetID: String,
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeStore? {
        try cancellationCheck()
        guard let targetIndex = nodeIndex(id: targetID) else { return nil }
        return try compactedSubtree(
            rootedAt: targetIndex,
            excludingSubtreesAt: [],
            cancellationCheck: cancellationCheck
        )
    }

    // Keep this phase out of the large compaction routine; inlining it
    // measurably regresses logical-scope removal throughput in Release builds.
    @inline(never)
    private nonisolated static func finalizeCompactedSubtree(
        nodes: inout [FileNodeRecord],
        affectedNodeIndices: [FileTreeNodeIndex],
        changedNodeIndices: [FileTreeNodeIndex] = [],
        childSpans: [FileTreeChildSpan],
        childIndices: inout [FileTreeNodeIndex],
        orderedNodeIndices: inout [FileTreeNodeIndex],
        statsAccumulator: inout ScanAggregateStats.Accumulator,
        cancellationCheck: () throws -> Void
    ) throws {
        var didReorderChildren = false
        if !affectedNodeIndices.isEmpty {
            var affectedNodeIndexSet = Set(affectedNodeIndices)
            affectedNodeIndexSet.formUnion(changedNodeIndices)
            let repairs = try Self.repairedAffectedDirectories(
                preorder: affectedNodeIndices,
                isChanged: { affectedNodeIndexSet.contains($0) },
                baseRecordAt: { nodes[Int($0.rawValue)] },
                currentChildren: { nodeIndex in
                    let span = childSpans[Int(nodeIndex.rawValue)]
                    let start = Int(span.start)
                    return childIndices[start..<start + Int(span.count)]
                },
                cancellationCheck: cancellationCheck
            )
            for repair in repairs {
                let offset = Int(repair.index.rawValue)
                nodes[offset] = repair.repaired
                statsAccumulator.replaceAccessibility(from: repair.source, to: repair.repaired)
                let span = childSpans[offset]
                let start = Int(span.start)
                if repair.didReorderChildren {
                    childIndices.replaceSubrange(
                        start..<start + Int(span.count),
                        with: repair.orderedChildren
                    )
                    didReorderChildren = true
                }
            }
        }

        if didReorderChildren {
            orderedNodeIndices = try FileTreeTopologyArena.preorderNodeIndices(
                rootIndex: FileTreeNodeIndex(rawValue: 0),
                childSpans: childSpans,
                childIndices: childIndices,
                capacity: nodes.count,
                cancellationCheck: cancellationCheck
            )
        }
        try cancellationCheck()
    }

    private nonisolated static func finalizedCompactedStore(
        nodes: inout [FileNodeRecord],
        nodeIDIndex: FileTreeNodeIDTable? = nil,
        parentRawIndices: [UInt32],
        orderedNodeIndices: inout [FileTreeNodeIndex],
        affectedNodeIndices: [FileTreeNodeIndex],
        changedNodeIndices: [FileTreeNodeIndex] = [],
        statsAccumulator: inout ScanAggregateStats.Accumulator,
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeStore {
        var childSpans = Array(repeating: FileTreeChildSpan(), count: nodes.count)
        for (offset, parentRawIndex) in parentRawIndices.enumerated() {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            if parentRawIndex != UInt32.max {
                childSpans[Int(parentRawIndex)].count += 1
            }
        }

        var childCount = 0
        for offset in childSpans.indices {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            childSpans[offset].start = UInt32(childCount)
            childCount += Int(childSpans[offset].count)
        }

        var nextChildRawOffset = childSpans.map(\.start)
        var childIndices = Array(
            repeating: FileTreeNodeIndex(rawValue: 0),
            count: childCount
        )
        for (offset, parentRawIndex) in parentRawIndices.enumerated()
        where parentRawIndex != UInt32.max {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let parentOffset = Int(parentRawIndex)
            childIndices[Int(nextChildRawOffset[parentOffset])] = FileTreeNodeIndex(
                rawValue: UInt32(offset)
            )
            nextChildRawOffset[parentOffset] += 1
        }

        try finalizeCompactedSubtree(
            nodes: &nodes,
            affectedNodeIndices: affectedNodeIndices,
            changedNodeIndices: changedNodeIndices,
            childSpans: childSpans,
            childIndices: &childIndices,
            orderedNodeIndices: &orderedNodeIndices,
            statsAccumulator: &statsAccumulator,
            cancellationCheck: cancellationCheck
        )
        return FileTreeStore(
            verifiedRootIndex: FileTreeNodeIndex(rawValue: 0),
            nodes: nodes,
            nodeIDIndex: nodeIDIndex,
            parentRawIndices: parentRawIndices,
            childSpans: childSpans,
            childIndices: childIndices,
            orderedNodeIndices: orderedNodeIndices,
            aggregateStats: statsAccumulator.stats(root: nodes[0])
        )
    }

    private nonisolated func compactedSubtree(
        rootedAt targetIndex: FileTreeNodeIndex,
        excludingSubtreesAt excludedRootIndices: [FileTreeNodeIndex],
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeStore {
        let excludesSubtrees = !excludedRootIndices.isEmpty
        var excludedMembership: NodeMembership?
        var affectedAncestorMembership: NodeMembership?
        var affectedAncestorCount = 0
        if excludesSubtrees {
            var excluded = NodeMembership(nodeCapacity: nodeIndexUpperBound)
            var affected = NodeMembership(nodeCapacity: nodeIndexUpperBound)
            for excludedRootIndex in excludedRootIndices {
                excluded.insert(excludedRootIndex)
                var cursor = storedParentIndex(of: excludedRootIndex)
                while let ancestorIndex = cursor {
                    try cancellationCheck()
                    if affected.insert(ancestorIndex) {
                        affectedAncestorCount += 1
                    }
                    guard ancestorIndex != targetIndex else { break }
                    cursor = storedParentIndex(of: ancestorIndex)
                }
            }
            excludedMembership = excluded
            affectedAncestorMembership = affected
        }

        var scopedNodes: [FileNodeRecord] = []
        var parentRawIndices: [UInt32] = []
        var orderedNodeIndices: [FileTreeNodeIndex] = []
        var affectedScopedIndices: [FileTreeNodeIndex] = []
        var statsAccumulator = ScanAggregateStats.Accumulator()
        var allocations = SharedAllocationDeduplicator.Rebalancer()
        var stack = [(sourceIndex: targetIndex, scopedParentRawIndex: UInt32.max)]
        affectedScopedIndices.reserveCapacity(affectedAncestorCount)

        while let entry = stack.popLast() {
            if scopedNodes.count.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let sourceIndex = entry.sourceIndex
            if excludedMembership?.contains(sourceIndex) == true {
                continue
            }
            let scopedIndex = FileTreeNodeIndex(rawValue: UInt32(scopedNodes.count))
            let node = storedRecord(at: sourceIndex)
            let sourceChildren = storedChildren(of: sourceIndex)
            scopedNodes.append(node)
            parentRawIndices.append(entry.scopedParentRawIndex)
            orderedNodeIndices.append(scopedIndex)
            if affectedAncestorMembership?.contains(sourceIndex) == true {
                affectedScopedIndices.append(scopedIndex)
            }
            statsAccumulator.include(node, hasMaterializedChildren: !sourceChildren.isEmpty)
            allocations.include(node, at: scopedIndex, summaries: summarizedAllocations)
            for (childOffset, childIndex) in sourceChildren.reversed().enumerated() {
                if childOffset.isMultiple(of: 256) {
                    try cancellationCheck()
                }
                stack.append((
                    sourceIndex: childIndex,
                    scopedParentRawIndex: scopedIndex.rawValue
                ))
            }
        }

        let scopedStore = try Self.finalizedCompactedStore(
            nodes: &scopedNodes,
            parentRawIndices: parentRawIndices,
            orderedNodeIndices: &orderedNodeIndices,
            affectedNodeIndices: affectedScopedIndices,
            statsAccumulator: &statsAccumulator,
            cancellationCheck: cancellationCheck
        )
        return try allocations.rebalancedStore(scopedStore, cancellationCheck: cancellationCheck)
    }

    private nonisolated static func sanitizedTopology(
        rootID: String,
        nodesByID inputNodesByID: [String: FileNodeRecord],
        childIDsByID inputChildIDsByID: [String: [String]]
    ) -> SanitizedTopology {
        guard let root = inputNodesByID[rootID] else {
            preconditionFailure("FileTreeStore root is missing from its nodes.")
        }

        var nodesByID = [rootID: root]
        var childIDsByID: [String: [String]] = [:]
        var orderedNodeIDs: [String] = []
        var materializedDirectoryIDs = Set<String>()
        var visited: Set<String> = [rootID]
        var stack = [rootID]

        while let parentID = stack.popLast() {
            orderedNodeIDs.append(parentID)
            guard let childIDs = inputChildIDsByID[parentID] else { continue }
            if inputNodesByID[parentID]?.isDirectory == true {
                materializedDirectoryIDs.insert(parentID)
            }
            guard !childIDs.isEmpty else { continue }

            var sanitizedChildIDs: [String] = []
            sanitizedChildIDs.reserveCapacity(childIDs.count)
            for childID in childIDs {
                guard let child = inputNodesByID[childID] else { continue }
                guard visited.insert(childID).inserted else { continue }
                nodesByID[childID] = child
                sanitizedChildIDs.append(childID)
            }

            if !sanitizedChildIDs.isEmpty {
                childIDsByID[parentID] = sanitizedChildIDs
                stack.append(contentsOf: sanitizedChildIDs.reversed())
            }
        }

        let materializedInputChildIDsByID = inputChildIDsByID.filter { !$0.value.isEmpty }
        let didDropReferences =
            nodesByID.count != inputNodesByID.count ||
            childIDsByID != materializedInputChildIDsByID

        return SanitizedTopology(
            nodesByID: nodesByID,
            childIDsByID: childIDsByID,
            orderedNodeIDs: orderedNodeIDs,
            materializedDirectoryIDs: materializedDirectoryIDs,
            didDropReferences: didDropReferences
        )
    }

    private nonisolated static func repairMaterializedDirectoryTotals(
        nodesByID: [String: FileNodeRecord],
        childIDsByID: [String: [String]],
        orderedNodeIDs: [String],
        materializedDirectoryIDs: Set<String>
    ) -> [String: FileNodeRecord] {
        guard !materializedDirectoryIDs.isEmpty else { return nodesByID }

        var repairedNodes = nodesByID
        for nodeID in orderedNodeIDs.reversed() where materializedDirectoryIDs.contains(nodeID) {
            guard let node = repairedNodes[nodeID], node.isDirectory else { continue }
            let childIDs = childIDsByID[nodeID] ?? []
            let children = childIDs.compactMap { repairedNodes[$0] }
            repairedNodes[nodeID] = repairingDirectoryRecord(node, children: children)
        }
        return repairedNodes
    }

    private nonisolated static func repairingDirectoryRecord<Children: Sequence>(
        _ node: FileNodeRecord,
        children: Children
    ) -> FileNodeRecord where Children.Element == FileNodeRecord {
        repairingDirectoryRecord(node, totals: FileNodeChildTotals(children))
    }

    private nonisolated static func repairingDirectoryRecord(
        _ node: FileNodeRecord,
        childIndices: ArraySlice<FileTreeNodeIndex>,
        nodes: [FileNodeRecord]
    ) -> FileNodeRecord {
        repairingDirectoryRecord(
            node,
            totals: FileNodeChildTotals(childIndices.lazy.map { nodes[Int($0.rawValue)] })
        )
    }

    nonisolated static func repairingDirectoryRecord(
        _ node: FileNodeRecord,
        totals: FileNodeChildTotals = FileNodeChildTotals()
    ) -> FileNodeRecord {
        node.replacingTotals(
            allocatedSize: totals.allocatedSize,
            logicalSize: totals.logicalSize,
            descendantFileCount: totals.descendantFileCount,
            childrenAreAccessible: totals.childrenAreAccessible
        )
    }
}
