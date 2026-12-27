import SwiftUI

/// Where the sunburst zooms in when no pointer says so, such as with a button or a menu command.
///
/// The middle of the sunburst holds no items, so zooming into it would push every ring out of view.
nonisolated enum SunburstZoomAnchor {
    /// The selected item if it is in view. Otherwise the largest item, for as long as the middle
    /// of the view is inside the rings, or nil to zoom into the middle of the view.
    static func point(
        selectedNodeID: String?,
        segments: [SunburstSegment],
        centerRadius: CGFloat,
        transform: ChartViewportTransform,
        in baseFrame: CGRect
    ) -> CGPoint? {
        let frame = transform.frame(for: baseFrame)
        if let selectedNodeID, let selected = segments.first(where: { $0.nodeID == selectedNodeID }) {
            let point = midpoint(of: selected, in: frame)
            if baseFrame.contains(point) { return point }
        }

        let distance = hypot(baseFrame.midX - frame.midX, baseFrame.midY - frame.midY)
        guard distance < centerRadius * frame.width / 2 else { return nil }
        let largest = segments.lazy
            .filter { $0.depth == 0 && !DiskMapFreeSpaceVisualization.isCapacityNodeID($0.nodeID) }
            .max { $0.totalSize < $1.totalSize }
        return largest.map { midpoint(of: $0, in: frame) }.flatMap { baseFrame.contains($0) ? $0 : nil }
    }

    private static func midpoint(of segment: SunburstSegment, in frame: CGRect) -> CGPoint {
        // Angles run clockwise from the top.
        let angle = (segment.startAngle.radians + segment.endAngle.radians) / 2 - .pi / 2
        let radius = (segment.innerRadius + segment.outerRadius) / 2 * frame.width / 2
        return CGPoint(x: frame.midX + cos(angle) * radius, y: frame.midY + sin(angle) * radius)
    }
}
