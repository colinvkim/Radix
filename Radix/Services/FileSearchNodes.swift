import Foundation

/// The nodes that a search covers, by their offset in the search index.
///
/// An updated tree shares the arrays of the tree it came from. Its nodes are therefore
/// those of that tree, in the order they have there, and then the changed ones. That way
/// an update leaves nearly all of the index as it is.
nonisolated struct FileSearchNodes: Sendable {
    /// The tree that the nodes before `firstChangedOffset` come from.
    let sharedTree: FileTreeStore
    let sharedNodes: [FileTreeNodeIndex]
    let changedNodes: [FileTreeNodeIndex]
    let firstChangedOffset: Int
    private let tree: FileTreeStore
    /// Shared nodes that the tree no longer has, or has among the changed ones. `nil` if
    /// the tree is not an updated one.
    private let outdatedNodes: FileTreeStore.NodeMembership?

    init(_ tree: FileTreeStore) {
        self.tree = tree
        if let (sharedTree, overlay) = tree.sharedTree {
            self.sharedTree = sharedTree
            let nodes = overlay.value.changedNodes()
            (changedNodes, outdatedNodes) = (nodes.changed, nodes.outdated)
        } else {
            sharedTree = tree
            changedNodes = []
            outdatedNodes = nil
        }
        sharedNodes = sharedTree.indexedNodeIndices()
        firstChangedOffset = FileSearchIndex.chunkCount(for: sharedNodes.count) * FileSearchIndex.chunkSize
    }

    /// Calls `body` with the records at all offsets.
    func withRecords<Value>(_ body: (FileNodeRecords) throws -> Value) rethrows -> Value {
        try sharedTree.withRecords(at: sharedNodes) { sharedRecords in
            guard !changedNodes.isEmpty else { return try body(sharedRecords) }
            return try tree.withRecords(at: changedNodes) { changedRecords in
                try changedNodes.indices.map { changedRecords[$0] }.withUnsafeBufferPointer { pointers in
                    try body(FileNodeRecords(sharedRecords, followedBy: pointers, at: firstChangedOffset))
                }
            }
        }
    }

    /// Nothing is at the offsets between the two ranges.
    var offsets: [Range<Int>] {
        [0..<sharedNodes.count, firstChangedOffset..<firstChangedOffset + changedNodes.count]
    }

    subscript(offset: Int) -> FileTreeNodeIndex {
        offset < firstChangedOffset ? sharedNodes[offset] : changedNodes[offset - firstChangedOffset]
    }

    /// Whether the node at the offset is still in the tree and is not listed again after it.
    func isCurrent(_ offset: Int) -> Bool {
        guard let outdatedNodes, offset < firstChangedOffset else { return true }
        return !outdatedNodes.contains(sharedNodes[offset])
    }

    /// The nodes at ascending offsets, in the traversal order of the tree.
    func inTraversalOrder(_ offsets: [UInt32], cancellation: ParallelCancellation) throws -> [FileTreeNodeIndex] {
        guard outdatedNodes != nil else { return offsets.map { sharedNodes[Int($0)] } }
        var isIncluded = FileTreeStore.NodeMembership(nodeCapacity: tree.nodeIndexUpperBound)
        for offset in offsets { isIncluded.insert(self[Int(offset)]) }
        let order = tree.indexedNodeIndices()
        return try ParallelWork.mapRanges(of: order.count, cancellation: cancellation) { [isIncluded] range in
            order[range].filter { isIncluded.contains($0) }
        }.flatMap { $0 }
    }
}
