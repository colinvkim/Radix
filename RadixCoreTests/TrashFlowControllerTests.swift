import Foundation
import Testing

@testable import RadixCore

@MainActor
struct TrashFlowControllerTests {
    @Test(arguments: [false, true])
    func testDiscardPileProjectsAcrossEnumeratorsOnlyForTheOriginalFile(replaced: Bool) throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let fileURL = fixture.appending(path: "marked.txt")
        try Data([1]).write(to: fileURL)
        let loader = ScanMetadataLoader()
        let bulkResult = try BulkDirectoryEnumerator.directoryEntries(
            at: fixture, includeHiddenFiles: false, metadataLoader: loader, cancellationCheck: {}
        )
        let bulk = try #require(bulkResult)
        let nativeIdentity = try #require(bulk.entries.first?.metadata?.fileIdentity)
        if replaced {
            try FileManager.default.moveItem(at: fileURL, to: fixture.appending(path: "original.txt"))
            try Data([2]).write(to: fileURL)
        }
        let metadata = try loader.metadata(for: fileURL)
        let foundationIdentity = try #require(metadata.fileIdentity)
        let nativeNode = makeTestFileNode(id: fileURL.path, name: "marked.txt", fileIdentity: nativeIdentity)
        let foundationNode = makeTestFileNode(id: fileURL.path, name: "marked.txt", fileIdentity: foundationIdentity)
        #expect(SystemIntegration.verifyTrashIdentity(nativeNode) == (replaced ? .mismatch : .matches))
        #expect(SystemIntegration.verifyTrashIdentity(foundationNode) == .matches)

        func snapshot(_ node: FileNodeRecord) -> ScanSnapshot {
            let root = makeTestDirectoryNode(id: fixture.path, name: "fixture", children: [node])
            return makeTestSnapshot(root: root, store: FileTreeStore(root: root, childrenByID: [root.id: [node]]))
        }
        let initial = snapshot(nativeNode)
        let controller = TrashFlowController()
        controller.changeDiscardPile(controller.discardPileAdding([nativeNode], in: initial).pile, actionName: "Add")
        let refreshed = snapshot(foundationNode)

        #expect(controller.discardPile.matchingNodeIDs(in: refreshed) == (replaced ? [] : [nativeNode.id]))
        #expect(controller.discardPile.nodes == [nativeNode])
        let preview = try TrashFlowController.prepareDiscardPileTrashRequest(
            marks: controller.discardPile.marks, trashSafetyPolicy: .live(),
            verifyIdentity: SystemIntegration.verifyTrashIdentity, inspectContents: PermanentDeletion.inspect
        )
        #expect(preview.nodes == (replaced ? [] : [nativeNode]))
        #expect(preview.discardPileBatch?.unavailable.map(\.node) == (replaced ? [nativeNode] : []))

        try FileManager.default.moveItem(at: fileURL, to: fixture.appending(path: "after-scan.txt"))
        #expect(controller.discardPile.matchingNodeIDs(in: refreshed) == (replaced ? [] : [nativeNode.id]))
    }

    @Test
    func testDiscardPileBatchDeduplicatesAliasesAndKeepsDistinctDirectoryEntries() throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let folder = fixture.appending(path: "folder", directoryHint: .isDirectory)
        let aliasFolder = fixture.appending(path: "alias", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: aliasFolder, withDestinationURL: folder)
        let file = folder.appending(path: "marked.txt")
        let hardLink = folder.appending(path: "hard-link.txt")
        let symlink = folder.appending(path: "symlink.txt")
        try Data([1]).write(to: file)
        try manager.linkItem(at: file, to: hardLink)
        try manager.createSymbolicLink(at: symlink, withDestinationURL: file)

        let loader = ScanMetadataLoader()
        func node(at url: URL, isSymbolicLink: Bool = false) throws -> FileNodeRecord {
            makeTestFileNode(
                id: url.path,
                name: url.lastPathComponent,
                fileIdentity: try loader.fileSystemIdentity(at: url),
                isSymbolicLink: isSymbolicLink
            )
        }
        let original = try node(at: file)
        let alias = try node(at: aliasFolder.appending(path: file.lastPathComponent))
        let distinctEntries = try [node(at: hardLink), node(at: symlink, isSymbolicLink: true)]
        try #require(original.fileIdentity == alias.fileIdentity)
        try #require(original.fileIdentity == distinctEntries[0].fileIdentity)
        let marks = [original, alias] + distinctEntries
        let preview = try TrashFlowController.prepareDiscardPileTrashRequest(
            marks: marks.map { DiscardPileState.Mark(node: $0, scannedAt: .now) }, trashSafetyPolicy: .live(),
            verifyIdentity: SystemIntegration.verifyTrashIdentity, inspectContents: PermanentDeletion.inspect
        )
        #expect(preview.nodes == [original] + distinctEntries)
        let batch = try #require(preview.discardPileBatch)
        #expect(batch.unavailable.isEmpty)
        #expect(batch.plannedNodes(for: [original]) == [original, alias])
    }

    @Test
    func testDiscardPileBatchOnlyMovesOneEntryAfterCaseOnlyRename() throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let originalURL = fixture.appending(path: "Marked.txt")
        let renamedURL = fixture.appending(path: "marked.txt")
        let intermediateURL = fixture.appending(path: "rename-tmp")
        let loader = ScanMetadataLoader()
        try Data([1]).write(to: originalURL)
        let original = makeTestFileNode(
            id: originalURL.path, name: originalURL.lastPathComponent, fileIdentity: try loader.fileSystemIdentity(at: originalURL)
        )
        try manager.moveItem(at: originalURL, to: intermediateURL)
        try manager.moveItem(at: intermediateURL, to: renamedURL)
        let renamed = makeTestFileNode(
            id: renamedURL.path, name: renamedURL.lastPathComponent, fileIdentity: try loader.fileSystemIdentity(at: renamedURL)
        )
        try #require(original.fileIdentity == renamed.fileIdentity)
        let originalStillResolves = manager.fileExists(atPath: originalURL.path)

        let preview = try TrashFlowController.prepareDiscardPileTrashRequest(
            marks: [original, renamed].map { DiscardPileState.Mark(node: $0, scannedAt: .now) }, trashSafetyPolicy: .live(),
            verifyIdentity: SystemIntegration.verifyTrashIdentity, inspectContents: PermanentDeletion.inspect
        )

        #expect(preview.nodes == [originalStillResolves ? original : renamed])
        #expect(preview.discardPileBatch?.unavailable.map(\.node) == (originalStillResolves ? [] : [original]))
    }

    @Test
    func testDiscardPileBatchCollapsesVerifiedDescendantsAndRetainsUnavailableMarks() throws {
        let identity = FileIdentity(device: 1, inode: 1)
        let folder = makeTestDirectoryNode(id: "/scope/folder", name: "folder", children: [], fileIdentity: identity)
        let child = makeTestFileNode(
            id: "/scope/folder/deep/file", name: "file", fileIdentity: FileIdentity(device: 1, inode: 2)
        )
        let unavailable = makeTestFileNode(
            id: "/scope/folder/deep/missing", name: "missing", fileIdentity: FileIdentity(device: 1, inode: 3)
        )
        let sibling = makeTestFileNode(
            id: "/scope/folder-other/file", name: "file", fileIdentity: FileIdentity(device: 1, inode: 4)
        )
        let preview = try TrashFlowController.prepareDiscardPileTrashRequest(
            marks: [child, folder, unavailable, sibling].map { DiscardPileState.Mark(node: $0, scannedAt: .now) },
            trashSafetyPolicy: .live(),
            verifyIdentity: { $0 == unavailable ? .missingCurrentItem : .matches },
            inspectContents: PermanentDeletion.inspect
        )
        #expect(preview.nodes == [folder, sibling])
        let batch = try #require(preview.discardPileBatch)
        #expect(batch.unavailable.map(\.node) == [unavailable])
        #expect(batch.plannedNodes(for: [folder]) == [folder, child])
    }

    @Test
    func testDiscardPileRemovalAndClearRestoreExactOrderedBatches() {
        let original = makePile(["first", "second", "third"])
        let controller = TrashFlowController(discardPile: original)
        controller.removeDiscardPileNodes(ids: ["/first", "/third"])
        #expect(controller.discardPile == makePile(["second"]))
        controller.discardPileUndoManager.undo()
        #expect(controller.discardPile == original)
        controller.discardPileUndoManager.redo()
        #expect(controller.discardPile == makePile(["second"]))
        controller.clearDiscardPile()
        #expect(controller.discardPile.isEmpty)
        controller.discardPileUndoManager.undo()
        #expect(controller.discardPile == makePile(["second"]))
        controller.discardPileUndoManager.redo()
        #expect(controller.discardPile.isEmpty)
    }

    @Test
    func testCompletedDirectTrashMovePrunesOnlyMovedItems() {
        let child = makeTestFileNode(id: "/selection/folder/child", name: "child")
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [child])
        let kept = makeTestFileNode(id: "/selection/kept", name: "kept")
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder, kept])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [folder, kept], folder.id: [child]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let controller = TrashFlowController()
        controller.changeDiscardPile(controller.discardPileAdding([child, kept], in: snapshot).pile, actionName: "Add")

        controller.removeMovedDiscardPileNodes([folder], from: snapshot, includeSnapshotDescendants: true)

        #expect(controller.discardPile.nodeIDs == [kept.id])
    }

    @Test
    func testNoOpEditsKeepRedoAndNewEditReplacesIt() {
        let controller = TrashFlowController()
        let first = makePile(["first"])
        controller.changeDiscardPile(first, actionName: "Add")
        controller.changeDiscardPile(first, actionName: "Duplicate")
        controller.removeDiscardPileNodes(ids: ["/unknown"])
        controller.discardPileUndoManager.undo()
        #expect(controller.discardPile.isEmpty)
        #expect(!(controller.discardPileUndoManager.canUndo))
        #expect(controller.discardPileUndoManager.canRedo)
        controller.clearDiscardPile()
        controller.removeDiscardPileNodes(ids: [])
        #expect(controller.discardPileUndoManager.canRedo)
        controller.changeDiscardPile(makePile(["second"]), actionName: "Add")
        #expect(!(controller.discardPileUndoManager.canRedo))
        controller.discardPileUndoManager.undo()
        #expect(controller.discardPile.isEmpty)
    }

    @Test
    func testDiscardPileHistoryIsBoundedToFiftyUserEdits() {
        let controller = TrashFlowController()
        for count in 1...60 {
            controller.changeDiscardPile(makePile((1...count).map(String.init)), actionName: "Add")
        }
        var undoCount = 0
        while controller.discardPileUndoManager.canUndo {
            controller.discardPileUndoManager.undo()
            undoCount += 1
        }
        #expect(undoCount == 50)
        #expect(controller.discardPile.nodeIDs.count == 10)
        for _ in 0..<50 { controller.discardPileUndoManager.redo() }
        #expect(controller.discardPile.nodeIDs.count == 60)
    }

    @Test
    func testProgrammaticPileReplacementInvalidatesHistory() {
        let controller = TrashFlowController()
        controller.changeDiscardPile(makePile(["first"]), actionName: "Add")
        controller.discardPileUndoManager.undo()
        #expect(controller.discardPileUndoManager.canRedo)
        controller.replaceDiscardPile(DiscardPileState())
        #expect(!(controller.discardPileUndoManager.canRedo))
    }

    @Test
    func testPermanentDeletionPreviewComparesWithTheScanAndHoldsBackUncheckedItems() throws {
        func identity(_ inode: UInt64) -> FileIdentity {
            FileIdentity(device: 1, inode: inode, birthTime: Date(timeIntervalSince1970: 1))
        }
        func statusTime(_ seconds: Int) -> PermanentDeletion.StatusTime {
            PermanentDeletion.StatusTime(timespec(tv_sec: seconds, tv_nsec: 0))
        }
        let changed = makeTestDirectoryNode(
            id: "/scope/changed", name: "changed", children: [], fileIdentity: identity(1)
        )
        let unchanged = makeTestDirectoryNode(
            id: "/scope/unchanged", name: "unchanged", children: [], fileIdentity: identity(2)
        )
        let network = makeTestDirectoryNode(
            id: "/scope/network", name: "network", children: [], fileIdentity: identity(5)
        )
        let unreadable = makeTestDirectoryNode(
            id: "/scope/unreadable", name: "unreadable", children: [], fileIdentity: identity(3)
        )
        let covered = makeTestFileNode(
            id: "/scope/unreadable/file", name: "file", fileIdentity: identity(4)
        )
        let scannedAt = Date(timeIntervalSince1970: 1_000)
        let marks = [changed, unchanged, network, unreadable, covered].map {
            DiscardPileState.Mark(node: $0, scannedAt: scannedAt)
        }
        let newestChanges = [changed.id: statusTime(2_000), unchanged.id: statusTime(500), network.id: statusTime(500)]

        let preview = try TrashFlowController.prepareDiscardPileTrashRequest(
            marks: marks, action: .deletePermanently, trashSafetyPolicy: .live(), verifyIdentity: { _ in .matches }
        ) { url in
            guard let newestChange = newestChanges[url.path] else { throw CocoaError(.fileReadNoPermission) }
            return PermanentDeletion.Inspection(
                newestChange: newestChange, usesLocalClock: url.path != network.id, movedWhileRead: false
            )
        }

        #expect(preview.nodes == [changed, unchanged, network])
        let batch = try #require(preview.discardPileBatch)
        #expect(batch.scanDifferences == [changed.id: .changed, network.id: .unverifiable])
        #expect(batch.newestChanges == newestChanges)
        #expect(batch.unavailable.map(\.node) == [unreadable, covered])

        let trashPreview = try TrashFlowController.prepareDiscardPileTrashRequest(
            marks: marks, trashSafetyPolicy: .live(), verifyIdentity: { _ in .matches }
        ) { _ in
            Issue.record("Moving to the Trash can be undone, so it does not check for changes.")
            throw CancellationError()
        }
        #expect(trashPreview.discardPileBatch?.scanDifferences.isEmpty == true)
    }

    private func makePile(_ names: [String]) -> DiscardPileState {
        DiscardPileState(marks: names.map {
            .init(node: makeTestFileNode(id: "/" + $0, name: $0), scannedAt: .distantPast)
        })
    }

    @Test
    func testReadOnlyModeRejectsDirectTrashRequestsAndConfirmedMoves() throws {
        let controller = TrashFlowController()
        let node = makeTestFileNode(id: "/selection/file", name: "file")
        #expect(controller.setReadOnlyMode(true))
        #expect(throws: FileActionError.self) {
            try controller.stageTrashRequest(for: [node], activeTarget: nil,
                trashSafetyPolicy: .live(), fileTreeStore: nil)
        }
        #expect(controller.pendingTrashSelection == nil)
        var didFinish = false
        controller.startConfirmedMove([node], moveToTrash: { _ in
            Issue.record("Read-only mode must prevent filesystem moves")
            return TrashMoveOutcome(.matches)
        }, beginMove: {
            Issue.record("Rejected moves must not hide scan results")
        }, onFinish: { _, moved, error, wasCancelled in
            #expect(moved.operations.isEmpty)
            #expect(!wasCancelled)
            if case .readOnlyMode? = error as? FileActionError {} else {
                Issue.record("Expected the read-only mode error")
            }
            didFinish = true
        })
        #expect(didFinish)
        #expect(!controller.isMovingFiles)
    }

    @Test
    func testReadOnlyModeCannotChangeDuringTrashMove() async throws {
        let controller = TrashFlowController()
        let node = makeTestFileNode(id: "/selection/file", name: "file")
        var continuation: CheckedContinuation<Void, Never>?
        var didFinish = false
        var reportedBusy: Bool?
        controller.onChange = { [weak controller] in reportedBusy = controller?.isMovingFiles }
        controller.startConfirmedMove([node], moveToTrash: { _ in
            await withCheckedContinuation { continuation = $0 }
            return TrashMoveOutcome(.matches)
        }, beginMove: {}, onFinish: { _, _, _, _ in didFinish = true })
        #expect(reportedBusy == true)
        #expect(!controller.setReadOnlyMode(true))
        try await waitUntil("move starts") { continuation != nil }
        #expect(!controller.setReadOnlyMode(true))
        #expect(!controller.isReadOnlyMode)
        continuation?.resume()
        try await waitUntil("move finishes") { didFinish }
        #expect(reportedBusy == false)
        #expect(controller.setReadOnlyMode(true))
        #expect(controller.isReadOnlyMode)
    }

    @Test
    func testReleasingControllerCancelsEveryConfirmedBatch() async throws {
        var controller: TrashFlowController? = TrashFlowController()
        var continuations: [CheckedContinuation<Void, Never>] = []
        var attemptedIDs: [String] = []
        var finishedCount = 0

        for batch in 0..<2 {
            let first = makeTestFileNode(id: "/batch-\(batch)/first", name: "first")
            let second = makeTestFileNode(id: "/batch-\(batch)/second", name: "second")
            controller?.startConfirmedMove(
                [first, second],
                moveToTrash: { node in
                    attemptedIDs.append(node.id)
                    await withCheckedContinuation { continuations.append($0) }
                    return TrashMoveOutcome(.matches)
                },
                beginMove: {},
                onFinish: { requested, moved, error, wasCancelled in
                    #expect(requested == [first, second])
                    #expect(moved.operations == [first])
                    #expect(error == nil)
                    #expect(wasCancelled)
                    finishedCount += 1
                }
            )
        }
        try await waitUntil("both batches enter their first move") { continuations.count == 2 }
        controller = nil
        for continuation in continuations { continuation.resume() }

        try await waitUntil("both cancelled batches finish") { finishedCount == 2 }
        #expect(attemptedIDs.sorted() == ["/batch-0/first", "/batch-1/first"])
    }

    @Test(arguments: [false, true])
    func testReleasingControllerStopsPermanentDeletionBeforeTheNextItem(firstItemFinishes: Bool) async throws {
        var controller: TrashFlowController? = TrashFlowController()
        let first = makeTestFileNode(id: "/first", name: "first")
        let second = makeTestFileNode(id: "/second", name: "second")
        let batch = TrashFlowController.DiscardPileTrashBatch(
            unavailable: [],
            resolvedURLsByOperationID: [
                first.id: URL(filePath: first.id), second.id: URL(filePath: second.id),
            ],
            coveredMarks: [:],
            newestChanges: [first.id: .init(timespec()), second.id: .init(timespec())],
            scanDifferences: [:]
        )
        let gate = AsyncStream<Void>.makeStream()
        var attemptedIDs: [String] = []
        var completed: TrashFlowController.CompletedPermanentDeletion?
        controller?.startPermanentDeletion(
            [first, second],
            batch: batch,
            delete: { node, _, _, _, _ in
                attemptedIDs.append(node.id)
                for await _ in gate.stream {}
                if Task.isCancelled, !firstItemFinishes { return .incomplete(error: CancellationError()) }
                return .removed(coveredMarks: [])
            },
            onFinish: { completed = $0 }
        )
        try await waitUntil("deletion enters its first item") { attemptedIDs.count == 1 }

        controller = nil
        gate.continuation.finish()

        try await waitUntil("cancelled deletion reports its outcome") { completed != nil }
        #expect(attemptedIDs == [first.id])
        #expect(completed?.removedNodes == (firstItemFinishes ? [first] : []))
        #expect(completed?.incompleteNode == (firstItemFinishes ? nil : first))
        #expect(completed?.error == nil)
    }

    @Test
    func testCancellationBeforeTaskStartsDoesNotMoveFiles() async throws {
        let controller = TrashFlowController()
        let node = makeTestFileNode(id: "/file", name: "file")
        var didFinish = false
        controller.startConfirmedMove(
            [node],
            moveToTrash: { _ in
                Issue.record("A cancelled batch must not start a filesystem move")
                return TrashMoveOutcome(.matches)
            },
            beginMove: { controller.cancelConfirmedTrashMoves() },
            onFinish: { _, moved, error, wasCancelled in
                #expect(moved.operations.isEmpty)
                #expect(error == nil)
                #expect(wasCancelled)
                didFinish = true
            }
        )

        try await waitUntil("cancelled batch reports its outcome") { didFinish }
    }

    @Test
    func testCancelledRemovalWorkerCannotDisturbReplacementQueue() async throws {
        let controller = TrashFlowController()
        var oldContinuation: CheckedContinuation<Void, Never>?
        var newContinuation: CheckedContinuation<Void, Never>?
        var reportedBusy: Bool?
        controller.onChange = { [weak controller] in reportedBusy = controller?.isMovingFiles }
        var events: [String] = []
        controller.enqueuePostTrashSnapshotRemoval {
            events.append("old started")
            await withCheckedContinuation { oldContinuation = $0 }
            events.append("old returned")
        }
        controller.enqueuePostTrashSnapshotRemoval {
            Issue.record("Cancellation must discard queued removal requests")
        }
        try await waitUntil("old removal starts") { oldContinuation != nil }
        #expect(reportedBusy == true)
        controller.cancelPostTrashSnapshotRemoval()
        #expect(reportedBusy == false)

        controller.enqueuePostTrashSnapshotRemoval {
            events.append("new started")
            await withCheckedContinuation { newContinuation = $0 }
            events.append("new returned")
        }
        controller.enqueuePostTrashSnapshotRemoval { events.append("next") }
        try await waitUntil("replacement removal starts") { newContinuation != nil }
        oldContinuation?.resume()
        try await waitUntil("cancelled removal returns") { events.contains("old returned") }
        controller.enqueuePostTrashSnapshotRemoval { events.append("last") }
        newContinuation?.resume()

        try await waitUntil("replacement queue drains") { events.contains("last") }
        #expect(reportedBusy == false)
        #expect(events == ["old started", "new started", "old returned", "new returned", "next", "last"])
    }
}
