import Combine
import Foundation
import Testing

@testable import RadixCore

@MainActor
struct ScanCoordinatorTests {
    @Test
    func backgroundRefreshPreservesCompletionNoticeAndPublishedProgress() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .zero)
        defer { coordinator.stopScan() }
        let target = makeCoordinatorTarget("/scan/presentation")
        let folderTarget = makeCoordinatorTarget(target.id + "/Downloads")
        let options = ScanOptions()
        let baseline = makeCoordinatorHomeSnapshot(
            target: target, downloadsTarget: folderTarget, rootName: "Home", scanOptions: options
        )
        coordinator.startScan(target, options: options, baseline: baseline, isRescan: true)
        let initialTask = try #require(coordinator.scanTask)
        let fallback = IncrementalRescanFallbackReason.changedScanOptions
        service.yield(.executionMode(.fullFallback(fallback)), scanIndex: 0)
        service.yield(.finished(baseline), scanIndex: 0)
        service.finish(scanIndex: 0)
        await initialTask.value
        let notice = ScanCompletionNotice.fullFallback(fallback)
        try #require(coordinator.scanCompletionNotice == notice)
        let metrics = makeCoordinatorMetrics(path: "/previous/progress", filesVisited: 7)
        coordinator.scanMetrics = metrics
        coordinator.progress.executionMode = .incremental
        var progressPublications = 0
        let subscription = coordinator.progress.objectWillChange.sink { progressPublications += 1 }
        defer { subscription.cancel() }

        try #require(coordinator.refreshFolderInBackground(id: folderTarget.id))
        #expect(coordinator.scanCompletionNotice == notice)
        #expect(coordinator.scanMetrics.currentPath == metrics.currentPath)
        #expect(coordinator.progress.executionMode == .incremental)
        let task = try #require(coordinator.scanTask)
        service.yield(.progress(makeCoordinatorMetrics(path: "/background/progress", filesVisited: 2)), scanIndex: 1)
        service.yield(.finished(makeCoordinatorSnapshot(target: folderTarget, scanOptions: options)), scanIndex: 1)
        service.finish(scanIndex: 1)
        await task.value
        #expect(coordinator.scanCompletionNotice == notice)
        #expect(coordinator.scanMetrics.currentPath == metrics.currentPath)
        #expect(coordinator.scanMetrics.filesVisited == metrics.filesVisited)
        #expect(coordinator.scanMetrics.progressFraction == metrics.progressFraction)
        #expect(coordinator.progress.executionMode == .incremental)
        #expect(progressPublications == 0)
    }

    @Test(arguments: [false, true])
    func stopIsAvailableOnlyForManualFolderRescans(isBackground: Bool) throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        defer { coordinator.stopScan() }
        let target = makeCoordinatorTarget("/scan/stop")
        let folder = makeCoordinatorTarget(target.id + "/Downloads")
        coordinator.restoreCompletedSnapshot(makeCoordinatorHomeSnapshot(
            target: target, downloadsTarget: folder, rootName: "Home", scanOptions: ScanOptions()
        ))
        try #require(isBackground
            ? coordinator.refreshFolderInBackground(id: folder.id)
            : coordinator.rescanFolder(id: folder.id))
        #expect(coordinator.isScanOperationInProgress)
        #expect(coordinator.canStopScan == !isBackground)
    }

    @Test
    func manualAncestorRescanClearsFailuresForRetainedAndRemovedDescendants() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        defer { coordinator.stopScan() }
        let target = makeCoordinatorTarget("/scan/failures")
        let projectsTarget = makeCoordinatorTarget(target.id + "/Projects")
        let app = makeTestDirectoryNode(id: projectsTarget.id + "/app", name: "app", children: [])
        let removed = makeTestDirectoryNode(id: projectsTarget.id + "/removed", name: "removed", children: [])
        let sibling = makeTestDirectoryNode(id: projectsTarget.id + "-other", name: "Projects-other", children: [])
        let projects = makeTestDirectoryNode(id: projectsTarget.id, name: "Projects", children: [app, removed])
        let root = makeTestDirectoryNode(id: target.id, name: "Home", children: [projects, sibling])
        coordinator.restoreCompletedSnapshot(makeCoordinatorSnapshot(
            target: target, root: root,
            store: FileTreeStore(root: root, childrenByID: [root.id: [projects, sibling], projects.id: [app, removed]]),
            scanOptions: ScanOptions()
        ))
        for (index, folder) in [app, removed, sibling].enumerated() {
            try #require(coordinator.refreshFolderInBackground(id: folder.id))
            let task = try #require(coordinator.scanTask)
            service.finish(scanIndex: index, throwing: CocoaError(.fileReadNoPermission))
            await task.value
        }
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs == [app.id, removed.id, sibling.id])
        try #require(coordinator.rescanFolder(id: projects.id))
        let task = try #require(coordinator.scanTask)
        let updatedProjects = makeTestDirectoryNode(id: projects.id, name: projects.name, children: [app])
        service.yield(.finished(makeCoordinatorSnapshot(
            target: projectsTarget, root: updatedProjects,
            store: FileTreeStore(root: updatedProjects, childrenByID: [projects.id: [app]])
        )), scanIndex: 3)
        service.finish(scanIndex: 3)
        await task.value
        #expect(coordinator.snapshot?.treeStore.node(id: removed.id) == nil)
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs == [sibling.id])
    }

    @Test
    func testExternalTransferRefreshKeepsContextAndRejectsStaleRequests() async throws {
        let service = ControlledScanService()
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service))
        let target = makeCoordinatorTarget("/drag-refresh")
        let child = makeTestFileNode(id: target.id + "/Folder/kept.txt", name: "kept.txt")
        let folder = makeTestDirectoryNode(id: target.id + "/Folder", name: "Folder", children: [child])
        let root = makeTestDirectoryNode(id: target.id, name: "Root", children: [folder])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [folder], folder.id: [child]])
        let baseline = makeCoordinatorSnapshot(target: target, root: root, store: store, scanOptions: ScanOptions())
        model.scanState.restoreCompletedSnapshot(baseline)
        model.focus(nodeID: folder.id)
        model.select(nodeID: child.id)
        #expect(model.addNodeIDsToDiscardPile([child.id], snapshotID: baseline.id))
        #expect(!model.scanState.refreshAfterFileTransfer(snapshotID: UUID()))
        #expect(model.scanState.refreshAfterFileTransfer(snapshotID: baseline.id))
        #expect(model.scanState.snapshot?.id == baseline.id)
        #expect(model.scanState.phase == .displaying)
        #expect(model.scanState.folderRescanState?.origin == .fileTransfer)
        #expect(!model.scanState.refreshAfterFileTransfer(snapshotID: baseline.id))
        #expect(service.rescanRequests.first?.baselineID == baseline.id)
        let incoming = makeTestFileNode(id: folder.id + "/incoming.txt", name: "incoming.txt")
        let updatedFolder = makeTestDirectoryNode(id: folder.id, name: folder.name, children: [child, incoming])
        let updatedRoot = makeTestDirectoryNode(id: root.id, name: root.name, children: [updatedFolder])
        let updated = ScanSnapshot(
            target: target,
            treeStore: FileTreeStore(root: updatedRoot, childrenByID: [root.id: [updatedFolder], folder.id: [child, incoming]]),
            startedAt: .now, treeReadStartedAt: Date(timeIntervalSince1970: 1), finishedAt: .now,
            scanWarnings: [], isComplete: true, scanOptions: ScanOptions()
        )
        service.yield(.finished(updated), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("external transfer reconciled") { !model.scanState.isScanOperationInProgress }
        #expect(model.scanState.snapshot?.id == baseline.id)
        #expect(model.scanState.snapshot?.treeReadStartedAt == updated.treeReadStartedAt)
        #expect(model.scanState.snapshot?.treeStore.node(id: incoming.id) != nil)
        #expect(model.navigation.focusedNodeID == folder.id)
        #expect(model.navigation.selectedNodeIDs == [child.id])
        #expect(model.discardPile.nodeIDs == [child.id])
        #expect(model.scanState.scanCompletionNotice == nil)
        model.cleanup()
    }

    @Test(arguments: [false, true])
    func testExternalTransferRefreshKeepsBaselineOnFailureOrCancellation(cancel: Bool) async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/drag-refresh-failure")
        let baseline = makeCoordinatorSnapshot(target: target, scanOptions: ScanOptions())
        coordinator.restoreCompletedSnapshot(baseline)
        #expect(coordinator.refreshAfterFileTransfer(snapshotID: baseline.id))
        if cancel {
            coordinator.stopScan(resetState: false)
            service.yield(.finished(makeCoordinatorSnapshot(target: target)), scanIndex: 0)
            service.finish(scanIndex: 0)
        } else {
            service.finish(scanIndex: 0, throwing: NSError(domain: "DragRefreshTest", code: 1))
        }
        try await waitUntil("refresh stopped") { !coordinator.isScanOperationInProgress }
        #expect(coordinator.snapshot?.id == baseline.id)
        #expect(coordinator.fileTreeStore?.root.id == baseline.root.id)
        #expect(coordinator.phase == .displaying)
        #expect(cancel || coordinator.scanErrorMessage != nil)
    }

    @Test
    func testStartAndFinishScanState() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .milliseconds(40))
        let target = makeCoordinatorTarget("/scan/root")
        let snapshot = makeCoordinatorSnapshot(target: target)

        coordinator.startScan(target, options: ScanOptions())

        #expect(coordinator.phase == .scanning)
        #expect(coordinator.selectedTarget == target)
        #expect(coordinator.snapshot == nil)
        #expect(coordinator.fileTreeStore == nil)
        #expect(service.requests.map(\.target) == [target])

        service.yield(.progress(makeCoordinatorMetrics(path: "/scan/root/a.txt", filesVisited: 1)), scanIndex: 0)
        try await waitUntil("initial progress") {
            coordinator.scanMetrics.currentPath == "/scan/root/a.txt"
        }

        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("finished scan") {
            coordinator.phase == .displaying
        }

        #expect(coordinator.snapshot?.target == target)
        #expect(coordinator.fileTreeStore?.root.id == snapshot.root.id)
        #expect(abs((coordinator.scanMetrics.progressFraction) - (1)) <= 0.0001)
        #expect(!(coordinator.canStopScan))
        #expect(coordinator.canRescan)
    }

    @Test
    func testExecutionModeUpdatesProgressAndResetsMetricsOnFallback() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(
            scanService: service,
            progressThrottleDuration: .zero
        )
        let target = makeCoordinatorTarget("/scan/mode")

        coordinator.startScan(target, options: ScanOptions())
        service.yield(.executionMode(.incremental), scanIndex: 0)
        service.yield(
            .progress(makeCoordinatorMetrics(path: "/scan/mode/changed.txt", filesVisited: 4)),
            scanIndex: 0
        )
        try await waitUntil("incremental mode and progress") {
            coordinator.progress.executionMode == .incremental
                && coordinator.scanMetrics.filesVisited == 4
        }

        service.yield(
            .executionMode(.fullFallback(.directoryRelistFailed)),
            scanIndex: 0
        )
        try await waitUntil("full fallback mode") {
            coordinator.progress.executionMode == .fullFallback(.directoryRelistFailed)
        }

        #expect(coordinator.scanMetrics.filesVisited == 0)
        #expect(coordinator.scanMetrics.currentPath == "")
        coordinator.stopScan()
    }

    @Test
    func testRescanPreparationAndCompletionNoticesFollowExecutionMode() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .zero)
        let target = makeCoordinatorTarget("/scan/notices")
        let baseline = makeCoordinatorSnapshot(target: target)

        coordinator.startScan(
            target,
            options: ScanOptions(),
            baseline: baseline,
            isRescan: true
        )
        #expect(coordinator.progress.executionMode == .preparingIncremental)

        service.yield(.executionMode(.incrementalNoChanges), scanIndex: 0)
        service.yield(.finished(makeCoordinatorSnapshot(target: target)), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("no-change completion notice") {
            coordinator.scanCompletionNotice == .noChanges
        }

        coordinator.dismissScanCompletionNotice()
        #expect(coordinator.scanCompletionNotice == nil)

        coordinator.startScan(
            target,
            options: ScanOptions(),
            baseline: baseline,
            isRescan: true
        )
        service.yield(.executionMode(.fullFallback(.changedScanOptions)), scanIndex: 1)
        service.yield(.finished(makeCoordinatorSnapshot(target: target)), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("fallback completion notice") {
            coordinator.scanCompletionNotice == .fullFallback(.changedScanOptions)
        }
    }

    @Test
    func testRestoreCompletedSnapshotDisplaysWithoutScanRequest() {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .milliseconds(40))
        let target = makeCoordinatorTarget("/scan/cached")
        let snapshot = makeCoordinatorSnapshot(target: target)

        coordinator.restoreCompletedSnapshot(snapshot)

        #expect(service.requests.isEmpty)
        #expect(coordinator.phase == .displaying)
        #expect(coordinator.selectedTarget == target)
        #expect(coordinator.snapshot?.target == target)
        #expect(coordinator.fileTreeStore?.root.id == snapshot.root.id)
        #expect(abs((coordinator.scanMetrics.progressFraction) - (1)) <= 0.0001)
    }

    @Test
    func testStoppingScanCancelsAndIgnoresLateEvents() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .milliseconds(40))
        let target = makeCoordinatorTarget("/scan/cancel")

        coordinator.startScan(target, options: ScanOptions(), onCompletion: { _ in
            Issue.record("A cancelled scan delivered a completed snapshot")
        })
        let scanTask = try #require(coordinator.scanTask)
        coordinator.stopScan()

        try await waitUntil("stream cancellation") {
            service.terminationCount > 0
        }

        service.yield(.finished(makeCoordinatorSnapshot(target: target)), scanIndex: 0)
        service.finish(scanIndex: 0)
        await scanTask.value

        #expect(coordinator.phase == .idle)
        #expect(coordinator.snapshot == nil)
        #expect(coordinator.fileTreeStore == nil)
        #expect(!(coordinator.canStopScan))
    }

    @Test
    func testStaleScanEventsCannotReplaceNewerScan() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .milliseconds(40))
        let firstTarget = makeCoordinatorTarget("/scan/first")
        let secondTarget = makeCoordinatorTarget("/scan/second")
        let firstSnapshot = makeCoordinatorSnapshot(target: firstTarget)
        let secondSnapshot = makeCoordinatorSnapshot(target: secondTarget)

        coordinator.startScan(firstTarget, options: ScanOptions())
        let firstScanTask = try #require(coordinator.scanTask)
        coordinator.startScan(secondTarget, options: ScanOptions())

        #expect(service.requests.map(\.target) == [firstTarget, secondTarget])

        service.yield(.finished(firstSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        await firstScanTask.value

        #expect(coordinator.phase == .scanning)
        #expect(coordinator.snapshot == nil)

        service.yield(.finished(secondSnapshot), scanIndex: 1)
        service.finish(scanIndex: 1)

        try await waitUntil("second scan finished") {
            coordinator.phase == .displaying
        }

        #expect(coordinator.selectedTarget == secondTarget)
        #expect(coordinator.snapshot?.target == secondTarget)
    }

    @Test
    func testProgressEventsAreThrottledToLatestPendingMetrics() async throws {
        let service = ControlledScanService()
        let clock = ManualTestClock()
        let coordinator = ScanCoordinator(
            scanService: service,
            progressThrottleDuration: .milliseconds(90),
            progressNow: { clock.now },
            sleepForProgress: clock.sleep
        )
        var publishedPaths: [String] = []
        let cancellable = coordinator.progress.$metrics.sink { metrics in
            guard !metrics.currentPath.isEmpty else { return }
            publishedPaths.append(metrics.currentPath)
        }
        defer {
            coordinator.stopScan()
            cancellable.cancel()
        }
        coordinator.startScan(makeCoordinatorTarget("/scan/progress"), options: ScanOptions())
        service.yield(.progress(makeCoordinatorMetrics(path: "first", filesVisited: 1)), scanIndex: 0)
        service.yield(.progress(makeCoordinatorMetrics(path: "second", filesVisited: 2)), scanIndex: 0)
        service.yield(.progress(makeCoordinatorMetrics(path: "third", filesVisited: 3)), scanIndex: 0)
        // An unthrottled event acts as a barrier: all three progress events have
        // been consumed before we inspect or advance the virtual clock.
        service.yield(.executionMode(.incremental), scanIndex: 0)
        try await waitUntil("progress burst consumed and timer scheduled") {
            coordinator.progress.executionMode == .incremental && clock.pendingSleeps == 1
        }
        #expect(publishedPaths == ["first"])
        clock.advance(by: .milliseconds(89))
        #expect(publishedPaths == ["first"])
        clock.advance(by: .milliseconds(1))
        try await waitUntil("trailing progress published") { publishedPaths.count == 2 }
        #expect(publishedPaths == ["first", "third"])
        #expect(coordinator.scanMetrics.filesVisited == 3)
    }

    @Test
    func testPublishedProgressDoesNotRegressWithinScan() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(
            scanService: service,
            progressThrottleDuration: .zero
        )
        var leading = makeCoordinatorMetrics(path: "leading", filesVisited: 6)
        leading.progressFraction = 0.6
        var trailing = makeCoordinatorMetrics(path: "trailing", filesVisited: 4)
        trailing.progressFraction = 0.4

        coordinator.startScan(
            makeCoordinatorTarget("/scan/monotonic-progress"),
            options: ScanOptions()
        )
        service.yield(.progress(leading), scanIndex: 0)
        service.yield(.progress(trailing), scanIndex: 0)

        try await waitUntil("latest progress counters") {
            coordinator.scanMetrics.currentPath == "trailing"
        }

        #expect(coordinator.scanMetrics.filesVisited == 4)
        #expect(abs((coordinator.scanMetrics.progressFraction) - (0.6)) <= 0.0001)
        coordinator.stopScan()
    }

    @Test
    func testFinishedScanFlushesPendingThrottledProgress() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .milliseconds(250))
        let target = makeCoordinatorTarget("/scan/finish-flush")
        let snapshot = makeCoordinatorSnapshot(target: target)
        var publishedPaths: [String] = []
        let cancellable = coordinator.progress.$metrics
            .sink { metrics in
                guard !metrics.currentPath.isEmpty else { return }
                publishedPaths.append(metrics.currentPath)
            }

        coordinator.startScan(target, options: ScanOptions())
        service.yield(.progress(makeCoordinatorMetrics(path: "first", filesVisited: 1)), scanIndex: 0)

        try await waitUntil("first progress publish") {
            publishedPaths == ["first"]
        }

        service.yield(.progress(makeCoordinatorMetrics(path: "pending-final", filesVisited: 2)), scanIndex: 0)
        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("finished scan with flushed progress") {
            coordinator.phase == .displaying
        }

        #expect(coordinator.scanMetrics.currentPath == "pending-final")
        #expect(abs((coordinator.scanMetrics.progressFraction) - (1)) <= 0.0001)
        #expect(publishedPaths.contains("pending-final"))
        cancellable.cancel()
    }

    @Test
    func testFolderRescanKeepsBaselineVisibleAndAtomicallyReplacesSubtree() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(
            scanService: service,
            progressThrottleDuration: .zero
        )
        let rootTarget = makeCoordinatorTarget("/scan/home")
        let folderTarget = makeCoordinatorTarget("/scan/home/Downloads")
        let checkpoint = ScanIncrementalCheckpoint(volumeUUID: "test-volume", eventID: 42)
        let baseline = makeCoordinatorHomeSnapshot(
            target: rootTarget,
            downloadsTarget: folderTarget,
            rootName: "home",
            scanOptions: ScanOptions(includeHiddenFiles: true),
            incrementalCheckpoint: checkpoint
        )
        let originalSibling = try #require(baseline.treeStore.node(id: rootTarget.id + "/notes.txt"))
        coordinator.restoreCompletedSnapshot(baseline)

        #expect(coordinator.rescanFolder(id: folderTarget.id))
        #expect(!(coordinator.rescanFolder(id: folderTarget.id)))
        #expect(coordinator.snapshot?.id == baseline.id)
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        #expect(coordinator.folderRescanState == FolderRescanState(
            nodeName: "Downloads", origin: .manualFolder(nodeID: folderTarget.id)
        ))
        #expect(coordinator.isScanOperationInProgress)
        #expect(
            service.requests.map(\.target) == [
                ScanTarget(url: folderTarget.url, kind: .folder)
            ])
        #expect(service.subtreeBehaviorTargets == [rootTarget])
        #expect(service.requests.first?.options.includeHiddenFiles == true)
        #expect(service.requests.first?.options.exclusionRootPath == rootTarget.id)

        service.yield(
            .progress(
                makeCoordinatorMetrics(
                    path: folderTarget.id + "/new.dat",
                    filesVisited: 1
                )),
            scanIndex: 0
        )
        let first = makeTestFileNode(
            id: folderTarget.id + "/new.dat",
            name: "new.dat",
            size: 50
        )
        let second = makeTestFileNode(
            id: folderTarget.id + "/other.dat",
            name: "other.dat",
            size: 30
        )
        let replacementRoot = makeTestDirectoryNode(
            id: folderTarget.id,
            name: "Downloads",
            children: [first, second]
        )
        let replacementStore = FileTreeStore(
            root: replacementRoot,
            childrenByID: [replacementRoot.id: [first, second]]
        )
        let replacementWarning = ScanWarning(
            path: first.id,
            message: "replacement warning",
            category: .fileSystem
        )
        let replacement = makeCoordinatorSnapshot(
            target: folderTarget,
            root: replacementRoot,
            store: replacementStore,
            warnings: [replacementWarning]
        )

        service.yield(.finished(replacement), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("folder rescan finished") {
            coordinator.scanCompletionNotice == .folderUpdated(name: "Downloads")
        }

        let updated = try #require(coordinator.snapshot)
        #expect(updated.id == baseline.id)
        #expect(updated.target == baseline.target)
        #expect(updated.incrementalCheckpoint == checkpoint)
        #expect(
            updated.treeStore.children(of: folderTarget.id).map(\.id) == [
                first.id,
                second.id,
            ])
        #expect(updated.treeStore.node(id: originalSibling.id) == originalSibling)
        #expect(updated.scanWarnings.map(\.path) == [replacementWarning.path])
        #expect(try #require(updated.finishedAt) > (try #require(baseline.finishedAt)))
        #expect(!(coordinator.isScanOperationInProgress))
        #expect(coordinator.folderRescanState == nil)
    }

    /// The changes elsewhere tell where the other path of a linked file is.
    @Test
    func testFolderRescanWithUnknownCopyRescansWholeTarget() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .zero)
        let rootTarget = makeCoordinatorTarget("/scan/shared")
        let folderTarget = makeCoordinatorTarget("/scan/shared/Changed")
        let options = ScanOptions()
        let baseline = makeCoordinatorHomeSnapshot(
            target: rootTarget, downloadsTarget: folderTarget, rootName: "shared", scanOptions: options)
        coordinator.restoreCompletedSnapshot(baseline)
        var starts: [String] = []
        var finishes: [(String, FolderRescanResult)] = []
        coordinator.onFolderRescanStarted = { starts.append($0) }
        coordinator.onFolderRescanFinished = { finishes.append(($0, $1)) }

        #expect(coordinator.rescanFolder(id: folderTarget.id))
        #expect(starts == [folderTarget.id])
        #expect(!coordinator.isWholeScanInProgress)
        service.yield(.finished(makeSnapshotWithLinkedFile(in: folderTarget)), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("folder rescan continues with the whole target") { service.rescanRequests.count == 1 }
        #expect(finishes.isEmpty)
        #expect(coordinator.isWholeScanInProgress)
        let request = try #require(service.rescanRequests.first)
        #expect(request.target == rootTarget)
        #expect(request.options == options)
        #expect(request.baselineID == baseline.id)
        // The change log may not know yet about changes that were found.
        #expect(request.relistedPaths == [folderTarget.id])
        #expect(coordinator.folderRescanState == FolderRescanState(
            nodeName: rootTarget.displayName, origin: .manualFolder(nodeID: folderTarget.id)
        ))

        let rescanned = makeCoordinatorSnapshot(target: rootTarget, scanOptions: options)
        service.yield(.executionMode(.incremental), scanIndex: 1)
        service.yield(.finished(rescanned), scanIndex: 1)
        service.finish(scanIndex: 1)

        try await waitUntil("whole target rescanned") { coordinator.scanCompletionNotice == .incrementalUpdated }
        #expect(coordinator.snapshot?.id == rescanned.id)
        #expect(coordinator.folderRescanState == nil)
        #expect(finishes.map(\.0) == [folderTarget.id])
        #expect(finishes.map(\.1) == [.updated])
    }

    @Test(arguments: [false, true])
    func testBackgroundRefreshPreservesExpandedDirectoryAndDescendants(refreshAncestor: Bool) async throws {
        let target = ScanTarget(url: try makeTemporaryDirectory())
        let rootURL = target.url
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let parentURL = rootURL.appending(path: "parent", directoryHint: .isDirectory)
        let expandedURL = parentURL.appending(path: "expanded", directoryHint: .isDirectory)
        let collapsedURL = parentURL.appending(path: "collapsed", directoryHint: .isDirectory)
        func populate(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            for index in 0..<20 {
                try Data(repeating: UInt8(index), count: 32)
                    .write(to: url.appending(path: "file-\(index).txt"))
            }
        }
        try populate(expandedURL)
        try populate(collapsedURL)
        var options = ScanOptions()
        options.autoSummarizeMinFileCount = 20
        options.autoSummarizeMaxAverageFileSize = 256
        options.autoSummarizeMinDepthForSummarization = 2
        let engine = ScanEngine()
        var initialScan: Result<ScanSnapshot, Error>?
        let initialScanTask = Task {
            do {
                var baseline: ScanSnapshot?
                for try await event in engine.scan(target: target, options: options) {
                    if case .finished(let snapshot) = event { baseline = snapshot }
                }
                initialScan = .success(try #require(baseline))
            } catch {
                initialScan = .failure(error)
            }
        }
        defer { initialScanTask.cancel() }
        try await waitUntil("initial summarized scan completes") { initialScan != nil }
        let initial = try #require(initialScan).get()
        let summarized = try #require(initial.treeStore.node(id: expandedURL.path))
        #expect(summarized.isAutoSummarized)
        #expect(initial.treeStore.node(id: collapsedURL.path)?.isAutoSummarized == true)
        let coordinator = ScanCoordinator(scanService: IncrementalScanService(engine: engine))
        defer { coordinator.stopScan() }
        coordinator.restoreCompletedSnapshot(initial)
        var expansionOptions = options
        expansionOptions.autoSummarizeDirectories = false
        var expansionResult: ScanExpansionResult?
        coordinator.expandSummarizedNode(summarized, options: expansionOptions) { result in
            expansionResult = result
        }
        try await waitUntil("explicit directory expansion completes") { expansionResult != nil }
        guard case .expanded = try #require(expansionResult) else {
            Issue.record("Expected successful explicit expansion")
            return
        }
        #expect(coordinator.snapshot?.treeStore.children(of: expandedURL.path).count == 20)
        let newFileURL = expandedURL.appending(path: "new.txt")
        try Data(repeating: 42, count: 32).write(to: newFileURL)
        let newDirectoryURL = parentURL.appending(path: "new-directory", directoryHint: .isDirectory)
        if refreshAncestor { try populate(newDirectoryURL) }
        var result: FolderRescanResult?
        coordinator.onFolderRescanFinished = { _, completion in result = completion }
        try #require(coordinator.refreshFolderInBackground(id: refreshAncestor ? parentURL.path : expandedURL.path))
        try await waitUntil("expanded contents refresh completes") { result != nil }

        #expect(result == .updated)
        #expect(coordinator.snapshot?.treeStore.node(id: expandedURL.path)?.isAutoSummarized == false)
        #expect(coordinator.snapshot?.treeStore.children(of: expandedURL.path).count == 21)
        #expect(coordinator.snapshot?.treeStore.node(id: newFileURL.path) != nil)
        #expect(coordinator.snapshot?.treeStore.node(id: collapsedURL.path)?.isAutoSummarized == true)
        #expect(coordinator.snapshot?.treeStore.children(of: collapsedURL.path).isEmpty == true)
        if refreshAncestor {
            #expect(coordinator.snapshot?.treeStore.node(id: newDirectoryURL.path)?.isAutoSummarized == true)
            #expect(coordinator.snapshot?.treeStore.children(of: newDirectoryURL.path).isEmpty == true)
        }
    }

    /// A scan of `/` keeps `/private/...` paths, which Foundation would shorten to `/...`.
    @Test(arguments: [false, true])
    func testRescanningAndExpandingKeepPathsBelowPrivate(expands: Bool) async throws {
        let rootURL = URL(filePath: "/private/tmp/radix-private-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folderURL = rootURL.appending(path: "folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        for index in 0..<20 {
            try Data(repeating: 1, count: 32).write(to: folderURL.appending(path: "file-\(index).txt"))
        }
        let target = ScanTarget(id: rootURL.path, url: rootURL, displayName: "private", kind: .folder)
        var options = ScanOptions()
        if expands {
            options.autoSummarizeMinFileCount = 20
            options.autoSummarizeMaxAverageFileSize = 256
            options.autoSummarizeMinDepthForSummarization = 1
        }
        let baseline = try await completedScan(of: target, options: options)
        let folder = try #require(baseline.treeStore.node(id: folderURL.path))
        #expect(folder.isAutoSummarized == expands)
        let coordinator = ScanCoordinator(scanService: IncrementalScanService())
        defer { coordinator.stopScan() }
        coordinator.restoreCompletedSnapshot(baseline)
        let addedURL = folderURL.appending(path: "added.txt")
        try Data(repeating: 2, count: 32).write(to: addedURL)

        if expands {
            var expansion: ScanExpansionResult?
            coordinator.expandSummarizedNode(folder, options: ScanOptions(autoSummarizeDirectories: false)) {
                expansion = $0
            }
            try await waitUntil("expansion completes") { expansion != nil }
        } else {
            var result: FolderRescanResult?
            coordinator.onFolderRescanFinished = { _, completion in result = completion }
            try #require(coordinator.rescanFolder(id: folder.id))
            try await waitUntil("folder rescan completes") { result != nil }
        }

        let updated = try #require(coordinator.snapshot?.treeStore)
        #expect(updated.childIDs(of: rootURL.path) == [folderURL.path])
        #expect(updated.children(of: folderURL.path).count == 21)
        #expect(updated.node(id: addedURL.path) != nil)
    }

    private func completedScan(of target: ScanTarget, options: ScanOptions) async throws -> ScanSnapshot {
        for try await event in ScanEngine().scan(target: target, options: options) {
            if case .finished(let snapshot) = event { return snapshot }
        }
        throw CancellationError()
    }

    @Test(arguments: [false, true])
    func testManualRescanPreemptsBackgroundRefresh(startFullScan: Bool) async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/scan/preemption")
        let folderTarget = makeCoordinatorTarget(target.id + "/Downloads")
        let baseline = makeCoordinatorHomeSnapshot(
            target: target, downloadsTarget: folderTarget, rootName: "root", scanOptions: ScanOptions()
        )
        coordinator.restoreCompletedSnapshot(baseline)
        var starts: [String] = []
        var finishes: [(String, FolderRescanResult)] = []
        coordinator.onFolderRescanStarted = { starts.append($0) }
        coordinator.onFolderRescanFinished = { finishes.append(($0, $1)) }
        #expect(coordinator.refreshFolderInBackground(id: folderTarget.id))
        let backgroundTask = try #require(coordinator.scanTask)
        #expect(coordinator.isScanOperationInProgress)
        #expect(!coordinator.isForegroundScanOperationInProgress)
        #expect(coordinator.canRescan)
        #expect(coordinator.canRescanFolder(id: folderTarget.id))
        #expect(!coordinator.canRefreshFolderInBackground(id: folderTarget.id))
        if startFullScan {
            coordinator.startScan(target, options: ScanOptions(), baseline: baseline, isRescan: true)
        } else {
            #expect(coordinator.rescanFolder(id: folderTarget.id))
        }
        #expect(coordinator.isForegroundScanOperationInProgress)
        #expect(!coordinator.canRescan)
        #expect(finishes.map(\.0) == [folderTarget.id])
        #expect(finishes.map(\.1) == [.cancelled])
        #expect(starts == (startFullScan ? [folderTarget.id] : [folderTarget.id, folderTarget.id]))
        let replacement = makeCoordinatorSnapshot(
            target: startFullScan ? target : folderTarget, scanOptions: ScanOptions()
        )
        service.yield(.finished(replacement), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("manual replacement finishes") { !coordinator.isScanOperationInProgress }
        await backgroundTask.value
        #expect(finishes.map(\.1) == (startFullScan ? [.cancelled] : [.cancelled, .updated]))
        #expect(coordinator.snapshot?.treeStore.node(id: replacement.root.id) == replacement.root)
    }

    @Test(arguments: [false, true])
    func testManualRescanRetiresAlreadyComputedBackgroundReplacement(startFullScan: Bool) async throws {
        let service = ControlledScanService()
        let target = makeCoordinatorTarget("/scan/computed-preemption")
        let folderTarget = makeCoordinatorTarget(target.id + "/Downloads")
        let transform = PausingSnapshotTransformService(
            pausedReplacementID: folderTarget.id, pausesAfterSubtreeReplacement: true
        )
        let coordinator = ScanCoordinator(scanService: service, snapshotTransformService: transform)
        defer {
            coordinator.stopScan()
            Task { await transform.resume() }
        }
        let baseline = makeCoordinatorHomeSnapshot(
            target: target, downloadsTarget: folderTarget, rootName: "root", scanOptions: ScanOptions()
        )
        coordinator.restoreCompletedSnapshot(baseline)
        var finishes: [(String, FolderRescanResult)] = []
        coordinator.onFolderRescanFinished = { finishes.append(($0, $1)) }
        try #require(coordinator.refreshFolderInBackground(id: folderTarget.id))
        let backgroundTask = try #require(coordinator.scanTask)
        let retiredFile = makeTestFileNode(id: folderTarget.id + "/retired.dat", name: "retired.dat", size: 40)
        let retiredRoot = makeTestDirectoryNode(id: folderTarget.id, name: "Downloads", children: [retiredFile])
        service.yield(.finished(makeCoordinatorSnapshot(
            target: folderTarget, root: retiredRoot,
            store: FileTreeStore(root: retiredRoot, childrenByID: [retiredRoot.id: [retiredFile]])
        )), scanIndex: 0)
        service.finish(scanIndex: 0)
        // The background stream has already finished. Hold its computed merge
        // result so cancelling that stream cannot discard the race being tested.
        try await transform.waitUntilPaused()
        let retiredReplacement = try #require(await transform.pausedSubtreeReplacement)
        #expect(retiredReplacement.treeStore.node(id: retiredFile.id) == retiredFile)
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        if startFullScan {
            coordinator.startScan(target, options: ScanOptions(), baseline: baseline, isRescan: true)
        } else {
            try #require(coordinator.rescanFolder(id: folderTarget.id))
        }
        let replacementTarget = startFullScan ? target : folderTarget
        let currentFile = makeTestFileNode(
            id: replacementTarget.id + "/current.dat", name: "current.dat", size: 80
        )
        let currentRoot = makeTestDirectoryNode(
            id: replacementTarget.id, name: replacementTarget.displayName, children: [currentFile]
        )
        service.yield(.finished(makeCoordinatorSnapshot(
            target: replacementTarget, root: currentRoot,
            store: FileTreeStore(root: currentRoot, childrenByID: [currentRoot.id: [currentFile]])
        )), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("newer manual replacement is applied") {
            !coordinator.isScanOperationInProgress && coordinator.snapshot?.treeStore.node(id: currentFile.id) != nil
        }
        let applied = try #require(coordinator.snapshot)
        let finishedNodeIDs = finishes.map(\.0)
        let finishedResults = finishes.map(\.1)
        #expect(finishedNodeIDs == (startFullScan ? [folderTarget.id] : [folderTarget.id, folderTarget.id]))
        #expect(finishedResults == (startFullScan ? [.cancelled] : [.cancelled, .updated]))
        await transform.resume()
        var backgroundTaskFinished = false
        let retiredCompletion = Task {
            await backgroundTask.value
            backgroundTaskFinished = true
        }
        defer { retiredCompletion.cancel() }
        try await waitUntil("retired background replacement is released") { backgroundTaskFinished }
        #expect(coordinator.snapshot?.treeStore.contentID == applied.treeStore.contentID)
        #expect(coordinator.snapshot?.id == applied.id)
        #expect(coordinator.snapshot?.treeStore.node(id: currentFile.id) == currentFile)
        #expect(coordinator.snapshot?.treeStore.node(id: retiredFile.id) == nil)
        #expect(finishes.map(\.0) == finishedNodeIDs)
        #expect(finishes.map(\.1) == finishedResults)
        #expect(!coordinator.isScanOperationInProgress)
    }

    @Test
    func testBackgroundRefreshAllowsFolderRootAndRejectsVolumeRootAndImportedSnapshots() {
        let coordinator = ScanCoordinator()
        let folderTarget = makeCoordinatorTarget("/scan/Downloads")
        let folder = makeCoordinatorSnapshot(target: folderTarget, scanOptions: ScanOptions())
        coordinator.restoreCompletedSnapshot(folder)
        #expect(coordinator.canRefreshFolderInBackground(id: folder.root.id))
        #expect(!coordinator.canRescanFolder(id: folder.root.id))

        let volumeTarget = ScanTarget(url: URL(filePath: "/scan/volume"), kind: .volume)
        let volume = makeCoordinatorSnapshot(target: volumeTarget, scanOptions: ScanOptions())
        coordinator.restoreCompletedSnapshot(volume)
        #expect(!coordinator.canRefreshFolderInBackground(id: volume.root.id))

        let imported = ScanSnapshot(
            target: folder.target,
            treeStore: folder.treeStore,
            startedAt: folder.startedAt,
            finishedAt: folder.finishedAt,
            scanWarnings: [],
            isComplete: true,
            scanOptions: folder.scanOptions,
            source: .imported(ImportedSnapshotContext(
                sourceURL: URL(filePath: "/saved.radixscan"),
                pathMode: .absolute,
                liveActionCapability: .pathValidation
            ))
        )
        coordinator.restoreCompletedSnapshot(imported)
        #expect(!coordinator.canRefreshFolderInBackground(id: imported.root.id))
    }

    @Test
    func testBackgroundFolderRootRefreshKeepsSnapshotIdentityAndCompletesQuietly() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/scan/Downloads")
        let baseline = makeCoordinatorSnapshot(target: target, scanOptions: ScanOptions())
        coordinator.restoreCompletedSnapshot(baseline)
        var completions: [(String, FolderRescanResult)] = []
        coordinator.onFolderRescanFinished = { completions.append(($0, $1)) }

        #expect(coordinator.refreshFolderInBackground(id: target.id))
        #expect(coordinator.folderRescanState?.isBackground == true)
        #expect(coordinator.folderRescanState?.origin == .automaticFolder(nodeID: target.id))
        #expect(coordinator.phase == .displaying)
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        let file = makeTestFileNode(id: target.id + "/new.dat", name: "new.dat", size: 90)
        let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [file])
        service.yield(.finished(makeCoordinatorSnapshot(
            target: target,
            root: root,
            store: FileTreeStore(root: root, childrenByID: [root.id: [file]])
        )), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("background folder root replacement") { completions.count == 1 }

        #expect(completions[0].0 == target.id)
        #expect(completions[0].1 == .updated)
        #expect(coordinator.snapshot?.id == baseline.id)
        #expect(coordinator.snapshot?.treeStore.node(id: file.id) == file)
        #expect(coordinator.scanCompletionNotice == nil)
        #expect(coordinator.scanErrorMessage == nil)
        #expect(coordinator.folderRescanState == nil)
    }

    @Test
    func testBackgroundRefreshSkipsUnchangedTreeReplacement() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/scan/unchanged")
        let baseline = makeCoordinatorSnapshot(target: target, scanOptions: ScanOptions())
        coordinator.restoreCompletedSnapshot(baseline)
        var succeeded = false
        coordinator.onFolderRescanFinished = { _, result in succeeded = result == .updated }
        #expect(coordinator.refreshFolderInBackground(id: target.id))
        let unchanged = makeCoordinatorSnapshot(
            target: target,
            root: baseline.root,
            store: FileTreeStore(
                root: baseline.root,
                childrenByID: [baseline.root.id: baseline.treeStore.children(of: baseline.root.id)]
            )
        )
        service.yield(.finished(unchanged), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("no-change background refresh") { succeeded }
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        #expect(coordinator.snapshot?.finishedAt == baseline.finishedAt)
        #expect(coordinator.scanCompletionNotice == nil)
    }

    @Test
    func testBackgroundRefreshRevealsReplacementWithReusedFileIdentity() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/scan/reused-identity")
        let birthTime = Date(timeIntervalSinceReferenceDate: 100)
        let fileID = target.id + "/marked.txt"
        func snapshot(resourceIdentifier: Data) -> ScanSnapshot {
            let file = makeTestFileNode(
                id: fileID, name: "marked.txt",
                fileIdentity: .fileSystem(
                    device: 1, inode: 2, resourceEvidence: .identifier(resourceIdentifier), birthTime: birthTime
                )
            )
            let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [file])
            return makeCoordinatorSnapshot(
                target: target, root: root,
                store: FileTreeStore(root: root, childrenByID: [root.id: [file]]),
                scanOptions: ScanOptions()
            )
        }
        let baseline = snapshot(resourceIdentifier: Data([1]))
        let marked = try #require(baseline.treeStore.node(id: fileID))
        let pile = DiscardPileState(marks: [.init(node: marked, treeID: baseline.treeStore.contentID, scannedAt: baseline.startedAt)])
        coordinator.restoreCompletedSnapshot(baseline)
        try #require(pile.matchingNodeIDs(in: coordinator.snapshot) == [fileID])

        try #require(coordinator.refreshFolderInBackground(id: target.id))
        let refresh = try #require(coordinator.scanTask)
        let replacement = snapshot(resourceIdentifier: Data([2]))
        service.yield(.finished(replacement), scanIndex: 0)
        service.finish(scanIndex: 0)
        await refresh.value

        let displayedFile = coordinator.snapshot?.treeStore.node(id: fileID)
        #expect(displayedFile?.fileIdentity?.trashResourceIdentifier == Data([2]))
        #expect(pile.matchingNodeIDs(in: coordinator.snapshot).isEmpty)
    }

    @Test
    func testUnchangedAutomaticVolumeSubtreeDoesNotQueryCapacityOrRebuildTree() async throws {
        let service = ControlledScanService()
        let capacityProvider = CoordinatorCapacityProbe()
        let coordinator = ScanCoordinator(
            scanService: service,
            volumeCapacityProvider: { _ in await capacityProvider.refresh() }
        )
        let target = makeTestTarget("/scan/volume-unchanged", kind: .volume)
        let folderTarget = makeCoordinatorTarget(target.id + "/Downloads")
        let home = makeCoordinatorHomeSnapshot(
            target: target,
            downloadsTarget: folderTarget,
            rootName: "Volume",
            scanOptions: ScanOptions()
        )
        let capacity = VolumeCapacitySnapshot(totalCapacity: 1_000, availableCapacity: 500)
        let baseline = ScanSnapshot(
            id: home.id,
            target: target,
            treeStore: home.treeStore,
            startedAt: home.startedAt,
            finishedAt: home.finishedAt,
            scanWarnings: [],
            isComplete: true,
            scanOptions: home.scanOptions,
            volumeCapacity: capacity
        )
        coordinator.restoreCompletedSnapshot(baseline)
        let folder = try #require(baseline.treeStore.node(id: folderTarget.id))
        var result: FolderRescanResult?
        coordinator.onFolderRescanFinished = { _, completion in result = completion }
        #expect(coordinator.refreshFolderInBackground(id: folder.id))
        service.yield(.finished(makeCoordinatorSnapshot(
            target: folderTarget,
            root: folder,
            store: FileTreeStore(root: folder, childrenByID: [folder.id: baseline.treeStore.children(of: folder.id)])
        )), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("unchanged volume subtree skipped") { result != nil }
        #expect(result == .updated)
        #expect(await capacityProvider.calls == 0)
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        #expect(coordinator.snapshot?.volumeCapacity == capacity)
    }

    @Test(arguments: [false, true])
    func testBackgroundRefreshWaitsToApplyAndPreservesConcurrentRemoval(removeFile: Bool) async throws {
        let service = ControlledScanService()
        let transform = PausingSnapshotTransformService()
        let coordinator = ScanCoordinator(scanService: service, snapshotTransformService: transform)
        let target = makeCoordinatorTarget("/scan/deferred")
        let baseline = makeCoordinatorSnapshot(target: target, scanOptions: ScanOptions())
        let originalFile = try #require(baseline.treeStore.children(of: target.id).first)
        coordinator.restoreCompletedSnapshot(baseline)
        var canApply = false
        var applicationCheckCount = 0
        coordinator.canApplyBackgroundRefresh = {
            applicationCheckCount += 1
            return canApply
        }
        var completion: FolderRescanResult?
        coordinator.onFolderRescanFinished = { _, success in completion = success }
        #expect(coordinator.refreshFolderInBackground(id: target.id))
        let changedFile = makeTestFileNode(id: target.id + "/changed.dat", name: "changed.dat", size: 40)
        let refreshedFiles = [originalFile, changedFile]
        let changedRoot = makeTestDirectoryNode(id: target.id, name: target.displayName, children: refreshedFiles)
        service.yield(.finished(makeCoordinatorSnapshot(
            target: target,
            root: changedRoot,
            store: FileTreeStore(root: changedRoot, childrenByID: [target.id: refreshedFiles])
        )), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("refresh waits for safe application") { applicationCheckCount > 0 }
        #expect(await transform.recordedReplacementIDs().isEmpty)
        #expect(completion == nil)
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        if removeFile {
            let didRemove = await coordinator.removeNodesFromCurrentSnapshot([originalFile])
            try #require(didRemove)
        }
        canApply = true
        coordinator.canApplyBackgroundRefreshMayHaveChanged()
        try await waitUntil("deferred refresh completed") { completion != nil }
        #expect(completion == (removeFile ? .cancelled : .updated))
        #expect(await transform.recordedReplacementIDs() == (removeFile ? [] : [target.id]))
        if removeFile {
            #expect(coordinator.snapshot?.treeStore.children(of: target.id).isEmpty == true)
        } else {
            #expect(coordinator.snapshot?.treeStore.node(id: changedFile.id) == changedFile)
        }
    }

    /// Space goes to the first path of a file, so it moves when a copy comes or goes.
    @Test(arguments: [false, true])
    func testFolderRescanSharesSpaceWithOtherFolders(isBackground: Bool) async throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let first = rootURL.appending(path: "a", directoryHint: .isDirectory)
        let second = rootURL.appending(path: "b", directoryHint: .isDirectory)
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data(repeating: 1, count: 80_000).write(to: first.appending(path: "clone"))
        try Data(repeating: 2, count: 160_000).write(to: first.appending(path: "link"))
        try FileManager.default.copyItem(at: first.appending(path: "clone"), to: second.appending(path: "clone"))
        try FileManager.default.linkItem(at: first.appending(path: "link"), to: second.appending(path: "link"))
        let target = ScanTarget(url: rootURL)
        let service = IncrementalScanService()
        func fullScan() async throws -> ScanSnapshot {
            var finished: ScanSnapshot?
            for try await event in service.scan(target: target, options: ScanOptions()) {
                if case .finished(let snapshot) = event { finished = snapshot }
            }
            return try #require(finished)
        }
        let coordinator = ScanCoordinator(scanService: service)
        defer { coordinator.stopScan() }
        coordinator.restoreCompletedSnapshot(try await fullScan())
        #expect(coordinator.snapshot?.treeStore.node(id: second.path)?.allocatedSize == 0)
        var results: [FolderRescanResult] = []
        coordinator.onFolderRescanFinished = { results.append($1) }
        func rescan(_ folder: URL) async throws {
            let count = results.count
            try #require(isBackground
                ? coordinator.refreshFolderInBackground(id: folder.path) : coordinator.rescanFolder(id: folder.path))
            try await waitUntil("folder rescanned") { results.count > count }
            #expect(results.last == .updated)
        }

        // Its files hold space in the other folder, which is no change. The first rescan
        // adds what is only known about the top folder of a scan.
        try await rescan(second)
        let contentID = coordinator.snapshot?.treeStore.contentID
        try await rescan(second)
        if isBackground { #expect(coordinator.snapshot?.treeStore.contentID == contentID) }

        for name in ["clone", "link"] { try FileManager.default.removeItem(at: first.appending(path: name)) }
        try await rescan(first)

        let updated = try #require(coordinator.snapshot).treeStore
        let expected = try await fullScan().treeStore
        #expect(updated.node(id: second.path)?.allocatedSize ?? 0 >= 240_000)
        for path in [rootURL.path, first.path, second.path, second.path + "/clone", second.path + "/link"] {
            #expect(updated.node(id: path) == expected.node(id: path))
        }
        #expect(coordinator.scanCompletionNotice == (isBackground ? nil : .folderUpdated(name: "a")))
    }

    /// Its size and date stay the same, but its files take up half the space.
    @Test
    func testBackgroundRefreshNoticesFilesLinkedInsidePackage() async throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let folder = rootURL.appending(path: "folder", directoryHint: .isDirectory)
        let package = folder.appending(path: "Files.app", directoryHint: .isDirectory)
        let resources = package.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let one = resources.appending(path: "one"), two = resources.appending(path: "two")
        for file in [one, two] { try Data(repeating: 1, count: 100_000).write(to: file) }
        let service = IncrementalScanService()
        var scanned: ScanSnapshot?
        for try await event in service.scan(target: ScanTarget(url: rootURL), options: ScanOptions()) {
            if case .finished(let snapshot) = event { scanned = snapshot }
        }
        let coordinator = ScanCoordinator(scanService: service)
        defer { coordinator.stopScan() }
        coordinator.restoreCompletedSnapshot(try #require(scanned))
        var results: [FolderRescanResult] = []
        coordinator.onFolderRescanFinished = { results.append($1) }
        for change in [false, true] {
            if change {
                try FileManager.default.removeItem(at: two)
                try FileManager.default.linkItem(at: one, to: two)
            }
            let count = results.count
            try #require(coordinator.refreshFolderInBackground(id: folder.path))
            try await waitUntil("folder refreshed") { results.count > count }
        }
        #expect(results == [.updated, .updated])
        let size = try #require(coordinator.snapshot?.treeStore.node(id: package.path)?.allocatedSize)
        #expect(size < 150_000)
    }

    @Test
    func testBackgroundRefreshLeavesUnknownCopiesToManualRescan() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/scan/shared-background")
        let folderTarget = makeCoordinatorTarget(target.id + "/Downloads")
        let baseline = makeCoordinatorHomeSnapshot(
            target: target,
            downloadsTarget: folderTarget,
            rootName: "root",
            scanOptions: ScanOptions()
        )
        coordinator.restoreCompletedSnapshot(baseline)
        var completion: FolderRescanResult?
        coordinator.onFolderRescanFinished = { _, success in completion = success }
        #expect(coordinator.refreshFolderInBackground(id: folderTarget.id))
        service.yield(.finished(makeSnapshotWithLinkedFile(in: folderTarget)), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("background refresh gives up") { completion != nil }
        #expect(completion == .failed)
        #expect(service.requests.count == 1)
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs == [folderTarget.id])
        #expect(!coordinator.canRefreshFolderInBackground(id: folderTarget.id))
        #expect(coordinator.scanErrorMessage == nil)
        #expect(coordinator.scanCompletionNotice == nil)

        #expect(coordinator.rescanFolder(id: folderTarget.id))
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs.isEmpty)
        coordinator.stopScan()
    }

    @Test(arguments: [false, true])
    func testBackgroundRefreshFailureOrCancellationKeepsBaselineAndReportsOnce(cancel: Bool) async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/scan/background-failure")
        let baseline = makeCoordinatorSnapshot(target: target, scanOptions: ScanOptions())
        coordinator.restoreCompletedSnapshot(baseline)
        var completions: [FolderRescanResult] = []
        coordinator.onFolderRescanFinished = { _, success in completions.append(success) }
        #expect(coordinator.refreshFolderInBackground(id: target.id))
        let task = try #require(coordinator.scanTask)
        if cancel {
            coordinator.stopScan()
        } else {
            service.finish(scanIndex: 0, throwing: CocoaError(.fileReadNoPermission))
        }
        await task.value
        #expect(completions == [cancel ? .cancelled : .failed])
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        #expect(coordinator.phase == .displaying)
        #expect(coordinator.scanErrorMessage == nil)
        #expect(coordinator.scanCompletionNotice == nil)
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs == (cancel ? [] : [target.id]))
    }

    @Test
    func testBackgroundFailuresRemainBlockedIndependentlyUntilManualRefresh() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let target = makeCoordinatorTarget("/scan/multiple-failures")
        let folders = ["Downloads", "Documents"].map {
            makeTestDirectoryNode(id: target.id + "/" + $0, name: $0, children: [])
        }
        let root = makeTestDirectoryNode(id: target.id, name: "Home", children: folders)
        let baseline = makeCoordinatorSnapshot(
            target: target,
            root: root,
            store: FileTreeStore(root: root, childrenByID: [root.id: folders]),
            scanOptions: ScanOptions()
        )
        coordinator.restoreCompletedSnapshot(baseline)
        var results: [FolderRescanResult] = []
        coordinator.onFolderRescanFinished = { _, result in results.append(result) }
        for (index, folder) in folders.enumerated() {
            #expect(coordinator.refreshFolderInBackground(id: folder.id))
            let task = try #require(coordinator.scanTask)
            service.finish(scanIndex: index, throwing: CocoaError(.fileReadNoPermission))
            await task.value
        }
        #expect(results == [.failed, .failed])
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs == Set(folders.map(\.id)))
        #expect(folders.allSatisfy { !coordinator.canRefreshFolderInBackground(id: $0.id) })
        #expect(coordinator.rescanFolder(id: folders[0].id))
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs == [folders[1].id])
        coordinator.stopScan()
        coordinator.restoreCompletedSnapshot(baseline)
        #expect(coordinator.backgroundRefreshManualRescanNodeIDs.isEmpty)
    }

    @Test
    func testFolderRescanRefreshesWholeVolumeCapacityAccounting() async throws {
        let service = ControlledScanService()
        let refreshedCapacity = VolumeCapacitySnapshot(
            totalCapacity: 1_000_000_000,
            availableCapacity: 300_000_000
        )
        let coordinator = ScanCoordinator(
            scanService: service,
            volumeCapacityProvider: { _ in
                VolumeCapacityRefresh(
                    capacity: refreshedCapacity,
                    reconcilesTree: true
                )
            },
            progressThrottleDuration: .zero
        )
        let volumeTarget = ScanTarget(
            url: URL(filePath: "/test-volume", directoryHint: .isDirectory),
            kind: .volume
        )
        let oldFile = makeTestFileNode(
            id: volumeTarget.id + "/Folder/old.dat",
            name: "old.dat",
            size: 20
        )
        let folder = makeTestDirectoryNode(
            id: volumeTarget.id + "/Folder",
            name: "Folder",
            children: [oldFile]
        )
        let root = makeTestDirectoryNode(
            id: volumeTarget.id,
            name: "Test Volume",
            children: [folder]
        )
        let baselineStore = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder],
                folder.id: [oldFile],
            ])
        let baseline = ScanSnapshot(
            target: volumeTarget,
            treeStore: baselineStore,
            startedAt: .now,
            finishedAt: .now,
            scanWarnings: [],
            isComplete: true,
            scanOptions: ScanOptions(),
            volumeCapacity: VolumeCapacitySnapshot(
                totalCapacity: 1_000_000_000,
                availableCapacity: 400_000_000
            ),
            incrementalCheckpoint: ScanIncrementalCheckpoint(
                volumeUUID: "test-volume",
                eventID: 10
            )
        )
        coordinator.restoreCompletedSnapshot(baseline)

        #expect(coordinator.rescanFolder(id: folder.id))
        let replacementFile = makeTestFileNode(
            id: folder.id + "/new.dat",
            name: "new.dat",
            size: 40
        )
        let replacementRoot = makeTestDirectoryNode(
            id: folder.id,
            name: folder.name,
            children: [replacementFile]
        )
        let replacementStore = FileTreeStore(
            root: replacementRoot,
            childrenByID: [replacementRoot.id: [replacementFile]]
        )
        service.yield(
            .finished(
                makeCoordinatorSnapshot(
                    target: ScanTarget(url: folder.url, kind: .folder),
                    root: replacementRoot,
                    store: replacementStore
                )),
            scanIndex: 0
        )
        service.finish(scanIndex: 0)

        try await waitUntil("volume folder rescan finished") {
            coordinator.folderRescanState == nil
        }

        let updated = try #require(coordinator.snapshot)
        #expect(updated.volumeCapacity == refreshedCapacity)
        #expect(updated.root.allocatedSize == refreshedCapacity.usedCapacity)
        #expect(updated.treeStore.node(id: replacementFile.id)?.allocatedSize == 40)
        #expect(updated.incrementalCheckpoint == baseline.incrementalCheckpoint)
    }

    @Test(arguments: [false, true])
    func testManualFolderRescanFailureAndCancellationKeepExistingSnapshot(cancel: Bool) async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service)
        let rootTarget = makeCoordinatorTarget("/scan/cancel-folder")
        let folderTarget = makeCoordinatorTarget("/scan/cancel-folder/Folder")
        let baseline = makeCoordinatorHomeSnapshot(
            target: rootTarget,
            downloadsTarget: folderTarget,
            rootName: "root",
            scanOptions: ScanOptions()
        )
        coordinator.restoreCompletedSnapshot(baseline)
        var starts: [String] = []
        var finishes: [(String, FolderRescanResult)] = []
        coordinator.onFolderRescanStarted = { starts.append($0) }
        coordinator.onFolderRescanFinished = { finishes.append(($0, $1)) }
        #expect(coordinator.rescanFolder(id: folderTarget.id))
        let task = try #require(coordinator.scanTask)
        if cancel {
            coordinator.stopScan()
        } else {
            service.finish(scanIndex: 0, throwing: CocoaError(.fileReadNoPermission))
        }
        await task.value
        #expect(starts == [folderTarget.id])
        #expect(finishes.map(\.0) == [folderTarget.id])
        #expect(finishes.map(\.1) == [cancel ? .cancelled : .failed])
        #expect((coordinator.scanErrorMessage == nil) == cancel)
        #expect(coordinator.snapshot?.treeStore.contentID == baseline.treeStore.contentID)
        #expect(!(coordinator.isScanOperationInProgress))
        #expect(coordinator.folderRescanState == nil)
        #expect(coordinator.scanCompletionNotice == nil)
    }

    @Test
    func testProgressMetricsDoNotPublishCoordinatorChanges() {
        let coordinator = ScanCoordinator()
        var coordinatorChangeCount = 0
        var progressChangeCount = 0

        let coordinatorCancellable = coordinator.objectWillChange.sink {
            coordinatorChangeCount += 1
        }
        let progressCancellable = coordinator.progress.$metrics
            .dropFirst()
            .sink { _ in
                progressChangeCount += 1
            }

        var metrics = ScanMetrics()
        metrics.currentPath = "/scan/progress-only"
        metrics.filesVisited = 42
        coordinator.scanMetrics = metrics

        #expect(progressChangeCount == 1)
        #expect(coordinatorChangeCount == 0)
        withExtendedLifetime((coordinatorCancellable, progressCancellable)) {}
    }

    @Test
    func testExpandingSummarizedNodeReplacesSubtreeAndMergesWarnings() async throws {
        let service = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: service, progressThrottleDuration: .milliseconds(40))
        let summarizedNode = makeCoordinatorSummarizedDirectoryNode(id: "/root/cache", name: "cache", size: 300)
        let sibling = makeTestFileNode(id: "/root/readme.txt", name: "readme.txt", size: 50)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [summarizedNode, sibling])
        let baseStore = FileTreeStore(root: root, childrenByID: [root.id: [summarizedNode, sibling]])
        let existingWarning = ScanWarning(path: "/root/cache", message: "original", category: .fileSystem)
        let baseSnapshot = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget("/root"),
            root: root,
            store: baseStore,
            warnings: [existingWarning]
        )
        coordinator.restoreCompletedSnapshot(baseSnapshot)

        let expandedFile = makeTestFileNode(id: "/root/cache/item.txt", name: "item.txt", size: 125)
        let expandedRoot = makeTestDirectoryNode(id: summarizedNode.id, name: "cache", children: [expandedFile])
        let expandedStore = FileTreeStore(root: expandedRoot, childrenByID: [expandedRoot.id: [expandedFile]])
        let expansionWarning = ScanWarning(path: expandedFile.id, message: "expanded", category: .permissionDenied)
        let expandedSnapshot = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget(summarizedNode.id),
            root: expandedRoot,
            store: expandedStore,
            warnings: [expansionWarning]
        )

        var expansionResult: ScanExpansionResult?
        coordinator.expandSummarizedNode(
            summarizedNode,
            options: ScanOptions(includeHiddenFiles: true, autoSummarizeDirectories: false)
        ) { result in
            expansionResult = result
        }

        #expect(service.requests.last?.target == ScanTarget(url: summarizedNode.url))
        #expect(service.requests.last?.options.autoSummarizeDirectories == false)
        #expect(coordinator.expandingNodeID == summarizedNode.id)

        service.yield(.finished(expandedSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("summarized expansion") {
            expansionResult != nil
        }

        guard case .expanded(let replacementRootID) = expansionResult else {
            Issue.record("Expected expansion to complete with replacement root ID.")
            return
        }

        let updatedSnapshot = try #require(coordinator.snapshot)
        let updatedNode = try #require(updatedSnapshot.treeStore.node(id: summarizedNode.id))
        #expect(replacementRootID == summarizedNode.id)
        #expect(!(updatedNode.isAutoSummarized))
        #expect(updatedSnapshot.treeStore.children(of: summarizedNode.id).map(\.id) == [expandedFile.id])
        #expect(updatedSnapshot.scanWarnings.map(\.path) == [expansionWarning.path])
        #expect(coordinator.fileTreeStore?.root.id == root.id)
        #expect(
            coordinator.completedScanSnapshot?.treeStore.children(of: summarizedNode.id).map(\.id) == [expandedFile.id])
        #expect(coordinator.expandingNodeID == nil)
    }

    @Test
    func testRemovingMultipleNodesUsesOneSnapshotTransformation() async {
        let transformService = RecordingSnapshotTransformService()
        let coordinator = ScanCoordinator(snapshotTransformService: transformService)
        let first = makeTestFileNode(id: "/root/first.dat", name: "first.dat", size: 10)
        let second = makeTestFileNode(id: "/root/second.dat", name: "second.dat", size: 20)
        let retained = makeTestFileNode(id: "/root/retained.dat", name: "retained.dat", size: 30)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [first, second, retained])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second, retained]])
        coordinator.restoreCompletedSnapshot(
            makeCoordinatorSnapshot(
                target: makeCoordinatorTarget(root.id),
                root: root,
                store: store
            ))

        let didRemove = await coordinator.removeNodesFromCurrentSnapshot([first, second])
        let batches = await transformService.recordedRemovingNodeIDBatches()

        #expect(didRemove)
        #expect(batches == [[first.id, second.id]])
        #expect(coordinator.snapshot?.treeStore.node(id: first.id) == nil)
        #expect(coordinator.snapshot?.treeStore.node(id: second.id) == nil)
        #expect(coordinator.snapshot?.treeStore.node(id: retained.id) != nil)
    }

    @Test
    func testConcurrentSameContextRemovalsRetryAndPreserveBothMutations() async throws {
        let first = makeTestFileNode(id: "/root/first.dat", name: "first.dat", size: 10)
        let second = makeTestFileNode(id: "/root/second.dat", name: "second.dat", size: 20)
        let retained = makeTestFileNode(id: "/root/retained.dat", name: "retained.dat", size: 30)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [first, second, retained])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second, retained]])
        let transformService = PausingSnapshotTransformService(pausedRemovalID: first.id)
        defer { Task { await transformService.resume() } }
        let coordinator = ScanCoordinator(snapshotTransformService: transformService)
        coordinator.restoreCompletedSnapshot(
            makeCoordinatorSnapshot(
                target: makeCoordinatorTarget(root.id),
                root: root,
                store: store
            ))

        let firstRemoval = Task { @MainActor in
            await coordinator.removeNodesFromCurrentSnapshot([first])
        }
        try await transformService.waitUntilPaused()
        let didRemoveSecond = await coordinator.removeNodesFromCurrentSnapshot([second])
        await transformService.resume()
        let didRemoveFirst = await firstRemoval.value
        let batches = await transformService.recordedRemovalBatches()

        #expect(didRemoveFirst)
        #expect(didRemoveSecond)
        #expect(batches == [[first.id], [second.id], [first.id]])
        #expect(coordinator.snapshot?.treeStore.node(id: first.id) == nil)
        #expect(coordinator.snapshot?.treeStore.node(id: second.id) == nil)
        #expect(coordinator.snapshot?.treeStore.node(id: retained.id) != nil)
    }

    @Test
    func testConfirmedTrashRemovalRetriesAfterRescanChangesIdentityEncoding() async throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let target = ScanTarget(url: fixture)
        let folder = ScanTarget(url: fixture.appending(path: "folder", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let file = folder.url.appending(path: "moved.dat")
        try Data([1]).write(to: file)
        let loader = ScanMetadataLoader()
        let inode = try loader.fileSystemIdentity(at: file)
        let resource = try #require(loader.metadata(for: file).fileIdentity)
        try #require(inode.isFileSystemIdentity != resource.isFileSystemIdentity)
        let originalFile = makeTestFileNode(id: file.path, name: "moved.dat", fileIdentity: inode)
        let alternateFile = makeTestFileNode(id: file.path, name: "moved.dat", fileIdentity: resource)
        try #require(SystemIntegration.verifyTrashIdentity(originalFile) == .matches)
        try #require(SystemIntegration.verifyTrashIdentity(alternateFile) == .matches)
        let folderRoot = makeTestDirectoryNode(id: folder.id, name: folder.displayName, children: [originalFile])
        let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [folderRoot])
        let tree = FileTreeStore(root: root, childrenByID: [root.id: [folderRoot], folder.id: [originalFile]])
        let baseline = makeCoordinatorSnapshot(target: target, root: root, store: tree, scanOptions: ScanOptions())
        let alternateRoot = makeTestDirectoryNode(id: folder.id, name: folder.displayName, children: [alternateFile])
        let alternateScan = makeCoordinatorSnapshot(
            target: folder, root: alternateRoot,
            store: FileTreeStore(root: alternateRoot, childrenByID: [folder.id: [alternateFile]])
        )

        let service = ControlledScanService()
        let transformer = PausingSnapshotTransformService(pausedRemovalID: originalFile.id)
        defer { Task { await transformer.resume() } }
        let coordinator = ScanCoordinator(scanService: service, snapshotTransformService: transformer)
        coordinator.restoreCompletedSnapshot(baseline)
        try #require(coordinator.rescanFolder(id: folder.id))

        try FileManager.default.moveItem(at: file, to: fixture.appending(path: "moved-fixture"))
        let removal = Task { @MainActor in
            await coordinator.removeNodesFromCurrentSnapshot([originalFile]) { moved, current in
                moved.fileIdentity == current.fileIdentity
                    || SystemIntegration.verifyTrashIdentity(current) == .missingCurrentItem
            }
        }
        try await transformer.waitUntilPaused()

        service.yield(.finished(alternateScan), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("subtree rescan publishes stale alternate file") {
            coordinator.snapshot?.treeStore.node(id: file.path)?.fileIdentity == resource
        }

        await transformer.resume()
        let didRemove = await removal.value
        #expect(didRemove)
        try #require(!FileManager.default.fileExists(atPath: file.path))
        #expect(coordinator.snapshot?.treeStore.node(id: file.path) == nil)
    }

    @Test
    func testPausedRemovalCannotOverwriteSameIDExternalSnapshotReplacement() async throws {
        let removed = makeTestFileNode(id: "/root/removed.dat", name: "removed.dat", size: 10)
        let retained = makeTestFileNode(id: "/root/retained.dat", name: "retained.dat", size: 20)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [removed, retained])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [removed, retained]])
        let originalSnapshot = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget(root.id),
            root: root,
            store: store
        )
        let transformService = PausingSnapshotTransformService(pausedRemovalID: removed.id)
        defer { Task { await transformService.resume() } }
        let coordinator = ScanCoordinator(snapshotTransformService: transformService)
        coordinator.restoreCompletedSnapshot(originalSnapshot)

        let removal = Task { @MainActor in
            await coordinator.removeNodesFromCurrentSnapshot([removed])
        }
        try await transformService.waitUntilPaused()

        let externallyAdded = makeTestFileNode(id: "/root/external.dat", name: "external.dat", size: 30)
        let replacementRoot = makeTestDirectoryNode(
            id: root.id,
            name: root.name,
            children: [removed, retained, externallyAdded]
        )
        let replacementStore = FileTreeStore(
            root: replacementRoot,
            childrenByID: [
                replacementRoot.id: [removed, retained, externallyAdded]
            ])
        coordinator.restoreCompletedSnapshot(
            copyCoordinatorSnapshot(
                originalSnapshot,
                treeStore: replacementStore
            ))

        await transformService.resume()
        let didRemove = await removal.value

        #expect(!(didRemove))
        #expect(coordinator.snapshot?.id == originalSnapshot.id)
        #expect(coordinator.snapshot?.treeStore.contentID == replacementStore.contentID)
        #expect(coordinator.snapshot?.treeStore.node(id: removed.id) != nil)
        #expect(coordinator.snapshot?.treeStore.node(id: externallyAdded.id) != nil)
    }

    @Test
    func testExpansionRetriesAfterUnrelatedRemovalInSameContext() async throws {
        let scanService = ControlledScanService()
        let summarized = makeCoordinatorSummarizedDirectoryNode(id: "/root/cache", name: "cache", size: 300)
        let removed = makeTestFileNode(id: "/root/removed.dat", name: "removed.dat", size: 20)
        let retained = makeTestFileNode(id: "/root/retained.dat", name: "retained.dat", size: 10)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [summarized, removed, retained])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [summarized, removed, retained]])
        let transformService = PausingSnapshotTransformService(pausedReplacementID: summarized.id)
        defer { Task { await transformService.resume() } }
        let coordinator = ScanCoordinator(
            scanService: scanService,
            snapshotTransformService: transformService
        )
        coordinator.restoreCompletedSnapshot(
            makeCoordinatorSnapshot(
                target: makeCoordinatorTarget(root.id),
                root: root,
                store: store
            ))

        let expandedFile = makeTestFileNode(id: summarized.id + "/expanded.dat", name: "expanded.dat", size: 125)
        let expandedRoot = makeTestDirectoryNode(id: summarized.id, name: summarized.name, children: [expandedFile])
        let expandedStore = FileTreeStore(root: expandedRoot, childrenByID: [expandedRoot.id: [expandedFile]])
        let expandedSnapshot = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget(summarized.id),
            root: expandedRoot,
            store: expandedStore
        )
        var expansionResult: ScanExpansionResult?
        coordinator.expandSummarizedNode(summarized, options: ScanOptions()) { result in
            expansionResult = result
        }
        scanService.yield(.finished(expandedSnapshot), scanIndex: 0)
        scanService.finish(scanIndex: 0)
        try await transformService.waitUntilPaused()

        let didRemove = await coordinator.removeNodesFromCurrentSnapshot([removed])
        await transformService.resume()
        try await waitUntil("expansion retry") {
            expansionResult != nil
        }
        let replacementIDs = await transformService.recordedReplacementIDs()

        #expect(didRemove)
        guard case .expanded(let replacementRootID) = expansionResult else {
            Issue.record("Expected expansion to survive the unrelated removal.")
            return
        }
        #expect(replacementRootID == summarized.id)
        #expect(replacementIDs == [summarized.id, summarized.id])
        #expect(coordinator.snapshot?.treeStore.node(id: removed.id) == nil)
        #expect(coordinator.snapshot?.treeStore.node(id: retained.id) != nil)
        #expect(coordinator.snapshot?.treeStore.children(of: summarized.id).map(\.id) == [expandedFile.id])
    }

    @Test
    func testReplacingCurrentSnapshotCancelsActiveExpansion() {
        let scanService = ControlledScanService()
        let coordinator = ScanCoordinator(scanService: scanService)
        let summarized = makeCoordinatorSummarizedDirectoryNode(id: "/root/cache", name: "cache", size: 300)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [summarized])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [summarized]])
        let snapshot = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget(root.id),
            root: root,
            store: store
        )
        coordinator.restoreCompletedSnapshot(snapshot)
        var expansionResult: ScanExpansionResult?
        coordinator.expandSummarizedNode(summarized, options: ScanOptions()) { result in
            expansionResult = result
        }

        coordinator.restoreCompletedSnapshot(snapshot)

        guard case .cancelled = expansionResult else {
            Issue.record("Expected external snapshot replacement to cancel expansion.")
            return
        }
        #expect(coordinator.expandingNodeID == nil)
    }

    @Test
    func testAppModelScanLifecycleUsesInjectedCoordinatorState() async throws {
        let service = ControlledScanService()
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service))
        let target = makeCoordinatorTarget("/app/scan")
        let snapshot = makeCoordinatorSnapshot(target: target)

        model.startScan(target)

        try await waitUntil("AppModel start scan") {
            model.scanState.phase == .scanning && service.requests.count == 1
        }

        #expect(service.requests.first?.target == target)
        #expect(model.scanState.selectedTarget == target)
        #expect(model.scanState.snapshot == nil)

        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("AppModel finish scan") {
            model.scanState.phase == .displaying
        }

        #expect(model.scanState.snapshot?.target == target)
        #expect(model.scanState.fileTreeStore?.root.id == snapshot.root.id)
        #expect(model.navigation.focusedNodeID == snapshot.root.id)
        #expect(model.recentTargets == [target])
    }

    @Test
    func testAppModelScanCompletionPublishesNavigationOnce() async throws {
        let service = ControlledScanService()
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service))
        let target = makeCoordinatorTarget("/app/scan/publish")
        let snapshot = makeCoordinatorSnapshot(target: target)

        model.startScan(target)
        try await waitUntil("AppModel scan request") {
            service.requests.count == 1
        }

        var publishedStates: [WorkspaceNavigationState] = []
        var cancellables = Set<AnyCancellable>()
        model.navigation.$state
            .dropFirst()
            .sink { state in
                guard state.snapshotID == snapshot.id else { return }
                publishedStates.append(state)
            }
            .store(in: &cancellables)

        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("AppModel scan completion") {
            model.scanState.phase == .displaying
        }

        #expect(publishedStates.count == 1)
        #expect(publishedStates.first?.focusedNodeID == snapshot.root.id)
    }

    @Test(arguments: [false, true])
    func testAppModelRestoresDiscardPileWhenReturningToSidebarTarget(rescansOnReturn: Bool) async throws {
        let service = ControlledScanService()
        let firstTarget = makeCoordinatorTarget("/app/sidebar/first")
        let secondTarget = makeCoordinatorTarget("/app/sidebar/second")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [firstTarget, secondTarget])
            ),
            completedScanCacheMaxTotalNodeCount: rescansOnReturn ? 1 : 100
        )
        let kept = makeTestFileNode(
            id: firstTarget.id + "/kept.txt", name: "kept.txt", fileIdentity: FileIdentity(device: 1, inode: 1)
        )
        let replaced = makeTestFileNode(
            id: firstTarget.id + "/replaced.txt", name: "replaced.txt", fileIdentity: FileIdentity(device: 1, inode: 2)
        )
        let replacement = makeTestFileNode(
            id: replaced.id, name: replaced.name, fileIdentity: FileIdentity(device: 1, inode: 3)
        )
        func firstSnapshot(with files: [FileNodeRecord]) -> ScanSnapshot {
            let root = makeTestDirectoryNode(id: firstTarget.id, name: firstTarget.displayName, children: files)
            let store = FileTreeStore(root: root, childrenByID: [root.id: files])
            return makeCoordinatorSnapshot(target: firstTarget, root: root, store: store)
        }

        model.selectSidebarTargetAfterViewUpdate(id: firstTarget.id)
        try await waitUntil("first sidebar scan request") { service.requests.count == 1 }
        service.yield(.finished(firstSnapshot(with: [kept, replaced])), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("first sidebar scan finished") { model.scanState.snapshot?.target == firstTarget }
        try #require(model.addNodesToDiscardPile([kept, replaced]))

        model.selectSidebarTargetAfterViewUpdate(id: secondTarget.id)
        try await waitUntil("second sidebar scan request") { service.requests.count == 2 }
        service.yield(.finished(makeCoordinatorSnapshot(target: secondTarget)), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("second sidebar scan finished") { model.scanState.snapshot?.target == secondTarget }
        #expect(model.discardPileSnapshot.nodes == [kept, replaced])
        #expect(model.discardPileRootNodeIDs.isEmpty)

        model.selectSidebarTargetAfterViewUpdate(id: firstTarget.id)
        if rescansOnReturn {
            try await waitUntil("first sidebar target rescanned") { service.requests.count == 3 }
            service.yield(.finished(firstSnapshot(with: [kept, replacement])), scanIndex: 2)
            service.finish(scanIndex: 2)
        }
        try await waitUntil("first sidebar target restored") { model.scanState.snapshot?.target == firstTarget }

        let expectedIDs = rescansOnReturn ? [kept.id] : [kept.id, replaced.id]
        #expect(model.discardPileSnapshot.nodes == [kept, replaced])
        #expect(model.discardPileRootNodeIDs == Set(expectedIDs))
    }

    @Test(arguments: [false, true])
    func testMovedSummarizedAncestorClearsDisplayedDescendant(recreated: Bool) async throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let parent = ScanTarget(url: fixture.appending(path: "parent", directoryHint: .isDirectory))
        let cacheURL = parent.url.appending(path: "intermediate/cache", directoryHint: .isDirectory)
        let child = ScanTarget(url: cacheURL.appending(path: "child", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: child.url, withIntermediateDirectories: true)
        let fileURL = child.url.appending(path: "file")
        try Data([1]).write(to: fileURL)
        let loader = ScanMetadataLoader()
        let summarized = FileNodeRecord(
            id: cacheURL.path, url: cacheURL, name: "cache", isDirectory: true,
            isSymbolicLink: false, allocatedSize: 20, logicalSize: 20, descendantFileCount: 1, lastModified: nil,
            fileIdentity: try loader.fileSystemIdentity(at: cacheURL),
            isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: false, isAutoSummarized: true
        )
        let intermediate = makeTestDirectoryNode(
            id: cacheURL.deletingLastPathComponent().path, name: "intermediate", children: [summarized]
        )
        let parentRoot = makeTestDirectoryNode(id: parent.id, name: parent.displayName, children: [intermediate])
        let parentStore = FileTreeStore(root: parentRoot, childrenByID: [parent.id: [intermediate], intermediate.id: [summarized]])
        let parentSnapshot = makeCoordinatorSnapshot(target: parent, root: parentRoot, store: parentStore)
        let file = makeTestFileNode(id: fileURL.path, name: "file", fileIdentity: try loader.fileSystemIdentity(at: fileURL))
        let childRoot = makeTestDirectoryNode(
            id: child.id, name: child.displayName, children: [file], fileIdentity: try loader.fileSystemIdentity(at: child.url)
        )
        let childStore = FileTreeStore(root: childRoot, childrenByID: [child.id: [file]])
        let childSnapshot = makeCoordinatorSnapshot(target: child, root: childRoot, store: childStore)
        let service = ControlledScanService()

        let move = PausedFixtureTrashMove(destination: fixture.appending(path: "moved-directory"))
        var actions = makeCoordinatorSidebarActions(targets: [parent, child])
        actions.fileExists = { FileManager.default.fileExists(atPath: $0.path) }
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.moveToTrash = { node in
            let result = try await move.perform(node)
            if result.verification == .matches, recreated {
                try FileManager.default.createDirectory(at: child.url, withIntermediateDirectories: true)
            }
            return result
        }
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service, systemActions: actions))
        defer {
            move.cancel()
            model.cleanup()
        }
        model.selectSidebarTargetAfterViewUpdate(id: parent.id)
        try await waitUntil("parent scan starts") { service.requests.count == 1 }
        service.yield(.finished(parentSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("parent scan publishes") { model.scanState.snapshot?.id == parentSnapshot.id }
        try #require(model.requestMoveNodesToTrash([summarized]))
        model.confirmPendingCleanup(.moveToTrash)
        try await move.waitUntilStarted()

        model.selectSidebarTargetAfterViewUpdate(id: child.id)
        try await waitUntil("child scan starts") { service.requests.count == 2 }
        service.yield(.finished(childSnapshot), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("child scan publishes") { model.scanState.snapshot?.id == childSnapshot.id }

        move.finish()
        try await waitUntil("move finishes") { model.usageStats.bytesMovedToTrash > 0 }
        try #require(FileManager.default.fileExists(atPath: child.id) == recreated)
        if recreated {
            let replacementIdentity = try loader.fileSystemIdentity(at: child.url)
            try #require(replacementIdentity != childRoot.fileIdentity)
        }
        #expect(model.scanState.snapshot == nil)
    }

    @Test
    func testContainedNavigationCanUseUpdatedTreeAfterTrash() async throws {
        let service = ControlledScanService()
        let parent = makeCoordinatorTarget("/review-again/cache/parent")
        let child = makeCoordinatorTarget(parent.id + "/child")
        let initial = makeCoordinatorHomeSnapshot(target: parent, downloadsTarget: child, rootName: "parent")
        let removed = try #require(initial.treeStore.node(id: parent.id + "/notes.txt"))
        var actions = makeCoordinatorSidebarActions(targets: [parent, child])
        actions.fileExists = { _ in true }
        actions.moveToTrash = { _ in TrashMoveOutcome(.matches) }
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service, systemActions: actions))
        defer { model.cleanup() }

        model.selectSidebarTargetAfterViewUpdate(id: parent.id)
        try await waitUntil("parent scan starts") { service.requests.count == 1 }
        service.yield(.finished(initial), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("parent scan publishes") { model.scanState.snapshot?.id == initial.id }

        try #require(model.requestMoveNodesToTrash([removed]))
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("tree no longer contains moved node") {
            model.scanState.snapshot?.id == initial.id && model.scanState.fileTreeStore?.node(id: removed.id) == nil
        }

        model.selectSidebarTargetAfterViewUpdate(id: child.id)
        try await waitUntil("child display or fresh scan") {
            model.scanState.snapshot?.target == child || service.requests.count > 1
        }
        #expect(service.requests.count == 1)
        #expect(model.scanState.snapshot?.target == child)
    }

    @Test(arguments: [false, true])
    func testTrashCompletingBeforeOverlappingFullScanPublishes(deferRestart: Bool) async throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let parent = ScanTarget(url: fixture.appending(path: "parent", directoryHint: .isDirectory))
        let child = ScanTarget(url: parent.url.appending(path: "child", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: child.url, withIntermediateDirectories: true)
        let fileURL = child.url.appending(path: "marked.txt")
        try Data([1]).write(to: fileURL)
        let identity = try ScanMetadataLoader().fileSystemIdentity(at: fileURL)
        let marked = makeTestFileNode(id: fileURL.path, name: "marked.txt", fileIdentity: identity)
        let childRoot = makeTestDirectoryNode(id: child.id, name: child.displayName, children: [marked])
        let childStore = FileTreeStore(root: childRoot, childrenByID: [child.id: [marked]])
        let childSnapshot = makeCoordinatorSnapshot(target: child, root: childRoot, store: childStore)
        let parentRoot = makeTestDirectoryNode(id: parent.id, name: parent.displayName, children: [childRoot])
        let parentStore = FileTreeStore(root: parentRoot, childrenByID: [parent.id: [childRoot], child.id: [marked]])
        let parentSnapshot = makeCoordinatorSnapshot(target: parent, root: parentRoot, store: parentStore)
        let service = ControlledScanService()

        let move = PausedFixtureTrashMove(destination: fixture.appending(path: "moved-file"))
        var actions = makeCoordinatorSidebarActions(targets: [parent, child])
        actions.fileExists = { FileManager.default.fileExists(atPath: $0.path) }
        actions.moveToTrash = move.perform
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service, systemActions: actions))
        defer {
            move.cancel()
            model.cleanup()
        }
        model.selectSidebarTargetAfterViewUpdate(id: child.id)
        try await waitUntil("child scan starts") { service.requests.count == 1 }
        service.yield(.finished(childSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("child scan publishes") { model.scanState.snapshot?.id == childSnapshot.id }
        try #require(model.addNodesToDiscardPile([marked]))
        await model.requestDiscardPileCleanup(.moveToTrash)
        model.confirmPendingCleanup(.moveToTrash)
        try await move.waitUntilStarted()

        model.snapshotAutosaveFolder = fixture
        model.selectSidebarTargetAfterViewUpdate(id: parent.id)
        try await waitUntil("parent scan reads file before move finishes") { service.requests.count == 2 }
        try #require(model.scanState.snapshot == nil)
        if deferRestart { model.suspendBackgroundActivity() }
        move.finish()
        try await waitUntil("move finishes before scan publishes") { model.usageStats.bytesMovedToTrash > 0 }
        try #require(!FileManager.default.fileExists(atPath: fileURL.path))
        if deferRestart { model.resumeMainWindowActivity() }

        service.yield(.finished(parentSnapshot), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("parent scan publishes or restarts") {
            model.scanState.snapshot?.target == parent || service.requests.count > 2
        }
        if service.requests.count == 3 {
            let refreshed = try #require(parentSnapshot.removingNode(id: marked.id))
            service.yield(.finished(refreshed), scanIndex: 2)
            service.finish(scanIndex: 2)
        }
        try await waitUntil("parent scan is displayed") {
            model.scanState.snapshot?.target == parent
        }
        #expect(model.scanState.snapshot?.treeStore.node(id: marked.id) == nil)
        try await waitUntil("corrected parent scan autosaved") { model.exportConfirmation != nil }
        let url = try #require(model.exportConfirmation?.archiveURL)
        let saved = try await ScanArchiveService().importSnapshot(from: url).snapshot
        #expect(saved.target == parent)
        #expect(saved.treeStore.node(id: marked.id) == nil)
    }

    @Test
    func testTrashRestartsWholeRescanWithoutRepublishingMovedFile() async throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let target = ScanTarget(url: fixture)
        let child = ScanTarget(url: fixture.appending(path: "Changed", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: child.url, withIntermediateDirectories: true)
        let fileURL = fixture.appending(path: "marked.txt")
        try Data([1]).write(to: fileURL)
        let identity = try ScanMetadataLoader().fileSystemIdentity(at: fileURL)
        let moved = makeTestFileNode(id: fileURL.path, name: "marked.txt", fileIdentity: identity)
        let keptURL = fixture.appending(path: "kept.txt")
        try Data([2]).write(to: keptURL)
        let kept = makeTestFileNode(
            id: keptURL.path, name: "kept.txt", fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: keptURL)
        )
        let cloneIdentity = CloneIdentity(device: 1, cloneID: 42)
        let clone = makeTestFileNode(
            id: child.id + "/shared.dat", name: "shared.dat", size: 20,
            cloneIdentity: cloneIdentity, mayShareDataBlocks: true
        )
        let siblingClone = makeTestFileNode(
            id: target.id + "/shared.dat", name: "shared.dat", size: 0, unduplicatedAllocatedSize: 20,
            cloneIdentity: cloneIdentity, mayShareDataBlocks: true
        )
        let childRoot = makeTestDirectoryNode(id: child.id, name: child.displayName, children: [clone])
        let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [childRoot, siblingClone, moved, kept])
        let tree = FileTreeStore(root: root, childrenByID: [root.id: [childRoot, siblingClone, moved, kept], childRoot.id: [clone]])
        let options = ScanOptions()
        let baseline = makeCoordinatorSnapshot(target: target, root: root, store: tree, scanOptions: options)
        let staleFullScan = makeCoordinatorSnapshot(target: target, root: root, store: tree, scanOptions: options)
        let service = ControlledScanService()
        let move = PausedFixtureTrashMove(destination: fixture.appending(path: "moved-file"))
        var actions = makeCoordinatorSidebarActions(targets: [target])
        actions.fileExists = { FileManager.default.fileExists(atPath: $0.path) }
        actions.moveToTrash = move.perform
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service, systemActions: actions))
        defer {
            move.cancel()
            model.cleanup()
        }
        model.selectSidebarTargetAfterViewUpdate(id: target.id)
        try await waitUntil("initial scan starts") { service.requests.count == 1 }
        service.yield(.finished(baseline), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("initial scan publishes") { model.scanState.snapshot?.id == baseline.id }
        try #require(model.addNodesToDiscardPile([kept]))
        model.snapshotAutosaveFolder = fixture
        try #require(model.requestMoveNodesToTrash([moved]))
        model.confirmPendingCleanup(.moveToTrash)
        try await move.waitUntilStarted()
        try #require(model.scanState.rescanFolder(id: child.id))
        let changed = makeTestFileNode(
            id: clone.id, name: clone.name, size: 40, fileIdentity: FileIdentity(device: 1, inode: 7), linkCount: 2
        )
        let changedRoot = makeTestDirectoryNode(id: child.id, name: child.displayName, children: [changed])
        let replacement = makeCoordinatorSnapshot(
            target: child, root: changedRoot, store: FileTreeStore(root: changedRoot, childrenByID: [child.id: [changed]])
        )
        service.yield(.finished(replacement), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("manual rescan continues with the whole target") {
            service.requests.count == 3 && service.rescanRequests.count == 1
        }
        try #require(model.scanState.snapshot?.id == baseline.id)

        move.finish()
        try await waitUntil("move finishes") { model.usageStats.bytesMovedToTrash > 0 }
        try #require(!FileManager.default.fileExists(atPath: moved.id))
        service.yield(.finished(staleFullScan), scanIndex: 2)
        service.finish(scanIndex: 2)
        try await waitUntil("full scan finishes or restarts") {
            !model.scanState.isScanOperationInProgress || service.requests.count > 3
        }
        if service.requests.count == 4 {
            let refreshed = try #require(staleFullScan.removingNode(id: moved.id))
            service.yield(.finished(refreshed), scanIndex: 3)
            service.finish(scanIndex: 3)
        }
        try await waitUntil("updated scan publishes") { model.scanState.phase == .displaying }
        #expect(model.scanState.snapshot?.treeStore.node(id: moved.id) == nil)
        #expect(model.discardPileSnapshot.nodes.map(\.id) == [kept.id])

        // The next explicit scan should produce the first archive, even though
        // the earlier folder rescan needed a whole-target restart.
        let nextScan = service.requests.count
        model.startScan(child)
        try await waitUntil("next scan starts") { service.requests.count > nextScan }
        service.yield(.finished(makeCoordinatorSnapshot(target: child)), scanIndex: nextScan)
        service.finish(scanIndex: nextScan)
        try await waitUntil("snapshot saved") { model.exportConfirmation != nil }
        let archives = try FileManager.default.contentsOfDirectory(at: fixture, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == ScanArchiveService.fileExtension }
        #expect(archives.count == 1)
        let url = try #require(archives.first)
        let saved = try await ScanArchiveService().importSnapshot(from: url).snapshot
        #expect(saved.target == child)
    }

    @Test
    func testCompletedTrashUpdatesOverlappingSidebarView() async throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let parent = ScanTarget(url: fixture.appending(path: "parent", directoryHint: .isDirectory))
        let scope = ScanTarget(url: parent.url.appending(path: "scope", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: scope.url, withIntermediateDirectories: true)
        let fileURL = scope.url.appending(path: "marked.txt")
        try Data([1]).write(to: fileURL)
        let identity = try ScanMetadataLoader().fileSystemIdentity(at: fileURL)
        let marked = makeTestFileNode(id: fileURL.path, name: "marked.txt", fileIdentity: identity)
        let scopedRoot = makeTestDirectoryNode(id: scope.id, name: scope.displayName, children: [marked])
        let root = makeTestDirectoryNode(id: parent.id, name: parent.displayName, children: [scopedRoot])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [scopedRoot], scopedRoot.id: [marked]])
        let initial = makeCoordinatorSnapshot(target: parent, root: root, store: store)
        let service = ControlledScanService()

        let move = PausedFixtureTrashMove(destination: fixture.appending(path: "moved-file"))
        var actions = makeCoordinatorSidebarActions(targets: [parent, scope])
        actions.fileExists = { FileManager.default.fileExists(atPath: $0.path) }
        actions.moveToTrash = move.perform
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service, systemActions: actions))
        defer {
            move.cancel()
            model.cleanup()
        }

        model.selectSidebarTargetAfterViewUpdate(id: parent.id)
        try await waitUntil("parent scan request") { service.requests.count == 1 }
        service.yield(.finished(initial), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("parent finishes") { model.scanState.snapshot?.id == initial.id }

        model.selectSidebarTargetAfterViewUpdate(id: scope.id)
        try await waitUntil("scope displays") { model.scanState.snapshot?.target == scope }
        try #require(model.addNodesToDiscardPile([marked]))

        model.selectSidebarTargetAfterViewUpdate(id: parent.id)
        try await waitUntil("parent displays") { model.scanState.snapshot?.id == initial.id }
        try #require(model.addNodesToDiscardPile([marked]))
        await model.requestDiscardPileCleanup(.moveToTrash)
        model.confirmPendingCleanup(.moveToTrash)
        try await move.waitUntilStarted()

        model.selectSidebarTargetAfterViewUpdate(id: scope.id)
        try await waitUntil("scope displays again") { model.scanState.snapshot?.target == scope }
        try #require(model.discardPileSnapshot.nodes.map(\.id) == [marked.id])
        try #require(model.discardPileRootNodeIDs.contains(marked.id))

        move.finish()
        try await waitUntil("confirmed move finishes") { model.usageStats.bytesMovedToTrash > 0 }
        try #require(!FileManager.default.fileExists(atPath: fileURL.path))
        try #require(model.discardPileSnapshot.nodes.isEmpty)

        if model.scanState.fileTreeStore?.node(id: marked.id) != nil {
            #expect(model.movingToTrashRootNodeIDs.contains(marked.id))
        }
        try await waitUntil("moved file is removed from the overlapping scan") {
            model.scanState.fileTreeStore?.node(id: marked.id) == nil
        }
    }

    @Test
    func testRestoredMarkRejectsReplacementAfterFolderRefresh() async throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let target = ScanTarget(url: fixture.appending(path: "first", directoryHint: .isDirectory))
        let other = ScanTarget(url: fixture.appending(path: "second", directoryHint: .isDirectory))
        let folder = ScanTarget(url: target.url.appending(path: "Folder", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let fileURL = folder.url.appending(path: "marked.txt")
        try Data([1]).write(to: fileURL)
        let oldIdentity = try ScanMetadataLoader().fileSystemIdentity(at: fileURL)

        let service = ControlledScanService()
        var actions = makeCoordinatorSidebarActions(targets: [target, other])
        actions.fileExists = { FileManager.default.fileExists(atPath: $0.path) }
        actions.verifyTrashIdentity = SystemIntegration.verifyTrashIdentity
        var preferences = AppPreferences.defaults
        preferences.didCompleteOnboarding = true
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(
            preferences: TestAppPreferencesStore(preferences: preferences), scanService: service, systemActions: actions
        ))
        defer { model.cleanup() }
        let marked = makeTestFileNode(id: fileURL.path, name: "marked.txt", fileIdentity: oldIdentity)
        let initialFolder = makeTestDirectoryNode(id: folder.id, name: folder.displayName, children: [marked])
        let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [initialFolder])
        let initial = makeCoordinatorSnapshot(
            target: target, root: root,
            store: FileTreeStore(root: root, childrenByID: [root.id: [initialFolder], initialFolder.id: [marked]]),
            scanOptions: ScanOptions()
        )
        model.selectSidebarTargetAfterViewUpdate(id: target.id)
        try await waitUntil("initial scan request") { service.requests.count == 1 }
        service.yield(.finished(initial), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("initial scan finishes") { model.scanState.snapshot?.id == initial.id }
        try #require(model.addNodesToDiscardPile([marked]))

        model.selectSidebarTargetAfterViewUpdate(id: other.id)
        try await waitUntil("other scan request") { service.requests.count == 2 }
        service.yield(.finished(makeCoordinatorSnapshot(target: other)), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("other scan finishes") { model.scanState.snapshot?.target == other }

        try FileManager.default.moveItem(at: fileURL, to: fixture.appending(path: "old-file"))
        try Data([2]).write(to: fileURL)
        let newIdentity = try ScanMetadataLoader().fileSystemIdentity(at: fileURL)
        try #require(oldIdentity != newIdentity)

        model.selectSidebarTargetAfterViewUpdate(id: target.id)
        try await waitUntil("initial snapshot restores from cache") { model.scanState.snapshot?.id == initial.id }
        try #require(model.discardPileSnapshot.nodes.map(\.fileIdentity) == [oldIdentity])
        try #require(model.scanState.refreshFolderInBackground(id: folder.id))
        let replacement = makeTestFileNode(id: fileURL.path, name: marked.name, fileIdentity: newIdentity)
        let replacementFolder = makeTestDirectoryNode(id: folder.id, name: folder.displayName, children: [replacement])
        let replacementScan = makeCoordinatorSnapshot(
            target: folder, root: replacementFolder,
            store: FileTreeStore(root: replacementFolder, childrenByID: [replacementFolder.id: [replacement]])
        )
        service.yield(.finished(replacementScan), scanIndex: 2)
        service.finish(scanIndex: 2)
        try await waitUntil("replacement folder refresh publishes") {
            model.scanState.snapshot?.treeStore.node(id: marked.id)?.fileIdentity == newIdentity
        }
        try #require(model.scanState.snapshot?.id == initial.id)
        #expect(model.discardPileSnapshot.nodes == [marked])
        #expect(model.discardPileRootNodeIDs.isEmpty)
        await model.requestDiscardPileCleanup(.moveToTrash)
        #expect(model.pendingTrashSelection?.nodes.isEmpty == true)
        #expect(model.pendingTrashSelection?.discardPileBatch?.unavailable.map(\.node) == [marked])
    }

    @Test
    func testTemporarilySummarizedFileRestoresWhenVisibleAgain() async throws {
        let service = ControlledScanService()
        let target = makeCoordinatorTarget("/review/summary/first")
        let other = makeCoordinatorTarget("/review/summary/second")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service, systemActions: makeCoordinatorSidebarActions(targets: [target, other])
            ),
            completedScanCacheMaxTotalNodeCount: 1
        )
        defer { model.cleanup() }
        let summarized = makeCoordinatorSummarizedDirectoryNode(id: target.id + "/parent/cache", name: "cache", size: 300)
        let parent = makeTestDirectoryNode(id: target.id + "/parent", name: "parent", children: [summarized])
        let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [parent])
        let collapsed = FileTreeStore(root: root, childrenByID: [root.id: [parent], parent.id: [summarized]])
        let marked = makeTestFileNode(
            id: summarized.id + "/marked.txt", name: "marked.txt", size: 300,
            fileIdentity: FileIdentity(device: 1, inode: 10)
        )
        let expanded = makeTestDirectoryNode(id: summarized.id, name: summarized.name, children: [marked])
        let subtree = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget(summarized.id), root: expanded,
            store: FileTreeStore(root: expanded, childrenByID: [expanded.id: [marked]])
        )

        model.selectSidebarTargetAfterViewUpdate(id: target.id)
        try await waitUntil("initial summary scan request") { service.requests.count == 1 }
        service.yield(.finished(makeCoordinatorSnapshot(target: target, root: root, store: collapsed)), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("initial summary scan finishes") { model.scanState.snapshot?.target == target }
        model.expandSummarizedNode(summarized) {}
        try await waitUntil("initial expansion request") { service.requests.count == 2 }
        service.yield(.finished(subtree), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("marked file visible after initial expansion") {
            model.scanState.fileTreeStore?.node(id: marked.id) != nil
        }
        try #require(model.addNodesToDiscardPile([marked]))

        model.selectSidebarTargetAfterViewUpdate(id: other.id)
        try await waitUntil("other scan request") { service.requests.count == 3 }
        service.yield(.finished(makeCoordinatorSnapshot(target: other)), scanIndex: 2)
        service.finish(scanIndex: 2)
        try await waitUntil("other scan finishes") { model.scanState.snapshot?.target == other }

        model.selectSidebarTargetAfterViewUpdate(id: target.id)
        try await waitUntil("first target scans again after cache eviction") { service.requests.count == 4 }
        service.yield(.finished(makeCoordinatorSnapshot(target: target, root: root, store: collapsed)), scanIndex: 3)
        service.finish(scanIndex: 3)
        try await waitUntil("fresh summary scan finishes") { model.scanState.snapshot?.target == target }
        try #require(model.scanState.fileTreeStore?.node(id: summarized.id)?.isAutoSummarized == true)
        try #require(model.scanState.fileTreeStore?.node(id: marked.id) == nil)
        #expect(model.discardPileSnapshot.nodes == [marked])
        #expect(!model.discardPileRootNodeIDs.contains(marked.id))

        model.expandSummarizedNode(summarized) {}
        try await waitUntil("second expansion request") { service.requests.count == 5 }
        service.yield(.finished(subtree), scanIndex: 4)
        service.finish(scanIndex: 4)
        try await waitUntil("same file appears after second expansion") {
            model.scanState.fileTreeStore?.node(id: marked.id)?.fileIdentity == marked.fileIdentity
        }
        #expect(model.discardPileSnapshot.nodes.map(\.id) == [marked.id])
    }

    @Test
    func testAppModelKeepsSmallCachedSidebarTargetsBeyondTwoScans() async throws {
        let service = ControlledScanService()
        let firstTarget = makeCoordinatorTarget("/app/sidebar/small-first")
        let secondTarget = makeCoordinatorTarget("/app/sidebar/small-second")
        let thirdTarget = makeCoordinatorTarget("/app/sidebar/small-third")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [firstTarget, secondTarget, thirdTarget])
            )
        )
        let targets = [firstTarget, secondTarget, thirdTarget]
        let snapshots = targets.map { makeCoordinatorSnapshot(target: $0) }

        for (index, target) in targets.enumerated() {
            model.selectSidebarTargetAfterViewUpdate(id: target.id)
            try await waitUntil("small sidebar scan request \(index)") {
                service.requests.count == index + 1
            }
            service.yield(.finished(snapshots[index]), scanIndex: index)
            service.finish(scanIndex: index)
            try await waitUntil("small sidebar scan finished \(index)") {
                model.scanState.snapshot?.target == target
            }
        }

        model.selectSidebarTargetAfterViewUpdate(id: firstTarget.id)
        try await waitUntil("first small scan restored or rescanned") {
            model.scanState.snapshot?.target == firstTarget || service.requests.count > targets.count
        }

        #expect(service.requests.count == targets.count)
        #expect(model.scanState.selectedTarget == firstTarget)
        #expect(model.scanState.snapshot?.target == firstTarget)
        #expect(model.navigation.focusedNodeID == snapshots[0].root.id)
        #expect(model.sidebar.activeTargetID == firstTarget.id)
    }

    @Test
    func testAppModelRestoresOversizedCachedParentAfterScopingSidebarTarget() async throws {
        let service = ControlledScanService()
        let homeTarget = makeCoordinatorTarget("/app/sidebar/oversized-home")
        let downloadsTarget = makeCoordinatorTarget("/app/sidebar/oversized-home/Downloads")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [homeTarget, downloadsTarget])
            ),
            completedScanCacheMaxTotalNodeCount: 3
        )
        let homeSnapshot = makeCoordinatorHomeSnapshot(
            target: homeTarget,
            downloadsTarget: downloadsTarget,
            rootName: "oversized-home"
        )
        #expect(homeSnapshot.treeStore.nodeCount > 3)

        model.selectSidebarTargetAfterViewUpdate(id: homeTarget.id)
        try await waitUntil("oversized home scan request") {
            service.requests.count == 1
        }
        service.yield(.finished(homeSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("oversized home scan finished") {
            model.scanState.snapshot?.target == homeTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: downloadsTarget.id)
        try await waitUntil("downloads scoped from oversized home") {
            model.scanState.snapshot?.target == downloadsTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: homeTarget.id)
        try await waitUntil("oversized home restored from cache") {
            model.scanState.snapshot?.target == homeTarget
        }

        #expect(service.requests.count == 1)
        #expect(model.scanState.selectedTarget == homeTarget)
        #expect(model.scanState.snapshot?.root.id == homeTarget.id)
        #expect(model.navigation.focusedNodeID == homeTarget.id)
    }

    @Test
    func testAppModelRescansEvictedOversizedScanAfterAnotherScan() async throws {
        let service = ControlledScanService()
        let homeTarget = makeCoordinatorTarget("/app/sidebar/oversized-recent-home")
        let downloadsTarget = makeCoordinatorTarget("/app/sidebar/oversized-recent-home/Downloads")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [homeTarget, downloadsTarget])
            ),
            completedScanCacheMaxTotalNodeCount: 3
        )
        let homeSnapshot = makeCoordinatorHomeSnapshot(
            target: homeTarget,
            downloadsTarget: downloadsTarget,
            rootName: "oversized-recent-home"
        )
        let downloadsSnapshot = makeCoordinatorSnapshot(target: downloadsTarget)
        #expect(homeSnapshot.treeStore.nodeCount > 3)

        model.startScan(homeTarget)
        try await waitUntil("oversized recent home scan request") {
            service.requests.count == 1
        }
        service.yield(.finished(homeSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("oversized recent home scan finished") {
            model.scanState.snapshot?.target == homeTarget
        }

        model.startScan(downloadsTarget)
        try await waitUntil("downloads exact scan request") {
            service.requests.count == 2
        }
        service.yield(.finished(downloadsSnapshot), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("downloads exact scan finished") {
            model.scanState.snapshot?.target == downloadsTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: homeTarget.id)
        try await waitUntil("evicted home rescan requested") {
            service.requests.count == 3
        }
        service.yield(.finished(homeSnapshot), scanIndex: 2)
        service.finish(scanIndex: 2)
        try await waitUntil("evicted home rescan finished") {
            model.scanState.snapshot?.target == homeTarget
        }

        #expect(service.requests.count == 3)
        #expect(model.scanState.selectedTarget == homeTarget)
        #expect(model.scanState.snapshot?.root.id == homeTarget.id)
        #expect(model.navigation.focusedNodeID == homeTarget.id)
    }

    @Test
    func testAppModelRescanBypassesSidebarCacheAndUsesEligibleBaseline() async throws {
        let service = ControlledScanService()
        let target = makeCoordinatorTarget("/app/sidebar/rescan")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [target])
            )
        )

        model.selectSidebarTargetAfterViewUpdate(id: target.id)
        try await waitUntil("initial sidebar scan request") {
            service.requests.count == 1
        }
        let scanOptions = try #require(service.requests.first?.options)
        let snapshot = makeCoordinatorSnapshot(
            target: target,
            scanOptions: scanOptions,
            incrementalCheckpoint: ScanIncrementalCheckpoint(
                volumeUUID: "test-volume",
                eventID: 10
            )
        )
        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("initial sidebar scan finished") {
            model.scanState.phase == .displaying
        }

        model.rescan()

        try await waitUntil("rescan request") {
            service.rescanRequests.count == 1
        }
        #expect(service.requests.map(\.target) == [target, target])
        #expect(service.rescanRequests.map(\.target) == [target])
        #expect(service.rescanRequests.map(\.baselineID) == [snapshot.id])
        #expect(service.rescanRequests.map(\.options) == [scanOptions])
    }

    @Test
    func testAppModelRescanUsesFocusedFolderAndPreservesNavigation() async throws {
        let service = ControlledScanService()
        let rootTarget = makeCoordinatorTarget("/app/focused-rescan")
        let folderTarget = makeCoordinatorTarget("/app/focused-rescan/Downloads")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [rootTarget])
            )
        )

        model.startScan(rootTarget)
        try await waitUntil("focused baseline request") {
            service.requests.count == 1
        }
        let scanOptions = try #require(service.requests.first?.options)
        let baseline = makeCoordinatorHomeSnapshot(
            target: rootTarget,
            downloadsTarget: folderTarget,
            rootName: "root",
            scanOptions: scanOptions,
            incrementalCheckpoint: ScanIncrementalCheckpoint(
                volumeUUID: "test-volume",
                eventID: 10
            )
        )
        service.yield(.finished(baseline), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("focused baseline finished") {
            model.scanState.phase == .displaying
        }

        model.focus(nodeID: folderTarget.id)
        #expect(model.navigation.focusedNodeID == folderTarget.id)
        #expect(model.canRescanCurrentFolder)
        model.rescan()

        try await waitUntil("focused folder request") {
            service.requests.count == 2
        }
        #expect(
            service.requests[1].target
                == ScanTarget(
                    url: folderTarget.url,
                    kind: .folder
                ))
        #expect(service.rescanRequests.isEmpty)
        #expect(model.scanState.snapshot?.id == baseline.id)

        let refreshedFile = makeTestFileNode(
            id: folderTarget.id + "/refreshed.dat",
            name: "refreshed.dat",
            size: 90
        )
        let refreshedRoot = makeTestDirectoryNode(
            id: folderTarget.id,
            name: "Downloads",
            children: [refreshedFile]
        )
        let refreshedStore = FileTreeStore(
            root: refreshedRoot,
            childrenByID: [refreshedRoot.id: [refreshedFile]]
        )
        service.yield(
            .finished(
                makeCoordinatorSnapshot(
                    target: folderTarget,
                    root: refreshedRoot,
                    store: refreshedStore
                )),
            scanIndex: 1
        )
        service.finish(scanIndex: 1)

        try await waitUntil("focused folder applied") {
            model.scanState.scanCompletionNotice == .folderUpdated(name: "Downloads")
        }
        #expect(model.navigation.focusedNodeID == folderTarget.id)
        #expect(model.scanState.snapshot?.treeStore.children(of: folderTarget.id).map(\.id) == [refreshedFile.id])
    }

    @Test
    func testAppModelRescanPreservesIntentWhenScanOptionsChanged() async throws {
        let service = ControlledScanService()
        let target = makeCoordinatorTarget("/app/sidebar/rescan-options")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [target])
            )
        )

        model.startScan(target)
        try await waitUntil("initial options scan") {
            service.requests.count == 1
        }
        let initialOptions = try #require(service.requests.first?.options)
        let snapshot = makeCoordinatorSnapshot(
            target: target,
            scanOptions: initialOptions,
            incrementalCheckpoint: ScanIncrementalCheckpoint(
                volumeUUID: "test-volume",
                eventID: 10
            )
        )
        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("initial options scan finished") {
            model.scanState.phase == .displaying
        }

        model.treatPackagesAsDirectories.toggle()
        model.rescan()

        try await waitUntil("changed-options rescan request") {
            service.rescanRequests.count == 1
        }
        #expect(service.rescanRequests.first?.baselineID == snapshot.id)
        #expect(service.rescanRequests.first?.options != initialOptions)
        #expect(model.scanState.progress.executionMode == .preparingIncremental)
    }

    @Test
    func testAppModelScanOptionChangeMissesSidebarCache() async throws {
        let service = ControlledScanService()
        let firstTarget = makeCoordinatorTarget("/app/sidebar/options-first")
        let secondTarget = makeCoordinatorTarget("/app/sidebar/options-second")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [firstTarget, secondTarget])
            )
        )

        model.selectSidebarTargetAfterViewUpdate(id: firstTarget.id)
        try await waitUntil("first options scan request") {
            service.requests.count == 1
        }
        service.yield(.finished(makeCoordinatorSnapshot(target: firstTarget)), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("first options scan finished") {
            model.scanState.snapshot?.target == firstTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: secondTarget.id)
        try await waitUntil("second options scan request") {
            service.requests.count == 2
        }
        service.yield(.finished(makeCoordinatorSnapshot(target: secondTarget)), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("second options scan finished") {
            model.scanState.snapshot?.target == secondTarget
        }

        model.treatPackagesAsDirectories = true
        model.selectSidebarTargetAfterViewUpdate(id: firstTarget.id)

        try await waitUntil("changed options cache miss request") {
            service.requests.count == 3
        }
        #expect(service.requests.last?.target == firstTarget)
        #expect(service.requests.last?.options.treatPackagesAsDirectories == true)
    }

    @Test
    func testAppModelPathScopedExclusionsDoNotReuseContainingSnapshot() async throws {
        let service = ControlledScanService()
        let homeTarget = makeCoordinatorTarget("/app/sidebar/exclusion-home")
        let libraryTarget = makeCoordinatorTarget("/app/sidebar/exclusion-home/Library")
        let preferences = TestAppPreferencesStore(
            preferences: AppPreferences(
                scan: exclusionScanPreferences(patterns: ["Library/Caches/**"]),
                didCompleteOnboarding: true
            )
        )
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                preferences: preferences,
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [homeTarget, libraryTarget])
            )
        )
        let libraryNode = makeTestDirectoryNode(
            id: libraryTarget.id,
            name: "Library",
            children: []
        )
        let homeRoot = makeTestDirectoryNode(
            id: homeTarget.id,
            name: "exclusion-home",
            children: [libraryNode]
        )
        let homeStore = FileTreeStore(
            root: homeRoot,
            childrenByID: [
                homeRoot.id: [libraryNode]
            ])
        let homeSnapshot = makeCoordinatorSnapshot(target: homeTarget, root: homeRoot, store: homeStore)

        model.selectSidebarTargetAfterViewUpdate(id: homeTarget.id)
        try await waitUntil("home exclusion scan request") {
            service.requests.count == 1
        }
        #expect(service.requests[0].options.exclusionRootPath == homeTarget.id)

        service.yield(.finished(homeSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("home exclusion scan finished") {
            model.scanState.snapshot?.target == homeTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: libraryTarget.id)

        try await waitUntil("library exclusion scan request") {
            service.requests.count == 2
        }
        #expect(service.requests[1].target == libraryTarget)
        #expect(service.requests[1].options.exclusionRootPath == libraryTarget.id)
    }

    @Test
    func testAppModelChildTrashRemovesNodeWithoutAutomaticRescan() async throws {
        let service = ControlledScanService()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { _ in TrashMoveOutcome(.matches) }
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: actions
            )
        )
        let target = makeCoordinatorTarget("/app/trash-local")
        let folderID = target.id + "/Folder"
        let child = makeTestFileNode(id: folderID + "/deleted.txt", name: "deleted.txt", size: 20)
        let sibling = makeTestFileNode(id: folderID + "/kept.txt", name: "kept.txt", size: 10)
        let populatedFolder = makeTestDirectoryNode(id: folderID, name: "Folder", children: [child, sibling])
        let root = makeTestDirectoryNode(id: target.id, name: "trash-local", children: [populatedFolder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [populatedFolder],
                populatedFolder.id: [child, sibling],
            ])
        let snapshot = makeCoordinatorSnapshot(target: target, root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.focus(nodeID: populatedFolder.id)
        model.select(nodeID: child.id)

        model.pendingTrashSelection = AppModel.PendingTrashSelection(nodes: [child])
        model.confirmPendingCleanup(.moveToTrash)

        try await waitUntil("trashed child removed from current snapshot") {
            model.scanState.snapshot?.treeStore.node(id: child.id) == nil
        }
        #expect(model.navigation.selectedNodeID == nil)
        #expect(model.navigation.focusedNodeID == populatedFolder.id)
        #expect(model.navigation.tableNodes.map(\.id) == [sibling.id])
        #expect(service.requests.isEmpty)
        model.cleanup()
    }

    @Test
    func testAppModelMultipleChildTrashesDoNotStartRescan() async throws {
        let service = ControlledScanService()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { _ in TrashMoveOutcome(.matches) }
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: actions
            )
        )
        let target = makeCoordinatorTarget("/app/trash-burst")
        let first = makeTestFileNode(id: target.id + "/first.txt", name: "first.txt", size: 20)
        let second = makeTestFileNode(id: target.id + "/second.txt", name: "second.txt", size: 10)
        let root = makeTestDirectoryNode(id: target.id, name: "trash-burst", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeCoordinatorSnapshot(target: target, root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        model.pendingTrashSelection = AppModel.PendingTrashSelection(nodes: [first])
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("first trashed child removed") {
            model.scanState.snapshot?.treeStore.node(id: first.id) == nil
        }

        model.pendingTrashSelection = AppModel.PendingTrashSelection(nodes: [second])
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("second trashed child removed") {
            model.scanState.snapshot?.treeStore.node(id: second.id) == nil
        }
        #expect(service.requests.isEmpty)
        #expect(model.scanState.selectedTarget == target)
        #expect(model.scanState.phase == .displaying)
        model.cleanup()
    }

    @Test
    func testAppModelBulkChildTrashRemovesNodesWithoutRescan() async throws {
        let service = ControlledScanService()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { _ in TrashMoveOutcome(.matches) }
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: actions
            )
        )
        let target = makeCoordinatorTarget("/app/trash-bulk")
        let first = makeTestFileNode(id: target.id + "/first.txt", name: "first.txt", size: 20)
        let second = makeTestFileNode(id: target.id + "/second.txt", name: "second.txt", size: 10)
        let root = makeTestDirectoryNode(id: target.id, name: "trash-bulk", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeCoordinatorSnapshot(target: target, root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        model.requestMoveNodesToTrash([first, second])
        model.confirmPendingCleanup(.moveToTrash)

        try await waitUntil("bulk trashed children removed") {
            model.scanState.snapshot?.treeStore.node(id: first.id) == nil
                && model.scanState.snapshot?.treeStore.node(id: second.id) == nil
        }
        #expect(service.requests.isEmpty)
        #expect(model.scanState.selectedTarget == target)
        #expect(model.scanState.phase == .displaying)
        model.cleanup()
    }

    @Test
    func testAppModelActiveRootTrashClearsScanWithoutRescan() async throws {
        let service = ControlledScanService()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { _ in TrashMoveOutcome(.matches) }
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: actions
            )
        )
        let target = makeCoordinatorTarget("/app/trash-root")
        let child = makeTestFileNode(id: target.id + "/child.txt", name: "child.txt", size: 20)
        let root = makeTestDirectoryNode(id: target.id, name: "trash-root", children: [child])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [child]])
        let snapshot = makeCoordinatorSnapshot(target: target, root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        model.pendingTrashSelection = AppModel.PendingTrashSelection(nodes: [root])
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("trashed active root clears snapshot") {
            model.scanState.snapshot == nil
        }

        #expect(model.scanState.snapshot == nil)
        #expect(model.scanState.selectedTarget == nil)
        #expect(model.navigation.focusedNodeID == nil)
        #expect(service.requests.isEmpty)
        model.cleanup()
    }

    @Test
    func testAppModelTrashActionClearsSidebarSnapshotCache() async throws {
        let service = ControlledScanService()
        let firstTarget = makeCoordinatorTarget("/app/sidebar/stale-first")
        let secondTarget = makeCoordinatorTarget("/app/sidebar/stale-second")
        var actions = makeCoordinatorSidebarActions(targets: [firstTarget, secondTarget])
        actions.fileExists = { _ in true }
        actions.moveToTrash = { _ in TrashMoveOutcome(.matches) }
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: actions
            )
        )
        let secondChild = makeTestFileNode(
            id: secondTarget.id + "/deleted.txt",
            name: "deleted.txt",
            size: 20
        )
        let secondRoot = makeTestDirectoryNode(
            id: secondTarget.id,
            name: "stale-second",
            children: [secondChild]
        )
        let secondStore = FileTreeStore(
            root: secondRoot,
            childrenByID: [
                secondRoot.id: [secondChild]
            ])

        model.selectSidebarTargetAfterViewUpdate(id: firstTarget.id)
        try await waitUntil("stale first scan request") {
            service.requests.count == 1
        }
        service.yield(.finished(makeCoordinatorSnapshot(target: firstTarget)), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("stale first scan finished") {
            model.scanState.snapshot?.target == firstTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: secondTarget.id)
        try await waitUntil("stale second scan request") {
            service.requests.count == 2
        }
        service.yield(
            .finished(makeCoordinatorSnapshot(target: secondTarget, root: secondRoot, store: secondStore)), scanIndex: 1
        )
        service.finish(scanIndex: 1)
        try await waitUntil("stale second scan finished") {
            model.scanState.snapshot?.target == secondTarget
        }

        model.pendingTrashSelection = AppModel.PendingTrashSelection(nodes: [secondChild])
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("trashed child removed from second snapshot") {
            model.scanState.snapshot?.treeStore.node(id: secondChild.id) == nil
        }
        #expect(service.requests.count == 2)

        model.selectSidebarTargetAfterViewUpdate(id: firstTarget.id)

        try await waitUntil("first target scans after cache invalidation") {
            service.requests.count == 3
        }
        #expect(service.requests.last?.target == firstTarget)
    }

    @Test
    func testAppModelContainedSidebarTargetScopesOverOlderExactCache() async throws {
        let service = ControlledScanService()
        let homeTarget = makeCoordinatorTarget("/app/sidebar/cache-home")
        let downloadsTarget = makeCoordinatorTarget("/app/sidebar/cache-home/Downloads")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [homeTarget, downloadsTarget])
            )
        )
        let staleFile = makeTestFileNode(
            id: downloadsTarget.id + "/stale.txt",
            name: "stale.txt",
            size: 8
        )
        let staleDownloadsRoot = makeTestDirectoryNode(
            id: downloadsTarget.id,
            name: "Downloads",
            children: [staleFile]
        )
        let staleDownloadsStore = FileTreeStore(
            root: staleDownloadsRoot,
            childrenByID: [
                staleDownloadsRoot.id: [staleFile]
            ])
        let downloadFile = makeTestFileNode(
            id: downloadsTarget.id + "/file.txt",
            name: "file.txt",
            size: 20
        )
        let downloadsSnapshot = makeCoordinatorSnapshot(
            target: downloadsTarget,
            root: staleDownloadsRoot,
            store: staleDownloadsStore
        )
        let downloadsNode = makeTestDirectoryNode(
            id: downloadsTarget.id,
            name: "Downloads",
            children: [downloadFile]
        )
        let homeRoot = makeTestDirectoryNode(
            id: homeTarget.id,
            name: "cache-home",
            children: [downloadsNode]
        )
        let homeStore = FileTreeStore(
            root: homeRoot,
            childrenByID: [
                homeRoot.id: [downloadsNode],
                downloadsNode.id: [downloadFile],
            ])
        let homeSnapshot = makeCoordinatorSnapshot(target: homeTarget, root: homeRoot, store: homeStore)

        model.selectSidebarTargetAfterViewUpdate(id: downloadsTarget.id)
        try await waitUntil("downloads exact scan request") {
            service.requests.count == 1
        }
        service.yield(.finished(downloadsSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("downloads exact scan finished") {
            model.scanState.snapshot?.target == downloadsTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: homeTarget.id)
        try await waitUntil("home containing scan request") {
            service.requests.count == 2
        }
        service.yield(.finished(homeSnapshot), scanIndex: 1)
        service.finish(scanIndex: 1)
        try await waitUntil("home containing scan finished") {
            model.scanState.snapshot?.target == homeTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: downloadsTarget.id)

        try await waitUntil("downloads target scoped from home") {
            model.scanState.snapshot?.target == downloadsTarget
        }

        #expect(service.requests.count == 2)
        #expect(model.scanState.selectedTarget == downloadsTarget)
        #expect(model.scanState.snapshot?.target == downloadsTarget)
        #expect(model.scanState.snapshot?.root.id == downloadsTarget.id)
        #expect(model.scanState.fileTreeStore?.children(of: downloadsTarget.id).map(\.id) == [downloadFile.id])
        #expect(model.navigation.focusedNodeID == downloadsTarget.id)
        #expect(model.sidebar.activeTargetID == downloadsTarget.id)
    }

    @Test
    func testAppModelContainedSidebarTargetScopesWithoutStartingScan() async throws {
        let service = ControlledScanService()
        let homeTarget = makeCoordinatorTarget("/app/sidebar/home")
        let downloadsTarget = makeCoordinatorTarget("/app/sidebar/home/Downloads")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [homeTarget, downloadsTarget])
            )
        )
        let downloadFile = makeTestFileNode(
            id: downloadsTarget.id + "/file.txt",
            name: "file.txt",
            size: 20
        )
        let downloadsNode = makeTestDirectoryNode(
            id: downloadsTarget.id,
            name: "Downloads",
            children: [downloadFile]
        )
        let homeRoot = makeTestDirectoryNode(
            id: homeTarget.id,
            name: "home",
            children: [downloadsNode]
        )
        let store = FileTreeStore(
            root: homeRoot,
            childrenByID: [
                homeRoot.id: [downloadsNode],
                downloadsNode.id: [downloadFile],
            ])
        let snapshot = makeCoordinatorSnapshot(target: homeTarget, root: homeRoot, store: store)

        model.selectSidebarTargetAfterViewUpdate(id: homeTarget.id)
        try await waitUntil("home sidebar scan request") {
            service.requests.count == 1
        }
        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("home sidebar scan finished") {
            model.scanState.snapshot?.target == homeTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: downloadsTarget.id)

        try await waitUntil("downloads target scoped from active snapshot") {
            model.scanState.snapshot?.target == downloadsTarget
        }

        #expect(service.requests.count == 1)
        #expect(model.scanState.selectedTarget == downloadsTarget)
        #expect(model.scanState.snapshot?.target == downloadsTarget)
        #expect(model.scanState.snapshot?.root.id == downloadsTarget.id)
        #expect(model.scanState.snapshot?.aggregateStats.totalAllocatedSize == downloadsNode.allocatedSize)
        #expect(model.navigation.focusedNodeID == downloadsTarget.id)
        #expect(model.sidebar.activeTargetID == downloadsTarget.id)

        model.rescan()

        try await waitUntil("scoped target rescan request") {
            service.requests.count == 2
        }
        #expect(service.requests.last?.target == downloadsTarget)
    }

    @Test
    func testAppModelSiblingSidebarTargetsReuseCachedContainingScan() async throws {
        let service = ControlledScanService()
        let homeTarget = makeCoordinatorTarget("/app/sidebar/sibling-home")
        let downloadsTarget = makeCoordinatorTarget("/app/sidebar/sibling-home/Downloads")
        let documentsTarget = makeCoordinatorTarget("/app/sidebar/sibling-home/Documents")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [homeTarget, downloadsTarget, documentsTarget])
            )
        )
        let downloadFile = makeTestFileNode(
            id: downloadsTarget.id + "/download.txt",
            name: "download.txt",
            size: 20
        )
        let documentFile = makeTestFileNode(
            id: documentsTarget.id + "/document.txt",
            name: "document.txt",
            size: 30
        )
        let downloadsNode = makeTestDirectoryNode(
            id: downloadsTarget.id,
            name: "Downloads",
            children: [downloadFile]
        )
        let documentsNode = makeTestDirectoryNode(
            id: documentsTarget.id,
            name: "Documents",
            children: [documentFile]
        )
        let homeRoot = makeTestDirectoryNode(
            id: homeTarget.id,
            name: "sibling-home",
            children: [downloadsNode, documentsNode]
        )
        let store = FileTreeStore(
            root: homeRoot,
            childrenByID: [
                homeRoot.id: [downloadsNode, documentsNode],
                downloadsNode.id: [downloadFile],
                documentsNode.id: [documentFile],
            ])
        let snapshot = makeCoordinatorSnapshot(target: homeTarget, root: homeRoot, store: store)

        model.selectSidebarTargetAfterViewUpdate(id: homeTarget.id)
        try await waitUntil("sibling home scan request") {
            service.requests.count == 1
        }
        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("sibling home scan finished") {
            model.scanState.snapshot?.target == homeTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: downloadsTarget.id)
        try await waitUntil("downloads sibling target scoped") {
            model.scanState.snapshot?.target == downloadsTarget
        }

        model.selectSidebarTargetAfterViewUpdate(id: documentsTarget.id)

        try await waitUntil("documents sibling target scoped") {
            model.scanState.snapshot?.target == documentsTarget
        }

        #expect(service.requests.count == 1)
        #expect(model.scanState.selectedTarget == documentsTarget)
        #expect(model.scanState.snapshot?.target == documentsTarget)
        #expect(model.scanState.fileTreeStore?.children(of: documentsTarget.id).map(\.id) == [documentFile.id])
        #expect(model.sidebar.activeTargetID == documentsTarget.id)
    }

    @Test
    func testAppModelCleanupCancelsActiveScan() async throws {
        let service = ControlledScanService()
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service))
        let target = makeCoordinatorTarget("/app/cleanup")

        model.startScan(target)

        try await waitUntil("AppModel start scan before cleanup") {
            model.scanState.phase == .scanning && service.requests.count == 1
        }

        model.cleanup()

        try await waitUntil("AppModel cleanup cancels active scan") {
            service.terminationCount == 1
        }

        #expect(model.scanState.phase == .idle)
        #expect(!(model.scanState.canStopScan))
    }

    @Test
    func testAppModelSuspendingBackgroundActivityKeepsActiveScan() async throws {
        let service = ControlledScanService()
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service
            )
        )
        let target = makeCoordinatorTarget("/app/background-suspend")

        model.startScan(target)

        try await waitUntil("AppModel start scan before background suspension") {
            model.scanState.phase == .scanning && service.requests.count == 1
        }

        model.suspendBackgroundActivity()

        #expect(service.terminationCount == 0)
        #expect(model.scanState.phase == .scanning)
        #expect(model.scanState.canStopScan)

        // A retained scan must still consume events after suspension.
        service.yield(.finished(makeCoordinatorSnapshot(target: target)), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("background scan completes") {
            model.scanState.snapshot?.target == target
        }
    }

    @Test
    func testAppModelSuspendingMainWindowActivityCancelsActiveScan() async throws {
        let service = ControlledScanService()
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service
            )
        )
        let target = makeCoordinatorTarget("/app/window-suspend")

        model.startScan(target)

        try await waitUntil("AppModel start scan before window suspension") {
            model.scanState.phase == .scanning && service.requests.count == 1
        }

        model.suspendMainWindowActivity()

        try await waitUntil("AppModel window suspension cancels active scan") {
            service.terminationCount == 1
        }

        #expect(model.scanState.phase == .idle)
        #expect(!(model.scanState.canStopScan))
    }

    @Test(arguments: ["stop", "cleanup", "suspend"])
    func testAppModelCancelsDeferredScanStart(trigger: String) async throws {
        let service = ControlledScanService()
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service))
        defer { model.cleanup() }
        model.startScan(makeCoordinatorTarget("/app/deferred-\(trigger)"))
        let pendingTasks = model.deferredViewUpdateTasks
        switch trigger {
        case "stop": model.stopScan()
        case "cleanup": model.cleanup()
        default: model.suspendMainWindowActivity()
        }
        for task in pendingTasks { await task.value }
        #expect(service.requests.isEmpty)
        #expect(model.scanState.phase == .idle)
        #expect(!model.scanState.canStopScan)
    }


    @Test
    func testAppModelDeferredSidebarSelectionStartsAfterViewUpdate() async throws {
        let service = ControlledScanService()
        let target = makeCoordinatorTarget("/app/deferred-sidebar")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [target])
            )
        )

        model.selectSidebarTargetAfterViewUpdate(id: target.id)

        #expect(model.sidebar.activeTargetID == nil)
        #expect(service.requests.isEmpty)

        try await waitUntil("deferred sidebar selection starts scan") {
            model.sidebar.activeTargetID == target.id && service.requests.count == 1
        }
    }

    @Test
    func testAppModelStopCancelsDeferredSidebarSelection() async throws {
        let service = ControlledScanService()
        let target = makeCoordinatorTarget("/app/deferred-sidebar-cancel")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [target])
            )
        )

        model.selectSidebarTargetAfterViewUpdate(id: target.id)
        let pendingTasks = model.deferredViewUpdateTasks
        model.stopScan()

        for task in pendingTasks { await task.value }

        #expect(model.sidebar.activeTargetID == nil)
        #expect(service.requests.isEmpty)
    }

    @Test
    func testAppModelStopClearsEmptySidebarSelectionSoSameTargetCanRestart() async throws {
        let service = ControlledScanService()
        let target = makeCoordinatorTarget("/app/sidebar-cancel-restart")
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                scanService: service,
                systemActions: makeCoordinatorSidebarActions(targets: [target])
            )
        )

        model.selectSidebarTargetAfterViewUpdate(id: target.id)

        try await waitUntil("initial sidebar scan starts") {
            model.sidebar.activeTargetID == target.id && service.requests.count == 1
        }

        model.stopScan()

        try await waitUntil("active sidebar target cleared after cancel") {
            model.sidebar.activeTargetID == nil && service.terminationCount == 1
        }

        model.selectSidebarTargetAfterViewUpdate(id: target.id)

        try await waitUntil("same sidebar target restarts after cancel") {
            model.sidebar.activeTargetID == target.id && service.requests.count == 2
        }
    }

    @Test
    func testAppModelExpansionPreservesNavigationHistory() async throws {
        let service = ControlledScanService()
        let model = AppModel(dependencies: makeCoordinatorAppDependencies(scanService: service))
        let summarizedNode = makeCoordinatorSummarizedDirectoryNode(id: "/root/cache", name: "cache", size: 300)
        let focusChild = makeTestDirectoryNode(id: "/root/docs", name: "docs", children: [])
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [summarizedNode, focusChild])
        let baseStore = FileTreeStore(root: root, childrenByID: [root.id: [summarizedNode, focusChild]])
        let baseSnapshot = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget("/root"),
            root: root,
            store: baseStore
        )
        model.scanState.restoreCompletedSnapshot(baseSnapshot)
        model.navigation.reconcileAfterSnapshotApplied(baseSnapshot)
        model.navigation.setFocusedNodeID(root.id)
        model.focus(nodeID: focusChild.id)
        #expect(model.navigation.canNavigateBack)

        let expandedFile = makeTestFileNode(id: "/root/cache/item.txt", name: "item.txt", size: 125)
        let expandedRoot = makeTestDirectoryNode(id: summarizedNode.id, name: "cache", children: [expandedFile])
        let expandedStore = FileTreeStore(root: expandedRoot, childrenByID: [expandedRoot.id: [expandedFile]])
        let expandedSnapshot = makeCoordinatorSnapshot(
            target: makeCoordinatorTarget(summarizedNode.id),
            root: expandedRoot,
            store: expandedStore
        )
        var didCompleteExpansion = false

        model.expandSummarizedNode(summarizedNode) {
            didCompleteExpansion = true
        }

        try await waitUntil("AppModel expansion request") {
            service.requests.count == 1
        }

        service.yield(.finished(expandedSnapshot), scanIndex: 0)
        service.finish(scanIndex: 0)

        try await waitUntil("AppModel expansion completion") {
            didCompleteExpansion
        }

        #expect(model.navigation.canNavigateBack)
        #expect(model.navigation.selectedNodeID == summarizedNode.id)
        #expect(model.scanState.fileTreeStore?.children(of: summarizedNode.id).map(\.id) == [expandedFile.id])
    }

    @Test
    func testAppModelExpansionPreservesPathScopedExclusionRoot() async throws {
        let service = ControlledScanService()
        let rootTarget = makeCoordinatorTarget("/root")
        let preferences = TestAppPreferencesStore(
            preferences: AppPreferences(
                scan: exclusionScanPreferences(patterns: ["cache/tmp/**"]),
                didCompleteOnboarding: true
            )
        )
        let model = AppModel(
            dependencies: makeCoordinatorAppDependencies(
                preferences: preferences,
                scanService: service
            )
        )
        let summarizedNode = makeCoordinatorSummarizedDirectoryNode(id: "/root/cache", name: "cache", size: 300)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [summarizedNode])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [summarizedNode]])
        let snapshot = makeCoordinatorSnapshot(target: rootTarget, root: root, store: store)

        model.startScan(rootTarget)
        try await waitUntil("path-scoped root scan request") {
            service.requests.count == 1
        }
        #expect(service.requests[0].options.exclusionRootPath == rootTarget.id)

        service.yield(.finished(snapshot), scanIndex: 0)
        service.finish(scanIndex: 0)
        try await waitUntil("path-scoped root scan finished") {
            model.scanState.snapshot?.target == rootTarget
        }

        model.expandSummarizedNode(summarizedNode) {}

        try await waitUntil("path-scoped expansion request") {
            service.requests.count == 2
        }
        #expect(service.requests[1].target == ScanTarget(url: summarizedNode.url))
        #expect(service.requests[1].options.exclusionRootPath == rootTarget.id)
        #expect(!(service.requests[1].options.autoSummarizeDirectories))
    }
}

private struct ControlledScanRequest {
    let target: ScanTarget
    let options: ScanOptions
}

private struct ControlledRescanRequest {
    let target: ScanTarget
    let options: ScanOptions
    let baselineID: UUID
    let relistedPaths: [String]
}

private final class RescanRecordingService: ScanEventStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var storedScanRequests: [ControlledScanRequest] = []
    private var storedRescanRequests: [ControlledRescanRequest] = []

    var scanRequests: [ControlledScanRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedScanRequests
    }

    var rescanRequests: [ControlledRescanRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRescanRequests
    }

    func scan(
        target: ScanTarget, options: ScanOptions, materialization: ScanDirectoryMaterialization
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        lock.lock()
        storedScanRequests.append(ControlledScanRequest(target: target, options: options))
        lock.unlock()
        return finishedStream()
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
        target: ScanTarget,
        options: ScanOptions,
        from baseline: ScanSnapshot,
        relistingDirectoryPaths: [String]
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        lock.lock()
        storedRescanRequests.append(
            ControlledRescanRequest(
                target: target,
                options: options,
                baselineID: baseline.id,
                relistedPaths: relistingDirectoryPaths
            )
        )
        lock.unlock()
        return finishedStream()
    }

    private func finishedStream() -> AsyncThrowingStream<ScanProgressEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

private actor RecordingSnapshotTransformService: ScanSnapshotTransforming {
    private let service = ScanSnapshotTransformService()
    private var removingNodeIDBatches: [[String]] = []

    func recordedRemovingNodeIDBatches() -> [[String]] {
        removingNodeIDBatches
    }

    func replacingNode(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning]
    ) async throws -> ScanSnapshot? {
        try await service.replacingNode(
            in: snapshot,
            id: targetID,
            with: replacement,
            additionalWarnings: additionalWarnings
        )
    }

    func replacingNodeForSubtreeRescan(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning],
        volumeCapacity: VolumeCapacitySnapshot?,
        reconcilesVolumeCapacity: Bool
    ) async throws -> ScanSnapshot? {
        return try await service.replacingNodeForSubtreeRescan(
            in: snapshot,
            id: targetID,
            with: replacement,
            additionalWarnings: additionalWarnings,
            volumeCapacity: volumeCapacity,
            reconcilesVolumeCapacity: reconcilesVolumeCapacity
        )
    }

    func removingNodes(
        in snapshot: ScanSnapshot,
        ids targetIDs: [String]
    ) async throws -> ScanSnapshot? {
        removingNodeIDBatches.append(targetIDs)
        return try await service.removingNodes(in: snapshot, ids: targetIDs)
    }

    func scopedSnapshot(
        _ snapshot: ScanSnapshot,
        to target: ScanTarget
    ) async throws -> ScanSnapshot? {
        try await service.scopedSnapshot(snapshot, to: target)
    }
}

private actor PausingSnapshotTransformService: ScanSnapshotTransforming {
    private let service = ScanSnapshotTransformService()
    private let pausedRemovalID: String?
    private let pausedReplacementID: String?
    private let pausesAfterSubtreeReplacement: Bool
    private(set) var pausedSubtreeReplacement: ScanSnapshot?
    private var didPause = false
    private var isReleased = false
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private var removalBatches: [[String]] = []
    private var replacementIDs: [String] = []

    init(
        pausedRemovalID: String? = nil,
        pausedReplacementID: String? = nil,
        pausesAfterSubtreeReplacement: Bool = false
    ) {
        self.pausedRemovalID = pausedRemovalID
        self.pausedReplacementID = pausedReplacementID
        self.pausesAfterSubtreeReplacement = pausesAfterSubtreeReplacement
    }

    func waitUntilPaused() async throws {
        try await waitUntil("snapshot transform paused") { await self.didPause }
    }

    func resume() {
        isReleased = true
        resumeContinuation?.resume()
        resumeContinuation = nil
    }

    func recordedRemovalBatches() -> [[String]] {
        removalBatches
    }

    func recordedReplacementIDs() -> [String] {
        replacementIDs
    }

    func replacingNode(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning]
    ) async throws -> ScanSnapshot? {
        replacementIDs.append(targetID)
        await pauseIfNeeded(pausedReplacementID == targetID)
        return try await service.replacingNode(
            in: snapshot,
            id: targetID,
            with: replacement,
            additionalWarnings: additionalWarnings
        )
    }

    func replacingNodeForSubtreeRescan(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning],
        volumeCapacity: VolumeCapacitySnapshot?,
        reconcilesVolumeCapacity: Bool
    ) async throws -> ScanSnapshot? {
        replacementIDs.append(targetID)
        if !pausesAfterSubtreeReplacement { await pauseIfNeeded(pausedReplacementID == targetID) }
        let result = try await service.replacingNodeForSubtreeRescan(
            in: snapshot,
            id: targetID,
            with: replacement,
            additionalWarnings: additionalWarnings,
            volumeCapacity: volumeCapacity,
            reconcilesVolumeCapacity: reconcilesVolumeCapacity
        )
        if pausesAfterSubtreeReplacement, pausedReplacementID == targetID, !didPause {
            pausedSubtreeReplacement = result
            await pauseIfNeeded(true)
        }
        return result
    }

    func removingNodes(
        in snapshot: ScanSnapshot,
        ids targetIDs: [String]
    ) async throws -> ScanSnapshot? {
        removalBatches.append(targetIDs)
        await pauseIfNeeded(pausedRemovalID.map(targetIDs.contains) == true)
        return try await service.removingNodes(in: snapshot, ids: targetIDs)
    }

    func scopedSnapshot(
        _ snapshot: ScanSnapshot,
        to target: ScanTarget
    ) async throws -> ScanSnapshot? {
        try await service.scopedSnapshot(snapshot, to: target)
    }

    private func pauseIfNeeded(_ shouldPause: Bool) async {
        guard shouldPause, !didPause, !isReleased else { return }
        didPause = true
        await withCheckedContinuation { continuation in
            resumeContinuation = continuation
        }
    }
}

@MainActor
private final class PausedFixtureTrashMove {
    private let destination: URL
    private var continuation: CheckedContinuation<Bool, Never>?

    init(destination: URL) {
        self.destination = destination
    }

    func perform(_ node: FileNodeRecord) async throws -> TrashMoveOutcome {
        let proceed = await withCheckedContinuation { continuation = $0 }
        guard proceed else { throw CancellationError() }

        let verification = SystemIntegration.verifyTrashIdentity(node)
        if verification == .matches {
            try FileManager.default.moveItem(at: node.url, to: destination)
        }
        return TrashMoveOutcome(verification, destination: destination)
    }

    func waitUntilStarted() async throws {
        try await waitUntil("move is in flight") { self.continuation != nil }
    }

    func finish() {
        continuation?.resume(returning: true)
        continuation = nil
    }

    func cancel() {
        continuation?.resume(returning: false)
        continuation = nil
    }
}

private final class ControlledScanService: ScanEventStreaming, @unchecked Sendable {
    private typealias Continuation = AsyncThrowingStream<ScanProgressEvent, Error>.Continuation

    private let lock = NSLock()
    private var continuations: [Continuation] = []
    private var storedRequests: [ControlledScanRequest] = []
    private var storedRescanRequests: [ControlledRescanRequest] = []
    private var storedSubtreeBehaviorTargets: [ScanTarget] = []
    private var storedTerminationCount = 0

    var requests: [ControlledScanRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    var terminationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedTerminationCount
    }

    var rescanRequests: [ControlledRescanRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRescanRequests
    }

    var subtreeBehaviorTargets: [ScanTarget] {
        lock.lock()
        defer { lock.unlock() }
        return storedSubtreeBehaviorTargets
    }

    func scan(
        target: ScanTarget, options: ScanOptions, materialization: ScanDirectoryMaterialization
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            continuations.append(continuation)
            storedRequests.append(ControlledScanRequest(target: target, options: options))
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.storedTerminationCount += 1
                self.lock.unlock()
            }
        }
    }

    func rescan(
        target: ScanTarget,
        options: ScanOptions,
        from baseline: ScanSnapshot,
        relistingDirectoryPaths: [String]
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        lock.lock()
        storedRescanRequests.append(
            ControlledRescanRequest(
                target: target,
                options: options,
                baselineID: baseline.id,
                relistedPaths: relistingDirectoryPaths
            )
        )
        lock.unlock()
        return scan(target: target, options: options)
    }

    func scanSubtree(
        target: ScanTarget,
        preservingBehaviorOf scanTarget: ScanTarget,
        options: ScanOptions,
        preservingExpansionsFrom baseline: ScanSnapshot?
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        lock.lock()
        storedSubtreeBehaviorTargets.append(scanTarget)
        lock.unlock()
        return scan(target: target, options: options)
    }

    func yield(_ event: ScanProgressEvent, scanIndex: Int) {
        continuation(at: scanIndex)?.yield(event)
    }

    func finish(scanIndex: Int, throwing error: Error? = nil) {
        continuation(at: scanIndex)?.finish(throwing: error)
    }

    private func continuation(at index: Int) -> Continuation? {
        lock.lock()
        defer { lock.unlock() }
        guard continuations.indices.contains(index) else { return nil }
        return continuations[index]
    }
}

@MainActor
private func makeCoordinatorAppDependencies(
    preferences: TestAppPreferencesStore = TestAppPreferencesStore(),
    scanService: any ScanEventStreaming,
    systemActions: AppSystemActions = .inert
) -> AppDependencies {
    AppDependencies(
        preferences: preferences,
        recentTargets: RecentTargetStore(
            persistence: TestRecentTargetPersistence(),
            isAvailable: { _ in true }
        ),
        systemActions: systemActions,
        scanService: scanService,
        usageStats: TestAppUsageStatsStore()
    )
}

private func exclusionScanPreferences(patterns: [String]) -> AppScanPreferences {
    var preferences = AppScanPreferences.defaults
    preferences.useScanExclusions = true
    preferences.exclusionPatterns = patterns
    return preferences
}

private func makeCoordinatorTarget(_ path: String) -> ScanTarget {
    ScanTarget(url: URL(filePath: path, directoryHint: .isDirectory))
}

@MainActor
private func makeCoordinatorSidebarActions(targets: [ScanTarget]) -> AppSystemActions {
    var actions = AppSystemActions.inert
    actions.defaultTargets = { targets }
    actions.preferredSmartTargetIDs = { targets.map(\.id) }
    return actions
}

private func makeCoordinatorMetrics(path: String, filesVisited: Int) -> ScanMetrics {
    var metrics = ScanMetrics()
    metrics.currentPath = path
    metrics.filesVisited = filesVisited
    metrics.discoveredItems = max(filesVisited, 1)
    metrics.completedItems = filesVisited
    metrics.bytesDiscovered = Int64(filesVisited)
    metrics.progressFraction = min(Double(filesVisited) / 10, 0.95)
    return metrics
}

private func makeCoordinatorSnapshot(
    target: ScanTarget,
    scanOptions: ScanOptions? = nil,
    incrementalCheckpoint: ScanIncrementalCheckpoint? = nil
) -> ScanSnapshot {
    let file = makeTestFileNode(id: target.url.appendingPathComponent("file.txt").path, name: "file.txt", size: 20)
    let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [file])
    let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
    return makeCoordinatorSnapshot(
        target: target,
        root: root,
        store: store,
        scanOptions: scanOptions,
        incrementalCheckpoint: incrementalCheckpoint
    )
}

/// The other path of the file isn't part of any scan.
private func makeSnapshotWithLinkedFile(in target: ScanTarget) -> ScanSnapshot {
    let file = makeTestFileNode(
        id: target.id + "/linked.dat", name: "linked.dat", size: 40,
        fileIdentity: FileIdentity(device: 1, inode: 7), linkCount: 2
    )
    let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [file])
    return makeCoordinatorSnapshot(
        target: target, root: root, store: FileTreeStore(root: root, childrenByID: [root.id: [file]]))
}

private func makeCoordinatorHomeSnapshot(
    target homeTarget: ScanTarget,
    downloadsTarget: ScanTarget,
    rootName: String,
    scanOptions: ScanOptions? = nil,
    incrementalCheckpoint: ScanIncrementalCheckpoint? = nil
) -> ScanSnapshot {
    let downloadFile = makeTestFileNode(
        id: downloadsTarget.id + "/download.txt",
        name: "download.txt",
        size: 20
    )
    let siblingFile = makeTestFileNode(
        id: homeTarget.id + "/notes.txt",
        name: "notes.txt",
        size: 10
    )
    let downloadsNode = makeTestDirectoryNode(
        id: downloadsTarget.id,
        name: "Downloads",
        children: [downloadFile]
    )
    let homeRoot = makeTestDirectoryNode(
        id: homeTarget.id,
        name: rootName,
        children: [downloadsNode, siblingFile]
    )
    let homeStore = FileTreeStore(
        root: homeRoot,
        childrenByID: [
            homeRoot.id: [downloadsNode, siblingFile],
            downloadsNode.id: [downloadFile],
        ])
    return makeCoordinatorSnapshot(
        target: homeTarget,
        root: homeRoot,
        store: homeStore,
        scanOptions: scanOptions,
        incrementalCheckpoint: incrementalCheckpoint
    )
}

private func makeCoordinatorSnapshot(
    target: ScanTarget,
    root: FileNodeRecord,
    store: FileTreeStore,
    warnings: [ScanWarning] = [],
    scanOptions: ScanOptions? = nil,
    incrementalCheckpoint: ScanIncrementalCheckpoint? = nil
) -> ScanSnapshot {
    makeTestSnapshot(
        target: target,
        root: root,
        store: store,
        warnings: warnings,
        scanOptions: scanOptions,
        incrementalCheckpoint: incrementalCheckpoint
    )
}

private func copyCoordinatorSnapshot(
    _ snapshot: ScanSnapshot,
    treeStore: FileTreeStore
) -> ScanSnapshot {
    ScanSnapshot(
        id: snapshot.id,
        target: snapshot.target,
        treeStore: treeStore,
        startedAt: snapshot.startedAt,
        finishedAt: snapshot.finishedAt,
        scanWarnings: snapshot.scanWarnings,
        isComplete: snapshot.isComplete,
        scanOptions: snapshot.scanOptions,
        volumeCapacity: snapshot.volumeCapacity,
        source: snapshot.source,
        incrementalCheckpoint: snapshot.incrementalCheckpoint
    )
}

private actor CoordinatorCapacityProbe {
    private(set) var calls = 0

    func refresh() -> VolumeCapacityRefresh {
        calls += 1
        return VolumeCapacityRefresh(
            capacity: VolumeCapacitySnapshot(totalCapacity: 1_000, availableCapacity: 300),
            reconcilesTree: true
        )
    }
}

private func makeCoordinatorSummarizedDirectoryNode(id: String, name: String, size: Int64) -> FileNodeRecord {
    FileNodeRecord(
        id: id,
        url: URL(filePath: id, directoryHint: .isDirectory),
        name: name,
        isDirectory: true,
        isSymbolicLink: false,
        allocatedSize: size,
        logicalSize: size,
        descendantFileCount: 12,
        lastModified: nil,
        isPackage: false,
        isAccessible: true,
        isSelfAccessible: true,
        isSynthetic: false,
        isAutoSummarized: true
    )
}
