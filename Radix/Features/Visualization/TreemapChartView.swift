import Combine
import SwiftUI

struct TreemapChartView: View {
    let rootNode: FileNodeRecord
    let parentNode: FileNodeRecord?
    let treeStore: DiskMapTreeStore
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    let selectedNodeID: String?
    let link: DiskMapLink
    let depthLimit: Int
    let layoutID: String
    let discardPileRootNodeIDs: Set<FileNodeRecord.ID>
    let movingToTrashRootNodeIDs: Set<FileNodeRecord.ID>
    let onSelect: (String?) -> Void
    let onQuickLook: () -> Bool
    let onZoom: (String) -> Void
    let onNavigateToParent: () -> Void
    let fileDragController: FileDragController
    let onDiscardPileDragActiveChange: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var chartModel: TreemapChartModel
    @State private var isHoveringHeader = false
    @State private var latestSize = TreemapLatestSize()
    private var viewport = ChartViewportState()
    @State private var layoutRetryGeneration = 0

    init(
        rootNode: FileNodeRecord,
        parentNode: FileNodeRecord?,
        treeStore: DiskMapTreeStore,
        focusedWorkspaceTarget: FocusState<WorkspaceFocusTarget?>.Binding,
        selectedNodeID: String?,
        link: DiskMapLink,
        depthLimit: Int,
        layoutID: String,
        discardPileRootNodeIDs: Set<FileNodeRecord.ID>,
        movingToTrashRootNodeIDs: Set<FileNodeRecord.ID>,
        onSelect: @escaping (String?) -> Void,
        onQuickLook: @escaping () -> Bool,
        onZoom: @escaping (String) -> Void,
        onNavigateToParent: @escaping () -> Void,
        fileDragController: FileDragController,
        onDiscardPileDragActiveChange: @escaping (Bool) -> Void,
        chartModel: @autoclosure @escaping () -> TreemapChartModel = TreemapChartModel()
    ) {
        self.rootNode = rootNode
        self.parentNode = parentNode
        self.treeStore = treeStore
        self._focusedWorkspaceTarget = focusedWorkspaceTarget
        self.selectedNodeID = selectedNodeID
        self.link = link
        self.depthLimit = depthLimit
        self.layoutID = layoutID
        self.discardPileRootNodeIDs = discardPileRootNodeIDs
        self.movingToTrashRootNodeIDs = movingToTrashRootNodeIDs
        self.onSelect = onSelect
        self.onQuickLook = onQuickLook
        self.onZoom = onZoom
        self.onNavigateToParent = onNavigateToParent
        self.fileDragController = fileDragController
        self.onDiscardPileDragActiveChange = onDiscardPileDragActiveChange
        _chartModel = StateObject(wrappedValue: chartModel())
    }

    private var folderReadout: DiskMapReadout {
        .folder(rootNode, in: treeStore)
    }

    /// The item under the pointer.
    private var hoveredItemReadout: DiskMapReadout? {
        guard layoutPresentationState.canUseRenderedLayout,
              let segment = chartModel.hoveredSegment else { return nil }
        if let nodeID = segment.nodeID, let node = treeStore.node(id: nodeID) {
            return itemReadout(for: node)
        }
        var readout = DiskMapReadout.smallerItems(
            label: segment.label,
            size: segment.totalSize,
            count: segment.groupedItemCount ?? 0,
            discardPileRole: discardPileOverlay.role(for: nil, aggregateContainerNodeID: segment.containerNodeID)
        )
        readout.location = location(inContainer: segment.containerNodeID)
        return readout
    }

    /// Only spoken. On screen the list and the inspector already show the selection.
    private var selectedItemReadout: DiskMapReadout? {
        guard let node = chartModel.selectedSegment(nodeID: selectedNodeID)?.nodeID.flatMap({ treeStore.node(id: $0) })
        else { return nil }
        return itemReadout(for: node)
    }

    private func itemReadout(for node: FileNodeRecord) -> DiskMapReadout {
        var readout = DiskMapReadout.item(
            node,
            inFolder: rootNode,
            treeStore: treeStore,
            discardPileRole: discardPileOverlay.role(for: node.id)
        )
        readout.location = treeStore.isChild(node.id, of: rootNode.id)
            ? nil
            : location(inContainer: treeStore.parentID(of: node.id))
        return readout
    }

    private func location(inContainer containerID: String?) -> String? {
        DiskMapReadout.location(inContainer: containerID, openFolderID: rootNode.id, treeStore: treeStore)
    }

    private var discardPileOverlay: DiscardPileVisualizationOverlay {
        chartModel.discardPileOverlay(
            queuedRootNodeIDs: discardPileRootNodeIDs,
            movingToTrashRootNodeIDs: movingToTrashRootNodeIDs,
            treeStore: treeStore
        )
    }

    var body: some View {
        // These don't depend on the size, so a resize doesn't format them again.
        let folderReadout = self.folderReadout
        let accessibilityValue = (hoveredItemReadout ?? selectedItemReadout ?? folderReadout).accessibilityDescription

        return GeometryReader { geometry in
            let tileLayout = TreemapFolderTileLayout(size: geometry.size)
            let baseChartFrame = tileLayout.content
            let _ = latestSize.value = baseChartFrame.size
            let viewportContentFrame = viewportContentFrame(in: baseChartFrame)
            let layoutTaskID = TreemapLayoutTaskID(
                layoutID: layoutID,
                size: baseChartFrame.size,
                retryGeneration: layoutRetryGeneration
            )
            let layoutPresentation = layoutPresentationState
            let canAdjustViewport = self.canAdjustViewport
            ZStack {
                TreemapFolderTile(
                    folder: folderReadout,
                    item: hoveredItemReadout,
                    layout: tileLayout,
                    showsUpArrow: isHoveringHeader
                )
                .equatable()
                .allowsHitTesting(false)

                TreemapRenderedChartLayer(
                    layout: chartModel.renderedLayout,
                    renderVersion: chartModel.renderedLayoutVersion,
                    selectedSegment: chartModel.selectedSegment(nodeID: selectedNodeID),
                    hoveredSegment: layoutPresentation.canUseRenderedLayout
                        ? chartModel.hoveredSegment
                        : nil,
                    discardPileOverlay: discardPileOverlay,
                    chartFrame: baseChartFrame,
                    contentFrame: viewportContentFrame
                )
                .id(chartModel.layoutReadiness.renderedLayoutID)
                .transition(chartTransition)
                .allowsHitTesting(false)

                ChartLoadingOverlay(
                    presentation: layoutPresentation,
                    showsEmptyProgress: chartModel.layoutReadiness.failure == nil
                        && chartModel.renderedSegments.isEmpty,
                    requestID: layoutTaskID
                )
            }
            .contentShape(Rectangle())
            .overlay {
                ChartInteractionOverlay(
                    attachViewport: viewport.attach,
                    onHover: { location in
                        guard layoutPresentation.canUseRenderedLayout else { return }
                        updateHover(at: location, in: baseChartFrame, header: tileLayout.header)
                    },
                    onClick: { location, clickCount in
                        guard layoutPresentation.canUseRenderedLayout else { return }
                        if tileLayout.header.contains(location) {
                            if clickCount == 1, parentNode != nil { onNavigateToParent() }
                            return
                        }
                        handleClick(
                            at: location,
                            in: baseChartFrame,
                            clickCount: clickCount,
                            discardPileOverlay: discardPileOverlay
                        )
                    },
                    onQuickLook: onQuickLook,
                    onMove: { direction in
                        guard layoutPresentation.canUseRenderedLayout else { return false }
                        return handleSpatialMove(
                            direction,
                            in: baseChartFrame.size
                        )
                    },
                    onPan: { delta, location in
                        panViewport(
                            by: delta,
                            pointer: location,
                            in: baseChartFrame
                        )
                    },
                    onMagnify: { location, factor in
                        zoomViewport(
                            by: factor,
                            anchor: location,
                            in: baseChartFrame
                        )
                    },
                    canStartPan: { location in
                        !tileLayout.header.contains(location) && fileDragSegment(
                            at: location,
                            in: baseChartFrame,
                            discardPileOverlay: discardPileOverlay
                        ) == nil
                    },
                    fileDragItem: { location in
                        fileDragItem(
                            at: location,
                            in: baseChartFrame,
                            discardPileOverlay: discardPileOverlay
                        )
                    },
                    onDiscardPileDragActiveChange: onDiscardPileDragActiveChange,
                    help: { location in
                        guard let parentNode, tileLayout.header.contains(location) else { return nil }
                        return String(localized: "Go up to \(parentNode.name)", comment: "Tooltip for the sunburst chart center navigation affordance.")
                    },
                    isPanEnabled: canAdjustViewport && viewport.transform.isZoomed
                )
                .focused($focusedWorkspaceTarget, equals: .chart)
                .accessibilityHidden(true)
                .allowsHitTesting(layoutPresentation.canUseRenderedLayout)

            }
            .overlay {
                Color.clear
                    .frame(width: 2, height: 2)
                    .workspaceTourAnchor(.diskMap)
                    .position(x: baseChartFrame.midX, y: baseChartFrame.midY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .chartViewportChrome(
                accessibilityLabel: Text("Treemap disk usage chart"),
                accessibilityValue: accessibilityValue,
                accessibilityHint: Text(accessibilityHint),
                transform: viewport.transform,
                canAdjustViewport: canAdjustViewport,
                layoutFailure: layoutPresentation.showsFailure ? chartModel.layoutReadiness.failure : nil,
                retryLayout: { layoutRetryGeneration += 1 },
                performViewportAction: { handleViewportAction($0, in: baseChartFrame) }
            ) {
                EmptyView()
            }
            .animation(chartTransitionAnimation, value: chartModel.layoutReadiness.renderedLayoutID)
            .onDisappear {
                viewport.stopAnimation()
                link.setMapHover(nil)
            }
            .onReceive(link.listHover) { nodeID in
                chartModel.setHoveredSegmentID(chartModel.selectedSegment(nodeID: nodeID)?.id)
            }
            .onChange(of: chartModel.renderedLayoutVersion, initial: true) { _, _ in
                guard !chartModel.renderedSegments.isEmpty else { return }
                link.updateLegend(.treemap(
                    chartModel.renderedSegments,
                    layoutID: chartModel.layoutReadiness.renderedLayoutID
                ))
            }
            .onChange(of: baseChartFrame) { _, nextFrame in
                viewport.setTransform(
                    viewport.transform.constrained(
                        to: localViewportFrame(in: nextFrame.size)
                    ),
                    animated: false
                )
                clearHover()
            }
            .onChange(of: layoutID, initial: true) { _, _ in
                if viewport.reset(for: layoutID) {
                    clearHover()
                }
            }
            .task(id: layoutTaskID) {
                await chartModel.loadLayout(
                    treeStore: treeStore,
                    rootID: rootNode.id,
                    depthLimit: depthLimit,
                    size: latestSize.value,
                    layoutID: layoutRequestID
                )
            }
        }
    }

    private func handleSpatialMove(
        _ direction: ChartSpatialSelectionDirection,
        in size: CGSize
    ) -> Bool {
        guard let nodeID = chartModel.spatialSelectionNodeID(
            from: selectedNodeID,
            moving: direction,
            in: size,
            excludingMovingToTrashNodeIDs: discardPileOverlay.movingToTrashNodeIDs
        ) else {
            return false
        }

        if let selectedSegment = chartModel.selectedSegment(nodeID: nodeID) {
            let transformedContentFrame = viewport.transform.frame(
                for: localViewportFrame(in: size)
            )
            let navigationRect = TreemapRenderer.navigationRect(
                for: selectedSegment,
                in: transformedContentFrame
            )
            let selectionPoint = CGPoint(
                x: navigationRect.midX,
                y: navigationRect.midY
            )
            viewport.setTransform(
                viewport.transform.revealing(
                    point: selectionPoint,
                    within: localViewportFrame(in: size),
                    padding: 12
                ),
                animated: false
            )
        }
        clearHover()
        onSelect(nodeID)
        return true
    }

    private var chartTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .opacity.combined(with: .scale(scale: 0.992, anchor: .center))
    }

    private var chartTransitionAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .easeInOut(duration: 0.22)
    }

    private var canAdjustViewport: Bool {
        layoutPresentationState.canUseRenderedLayout
            && !chartModel.renderedSegments.isEmpty
    }

    private var layoutPresentationState: ChartLayoutPresentationState {
        ChartLayoutPresentationState(
            readiness: chartModel.layoutReadiness,
            layoutID: layoutRequestID
        )
    }

    private var layoutRequestID: String {
        "\(layoutID)|retry:\(layoutRetryGeneration)"
    }

    private var accessibilityHint: String {
        if parentNode != nil {
            return String(localized: "Click a tile or use the arrow keys to select it. Double-click a folder or press Command-Down Arrow to zoom in. Click the header or press Command-Up Arrow to go up.", comment: "Accessibility hint for the treemap when navigating upward is available.")
        }

        return String(localized: "Click a tile or use the arrow keys to select it. Double-click a folder or press Command-Down Arrow to zoom in.", comment: "Accessibility hint for the treemap.")
    }

    private func viewportContentFrame(in baseChartFrame: CGRect) -> CGRect {
        viewport.transform.frame(
            for: localViewportFrame(in: baseChartFrame.size)
        )
    }

    private func localViewportFrame(in size: CGSize) -> CGRect {
        CGRect(origin: .zero, size: size)
    }

    private func localViewportPoint(
        for location: CGPoint,
        in frame: CGRect
    ) -> CGPoint {
        CGPoint(
            x: location.x - frame.minX,
            y: location.y - frame.minY
        )
    }

    private func updateHover(
        at location: CGPoint?,
        in frame: CGRect,
        header: CGRect? = nil,
        using transform: ChartViewportTransform? = nil
    ) {
        if !viewport.isAnimating, parentNode != nil, let location, header?.contains(location) == true {
            clearHover()
            isHoveringHeader = true
            return
        }

        guard !viewport.isAnimating,
              let location,
              let segment = hitTest(
                at: location,
                in: frame,
                using: transform
              ) else {
            clearHover()
            return
        }

        isHoveringHeader = false
        chartModel.setHoveredSegmentID(segment.id)
        link.setMapHover(segment.nodeID ?? segment.containerNodeID)
    }

    private func handleClick(
        at location: CGPoint,
        in frame: CGRect,
        clickCount: Int,
        discardPileOverlay: DiscardPileVisualizationOverlay
    ) {
        switch ChartNodeClick.resolve(
            nodeID: hitTest(at: location, in: frame)?.nodeID,
            clickCount: clickCount,
            discardPileOverlay: discardPileOverlay,
            treeStore: treeStore
        ) {
        case .clearSelection:
            onSelect(nil)
        case let .select(nodeID):
            onSelect(nodeID)
        case let .zoom(nodeID):
            onZoom(nodeID)
        case nil:
            break
        }
    }

    private func hitTest(
        at location: CGPoint,
        in frame: CGRect,
        using transform: ChartViewportTransform? = nil
    ) -> TreemapSegment? {
        guard frame.contains(location) else { return nil }
        let transform = transform ?? viewport.transform
        guard let chartPoint = transform.localChartPoint(
            for: localViewportPoint(for: location, in: frame),
            in: localViewportFrame(in: frame.size)
        ) else {
            return nil
        }
        return chartModel.segment(at: chartPoint.point, in: chartPoint.size)
    }

    private func fileDragSegment(
        at location: CGPoint,
        in frame: CGRect,
        discardPileOverlay: DiscardPileVisualizationOverlay
    ) -> TreemapSegment? {
        guard let segment = hitTest(at: location, in: frame),
              let nodeID = segment.nodeID,
              discardPileOverlay.allowsChartNodeAction(for: nodeID),
              !DiskMapFreeSpaceVisualization.isFreeSpaceNodeID(nodeID),
              fileDragController.canAttemptDrag(nodeID: nodeID) else { return nil }
        return segment
    }

    private func fileDragItem(
        at location: CGPoint,
        in frame: CGRect,
        discardPileOverlay: DiscardPileVisualizationOverlay
    ) -> ChartFileDragItem? {
        guard let segment = fileDragSegment(at: location, in: frame, discardPileOverlay: discardPileOverlay),
              let nodeID = segment.nodeID,
              let session = fileDragController.prepare(nodeIDs: [nodeID]) else { return nil }
        return ChartFileDragItem(
            session: session,
            imageSize: TreemapDragImage.size,
            image: { TreemapDragImage.image(for: segment, appearance: $0) }
        )
    }

    private func zoomViewport(
        by factor: CGFloat,
        anchor: CGPoint,
        in baseFrame: CGRect
    ) {
        guard canAdjustViewport else { return }

        let localFrame = localViewportFrame(in: baseFrame.size)
        let localAnchor = localViewportPoint(for: anchor, in: baseFrame)
        let nextTransform = viewport.transform.zoomed(
            by: factor,
            anchor: localAnchor,
            in: localFrame
        )
        viewport.setTransform(nextTransform)

        updateHover(
            at: anchor,
            in: baseFrame,
            using: nextTransform
        )
    }

    private func panViewport(
        by delta: CGSize,
        pointer: CGPoint,
        in baseFrame: CGRect
    ) {
        guard canAdjustViewport else { return }

        let nextTransform = viewport.transform.panned(
            by: delta,
            in: localViewportFrame(in: baseFrame.size)
        )
        viewport.setTransform(nextTransform, animated: false)
        updateHover(
            at: pointer,
            in: baseFrame,
            using: nextTransform
        )
    }

    private func handleViewportAction(
        _ action: ChartViewportAction,
        in baseFrame: CGRect
    ) {
        if viewport.perform(
            action,
            in: localViewportFrame(in: baseFrame.size),
            canZoom: canAdjustViewport
        ) {
            clearHover()
        }
    }

    private func clearHover() {
        isHoveringHeader = false
        chartModel.setHoveredSegmentID(nil)
        link.setMapHover(nil)
    }
}

/// The size the chart was last laid out at. Not observed, so writing it never updates the view.
@MainActor
private final class TreemapLatestSize {
    var value = CGSize.zero
}

private struct TreemapLayoutTaskID: Hashable {
    private nonisolated static let sizeBucket: CGFloat = 24

    let layoutID: String
    let widthBucket: Int
    let heightBucket: Int
    let retryGeneration: Int

    init(
        layoutID: String,
        size: CGSize,
        retryGeneration: Int
    ) {
        self.layoutID = layoutID
        widthBucket = Int((size.width / Self.sizeBucket).rounded())
        heightBucket = Int((size.height / Self.sizeBucket).rounded())
        self.retryGeneration = retryGeneration
    }
}

private struct TreemapRenderedChartLayer: View {
    let layout: TreemapChartLayout
    private var segments: [TreemapSegment] { layout.segments }
    let renderVersion: Int
    let selectedSegment: TreemapSegment?
    let hoveredSegment: TreemapSegment?
    let discardPileOverlay: DiscardPileVisualizationOverlay
    let chartFrame: CGRect
    let contentFrame: CGRect

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            TreemapBaseCanvas(
                layout: layout,
                renderVersion: renderVersion,
                colorScheme: colorScheme,
                contentFrame: contentFrame
            )
                .equatable()

            TreemapHoverOverlay(
                segment: hoveredSegment,
                colorScheme: colorScheme,
                contentFrame: contentFrame
            )
                .equatable()
                .allowsHitTesting(false)

            TreemapLabelCanvas(
                layout: layout,
                renderVersion: renderVersion,
                colorScheme: colorScheme,
                contentFrame: contentFrame
            )
                .equatable()
                .allowsHitTesting(false)

            TreemapDiscardPileOverlay(
                segments: segments,
                renderVersion: renderVersion,
                overlay: discardPileOverlay,
                contentFrame: contentFrame
            )
                .equatable()
                .allowsHitTesting(false)

            TreemapSelectionOverlay(
                segment: selectedSegment,
                contentFrame: contentFrame
            )
                .equatable()
                .allowsHitTesting(false)
        }
        .frame(width: chartFrame.width, height: chartFrame.height)
        .position(x: chartFrame.midX, y: chartFrame.midY)
        .compositingGroup()
    }
}
