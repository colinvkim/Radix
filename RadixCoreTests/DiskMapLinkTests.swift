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
        let legend = DiskMapLegend.sunburst(segments)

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

        link.updateLegend(.sunburst(segments))
        link.updateLegend(.sunburst(segments))
        link.setMapHover(large.id)
        link.setListHover(large.id)

        #expect(updates == 1)
        #expect(link.mapHover.value == large.id)
        #expect(link.listHover.value == large.id)
    }

    /// A larger treemap has room for items that were part of "Smaller Items".
    @Test
    func testResizingTheTreemapUpdatesTheLegend() throws {
        let names = [("a", 9_000), ("b", 10), ("c", 8)]
        let files = names.map { makeTestFileNode(id: "/root/\($0.0)", name: $0.0, size: Int64($0.1)) }
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: files)
        let store = FileTreeStore(root: root, childrenByID: [root.id: files])
        func segments(_ size: CGSize) throws -> [TreemapSegment] {
            try TreemapLayout.segments(in: store, rootID: root.id, depthLimit: 1, size: size, cancellationCheck: {})
        }
        let link = DiskMapLink()

        link.updateLegend(.treemap(try segments(CGSize(width: 300, height: 200))))
        #expect(link.legend.token(for: "/root/b") == nil)

        link.updateLegend(.treemap(try segments(CGSize(width: 3_000, height: 2_000))))
        #expect(link.legend.token(for: "/root/b") != nil)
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

    /// Search results can be inside a folder whose own small items are grouped.
    @Test
    func testListItemInAFolderHighlightsTheGroupOfItsFolder() async throws {
        let folderChildren = [
            makeTestFileNode(id: "/root/folder/large", name: "large", size: 9_000),
            makeTestFileNode(id: "/root/folder/small", name: "small", size: 1),
            makeTestFileNode(id: "/root/folder/tiny", name: "tiny", size: 1)
        ]
        let folder = makeTestDirectoryNode(id: "/root/folder", name: "folder", children: folderChildren)
        let rootChildren = [large, folder, small, tiny]
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: rootChildren)
        let treeStore = DiskMapTreeStore(FileTreeStore(
            root: root, childrenByID: [root.id: rootChildren, folder.id: folderChildren]
        ))
        let model = TreemapChartModel()
        _ = await model.loadLayout(
            treeStore: treeStore, rootID: root.id, depthLimit: 2,
            size: CGSize(width: 600, height: 400), layoutID: "layout"
        )

        model.setHoveredListItem(small.id, in: treeStore)
        #expect(model.hoveredSegment?.isAggregate == true)
        #expect(model.hoveredSegment?.containerNodeID == root.id)

        model.setHoveredListItem("/root/folder/small", in: treeStore)
        #expect(model.hoveredSegment?.isAggregate == true)
        #expect(model.hoveredSegment?.containerNodeID == folder.id)

        let sunburst = SunburstChartModel()
        _ = await sunburst.loadLayout(treeStore: treeStore, rootID: root.id, depthLimit: 2, layoutID: "layout")
        sunburst.setHoveredListItem("/root/folder/small", in: treeStore)
        #expect(sunburst.hoveredSegment?.isAggregate == true)
        #expect(sunburst.hoveredSegment?.containerNodeID == folder.id)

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
