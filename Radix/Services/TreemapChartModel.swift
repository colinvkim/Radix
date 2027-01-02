import Combine
import CoreGraphics
import Foundation
import SwiftUI

nonisolated protocol TreemapLayouting: Sendable {
    func layout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) async throws -> TreemapChartLayout

    /// Returns nil when the layout would hold up the current frame.
    func immediateLayout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) -> TreemapChartLayout?
}

nonisolated extension TreemapLayouting {
    func immediateLayout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) -> TreemapChartLayout? {
        nil
    }
}

actor TreemapLayoutService: TreemapLayouting {
    nonisolated func immediateLayout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) -> TreemapChartLayout? {
        ImmediateChartLayout.run { cancellationCheck in
            let segments = try TreemapLayout.segments(
                in: treeStore,
                rootID: rootID,
                depthLimit: depthLimit,
                size: size,
                cancellationCheck: cancellationCheck
            )
            return try TreemapChartLayout(segments: segments, cancellationCheck: cancellationCheck)
        }
    }

    func layout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) async throws -> TreemapChartLayout {
        let segments = try TreemapLayout.segments(
            in: treeStore,
            rootID: rootID,
            depthLimit: depthLimit,
            size: size,
            cancellationCheck: Task.checkCancellation
        )
        return try TreemapChartLayout(segments: segments)
    }
}

@MainActor
final class TreemapChartModel: ObservableObject {
    @Published private var renderState = TreemapChartRenderState()
    @Published private(set) var layoutReadiness = ChartLayoutReadiness()

    /// How long a new size has to hold before the tiles are laid out again.
    private static let resizeSettleDelay: Duration = .milliseconds(120)
    /// How long the tiles stretch at most while the size keeps changing.
    private static let resizeRefreshInterval: Duration = .milliseconds(250)

    private let layoutService: any TreemapLayouting
    private let sleep: (Duration) async throws -> Void
    private let now: () -> ContinuousClock.Instant
    /// When the tiles have to follow a resize that is still in progress.
    private var resizeRefreshDeadline: ContinuousClock.Instant?
    private let layoutRequests = ChartLayoutRequestCoordinator<TreemapChartLayout>()
    private var spatialSelectionCache = TreemapSpatialSelectionCache()
    private var discardPileOverlayCache = DiscardPileVisualizationOverlayCache()

    init(
        layoutService: any TreemapLayouting = TreemapLayoutService(),
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.layoutService = layoutService
        self.sleep = sleep
        self.now = now
    }

    var renderedLayout: TreemapChartLayout { renderState.layout }

    var renderedSegments: [TreemapSegment] {
        renderState.segments
    }

    var hoveredSegmentID: TreemapSegment.ID? {
        renderState.hoveredSegmentID
    }

    var hoveredSegment: TreemapSegment? {
        renderState.hoveredSegment
    }

    var renderedLayoutVersion: Int {
        renderState.version
    }

    func setHoveredSegmentID(_ segmentID: TreemapSegment.ID?) {
        guard hoveredSegmentID != segmentID else { return }
        var nextState = renderState
        nextState.hoveredSegmentID = segmentID
        renderState = nextState
    }

    /// Highlights what stands for an item of the list: its own tile, or the one that groups
    /// the items of its folder that are too small to draw.
    func setHoveredListItem(_ nodeID: String?, in treeStore: DiskMapTreeStore) {
        setHoveredSegmentID(nodeID.flatMap { renderState.segment(forListItem: $0, in: treeStore)?.id })
    }

    func segment(at point: CGPoint, in size: CGSize) -> TreemapSegment? {
        renderState.segment(at: point, in: size)
    }

    func selectedSegment(nodeID: String?) -> TreemapSegment? {
        renderState.segment(nodeID: nodeID)
    }

    func discardPileOverlay(
        queuedRootNodeIDs: Set<FileNodeRecord.ID>,
        movingToTrashRootNodeIDs: Set<FileNodeRecord.ID>,
        treeStore: DiskMapTreeStore
    ) -> DiscardPileVisualizationOverlay {
        discardPileOverlayCache.overlay(
            for: renderState.segments,
            renderedLayoutVersion: renderState.version,
            queuedRootNodeIDs: queuedRootNodeIDs,
            movingToTrashRootNodeIDs: movingToTrashRootNodeIDs,
            treeStore: treeStore
        )
    }

    func spatialSelectionNodeID(
        from selectedNodeID: String?,
        moving direction: ChartSpatialSelectionDirection,
        in size: CGSize,
        excludingMovingToTrashNodeIDs: Set<FileNodeRecord.ID> = []
    ) -> String? {
        prepareSpatialSelectionCache(for: size)
        let hasRenderedSelection = selectedNodeID.map {
            !DiskMapFreeSpaceVisualization.isCapacityNodeID($0)
                && !excludingMovingToTrashNodeIDs.contains($0)
                && renderState.segment(nodeID: $0) != nil
        } ?? false
        let baseCandidates = hasRenderedSelection
            ? spatialSelectionCache.candidates
            : spatialSelectionCache.entryCandidates
        let candidates = excludingMovingToTrashNodeIDs.isEmpty
            ? baseCandidates
            : baseCandidates.filter { !excludingMovingToTrashNodeIDs.contains($0.nodeID) }
        return ChartRectangleSpatialSelection.nextNodeID(
            from: selectedNodeID,
            moving: direction,
            among: candidates
        )
    }

    /// Reads `size` again after each wait and each layout. SwiftUI can lay the chart out several
    /// times in one frame and leaves out the later changes, so the last size may not start a load.
    @discardableResult
    func loadLayout(
        treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size currentSize: @autoclosure () -> CGSize,
        layoutID: String
    ) async -> Bool {
        if layoutReadiness.renderedLayoutID != layoutID {
            let size = currentSize()
            if let layout = layoutService.immediateLayout(
                in: treeStore, rootID: rootID, depthLimit: depthLimit, size: size
            ) {
                layoutRequests.cancel()
                resizeRefreshDeadline = nil
                layoutReadiness.start()
                layoutReadiness.succeed(layoutID: layoutID)
                apply(layout)
                // The frame isn't over, so the size can still change.
                try? await sleep(Self.resizeSettleDelay)
                guard !Task.isCancelled, currentSize() != size else { return true }
            }
        }

        while true {
            var finishesWhenCancelled = false
            // Only the size changed. The current tiles stretch to fit meanwhile, so
            // a resize in progress doesn't pay for a layout and a second redraw each time.
            if layoutReadiness.renderedLayoutID == layoutID {
                let start = now()
                let deadline = resizeRefreshDeadline ?? start + Self.resizeRefreshInterval
                resizeRefreshDeadline = deadline
                let timeLeft = max(.zero, deadline - start)
                try? await sleep(min(Self.resizeSettleDelay, timeLeft))
                guard !Task.isCancelled else { return false }
                // The next size cancels this call, probably before a large layout is done.
                // Without an end, the tiles would never follow a fast resize.
                finishesWhenCancelled = timeLeft < Self.resizeSettleDelay
            }
            resizeRefreshDeadline = nil

            let size = currentSize()
            let request = layoutRequests.start { [layoutService] in
                try await layoutService.layout(
                    in: treeStore,
                    rootID: rootID,
                    depthLimit: depthLimit,
                    size: size
                )
            }
            setHoveredSegmentID(nil)
            layoutReadiness.start()

            let isLoaded = if finishesWhenCancelled {
                await Task { await finish(request, layoutID: layoutID) }.value
            } else {
                await finish(request, layoutID: layoutID)
            }
            guard isLoaded, !Task.isCancelled, currentSize() != size else { return isLoaded }
        }
    }

    private func finish(_ request: ChartLayoutRequest<TreemapChartLayout>, layoutID: String) async -> Bool {
        guard let outcome = await layoutRequests.outcome(for: request),
              let layout = layoutReadiness.finish(outcome, layoutID: layoutID) else {
            return false
        }
        apply(layout)
        return true
    }

    private func apply(_ layout: TreemapChartLayout) {
        BackgroundReleaseQueue.shared.discard(renderState.layout)
        renderState = TreemapChartRenderState(
            layout: layout,
            version: renderState.version + 1
        )
        spatialSelectionCache = TreemapSpatialSelectionCache()
    }

    private func prepareSpatialSelectionCache(for size: CGSize) {
        guard spatialSelectionCache.size != size else { return }

        var candidates: [ChartRectangleSelectionCandidate] = []
        candidates.reserveCapacity(renderState.segments.count)
        var entryCandidates: [ChartRectangleSelectionCandidate] = []
        var minimumDepth: Int?

        for segment in renderState.segments {
            guard let nodeID = segment.nodeID,
                  !DiskMapFreeSpaceVisualization.isCapacityNodeID(nodeID) else {
                continue
            }
            let candidate = ChartRectangleSelectionCandidate(
                nodeID: nodeID,
                frame: TreemapRenderer.navigationRect(for: segment, in: size)
            )
            candidates.append(candidate)
            if let currentMinimumDepth = minimumDepth {
                if segment.depth < currentMinimumDepth {
                    minimumDepth = segment.depth
                    entryCandidates.removeAll(keepingCapacity: true)
                    entryCandidates.append(candidate)
                } else if segment.depth == currentMinimumDepth {
                    entryCandidates.append(candidate)
                }
            } else {
                minimumDepth = segment.depth
                entryCandidates.append(candidate)
            }
        }
        spatialSelectionCache = TreemapSpatialSelectionCache(
            size: size,
            candidates: candidates,
            entryCandidates: entryCandidates
        )
    }
}

private struct TreemapSpatialSelectionCache {
    var size: CGSize?
    var candidates: [ChartRectangleSelectionCandidate] = []
    var entryCandidates: [ChartRectangleSelectionCandidate] = []
}

private struct TreemapChartRenderState {
    var layout = TreemapChartLayout.empty
    var hoveredSegmentID: TreemapSegment.ID?
    var version = 0

    var segments: [TreemapSegment] { layout.segments }

    var hoveredSegment: TreemapSegment? {
        guard let hoveredSegmentID else { return nil }
        return layout.segment(id: hoveredSegmentID)
    }

    func segment(at point: CGPoint, in size: CGSize) -> TreemapSegment? {
        layout.segment(at: point, in: size)
    }

    func segment(nodeID: String?) -> TreemapSegment? {
        layout.segment(nodeID: nodeID)
    }

    func segment(forListItem nodeID: String, in treeStore: DiskMapTreeStore) -> TreemapSegment? {
        if let segment = layout.segment(nodeID: nodeID) { return segment }
        return treeStore.displayedParentID(of: nodeID).flatMap {
            layout.segment(id: TreemapSegment.groupID(inFolder: $0))
        }
    }
}

/// Immutable geometry, paint data, and lookup tables prepared by the layout actor.
/// Publishing a layout only replaces this payload; it never builds render indexes.
nonisolated struct TreemapChartLayout: Sendable {
    static let empty = TreemapChartLayout()

    let segments: [TreemapSegment]
    let paint: [TreemapSegmentPaint]
    private let indexByID: [TreemapSegment.ID: Int]
    private let indexByNodeID: [String: Int]
    private let hitTestIndex: TreemapHitTestIndex

    private init() {
        segments = []
        paint = []
        indexByID = [:]
        indexByNodeID = [:]
        hitTestIndex = TreemapHitTestIndex(segments: [])
    }

    init(
        segments: [TreemapSegment],
        color: (TreemapSegment, TreemapColorAppearance) -> Color = {
            TreemapColorResolver.color(for: $0.colorToken, appearance: $1)
        },
        sizePrefix: (TreemapSegment) -> String = { _ in "" },
        cancellationCheck: () throws -> Void = Task.checkCancellation
    ) throws {
        var indexByID: [TreemapSegment.ID: Int] = [:]
        var indexByNodeID: [String: Int] = [:]
        var paint: [TreemapSegmentPaint] = []
        indexByID.reserveCapacity(segments.count)
        indexByNodeID.reserveCapacity(segments.count)
        paint.reserveCapacity(segments.count)
        var sizeLabels: [Int64: String] = [:]
        try cancellationCheck()
        for (index, segment) in segments.enumerated() {
            try cancellationCheck()
            indexByID[segment.id] = index
            if let nodeID = segment.nodeID { indexByNodeID[nodeID] = index }
            let sizeLabel: String
            if let cached = sizeLabels[segment.totalSize] {
                sizeLabel = cached
            } else {
                sizeLabel = RadixFormatters.size(segment.totalSize)
                sizeLabels[segment.totalSize] = sizeLabel
            }
            paint.append(TreemapSegmentPaint(
                lightFill: color(segment, .light),
                darkFill: color(segment, .dark),
                sizeLabel: sizePrefix(segment) + sizeLabel,
                labelCharacterCount: segment.label.count
            ))
        }
        self.segments = segments
        self.paint = paint
        self.indexByID = indexByID
        self.indexByNodeID = indexByNodeID
        hitTestIndex = try TreemapHitTestIndex(segments: segments, cancellationCheck: cancellationCheck)
    }

    func segment(id: TreemapSegment.ID) -> TreemapSegment? {
        indexByID[id].map { segments[$0] }
    }

    func segment(nodeID: String?) -> TreemapSegment? {
        guard let nodeID else { return nil }
        return indexByNodeID[nodeID].map { segments[$0] }
    }

    func segment(at point: CGPoint, in size: CGSize) -> TreemapSegment? {
        hitTestIndex.segment(at: point, in: size)
    }
}

nonisolated struct TreemapSegmentPaint: Sendable {
    let lightFill: Color
    let darkFill: Color
    let sizeLabel: String
    let labelCharacterCount: Int
}
