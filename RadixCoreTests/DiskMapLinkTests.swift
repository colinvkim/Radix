import Combine
import Foundation
import Testing

@testable import RadixCore

@MainActor
struct DiskMapLinkTests {
    private let large = makeTestFileNode(id: "/root/large", name: "large", size: 9_000)
    private let small = makeTestFileNode(id: "/root/small", name: "small", size: 1)
    private let tiny = makeTestFileNode(id: "/root/tiny", name: "tiny", size: 1)

    private var store: FileTreeStore {
        let children = [large, small, tiny]
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: children)
        return FileTreeStore(root: root, childrenByID: [root.id: children])
    }

    @Test
    func testLegendHasTheTokensOfTheDrawnSegments() throws {
        let segments = SunburstLayout.segments(in: store, rootID: "/root", depthLimit: 1)
        let legend = DiskMapLegend.sunburst(segments, layoutID: "layout")

        #expect(legend.token(for: large.id) == segments.first { $0.nodeID == large.id }?.colorToken)
        // It is part of "Smaller Items", which has no color of its own.
        #expect(legend.token(for: small.id) == nil)
    }

    @Test
    func testHoveringDoesNotUpdateViewsThatReadTheLegend() {
        let link = DiskMapLink()
        var updates = 0
        let observation = link.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }
        let segments = SunburstLayout.segments(in: store, rootID: "/root", depthLimit: 1)

        link.updateLegend(.sunburst(segments, layoutID: "layout"))
        link.updateLegend(.sunburst(segments, layoutID: "layout"))
        link.setMapHover(large.id)
        link.setListHover(large.id)

        #expect(updates == 1)
        #expect(link.mapHover.value == large.id)
        #expect(link.listHover.value == large.id)
    }

    @Test
    func testListItemTooSmallToDrawHighlightsItsGroup() async throws {
        let model = SunburstChartModel()
        let treeStore = DiskMapTreeStore(store)
        _ = await model.loadLayout(treeStore: treeStore, rootID: "/root", depthLimit: 1, layoutID: "layout")

        model.setHoveredListItem(small.id, in: treeStore)
        #expect(model.hoveredSegment?.isAggregate == true)
        #expect(model.isHoveringListItem)

        model.setHoveredListItem(large.id, in: treeStore)
        #expect(model.hoveredSegment?.nodeID == large.id)

        model.setHoveredListItem("/elsewhere/file", in: treeStore)
        #expect(model.hoveredSegment == nil)
    }

    @Test
    func testLeavingTheListKeepsAHoverThatBelongsToTheMap() async throws {
        let model = SunburstChartModel()
        let treeStore = DiskMapTreeStore(store)
        _ = await model.loadLayout(treeStore: treeStore, rootID: "/root", depthLimit: 1, layoutID: "layout")
        let segment = try #require(model.segment(nodeID: large.id))

        model.setHoveredSegmentID(segment.id)
        model.setHoveredListItem(nil, in: treeStore)

        #expect(model.hoveredSegment?.nodeID == large.id)
        #expect(!model.isHoveringListItem)
    }

    @Test
    func testEverySelectedRowStaysLitInTheMap() async throws {
        let model = SunburstChartModel()
        let treeStore = DiskMapTreeStore(store)
        _ = await model.loadLayout(treeStore: treeStore, rootID: "/root", depthLimit: 1, layoutID: "layout")

        let segments = model.selectionOverlaySegments(
            selectedNodeID: large.id, selectedAncestorIDs: [],
            selectedNodeIDs: [large.id, small.id], treeStore: treeStore
        )

        #expect(segments.count == 2)
        #expect(segments.contains { $0.segment.nodeID == large.id })
        #expect(segments.contains { $0.segment.isAggregate })
    }
}
