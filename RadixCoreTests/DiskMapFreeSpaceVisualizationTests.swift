import Foundation
import Testing

@testable import RadixCore

@MainActor
struct DiskMapFreeSpaceVisualizationTests {
    @Test
    func testVolumeRootAddsRecordedFreeSpaceToScannedAllocation() throws {
        let used = makeTestFileNode(id: "/volume/used.bin", name: "used.bin", size: 60)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [used])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [used]])
        let snapshot = makeSnapshot(
            store: store,
            capacity: VolumeCapacitySnapshot(totalCapacity: 100, availableCapacity: 40, availableCapacityForImportantUsage: 70)
        )
        let largerFreeSpaceSnapshot = makeSnapshot(
            store: store,
            capacity: VolumeCapacitySnapshot(totalCapacity: 140, availableCapacity: 80)
        )

        let input = DiskMapFreeSpaceVisualization.input(
            snapshot: snapshot,
            focusNode: root,
            showFreeSpace: true
        )
        let largerFreeSpaceInput = DiskMapFreeSpaceVisualization.input(
            snapshot: largerFreeSpaceSnapshot,
            focusNode: root,
            showFreeSpace: true
        )
        let segments = SunburstLayout.segments(in: input.treeStore, rootID: input.rootNode.id, depthLimit: 1)
        let freeSegment = try #require(segments.first { DiskMapFreeSpaceVisualization.isFreeSpaceNodeID($0.nodeID) })
        let usedSegment = try #require(segments.first { $0.nodeID == used.id })
        let largerFreeSpaceUsedSegment = try #require(
            SunburstLayout.segments(
                in: largerFreeSpaceInput.treeStore,
                rootID: largerFreeSpaceInput.rootNode.id,
                depthLimit: 1
            )
            .first { $0.nodeID == used.id })

        #expect(input.rootNode.allocatedSize == 100)
        #expect(usedSegment.totalSize == 60)
        #expect(usedSegment.colorToken.role == .normal)
        #expect(
            SunburstColorResolver.components(for: usedSegment.colorToken)
                == SunburstColorResolver.components(for: largerFreeSpaceUsedSegment.colorToken))
        // The volume's own items sit on the inner ring, and free space closes the circle.
        #expect(usedSegment.depth == 0)
        #expect(segments.last { $0.depth == 0 }?.id == freeSegment.id)
        #expect(input.treeStore.freeSpaceNode?.id == freeSegment.nodeID)
        #expect(input.treeStore.isChild(used.id, of: input.rootNode.id))
        #expect(freeSegment.label == "Free Space")
        let freeNodeID = try #require(freeSegment.nodeID)
        #expect(input.treeStore.freeSpaceDetail(for: freeNodeID) == "Free space at scan time\nAbout 30 bytes reclaimable")
        #expect(largerFreeSpaceInput.treeStore.freeSpaceDetail(for: freeNodeID) == "Free space at scan time")
        #expect(freeSegment.totalSize == 40)
        #expect(freeSegment.colorToken.role == .freeSpace)
        #expect(abs((segmentFraction(freeSegment)) - (0.4)) <= 0.0001)
        #expect(snapshot.treeStore.node(id: freeSegment.nodeID) == nil)
    }

    /// The maps and the text have to say the same after a cleanup, which leaves the volume's
    /// recorded capacity as it was.
    @Test
    func testMapsKeepTheirProportionsAfterACleanup() throws {
        let removed = makeTestFileNode(id: "/volume/removed.bin", name: "removed.bin", size: 500_000_000)
        let kept = makeTestFileNode(id: "/volume/kept.bin", name: "kept.bin", size: 100_000_000)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [removed, kept])
        let snapshot = makeSnapshot(
            store: FileTreeStore(root: root, childrenByID: [root.id: [removed, kept]]),
            capacity: VolumeCapacitySnapshot(totalCapacity: 1_000_000_000, availableCapacity: 400_000_000)
        )
        let cleaned = try #require(try snapshot.removingNodes(ids: [removed.id], cancellationCheck: {}))

        for (scan, unlistedShare) in [(snapshot, 0.0), (cleaned, 0.5)] {
            let input = DiskMapFreeSpaceVisualization.input(snapshot: scan, focusNode: scan.root, showFreeSpace: true)
            let id = input.rootNode.id
            let sunburst = SunburstLayout.segments(in: input.treeStore, rootID: id, depthLimit: 1)
            let treemap = try TreemapLayout.segments(
                in: input.treeStore, rootID: id, depthLimit: 1, size: CGSize(width: 1_000, height: 1_000),
                cancellationCheck: {}
            )
            let area = treemap.reduce(0) { $0 + $1.rect.width * $1.rect.height }
            func expectShare(_ share: Double, _ matches: (String?) -> Bool) {
                #expect(abs((sunburst.first { matches($0.nodeID) }.map(segmentFraction) ?? 0) - share) < 0.001)
                let tile = treemap.first { matches($0.nodeID) }?.rect ?? .zero
                #expect(abs(tile.width * tile.height / area - share) < 0.02)
            }

            #expect(input.rootNode.allocatedSize == 1_000_000_000)
            expectShare(0.4, DiskMapFreeSpaceVisualization.isFreeSpaceNodeID)
            expectShare(0.1) { $0 == kept.id }
            expectShare(unlistedShare, DiskMapFreeSpaceVisualization.isUnlistedSpaceNodeID)
            #expect(DiskMapReadout.folder(input.rootNode, in: input.treeStore).size == RadixFormatters.size(600_000_000))
        }
    }

    /// Contents that add up to more than the space in use would shrink the free space.
    @Test(arguments: [(100_000_000, false), (1_000_000_000_000, true)] as [(Int64, Bool)])
    func testFreeSpaceIsLeftOutWhenTheContentsWouldDistortIt(totalCapacity: Int64, showsFreeSpace: Bool) {
        let available = totalCapacity * 4 / 10
        let overlap: Int64 = 20_000_000
        let file = makeTestFileNode(id: "/volume/a.bin", name: "a.bin", size: totalCapacity - available + overlap)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [file])
        let snapshot = makeSnapshot(
            store: FileTreeStore(root: root, childrenByID: [root.id: [file]]),
            capacity: VolumeCapacitySnapshot(totalCapacity: totalCapacity, availableCapacity: available)
        )
        let input = DiskMapFreeSpaceVisualization.input(snapshot: snapshot, focusNode: root, showFreeSpace: true)

        #expect((input.treeStore.freeSpaceNode != nil) == showsFreeSpace)
    }

    /// Space that no item accounts for is not one of the "Smaller Items", which highlight for
    /// the volume's own small items.
    @Test
    func testSmallerItemsOfAVolumeAreItsOwn() async throws {
        let large = makeTestFileNode(id: "/volume/large", name: "large", size: 499_950_000_000)
        let small = (0..<1_000).map {
            makeTestFileNode(id: "/volume/small\($0)", name: "small\($0)", size: 100_000_000)
        }
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [large] + small)
        let snapshot = makeSnapshot(
            store: FileTreeStore(root: root, childrenByID: [root.id: [large] + small]),
            capacity: VolumeCapacitySnapshot(totalCapacity: 1_000_000_000_000, availableCapacity: 400_000_000_000)
        )
        let input = DiskMapFreeSpaceVisualization.input(snapshot: snapshot, focusNode: root, showFreeSpace: true)
        let rootID = input.rootNode.id
        let sunburst = SunburstChartModel()
        _ = await sunburst.loadLayout(treeStore: input.treeStore, rootID: rootID, depthLimit: 1, layoutID: "layout")
        let treemap = TreemapChartModel()
        _ = await treemap.loadLayout(
            treeStore: input.treeStore, rootID: rootID, depthLimit: 1,
            size: CGSize(width: 600, height: 400), layoutID: "layout"
        )

        sunburst.setHoveredListItem(small[0].id, in: input.treeStore)
        treemap.setHoveredListItem(small[0].id, in: input.treeStore)
        let ring = try #require(sunburst.hoveredSegment)
        let tile = try #require(treemap.hoveredSegment)
        #expect(ring.isAggregate && tile.isAggregate)
        #expect([ring.groupedItemCount, tile.groupedItemCount] == [1_000, 1_000])
        #expect([ring.totalSize, tile.totalSize] == [100_000_000_000, 100_000_000_000])
        #expect(sunburst.renderedSegments.contains { DiskMapFreeSpaceVisualization.isUnlistedSpaceNodeID($0.nodeID) })
        #expect(treemap.renderedSegments.contains { DiskMapFreeSpaceVisualization.isUnlistedSpaceNodeID($0.nodeID) })
    }

    @Test
    func testUnlistedSpaceHasNoColorAndCannotBeSelected() throws {
        let used = makeTestFileNode(id: "/volume/used.bin", name: "used.bin", size: 10)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [used])
        let input = DiskMapFreeSpaceVisualization.input(
            snapshot: makeSnapshot(
                store: FileTreeStore(root: root, childrenByID: [root.id: [used]]),
                capacity: VolumeCapacitySnapshot(totalCapacity: 100, availableCapacity: 40)
            ),
            focusNode: root,
            showFreeSpace: true
        )
        let segments = SunburstLayout.segments(in: input.treeStore, rootID: input.rootNode.id, depthLimit: 1)
        let unlisted = try #require(
            segments.first { DiskMapFreeSpaceVisualization.isUnlistedSpaceNodeID($0.nodeID) })

        #expect(unlisted.totalSize == 50)
        #expect(unlisted.colorToken.role == .aggregate)
        #expect(
            ChartNodeClick.resolve(
                nodeID: unlisted.nodeID, clickCount: 1, discardPileOverlay: .empty, treeStore: input.treeStore
            ) == .clearSelection)
    }

    @Test
    func testContainersIncludeTheRootAboveTheScanAndItsFreeSpace() {
        let used = makeTestFileNode(id: "/volume/used.bin", name: "used.bin", size: 60)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [used])
        let input = DiskMapFreeSpaceVisualization.input(
            snapshot: makeSnapshot(
                store: FileTreeStore(root: root, childrenByID: [root.id: [used]]),
                capacity: VolumeCapacitySnapshot(totalCapacity: 150, availableCapacity: 40)
            ),
            focusNode: root,
            showFreeSpace: true
        )
        let tree = input.treeStore
        let top = input.rootNode.id
        let freeSpace = tree.children(of: top).map(\.id).first { DiskMapFreeSpaceVisualization.isFreeSpaceNodeID($0) }!
        let unlisted = tree.children(of: top).map(\.id).first { DiskMapFreeSpaceVisualization.isUnlistedSpaceNodeID($0) }!
        let all = [top, root.id, used.id, freeSpace, unlisted]

        for id in all + ["/missing"] {
            for excluded in [[], [id]] as [Set<String>] {
                for containers in [[top], [root.id], [top, root.id], [used.id], Set(all)] as [Set<String>] {
                    let expected = excluded.isEmpty
                        ? tree.path(to: id).dropLast().last { containers.contains($0.id) }.map { [$0.id] } ?? []
                        : []
                    #expect(tree.nearestContainerIDs(of: [id], excluding: excluded, in: containers) == Set(expected))
                }
            }
        }
    }

    @Test
    func testFreeSpaceRequiresSettingAndFocusedVolumeRoot() {
        let file = makeTestFileNode(id: "/folder/file.txt", name: "file.txt", size: 10)
        let folderRoot = makeTestDirectoryNode(id: "/folder", name: "folder", children: [file])
        let folderStore = FileTreeStore(root: folderRoot, childrenByID: [folderRoot.id: [file]])
        let capacity = VolumeCapacitySnapshot(totalCapacity: 100, availableCapacity: 90)
        let folderSnapshot = makeSnapshot(store: folderStore, capacity: capacity, kind: .folder)

        let folderInput = DiskMapFreeSpaceVisualization.input(
            snapshot: folderSnapshot,
            focusNode: folderRoot,
            showFreeSpace: true
        )

        #expect(folderInput.rootNode.id == folderRoot.id)
        #expect(folderInput.rootNode.allocatedSize == folderRoot.allocatedSize)

        let child = makeTestDirectoryNode(id: "/volume/child", name: "child", children: [file])
        let volumeRoot = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [child])
        let volumeStore = FileTreeStore(root: volumeRoot, childrenByID: [volumeRoot.id: [child]])
        let volumeSnapshot = makeSnapshot(store: volumeStore, capacity: capacity)
        let disabledInput = DiskMapFreeSpaceVisualization.input(
            snapshot: volumeSnapshot,
            focusNode: volumeRoot,
            showFreeSpace: false
        )
        #expect(disabledInput.rootNode.id == volumeRoot.id)

        let focusedChildInput = DiskMapFreeSpaceVisualization.input(
            snapshot: volumeSnapshot,
            focusNode: child,
            showFreeSpace: true
        )

        #expect(focusedChildInput.rootNode.id == child.id)
        #expect(
            !(focusedChildInput.treeStore.children(of: focusedChildInput.rootNode.id).contains {
                DiskMapFreeSpaceVisualization.isFreeSpaceNodeID($0.id)
            }))
        #expect(!(DiskMapFreeSpaceVisualization.isFreeSpaceNodeID("/tmp/file#radix-free-space")))
    }

    @Test(arguments: [
        nil,
        VolumeCapacitySnapshot(totalCapacity: 500_000_000, availableCapacity: 0),
        VolumeCapacitySnapshot(totalCapacity: 500_000_000, availableCapacity: 400_000_000)
    ] as [VolumeCapacitySnapshot?])
    func testFreeSpaceOmittedForMissingOrZeroCapacityAndOverlappingAllocations(
        capacity: VolumeCapacitySnapshot?
    ) {
        let file = makeTestFileNode(id: "/volume/file.bin", name: "file.bin", size: 200_000_000)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [file])
        let snapshot = makeSnapshot(
            store: FileTreeStore(root: root, childrenByID: [root.id: [file]]),
            capacity: capacity
        )

        let input = DiskMapFreeSpaceVisualization.input(
            snapshot: snapshot,
            focusNode: root,
            showFreeSpace: true
        )

        #expect(input.rootNode.id == root.id)
        #expect(input.treeStore.children(of: root.id).map(\.id) == [file.id])
    }

    @Test
    func testUpdatedVolumeContentsRequestANewChartLayout() throws {
        let used = makeTestFileNode(id: "/volume/used.bin", name: "used.bin", size: 60)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [used])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [used]])
        let snapshot = makeSnapshot(
            store: store,
            capacity: VolumeCapacitySnapshot(totalCapacity: 130, availableCapacity: 40)
        )

        func layoutID(for scan: ScanSnapshot) -> String {
            DiscardPileVisualizationPresentation(
                snapshot: scan, focusNode: scan.root, showFreeSpace: true,
                maxRenderedDepth: 6, discardPileRootNodeIDs: []
            ).layoutID
        }

        let resized = makeTestFileNode(id: used.id, name: used.name, size: 90)
        let updatedRoot = makeTestDirectoryNode(id: root.id, name: root.name, children: [resized])
        let updatedStore = FileTreeStore(root: updatedRoot, childrenByID: [updatedRoot.id: [resized]])
        let updated = try #require(snapshot.replacingNode(id: root.id, with: updatedStore))

        #expect(updated.id == snapshot.id)
        #expect(layoutID(for: updated) != layoutID(for: snapshot))
    }

    @Test
    func testFreeSpaceNodeCannotBecomeSelectionOrFileActionTarget() throws {
        let used = makeTestFileNode(id: "/volume/used.bin", name: "used.bin", size: 60)
        let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [used])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [used]])
        let snapshot = makeSnapshot(
            store: store,
            capacity: VolumeCapacitySnapshot(totalCapacity: 100, availableCapacity: 40)
        )
        let input = DiskMapFreeSpaceVisualization.input(
            snapshot: snapshot,
            focusNode: root,
            showFreeSpace: true
        )
        let freeNode = try #require(
            input.treeStore.children(of: input.rootNode.id).first {
                DiskMapFreeSpaceVisualization.isFreeSpaceNodeID($0.id)
            })

        #expect(!(freeNode.supportsFileActions))
        #expect(
            FileNodeActionAvailability(node: freeNode, activeTarget: snapshot.target)
                == FileNodeActionAvailability(
                    canOpen: false,
                    canPreviewWithQuickLook: false,
                    canRevealInFinder: false,
                    canCopyPath: false,
                    canMoveToTrash: false
                ))

        let navigation = WorkspaceNavigationModel()
        navigation.updateScanContext(snapshot: snapshot)
        navigation.select(nodeID: freeNode.id)

        #expect(navigation.selectedNodeID == nil)
        #expect(navigation.selectedNodeIDs.isEmpty)
    }

    private func makeSnapshot(
        store: FileTreeStore,
        capacity: VolumeCapacitySnapshot?,
        kind: ScanTargetKind = .volume
    ) -> ScanSnapshot {
        ScanSnapshot(
            target: ScanTarget(url: store.root.url, kind: kind),
            treeStore: store,
            startedAt: .distantPast,
            finishedAt: .distantPast,
            scanWarnings: [],
            isComplete: true,
            volumeCapacity: capacity
        )
    }

    private func segmentFraction(_ segment: SunburstSegment) -> Double {
        (segment.endAngle.radians - segment.startAngle.radians) / (.pi * 2)
    }
}
