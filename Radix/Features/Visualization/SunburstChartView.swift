import AppKit
import SwiftUI

struct SunburstChartView: View {
    private static let chartPadding: CGFloat = 18
    /// Space between the readout and the first ring.
    private static let centerInset: CGFloat = 12

    let rootNode: FileNodeRecord
    let parentNode: FileNodeRecord?
    let treeStore: DiskMapTreeStore
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    let selectedNodeIDs: Set<String>
    let selectedNodeID: String?
    let selectedAncestorIDs: Set<String>
    let link: DiskMapLink
    let depthLimit: Int
    let layoutID: String
    let discardPileRootNodeIDs: Set<FileNodeRecord.ID>
    let movingToTrashRootNodeIDs: Set<FileNodeRecord.ID>
    let onSelect: (String?) -> Void
    let onQuickLook: () -> Bool
    let onZoom: (String) -> Void
    let onSegmentClick: () -> Void
    let onNavigateToParent: () -> Void
    let fileDragController: FileDragController
    let onDiscardPileDragActiveChange: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var chartModel: SunburstChartModel
    @State private var isHoveringCenter = false
    private var viewport = ChartViewportState()
    @State private var layoutRetryGeneration = 0
    @State private var navigationDirection = SunburstNavigationDirection.sideways

    init(
        rootNode: FileNodeRecord,
        parentNode: FileNodeRecord?,
        treeStore: DiskMapTreeStore,
        focusedWorkspaceTarget: FocusState<WorkspaceFocusTarget?>.Binding,
        selectedNodeIDs: Set<String>,
        selectedNodeID: String?,
        selectedAncestorIDs: Set<String>,
        link: DiskMapLink,
        depthLimit: Int,
        layoutID: String,
        discardPileRootNodeIDs: Set<FileNodeRecord.ID>,
        movingToTrashRootNodeIDs: Set<FileNodeRecord.ID>,
        onSelect: @escaping (String?) -> Void,
        onQuickLook: @escaping () -> Bool,
        onZoom: @escaping (String) -> Void,
        onSegmentClick: @escaping () -> Void,
        onNavigateToParent: @escaping () -> Void,
        fileDragController: FileDragController,
        onDiscardPileDragActiveChange: @escaping (Bool) -> Void,
        chartModel: @autoclosure @escaping () -> SunburstChartModel = SunburstChartModel()
    ) {
        self.rootNode = rootNode
        self.parentNode = parentNode
        self.treeStore = treeStore
        self._focusedWorkspaceTarget = focusedWorkspaceTarget
        self.selectedNodeIDs = selectedNodeIDs
        self.selectedNodeID = selectedNodeID
        self.selectedAncestorIDs = selectedAncestorIDs
        self.link = link
        self.depthLimit = depthLimit
        self.layoutID = layoutID
        self.discardPileRootNodeIDs = discardPileRootNodeIDs
        self.movingToTrashRootNodeIDs = movingToTrashRootNodeIDs
        self.onSelect = onSelect
        self.onQuickLook = onQuickLook
        self.onZoom = onZoom
        self.onSegmentClick = onSegmentClick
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
        return .smallerItems(
            label: segment.label,
            size: segment.totalSize,
            count: segment.groupedItemCount ?? 0,
            discardPileRole: discardPileOverlay.role(for: nil, aggregateContainerNodeID: segment.containerNodeID)
        )
    }

    /// Only spoken. On screen the list and the inspector already show the selection, and
    /// the middle keeps the open folder's size.
    private var selectedItemReadout: DiskMapReadout? {
        guard let selectedNodeID,
              selectedNodeID != rootNode.id,
              rootNode.id == treeStore.rootID || selectedAncestorIDs.contains(rootNode.id),
              let node = treeStore.node(id: selectedNodeID) else { return nil }
        return itemReadout(for: node)
    }

    private func itemReadout(for node: FileNodeRecord) -> DiskMapReadout {
        .item(
            node,
            inFolder: rootNode,
            treeStore: treeStore,
            discardPileRole: discardPileOverlay.role(for: node.id)
        )
    }

    private var discardPileOverlay: DiscardPileVisualizationOverlay {
        chartModel.discardPileOverlay(
            queuedRootNodeIDs: discardPileRootNodeIDs,
            movingToTrashRootNodeIDs: movingToTrashRootNodeIDs,
            treeStore: treeStore
        )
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

    var body: some View {
        // These don't depend on the size, so a resize doesn't format them again.
        let folderReadout = self.folderReadout
        let accessibilityValue = (hoveredItemReadout ?? selectedItemReadout ?? folderReadout).accessibilityDescription

        return GeometryReader { geometry in
            let baseChartFrame = chartFrame(in: geometry.size)
            let chartFrame = viewport.transform.frame(for: baseChartFrame)
            let layoutTaskID = SunburstLayoutTaskID(
                layoutID: layoutID,
                retryGeneration: layoutRetryGeneration
            )
            let layoutPresentation = layoutPresentationState
            let canAdjustViewport = self.canAdjustViewport
            let centerDiameter = chartFrame.width * chartModel.renderedCenterRadius
            let itemReadout = isHoveringCenter ? nil : hoveredItemReadout
            let usesCenterForItems = centerDiameter >= SunburstReadoutView.minimumDiameterForItems
                && centerIsVisible(diameter: centerDiameter, chartFrame: chartFrame, in: geometry.size)
            ZStack {
                SunburstRenderedChartLayer(
                    segments: chartModel.renderedSegments,
                    colors: chartModel.renderedColors,
                    renderVersion: chartModel.renderedLayoutVersion,
                    selectionSegments: chartModel.selectionOverlaySegments(
                        selectedNodeID: selectedNodeID,
                        selectedAncestorIDs: selectedAncestorIDs,
                        selectedNodeIDs: selectedNodeIDs,
                        treeStore: treeStore
                    ),
                    discardPileOverlay: discardPileOverlay,
                    chartFrame: chartFrame
                )
                .id(chartModel.renderedLayoutVersion)
                .transition(chartTransition)
                .allowsHitTesting(false)

                SunburstHoverOverlay(
                    segment: layoutPresentation.canUseRenderedLayout
                        && discardPileOverlay.allowsChartNodeAction(
                            for: chartModel.hoveredSegment?.nodeID
                        )
                        ? chartModel.hoveredSegment
                        : nil,
                    colorScheme: colorScheme
                )
                .equatable()
                .frame(width: chartFrame.width, height: chartFrame.height)
                .position(x: chartFrame.midX, y: chartFrame.midY)
                .allowsHitTesting(false)

                SunburstReadoutView(
                    readout: usesCenterForItems ? (itemReadout ?? folderReadout) : folderReadout,
                    diameter: centerDiameter - Self.centerInset,
                    showsUpArrow: isHoveringCenter
                )
                .equatable()
                .position(x: chartFrame.midX, y: chartFrame.midY)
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
                        updateHover(at: location, in: baseChartFrame)
                    },
                    onClick: { location, clickCount in
                        guard layoutPresentation.canUseRenderedLayout else { return }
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
                            in: baseChartFrame
                        )
                    },
                    onPan: { delta, location in
                        let nextTransform = panViewport(
                            by: delta,
                            in: baseChartFrame
                        )
                        updateHover(
                            at: location,
                            in: baseChartFrame,
                            using: nextTransform
                        )
                    },
                    onMagnify: { location, factor in
                        let nextTransform = zoomViewport(
                            by: factor,
                            anchor: location,
                            in: baseChartFrame
                        )
                        updateHover(
                            at: location,
                            in: baseChartFrame,
                            using: nextTransform
                        )
                    },
                    canStartPan: { location in
                        canStartPan(at: location, in: baseChartFrame)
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
                        guard layoutPresentation.canUseRenderedLayout else { return nil }
                        return help(at: location, in: baseChartFrame)
                    },
                    isPanEnabled: canAdjustViewport && viewport.transform.isZoomed
                )
                .focused($focusedWorkspaceTarget, equals: .chart)
                .accessibilityHidden(true)
                .allowsHitTesting(layoutPresentation.canUseRenderedLayout)

            }
            .overlay {
                Color.clear
                    .frame(width: chartFrame.width, height: chartFrame.height)
                    .workspaceTourAnchor(.diskMap)
                    .position(x: chartFrame.midX, y: chartFrame.midY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .chartViewportChrome(
                accessibilityLabel: Text("Disk usage chart"),
                accessibilityValue: accessibilityValue,
                accessibilityHint: Text(accessibilityHint),
                transform: viewport.transform,
                canAdjustViewport: canAdjustViewport,
                layoutFailure: layoutPresentation.showsFailure ? chartModel.layoutReadiness.failure : nil,
                retryLayout: { layoutRetryGeneration += 1 },
                performViewportAction: { handleViewportAction($0, in: baseChartFrame) }
            ) {
                if !usesCenterForItems, let itemReadout {
                    MapCornerReadout(readout: itemReadout)
                        .equatable()
                        .padding(14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .animation(chartTransitionAnimation, value: chartModel.renderedLayoutVersion)
            .onChange(of: rootNode.id) { previousID, nextID in
                navigationDirection = SunburstNavigationDirection(
                    from: previousID,
                    to: nextID,
                    in: treeStore
                )
            }
            .onDisappear {
                viewport.stopAnimation()
                link.setMapHover(nil)
            }
            .onReceive(link.listHover) { nodeID in
                chartModel.setHoveredListItem(nodeID, in: treeStore)
            }
            .onChange(of: chartModel.renderedLayoutVersion, initial: true) { _, _ in
                guard !chartModel.renderedSegments.isEmpty else { return }
                link.updateLegend(.sunburst(chartModel.renderedSegments))
            }
            .onChange(of: baseChartFrame) { _, nextFrame in
                viewport.setTransform(viewport.transform.constrained(to: nextFrame))
                clearHover()
            }
            .onChange(of: layoutID, initial: true) { _, _ in
                if viewport.reset(for: layoutID) { clearHover() }
            }
            .task(id: layoutTaskID) {
                await chartModel.loadLayout(
                    treeStore: treeStore,
                    rootID: rootNode.id,
                    depthLimit: depthLimit,
                    layoutID: layoutRequestID
                )
            }
        }
    }

    private func handleSpatialMove(
        _ direction: ChartSpatialSelectionDirection,
        in baseChartFrame: CGRect
    ) -> Bool {
        guard let segment = chartModel.keyboardSelection(
            from: selectedNodeID,
            moving: direction,
            excludingMovingToTrashNodeIDs: discardPileOverlay.movingToTrashNodeIDs
        ), let nodeID = segment.nodeID else {
            return false
        }

        let transformedFrame = viewport.transform.frame(for: baseChartFrame)
        let point = chartModel.keyboardSelectionPoint(for: segment, in: transformedFrame)
        viewport.setTransform(viewport.transform.revealing(
            point: point,
            within: baseChartFrame,
            padding: 12
        ))
        clearHover()
        onSelect(nodeID)
        return true
    }

    private var chartTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: navigationDirection.arrivingScale)),
            removal: .opacity.combined(with: .scale(scale: navigationDirection.leavingScale))
        )
    }

    private var chartTransitionAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .smooth(duration: 0.32)
    }

    private func updateHover(
        at location: CGPoint?,
        in frame: CGRect,
        using transform: ChartViewportTransform? = nil
    ) {
        guard !viewport.isAnimating, let location else {
            clearHover()
            return
        }

        let transform = transform ?? viewport.transform
        if parentNode != nil,
           isCenterHit(at: location, in: frame, using: transform) {
            isHoveringCenter = true
            hover(nil)
            return
        }

        isHoveringCenter = false
        hover(hitTest(at: location, in: frame, using: transform))
    }

    private func hover(_ segment: SunburstSegment?) {
        chartModel.setHoveredSegmentID(segment?.id)
        link.setMapHover(segment.map { $0.nodeID ?? $0.containerNodeID })
    }

    private func handleClick(
        at location: CGPoint,
        in frame: CGRect,
        clickCount: Int,
        discardPileOverlay: DiscardPileVisualizationOverlay
    ) {
        if isCenterHit(at: location, in: frame) {
            if clickCount == 1, parentNode != nil {
                onNavigateToParent()
            }
            return
        }

        switch ChartNodeClick.resolve(
            nodeID: hitTest(at: location, in: frame)?.nodeID,
            clickCount: clickCount,
            discardPileOverlay: discardPileOverlay,
            treeStore: treeStore
        ) {
        case .clearSelection:
            onSelect(nil)
        case let .select(nodeID):
            onSegmentClick()
            onSelect(nodeID)
        case let .zoom(nodeID):
            onSegmentClick()
            onZoom(nodeID)
        case nil:
            break
        }
    }

    private var accessibilityHint: String {
        if parentNode != nil {
            return String(localized: "Click a segment or use the arrow keys to select it. Double-click a folder or press Command-Down Arrow to zoom in. Click the center or press Command-Up Arrow to go up.", comment: "Accessibility hint for the sunburst chart when navigating upward is available.")
        }

        return String(localized: "Click a segment or use the arrow keys to select it. Double-click a folder or press Command-Down Arrow to zoom in.", comment: "Accessibility hint for the sunburst chart.")
    }

    private func chartFrame(in size: CGSize) -> CGRect {
        let inset = Self.chartPadding
        let width = max(1, size.width - (inset * 2))
        let height = max(1, size.height - (inset * 2))
        let chartSide = min(width, height)

        return CGRect(
            x: inset + ((width - chartSide) / 2),
            y: inset + ((height - chartSide) / 2),
            width: chartSide,
            height: chartSide
        )
    }

    private func centerIsVisible(diameter: CGFloat, chartFrame: CGRect, in size: CGSize) -> Bool {
        guard viewport.transform.isZoomed else { return true }
        let center = CGRect(
            x: chartFrame.midX - (diameter / 2),
            y: chartFrame.midY - (diameter / 2),
            width: diameter,
            height: diameter
        )
        return CGRect(origin: .zero, size: size).contains(center)
    }

    private func hitTest(
        at location: CGPoint,
        in frame: CGRect,
        using transform: ChartViewportTransform? = nil
    ) -> SunburstSegment? {
        let transform = transform ?? viewport.transform
        guard let chartPoint = transform.localChartPoint(for: location, in: frame) else {
            return nil
        }

        return chartModel.segment(at: chartPoint.point, in: chartPoint.size)
    }

    private func canStartPan(at location: CGPoint, in frame: CGRect) -> Bool {
        !isCenterHit(at: location, in: frame) && hitTest(at: location, in: frame) == nil
    }

    private func fileDragItem(
        at location: CGPoint,
        in frame: CGRect,
        discardPileOverlay: DiscardPileVisualizationOverlay
    ) -> ChartFileDragItem? {
        guard let segment = hitTest(at: location, in: frame),
              let nodeID = segment.nodeID,
              discardPileOverlay.allowsChartNodeAction(for: nodeID),
              !DiskMapFreeSpaceVisualization.isCapacityNodeID(nodeID),
              let node = treeStore.node(id: nodeID),
              let session = fileDragController.prepare(nodeIDs: [node.id]) else {
            return nil
        }

        return ChartFileDragItem(
            session: session,
            imageSize: SunburstDragImage.size,
            image: { _ in SunburstDragImage.image(for: segment) }
        )
    }

    private func isCenterHit(
        at location: CGPoint,
        in frame: CGRect,
        using transform: ChartViewportTransform? = nil
    ) -> Bool {
        let transform = transform ?? viewport.transform
        guard let chartPoint = transform.localChartPoint(for: location, in: frame) else {
            return false
        }

        return SunburstCenterHitTester.contains(
            point: chartPoint.point,
            in: chartPoint.size,
            radius: chartModel.renderedCenterRadius
        )
    }

    private func help(at location: CGPoint, in frame: CGRect) -> String? {
        guard let parentNode, isCenterHit(at: location, in: frame) else { return nil }
        return String(localized: "Go up to \(parentNode.name)", comment: "Tooltip for the sunburst chart center navigation affordance.")
    }

    @discardableResult
    private func zoomViewport(
        by factor: CGFloat,
        anchor: CGPoint,
        in baseFrame: CGRect
    ) -> ChartViewportTransform {
        guard canAdjustViewport else { return viewport.transform }

        let nextTransform = viewport.transform.zoomed(
            by: factor,
            anchor: anchor,
            in: baseFrame
        )
        viewport.setTransform(nextTransform)
        return nextTransform
    }

    @discardableResult
    private func panViewport(
        by delta: CGSize,
        in baseFrame: CGRect
    ) -> ChartViewportTransform {
        guard canAdjustViewport else { return viewport.transform }

        let nextTransform = viewport.transform.panned(by: delta, in: baseFrame)
        viewport.setTransform(nextTransform, animated: false)
        return nextTransform
    }

    private func handleViewportAction(
        _ action: ChartViewportAction,
        in baseFrame: CGRect
    ) {
        if viewport.perform(
            action,
            in: baseFrame,
            canZoom: canAdjustViewport,
            zoomInAnchor: { transform in
                SunburstZoomAnchor.point(
                    selectedNodeID: selectedNodeID,
                    segments: chartModel.renderedSegments,
                    centerRadius: chartModel.renderedCenterRadius,
                    transform: transform,
                    in: baseFrame
                )
            }
        ) {
            clearHover()
        }
    }

    private func clearHover() {
        isHoveringCenter = false
        hover(nil)
    }
}

/// Opening a folder grows it out of the map; going up shrinks it back in.
private enum SunburstNavigationDirection {
    case inward, outward, sideways

    init(from previousID: String, to nextID: String, in treeStore: DiskMapTreeStore) {
        if treeStore.path(to: nextID).contains(where: { $0.id == previousID }) {
            self = .inward
        } else if treeStore.path(to: previousID).contains(where: { $0.id == nextID }) {
            self = .outward
        } else {
            self = .sideways
        }
    }

    var arrivingScale: CGFloat {
        switch self {
        case .inward: 0.82
        case .outward: 1.18
        case .sideways: 0.985
        }
    }

    var leavingScale: CGFloat {
        switch self {
        case .inward: 1.18
        case .outward: 0.82
        case .sideways: 0.985
        }
    }
}

private struct SunburstLayoutTaskID: Hashable {
    let layoutID: String
    let retryGeneration: Int
}

private struct SunburstRenderedChartLayer: View {
    let segments: [SunburstSegment]
    let colors: [Color]
    let renderVersion: Int
    let selectionSegments: [SunburstSelectionOverlaySegment]
    let discardPileOverlay: DiscardPileVisualizationOverlay
    let chartFrame: CGRect

    var body: some View {
        ZStack {
            SunburstBaseCanvas(
                segments: segments,
                colors: colors,
                renderVersion: renderVersion
            )
            .equatable()

            SunburstDiscardPileOverlay(
                segments: segments,
                renderVersion: renderVersion,
                overlay: discardPileOverlay
            )
            .equatable()
            .allowsHitTesting(false)

            SunburstSelectionOverlay(segments: selectionSegments)
                .equatable()
                .allowsHitTesting(false)
        }
        .frame(width: chartFrame.width, height: chartFrame.height)
        .position(x: chartFrame.midX, y: chartFrame.midY)
        .compositingGroup()
    }
}
