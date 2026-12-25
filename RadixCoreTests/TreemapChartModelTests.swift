import Foundation
import Testing

@testable import RadixCore

@MainActor
struct TreemapChartModelTests {
    @Test
    func testPreparedLayoutReplacesPaintAndLookupTogether() async {
        let service = ControllableTreemapLayoutService()
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()
        let old = makeTreemapSegment(id: "same", label: "Old", totalSize: 10)
        let replacement = makeTreemapSegment(id: "same", label: "New name", totalSize: 1_000_000)
        let sibling = makeTreemapSegment(id: "sibling", rect: CGRect(x: 0.9, y: 0.9, width: 0.1, height: 0.1))
        for (index, segment) in [old, replacement].enumerated() {
            let load = Task {
                await model.loadLayout(treeStore: store, rootID: store.rootID, depthLimit: 1,
                                       size: CGSize(width: 600, height: 300), layoutID: "layout-\(index)")
            }
            await service.waitForIssuedRequestCount(index + 1)
            #expect(await service.completeRequest(id: index, with: [segment, sibling]))
            #expect(await load.value)
            #expect(model.renderedLayout.paint.count == model.renderedSegments.count)
            #expect(model.renderedLayout.paint.first?.sizeLabel == RadixFormatters.size(segment.totalSize))
            #expect(model.renderedLayout.paint.first?.labelCharacterCount == segment.label.count)
            #expect(model.selectedSegment(nodeID: "same") == segment)
            #expect(model.selectedSegment(nodeID: sibling.id) == sibling)
            #expect(model.segment(at: CGPoint(x: 100, y: 100), in: CGSize(width: 600, height: 300)) == segment)
        }
        #expect(model.selectedSegment(nodeID: "missing") == nil)
        #expect(model.selectedSegment(nodeID: nil) == nil)
    }

    @Test
    func testLayoutPreparationHonorsCancellationAtEarlyMiddleAndFinalPolls() throws {
        let segments = (0..<8).map { makeTreemapSegment(id: "node-\($0)") }
        let completed = CancellationProbe(throwOnCheck: .max)
        let layout = try TreemapChartLayout(segments: segments, cancellationCheck: completed.check)
        #expect(layout.segments == segments)
        #expect(layout.paint.count == segments.count)
        for poll in [1, completed.checkCount / 2, completed.checkCount] {
            let cancelled = CancellationProbe(throwOnCheck: poll)
            #expect(throws: CancellationError.self) {
                try TreemapChartLayout(segments: segments, cancellationCheck: cancelled.check)
            }
        }
    }

    @Test
    func testHitTestIndexHonorsCancellationAtEarlyMiddleAndFinalPolls() throws {
        let segment = makeTreemapSegment(id: "node")
        let completed = CancellationProbe(throwOnCheck: .max)
        let index = try TreemapHitTestIndex(segments: [segment], cancellationCheck: completed.check)
        #expect(index.segment(at: CGPoint(x: 100, y: 100), in: CGSize(width: 600, height: 300)) == segment)
        for poll in [1, completed.checkCount / 2, completed.checkCount] {
            let cancelled = CancellationProbe(throwOnCheck: poll)
            #expect(throws: CancellationError.self) {
                try TreemapHitTestIndex(segments: [segment], cancellationCheck: cancelled.check)
            }
        }
    }

    @Test
    func testSpatialSelectionStartsAmongTopLevelTiles() async {
        let topLevel = makeTreemapSegment(
            id: "top-level",
            rect: CGRect(x: 0.4, y: 0, width: 0.6, height: 1)
        )
        let deeper = makeTreemapSegment(
            id: "deeper",
            rect: CGRect(x: 0, y: 0, width: 0.2, height: 0.2),
            depth: 1,
            containerNodeID: topLevel.id
        )
        let model = TreemapChartModel(
            layoutService: ImmediateTreemapLayoutService(segments: [topLevel, deeper])
        )
        let store = makeTreemapStore()

        _ = await model.loadLayout(
            treeStore: store,
            rootID: store.rootID,
            depthLimit: 2,
            size: CGSize(width: 600, height: 300),
            layoutID: "layout"
        )

        #expect(
            model.spatialSelectionNodeID(
                from: nil,
                moving: .right,
                in: CGSize(width: 600, height: 300)
            ) == topLevel.id)
    }

    @Test
    func testSpatialSelectionSkipsItemsMovingToTrash() async {
        let moving = makeTreemapSegment(
            id: "moving",
            rect: CGRect(x: 0, y: 0, width: 0.5, height: 1)
        )
        let available = makeTreemapSegment(
            id: "available",
            rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        )
        let model = TreemapChartModel(
            layoutService: ImmediateTreemapLayoutService(segments: [moving, available])
        )
        let store = makeTreemapStore()

        _ = await model.loadLayout(
            treeStore: store,
            rootID: store.rootID,
            depthLimit: 1,
            size: CGSize(width: 600, height: 300),
            layoutID: "layout"
        )

        #expect(
            model.spatialSelectionNodeID(
                from: nil,
                moving: .right,
                in: CGSize(width: 600, height: 300),
                excludingMovingToTrashNodeIDs: [moving.id]
            ) == available.id)
    }

    @Test
    func testSpatialSelectionDoesNotTreatNestedTileAsSidewaysFromContainerHeader() async {
        let container = makeTreemapSegment(
            id: "container",
            rect: CGRect(x: 0, y: 0, width: 0.9, height: 1),
            showsContainerHeader: true
        )
        let child = makeTreemapSegment(
            id: "child",
            rect: CGRect(x: 0.5, y: 0.1, width: 0.1, height: 0.2),
            depth: 1,
            containerNodeID: container.id
        )
        let rightSibling = makeTreemapSegment(
            id: "right-sibling",
            rect: CGRect(x: 0.9, y: 0, width: 0.1, height: 1)
        )
        let model = TreemapChartModel(
            layoutService: ImmediateTreemapLayoutService(
                segments: [container, child, rightSibling]
            )
        )
        let store = makeTreemapStore()

        _ = await model.loadLayout(
            treeStore: store,
            rootID: store.rootID,
            depthLimit: 2,
            size: CGSize(width: 600, height: 300),
            layoutID: "layout"
        )

        #expect(
            model.spatialSelectionNodeID(
                from: container.id,
                moving: .right,
                in: CGSize(width: 600, height: 300)
            ) == rightSibling.id)
        #expect(
            model.spatialSelectionNodeID(
                from: container.id,
                moving: .down,
                in: CGSize(width: 600, height: 300)
            ) == child.id)
    }

    @Test
    func testSpatialSelectionDoesNotMoveSidewaysIntoAncestorHeaders() async {
        let ancestor = makeTreemapSegment(
            id: "ancestor",
            rect: CGRect(x: 0, y: 0, width: 0.8, height: 1),
            showsContainerHeader: true
        )
        let current = makeTreemapSegment(
            id: "current",
            rect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.8),
            depth: 1,
            containerNodeID: ancestor.id,
            showsContainerHeader: true
        )
        let child = makeTreemapSegment(
            id: "child",
            rect: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.3),
            depth: 2,
            containerNodeID: current.id,
            showsContainerHeader: false
        )
        let rightSibling = makeTreemapSegment(
            id: "right-sibling",
            rect: CGRect(x: 0.6, y: 0.1, width: 0.4, height: 0.8),
            depth: 1,
            containerNodeID: ancestor.id,
            showsContainerHeader: false
        )
        let model = TreemapChartModel(
            layoutService: ImmediateTreemapLayoutService(
                segments: [ancestor, current, child, rightSibling]
            )
        )
        let store = makeTreemapStore()

        _ = await model.loadLayout(
            treeStore: store,
            rootID: store.rootID,
            depthLimit: 3,
            size: CGSize(width: 600, height: 300),
            layoutID: "layout"
        )

        #expect(
            model.spatialSelectionNodeID(
                from: current.id,
                moving: .right,
                in: CGSize(width: 600, height: 300)
            ) == rightSibling.id)
        #expect(
            model.spatialSelectionNodeID(
                from: current.id,
                moving: .left,
                in: CGSize(width: 600, height: 300)
            ) == nil)
        #expect(
            model.spatialSelectionNodeID(
                from: current.id,
                moving: .up,
                in: CGSize(width: 600, height: 300)
            ) == ancestor.id)
    }

    @Test
    func testSpatialSelectionMeasuresDistanceInCurrentDisplayedAspectRatio() async {
        let current = makeTreemapSegment(
            id: "current",
            rect: CGRect(x: 0.499, y: 0.499, width: 0.002, height: 0.002)
        )
        let normalizedFavorite = makeTreemapSegment(
            id: "normalized-favorite",
            rect: CGRect(x: 0.649, y: 0.579, width: 0.002, height: 0.002)
        )
        let displayedFavorite = makeTreemapSegment(
            id: "displayed-favorite",
            rect: CGRect(x: 0.579, y: 0.649, width: 0.002, height: 0.002)
        )
        let service = ImmediateTreemapLayoutService(
            segments: [current, normalizedFavorite, displayedFavorite]
        )
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()

        _ = await model.loadLayout(
            treeStore: store,
            rootID: store.rootID,
            depthLimit: 1,
            size: CGSize(width: 1_000, height: 250),
            layoutID: "wide-layout"
        )

        #expect(
            model.spatialSelectionNodeID(
                from: current.id,
                moving: .right,
                in: CGSize(width: 1_000, height: 250)
            ) == displayedFavorite.id)
        #expect(
            model.spatialSelectionNodeID(
                from: current.id,
                moving: .right,
                in: CGSize(width: 250, height: 1_000)
            ) == nil)
    }

    @Test
    func testSpatialSelectionUsesExposedContainerHeaderInsteadOfCoveredCenter() async {
        let parent = makeTreemapSegment(
            id: "parent",
            rect: CGRect(x: 0, y: 0, width: 0.6, height: 1),
            showsContainerHeader: true
        )
        let child = makeTreemapSegment(
            id: "child",
            rect: CGRect(x: 0, y: 0.2, width: 0.6, height: 0.3),
            depth: 1,
            containerNodeID: parent.id
        )
        let lowerSibling = makeTreemapSegment(
            id: "lower-sibling",
            rect: CGRect(x: 0, y: 0.55, width: 0.6, height: 0.45),
            depth: 1,
            containerNodeID: parent.id
        )
        let service = ImmediateTreemapLayoutService(segments: [parent, child, lowerSibling])
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()

        _ = await model.loadLayout(
            treeStore: store,
            rootID: store.rootID,
            depthLimit: 2,
            size: CGSize(width: 600, height: 300),
            layoutID: "layout"
        )

        #expect(
            model.spatialSelectionNodeID(
                from: child.id,
                moving: .down,
                in: CGSize(width: 600, height: 300)
            ) == lowerSibling.id)
    }

    @Test
    func testStaleLayoutResultDoesNotReplaceNewerTiles() async {
        let service = ControllableTreemapLayoutService()
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()

        let oldTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 600, height: 300),
                layoutID: "old"
            )
        }
        await service.waitForIssuedRequestCount(1)

        let newTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 800, height: 400),
                layoutID: "new"
            )
        }
        await service.waitForIssuedRequestCount(2)

        let newSegment = makeTreemapSegment(id: "new")
        let didCompleteNewRequest = await service.completeRequest(id: 1, with: [newSegment])
        let didApplyNewLayout = await newTask.value
        #expect(didCompleteNewRequest)
        #expect(didApplyNewLayout)
        #expect(model.renderedSegments.map(\.id) == [newSegment.id])

        let oldSegment = makeTreemapSegment(id: "old")
        let didCompleteOldRequest = await service.completeRequest(id: 0, with: [oldSegment])
        let didApplyOldLayout = await oldTask.value
        #expect(didCompleteOldRequest)
        #expect(!(didApplyOldLayout))
        #expect(model.renderedSegments.map(\.id) == [newSegment.id])
    }

    @Test
    func testStartingNewLayoutCancelsPreviousLayoutWork() async {
        let service = ControllableTreemapLayoutService(resumesOnCancellation: true)
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()

        let oldTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 600, height: 300),
                layoutID: "old"
            )
        }
        await service.waitForIssuedRequestCount(1)

        let newTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 800, height: 400),
                layoutID: "new"
            )
        }
        await service.waitForCancelledRequest(id: 0)
        await service.waitForIssuedRequestCount(2)

        let didApplyOldLayout = await oldTask.value
        #expect(!(didApplyOldLayout))

        let newSegment = makeTreemapSegment(id: "new-segment")
        let didCompleteNewRequest = await service.completeRequest(id: 1, with: [newSegment])
        #expect(didCompleteNewRequest)
        let didApplyNewLayout = await newTask.value
        #expect(didApplyNewLayout)
        #expect(model.renderedSegments.map(\.id) == [newSegment.id])
        #expect(model.renderedLayoutVersion == 1)
    }

    @Test
    func testLayoutFailurePreservesLastRenderAndPublishesError() async {
        let service = ControllableTreemapLayoutService()
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()

        let initialTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 600, height: 300),
                layoutID: "initial"
            )
        }
        await service.waitForIssuedRequestCount(1)
        let initialSegment = makeTreemapSegment(id: "initial")
        let didCompleteInitialRequest = await service.completeRequest(id: 0, with: [initialSegment])
        #expect(didCompleteInitialRequest)
        let didApplyInitialLayout = await initialTask.value
        #expect(didApplyInitialLayout)
        let initialVersion = model.renderedLayoutVersion

        let failingTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 2,
                size: CGSize(width: 800, height: 400),
                layoutID: "failing"
            )
        }
        await service.waitForIssuedRequestCount(2)
        let didFailRequest = await service.failRequest(id: 1, with: TestTreemapLayoutError.failed)
        #expect(didFailRequest)

        let didApplyFailingLayout = await failingTask.value
        #expect(!(didApplyFailingLayout))
        #expect(model.renderedSegments.map(\.id) == [initialSegment.id])
        #expect(model.renderedLayoutVersion == initialVersion)
        #expect(model.layoutReadiness.failure?.message == TestTreemapLayoutError.failed.localizedDescription)
        #expect(!(model.layoutReadiness.isPending))
        #expect(model.layoutReadiness.renderedLayoutID == "initial")
        #expect(model.layoutReadiness.failedLayoutID == "failing")
    }

    @Test
    func testStaleLayoutFailureDoesNotReplaceNewerSuccessOrPublishError() async {
        let service = ControllableTreemapLayoutService()
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()

        let staleTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 600, height: 300),
                layoutID: "stale"
            )
        }
        await service.waitForIssuedRequestCount(1)
        let currentTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 800, height: 400),
                layoutID: "current"
            )
        }
        await service.waitForIssuedRequestCount(2)

        let currentSegment = makeTreemapSegment(id: "current")
        let didCompleteCurrentRequest = await service.completeRequest(id: 1, with: [currentSegment])
        #expect(didCompleteCurrentRequest)
        let didApplyCurrentLayout = await currentTask.value
        #expect(didApplyCurrentLayout)
        let didFailStaleRequest = await service.failRequest(id: 0, with: TestTreemapLayoutError.failed)
        #expect(didFailStaleRequest)

        let didApplyStaleLayout = await staleTask.value
        #expect(!(didApplyStaleLayout))
        #expect(model.renderedSegments.map(\.id) == [currentSegment.id])
        #expect(model.layoutReadiness.failure == nil)
        #expect(!(model.layoutReadiness.isPending))
    }

    @Test
    func testRetryClearsFailureAndAppliesSuccessfulLayout() async {
        let service = ControllableTreemapLayoutService()
        let model = TreemapChartModel(layoutService: service)
        let store = makeTreemapStore()

        let failingTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 600, height: 300),
                layoutID: "unchanged-layout"
            )
        }
        await service.waitForIssuedRequestCount(1)
        let didFailRequest = await service.failRequest(id: 0, with: TestTreemapLayoutError.failed)
        #expect(didFailRequest)
        let didApplyFailingLayout = await failingTask.value
        #expect(!(didApplyFailingLayout))
        #expect(model.layoutReadiness.failure != nil)

        let retryTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 600, height: 300),
                layoutID: "unchanged-layout"
            )
        }
        await service.waitForIssuedRequestCount(2)
        #expect(model.layoutReadiness.failure == nil)
        #expect(model.layoutReadiness.isPending)

        let retrySegment = makeTreemapSegment(id: "retry")
        let didCompleteRetryRequest = await service.completeRequest(id: 1, with: [retrySegment])
        #expect(didCompleteRetryRequest)
        let didApplyRetryLayout = await retryTask.value
        #expect(didApplyRetryLayout)
        #expect(model.renderedSegments.map(\.id) == [retrySegment.id])
        #expect(model.layoutReadiness.failure == nil)
    }

    @Test
    func testSameSemanticLayoutCancellationPreservesResolvedRender() async {
        let service = ControllableTreemapLayoutService(resumesOnCancellation: true)
        let model = TreemapChartModel(layoutService: service, sleep: { _ in })
        let store = makeTreemapStore()

        let initialTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: 600, height: 300),
                layoutID: "initial"
            )
        }
        await service.waitForIssuedRequestCount(1)
        let initialSegment = makeTreemapSegment(id: "initial")
        let didCompleteInitialRequest = await service.completeRequest(id: 0, with: [initialSegment])
        #expect(didCompleteInitialRequest)
        let didApplyInitialLayout = await initialTask.value
        #expect(didApplyInitialLayout)

        let cancelledTask = Task {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 2,
                size: CGSize(width: 800, height: 400),
                layoutID: "initial"
            )
        }
        await service.waitForIssuedRequestCount(2)
        cancelledTask.cancel()
        await service.waitForCancelledRequest(id: 1)

        let didApplyCancelledLayout = await cancelledTask.value
        #expect(!(didApplyCancelledLayout))
        #expect(model.renderedSegments.map(\.id) == [initialSegment.id])
        #expect(model.layoutReadiness.failure == nil)
        #expect(!(model.layoutReadiness.isPending))
    }

    @Test
    func testResizeSupersededBeforeSettlingNeverStartsALayout() async {
        let service = ControllableTreemapLayoutService()
        let (sleeps, sleepStarted) = AsyncStream.makeStream(of: Void.self)
        let model = TreemapChartModel(layoutService: service, sleep: { _ in
            sleepStarted.yield()
            try await Task.sleep(for: .seconds(3600))
        })
        let store = makeTreemapStore()
        func load(width: CGFloat) -> Task<Bool, Never> {
            Task {
                await model.loadLayout(
                    treeStore: store,
                    rootID: store.rootID,
                    depthLimit: 1,
                    size: CGSize(width: width, height: 300),
                    layoutID: "layout"
                )
            }
        }

        let initial = load(width: 600)
        await service.waitForIssuedRequestCount(1)
        #expect(await service.completeRequest(id: 0, with: [makeTreemapSegment(id: "initial")]))
        #expect(await initial.value)

        let resize = load(width: 800)
        for await _ in sleeps { break }
        #expect(!model.layoutReadiness.isPending)
        resize.cancel()

        #expect(await !resize.value)
        #expect(await service.issuedRequestCount == 1)
        #expect(model.renderedSegments.map(\.id) == ["initial"])
        #expect(model.layoutReadiness.renderedLayoutID == "layout")
    }

    @Test
    func testOnlyResizesWaitToSettle() async {
        var sleepCount = 0
        let model = TreemapChartModel(
            layoutService: ImmediateTreemapLayoutService(segments: [makeTreemapSegment(id: "node")]),
            sleep: { _ in sleepCount += 1 }
        )
        let store = makeTreemapStore()
        for (layoutID, width, expectedSleepCount) in [("root", 600.0, 0), ("folder", 600, 0), ("folder", 800, 1)] {
            #expect(await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: CGSize(width: width, height: 300),
                layoutID: layoutID
            ))
            #expect(sleepCount == expectedSleepCount)
        }
    }

    @Test
    func testQuickLayoutIsReadyBeforeTheFrameEnds() async {
        var size = CGSize(width: 600, height: 300)
        let service = ImmediateSizeTreemapLayoutService()
        var versionDuringWait: Int?
        var model: TreemapChartModel!
        model = TreemapChartModel(layoutService: service, sleep: { _ in
            // Nothing waited for the background, and the chart still grows in this frame.
            versionDuringWait = versionDuringWait ?? model.renderedLayoutVersion
            size.height = 400
        })
        let store = makeTreemapStore()

        #expect(await model.loadLayout(
            treeStore: store, rootID: store.rootID, depthLimit: 1, size: size, layoutID: "layout"
        ))
        #expect(versionDuringWait == 1)
        #expect(await service.backgroundSizes == [CGSize(width: 600, height: 400)])
        #expect(model.layoutReadiness.renderedLayoutID == "layout")
        #expect(!model.layoutReadiness.isPending)
    }

    @Test
    func testImmediateLayoutGivesUpAtItsTimeLimit() {
        let quick = ImmediateChartLayout.run(timeLimit: .seconds(60)) { check in
            try check()
            return 1
        }
        let slow = ImmediateChartLayout.run(timeLimit: .zero) { check in
            try check()
            return 1
        }
        #expect(quick == 1)
        #expect(slow == nil)
    }

    @Test
    func testLayoutEndsAtTheLastSizeWithoutAnotherLoad() async {
        let service = SizeRecordingTreemapLayoutService()
        var size = CGSize(width: 600, height: 300)
        // The chart grows during the wait, then again once the first layout is under way.
        var sizesDuringWaits = [CGSize(width: 800, height: 300), CGSize(width: 800, height: 400)]
        let model = TreemapChartModel(layoutService: service, sleep: { _ in
            if !sizesDuringWaits.isEmpty { size = sizesDuringWaits.removeFirst() }
        })
        let store = makeTreemapStore()
        func load() async -> Bool {
            await model.loadLayout(
                treeStore: store,
                rootID: store.rootID,
                depthLimit: 1,
                size: size,
                layoutID: "layout"
            )
        }

        #expect(await load())
        await service.setOnLayout { @MainActor in
            if size.height == 300 { size.height = 350 }
        }
        #expect(await load())
        #expect(await service.sizes == [
            CGSize(width: 600, height: 300),
            CGSize(width: 800, height: 300),
            CGSize(width: 800, height: 400)
        ])
    }

    @Test
    func testTilesFollowAResizeThatKeepsGoing() async {
        let service = ControllableTreemapLayoutService(resumesOnCancellation: true)
        let start = ContinuousClock.now
        var time = start
        var delays: [Duration] = []
        let (sleeps, sleepStarted) = AsyncStream.makeStream(of: Void.self)
        var sleepIterator = sleeps.makeAsyncIterator()
        var waitsUntilCancelled = true
        let model = TreemapChartModel(
            layoutService: service,
            sleep: { delay in
                delays.append(delay)
                sleepStarted.yield()
                if waitsUntilCancelled { try await Task.sleep(for: .seconds(3600)) }
            },
            now: { time }
        )
        let store = makeTreemapStore()
        func load(width: CGFloat) -> Task<Bool, Never> {
            Task {
                await model.loadLayout(
                    treeStore: store,
                    rootID: store.rootID,
                    depthLimit: 1,
                    size: CGSize(width: width, height: 300),
                    layoutID: "layout"
                )
            }
        }

        let initial = load(width: 600)
        await service.waitForIssuedRequestCount(1)
        #expect(await service.completeRequest(id: 0, with: [makeTreemapSegment(id: "initial")]))
        #expect(await initial.value)

        // Each size replaces the one before it until the tiles have stretched long enough.
        for (milliseconds, width) in [(0, 624.0), (100, 648), (200, 672)] {
            time = start + .milliseconds(milliseconds)
            let resize = load(width: width)
            _ = await sleepIterator.next()
            resize.cancel()
            #expect(await !resize.value)
        }
        #expect(await service.issuedRequestCount == 1)

        waitsUntilCancelled = false
        time = start + .milliseconds(240)
        let refresh = load(width: 696)
        await service.waitForIssuedRequestCount(2)
        #expect(delays == [.milliseconds(120), .milliseconds(120), .milliseconds(50), .milliseconds(10)])

        // The next size doesn't stop the layout, and the wait starts over.
        refresh.cancel()
        waitsUntilCancelled = true
        time = start + .milliseconds(260)
        let next = load(width: 720)
        while delays.count < 5 { _ = await sleepIterator.next() }
        #expect(await service.completeRequest(id: 1, with: [makeTreemapSegment(id: "refreshed")]))
        #expect(await refresh.value)
        #expect(model.renderedSegments.map(\.id) == ["refreshed"])
        #expect(delays.last == .milliseconds(120))
        next.cancel()
        #expect(await !next.value)
    }
}

private actor SizeRecordingTreemapLayoutService: TreemapLayouting {
    private(set) var sizes: [CGSize] = []
    private var onLayout: @Sendable () async -> Void = {}

    func setOnLayout(_ action: @escaping @Sendable () async -> Void) {
        onLayout = action
    }

    func layout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) async throws -> TreemapChartLayout {
        sizes.append(size)
        await onLayout()
        return try TreemapChartLayout(segments: [makeTreemapSegment(id: "node")])
    }
}

private actor ImmediateSizeTreemapLayoutService: TreemapLayouting {
    private(set) var backgroundSizes: [CGSize] = []

    nonisolated func immediateLayout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) -> TreemapChartLayout? {
        try? TreemapChartLayout(segments: [makeTreemapSegment(id: "node")])
    }

    func layout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) async throws -> TreemapChartLayout {
        backgroundSizes.append(size)
        return try TreemapChartLayout(segments: [makeTreemapSegment(id: "node")])
    }
}

private actor ImmediateTreemapLayoutService: TreemapLayouting {
    private let renderedSegments: [TreemapSegment]

    init(segments: [TreemapSegment]) {
        renderedSegments = segments
    }

    func layout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) async throws -> TreemapChartLayout {
        try TreemapChartLayout(segments: renderedSegments)
    }
}

private actor ControllableTreemapLayoutService: TreemapLayouting {
    private struct Waiter {
        let requestCount: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct CancellationWaiter {
        let requestID: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let resumesOnCancellation: Bool
    private(set) var issuedRequestCount = 0
    private var continuations: [Int: CheckedContinuation<[TreemapSegment], Error>] = [:]
    private var cancelledRequestIDs: Set<Int> = []
    private var waiters: [Waiter] = []
    private var cancellationWaiters: [CancellationWaiter] = []

    init(resumesOnCancellation: Bool = false) {
        self.resumesOnCancellation = resumesOnCancellation
    }

    func layout(
        in treeStore: DiskMapTreeStore,
        rootID: String,
        depthLimit: Int,
        size: CGSize
    ) async throws -> TreemapChartLayout {
        let requestID = issuedRequestCount
        issuedRequestCount += 1
        resumeSatisfiedWaiters()
        let segments: [TreemapSegment] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelledRequestIDs.contains(requestID) {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuations[requestID] = continuation
                }
            }
        } onCancel: {
            Task {
                await self.handleCancellation(id: requestID)
            }
        }
        // This fake deliberately permits late successful replies after cancellation.
        return try TreemapChartLayout(segments: segments, cancellationCheck: {})
    }

    func waitForIssuedRequestCount(_ requestCount: Int) async {
        guard issuedRequestCount < requestCount else { return }
        await withCheckedContinuation { continuation in
            waiters.append(Waiter(requestCount: requestCount, continuation: continuation))
        }
    }

    func completeRequest(id: Int, with segments: [TreemapSegment]) -> Bool {
        guard let continuation = continuations.removeValue(forKey: id) else { return false }
        continuation.resume(returning: segments)
        return true
    }

    func failRequest(id: Int, with error: any Error) -> Bool {
        guard let continuation = continuations.removeValue(forKey: id) else { return false }
        continuation.resume(throwing: error)
        return true
    }

    func waitForCancelledRequest(id requestID: Int) async {
        guard !cancelledRequestIDs.contains(requestID) else { return }
        await withCheckedContinuation { continuation in
            cancellationWaiters.append(CancellationWaiter(requestID: requestID, continuation: continuation))
        }
    }

    private func resumeSatisfiedWaiters() {
        var pending: [Waiter] = []
        for waiter in waiters {
            if issuedRequestCount >= waiter.requestCount {
                waiter.continuation.resume()
            } else {
                pending.append(waiter)
            }
        }
        waiters = pending
    }

    private func handleCancellation(id requestID: Int) {
        cancelledRequestIDs.insert(requestID)
        if resumesOnCancellation,
            let continuation = continuations.removeValue(forKey: requestID)
        {
            continuation.resume(throwing: CancellationError())
        }

        var pending: [CancellationWaiter] = []
        for waiter in cancellationWaiters {
            if cancelledRequestIDs.contains(waiter.requestID) {
                waiter.continuation.resume()
            } else {
                pending.append(waiter)
            }
        }
        cancellationWaiters = pending
    }
}

private enum TestTreemapLayoutError: LocalizedError {
    case failed

    var errorDescription: String? {
        "Test treemap layout failure"
    }
}

private func makeTreemapStore() -> DiskMapTreeStore {
    let root = makeTestDirectoryNode(id: "/root", name: "root", children: [])
    return DiskMapTreeStore(FileTreeStore(root: root))
}

private func makeTreemapSegment(
    id: String,
    rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
    depth: Int = 0,
    containerNodeID: String = "/root",
    showsContainerHeader: Bool? = nil,
    label: String? = nil,
    totalSize: Int64 = 1
) -> TreemapSegment {
    TreemapSegment(
        id: id,
        nodeID: id,
        containerNodeID: containerNodeID,
        label: label ?? id,
        rect: rect,
        depth: depth,
        colorToken: .single(id: id, depth: depth),
        totalSize: totalSize,
        isAggregate: false,
        groupedItemCount: nil,
        showsContainerHeader: showsContainerHeader ?? (depth == 0)
    )
}
