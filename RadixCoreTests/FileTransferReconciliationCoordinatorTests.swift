import AppKit
import Combine
import Foundation
import Testing

@testable import RadixCore

@MainActor
struct FileTransferReconciliationCoordinatorTests {
    @Test(arguments: TransferExpansionOutcome.allCases)
    func deferredTransferDrainsAfterEveryExpansionOutcome(outcome: TransferExpansionOutcome) async throws {
        let fixture = makeTransferFixture(includeSummary: true)
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        let summary = try #require(fixture.summary)
        var expansionResult: ScanExpansionResult?
        harness.scan.expandSummarizedNode(summary, options: fixture.options) {
            expansionResult = $0
        }
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        await Task.yield()
        #expect(harness.service.requests.count == 1)
        #expect(harness.scan.expandingNodeID == summary.id)

        switch outcome {
        case .success:
            harness.service.finish(index: 0, snapshot: makeTransferExpansionSnapshot(summary))
        case .failure:
            harness.service.fail(index: 0)
        case .cancellation:
            harness.scan.stopScan(resetState: false)
        }
        try await waitUntil("queued transfer after expansion \(outcome)") {
            harness.service.rescanRequests.count == 1
        }
        #expect(expansionResult != nil)
        let request = try #require(harness.service.rescanRequests.first)
        #expect(request.target == fixture.snapshot.target)
        #expect(request.forcedPaths == [fixture.sourceTarget.id])
        let baseline = try #require(request.baseline)
        if outcome == .success {
            #expect(baseline.treeStore.node(id: summary.id)?.isAutoSummarized == false)
        }
        harness.service.finish(index: 1, snapshot: baseline)
        try await waitUntil("queued transfer completes") { !harness.scan.isScanOperationInProgress }
    }

    @Test
    func retainedParentRefreshUpdatesSiblingAndPreservesDisplayedChildIdentity() async throws {
        let fixture = makeTransferFixture()
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        try await harness.navigate(to: fixture.sourceTarget, options: fixture.options)
        let child = try #require(harness.scan.snapshot)
        harness.reconciliation.fileTransferDidEnd(
            FileTransfer(snapshot: child, nodes: [fixture.sourceFile], operation: .move)
        )
        try await waitUntil("parent reconciliation starts") { harness.service.rescanRequests.count == 1 }
        let request = try #require(harness.service.rescanRequests.first)
        #expect(request.target == fixture.snapshot.target)
        #expect(request.baseline?.id == fixture.snapshot.id)
        #expect(request.options == fixture.options)
        #expect(request.forcedPaths == [fixture.sourceTarget.id])

        let moved = makeTransferFixture(moved: true)
        harness.service.finish(index: 0, snapshot: moved.snapshot)
        try await waitUntil("scoped child refresh") {
            !harness.scan.isScanOperationInProgress && harness.scan.snapshot?.treeStore.node(id: fixture.sourceFile.id) == nil
        }
        #expect(harness.scan.snapshot?.id == child.id)
        #expect(harness.scan.snapshot?.target == fixture.sourceTarget)
        #expect(harness.scan.snapshot?.root.descendantFileCount == 0)

        try await harness.navigate(to: fixture.snapshot.target, options: fixture.options)
        #expect(harness.scan.snapshot?.id == fixture.snapshot.id)
        #expect(harness.scan.snapshot?.treeStore.node(id: moved.sourceFile.id) != nil)
        #expect(harness.scan.snapshot?.treeStore.node(id: fixture.sourceFile.id) == nil)
        try await waitUntil("parent background validation") { harness.service.rescanRequests.count == 2 }
        let parentRequest = harness.service.rescanRequests[1]
        let refreshedParent = try #require(parentRequest.baseline)
        #expect(refreshedParent.id == fixture.snapshot.id)
        #expect(refreshedParent.treeStore.node(id: fixture.sourceFile.id) == nil)
        #expect(refreshedParent.treeStore.node(id: moved.sourceFile.id) != nil)
        harness.service.finish(index: 1, snapshot: refreshedParent)
        try await waitUntil("parent validation finishes") { !harness.scan.isScanOperationInProgress }
    }

    @Test(arguments: [false, true])
    func failedOrCancelledRefreshWaitsForAnExplicitRetry(cancel: Bool) async throws {
        let fixture = makeTransferFixture()
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("initial reconciliation") { harness.service.rescanRequests.count == 1 }
        let firstTask = try #require(harness.scan.scanTask)
        if cancel {
            harness.scan.stopScan(resetState: false)
        } else {
            harness.service.fail(index: 0)
        }
        await firstTask.value
        harness.reconciliation.resumeIfPossible()
        await Task.yield()
        #expect(harness.service.rescanRequests.count == 1)
        #expect(harness.scan.snapshot?.treeStore.contentID == fixture.snapshot.treeStore.contentID)
        #expect(harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) != nil)

        harness.reconciliation.applicationBecameActive()
        try await waitUntil("activation retries reconciliation") { harness.service.rescanRequests.count == 2 }
        #expect(harness.service.rescanRequests[1].forcedPaths == [fixture.sourceTarget.id])
        harness.service.finish(index: 1, snapshot: fixture.snapshot)
        try await waitUntil("explicit retry completes") { !harness.scan.isScanOperationInProgress }
    }

    @Test(arguments: [false, true])
    func navigationDuringQueuedOrActiveWorkKeepsOriginDirty(active: Bool) async throws {
        let fixture = makeTransferFixture()
        let other = makeTransferFixture(path: "/transfer/other")
        let gate = TransferStartGate(allowed: active)
        let harness = TransferReconciliationHarness(canStart: { gate.allowed })
        defer { harness.cleanup() }
        harness.store(other.snapshot)
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        if active {
            try await waitUntil("origin refresh begins") { harness.service.rescanRequests.count == 1 }
        } else {
            await Task.yield()
            #expect(harness.service.requests.isEmpty)
        }
        let originTask = harness.scan.scanTask
        try await harness.navigate(to: other.snapshot.target, options: other.options)
        gate.allowed = true
        harness.reconciliation.resumeIfPossible()
        if let originTask { await originTask.value }
        let otherIndex = active ? 1 : 0
        try await waitUntil("new displayed cache validates") {
            harness.service.rescanRequests.count == otherIndex + 1
        }
        #expect(harness.scan.snapshot?.target == other.snapshot.target)
        #expect(harness.service.rescanRequests[otherIndex].target == other.snapshot.target)
        #expect(harness.service.rescanRequests[otherIndex].forcedPaths.isEmpty)
        // Even late output from the cancelled origin stream cannot replace this view.
        if active { harness.service.finish(index: 0, snapshot: makeTransferFixture(moved: true).snapshot) }
        harness.service.finish(index: otherIndex, snapshot: other.snapshot)
        try await waitUntil("other cache validation finishes") { !harness.scan.isScanOperationInProgress }
        #expect(harness.scan.snapshot?.target == other.snapshot.target)
        #expect(harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) != nil)

        try await harness.navigate(to: fixture.snapshot.target, options: fixture.options)
        try await waitUntil("origin reconciles when revisited") {
            harness.service.rescanRequests.count == otherIndex + 2
        }
        #expect(harness.service.rescanRequests.last?.baseline?.id == fixture.snapshot.id)
        #expect(harness.service.rescanRequests.last?.forcedPaths == [fixture.sourceTarget.id])
        harness.service.finish(index: otherIndex + 1, snapshot: makeTransferFixture(moved: true).snapshot)
        try await waitUntil("origin refresh finishes") { !harness.scan.isScanOperationInProgress }
        #expect(harness.scan.snapshot?.treeStore.node(id: fixture.sourceFile.id) == nil)
    }

    @Test
    func activationRevalidatesAfterImmediateRefreshToCaptureLateReceiverChanges() async throws {
        let fixture = makeTransferFixture()
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("immediate reconciliation") { harness.service.rescanRequests.count == 1 }
        harness.service.finish(index: 0, snapshot: fixture.snapshot, mode: .incrementalNoChanges)
        try await waitUntil("immediate refresh finishes") { !harness.scan.isScanOperationInProgress }
        let immediate = try #require(harness.scan.snapshot)
        #expect(harness.cache.fileTransferReconciliationRequest(for: immediate) == nil)

        harness.reconciliation.applicationBecameActive()
        try await waitUntil("late validation begins") { harness.service.rescanRequests.count == 2 }
        #expect(harness.service.rescanRequests[1].forcedPaths == [fixture.sourceTarget.id])
        let followUp = try #require(harness.cache.fileTransferReconciliationRequest(for: immediate))
        harness.reconciliation.applicationBecameActive()
        #expect(harness.cache.fileTransferReconciliationRequest(for: immediate)?.generation == followUp.generation)
        let moved = makeTransferFixture(moved: true)
        harness.service.finish(index: 1, snapshot: moved.snapshot)
        try await waitUntil("late receiver change applied") { !harness.scan.isScanOperationInProgress }
        #expect(harness.scan.snapshot?.treeStore.node(id: fixture.sourceFile.id) == nil)
        #expect(harness.scan.snapshot?.treeStore.node(id: moved.sourceFile.id) != nil)
        for _ in 0..<4 {
            harness.reconciliation.applicationBecameActive()
            await Task.yield()
        }
        #expect(harness.service.rescanRequests.count == 2)
        #expect(harness.cache.fileTransferReconciliationRequest(for: try #require(harness.scan.snapshot)) == nil)
    }

    @Test(arguments: [false, true])
    func failedOrCancelledFollowUpRemainsRetryableUntilSuccessful(cancel: Bool) async throws {
        let fixture = makeTransferFixture()
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("initial transfer refresh") { harness.service.rescanRequests.count == 1 }
        harness.service.finish(index: 0, snapshot: fixture.snapshot, mode: .incrementalNoChanges)
        try await waitUntil("initial transfer refresh finishes") { !harness.scan.isScanOperationInProgress }
        harness.reconciliation.applicationBecameActive()
        try await waitUntil("follow-up begins") { harness.service.rescanRequests.count == 2 }
        let followUpTask = try #require(harness.scan.scanTask)
        if cancel {
            harness.scan.stopScan(resetState: false)
        } else {
            harness.service.fail(index: 1)
        }
        await followUpTask.value
        #expect(harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) != nil)
        harness.reconciliation.applicationBecameActive()
        try await waitUntil("explicit follow-up retry") { harness.service.rescanRequests.count == 3 }
        harness.service.finish(index: 2, snapshot: fixture.snapshot, mode: .incrementalNoChanges)
        try await waitUntil("follow-up retry finishes") { !harness.scan.isScanOperationInProgress }
        #expect(!harness.cache.markForValidationOnActivation(currentSnapshot: harness.scan.snapshot))
    }

    @Test
    func suspendedWorkspaceKeepsNewTransferQueuedUntilReactivation() async throws {
        let fixture = makeTransferFixture()
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("refresh before suspension") { harness.service.rescanRequests.count == 1 }
        let cancelledTask = try #require(harness.scan.scanTask)
        harness.reconciliation.suspend()
        harness.scan.stopScan(resetState: false)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        await cancelledTask.value
        harness.reconciliation.displayedSnapshotDidChange()
        harness.reconciliation.resumeIfPossible()
        await Task.yield()
        #expect(harness.service.rescanRequests.count == 1)
        #expect(harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) != nil)

        harness.reconciliation.applicationBecameActive()
        try await waitUntil("queued transfer after reactivation") { harness.service.rescanRequests.count == 2 }
        #expect(harness.service.rescanRequests[1].forcedPaths == [fixture.sourceTarget.id])
        harness.service.finish(index: 1, snapshot: makeTransferFixture(moved: true).snapshot)
        try await waitUntil("reactivated refresh finishes") { !harness.scan.isScanOperationInProgress }
        #expect(harness.scan.snapshot?.treeStore.node(id: fixture.sourceFile.id) == nil)
    }

    @Test
    func newerTransferDuringRefreshCannotBeClearedByTheOlderResult() async throws {
        let fixture = makeTransferFixture()
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("first generation begins") { harness.service.rescanRequests.count == 1 }
        let firstTask = try #require(harness.scan.scanTask)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        harness.service.finish(index: 0, snapshot: makeTransferFixture(moved: true).snapshot)
        await firstTask.value
        try await waitUntil("newer generation drains") { harness.service.rescanRequests.count == 2 }
        #expect(harness.scan.snapshot?.treeStore.node(id: fixture.sourceFile.id) != nil)
        #expect(harness.service.rescanRequests[1].forcedPaths == [fixture.sourceTarget.id])
        #expect(harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) != nil)

        harness.service.finish(index: 1, snapshot: makeTransferFixture(moved: true).snapshot)
        try await waitUntil("newer generation completes") { !harness.scan.isScanOperationInProgress }
        let refreshed = try #require(harness.scan.snapshot)
        #expect(refreshed.treeStore.node(id: fixture.sourceFile.id) == nil)
        #expect(harness.cache.fileTransferReconciliationRequest(for: refreshed) == nil)
    }

    @Test
    func volumeTransferRescansOnlyTheSourceFolder() async throws {
        let fixture = makeTransferFixture(kind: .volume)
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("source folder refresh starts") { !harness.service.requests.isEmpty }
        let request = try #require(harness.service.requests.first)
        #expect(request.baseline == nil)
        try #require(request.target == fixture.sourceTarget)

        let emptySource = makeTestDirectoryNode(id: fixture.sourceTarget.id, name: "Source", children: [])
        harness.service.finish(index: 0, snapshot: makeTransferSnapshot(
            target: fixture.sourceTarget,
            store: FileTreeStore(root: emptySource, childrenByID: [emptySource.id: []]),
            options: fixture.options
        ))
        try await waitUntil("source folder refreshed") { !harness.scan.isScanOperationInProgress }
        let refreshed = try #require(harness.scan.snapshot)
        #expect(harness.service.requests.count == 1)
        #expect(refreshed.id == fixture.snapshot.id)
        #expect(refreshed.target == fixture.snapshot.target)
        #expect(refreshed.treeStore.node(id: fixture.sourceFile.id) == nil)
        #expect(refreshed.root.descendantFileCount == 0)
        #expect(harness.cache.fileTransferReconciliationRequest(for: refreshed) == nil)
    }

    @Test
    func volumeTransferFromTheRootRescansTheVolume() async throws {
        let fixture = makeTransferFixture(kind: .volume)
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        let source = try #require(fixture.snapshot.treeStore.node(id: fixture.sourceTarget.id))
        harness.reconciliation.fileTransferDidEnd(
            FileTransfer(snapshot: fixture.snapshot, nodes: [source], operation: .move)
        )
        try await waitUntil("volume refresh starts or settles") {
            !harness.service.requests.isEmpty
                || harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) == nil
        }
        let request = try #require(harness.service.requests.first)
        #expect(request.target == fixture.snapshot.target)
        #expect(request.baseline?.id == fixture.snapshot.id)

        let remaining = try fixture.snapshot.treeStore.removingSubtrees(rootedAt: [source.id]) {}
        harness.service.finish(index: 0, snapshot: makeTransferSnapshot(
            target: fixture.snapshot.target, store: remaining, options: fixture.options
        ))
        try await waitUntil("volume refreshed") { !harness.scan.isScanOperationInProgress }
        #expect(harness.scan.snapshot?.treeStore.node(id: source.id) == nil)
        #expect(harness.scan.snapshot?.root.descendantFileCount == 0)
    }

    @Test
    func volumeTransferFromAFolderTheScanDidNotListRescansTheVolume() async throws {
        let fixture = makeTransferFixture(kind: .volume, includeSummary: true)
        let summary = try #require(fixture.summary)
        let inner = makeTransferFixture(path: summary.id + "/inner")
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.store(inner.snapshot)
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(inner.transfer)
        try await waitUntil("volume refresh starts or settles") {
            !harness.service.requests.isEmpty
                || harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) == nil
        }
        let request = try #require(harness.service.requests.first)
        #expect(request.target == fixture.snapshot.target)
        #expect(request.forcedPaths == [inner.sourceTarget.id])

        let rescanned = makeTransferFixture(kind: .volume, includeSummary: true, summarySize: 5)
        harness.service.finish(index: 0, snapshot: rescanned.snapshot)
        try await waitUntil("volume refreshed") { !harness.scan.isScanOperationInProgress }
        #expect(harness.scan.snapshot?.treeStore.node(id: summary.id)?.allocatedSize == 5)
    }

    @Test
    func volumeTransferFromAFolderWithUnknownLinkRescansTheVolume() async throws {
        let fixture = makeTransferFixture(kind: .volume)
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("source folder refresh starts") { !harness.service.requests.isEmpty }
        try #require(harness.service.requests[0].target == fixture.sourceTarget)

        let linked = makeTestFileNode(
            id: fixture.sourceTarget.id + "/linked.dat", name: "linked.dat",
            fileIdentity: FileIdentity(device: 1, inode: 7), linkCount: 2)
        let source = makeTestDirectoryNode(id: fixture.sourceTarget.id, name: "Source", children: [linked])
        harness.service.finish(index: 0, snapshot: makeTransferSnapshot(
            target: fixture.sourceTarget,
            store: FileTreeStore(root: source, childrenByID: [source.id: [linked]]),
            options: fixture.options
        ))
        try await waitUntil("volume refresh starts or settles") {
            harness.service.requests.count == 2 || !harness.scan.isScanOperationInProgress
        }
        try #require(harness.service.requests.count == 2)
        #expect(harness.service.requests[1].target == fixture.snapshot.target)
        #expect(harness.service.requests[1].baseline?.id == fixture.snapshot.id)

        harness.service.finish(index: 1, snapshot: makeTransferFixture(kind: .volume, moved: true).snapshot)
        try await waitUntil("volume refreshed") { !harness.scan.isScanOperationInProgress }
        #expect(harness.scan.snapshot?.treeStore.node(id: fixture.sourceFile.id) == nil)
    }

    @Test
    func volumeTransferFromAFolderWithKnownHardLinksRescansTheFolder() async throws {
        let path = "/transfer/root"
        let sourceTarget = makeTestTarget(path + "/Source")
        let file = makeTestFileNode(id: sourceTarget.id + "/payload.dat", name: "payload.dat", size: 10)
        let linked = makeTestFileNode(
            id: sourceTarget.id + "/linked.dat", name: "linked.dat",
            fileIdentity: FileIdentity(device: 1, inode: 7), linkCount: 2)
        let source = makeTestDirectoryNode(id: sourceTarget.id, name: "Source", children: [file, linked])
        let root = makeTestDirectoryNode(id: path, name: "root", children: [source])
        let snapshot = makeTransferSnapshot(
            target: makeTestTarget(path, kind: .volume),
            store: FileTreeStore(root: root, childrenByID: [root.id: [source], source.id: [file, linked]]),
            options: ScanOptions(includeHiddenFiles: true)
        )
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(snapshot)
        harness.reconciliation.fileTransferDidEnd(FileTransfer(snapshot: snapshot, nodes: [file], operation: .move))
        try await waitUntil("source folder refresh starts") { !harness.service.requests.isEmpty }
        try #require(harness.service.requests[0].target == sourceTarget)

        let remaining = makeTestDirectoryNode(id: sourceTarget.id, name: "Source", children: [linked])
        harness.service.finish(index: 0, snapshot: makeTransferSnapshot(
            target: sourceTarget,
            store: FileTreeStore(root: remaining, childrenByID: [remaining.id: [linked]]),
            options: ScanOptions(includeHiddenFiles: true)
        ))
        try await waitUntil("volume updated") { !harness.scan.isScanOperationInProgress }
        #expect(harness.service.requests.count == 1)
        #expect(harness.scan.snapshot?.treeStore.node(id: file.id) == nil)
        #expect(harness.scan.snapshot?.treeStore.node(id: linked.id) != nil)
    }

    @Test
    func volumeTransferFromOutsideTheVolumeRescansTheVolume() async throws {
        let fixture = makeTransferFixture(kind: .volume)
        let outside = makeTransferFixture(path: "/elsewhere/root")
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(
            FileTransfer(snapshot: fixture.snapshot, nodes: [outside.sourceFile], operation: .move)
        )
        try await waitUntil("volume refresh starts or settles") {
            !harness.service.requests.isEmpty
                || harness.cache.fileTransferReconciliationRequest(for: fixture.snapshot) == nil
        }
        let request = try #require(harness.service.requests.first)
        #expect(request.target == fixture.snapshot.target)
        #expect(request.baseline?.id == fixture.snapshot.id)

        harness.service.finish(index: 0, snapshot: makeTransferFixture(kind: .volume, moved: true).snapshot)
        try await waitUntil("volume refreshed") { !harness.scan.isScanOperationInProgress }
        let refreshed = try #require(harness.scan.snapshot)
        #expect(refreshed.treeStore.node(id: "/transfer/root/Destination/file.dat") != nil)
        #expect(harness.cache.fileTransferReconciliationRequest(for: refreshed) == nil)
    }

    @Test
    func volumeTransferWhoseSourceFolderVanishedRescansTheVolume() async throws {
        let fixture = makeTransferFixture(kind: .volume)
        let harness = TransferReconciliationHarness()
        defer { harness.cleanup() }
        harness.storeAndDisplay(fixture.snapshot)
        harness.reconciliation.fileTransferDidEnd(fixture.transfer)
        try await waitUntil("source folder refresh starts") { !harness.service.requests.isEmpty }
        try #require(harness.service.requests[0].target == fixture.sourceTarget)

        harness.service.fail(index: 0)
        try await waitUntil("volume refresh starts or settles") {
            harness.service.requests.count == 2 || !harness.scan.isScanOperationInProgress
        }
        #expect(harness.scan.scanErrorMessage == nil)
        try #require(harness.service.requests.count == 2)
        #expect(harness.service.requests[1].target == fixture.snapshot.target)
        #expect(harness.service.requests[1].baseline?.id == fixture.snapshot.id)

        let remaining = try fixture.snapshot.treeStore.removingSubtrees(rootedAt: [fixture.sourceTarget.id]) {}
        harness.service.finish(index: 1, snapshot: makeTransferSnapshot(
            target: fixture.snapshot.target, store: remaining, options: fixture.options
        ))
        try await waitUntil("volume refreshed") { !harness.scan.isScanOperationInProgress }
        let refreshed = try #require(harness.scan.snapshot)
        #expect(harness.scan.scanErrorMessage == nil)
        #expect(refreshed.treeStore.node(id: fixture.sourceTarget.id) == nil)
        #expect(harness.cache.fileTransferReconciliationRequest(for: refreshed) == nil)
    }
}

enum TransferExpansionOutcome: CaseIterable, Sendable {
    case success
    case failure
    case cancellation
}

@MainActor
private final class TransferStartGate {
    var allowed: Bool
    init(allowed: Bool) { self.allowed = allowed }
}

@MainActor
private final class TransferReconciliationHarness {
    let service = TransferControlledScanService()
    let scan: ScanCoordinator
    let cache = SidebarScanCacheController(maxTotalNodeCount: 1_000)
    let reconciliation: FileTransferReconciliationCoordinator
    private var completionObserver: AnyCancellable?

    init(canStart: @escaping () -> Bool = { true }) {
        scan = ScanCoordinator(
            scanService: service,
            volumeCapacityProvider: { _ in VolumeCapacityRefresh(capacity: nil, reconcilesTree: false) },
            progressThrottleDuration: .zero
        )
        reconciliation = FileTransferReconciliationCoordinator(
            scanCoordinator: scan, cache: cache, canStart: canStart
        )
        scan.onBecameIdle = { [weak reconciliation] in reconciliation?.resumeIfPossible() }
        completionObserver = scan.$completedScanSnapshot.compactMap { $0 }.sink { [weak cache] in
            cache?.handleCompletedScanSnapshot($0)
        }
    }

    func store(_ snapshot: ScanSnapshot) {
        cache.prepareForScanStart(target: snapshot.target, options: snapshot.scanOptions ?? ScanOptions())
        cache.handleCompletedScanSnapshot(snapshot)
    }

    func storeAndDisplay(_ snapshot: ScanSnapshot) {
        store(snapshot)
        scan.restoreCompletedSnapshot(snapshot)
        reconciliation.displayedSnapshotDidChange()
    }

    func navigate(to target: ScanTarget, options: ScanOptions) async throws {
        let needsScan = cache.applyCachedOrContainedSidebarTarget(
            target, options: options, currentSnapshot: scan.snapshot,
            isTargetActive: { _ in true }, cancelDeferredScanStart: {},
            restoreSnapshot: { [self] snapshot, _ in
                scan.restoreCompletedSnapshot(snapshot)
                reconciliation.displayedSnapshotDidChange()
            },
            startScan: { _ in Issue.record("Expected a retained cached scan") }
        )
        #expect(!needsScan)
        try await waitUntil("cached navigation to \(target.id)") { self.scan.snapshot?.target == target }
    }

    func cleanup() {
        reconciliation.cleanup()
        completionObserver?.cancel()
        scan.onBecameIdle = nil
        scan.stopScan(resetState: false)
        cache.clearCache()
    }
}

private final class TransferControlledScanService: ScanEventStreaming, @unchecked Sendable {
    struct Request {
        let target: ScanTarget
        let baseline: ScanSnapshot?
        let options: ScanOptions
        let forcedPaths: [String]
    }

    private typealias Continuation = AsyncThrowingStream<ScanProgressEvent, Error>.Continuation
    private let lock = NSLock()
    private var storedRequests: [Request] = []
    private var continuations: [Continuation] = []

    var requests: [Request] { lock.withLock { storedRequests } }
    var rescanRequests: [Request] { requests.filter { $0.baseline != nil } }

    func scan(
        target: ScanTarget, options: ScanOptions, materialization: ScanDirectoryMaterialization
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        stream(Request(target: target, baseline: nil, options: options, forcedPaths: []))
    }

    func scanSubtree(
        target: ScanTarget,
        preservingBehaviorOf scanTarget: ScanTarget,
        options: ScanOptions,
        preservingExpansionsFrom baseline: ScanSnapshot?
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        scan(target: target, options: options)
    }

    func rescan(
        target: ScanTarget, options: ScanOptions, from baseline: ScanSnapshot,
        relistingDirectoryPaths: [String]
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        stream(Request(target: target, baseline: baseline, options: options, forcedPaths: relistingDirectoryPaths))
    }

    private func stream(_ request: Request) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock {
                storedRequests.append(request)
                continuations.append(continuation)
            }
        }
    }

    func finish(index: Int, snapshot: ScanSnapshot, mode: ScanExecutionMode = .incremental) {
        let continuation = lock.withLock { continuations[index] }
        continuation.yield(.executionMode(mode))
        continuation.yield(.finished(snapshot))
        continuation.finish()
    }

    func fail(index: Int) {
        lock.withLock { continuations[index] }.finish(throwing: TransferTestError.failed)
    }
}

private enum TransferTestError: Error {
    case failed
}

private struct TransferFixture {
    let snapshot: ScanSnapshot
    let sourceTarget: ScanTarget
    let sourceFile: FileNodeRecord
    let summary: FileNodeRecord?
    let options: ScanOptions

    var transfer: FileTransfer { FileTransfer(snapshot: snapshot, nodes: [sourceFile], operation: .move) }
}

private func makeTransferFixture(
    path: String = "/transfer/root", kind: ScanTargetKind = .folder, moved: Bool = false,
    includeSummary: Bool = false, summarySize: Int64 = 20
) -> TransferFixture {
    let sourceTarget = makeTestTarget(path + "/Source")
    let destinationID = path + "/Destination"
    let file = makeTestFileNode(
        id: (moved ? destinationID : sourceTarget.id) + "/file.dat", name: "file.dat", size: 50
    )
    let source = makeTestDirectoryNode(id: sourceTarget.id, name: "Source", children: moved ? [] : [file])
    let destination = makeTestDirectoryNode(id: destinationID, name: "Destination", children: moved ? [file] : [])
    let summary = includeSummary
        ? makeTestSummarizedDirectoryNode(id: path + "/Summary", name: "Summary", size: summarySize, descendantFileCount: 1)
        : nil
    let rootChildren = [source, destination] + (summary.map { [$0] } ?? [])
    let root = makeTestDirectoryNode(id: path, name: "root", children: rootChildren)
    let store = FileTreeStore(root: root, childrenByID: [
        root.id: rootChildren,
        source.id: moved ? [] : [file],
        destination.id: moved ? [file] : [],
    ])
    let options = ScanOptions(includeHiddenFiles: true)
    return TransferFixture(
        snapshot: makeTransferSnapshot(target: makeTestTarget(path, kind: kind), store: store, options: options),
        sourceTarget: sourceTarget, sourceFile: file, summary: summary, options: options
    )
}

private func makeTransferExpansionSnapshot(_ summary: FileNodeRecord) -> ScanSnapshot {
    let file = makeTestFileNode(id: summary.id + "/expanded.dat", name: "expanded.dat", size: 20)
    let root = makeTestDirectoryNode(id: summary.id, name: summary.name, children: [file])
    return makeTransferSnapshot(
        target: makeTestTarget(summary.id),
        store: FileTreeStore(root: root, childrenByID: [root.id: [file]]),
        options: ScanOptions(autoSummarizeDirectories: false)
    )
}

private func makeTransferSnapshot(target: ScanTarget, store: FileTreeStore, options: ScanOptions) -> ScanSnapshot {
    ScanSnapshot(
        target: target, treeStore: store, startedAt: .now, finishedAt: .now,
        scanWarnings: [], isComplete: true, scanOptions: options,
        incrementalCheckpoint: ScanIncrementalCheckpoint(volumeUUID: "transfer", eventID: 10)
    )
}
