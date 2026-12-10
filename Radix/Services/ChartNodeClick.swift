nonisolated enum ChartNodeClick: Equatable {
    case clearSelection
    case select(FileNodeRecord.ID)
    case zoom(FileNodeRecord.ID)

    /// Returns nil when the click does nothing.
    static func resolve(
        nodeID: FileNodeRecord.ID?,
        clickCount: Int,
        discardPileOverlay: DiscardPileVisualizationOverlay,
        treeStore: some DiskMapTreeReading
    ) -> ChartNodeClick? {
        guard let nodeID, !DiskMapFreeSpaceVisualization.isFreeSpaceNodeID(nodeID) else {
            return clickCount == 1 ? .clearSelection : nil
        }
        guard !discardPileOverlay.isMovingToTrash(nodeID) else { return nil }
        if clickCount >= 2, treeStore.node(id: nodeID)?.isDirectory == true {
            return .zoom(nodeID)
        }
        return .select(nodeID)
    }
}
