import Foundation

nonisolated enum VolumeCapacityAccounting {
    private static let unattributedSuffix = "#system-unattributed"
    private static let excludedRemainderName = "Excluded & Unattributed"
    private static let minimumNewRemainder: Int64 = 64 * 1_024 * 1_024

    static func overlappingAllocatedBytes(
        in treeStore: FileTreeStore,
        capacity: VolumeCapacitySnapshot?
    ) -> Int64? {
        guard let capacity else { return nil }
        let overlap = treeStore.root.allocatedSize - capacity.usedCapacity
        return overlap >= minimumNewRemainder ? overlap : nil
    }

    /// Replaces the warning about overlapping allocations, which depends on both the tree
    /// and the capacity. One about access to the root itself is kept.
    static func updatedWarnings(
        _ warnings: [ScanWarning],
        in treeStore: FileTreeStore,
        target: ScanTarget,
        capacity: VolumeCapacitySnapshot?
    ) -> [ScanWarning] {
        guard target.kind == .volume else { return warnings }
        var warnings = warnings.filter { $0.path != target.id || $0.affectsCoverage }
        if let overlappingBytes = overlappingAllocatedBytes(in: treeStore, capacity: capacity) {
            warnings.append(ScanWarningFactory.makeAllocationOverlapWarning(
                for: target.url, overlappingBytes: overlappingBytes
            ))
        }
        return warnings
    }

    static func reconciledStore(
        _ treeStore: FileTreeStore,
        target: ScanTarget,
        capacity: VolumeCapacitySnapshot?,
        hasActiveExclusions: Bool
    ) -> FileTreeStore {
        guard target.kind == .volume, let capacity else { return treeStore }

        let root = treeStore.root
        let currentRootChildren = treeStore.children(of: root.id)
        let existingRemainder = currentRootChildren.first(where: isUnattributedNode)
        let ordinaryChildren = currentRootChildren.filter { !isUnattributedNode($0) }
        let scannedRoot = rebuiltRoot(root, children: ordinaryChildren)
        let missingBytes = max(capacity.usedCapacity - scannedRoot.allocatedSize, 0)
        let shouldIncludeRemainder = missingBytes >= minimumNewRemainder || existingRemainder != nil

        guard shouldIncludeRemainder, missingBytes > 0 else {
            let reconciledStats = adjustedStats(
                treeStore.aggregateStats,
                root: scannedRoot,
                removing: existingRemainder,
                adding: nil
            )
            if let existingRemainder,
               let updatedStore = treeStore.replacingRootLeaf(
                    removing: existingRemainder.id,
                    adding: nil,
                    root: scannedRoot,
                    orderedChildIDs: ordinaryChildren.map(\.id),
                    aggregateStats: reconciledStats
               ) {
                return updatedStore
            }
            if existingRemainder == nil,
               let updatedStore = treeStore.replacingRecordsPreservingTopology(
                    [scannedRoot],
                    orderedChildIDs: ordinaryChildren.map(\.id),
                    of: root.id,
                    aggregateStats: reconciledStats
               ) {
                return updatedStore
            }
            return rebuiltStore(
                treeStore,
                root: scannedRoot,
                children: ordinaryChildren,
                removing: existingRemainder,
                adding: nil
            )
        }

        let unattributedNode = FileNodeRecord(
            id: existingRemainder?.id ?? root.id + "\0" + unattributedSuffix,
            url: target.url,
            name: remainderName(hasActiveExclusions: hasActiveExclusions),
            isDirectory: false,
            isSymbolicLink: false,
            allocatedSize: missingBytes,
            logicalSize: 0,
            descendantFileCount: 0,
            lastModified: nil,
            isPackage: false,
            isAccessible: true,
            isSelfAccessible: true,
            isSynthetic: true,
            isAutoSummarized: false
        )
        let rootChildren = FileTreeStore.sortedChildren(ordinaryChildren + [unattributedNode])
        let reconciledRoot = rebuiltRoot(root, children: rootChildren)
        let reconciledStats = adjustedStats(
            treeStore.aggregateStats,
            root: reconciledRoot,
            removing: existingRemainder,
            adding: unattributedNode
        )
        if existingRemainder != nil {
            if let updatedStore = treeStore.replacingRecordsPreservingTopology(
                [reconciledRoot, unattributedNode],
                orderedChildIDs: rootChildren.map(\.id),
                of: root.id,
                aggregateStats: reconciledStats
            ) {
                return updatedStore
            }
        }
        if let updatedStore = treeStore.replacingRootLeaf(
            removing: existingRemainder?.id,
            adding: unattributedNode,
            root: reconciledRoot,
            orderedChildIDs: rootChildren.map(\.id),
            aggregateStats: reconciledStats
        ) {
            return updatedStore
        }
        return rebuiltStore(
            treeStore,
            root: reconciledRoot,
            children: rootChildren,
            removing: existingRemainder,
            adding: unattributedNode
        )
    }

    static func remainderName(hasActiveExclusions: Bool) -> String {
        hasActiveExclusions ? excludedRemainderName : "System & Unattributed"
    }

    static func hasActiveExclusions(in treeStore: FileTreeStore) -> Bool {
        treeStore.children(of: treeStore.rootID).contains {
            isUnattributedNode($0) && $0.name == excludedRemainderName
        }
    }

    static func hasUnattributedRemainder(in treeStore: FileTreeStore) -> Bool {
        treeStore.children(of: treeStore.rootID).contains(where: isUnattributedNode)
    }

    private static func isUnattributedNode(_ node: FileNodeRecord) -> Bool {
        node.isSynthetic && node.id.hasSuffix(unattributedSuffix)
    }

    private static func adjustedStats(
        _ existing: ScanAggregateStats,
        root: FileNodeRecord,
        removing removedLeaf: FileNodeRecord?,
        adding addedLeaf: FileNodeRecord?
    ) -> ScanAggregateStats {
        var accessibleItemCount = existing.accessibleItemCount
        var inaccessibleItemCount = existing.inaccessibleItemCount
        if let removedLeaf {
            if removedLeaf.isAccessible {
                accessibleItemCount -= 1
            } else {
                inaccessibleItemCount -= 1
            }
        }
        if let addedLeaf {
            if addedLeaf.isAccessible {
                accessibleItemCount += 1
            } else {
                inaccessibleItemCount += 1
            }
        }
        return ScanAggregateStats(
            totalAllocatedSize: root.allocatedSize,
            totalLogicalSize: root.logicalSize,
            fileCount: existing.fileCount,
            directoryCount: existing.directoryCount,
            accessibleItemCount: accessibleItemCount,
            inaccessibleItemCount: inaccessibleItemCount
        )
    }

    private static func rebuiltStore(
        _ treeStore: FileTreeStore,
        root: FileNodeRecord,
        children: [FileNodeRecord],
        removing removedLeaf: FileNodeRecord?,
        adding addedLeaf: FileNodeRecord?
    ) -> FileTreeStore {
        var nodesByID = treeStore.nodesByID
        var childIDsByID = treeStore.childIDsByID
        if let removedLeaf {
            nodesByID.removeValue(forKey: removedLeaf.id)
            childIDsByID.removeValue(forKey: removedLeaf.id)
        }
        nodesByID[root.id] = root
        if let addedLeaf {
            nodesByID[addedLeaf.id] = addedLeaf
        }
        childIDsByID[root.id] = children.map(\.id)
        return FileTreeStore(
            rootID: treeStore.rootID,
            nodesByID: nodesByID,
            childIDsByID: childIDsByID
        )
    }

    private static func rebuiltRoot(
        _ root: FileNodeRecord,
        children: [FileNodeRecord]
    ) -> FileNodeRecord {
        FileNodeRecord.directory(
            id: root.id,
            url: root.explicitURL,
            name: root.name,
            children: children,
            lastModified: root.lastModified,
            fileIdentity: root.fileIdentity,
            linkCount: root.linkCount,
            isPackage: root.isPackage,
            isAccessible: root.isSelfAccessible
        )
    }
}
