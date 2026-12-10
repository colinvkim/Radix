import Foundation
import Testing

@testable import RadixCore

@MainActor
struct ChartNodeClickTests {
    @Test
    func testClickOutsideAnyItemClearsSelectionOnlyOnSingleClick() throws {
        let fixture = try makeFixture()

        #expect(fixture.resolve(nil, clickCount: 1) == .clearSelection)
        #expect(fixture.resolve(nil, clickCount: 2) == nil)
        #expect(fixture.resolve(fixture.freeSpaceID, clickCount: 1) == .clearSelection)
        #expect(fixture.resolve(fixture.freeSpaceID, clickCount: 2) == nil)
    }

    @Test
    func testSingleClickSelectsAndDoubleClickZoomsOnlyIntoFolders() throws {
        let fixture = try makeFixture()

        #expect(fixture.resolve(fixture.folder.id, clickCount: 1) == .select(fixture.folder.id))
        #expect(fixture.resolve(fixture.folder.id, clickCount: 2) == .zoom(fixture.folder.id))
        #expect(fixture.resolve(fixture.file.id, clickCount: 2) == .select(fixture.file.id))
    }

    @Test
    func testItemsMovingToTrashIgnoreClicks() throws {
        let fixture = try makeFixture()
        let overlay = DiscardPileVisualizationOverlay(
            renderedNodeIDs: [fixture.folder.id, fixture.file.id],
            movingToTrashRootNodeIDs: [fixture.folder.id],
            treeStore: fixture.treeStore
        )

        #expect(fixture.resolve(fixture.folder.id, clickCount: 1, overlay: overlay) == nil)
        #expect(fixture.resolve(fixture.folder.id, clickCount: 2, overlay: overlay) == nil)
        #expect(fixture.resolve(fixture.file.id, clickCount: 1, overlay: overlay) == .select(fixture.file.id))
    }

    private struct Fixture {
        let folder: FileNodeRecord
        let file: FileNodeRecord
        let freeSpaceID: FileNodeRecord.ID
        let treeStore: DiskMapTreeStore

        func resolve(
            _ nodeID: FileNodeRecord.ID?,
            clickCount: Int,
            overlay: DiscardPileVisualizationOverlay = .empty
        ) -> ChartNodeClick? {
            ChartNodeClick.resolve(
                nodeID: nodeID,
                clickCount: clickCount,
                discardPileOverlay: overlay,
                treeStore: treeStore
            )
        }
    }

    private func makeFixture() throws -> Fixture {
        let nested = makeTestFileNode(id: "/volume/folder/nested.bin", name: "nested.bin", size: 20)
        let folder = makeTestDirectoryNode(id: "/volume/folder", name: "folder", children: [nested])
        let file = makeTestFileNode(id: "/volume/file.bin", name: "file.bin", size: 40)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [folder, file])
        let store = FileTreeStore(
            root: root,
            childrenByID: [root.id: [folder, file], folder.id: [nested]]
        )
        let snapshot = ScanSnapshot(
            target: ScanTarget(url: root.url, kind: .volume),
            treeStore: store,
            startedAt: .distantPast,
            finishedAt: .distantPast,
            scanWarnings: [],
            isComplete: true,
            volumeCapacity: VolumeCapacitySnapshot(totalCapacity: 100, availableCapacity: 40)
        )
        let input = DiskMapFreeSpaceVisualization.input(snapshot: snapshot, focusNode: root, showFreeSpace: true)
        let freeSpace = try #require(
            input.treeStore.children(of: input.rootNode.id).first {
                DiskMapFreeSpaceVisualization.isFreeSpaceNodeID($0.id)
            }
        )
        return Fixture(folder: folder, file: file, freeSpaceID: freeSpace.id, treeStore: input.treeStore)
    }
}
