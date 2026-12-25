import Foundation
import Testing

@testable import RadixCore

struct DiskMapColorBranchContextTests {
    @Test
    func testCancellationWhileAssigningColors() throws {
        var checks = 0
        #expect(throws: CancellationError.self) {
            try DiskMapColorBranchContext(
                visibleNodeIDs: (0..<10).map { "/root/\($0)" },
                cancellationCheck: {
                    checks += 1
                    if checks == 4 { throw CancellationError() }
                }
            )
        }
        #expect(checks == 4)
    }

    @Test
    func testItemsShareAColorOnlyOnceAllColorsAreTaken() throws {
        let ids = (0..<20).map { "/Users/me/Library/item-\($0)" }
        let indexes = try indexes(for: ids)

        #expect(Set(indexes.prefix(DiskMapPalette.hues.count)).count == DiskMapPalette.hues.count)
        #expect(zip(indexes, indexes.dropFirst()).allSatisfy { $0 != $1 })
    }

    @Test
    func testColorsDoNotDependOnTheRanking() throws {
        let ids = (0..<8).map { "/root/item-\($0)" }

        #expect(try indexes(for: ids) == Array(indexes(for: ids.reversed()).reversed()))
    }

    @Test
    @MainActor func testFreeSpaceTakesNoColor() throws {
        let volumeRoot = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [])
        let input = DiskMapFreeSpaceVisualization.input(
            snapshot: ScanSnapshot(
                target: ScanTarget(url: volumeRoot.url, kind: .volume),
                treeStore: FileTreeStore(root: volumeRoot, childrenByID: [:]),
                startedAt: .distantPast, finishedAt: .distantPast, scanWarnings: [], isComplete: true,
                volumeCapacity: VolumeCapacitySnapshot(totalCapacity: 100, availableCapacity: 40)
            ),
            focusNode: volumeRoot, showFreeSpace: true
        )
        let freeSpaceID = try #require(input.treeStore.freeSpaceNode).id
        let context = DiskMapColorBranchContext(
            visibleNodeIDs: [freeSpaceID, "/volume/a"], cancellationCheck: {}
        )

        #expect(context.branch(forNodeID: freeSpaceID) == nil)
        #expect(context.branch(forNodeID: "/volume/a")?.index == DiskMapPalette.preferredIndex(for: "/volume/a"))
    }

    private func indexes(for ids: [String]) throws -> [Int] {
        let context = DiskMapColorBranchContext(visibleNodeIDs: ids, cancellationCheck: {})
        return try ids.map { try #require(context.branch(forNodeID: $0)).index }
    }
}
