import Combine
import CoreGraphics
import Foundation

/// Lays out the map of a comparison in the background and keeps the result.
@MainActor
final class ScanComparisonMapModel: ObservableObject {
    @Published private(set) var layout = TreemapChartLayout.empty
    @Published private(set) var layoutVersion = 0
    @Published private(set) var layoutReadiness = ChartLayoutReadiness()
    @Published private(set) var hoveredSegment: TreemapSegment?

    /// How long a new size has to hold before the tiles are laid out again.
    private static let resizeSettleDelay: Duration = .milliseconds(120)

    private let layoutRequests = ChartLayoutRequestCoordinator<TreemapChartLayout>()

    func hover(over segment: TreemapSegment?) {
        guard hoveredSegment?.id != segment?.id else { return }
        hoveredSegment = segment
    }

    func load(_ request: ScanComparisonMapRequest, size: CGSize, layoutID: String) async {
        if layoutReadiness.renderedLayoutID == layoutID {
            // Only the size changed. The current tiles stretch to fit in the meantime.
            try? await Task.sleep(for: Self.resizeSettleDelay)
            guard !Task.isCancelled else { return }
        } else if let layout = ImmediateChartLayout.run({
            try ScanComparisonMapLayout.layout(for: request, size: size, cancellationCheck: $0)
        }) {
            layoutRequests.cancel()
            layoutReadiness.start()
            layoutReadiness.succeed(layoutID: layoutID)
            apply(layout)
            return
        }

        hover(over: nil)
        layoutReadiness.start()
        let pending = layoutRequests.start {
            try await ScanComparisonMapLayout.layoutInBackground(for: request, size: size)
        }
        guard let outcome = await layoutRequests.outcome(for: pending),
              let layout = layoutReadiness.finish(outcome, layoutID: layoutID) else { return }
        apply(layout)
    }

    private func apply(_ layout: TreemapChartLayout) {
        BackgroundReleaseQueue.shared.discard(self.layout)
        hoveredSegment = nil
        self.layout = layout
        layoutVersion &+= 1
    }

    /// The tiles of `path`, on either side.
    func segments(at path: String?) -> [TreemapSegment] {
        guard let path else { return [] }
        return ScanComparisonSide.allCases.compactMap { layout.segment(nodeID: $0.nodeID(for: path)) }
    }

    /// The path of the next tile in a direction. Starts from the larger tile when there are two.
    func nextPath(
        from path: String?,
        moving direction: ChartSpatialSelectionDirection,
        in size: CGSize
    ) -> String? {
        let selected = segments(at: path).max { $0.totalSize < $1.totalSize }
        let tiles = layout.segments.filter { $0.nodeID != nil && (selected != nil || $0.depth == 0) }
        let candidates = tiles.compactMap { segment in
            segment.nodeID.map {
                ChartRectangleSelectionCandidate(
                    nodeID: $0, frame: TreemapRenderer.navigationRect(for: segment, in: size)
                )
            }
        }
        // The other tile of the same item would leave the selection where it is.
        return ChartRectangleSpatialSelection.nextNodeID(
            from: selected?.nodeID,
            moving: direction,
            among: candidates.filter {
                $0.nodeID == selected?.nodeID || ScanComparisonSide.path(ofNodeID: $0.nodeID) != path
            }
        ).map(ScanComparisonSide.path(ofNodeID:))
    }
}
