import SwiftUI
import Testing

@testable import RadixCore

@MainActor
struct SunburstZoomAnchorTests {
    private let frame = CGRect(x: 40, y: 20, width: 600, height: 600)

    /// Zooming into the middle of the sunburst would leave nothing but the middle in view.
    @Test(arguments: [1, 2, 3, 5])
    func zoomingInWithoutAPointerKeepsTheRingsInView(levels: Int) async throws {
        let model = await loadedModel(levels: levels)
        var transform = ChartViewportTransform.identity
        while transform.scale < ChartViewportTransform.maximumScale {
            transform = zoomedIn(transform, model: model, selection: nil)
            #expect(shareOfViewWithItems(transform, model: model) > 0.3, "at \(transform.scale)")
        }
    }

    @Test
    func zoomingInKeepsTheSelectedItemWhereItIs() async throws {
        let model = await loadedModel(levels: 2)
        let selection = "/root/b"
        let start = try #require(anchor(.identity, model: model, selection: selection))
        #expect(item(at: start, .identity, model: model) == selection)

        var transform = ChartViewportTransform.identity
        for _ in 0..<7 { transform = zoomedIn(transform, model: model, selection: selection) }

        #expect(transform.scale == ChartViewportTransform.maximumScale)
        #expect(item(at: start, transform, model: model) == selection)
    }

    @Test
    func zoomingInStaysAtAViewThatWasMovedToTheRings() async throws {
        let model = await loadedModel(levels: 3)
        let moved = ChartViewportTransform(scale: 3, offset: CGSize(width: 560, height: 0))
        #expect(anchor(moved, model: model, selection: nil) == nil)
    }

    private func loadedModel(levels: Int) async -> SunburstChartModel {
        var children = [makeTestFileNode(id: "/root/a", name: "a", size: 500), makeTestFileNode(id: "/root/b", name: "b", size: 300)]
        var childrenByID: [String: [FileNodeRecord]] = [:]
        if levels > 1 {
            let path = (1..<levels).map { "/root" + String(repeating: "/deep", count: $0) }
            var inner = makeTestFileNode(id: path.last! + "/file", name: "file", size: 200)
            for id in path.reversed() {
                let folder = makeTestDirectoryNode(id: id, name: "deep", children: [inner])
                childrenByID[id] = [inner]
                inner = folder
            }
            children.append(inner)
        }
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: children)
        childrenByID[root.id] = children
        let model = SunburstChartModel()
        _ = await model.loadLayout(
            treeStore: DiskMapTreeStore(FileTreeStore(root: root, childrenByID: childrenByID)),
            rootID: root.id, depthLimit: levels, layoutID: "layout"
        )
        return model
    }

    private func anchor(
        _ transform: ChartViewportTransform, model: SunburstChartModel, selection: String?
    ) -> CGPoint? {
        SunburstZoomAnchor.point(
            selectedNodeID: selection, segments: model.renderedSegments,
            centerRadius: model.renderedCenterRadius, transform: transform, in: frame
        )
    }

    private func zoomedIn(
        _ transform: ChartViewportTransform, model: SunburstChartModel, selection: String?
    ) -> ChartViewportTransform {
        transform.zoomed(
            by: ChartViewportTransform.zoomInFactor,
            anchor: anchor(transform, model: model, selection: selection), in: frame
        )
    }

    private func item(at point: CGPoint, _ transform: ChartViewportTransform, model: SunburstChartModel) -> String? {
        transform.localChartPoint(for: point, in: frame).flatMap { model.segment(at: $0.point, in: $0.size)?.nodeID }
    }

    private func shareOfViewWithItems(_ transform: ChartViewportTransform, model: SunburstChartModel) -> Double {
        let steps = stride(from: 10.0, to: 600, by: 20)
        let points = steps.flatMap { x in steps.map { CGPoint(x: frame.minX + x, y: frame.minY + $0) } }
        return Double(points.count { item(at: $0, transform, model: model) != nil }) / Double(points.count)
    }
}
