import Foundation
import Testing

@testable import RadixCore

@MainActor
struct DiskMapReadoutTests {
    private let documents = makeTestDirectoryNode(
        id: "/disk/Documents",
        name: "Documents",
        children: [
            makeTestFileNode(id: "/disk/Documents/a", name: "a", size: 250),
            makeTestFileNode(id: "/disk/Documents/b", name: "b", size: 150),
        ]
    )
    private let other = makeTestFileNode(id: "/disk/other", name: "other", size: 600)

    @Test
    func testFolderSaysItsSizeAndFileCount() {
        let root = makeTestDirectoryNode(id: "/disk", name: "Disk", children: [documents, other])

        let readout = DiskMapReadout.folder(root, in: treeStore(root: root))

        #expect(readout.title == "Disk")
        #expect(readout.size == RadixFormatters.size(1_000))
        #expect(readout.detail == "3 files")
        #expect(readout.status == nil)
    }

    @Test
    func testItemSaysItsShareOfTheOpenFolder() {
        let root = makeTestDirectoryNode(id: "/disk", name: "Disk", children: [documents, other])

        let readout = DiskMapReadout.item(documents, inFolder: root, treeStore: treeStore(root: root))

        #expect(readout.title == "Documents")
        #expect(readout.size == RadixFormatters.size(400))
        #expect(readout.detail == "40.0% of Disk")
    }

    @Test(arguments: [false, true])
    func testLocationLeavesOutTheOpenFolder(showsFreeSpace: Bool) {
        let file = makeTestFileNode(id: "/disk/Library/Caches/data", name: "data", size: 400)
        let caches = makeTestDirectoryNode(id: "/disk/Library/Caches", name: "Caches", children: [file])
        let library = makeTestDirectoryNode(id: "/disk/Library", name: "Library", children: [caches])
        let root = makeTestDirectoryNode(id: "/disk", name: "Disk", children: [library])
        let snapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "Disk", kind: .volume),
            treeStore: FileTreeStore(root: root, childrenByID: [
                root.id: [library], library.id: [caches], caches.id: [file]
            ]),
            startedAt: .now,
            finishedAt: .now,
            scanWarnings: [],
            isComplete: true,
            volumeCapacity: VolumeCapacitySnapshot(totalCapacity: 1_000, availableCapacity: 400)
        )
        let input = DiskMapFreeSpaceVisualization.input(
            snapshot: snapshot, focusNode: root, showFreeSpace: showsFreeSpace)
        func location(_ containerID: String, in folderID: String) -> String? {
            DiskMapReadout.location(
                inContainer: containerID, openFolderID: folderID, treeStore: input.treeStore)
        }

        #expect(location(caches.id, in: input.rootNode.id) == "Library › Caches")
        #expect(location(library.id, in: input.rootNode.id) == "Library")
        #expect(location(input.rootNode.id, in: input.rootNode.id) == nil)
        #expect(location(caches.id, in: library.id) == "Caches")
    }

    @Test
    func testSmallerItemsAreCounted() {
        #expect(DiskMapReadout.smallerItems(label: "Smaller", size: 1, count: 12).detail == "12 grouped items")
    }

    @Test
    func testUnreadContentsAndDiscardPileAreSaid() {
        let locked = makeTestFileNode(id: "/disk/locked", name: "locked", size: 1, isAccessible: false)
        let root = makeTestDirectoryNode(id: "/disk", name: "Disk", children: [locked, other])
        let store = treeStore(root: root, children: [locked, other])

        #expect(DiskMapReadout.folder(root, in: store).coverage == "Some contents couldn’t be read")
        #expect(DiskMapReadout.item(locked, inFolder: root, treeStore: store).coverage == "Limited access")
        #expect(
            DiskMapReadout.item(other, inFolder: root, treeStore: store, discardPileRole: .queuedRoot).status
                == "In Discard Pile")
    }

    @Test
    func testDiskWithFreeSpaceCountsOnlyUsedSpaceAsItsSize() {
        let root = makeTestDirectoryNode(id: "/disk", name: "Disk", children: [other])
        let snapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "Disk", kind: .volume),
            treeStore: FileTreeStore(root: root, childrenByID: [root.id: [other]]),
            startedAt: .now,
            finishedAt: .now,
            scanWarnings: [],
            isComplete: true,
            volumeCapacity: VolumeCapacitySnapshot(totalCapacity: 1_000, availableCapacity: 400)
        )
        let input = DiskMapFreeSpaceVisualization.input(snapshot: snapshot, focusNode: root, showFreeSpace: true)

        let readout = DiskMapReadout.folder(input.rootNode, in: input.treeStore)

        #expect(readout.size == RadixFormatters.size(600))
        #expect(readout.detail == "\(RadixFormatters.size(400)) free of \(RadixFormatters.size(1_000))")
    }

    /// The items that were found can add up to less than the disk holds, for one after a cleanup.
    @Test
    func testDiskKeepsItsCapacityWhenItemsAreMissing() throws {
        let root = makeTestDirectoryNode(id: "/disk", name: "Disk", children: [other])
        let snapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "Disk", kind: .volume),
            treeStore: FileTreeStore(root: root, childrenByID: [root.id: [other]]),
            startedAt: .now,
            finishedAt: .now,
            scanWarnings: [],
            isComplete: true,
            volumeCapacity: VolumeCapacitySnapshot(
                totalCapacity: other.allocatedSize * 10, availableCapacity: other.allocatedSize * 4)
        )
        let input = DiskMapFreeSpaceVisualization.input(snapshot: snapshot, focusNode: root, showFreeSpace: true)

        let readout = DiskMapReadout.folder(input.rootNode, in: input.treeStore)
        let item = DiskMapReadout.item(other, inFolder: input.rootNode, treeStore: input.treeStore)

        #expect(readout.size == RadixFormatters.size(other.allocatedSize * 6))
        #expect(
            readout.detail
                == "\(RadixFormatters.size(other.allocatedSize * 4)) free of \(RadixFormatters.size(other.allocatedSize * 10))"
        )
        #expect(item.detail == "\(try #require(RadixFormatters.percentage(part: 1, total: 10))) of Disk")
    }

    private func treeStore(root: FileNodeRecord, children: [FileNodeRecord]? = nil) -> DiskMapTreeStore {
        DiskMapTreeStore(FileTreeStore(root: root, childrenByID: [root.id: children ?? [documents, other]]))
    }
}
