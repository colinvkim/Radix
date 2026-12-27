import Foundation

/// Changes a few folders of a tree without reading the rest of it. The result is the same
/// as that of `FileTreeStore.rebuilt(with:)`.
nonisolated struct FileTreeEdit: ~Copyable {
    private let source: FileTreeStore
    private var overlay: FileTreeOverlay
    private var summaries: [String: SharedAllocationDeduplicator.Summary]
    private var statistics: ScanAggregateStats.Accumulator
    private var sharedAllocations = SharedAllocationUpdate()
    /// Nodes that may no longer be in their place among their siblings.
    private var changedNodes: [FileTreeNodeIndex] = []
    /// Folders with other children than before.
    private var changedFolders: [FileTreeNodeIndex] = []

    /// The tree must not be a logical scope.
    init(_ tree: FileTreeStore, overlay: consuming FileTreeOverlay) {
        source = tree
        self.overlay = overlay
        summaries = tree.summarizedAllocations
        statistics = ScanAggregateStats.Accumulator(tree.aggregateStats)
    }

    // MARK: - Changes

    /// Whether the nodes that the updates add are few enough to go without new arrays.
    func hasRoom(for updates: some Sequence<FileTreeFolderUpdate>) -> Bool {
        overlay.hasRoom(for: updates.reduce(0) { $0 + $1.nodeCount })
    }

    /// Returns `false` for updates that only a new tree can take, after which this edit is of no use.
    mutating func apply(
        _ updates: [FileTreeNodeIndex: FileTreeFolderUpdate],
        cancellationCheck: () throws -> Void
    ) throws -> Bool {
        let updates = updates.map { (index: $0, update: $1, depth: depth(of: $0)) }.sorted { $0.depth < $1.depth }
        for (index, update, _) in updates where !overlay.isRemoved(index) {
            switch update {
            case .subtree(let contents):
                guard let parent = overlay.parentIndex(of: index),
                      let position = overlay.children(of: parent).firstIndex(of: index) else { return false }
                try remove(index, cancellationCheck: cancellationCheck)
                let replacement = try append(contents, parent: parent, cancellationCheck: cancellationCheck)
                overlay.setChild(
                    of: parent, at: position - overlay.children(of: parent).startIndex, to: replacement
                )
                changedNodes.append(replacement)
            case .listing(let folder, let children):
                guard try list(folder, children, at: index, cancellationCheck: cancellationCheck) else { return false }
            }
        }
        return true
    }

    /// Removes nodes that are not inside one another, along with everything below them.
    mutating func removeSubtrees(at indices: [FileTreeNodeIndex], cancellationCheck: () throws -> Void) throws {
        for (parent, removed) in Dictionary(grouping: indices, by: { overlay.parentIndex(of: $0) }) {
            guard let parent else { continue }
            let removed = Set(removed)
            overlay.setChildren(of: parent, to: overlay.children(of: parent).filter { !removed.contains($0) })
            changedFolders.append(parent)
        }
        for index in indices { try remove(index, cancellationCheck: cancellationCheck) }
    }

    /// Replaces records that share no storage. The caller provides the new totals and order.
    mutating func replaceRecords(_ records: [(index: FileTreeNodeIndex, record: FileNodeRecord)]) {
        for (index, record) in records { overlay.replaceRecord(at: index, with: record) }
    }

    /// Removes and adds a file that shares no storage. One of the ordered children is `nil`
    /// for the added one.
    mutating func replaceRootLeaf(
        _ removed: FileTreeNodeIndex?,
        with added: FileNodeRecord?,
        orderedChildren: [FileTreeNodeIndex?]
    ) throws {
        if let removed { overlay.remove(removed) }
        let addedIndex = added.map { overlay.append($0, parent: overlay.rootIndex) }
        try overlay.addNodeIDs(from: source.nodeIndexUpperBound)
        setChildren(of: overlay.rootIndex, to: orderedChildren.compactMap { $0 ?? addedIndex })
    }

    mutating func setChildren(of parent: FileTreeNodeIndex, to children: [FileTreeNodeIndex]) {
        guard !overlay.children(of: parent).elementsEqual(children) else { return }
        overlay.setChildren(of: parent, to: children)
    }

    private mutating func list(
        _ folder: FileNodeRecord,
        _ children: [FileTreeFolderUpdate.Child],
        at index: FileTreeNodeIndex,
        cancellationCheck: () throws -> Void
    ) throws -> Bool {
        var kept = Set<FileTreeNodeIndex>()
        for case .existing(let child) in children {
            guard overlay.parentIndex(of: child) == index, !overlay.isRemoved(child),
                  kept.insert(child).inserted else { return false }
        }
        let previousChildren = Array(overlay.children(of: index))
        let previous = overlay.record(at: index)
        guard previous.id == folder.id, previous.isDirectory, folder.isDirectory else { return false }

        exclude(at: index, hasChildren: !previousChildren.isEmpty)
        for child in previousChildren where !kept.contains(child) {
            try remove(child, cancellationCheck: cancellationCheck)
        }
        overlay.replaceRecord(at: index, with: folder)
        statistics.include(folder, hasMaterializedChildren: !children.isEmpty)

        var currentChildren: [FileTreeNodeIndex] = []
        currentChildren.reserveCapacity(children.count)
        for child in children {
            switch child {
            case .existing(let child): currentChildren.append(child)
            case .node(let node): currentChildren.append(append(node, parent: index, summary: nil))
            case .subtree(let contents):
                currentChildren.append(try append(contents, parent: index, cancellationCheck: cancellationCheck))
            }
        }
        overlay.setChildren(of: index, to: currentChildren)
        changedNodes.append(index)
        changedNodes += currentChildren
        return true
    }

    private mutating func remove(_ root: FileTreeNodeIndex, cancellationCheck: () throws -> Void) throws {
        var stack = [root]
        while let index = stack.popLast() {
            try cancellationCheck()
            let children = overlay.children(of: index)
            exclude(at: index, hasChildren: !children.isEmpty)
            stack += children
            overlay.remove(index)
        }
    }

    /// Takes a node out of everything that covers the whole tree.
    private mutating func exclude(at index: FileTreeNodeIndex, hasChildren: Bool) {
        let folderID = overlay.withRecord(at: index) { node in
            statistics.exclude(node, hasMaterializedChildren: hasChildren)
            guard let claims = SharedAllocationClaims(of: node, in: summaries) else { return nil as String? }
            sharedAllocations.remove(node, claims)
            return node.isDirectory ? node.id : nil
        }
        if let folderID { summaries[folderID] = nil }
    }

    private mutating func append(
        _ node: FileNodeRecord,
        parent: FileTreeNodeIndex,
        summary: SharedAllocationDeduplicator.Summary?,
        childCount: Int = 0
    ) -> FileTreeNodeIndex {
        let index = overlay.append(node, parent: parent, childCount: childCount)
        statistics.include(node, hasMaterializedChildren: childCount > 0)
        if node.isDirectory, let summary { summaries[node.id] = summary }
        if let claims = SharedAllocationClaims(of: node, summary: summary) {
            sharedAllocations.add(claims, at: index)
            overlay.addSharedAllocations(of: node, summary: summary, at: index)
        }
        return index
    }

    private mutating func append(
        _ contents: FileTreeStore,
        parent: FileTreeNodeIndex,
        cancellationCheck: () throws -> Void
    ) throws -> FileTreeNodeIndex {
        guard let sourceRoot = contents.nodeIndex(id: contents.rootID) else {
            preconditionFailure("A tree always contains its root.")
        }
        var root: FileTreeNodeIndex?
        var stack = [(source: sourceRoot, parent: parent, position: 0)]
        while let entry = stack.popLast() {
            try cancellationCheck()
            guard let node = contents.node(at: entry.source) else {
                preconditionFailure("A tree contains all children of its folders.")
            }
            let children = contents.childIndices(of: entry.source)
            let index = append(
                node, parent: entry.parent,
                summary: node.isDirectory ? contents.summarizedAllocations[node.id] : nil, childCount: children.count
            )
            if root == nil { root = index } else { overlay.setChild(of: entry.parent, at: entry.position, to: index) }
            for (position, child) in children.enumerated() { stack.append((child, index, position)) }
        }
        return root!
    }

    // MARK: - Result

    /// Brings everything up to date that depends on the changes.
    consuming func updatedTree(cancellationCheck: () throws -> Void) throws -> FileTreeStore {
        try overlay.addNodeIDs(from: source.nodeIndexUpperBound)
        if sharedAllocations.hasRemovedNodes { overlay.forgetSharedAllocationsOfRemovedNodes() }
        for (index, allocatedSize) in try sharedAllocations.allocatedSizeReplacements(
            in: overlay, summaries: summaries, index: source.sharedAllocationIndex, cancellationCheck: cancellationCheck
        ) {
            overlay.replaceRecord(at: index, with: overlay.record(at: index).replacingAllocatedSize(allocatedSize))
            changedNodes.append(index)
        }
        try updateFolders(cancellationCheck: cancellationCheck)
        let root = overlay.record(at: overlay.rootIndex)
        return tree(aggregateStats: statistics.stats(root: root))
    }

    consuming func tree(aggregateStats: ScanAggregateStats) -> FileTreeStore {
        FileTreeStore(
            updating: source, with: overlay, summarizedAllocations: summaries, aggregateStats: aggregateStats
        )
    }

    /// Every folder above a change needs its totals and child order again.
    private mutating func updateFolders(cancellationCheck: () throws -> Void) throws {
        var depths: [FileTreeNodeIndex: Int] = [:]
        for folder in changedFolders + changedNodes.compactMap({ overlay.parentIndex(of: $0) }) {
            var path: [FileTreeNodeIndex] = []
            var cursor: FileTreeNodeIndex? = folder
            while let index = cursor, depths[index] == nil {
                path.append(index)
                cursor = overlay.parentIndex(of: index)
            }
            var depth = cursor.map { depths[$0]! + 1 } ?? 0
            for index in path.reversed() {
                depths[index] = depth
                depth += 1
            }
        }
        let isChanged = Set(changedNodes)
        for (index, _) in depths.sorted(by: { $0.value > $1.value }) {
            try cancellationCheck()
            let folder = overlay.record(at: index)
            guard folder.isDirectory else { continue }
            let children = Array(overlay.children(of: index))
            let orderedChildren = try FileTreeStore.restoringDisplayOrderAfterChanges(
                children,
                isChanged: { isChanged.contains($0) || depths[$0] != nil },
                nodeAt: { overlay.record(at: $0) },
                cancellationCheck: cancellationCheck
            )
            var totals = FileNodeChildTotals()
            for child in children { overlay.withRecord(at: child) { totals.add($0) } }
            let updated = FileTreeStore.repairingDirectoryRecord(folder, totals: totals)
            statistics.replaceAccessibility(from: folder, to: updated)
            overlay.replaceRecord(at: index, with: updated)
            if orderedChildren != children { overlay.setChildren(of: index, to: orderedChildren) }
        }
    }

    private func depth(of index: FileTreeNodeIndex) -> Int {
        var depth = 0
        var cursor = overlay.parentIndex(of: index)
        while let parent = cursor {
            depth += 1
            cursor = overlay.parentIndex(of: parent)
        }
        return depth
    }
}

private nonisolated extension FileTreeFolderUpdate {
    /// How many nodes the update comes with.
    var nodeCount: Int {
        switch self {
        case .subtree(let contents): contents.nodeCount
        case .listing(_, let children):
            children.reduce(0) { count, child in
                switch child {
                case .existing, .node: count + 1
                case .subtree(let contents): count + contents.nodeCount
                }
            }
        }
    }
}
