import Foundation

/// What a treemap needs to know to lay out its tiles.
nonisolated protocol TreemapTreeReading: Sendable {
    func node(id: String?) -> FileNodeRecord?
    func children(
        of id: String?,
        cancellationCheck: () throws -> Void
    ) throws -> [FileNodeRecord]
}

nonisolated protocol DiskMapTreeReading: TreemapTreeReading {
    var rootID: String { get }

    func parentID(of id: String?) -> String?
    func children(of id: String?) -> [FileNodeRecord]
    func path(to id: String?) -> [FileNodeRecord]
    /// The first node above each of `nodeIDs` that is in `containerIDs`. Nodes in
    /// `excludedIDs` don't count as one of `nodeIDs`.
    func nearestContainerIDs(
        of nodeIDs: Set<String>, excluding excludedIDs: Set<String>, in containerIDs: Set<String>
    ) -> Set<String>
}

extension FileTreeStore: DiskMapTreeReading {
    nonisolated func nearestContainerIDs(
        of nodeIDs: Set<String>, excluding excludedIDs: Set<String>, in containerIDs: Set<String>
    ) -> Set<String> {
        nearestContainers(of: nodeIDs, excluding: excludedIDs, in: containerIDs).nodeIDs
    }
}

struct DiskMapVisualizationInput: Sendable {
    let rootNode: FileNodeRecord
    let treeStore: DiskMapTreeStore
    let treeContentID: UUID
    let layoutIDComponent: String
}

/// A read-only visualization facade over the scan tree. Volume-capacity nodes
/// are overlaid here instead of rebuilding every node and edge in a large scan.
nonisolated struct DiskMapTreeStore: DiskMapTreeReading {
    private struct VolumeCapacityOverlay: Sendable {
        let visualRootID: String
        let freeSpaceNode: FileNodeRecord
        /// Space in use that no item of the scan accounts for, if any.
        let unlistedSpaceNode: FileNodeRecord?
        let capacity: VolumeCapacitySnapshot

        /// What is drawn beside the volume's contents, so that together they are as large as
        /// the volume.
        var nodes: [FileNodeRecord] { (unlistedSpaceNode.map { [$0] } ?? []) + [freeSpaceNode] }
    }

    private let base: FileTreeStore
    private let volumeCapacityOverlay: VolumeCapacityOverlay?

    init(_ base: FileTreeStore) {
        self.base = base
        volumeCapacityOverlay = nil
    }

    fileprivate init(
        base: FileTreeStore,
        visualRootID: String,
        freeSpaceNode: FileNodeRecord,
        unlistedSpaceNode: FileNodeRecord?,
        capacity: VolumeCapacitySnapshot
    ) {
        self.base = base
        volumeCapacityOverlay = VolumeCapacityOverlay(
            visualRootID: visualRootID,
            freeSpaceNode: freeSpaceNode,
            unlistedSpaceNode: unlistedSpaceNode,
            capacity: capacity
        )
    }

    /// The free space this map shows beside the volume's contents, if any.
    var freeSpaceNode: FileNodeRecord? { volumeCapacityOverlay?.freeSpaceNode }

    func freeSpaceDetail(for nodeID: String) -> String? {
        guard let overlay = volumeCapacityOverlay, nodeID == overlay.freeSpaceNode.id else { return nil }
        let detail = String(localized: "Free space at scan time", comment: "Disk map detail for free space recorded in a volume scan.")
        guard let bytes = overlay.capacity.estimatedReclaimableCapacity else { return detail }
        let estimate = String(localized: "About \(RadixFormatters.size(bytes)) reclaimable", comment: "Estimated additional disk space macOS could reclaim at scan time.")
        return detail + "\n" + estimate
    }

    /// The volume's capacity, if `nodeID` is the root that holds its contents and the free space.
    func capacity(ofVisualRoot nodeID: String) -> VolumeCapacitySnapshot? {
        guard let overlay = volumeCapacityOverlay, nodeID == overlay.visualRootID else { return nil }
        return overlay.capacity
    }

    var contentID: UUID { base.contentID }

    var rootID: String {
        volumeCapacityOverlay?.visualRootID ?? base.rootID
    }

    var root: FileNodeRecord {
        guard let volumeCapacityOverlay else { return base.root }
        return visualRoot(of: volumeCapacityOverlay)
    }

    func node(id: String?) -> FileNodeRecord? {
        guard let id else { return nil }
        if id == volumeCapacityOverlay?.visualRootID {
            return root
        }
        return volumeCapacityOverlay?.nodes.first { $0.id == id } ?? base.node(id: id)
    }

    func parentID(of id: String?) -> String? {
        guard let id else { return nil }
        if id == volumeCapacityOverlay?.visualRootID {
            return nil
        }
        if let volumeCapacityOverlay,
           id == base.rootID || volumeCapacityOverlay.nodes.contains(where: { $0.id == id }) {
            return volumeCapacityOverlay.visualRootID
        }
        return base.parentID(of: id)
    }

    /// The parent that `children(of:)` lists the item under.
    func displayedParentID(of id: String) -> String? {
        guard let parentID = base.parentID(of: id) else { return nil }
        guard let volumeCapacityOverlay, parentID == base.rootID else { return parentID }
        return volumeCapacityOverlay.visualRootID
    }

    /// Whether `children(of:)` lists the item under this parent.
    func isChild(_ id: String, of parentID: String) -> Bool {
        guard let actualParentID = base.parentID(of: id) else { return false }
        return actualParentID == parentID
            || (parentID == volumeCapacityOverlay?.visualRootID && actualParentID == base.rootID)
    }

    func nearestContainerIDs(
        of nodeIDs: Set<String>, excluding excludedIDs: Set<String>, in containerIDs: Set<String>
    ) -> Set<String> {
        var (found, areMissing) = base.nearestContainers(of: nodeIDs, excluding: excludedIDs, in: containerIDs)
        if let volumeCapacityOverlay, containerIDs.contains(volumeCapacityOverlay.visualRootID) {
            // The visual root is above the scan's root and the space beside it.
            if areMissing || volumeCapacityOverlay.nodes.contains(where: {
                nodeIDs.contains($0.id) && !excludedIDs.contains($0.id)
            }) {
                found.insert(volumeCapacityOverlay.visualRootID)
            }
        }
        return found
    }

    func parent(of id: String?) -> FileNodeRecord? {
        node(id: parentID(of: id))
    }

    func children(of id: String?) -> [FileNodeRecord] {
        (try? children(of: id, cancellationCheck: {})) ?? []
    }

    func children(
        of id: String?,
        cancellationCheck: () throws -> Void
    ) throws -> [FileNodeRecord] {
        let resolvedID = id ?? rootID
        guard let volumeCapacityOverlay,
              resolvedID == volumeCapacityOverlay.visualRootID else {
            return try base.children(of: resolvedID, cancellationCheck: cancellationCheck)
        }
        // The volume's contents and its free space share one ring. A ring holding only
        // the volume would repeat what the workspace already says.
        return try base.children(of: base.rootID, cancellationCheck: cancellationCheck)
            + volumeCapacityOverlay.nodes
    }

    func path(to id: String?) -> [FileNodeRecord] {
        guard let id,
              let volumeCapacityOverlay else {
            return base.path(to: id)
        }
        if id == volumeCapacityOverlay.visualRootID {
            return [root]
        }
        if let node = volumeCapacityOverlay.nodes.first(where: { $0.id == id }) {
            return [root, node]
        }
        guard base.node(id: id) != nil else { return [root] }
        return [root] + base.path(to: id)
    }

    private func visualRoot(of overlay: VolumeCapacityOverlay) -> FileNodeRecord {
        let baseRoot = base.root
        return FileNodeRecord.directory(
            id: overlay.visualRootID,
            url: baseRoot.url,
            name: baseRoot.name,
            children: [baseRoot] + overlay.nodes,
            lastModified: baseRoot.lastModified,
            isPackage: baseRoot.isPackage,
            isAccessible: baseRoot.isSelfAccessible
        )
    }
}

enum DiskMapFreeSpaceVisualization {
    private nonisolated static let visualRootSuffix = "\u{0}radix-volume-capacity"
    private nonisolated static let freeSpaceSuffix = "\u{0}radix-free-space"
    private nonisolated static let unlistedSpaceSuffix = "\u{0}radix-unlisted-space"
    private nonisolated static let disabledLayoutComponent = "free-space:0"

    nonisolated static func input(
        snapshot: ScanSnapshot,
        focusNode: FileNodeRecord,
        showFreeSpace: Bool
    ) -> DiskMapVisualizationInput {
        guard showFreeSpace,
              snapshot.target.kind == .volume,
              focusNode.id == snapshot.root.id,
              let capacity = snapshot.volumeCapacity,
              capacity.availableCapacity > 0,
              snapshot.overlappingAllocatedBytes == nil,
              hasRoomForContents(of: snapshot.root, in: capacity) else {
            return DiskMapVisualizationInput(
                rootNode: focusNode,
                treeStore: DiskMapTreeStore(snapshot.treeStore),
                treeContentID: snapshot.treeStore.contentID,
                layoutIDComponent: disabledLayoutComponent
            )
        }

        let root = snapshot.root
        let freeSpace = capacity.availableCapacity
        let visualRootID = visualRootID(for: root.id)
        let freeSpaceNode = capacityNode(
            id: root.id + freeSpaceSuffix,
            name: String(localized: "Free Space", comment: "Disk map category for available volume capacity."),
            size: freeSpace,
            of: root
        )
        // Items that were removed after the scan leave a gap, and so does a small difference
        // between the scan and what the volume reports.
        let unlistedSpace = capacity.usedCapacity - root.allocatedSize
        let unlistedSpaceNode = unlistedSpace > 0
            ? capacityNode(
                id: root.id + unlistedSpaceSuffix,
                name: VolumeCapacityAccounting.remainderName(
                    hasActiveExclusions: snapshot.scanOptions?.exclusionPatterns.isEmpty == false
                ),
                size: unlistedSpace,
                of: root
            )
            : nil
        let treeStore = DiskMapTreeStore(
            base: snapshot.treeStore,
            visualRootID: visualRootID,
            freeSpaceNode: freeSpaceNode,
            unlistedSpaceNode: unlistedSpaceNode,
            capacity: capacity
        )

        return DiskMapVisualizationInput(
            rootNode: treeStore.root,
            treeStore: treeStore,
            treeContentID: snapshot.treeStore.contentID,
            layoutIDComponent: "free-space:\(freeSpace)/\(capacity.totalCapacity)"
        )
    }

    /// The contents can add up to slightly more than the volume says is in use. Nobody sees that on
    /// a large volume, but on a small one it would shrink the free space.
    private nonisolated static func hasRoomForContents(
        of root: FileNodeRecord, in capacity: VolumeCapacitySnapshot
    ) -> Bool {
        root.allocatedSize - capacity.usedCapacity <= capacity.totalCapacity / 100
    }

    nonisolated static func isFreeSpaceNodeID(_ nodeID: String?) -> Bool {
        nodeID?.hasSuffix(freeSpaceSuffix) == true
    }

    /// Whether the map shows this space of a volume without an item that can be opened or selected.
    nonisolated static func isCapacityNodeID(_ nodeID: String?) -> Bool {
        isFreeSpaceNodeID(nodeID) || isUnlistedSpaceNodeID(nodeID)
    }

    nonisolated static func isUnlistedSpaceNodeID(_ nodeID: String?) -> Bool {
        nodeID?.hasSuffix(unlistedSpaceSuffix) == true
    }

    nonisolated static func isFreeSpace(_ node: FileNodeRecord) -> Bool {
        node.isSynthetic && isFreeSpaceNodeID(node.id)
    }

    /// Whether this is space of the volume beside its contents, which never counts as an item.
    nonisolated static func isCapacity(_ node: FileNodeRecord) -> Bool {
        node.isSynthetic && isCapacityNodeID(node.id)
    }

    private nonisolated static func visualRootID(for rootID: String) -> String {
        rootID + visualRootSuffix
    }

    private nonisolated static func capacityNode(
        id: String, name: String, size: Int64, of root: FileNodeRecord
    ) -> FileNodeRecord {
        FileNodeRecord(
            id: id,
            url: root.url,
            name: name,
            isDirectory: false,
            isSymbolicLink: false,
            allocatedSize: size,
            logicalSize: size,
            descendantFileCount: 0,
            lastModified: nil,
            isPackage: false,
            isAccessible: true,
            isSelfAccessible: true,
            isSynthetic: true,
            isAutoSummarized: false
        )
    }
}
