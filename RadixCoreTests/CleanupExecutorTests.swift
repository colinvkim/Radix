import Foundation
import Testing

@testable import RadixCore

@MainActor
struct CleanupExecutorTests {
    private struct Failure: Error {}

    private let first = makeTestFileNode(
        id: "/scan/first", name: "first", fileIdentity: FileIdentity(device: 1, inode: 1, birthTime: Date(timeIntervalSince1970: 1))
    )
    private let second = makeTestFileNode(
        id: "/scan/second", name: "second", fileIdentity: FileIdentity(device: 1, inode: 2, birthTime: Date(timeIntervalSince1970: 1))
    )
    private let trashFlow = TrashFlowController()
    private let discardPile = DiscardPileModel()
    private let scan = ScanCoordinator(scanService: IncrementalScanService())
    private let navigation = WorkspaceNavigationModel()

    private func makeExecutor(
        _ actions: AppSystemActions, restartScan: @escaping CleanupExecutor.RestartScan = { _, _, _ in false }
    ) -> CleanupExecutor {
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [first, second])
        let snapshot = makeTestSnapshot(
            root: root, store: FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        )
        scan.restoreCompletedSnapshot(snapshot)
        navigation.updateScanContext(snapshot: snapshot)
        discardPile.replace(DiscardPileState(marks: [first, second].map { .init(node: $0, scannedAt: .now) }))
        return CleanupExecutor(
            systemActions: actions, trashFlow: trashFlow, discardPile: discardPile, scanCoordinator: scan,
            navigation: navigation, sidebar: SidebarModel(
                recentTargetStore: RecentTargetStore(persistence: TestRecentTargetPersistence(), isAvailable: { _ in true }),
                preferredSmartTargetIDs: { [] }
            ),
            cache: SidebarScanCacheController(maxTotalNodeCount: 100), restartScan: restartScan
        )
    }

    @Test
    func testMoveThatFailsPartwayOnlyForgetsWhatMoved() async throws {
        var actions = AppSystemActions.inert
        let second = second
        actions.moveToTrash = { node in
            if node == second { throw Failure() }
            return TrashMoveOutcome(.matches)
        }
        let executor = makeExecutor(actions)
        var events: [String] = []
        executor.onFilesRemoved = { events.append("removed") }
        executor.onMove = { nodes, tree in
            events.append("moved " + nodes.map(\.name).joined())
            #expect(tree?.node(id: "/scan/first") != nil)
        }
        executor.onError = { events.append($0 is Failure ? "error" : "other error") }

        executor.moveToTrash([first, second], discardPileBatch: nil)
        #expect(trashFlow.hiddenNodeIDs(in: scan.snapshot?.id) == [first.id, second.id])
        try await waitUntil("the move finishes") { !trashFlow.isMovingFiles }

        #expect(events == ["removed", "moved first", "error"])
        #expect(discardPile.state.nodeIDs == [second.id])
        #expect(scan.fileTreeStore?.node(id: first.id) == nil)
        #expect(scan.fileTreeStore?.node(id: second.id) != nil)
        #expect(trashFlow.optimisticTrashVisibility.nodes.isEmpty)
    }

    @Test(arguments: [false, true])
    func testUnfinishedDeletionScansAgainOrClosesTheScan(canRestart: Bool) async throws {
        var actions = AppSystemActions.inert
        actions.deletePermanently = { _, _, _, _, _ in .incomplete(error: Failure()) }
        var restarted: [String] = []
        let executor = makeExecutor(actions) { target, snapshot, _ in
            restarted.append(target.id)
            #expect(snapshot != nil)
            return canRestart
        }
        var events: [String] = []
        executor.onError = { _ in events.append("error") }
        executor.onDeletionFinished = { events.append("finished") }

        executor.deletePermanently([first], batch: .init(
            unavailable: [], resolvedURLsByOperationID: [first.id: first.url], coveredMarks: [:],
            newestChanges: [first.id: .init(timespec())], scanDifferences: [:]
        ))
        try await waitUntil("the deletion finishes") { !trashFlow.isMovingFiles }

        #expect(restarted == ["/scan"])
        #expect((scan.snapshot != nil) == canRestart)
        #expect(events == ["error", "finished"])
        #expect(discardPile.state.nodeIDs == [first.id, second.id])
    }
}
