import AppKit
import Combine
import Foundation
import Observation
import os
import Testing

@testable import RadixCore

@MainActor
struct AppModelDependencyTests {
    @Test
    func testReadOnlyModePersistsAcrossLaunchesAndResetsWithSettings() {
        let preferences = SpyAppPreferencesStore(preferences: .defaults)
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        defer { model.cleanup() }
        #expect(!model.isReadOnlyMode)
        model.setReadOnlyMode(true)
        #expect(model.isReadOnlyMode)
        #expect(preferences.preferences.isReadOnlyMode)

        let relaunched = AppModel(dependencies: makeDependencies(preferences: preferences))
        defer { relaunched.cleanup() }
        #expect(relaunched.isReadOnlyMode)
        model.restoreDefaultPreferences()
        #expect(!model.isReadOnlyMode)
        #expect(!preferences.preferences.isReadOnlyMode)
    }

    @Test
    func testSettingsResetPersistsDefaultsDuringWorkspaceTour() {
        var scanPreferences = AppScanPreferences.defaults
        scanPreferences.showHiddenFiles = false
        scanPreferences.maxRenderedDepth = 10
        scanPreferences.visualizationMode = .treemap
        let preferences = SpyAppPreferencesStore(preferences: AppPreferences(
            scan: scanPreferences,
            didCompleteOnboarding: true
        ))
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        defer { model.cleanup() }
        #expect(model.canStartWorkspaceTour)
        model.startWorkspaceTour()
        #expect(model.workspaceTourSessionID != nil)
        #expect(!model.canChangeReadOnlyMode)

        model.restoreDefaultPreferences()

        #expect(model.workspaceTour.isActive)
        #expect(!model.isReadOnlyMode)
        #expect(model.showHiddenFiles)
        #expect(model.maxRenderedDepth == AppScanPreferences.defaults.maxRenderedDepth)
        #expect(model.scanVisualizationMode == .sunburst)
        #expect(preferences.preferences.scan == .defaults)

        model.scanVisualizationMode = .treemap
        model.workspaceTour.stop()
        #expect(model.scanVisualizationMode == .sunburst)
        #expect(preferences.preferences.scan == .defaults)
    }

    @Test
    func testSettingsResetDuringReadOnlyFileDragPreservesSessionPermissions() throws {
        var initialPreferences = AppPreferences.defaults
        initialPreferences.scan.maxRenderedDepth = 10
        initialPreferences.isReadOnlyMode = true
        let preferences = SpyAppPreferencesStore(preferences: initialPreferences)
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { _ in .matches }
        let model = AppModel(dependencies: makeDependencies(preferences: preferences, systemActions: actions))
        defer { model.cleanup() }
        let file = installSelection(on: model)
        let session = try #require(model.fileDragController.prepare(nodeIDs: [file.id]))
        defer { session.end(operation: []) }
        session.begin()
        model.setReadOnlyMode(false)
        #expect(model.isReadOnlyMode)
        #expect(session.operationMask(for: .outsideApplication) == .copy)

        model.restoreDefaultPreferences()

        #expect(!model.isReadOnlyMode)
        #expect(!preferences.preferences.isReadOnlyMode)
        #expect(model.maxRenderedDepth == AppScanPreferences.defaults.maxRenderedDepth)
        #expect(preferences.preferences.scan == .defaults)
        #expect(model.fileDragController.isDragging)
        #expect(session.operationMask(for: .outsideApplication) == .copy)
        #expect(session.operationMask(for: .withinApplication).isEmpty)
    }

    @Test
    func testSettingsResetDuringTrashMoveKeepsMoveRunning() async throws {
        var initialPreferences = AppPreferences.defaults
        initialPreferences.scan.showHiddenFiles = false
        let preferences = SpyAppPreferencesStore(preferences: initialPreferences)
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        let file = installSelection(on: model)
        var continuation: CheckedContinuation<Void, Never>?
        var didFinish = false
        defer {
            continuation?.resume()
            model.cleanup()
        }
        model.trashFlow.startConfirmedMove([file], moveToTrash: { _ in
            await withCheckedContinuation { continuation = $0 }
            return TrashMoveOutcome(.matches)
        }, beginMove: {}, onFinish: { _, moved, error, wasCancelled in
            #expect(moved.operations == [file])
            #expect(error == nil)
            #expect(!wasCancelled)
            didFinish = true
        })
        try await waitUntil("Trash move starts") { continuation != nil }
        #expect(!model.canChangeReadOnlyMode)

        model.restoreDefaultPreferences()

        #expect(model.showHiddenFiles)
        #expect(preferences.preferences.scan == .defaults)
        #expect(!model.isReadOnlyMode)
        #expect(model.trashFlow.isMovingFiles)
        continuation?.resume()
        continuation = nil
        try await waitUntil("Trash move finishes") { didFinish }
    }

    @Test(arguments: [false, true])
    func testReadOnlyModeSuspendsDiscardPileHistoryWithoutDiscardingIt(isRedo: Bool) {
        let model = AppModel(dependencies: makeDependencies())
        defer { model.cleanup() }
        let file = installSelection(on: model)
        #expect(model.addNodesToDiscardPile([file]))
        if isRedo {
            model.undoDiscardPileChange()
        } else {
            model.discardPile.clear()
        }
        #expect(model.discardPile.isEmpty)
        #expect(isRedo ? model.canRedoDiscardPileChange : model.canUndoDiscardPileChange)

        model.setReadOnlyMode(true)
        #expect(!model.canUndoDiscardPileChange)
        #expect(!model.canRedoDiscardPileChange)
        model.undoDiscardPileChange()
        model.redoDiscardPileChange()
        #expect(model.discardPile.isEmpty)
        #expect(isRedo ? model.discardPile.undoManager.canRedo : model.discardPile.undoManager.canUndo)

        model.setReadOnlyMode(false)
        if isRedo {
            #expect(model.canRedoDiscardPileChange)
            model.redoDiscardPileChange()
        } else {
            #expect(model.canUndoDiscardPileChange)
            model.undoDiscardPileChange()
        }
        #expect(model.discardPile.state.nodeIDs == [file.id])
    }

    @Test
    func testReadOnlyModeBlocksCleanupPreservesPileAndAllowsBrowsing() async {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { node in
            recorder.movedToTrashURLs.append(node.url)
            return TrashMoveOutcome(.matches)
        }
        actions.open = { recorder.openedURLs.append($0) }
        actions.reveal = { recorder.revealedURLs.append(contentsOf: $0) }
        actions.copyPaths = { recorder.copiedPathURLs.append(contentsOf: $0) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        let file = makeTestFileNode(id: "/selection/file.txt", name: "file.txt")
        let queued = makeTestFileNode(id: "/selection/queued.txt", name: "queued.txt")
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [file, queued])
        let snapshot = makeTestSnapshot(root: root,
            store: FileTreeStore(root: root, childrenByID: [root.id: [file, queued]]))
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        #expect(model.addNodesToDiscardPile([queued]))
        model.navigation.select(nodeIDs: [file.id], primaryNodeID: file.id)
        model.requestMoveSelectedToTrash()
        #expect(model.cleanupConfirmation.selection != nil)
        #expect(model.cleanupConfirmation.warnAboutCloudStorage(
            for: .cleanup(.init(nodes: [file])),
            nodes: [makeTestFileNode(id: "/Users/alex/Library/CloudStorage/Dropbox/file.txt", name: "file.txt")]
        ))

        model.setReadOnlyMode(true)
        #expect(model.cleanupConfirmation.selection == nil)
        #expect(model.cleanupConfirmation.cloudWarning == nil)
        #expect(model.presentationCoordinator.activeDialog == nil)
        #expect(model.discardPile.state.nodeIDs == [queued.id])
        #expect(!model.addNodesToDiscardPile([file]))
        #expect(!model.addNodeIDsToDiscardPile([file.id], snapshotID: snapshot.id))
        #expect(!model.requestMoveNodesToTrash([file]))
        await model.requestDiscardPileCleanup(.moveToTrash)
        #expect(model.cleanupConfirmation.selection == nil)
        model.requestMoveSelectedToTrash()
        model.requestMovePrimarySelectionToTrash()
        #expect(model.cleanupConfirmation.selection == nil)
        // A stale confirmation must also fail at the actual trash workflow boundary.
        model.cleanupConfirmation.ask(about: .init(nodes: [file]))
        model.confirmPendingCleanup(.moveToTrash)
        #expect(recorder.movedToTrashURLs.isEmpty)
        #expect(model.discardPile.state.nodeIDs == [queued.id])
        #expect(model.scanState.fileTreeStore?.node(id: file.id) != nil)

        model.dismissErrorPresentation()
        model.openSelected()
        model.revealSelectedInFinder()
        model.copySelectedPath()
        #expect(recorder.openedURLs == [file.url])
        #expect(recorder.revealedURLs == [file.url])
        #expect(recorder.copiedPathURLs == [file.url])
        model.setReadOnlyMode(false)
        #expect(model.addNodesToDiscardPile([file]))
    }

    @Test
    func testReadOnlyModeCannotChangeDuringAnActiveFileDrag() throws {
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { _ in .matches }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        let file = installSelection(on: model)
        var observedModelChange = false
        let cancellable = model.objectWillChange.sink { observedModelChange = true }
        defer { cancellable.cancel() }
        let session = try #require(model.fileDragController.prepare(nodeIDs: [file.id]))
        defer { session.end(operation: []) }
        #expect(model.canChangeReadOnlyMode)

        observedModelChange = false
        session.begin()
        #expect(!model.canChangeReadOnlyMode)
        #expect(observedModelChange)
        model.setReadOnlyMode(true)
        #expect(!model.isReadOnlyMode)

        observedModelChange = false
        session.end(operation: [])
        #expect(model.canChangeReadOnlyMode)
        #expect(observedModelChange)
        model.setReadOnlyMode(true)
        let readOnlySession = try #require(model.fileDragController.prepare(nodeIDs: [file.id]))
        #expect(readOnlySession.operationMask(for: .outsideApplication) == .copy)
        #expect(readOnlySession.operationMask(for: .withinApplication).isEmpty)
    }

    @Test(arguments: [false, true])
    func testLaunchHistoryAdvancesOnlyForNewerVersions(didCompleteOnboarding: Bool) {
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(scan: .defaults, didCompleteOnboarding: didCompleteOnboarding)
        )

        for (version, expectedHighest) in [
            ("1.8.0", "1.8.0"),
            ("1.8.0", "1.8.0"),
            ("1.9.0", "1.9.0"),
            ("1.8.0", "1.9.0"),
            ("1.9.0", "1.9.0"),
            ("1.10.0", "1.10.0"),
            ("1.9.0", "1.10.0"),
            ("1.10.1", "1.10.1"),
            ("2.0.0", "2.0.0")
        ] {
            let model = AppModel(
                dependencies: makeDependencies(preferences: preferences),
                currentAppVersion: version
            )
            defer { model.cleanup() }
            #expect(preferences.preferences.highestLaunchedVersion == expectedHighest)
            #expect(model.showsOnboarding == !didCompleteOnboarding)
            #expect(preferences.preferences.didCompleteOnboarding == didCompleteOnboarding)
        }

        #expect(preferences.savedHighestLaunchedVersions == ["1.8.0", "1.9.0", "1.10.0", "1.10.1", "2.0.0"])
    }

    @Test(arguments: [nil, ""] as [String?], [nil, "1.8.0"] as [String?])
    func testMissingAppVersionLeavesLaunchHistoryUnchanged(currentVersion: String?, previousVersion: String?) {
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(
                scan: .defaults, didCompleteOnboarding: true, highestLaunchedVersion: previousVersion
            )
        )
        let model = AppModel(
            dependencies: makeDependencies(preferences: preferences),
            currentAppVersion: currentVersion
        )
        defer { model.cleanup() }

        #expect(preferences.preferences.highestLaunchedVersion == previousVersion)
        #expect(preferences.savedHighestLaunchedVersions.isEmpty)
    }

    @Test(arguments: [false, true])
    func testOnboardingResumesAtAccessAndTourChoiceControlsTheWorkspaceHandoff(startsTour: Bool) {
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(scan: .defaults, didCompleteOnboarding: false, onboardingPage: .access)
        )
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        defer { model.cleanup() }
        #expect(model.showsOnboarding)
        #expect(model.onboardingPage == .access)

        model.onboardingPage = .tour
        #expect(preferences.preferences.onboardingPage == .tour)
        model.completeOnboarding(startsTour: startsTour)
        #expect(preferences.preferences.didCompleteOnboarding)
        #expect(!(model.showsOnboarding))
        #expect(model.presentationCoordinator.activeSheet == nil)
        #expect(model.workspaceTour.isActive == startsTour)
        if startsTour {
            #expect(model.workspaceTour.step == .scan)
        }
        #expect(model.scanState.snapshot == nil)
        #expect(!(model.scanState.isScanning))

        let relaunchedModel = AppModel(dependencies: makeDependencies(preferences: preferences))
        defer { relaunchedModel.cleanup() }
        #expect(!(relaunchedModel.showsOnboarding))
        #expect(!(relaunchedModel.workspaceTour.isActive))

        model.presentOnboarding()
        #expect(model.onboardingPage == .welcome)
    }

    @Test
    func testTourObservesCommittedMarksAndPreservesPreexistingPileItems() async throws {
        let existing = makeTestFileNode(id: "/tour/existing.txt", name: "existing.txt", size: 20)
        let practice = makeTestFileNode(id: "/tour/practice.txt", name: "practice.txt", size: 10)
        let root = makeTestDirectoryNode(id: "/tour", name: "tour", children: [existing, practice])
        let snapshot = makeTestSnapshot(
            root: root, store: FileTreeStore(root: root, childrenByID: [root.id: [existing, practice]]))
        var trashCalls = 0
        var actions = AppSystemActions.inert
        actions.moveToTrash = { _ in
            trashCalls += 1
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(snapshot)
        try await waitUntil("restored scan") { model.navigation.state.snapshotID == snapshot.id }
        #expect(model.addNodesToDiscardPile([existing]))

        model.workspaceTour.start(snapshotID: snapshot.id, isReady: true)
        for _ in 0..<6 { model.workspaceTour.advance() }
        #expect(model.workspaceTour.step == .markForReview)
        #expect(!(model.addNodeIDsToDiscardPile([practice.id], snapshotID: UUID())))
        #expect(model.workspaceTour.step == .markForReview)
        model.dismissErrorPresentation()
        #expect(model.addNodeIDsToDiscardPile([practice.id], snapshotID: snapshot.id))
        #expect(model.workspaceTour.step == .review)
        model.workspaceTour.reviewOpened()
        model.discardPile.remove(ids: [practice.id])

        #expect(Set(model.discardPile.state.nodeIDs) == [existing.id])
        #expect(model.workspaceTour.step == .removeMark)
        #expect(model.scanState.fileTreeStore?.node(id: practice.id) != nil)
        #expect(trashCalls == 0)
        model.workspaceTour.advance()
        #expect(model.workspaceTour.step == .finished)
        model.workspaceTour.stop()
        #expect(Set(model.discardPile.state.nodeIDs) == [existing.id])
    }

    @Test
    func testInitializesFromInjectedPreferencesTargetsAndRecentStore() async throws {
        let availableRecent = makeTestTarget("/recent/available")
        let missingRecent = makeTestTarget("/recent/missing")
        let defaultTarget = makeTestTarget("/default")
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(
                scan: AppScanPreferences(
                    showHiddenFiles: false,
                    treatPackagesAsDirectories: true,
                    maxRenderedDepth: 8,
                    autoSummarizeDirectories: false,
                    showFreeSpaceInDiskMaps: true,
                    visualizationMode: .treemap,
                    useScanExclusions: true,
                    exclusionPatterns: ["*.log"]
                ),
                didCompleteOnboarding: true
            )
        )
        let recentPersistence = TestRecentTargetPersistence(targets: [availableRecent, missingRecent])
        var actions = AppSystemActions.inert
        actions.defaultTargets = { [defaultTarget] }
        actions.preferredSmartTargetIDs = { [defaultTarget.id] }
        actions.fullDiskAccessStatus = { .notGranted }

        let model = AppModel(
            dependencies: AppDependencies(
                preferences: preferences,
                recentTargets: RecentTargetStore(
                    persistence: recentPersistence,
                    isAvailable: { $0.id == availableRecent.id }
                ),
                savedSnapshots: SavedSnapshotStore(persistence: TestSavedSnapshotPersistence()),
                systemActions: actions,
                usageStats: TestAppUsageStatsStore()
            )
        )

        #expect(!(model.showHiddenFiles))
        #expect(model.treatPackagesAsDirectories)
        #expect(model.maxRenderedDepth == 8)
        #expect(!(model.autoSummarizeDirectories))
        #expect(model.showFreeSpaceInDiskMaps)
        #expect(model.scanVisualizationMode == .treemap)
        #expect(model.useScanExclusions)
        #expect(model.exclusionPatterns == ["*.log"])
        #expect(!(model.showsOnboarding))
        #expect(model.availableTargets == [defaultTarget])
        #expect(model.sidebar.smartTargetRows.map(\.target) == [defaultTarget])
        #expect(model.recentTargets == [availableRecent])
        try await waitUntil("full disk access becomes notGranted") {
            model.fullDiskAccessStatus == .notGranted
        }
        #expect(model.fullDiskAccessStatus == .notGranted)
        #expect(recentPersistence.savedTargets == [[availableRecent]])
    }

    @Test
    func testRemoveRecentTargetPersistsRemainingTargets() {
        let first = makeTestTarget("/recent/first")
        let removed = makeTestTarget("/recent/removed")
        let last = makeTestTarget("/recent/last")
        let recentPersistence = TestRecentTargetPersistence(targets: [first, removed, last])
        let model = AppModel(
            dependencies: makeDependencies(
                recentPersistence: recentPersistence,
                availableRecentIDs: Set([first.id, removed.id, last.id])
            )
        )

        model.sidebar.setActiveTargetID(removed.id)
        model.removeRecentTarget(removed)

        #expect(model.sidebar.activeTargetID == nil)
        #expect(model.recentTargets == [first, last])
        #expect(model.sidebar.recentScanTargetRows.map(\.target) == [first, last])
        #expect(recentPersistence.savedTargets == [[first, last]])
    }

    @Test
    func testClearRecentTargetsClearsActiveSidebarTarget() {
        let first = makeTestTarget("/recent/first")
        let recentPersistence = TestRecentTargetPersistence(targets: [first])
        let model = AppModel(
            dependencies: makeDependencies(
                recentPersistence: recentPersistence,
                availableRecentIDs: Set([first.id])
            )
        )

        model.sidebar.setActiveTargetID(first.id)
        model.clearRecentTargets()

        #expect(model.sidebar.activeTargetID == nil)
        #expect(model.recentTargets.isEmpty)
        #expect(model.sidebar.recentScanTargetRows.isEmpty)
        #expect(recentPersistence.loadRecentTargets().isEmpty)
    }

    @Test
    func testRestoreDefaultPreferencesPreservesRecentScansStatsAndPermissions() async throws {
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(
                scan: AppScanPreferences(
                    showHiddenFiles: false, treatPackagesAsDirectories: true,
                    maxRenderedDepth: 10, autoSummarizeDirectories: false,
                    showFreeSpaceInDiskMaps: true, visualizationMode: .treemap,
                    useScanExclusions: true, exclusionPatterns: ["custom/**"],
                    snapshotAutosaveFolder: URL(filePath: "/tmp/Snapshots", directoryHint: .isDirectory),
                    autosaveVolumesOnly: true
                ),
                didCompleteOnboarding: true,
                onboardingPage: .access,
                highestLaunchedVersion: "1.8.0"
            )
        )
        let recent = makeTestTarget("/recent/kept")
        let recentPersistence = TestRecentTargetPersistence(targets: [recent])
        var stats = AppUsageStats.empty
        stats.recordSunburstSegmentClick()
        let usageStats = TestAppUsageStatsStore(stats: stats)
        var actions = AppSystemActions.inert
        actions.fullDiskAccessStatus = { .notGranted }
        let model = AppModel(
            dependencies: makeDependencies(
                preferences: preferences,
                recentPersistence: recentPersistence,
                availableRecentIDs: [recent.id],
                systemActions: actions,
                usageStats: usageStats
            ),
            currentAppVersion: "1.8.0"
        )
        defer { model.cleanup() }
        try await waitUntil("initial permission status") { model.fullDiskAccessStatus == .notGranted }

        model.restoreDefaultPreferences()

        try await waitUntil("default preferences persisted") {
            preferences.savedScanPreferences == [.defaults]
        }
        #expect(model.snapshotAutosaveFolder == nil)
        #expect(!model.autosaveVolumesOnly)
        #expect(model.recentTargets == [recent])
        #expect(recentPersistence.loadRecentTargets() == [recent])
        #expect(model.usageStats == stats)
        #expect(usageStats.loadUsageStats() == stats)
        #expect(model.fullDiskAccessStatus == .notGranted)
        #expect(preferences.preferences.didCompleteOnboarding)
        #expect(preferences.preferences.onboardingPage == .access)
        #expect(preferences.preferences.highestLaunchedVersion == "1.8.0")
        #expect(!(model.showsOnboarding))
    }

    @Test
    func testPreferenceChangesPersistThroughInjectedStore() async throws {
        let preferences = SpyAppPreferencesStore(preferences: .defaults)
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        let expectedPreferences = AppScanPreferences(
            showHiddenFiles: false,
            treatPackagesAsDirectories: true,
            maxRenderedDepth: 10,
            autoSummarizeDirectories: false,
            showFreeSpaceInDiskMaps: true,
            visualizationMode: .treemap,
            useScanExclusions: true,
            exclusionPatterns: ["node_modules"]
        )

        model.showHiddenFiles = false
        model.treatPackagesAsDirectories = true
        model.maxRenderedDepth = 10
        model.autoSummarizeDirectories = false
        model.showFreeSpaceInDiskMaps = true
        model.scanVisualizationMode = .treemap
        model.useScanExclusions = true
        model.exclusionPatterns = ["node_modules"]

        try await waitUntil("coalesced preference persistence") {
            preferences.savedScanPreferences == [expectedPreferences]
        }

        model.completeOnboarding(startsTour: false)
        #expect(!(model.showsOnboarding))
        #expect(preferences.markOnboardingCompleteCount == 1)

        model.presentOnboarding()
        #expect(model.showsOnboarding)
        #expect(preferences.markOnboardingCompleteCount == 1)
    }

    @Test
    func testEmptyDiscardPileCanPresentReview() {
        let model = AppModel(dependencies: makeDependencies())
        model.dismissOnboarding()

        #expect(model.discardPile.isEmpty)

        model.presentDiscardPileReview()

        #expect(model.showsDiscardPileReview)
        #expect(model.presentationCoordinator.activeSheet == .discardPileReview)
    }

    @Test
    func testVisualizationModeUpdatePublishesAfterViewUpdate() async throws {
        let model = AppModel(dependencies: makeDependencies())
        var publicationCount = 0
        let cancellable = model.objectWillChange.sink {
            publicationCount += 1
        }

        model.setScanVisualizationModeAfterViewUpdate(.treemap)

        #expect(model.scanVisualizationMode == .sunburst)
        #expect(publicationCount == 0)

        try await waitUntil("deferred visualization mode") {
            model.scanVisualizationMode == .treemap
        }
        #expect(publicationCount >= 1)
        withExtendedLifetime(cancellable) {}
    }

    @Test
    func testVisualizationModeUpdateCoalescesToLatestRequest() async throws {
        let model = AppModel(dependencies: makeDependencies())

        model.setScanVisualizationModeAfterViewUpdate(.treemap)
        let pendingTasks = model.deferredViewUpdateTasks
        model.setScanVisualizationModeAfterViewUpdate(.sunburst)

        for task in pendingTasks { await task.value }

        #expect(model.scanVisualizationMode == .sunburst)
    }

    @Test
    func testCleanupFlushesPendingPreferencePersistence() {
        let preferences = SpyAppPreferencesStore(preferences: .defaults)
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        let expectedPreferences = AppScanPreferences(
            showHiddenFiles: false,
            treatPackagesAsDirectories: AppScanPreferences.defaults.treatPackagesAsDirectories,
            maxRenderedDepth: AppScanPreferences.defaults.maxRenderedDepth,
            autoSummarizeDirectories: AppScanPreferences.defaults.autoSummarizeDirectories,
            showFreeSpaceInDiskMaps: AppScanPreferences.defaults.showFreeSpaceInDiskMaps,
            visualizationMode: AppScanPreferences.defaults.visualizationMode,
            useScanExclusions: AppScanPreferences.defaults.useScanExclusions,
            exclusionPatterns: AppScanPreferences.defaults.exclusionPatterns
        )

        model.showHiddenFiles = false
        model.cleanup()

        #expect(preferences.savedScanPreferences == [expectedPreferences])
    }

    @Test
    func testUsageStatsLoadAndRecordSunburstSegmentClicksThroughInjectedStore() {
        var storedStats = AppUsageStats.empty
        storedStats.sunburstSegmentsClicked = 4
        let usageStats = TestAppUsageStatsStore(stats: storedStats)
        let model = AppModel(dependencies: makeDependencies(usageStats: usageStats))

        #expect(model.usageStats.sunburstSegmentsClicked == 4)

        model.recordSunburstSegmentClick()

        #expect(model.usageStats.sunburstSegmentsClicked == 5)
        #expect(usageStats.loadUsageStats().sunburstSegmentsClicked == 5)
    }

    @Test
    func testActionErrorAfterFailedScanIsNotTitledAsScanFailure() async throws {
        let scanService = ControlledAppModelScanService()
        let model = AppModel(dependencies: makeDependencies(scanService: scanService))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.startScan(makeTestTarget("/failed-scan"))
        try await waitUntil("scan started") { scanService.requests.count == 1 }
        scanService.finish(scanIndex: 0, throwing: CocoaError(.fileReadNoPermission))
        try await waitUntil("scan failure presented") { model.lastErrorMessage != nil }
        #expect(model.errorAlertTitle == "Scan Failed")
        #expect(model.canRescanFromErrorAlert)
        model.dismissErrorPresentation()
        #expect(model.errorAlertTitle == "Scan Failed")
        #expect(model.canRescanFromErrorAlert)

        model.revealSelectedInFinder()

        #expect(model.lastErrorMessage == FileActionError.noSelection.localizedDescription)
        #expect(model.errorAlertTitle == "Action Failed")
        #expect(!model.canRescanFromErrorAlert)
    }

    @Test
    func testCompletedScansRecordUsageStats() async throws {
        let scanService = ControlledAppModelScanService()
        let usageStats = TestAppUsageStatsStore()
        let model = AppModel(
            dependencies: makeDependencies(
                scanService: scanService,
                usageStats: usageStats
            ))
        let target = makeTestTarget("/stats-scan")
        let file = makeTestFileNode(id: "/stats-scan/file.bin", name: "file.bin", size: 120)
        let root = makeTestDirectoryNode(id: "/stats-scan", name: "stats-scan", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let snapshot = ScanSnapshot(
            target: target,
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 20),
            finishedAt: Date(timeIntervalSince1970: 23),
            scanWarnings: [],
            isComplete: true
        )

        model.startScan(target)

        try await waitUntil("deferred stats scan started") {
            scanService.requests.count == 1
        }

        scanService.yield(.finished(snapshot), scanIndex: 0)
        scanService.finish(scanIndex: 0)

        try await waitUntil("usage stats recorded completed scan") {
            model.usageStats.totalScansRun == 1
        }

        #expect(model.usageStats.totalBytesScanned == 120)
        #expect(model.usageStats.largestScanBytes == 120)
        #expect(model.usageStats.averageScanBytesPerSecond == 40)
        #expect(model.usageStats.fastestScanBytesPerSecond == 40)
        #expect(usageStats.loadUsageStats().totalScansRun == 1)
    }

    @Test(arguments: [false, true])
    func testFullDiskAccessOnboardingResumesAfterSheetDismissalAndRelaunch(didCompleteOnboarding: Bool) {
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(
                scan: .defaults,
                didCompleteOnboarding: didCompleteOnboarding
            )
        )
        var actions = AppSystemActions.inert
        var openSettingsCount = 0
        actions.prepareAndOpenFullDiskAccessSettings = {
            openSettingsCount += 1
            return true
        }
        actions.fullDiskAccessStatus = { .notGranted }
        let model = AppModel(dependencies: makeDependencies(preferences: preferences, systemActions: actions))

        #expect(model.showsOnboarding == !didCompleteOnboarding)

        model.presentOnboarding()
        model.onboardingPage = .access
        model.prepareAndOpenFullDiskAccessSettingsFromOnboarding()

        #expect(model.showsOnboarding)
        #expect(openSettingsCount == 1)
        #expect(preferences.markOnboardingIncompleteCount == 1)
        #expect(!(preferences.preferences.didCompleteOnboarding))

        // SwiftUI clears the sheet binding during application termination.
        model.dismissActiveSheet()
        #expect(!(model.showsOnboarding))
        #expect(model.presentationCoordinator.activeSheet == nil)
        #expect(!(preferences.preferences.didCompleteOnboarding))
        model.cleanup()

        let relaunchedModel = AppModel(dependencies: makeDependencies(preferences: preferences, systemActions: actions))
        defer { relaunchedModel.cleanup() }
        #expect(relaunchedModel.showsOnboarding)
        #expect(relaunchedModel.presentationCoordinator.activeSheet == .onboarding)
        #expect(relaunchedModel.onboardingPage == .access)
    }

    @Test(arguments: [false, true])
    func testSelectedFileActionsUseInjectedSystemActions(isImported: Bool) async {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.open = { recorder.openedURLs.append($0) }
        actions.openInTerminal = { recorder.terminalItemURLs.append($0) }
        actions.reveal = { recorder.revealedURLs.append(contentsOf: $0) }
        actions.copyPaths = { recorder.copiedPathURLs.append(contentsOf: $0) }
        actions.verifyTrashIdentity = { _ in .mismatch }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        let file = installSelection(
            on: model,
            file: makeTestFileNode(
                id: "/selection/file.txt", name: "file.txt", fileIdentity: FileIdentity(device: 1, inode: 2)),
            isImported: isImported
        )

        model.revealSelectedInFinder()
        model.openSelected()
        await model.openSelectedInTerminal()
        model.copySelectedPath()

        #expect(recorder.revealedURLs == [file.url])
        #expect(recorder.openedURLs == [file.url])
        #expect(recorder.terminalItemURLs == [file.url])
        #expect(recorder.copiedPathURLs == [file.url])
        #expect(model.lastErrorMessage == nil)
    }

    @Test
    func testMultiSelectedFileActionsUseInjectedBulkSystemActions() {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.reveal = { recorder.revealedManyURLs.append($0) }
        actions.copyPaths = { recorder.copiedPathManyURLs.append($0) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let first = makeTestFileNode(id: "/selection/first.txt", name: "first.txt")
        let second = makeTestFileNode(id: "/selection/second.txt", name: "second.txt")
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.navigation.setFocusedNodeID(root.id)
        model.select(nodeIDs: [first.id, second.id], primaryNodeID: first.id)

        model.revealSelectedInFinder()
        model.copySelectedPath()

        #expect(recorder.revealedManyURLs == [[first.url, second.url]])
        #expect(recorder.copiedPathManyURLs == [[first.url, second.url]])
        #expect(model.lastErrorMessage == nil)
    }

    @Test
    func testPrimarySelectedFileActionsUseOnlyPrimarySelection() {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.reveal = { recorder.revealedManyURLs.append($0) }
        actions.copyPaths = { recorder.copiedPathManyURLs.append($0) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let first = makeTestFileNode(id: "/selection/first.txt", name: "first.txt")
        let second = makeTestFileNode(id: "/selection/second.txt", name: "second.txt")
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.navigation.setFocusedNodeID(root.id)
        model.select(nodeIDs: [first.id, second.id], primaryNodeID: first.id)

        model.revealPrimarySelectionInFinder()
        model.copyPrimarySelectionPath()
        model.requestMovePrimarySelectionToTrash()

        #expect(recorder.revealedManyURLs == [[first.url]])
        #expect(recorder.copiedPathManyURLs == [[first.url]])
        #expect(model.cleanupConfirmation.selection?.nodes.map(\.id) == [first.id])
        #expect(model.lastErrorMessage == nil)
    }

    @Test(arguments: [false, true])
    func testUnavailableSelectionClearsSelectionAndSkipsInjectedAction(isImported: Bool) {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in false }
        actions.open = { recorder.openedURLs.append($0) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        let file = installSelection(on: model, isImported: isImported)

        model.openSelected()

        #expect(recorder.openedURLs.isEmpty)
        #expect(model.navigation.selectedNodeID == nil)
        #expect(model.lastErrorMessage == "The item at \(file.url.path) is no longer available.")
    }

    @Test
    func testZoomIntoCollapsedPackageMentionsSettingsToggle() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let payload = makeTestFileNode(
            id: "/selection/Sample.app/Contents/MacOS/Binary",
            name: "Binary",
            size: 42
        )
        let package = makeTestDirectoryNode(
            id: "/selection/Sample.app",
            name: "Sample.app",
            children: [payload],
            isPackage: true
        )
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [package])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [package]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.navigation.setFocusedNodeID(root.id)
        model.select(nodeID: package.id)

        model.zoomIntoSelection()

        #expect(model.errorAlertTitle == "Package Contents Hidden")
        #expect(
            model.lastErrorMessage
                == "Radix scanned this package as a single item. To zoom into it, turn on “Expand packages” in Settings, then rescan this location."
        )
        #expect(model.navigation.currentFocusNode?.id == root.id)
    }

    @Test
    func testQuickLookSelectionAndDismissalStaySeparate() async throws {
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(scan: .defaults, didCompleteOnboarding: true)
        )
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        let file = installSelection(on: model)
        #expect(model.quickLook.session == nil)

        #expect(model.handleQuickLookShortcut())
        try await waitUntil("Quick Look opens") { model.quickLook.session?.selection == file.url }
        model.quickLook.setPreviewSelection(nil)
        #expect(model.navigation.selectedNodeID == file.id)
        #expect(model.quickLook.session == nil)

        model.previewSelectedWithQuickLook()
        try await waitUntil("Quick Look reopens") { model.quickLook.session != nil }
        model.select(nodeID: nil)
        #expect(model.quickLook.session == nil)
    }

    @Test(arguments: ["background", "window", "snapshot", "cleanup"])
    func testQuickLookWorkflowChangesDismissPreview(change: String) async throws {
        let preferences = SpyAppPreferencesStore(
            preferences: AppPreferences(scan: .defaults, didCompleteOnboarding: true)
        )
        let model = AppModel(dependencies: makeDependencies(preferences: preferences))
        installSelection(on: model)
        model.previewSelectedWithQuickLook()
        try await waitUntil("Quick Look opens before workflow change") { model.quickLook.session != nil }

        switch change {
        case "background": model.suspendBackgroundActivity()
        case "window": model.suspendMainWindowActivity()
        case "snapshot": installSelection(on: model)
        default: model.cleanup()
        }
        #expect(model.quickLook.session == nil)
        #expect(!model.quickLook.isActive)
    }

    @Test
    func testProgressSelectionAndSidebarChangesLeaveAppWideObserversIdle() {
        let model = AppModel(dependencies: makeDependencies())
        let file = installSelection(on: model, selectNode: false)
        var appChanged = false
        let observer = model.objectWillChange.sink { appChanged = true }
        defer { observer.cancel() }

        var metrics = ScanMetrics()
        metrics.filesVisited = 12
        model.scanState.scanMetrics = metrics
        model.navigation.select(nodeID: file.id)
        model.sidebar.setActiveTargetID("/sidebar")
        model.sidebar.replaceTargetCapacityDescriptions(["/": "128 GB free of 1 TB"])

        #expect(!appChanged)
    }

    @Test
    func testConfirmPendingTrashUsesInjectedFileActionsAndRefreshesTargets() async throws {
        let recorder = AppModelActionRecorder()
        let refreshedTarget = makeTestTarget("/refreshed")
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        actions.defaultTargets = { recorder.defaultTargets }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(on: model)
        recorder.defaultTargets = [refreshedTarget]

        model.cleanupConfirmation.ask(about: .init(nodes: [file]))
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("confirmed trash action completed") {
            model.usageStats.bytesMovedToTrash > 0 || model.lastErrorMessage != nil
        }

        #expect(recorder.movedToTrashURLs == [file.url])
        #expect(model.cleanupConfirmation.selection == nil)
        #expect(model.availableTargets == [refreshedTarget])
    }

    @Test
    func testConfirmPendingTrashUsesAsyncTrashActionWithoutBlockingDismissal() async throws {
        let probe = AsyncTrashActionProbe()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { node in
            await probe.move(node.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(on: model)
        model.scanState.selectedTarget = ScanTarget(url: URL(filePath: "/selection", directoryHint: .isDirectory))

        model.cleanupConfirmation.ask(about: .init(nodes: [file]))
        model.confirmPendingCleanup(.moveToTrash)

        #expect(model.cleanupConfirmation.selection == nil)

        try await probe.waitUntilStarted()
        let movedURLs = await probe.movedURLs()
        #expect(movedURLs == [file.url])
        #expect(model.scanState.snapshot?.treeStore.node(id: file.id) != nil)
        #expect(model.movingToTrashRootNodeIDs == [file.id])
        #expect(model.discardPile.nodeIDsInScan.isEmpty)

        model.select(nodeID: file.id)
        #expect(model.navigation.selectedNodes.isEmpty)

        await probe.finish()

        try await waitUntil("async trash completed", timeout: 2) {
            model.scanState.snapshot?.treeStore.node(id: file.id) == nil || model.lastErrorMessage != nil
        }
        #expect(model.lastErrorMessage == nil)
        #expect(
            model.scanState.snapshot?.treeStore.node(id: file.id) == nil,
            "selected target: \(model.scanState.selectedTarget?.id ?? "nil")")
    }

    @Test
    func testAsyncTrashFailureRestoresOptimisticallyHiddenNode() async throws {
        let probe = AsyncTrashActionProbe()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { node in
            await probe.move(node.url)
            throw NSError(domain: "RadixTrashTest", code: 1)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(on: model)
        model.scanState.selectedTarget = ScanTarget(url: URL(filePath: "/selection", directoryHint: .isDirectory))

        model.cleanupConfirmation.ask(about: .init(nodes: [file]))
        model.confirmPendingCleanup(.moveToTrash)

        try await probe.waitUntilStarted()
        #expect(model.movingToTrashRootNodeIDs == [file.id])

        await probe.finish()

        try await waitUntil("async trash failure reported", timeout: 2) {
            model.lastErrorMessage != nil
        }
        #expect(model.scanState.snapshot?.treeStore.node(id: file.id) != nil)
        #expect(model.movingToTrashRootNodeIDs.isEmpty)
    }

    @Test
    func testOptimisticTrashVisibilityMutationsPublishThroughAppModel() {
        let model = AppModel(dependencies: makeDependencies())
        let snapshotID = UUID()
        let file = makeTestFileNode(id: "/selection/file.txt", name: "file.txt")
        var publicationCount = 0
        let cancellable = model.objectWillChange.sink {
            publicationCount += 1
        }
        defer { cancellable.cancel() }

        #expect(
            model.trashFlow.replaceOptimisticTrashVisibility(
                nodes: [file.id: file],
                snapshotID: snapshotID
            ))
        #expect(publicationCount == 1)

        #expect(
            !(model.trashFlow.replaceOptimisticTrashVisibility(
                nodes: [file.id: file],
                snapshotID: snapshotID
            )))
        #expect(publicationCount == 1)

        #expect(model.trashFlow.clearOptimisticTrashVisibility())
        #expect(publicationCount == 2)
    }

    @Test
    func testCancellationStopsTrashBatchAfterUninterruptibleMove() async throws {
        let probe = AsyncTrashActionProbe()
        var movedIDs: [String] = []
        var actions = AppSystemActions.inert
        actions.moveToTrash = { node in
            movedIDs.append(node.id)
            await probe.move(node.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let first = makeTestFileNode(id: "/selection/first.bin", name: "first.bin", size: 40)
        let second = makeTestFileNode(id: "/selection/second.bin", name: "second.bin", size: 60)
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.cleanupConfirmation.ask(about: .init(nodes: [first, second]))

        model.confirmPendingCleanup(.moveToTrash)
        try await probe.waitUntilStarted()
        model.suspendMainWindowActivity()
        model.setReadOnlyMode(true)
        #expect(!model.isReadOnlyMode)
        await probe.finish()

        try await waitUntil("completed move reconciled after cancellation") {
            model.scanState.snapshot?.treeStore.node(id: first.id) == nil
        }
        #expect(movedIDs == [first.id])
        #expect(model.usageStats.bytesMovedToTrash == first.allocatedSize)
        #expect(model.scanState.snapshot?.treeStore.node(id: second.id) != nil)
        #expect(!(model.movingToTrashRootNodeIDs.contains(second.id)))
        #expect(model.lastErrorMessage == nil)
    }

    @Test
    func testAsyncDiscardPileTrashDoesNotRemoveNewSnapshotListEntry() async throws {
        let probe = AsyncTrashActionProbe()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { node in
            await probe.move(node.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))

        let oldFile = makeTestFileNode(id: "/selection/file.txt", name: "file.txt", size: 40, fileIdentity: FileIdentity(device: 1, inode: 1))
        let oldRoot = makeTestDirectoryNode(id: "/selection", name: "selection", children: [oldFile])
        let oldStore = FileTreeStore(root: oldRoot, childrenByID: [oldRoot.id: [oldFile]])
        let oldSnapshot = makeTestSnapshot(root: oldRoot, store: oldStore)
        model.scanState.restoreCompletedSnapshot(oldSnapshot)
        model.navigation.reconcileAfterSnapshotApplied(oldSnapshot)
        model.addNodesToDiscardPile([oldFile])
        await model.requestDiscardPileCleanup(.moveToTrash)
        model.confirmPendingCleanup(.moveToTrash)
        try await probe.waitUntilStarted()

        let newFile = makeTestFileNode(id: oldFile.id, name: oldFile.name, size: 80, fileIdentity: FileIdentity(device: 1, inode: 2))
        let newRoot = makeTestDirectoryNode(id: "/selection", name: "selection", children: [newFile])
        let newStore = FileTreeStore(root: newRoot, childrenByID: [newRoot.id: [newFile]])
        let newSnapshot = makeTestSnapshot(root: newRoot, store: newStore)
        model.scanState.restoreCompletedSnapshot(newSnapshot)
        model.navigation.reconcileAfterSnapshotApplied(newSnapshot)
        model.addNodesToDiscardPile([newFile])

        await probe.finish()

        try await waitUntil("old async trash completion recorded", timeout: 2) {
            model.usageStats.bytesMovedToTrash == oldFile.allocatedSize
        }
        #expect(model.discardPile.state.nodeIDs == [newFile.id])
        #expect(model.discardPile.contents.summary.itemCount == 1)
        #expect(model.discardPile.contents.summary.totalAllocatedSize == newFile.allocatedSize)
    }

    @Test
    func testSuspendingMainWindowCancelsInFlightAsyncDiscardPileTrashMove() async throws {
        let probe = AsyncTrashActionProbe()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { node in
            if node.name == "second.bin" {
                await probe.move(node.url)
                try Task.checkCancellation()
            }
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))

        let first = makeTestFileNode(id: "/selection/first.bin", name: "first.bin", size: 40, fileIdentity: FileIdentity(device: 1, inode: 1))
        let second = makeTestFileNode(id: "/selection/second.bin", name: "second.bin", size: 60, fileIdentity: FileIdentity(device: 1, inode: 2))
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.addNodesToDiscardPile([first, second])
        await model.requestDiscardPileCleanup(.moveToTrash)
        model.confirmPendingCleanup(.moveToTrash)

        try await probe.waitUntilStarted()
        let startedURLs = await probe.movedURLs()
        #expect(startedURLs == [second.url])
        #expect(model.movingToTrashRootNodeIDs == [first.id, second.id])
        #expect(model.discardPile.nodeIDsInScan == [first.id, second.id])

        model.suspendMainWindowActivity()
        await probe.finish()

        try await waitUntil("cancelled trash move reconciled", timeout: 2) {
            model.usageStats.bytesMovedToTrash == first.allocatedSize
        }
        #expect(model.lastErrorMessage == nil)
        #expect(model.discardPile.state.nodeIDs == [second.id])
    }

    @Test
    func testConfirmPendingTrashRecordsTrashUsageStats() async throws {
        let recorder = AppModelActionRecorder()
        let usageStats = TestAppUsageStatsStore()
        let first = makeTestFileNode(id: "/selection/folder/first.bin", name: "first.bin", size: 40)
        let second = makeTestFileNode(id: "/selection/folder/second.bin", name: "second.bin", size: 60)
        let folder = makeTestDirectoryNode(
            id: "/selection/folder",
            name: "folder",
            children: [first, second]
        )
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder],
                folder.id: [first, second],
            ])
        var actions = AppSystemActions.inert
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(
            dependencies: makeDependencies(
                systemActions: actions,
                usageStats: usageStats
            ))
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        model.cleanupConfirmation.ask(about: .init(nodes: [folder]))
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("confirmed trash action completed") {
            model.usageStats.bytesMovedToTrash > 0 || model.lastErrorMessage != nil
        }

        #expect(recorder.movedToTrashURLs == [folder.url])
        #expect(model.usageStats.filesDeleted == 2)
        #expect(model.usageStats.foldersDeleted == 1)
        #expect(model.usageStats.bytesMovedToTrash == 100)
        #expect(model.usageStats.largestTrashMoveBytes == 100)
        #expect(usageStats.loadUsageStats().filesDeleted == 2)
        #expect(usageStats.loadUsageStats().foldersDeleted == 1)
    }

    @Test(arguments: [
        (
            TrashIdentityVerificationResult.mismatch,
            "The item at /selection/file.txt changed since this scan. Rescan and select it again."
        ),
        (
            .missingScannedIdentity,
            "Radix could not verify the scanned identity for /selection/file.txt. Rescan the item and try again."
        ),
    ])
    func testConfirmPendingTrashPreservesNodeAfterIdentityRejection(
        result: TrashIdentityVerificationResult,
        expectedMessage: String
    ) async throws {
        let file = makeTestFileNode(
            id: "/selection/file.txt",
            name: "file.txt",
            fileIdentity: result == .missingScannedIdentity ? nil : FileIdentity(device: 1, inode: 2)
        )
        var actions = AppSystemActions.inert
        actions.moveToTrash = { _ in TrashMoveOutcome(result) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        installSelection(on: model, file: file)

        model.cleanupConfirmation.ask(about: .init(nodes: [file]))
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("rejected trash action completed") { model.lastErrorMessage != nil }

        #expect(model.lastErrorMessage == expectedMessage)
        #expect(model.scanState.snapshot?.treeStore.node(id: file.id) == file)
        #expect(!model.movingToTrashRootNodeIDs.contains(file.id))
        #expect(model.usageStats.bytesMovedToTrash == 0)
        #expect(model.cleanupConfirmation.selection == nil)
    }

    @Test
    func testConfirmPendingTrashBatchReconcilesMovedPrefixAfterLaterFailure() async throws {
        let recorder = AppModelActionRecorder()
        let first = makeTestFileNode(
            id: "/selection/first.txt",
            name: "first.txt",
            fileIdentity: FileIdentity(device: 1, inode: 10)
        )
        let second = makeTestFileNode(
            id: "/selection/second.txt",
            name: "second.txt",
            fileIdentity: FileIdentity(device: 1, inode: 11)
        )
        var verifiedNodeIDs: [String] = []
        var actions = AppSystemActions.inert
        actions.moveToTrash = { node in
            verifiedNodeIDs.append(node.id)
            guard node.id != second.id else { return TrashMoveOutcome(.mismatch) }
            recorder.movedToTrashURLs.append(node.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        model.cleanupConfirmation.ask(about: .init(nodes: [first, second]))
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("confirmed trash action completed") {
            model.usageStats.bytesMovedToTrash > 0 || model.lastErrorMessage != nil
        }

        #expect(verifiedNodeIDs == [first.id, second.id])
        #expect(recorder.movedToTrashURLs == [first.url])
        #expect(
            model.lastErrorMessage
                == "The item at \(second.url.path) changed since this scan. Rescan and select it again.")
        try await waitUntil("partially successful trash batch reconciled", timeout: 2) {
            model.scanState.snapshot?.treeStore.node(id: first.id) == nil
        }
        #expect(model.scanState.snapshot?.treeStore.node(id: second.id) != nil)
        #expect(!(model.movingToTrashRootNodeIDs.contains(second.id)))
    }

    @Test
    func testRequestMoveSelectedToTrashRejectsProtectedRoots() {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let protectedRoot = makeTestDirectoryNode(
            id: "/Applications",
            name: "Applications",
            children: []
        )
        let store = FileTreeStore(root: protectedRoot)
        let snapshot = makeTestSnapshot(root: protectedRoot, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.select(nodeID: protectedRoot.id)

        model.requestMoveSelectedToTrash()

        #expect(model.cleanupConfirmation.selection == nil)
        #expect(recorder.movedToTrashURLs.isEmpty)
        #expect(model.lastErrorMessage == "This item does not support that action.")
    }

    @Test
    func testRequestMoveNodesToTrashKeepsOnlyTopLevelSelectedNodes() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let child = makeTestFileNode(id: "/selection/folder/child.txt", name: "child.txt")
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [child])
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder],
                folder.id: [child],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        model.requestMoveNodesToTrash([folder, child])

        #expect(model.cleanupConfirmation.selection?.nodes.map(\.id) == [folder.id])
    }

    @Test(arguments: [false, true])
    func testAddingResidentCloudFileToDiscardPileRequiresConfirmation(replaced: Bool) {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let cloudFile = makeTestFileNode(
            id: "/Users/alex/Library/CloudStorage/Dropbox/file.bin",
            name: "file.bin",
            fileIdentity: FileIdentity(device: 1, inode: 1)
        )
        let root = makeTestDirectoryNode(
            id: "/Users/alex/Library/CloudStorage/Dropbox",
            name: "Dropbox",
            children: [cloudFile]
        )
        let store = FileTreeStore(root: root, childrenByID: [root.id: [cloudFile]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        #expect(model.addNodesToDiscardPile([cloudFile]))

        #expect(model.discardPile.isEmpty)
        #expect(model.cleanupConfirmation.cloudWarning?.kind == .addToDiscardPile)
        #expect(model.cleanupConfirmation.cloudWarning?.nodes.map(\.id) == [cloudFile.id])
        #expect(model.cleanupConfirmation.cloudWarning?.cloudImpact == .storedInCloud)

        if replaced {
            let replacement = makeTestFileNode(
                id: cloudFile.id, name: cloudFile.name, fileIdentity: FileIdentity(device: 1, inode: 2)
            )
            let refreshedStore = FileTreeStore(root: root, childrenByID: [root.id: [replacement]])
            model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: refreshedStore))
        }
        model.confirmPendingCloudFileAction()

        #expect(model.discardPile.state.nodeIDs == (replaced ? [] : [cloudFile.id]))
        #expect(model.cleanupConfirmation.cloudWarning == nil)
        #expect(model.lastErrorMessage == (replaced ? FileActionError.changedSinceScan(path: cloudFile.id).localizedDescription : nil))
    }

    @Test
    func testMarkingLocalFileWithAlreadyMarkedCloudFileSkipsCloudConfirmation() throws {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let cloudFile = makeTestFileNode(
            id: "/Users/alex/Library/CloudStorage/Dropbox/cloud.bin", name: "cloud.bin"
        )
        let localFile = makeTestFileNode(id: "/Users/alex/local.bin", name: "local.bin")
        let root = makeTestDirectoryNode(id: "/Users/alex", name: "alex", children: [cloudFile, localFile])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [cloudFile, localFile]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        try #require(model.addNodesToDiscardPile([cloudFile]))
        try #require(model.cleanupConfirmation.cloudWarning?.kind == .addToDiscardPile)
        model.confirmPendingCloudFileAction()
        try #require(model.discardPile.state.nodeIDs == [cloudFile.id])

        model.navigation.select(nodeIDs: [cloudFile.id, localFile.id], primaryNodeID: localFile.id)
        #expect(model.addSelectedNodesToDiscardPile())
        #expect(model.cleanupConfirmation.cloudWarning == nil)
        #expect(Set(model.discardPile.state.nodeIDs) == [cloudFile.id, localFile.id])
    }

    @Test(arguments: ["/Users", "/System/Volumes/Data/Users"])
    func testMovingResidentCloudFileToTrashRequiresSecondConfirmation(users: String) async throws {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let folder = "\(users)/alex/Library/CloudStorage/Dropbox"
        let cloudFile = makeTestFileNode(id: "\(folder)/file.bin", name: "file.bin")
        let root = makeTestDirectoryNode(id: folder, name: "Dropbox", children: [cloudFile])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [cloudFile]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        #expect(model.requestMoveNodesToTrash([cloudFile]))

        model.confirmPendingCleanup(.moveToTrash)

        #expect(recorder.movedToTrashURLs.isEmpty)
        #expect(model.cleanupConfirmation.selection == nil)
        #expect(model.cleanupConfirmation.cloudWarning?.kind == .moveToTrash)
        #expect(model.cleanupConfirmation.cloudWarning?.cloudImpact == .storedInCloud)

        model.confirmPendingCloudFileAction()
        try await waitUntil("confirmed trash action completed") {
            model.usageStats.bytesMovedToTrash > 0 || model.lastErrorMessage != nil
        }

        #expect(recorder.movedToTrashURLs == [cloudFile.url])
        #expect(model.cleanupConfirmation.cloudWarning == nil)
    }

    @Test
    func testDiscardPileTrashWarnsWhenDataVolumePathContainsCloudStorage() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        let dataLibrary = URL(filePath: "/System/Volumes/Data" + library.path, directoryHint: .isDirectory)
        let cloudRoot = library.appending(path: "CloudStorage", directoryHint: .isDirectory)
        let node = makeTestDirectoryNode(
            id: dataLibrary.path, name: "Library", children: [],
            fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: dataLibrary)
        )
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        // The volume alias and Library are real; no installed cloud provider is needed.
        actions.fileExists = { $0.path == cloudRoot.path }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        let root = makeTestDirectoryNode(id: dataLibrary.deletingLastPathComponent().path, name: "Home", children: [node])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [node]])
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: store))
        try #require(model.addNodesToDiscardPile([node]))
        #expect(model.cleanupConfirmation.cloudWarning?.kind == .addToDiscardPile)
        #expect(model.cleanupConfirmation.cloudWarning?.cloudImpact == .containsCloudStorage)
        model.confirmPendingCloudFileAction()
        await model.requestDiscardPileCleanup(.moveToTrash)

        model.confirmPendingCleanup(.moveToTrash)

        #expect(model.cleanupConfirmation.cloudWarning?.kind == .moveToTrash)
        #expect(model.cleanupConfirmation.cloudWarning?.cloudImpact == .containsCloudStorage)
        #expect(model.cleanupConfirmation.cloudWarning?.nodes == [node])
    }

    @Test
    func testMovingVisibleNodeToTrashDoesNotMoveDiscardPileNodes() async throws {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let queued = makeTestFileNode(id: "/selection/queued.txt", name: "queued.txt", size: 40)
        let visible = makeTestFileNode(id: "/selection/visible.txt", name: "visible.txt", size: 80)
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [queued, visible])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [queued, visible]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        #expect(model.addNodesToDiscardPile([queued]))
        #expect(model.requestMoveNodesToTrash([visible]))
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("confirmed trash action completed") {
            model.usageStats.bytesMovedToTrash > 0 || model.lastErrorMessage != nil
        }

        #expect(recorder.movedToTrashURLs == [visible.url])
        #expect(model.discardPile.state.nodeIDs == [queued.id])
        try await waitUntil("visible node removed from snapshot", timeout: 2) {
            model.scanState.snapshot?.treeStore.node(id: visible.id) == nil
        }
        #expect(model.scanState.snapshot?.treeStore.node(id: queued.id) != nil)
        #expect(model.discardPile.state.nodeIDs == [queued.id])
    }

    @Test
    func testPrimaryTrashDoesNotClearUnrelatedDiscardPileNodes() async throws {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let firstQueued = makeTestFileNode(id: "/selection/firstQueued.txt", name: "firstQueued.txt", size: 40)
        let secondQueued = makeTestFileNode(id: "/selection/secondQueued.txt", name: "secondQueued.txt", size: 60)
        let visible = makeTestFileNode(id: "/selection/visible.txt", name: "visible.txt", size: 80)
        let root = makeTestDirectoryNode(
            id: "/selection",
            name: "selection",
            children: [firstQueued, secondQueued, visible]
        )
        let store = FileTreeStore(root: root, childrenByID: [root.id: [firstQueued, secondQueued, visible]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        #expect(model.addNodesToDiscardPile([firstQueued, secondQueued]))
        model.select(nodeID: visible.id)
        model.requestMovePrimarySelectionToTrash()
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("confirmed trash action completed") {
            model.usageStats.bytesMovedToTrash > 0 || model.lastErrorMessage != nil
        }

        #expect(recorder.movedToTrashURLs == [visible.url])

        try await waitUntil("visible node removed from snapshot", timeout: 2) {
            model.scanState.snapshot?.treeStore.node(id: visible.id) == nil
        }
        #expect(model.discardPile.state.nodeIDs == [firstQueued.id, secondQueued.id])
    }

    @Test(arguments: [false, true])
    func testTrashRejectsAncestorOfDiscardPileNode(usesPrimarySelection: Bool) {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let queued = makeTestFileNode(id: "/selection/folder/queued.txt", name: "queued.txt", size: 40)
        let sibling = makeTestFileNode(id: "/selection/folder/sibling.txt", name: "sibling.txt", size: 80)
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [queued, sibling])
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder],
                folder.id: [queued, sibling],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        #expect(model.addNodesToDiscardPile([queued]))
        if usesPrimarySelection {
            model.select(nodeID: folder.id)
            model.requestMovePrimarySelectionToTrash()
        } else {
            #expect(!(model.requestMoveNodesToTrash([folder])))
        }

        #expect(model.cleanupConfirmation.selection == nil)
        #expect(recorder.movedToTrashURLs.isEmpty)
        #expect(model.discardPile.state.nodeIDs == [queued.id])
        #expect(model.lastErrorMessage == "This item does not support that action.")
    }

    /// A mark stays in the pile when a later scan doesn't show its file.
    @Test(arguments: ["hidden", "summarized"])
    func testTrashRejectsFolderWithMarkMissingFromTheScan(reason: String) async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folderURL = directory.appending(path: "folder")
        let markedURL = folderURL.appending(path: reason == "hidden" ? ".marked" : "deep/below/marked")
        for url in [markedURL, folderURL.appending(path: "other"), directory.appending(path: "folder 2/other")] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { FileManager.default.fileExists(atPath: $0.path) }
        actions.verifyTrashIdentity = SystemIntegration.verifyTrashIdentity
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        func show(_ options: ScanOptions) async throws -> ScanSnapshot {
            let snapshot = try await finishedSnapshot(target: ScanTarget(url: directory), options: options)
            model.scanState.restoreCompletedSnapshot(snapshot)
            model.navigation.reconcileAfterSnapshotApplied(snapshot)
            return snapshot
        }
        let full = try await show(ScanOptions(includeHiddenFiles: true, autoSummarizeDirectories: false))
        #expect(model.addNodesToDiscardPile([try #require(full.treeStore.node(id: markedURL.path))]))
        let marks = model.discardPile.state

        let partial = try await show(reason == "hidden" ? ScanOptions() : ScanOptions(
            autoSummarizeMinFileCount: 1, autoSummarizeMaxAverageFileSize: 1 << 30, autoSummarizeMinDepthForSummarization: 1
        ))
        #expect(partial.treeStore.node(id: markedURL.path) == nil)
        let folder = try #require(partial.treeStore.node(id: folderURL.path))
        let neighbor = try #require(partial.treeStore.node(id: folderURL.path + " 2"))

        #expect(!model.requestMoveNodesToTrash([folder]))
        #expect(model.cleanupConfirmation.selection == nil)
        #expect(model.lastErrorMessage == FileActionError.containsHiddenMark(name: markedURL.lastPathComponent).errorDescription)
        #expect(model.requestMoveNodesToTrash([neighbor]))
        model.cleanupConfirmation.cancelSelection()

        // Marked again while the confirmation is open.
        model.discardPile.clear()
        #expect(model.requestMoveNodesToTrash([folder]))
        model.discardPile.replace(marks)
        model.confirmPendingCleanup(.moveToTrash)
        #expect(!model.trashFlow.isMovingFiles)
        #expect(recorder.movedToTrashURLs.isEmpty)

        // Another file in its place isn't marked, and neither is a missing one.
        try FileManager.default.removeItem(at: markedURL)
        #expect(model.requestMoveNodesToTrash([folder]))
        model.cleanupConfirmation.cancelSelection()
        try Data([2]).write(to: markedURL)
        #expect(model.requestMoveNodesToTrash([folder]))
        #expect(model.discardPile.state == marks)
    }

    @Test
    func testPendingTrashRejectsNewDiscardPileDescendantBeforeConfirm() {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let queued = makeTestFileNode(id: "/selection/folder/queued.txt", name: "queued.txt", size: 40)
        let sibling = makeTestFileNode(id: "/selection/folder/sibling.txt", name: "sibling.txt", size: 80)
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [queued, sibling])
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder],
                folder.id: [queued, sibling],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        #expect(model.requestMoveNodesToTrash([folder]))
        #expect(model.addNodesToDiscardPile([queued]))
        model.confirmPendingCleanup(.moveToTrash)

        #expect(model.cleanupConfirmation.selection == nil)
        #expect(recorder.movedToTrashURLs.isEmpty)
        #expect(model.discardPile.state.nodeIDs == [queued.id])
        #expect(model.lastErrorMessage == "This item does not support that action.")
    }

    @Test
    func testPrimaryTrashRejectsMarkedSelection() {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let queued = makeTestFileNode(id: "/selection/queued.txt", name: "queued.txt", size: 40)
        let visible = makeTestFileNode(id: "/selection/visible.txt", name: "visible.txt", size: 80)
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [queued, visible])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [queued, visible]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        #expect(model.addNodesToDiscardPile([queued]))

        model.navigation.select(nodeID: queued.id)
        model.requestMovePrimarySelectionToTrash()

        #expect(model.cleanupConfirmation.selection == nil)
        #expect(model.navigation.selectedNodeIDs == [queued.id])
        #expect(recorder.movedToTrashURLs.isEmpty)
        #expect(model.discardPile.state.nodeIDs == [queued.id])
    }

    @Test
    func testSelectedTrashRejectsMixedSelectionThatIncludesAMark() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let queued = makeTestFileNode(id: "/selection/queued.txt", name: "queued.txt", size: 40)
        let visible = makeTestFileNode(id: "/selection/visible.txt", name: "visible.txt", size: 80)
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [queued, visible])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [queued, visible]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        #expect(model.addNodesToDiscardPile([queued]))

        model.navigation.select(nodeIDs: [queued.id, visible.id], primaryNodeID: visible.id)
        #expect(!model.selectionIsInDiscardPile)
        model.requestMoveSelectedToTrash()

        #expect(model.cleanupConfirmation.selection == nil)
        #expect(model.navigation.selectedNodeIDs == [queued.id, visible.id])
        #expect(model.lastErrorMessage == FileActionError.unsupported.localizedDescription)
        #expect(model.discardPile.state.nodeIDs == [queued.id])
    }

    @Test
    func testDiscardPileBulkRemovalPublishesOnceAndPreservesRemainingOrder() {
        let model = AppModel(dependencies: makeDependencies())
        let first = makeTestFileNode(id: "/selection/first.txt", name: "first.txt")
        let second = makeTestFileNode(id: "/selection/second.txt", name: "second.txt")
        let third = makeTestFileNode(id: "/selection/third.txt", name: "third.txt")
        let root = makeTestDirectoryNode(
            id: "/selection",
            name: "selection",
            children: [first, second, third]
        )
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second, third]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        #expect(model.addNodesToDiscardPile([first, second, third]))

        var publicationCount = 0
        let cancellable = model.objectWillChange.sink {
            publicationCount += 1
        }
        defer { cancellable.cancel() }

        model.discardPile.remove(ids: [first.id, third.id])

        #expect(model.discardPile.state.nodeIDs == [second.id])
        #expect(publicationCount == 1)
    }

    @Test
    func testDiscardPileUndoSurvivesReviewReopeningAndDoesNotTouchFiles() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in
            Issue.record("Replaying marks must not inspect the filesystem")
            return false
        }
        actions.moveToTrash = { _ in
            Issue.record("Replaying marks must not move files")
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(on: model)
        #expect(model.addNodesToDiscardPile([file]))
        model.presentDiscardPileReview()
        model.discardPile.remove(ids: [file.id])
        model.dismissDiscardPileReview()
        model.presentDiscardPileReview()
        #expect(model.canUndoDiscardPileChange)
        model.undoDiscardPileChange()
        #expect(model.discardPile.state.nodeIDs == [file.id])
        #expect(model.canRedoDiscardPileChange)
        model.redoDiscardPileChange()
        #expect(model.discardPile.isEmpty)
    }

    @Test
    func testDiscardPileUndoRestoresChildrenAfterAncestorCollapseAndKeepsSelection() {
        let first = makeTestFileNode(id: "/selection/folder/first", name: "first")
        let second = makeTestFileNode(id: "/selection/folder/second", name: "second")
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [first, second])
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let snapshot = makeTestSnapshot(root: root, store: FileTreeStore(
            root: root, childrenByID: [root.id: [folder], folder.id: [first, second]]
        ))
        let model = AppModel(dependencies: makeDependencies())
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        #expect(model.addNodesToDiscardPile([second, first]))
        #expect(model.addNodesToDiscardPile([folder]))
        #expect(model.discardPile.state.nodeIDs == [folder.id])
        model.undoDiscardPileChange()
        #expect(model.discardPile.state.nodeIDs == [second.id, first.id])
        model.discardPile.clear()
        model.navigation.setFocusedNodeID(folder.id)
        model.navigation.select(nodeIDs: [first.id, second.id], primaryNodeID: first.id)
        model.undoDiscardPileChange()
        #expect(model.discardPile.state.nodeIDs == [second.id, first.id])
        #expect(model.navigation.selectedNodeIDs == [first.id, second.id])
        #expect(model.navigation.focusedNodeID == folder.id)
        model.redoDiscardPileChange()
        #expect(model.discardPile.isEmpty)
    }

    @Test
    func testDiscardPileHistorySurvivesSnapshotChanges() throws {
        let model = AppModel(dependencies: makeDependencies())
        let file = installSelection(on: model)
        #expect(model.addNodesToDiscardPile([file]))
        model.discardPile.clear()
        let existing = try #require(model.scanState.snapshot)
        model.scanState.restoreCompletedSnapshot(try #require(existing.removingNode(id: file.id)))
        #expect(model.canUndoDiscardPileChange)
        model.undoDiscardPileChange()
        #expect(model.discardPile.contents.nodes == [file])
        #expect(model.discardPile.nodeIDsInScan.isEmpty)

        installSelection(on: model)
        #expect(model.canRedoDiscardPileChange)
        model.redoDiscardPileChange()
        #expect(model.discardPile.isEmpty)
    }

    @Test
    func testConfirmedTrashInvalidatesHistoryEvenWhenDiscardPileIsEmpty() async throws {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = { _ in TrashMoveOutcome(.matches) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(on: model)
        model.scanState.selectedTarget = model.scanState.snapshot?.target
        #expect(model.addNodesToDiscardPile([file]))
        model.discardPile.clear()
        #expect(model.canUndoDiscardPileChange)
        #expect(model.requestMoveNodesToTrash([file]))
        #expect(!(model.canUndoDiscardPileChange))
        model.undoDiscardPileChange()
        #expect(model.discardPile.isEmpty)
        model.cleanupConfirmation.cancelSelection()
        #expect(model.canUndoDiscardPileChange)
        #expect(model.requestMoveNodesToTrash([file]))
        model.confirmPendingCleanup(.moveToTrash)
        #expect(!(model.canUndoDiscardPileChange))
        try await waitUntil("trash clears collection history") { model.usageStats.bytesMovedToTrash > 0 }
        #expect(model.discardPile.isEmpty)
        #expect(!(model.discardPile.undoManager.canUndo))
        #expect(!(model.discardPile.undoManager.canRedo))
    }

    @Test
    func testDiscardPileAddDefersLivePathValidationUntilTrashRequest() async {
        let verified = OSAllocatedUnfairLock(initialState: [FileNodeRecord]())
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { node in
            verified.withLock { $0.append(node) }
            return .missingCurrentItem
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(
            on: model,
            file: makeTestFileNode(id: "/selection/file.txt", name: "file.txt", fileIdentity: FileIdentity(device: 1, inode: 1))
        )

        #expect(model.addNodesToDiscardPile([file]))
        #expect(verified.withLock { $0.isEmpty })

        await model.requestDiscardPileCleanup(.moveToTrash)
        #expect(verified.withLock { $0 } == [file])
        #expect(model.cleanupConfirmation.selection?.nodes.isEmpty == true)
        #expect(model.cleanupConfirmation.selection?.discardPileBatch?.unavailable.map(\.node) == [file])
        #expect(model.discardPile.contents.nodes == [file])
    }

    @Test(arguments: [false, true])
    func testDiscardPilePreparationSurvivesScanPublicationAndCancelsOnDismissal(dismissed: Bool) async throws {
        let verifierStarted = OSAllocatedUnfairLock(initialState: false)
        let verifierGate = DispatchSemaphore(value: 0)
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { _ in
            verifierStarted.withLock { $0 = true }
            verifierGate.wait()
            return .matches
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(
            on: model,
            file: makeTestFileNode(id: "/selection/file.txt", name: "file.txt", fileIdentity: FileIdentity(device: 1, inode: 1))
        )
        try #require(model.addNodesToDiscardPile([file]))
        model.presentDiscardPileReview()
        let preparation = Task { await model.requestDiscardPileCleanup(.moveToTrash) }

        do {
            defer { verifierGate.signal() }
            try await waitUntil("discard pile verifier starts") { verifierStarted.withLock { $0 } }
            try #require(model.cleanupConfirmation.isPreparing)
            if dismissed {
                model.dismissDiscardPileReview()
            } else {
                let original = try #require(model.scanState.snapshot)
                let refreshed = makeTestSnapshot(root: original.root, store: original.treeStore)
                model.scanState.restoreCompletedSnapshot(refreshed)
            }
        }

        await preparation.value
        #expect(!model.cleanupConfirmation.isPreparing)
        #expect(model.cleanupConfirmation.selection?.nodes == (dismissed ? nil : [file]))
        #expect(model.discardPile.contents.nodes == [file])
    }

    @Test(arguments: [TrashFlowController.DiscardPileCleanupAction.moveToTrash, .deletePermanently], ["remove", "clear", "undo", "none"])
    func testDiscardPilePreparationAsksOnlyAboutUnchangedMarks(
        action: TrashFlowController.DiscardPileCleanupAction, edit: String
    ) async throws {
        let verifierStarted = OSAllocatedUnfairLock(initialState: false)
        let verifierGate = DispatchSemaphore(value: 0)
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { _ in
            if verifierStarted.withLock({ started in defer { started = true }; return !started }) { verifierGate.wait() }
            return .matches
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        let files = (1...2).map {
            makeTestFileNode(id: "/selection/\($0)", name: "\($0)", fileIdentity: FileIdentity(
                device: 1, inode: UInt64($0), birthTime: Date(timeIntervalSince1970: 1)
            ))
        }
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: files)
        let snapshot = makeTestSnapshot(root: root, store: FileTreeStore(root: root, childrenByID: [root.id: files]))
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        for file in files { try #require(model.addNodesToDiscardPile([file])) }
        let preparation = Task { await model.requestDiscardPileCleanup(action) }

        do {
            defer { verifierGate.signal() }
            try await waitUntil("discard pile verifier starts") { verifierStarted.withLock { $0 } }
            switch edit {
            case "remove": model.discardPile.remove(ids: [files[0].id])
            case "clear": model.discardPile.clear()
            case "undo": model.undoDiscardPileChange()
            default: break
            }
        }

        await preparation.value
        #expect(!model.cleanupConfirmation.isPreparing)
        #expect(model.cleanupConfirmation.selection?.nodes == (edit == "none" ? files : nil))
        #expect(model.lastErrorMessage == nil)
    }

    @Test
    func testDiscardPileMarksBothDraggedFiles() throws {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let first = makeTestFileNode(id: "/selection/first.txt", name: "first.txt")
        let second = makeTestFileNode(id: "/selection/second.txt", name: "second.txt")
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        let session = try #require(model.fileDragController.prepare(nodeIDs: [first.id, second.id]))
        session.begin()
        let drop = try #require(model.fileDragController.acceptDiscardPileDrop())
        let didAdd = model.addNodeIDsToDiscardPile(drop.nodeIDs, snapshotID: drop.snapshotID)
        session.end(operation: .copy)

        #expect(didAdd)
        #expect(model.discardPile.state.nodeIDs == [first.id, second.id])
    }

    @Test
    func testDiscardPileRejectsUnresolvedDroppedNodeIDBatch() throws {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(on: model)
        let snapshotID = model.scanState.snapshot?.id

        let didAdd = model.addNodeIDsToDiscardPile(
            [file.id, "/selection/missing.txt"],
            snapshotID: try #require(snapshotID)
        )

        #expect(!(didAdd))
        #expect(model.discardPile.isEmpty)
        #expect(model.lastErrorMessage == "This item does not support that action.")
    }

    @Test
    func testDiscardPileRejectsNodeIDsFromDifferentSnapshot() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = installSelection(on: model)

        let didAdd = model.addNodeIDsToDiscardPile([file.id], snapshotID: UUID())

        #expect(!(didAdd))
        #expect(model.discardPile.isEmpty)
        #expect(model.lastErrorMessage == "This item does not support that action.")
    }

    @Test(arguments: [false, true])
    func testDiscardPileRejectsStaleChildBeforeReducingSelection(replaced: Bool) {
        let model = AppModel(dependencies: makeDependencies())
        defer { model.cleanup() }
        let stale = makeTestFileNode(
            id: "/selection/folder/child.txt", name: "child.txt", fileIdentity: FileIdentity(device: 1, inode: 1)
        )
        let replacement = makeTestFileNode(
            id: stale.id, name: stale.name, fileIdentity: FileIdentity(device: 1, inode: 2)
        )
        let children = replaced ? [replacement] : []
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: children)
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [folder], folder.id: children])
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: store))

        let didAdd = model.addNodesToDiscardPile([folder, stale])

        #expect(!didAdd)
        #expect(model.discardPile.isEmpty)
        #expect(model.lastErrorMessage == FileActionError.changedSinceScan(path: stale.id).localizedDescription)
    }

    @Test
    func testDiscardPileRejectsUnsupportedNode() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let syntheticNode = FileNodeRecord(
            id: "/selection/system-data",
            url: URL(filePath: "/selection/system-data"),
            name: "System Data",
            isDirectory: false,
            isSymbolicLink: false,
            allocatedSize: 10,
            logicalSize: 10,
            descendantFileCount: 0,
            lastModified: nil,
            isPackage: false,
            isAccessible: true,
            isSelfAccessible: true,
            isSynthetic: true,
            isAutoSummarized: false
        )
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [syntheticNode])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [syntheticNode]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        let didAdd = model.addNodesToDiscardPile([syntheticNode])

        #expect(!(didAdd))
        #expect(model.discardPile.isEmpty)
        #expect(model.lastErrorMessage == "This item does not support that action.")
    }

    @Test(arguments: [false, true])
    func testDiscardPileKeepsOnlyParentRegardlessOfInsertionOrder(parentFirst: Bool) {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let child = makeTestFileNode(id: "/selection/folder/child.txt", name: "child.txt")
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [child])
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder],
                folder.id: [child],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)

        model.addNodesToDiscardPile([parentFirst ? folder : child])
        model.addNodesToDiscardPile([parentFirst ? child : folder])

        #expect(model.discardPile.state.nodeIDs == [folder.id])
    }

    @Test
    func testMarkingKeepsBrowserContentsSelectionAndHistory() throws {
        let model = AppModel(dependencies: makeDependencies())
        let first = makeTestFileNode(id: "/selection/folder/first.txt", name: "first.txt")
        let second = makeTestFileNode(id: "/selection/folder/second.txt", name: "second.txt")
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [first, second])
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let tree = FileTreeStore(root: root, childrenByID: [root.id: [folder], folder.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: tree)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.focus(nodeID: folder.id)
        model.select(nodeIDs: [first.id, second.id], primaryNodeID: first.id)
        let before = model.navigation.browserContent(excluding: model.movingToTrashRootNodeIDs)

        try #require(model.addSelectedNodesToDiscardPile())
        #expect(model.discardPile.nodeIDsInScan == [first.id, second.id])
        try #require(model.addNodesToDiscardPile([folder]))
        #expect(model.discardPile.nodeIDsInScan == [folder.id])
        let after = model.navigation.browserContent(excluding: model.movingToTrashRootNodeIDs)
        #expect(after.nodes.map(\.id) == [first.id, second.id])
        #expect(after.refreshID == before.refreshID)
        #expect(model.navigation.focusedNodeID == folder.id)
        #expect(model.navigation.selectedNodeIDs == [first.id, second.id])
        #expect(model.navigation.selectedNodeID == first.id)
        #expect(model.selectionIsInDiscardPile)

        model.navigateBack()
        #expect(model.navigation.focusedNodeID == root.id)
        model.undoDiscardPileChange()
        model.redoDiscardPileChange()
        model.navigateForward()
        #expect(model.navigation.focusedNodeID == folder.id)
    }

    @Test
    func testSnapshotReplacementPublishesChangedDiscardPileProjection() throws {
        let model = AppModel(dependencies: makeDependencies())
        defer { model.cleanup() }
        model.showFreeSpaceInDiskMaps = true
        let snapshotID = UUID()
        let capacity = VolumeCapacitySnapshot(totalCapacity: 10_000, availableCapacity: 9_000)
        let marked = makeTestFileNode(
            id: "/volume/marked.txt", name: "marked.txt",
            fileIdentity: FileIdentity(device: 1, inode: 1, birthTime: Date(timeIntervalSinceReferenceDate: 1))
        )
        let replacement = makeTestFileNode(
            id: marked.id, name: marked.name,
            fileIdentity: FileIdentity(device: 1, inode: 1, birthTime: Date(timeIntervalSinceReferenceDate: 2))
        )
        func snapshot(containing node: FileNodeRecord) -> ScanSnapshot {
            let root = makeTestDirectoryNode(id: "/volume", name: "Volume", children: [node])
            return ScanSnapshot(
                id: snapshotID,
                target: ScanTarget(url: root.url, kind: .volume),
                treeStore: FileTreeStore(root: root, childrenByID: [root.id: [node]]),
                startedAt: Date(),
                finishedAt: Date(),
                scanWarnings: [],
                isComplete: true,
                volumeCapacity: capacity
            )
        }
        model.scanState.restoreCompletedSnapshot(snapshot(containing: marked))
        try #require(model.addNodesToDiscardPile([marked]))
        try #require(model.discardPile.nodeIDsInScan.contains(marked.id))

        var didPublish = false
        let cancellable = model.objectWillChange.sink { didPublish = true }
        defer { cancellable.cancel() }
        model.scanState.restoreCompletedSnapshot(snapshot(containing: replacement))

        #expect(didPublish)
        #expect(!model.discardPile.nodeIDsInScan.contains(marked.id))

        #expect(model.addNodesToDiscardPile([replacement]))
        #expect(model.discardPile.nodeIDsInScan.contains(replacement.id))
    }

    @Test
    func testDiscardPileReviewSurvivesActiveSnapshotReplacement() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let firstFile = makeTestFileNode(id: "/first/file.txt", name: "file.txt")
        let firstRoot = makeTestDirectoryNode(id: "/first", name: "first", children: [firstFile])
        let firstStore = FileTreeStore(root: firstRoot, childrenByID: [firstRoot.id: [firstFile]])
        let firstSnapshot = makeTestSnapshot(root: firstRoot, store: firstStore)
        model.scanState.restoreCompletedSnapshot(firstSnapshot)
        model.navigation.reconcileAfterSnapshotApplied(firstSnapshot)
        model.addNodesToDiscardPile([firstFile])
        #expect(model.discardPile.nodeIDsInScan == [firstFile.id])

        let secondFile = makeTestFileNode(id: "/second/file.txt", name: "file.txt")
        let secondRoot = makeTestDirectoryNode(id: "/second", name: "second", children: [secondFile])
        let secondStore = FileTreeStore(root: secondRoot, childrenByID: [secondRoot.id: [secondFile]])
        let secondSnapshot = makeTestSnapshot(root: secondRoot, store: secondStore)
        model.scanState.restoreCompletedSnapshot(secondSnapshot)

        #expect(model.discardPile.contents.nodes == [firstFile])
        #expect(model.discardPile.nodeIDsInScan.isEmpty)
    }

    @Test
    func testDiscardPileReviewMoveRequestsResolvedTopLevelNodesAndClearsAfterMove() async throws {
        let recorder = AppModelActionRecorder()
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.moveToTrash = {
            recorder.movedToTrashURLs.append($0.url)
            return TrashMoveOutcome(.matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let child = makeTestFileNode(id: "/selection/folder/child.txt", name: "child.txt")
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [child], fileIdentity: FileIdentity(device: 1, inode: 1))
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder],
                folder.id: [child],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.addNodesToDiscardPile([child])
        model.addNodesToDiscardPile([folder])

        await model.requestDiscardPileCleanup(.moveToTrash)

        #expect(model.cleanupConfirmation.selection?.nodes.map(\.id) == [folder.id])
        #expect(model.discardPile.state.nodeIDs == [folder.id])

        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("confirmed trash action completed") {
            model.usageStats.bytesMovedToTrash > 0 || model.lastErrorMessage != nil
        }

        #expect(recorder.movedToTrashURLs == [folder.url])
        #expect(model.discardPile.isEmpty)
    }

    @Test
    func testDiscardPilePreviewsFrozenCrossLocationBatchAndKeepsFailedSuffix() async throws {
        let first = makeTestFileNode(
            id: "/first/file", name: "file", size: 10, fileIdentity: FileIdentity(device: 1, inode: 1)
        )
        let failed = makeTestFileNode(
            id: "/second/failed", name: "failed", size: 20, fileIdentity: FileIdentity(device: 1, inode: 2)
        )
        let unattempted = makeTestFileNode(
            id: "/second/unattempted", name: "unattempted", size: 30, fileIdentity: FileIdentity(device: 1, inode: 3)
        )
        var attempted: [FileNodeRecord] = []
        var actions = AppSystemActions.inert
        actions.moveToTrash = { node in
            attempted.append(node)
            return TrashMoveOutcome(node == failed ? .mismatch : .matches)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))

        func display(_ rootID: String, nodes: [FileNodeRecord]) {
            let root = makeTestDirectoryNode(id: rootID, name: rootID, children: nodes)
            let tree = FileTreeStore(root: root, childrenByID: [root.id: nodes])
            model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: tree))
        }

        display("/first", nodes: [first])
        try #require(model.addNodesToDiscardPile([first]))
        display("/second", nodes: [failed, unattempted])
        try #require(model.addNodesToDiscardPile([failed, unattempted]))
        #expect(model.discardPile.contents.nodes == [first, failed, unattempted])
        #expect(model.discardPile.nodeIDsInScan == [failed.id, unattempted.id])

        await model.requestDiscardPileCleanup(.moveToTrash)
        try #require(model.cleanupConfirmation.selection?.nodes == [first, failed, unattempted])
        #expect(attempted.isEmpty)

        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("cross-location Trash reports its failed item") { model.lastErrorMessage != nil }
        #expect(attempted == [first, failed])
        #expect(model.discardPile.contents.nodes == [failed, unattempted])
        #expect(model.usageStats.bytesMovedToTrash == first.allocatedSize)
    }

    @Test(arguments: [false, true])
    func testDiscardPileKeepsUnconfirmedCoveredMarks(hasDestination: Bool) async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let parentURL = fixture.appending(path: "parent", directoryHint: .isDirectory)
        let destination = fixture.appending(path: "trash-parent", directoryHint: .isDirectory)
        let rescuedURL = fixture.appending(path: "rescued.txt")
        try manager.createDirectory(at: parentURL, withIntermediateDirectories: false)
        let children = try ["leaves.txt", "stays.txt"].map { name in
            let url = parentURL.appending(path: name)
            try Data([1]).write(to: url)
            return makeTestFileNode(id: url.path, name: name, fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: url))
        }
        let parent = makeTestDirectoryNode(
            id: parentURL.path, name: parentURL.lastPathComponent, children: children,
            fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: parentURL)
        )
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.moveToTrash = { node in
            let verification = try SystemIntegration.moveToTrash(
                node, identityVerifier: SystemIntegration.verifyTrashIdentity,
                trashItem: { try manager.moveItem(at: $0, to: destination) }
            )
            return TrashMoveOutcome(verification, destination: hasDestination ? destination : nil)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }

        let childStore = FileTreeStore(root: parent, childrenByID: [parent.id: children])
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: parent, store: childStore))
        try #require(model.addNodesToDiscardPile(children))
        let root = makeTestDirectoryNode(id: fixture.path, name: fixture.lastPathComponent, children: [parent])
        let parentStore = FileTreeStore(root: root, childrenByID: [root.id: [parent]])
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: parentStore))
        try #require(model.addNodesToDiscardPile([parent]))
        await model.requestDiscardPileCleanup(.moveToTrash)
        try #require(model.cleanupConfirmation.selection?.nodes == [parent])

        try manager.moveItem(at: children[0].url, to: rescuedURL)
        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("trash and scan reconciliation finish") { !model.trashFlow.isMovingFiles }

        #expect(manager.fileExists(atPath: rescuedURL.path))
        #expect(manager.fileExists(atPath: destination.appending(path: children[1].name).path))
        #expect(model.discardPile.state.nodes == (hasDestination ? [children[0]] : children))
    }

    /// A slash and a combining mark after it are one character, but still end a folder's name.
    @Test(arguments: ["sub", "\u{301}sub", "a/\u{301}sub"], [TrashFlowController.DiscardPileCleanupAction.moveToTrash, .deletePermanently])
    func testCleanupCoversMarkInsideMarkedFolder(
        subfolder: String, action: TrashFlowController.DiscardPileCleanupAction
    ) async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let directory = fixture.appending(path: "scanned", directoryHint: .isDirectory)
        let trash = fixture.appending(path: "trash", directoryHint: .isDirectory)
        try manager.createDirectory(at: trash, withIntermediateDirectories: false)
        let folderPath = directory.path + "/folder"
        let childPath = folderPath + "/" + subfolder + "/child.txt"
        try manager.createDirectory(atPath: folderPath + "/" + subfolder, withIntermediateDirectories: true)
        for path in [childPath, directory.path + "/other.txt", directory.path + "/kept.txt"] {
            try Data([1]).write(to: URL(filePath: path))
        }
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = SystemIntegration.verifyTrashIdentity
        actions.inspectContents = { try PermanentDeletion.inspect(at: $0) }
        actions.deletePermanently = PermanentDeletion.remove
        actions.moveToTrash = { node in
            let destination = trash.appending(path: node.name)
            let verification = try SystemIntegration.moveToTrash(
                node, identityVerifier: SystemIntegration.verifyTrashIdentity,
                trashItem: { try manager.moveItem(at: $0, to: destination) }
            )
            return TrashMoveOutcome(verification, destination: destination)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        model.dismissOnboarding()
        func mark(_ path: String, scanning url: URL) async throws {
            let snapshot = try await finishedSnapshot(target: ScanTarget(url: url), options: ScanOptions())
            model.scanState.restoreCompletedSnapshot(snapshot)
            try #require(model.addNodesToDiscardPile([try #require(snapshot.treeStore.node(id: path))]))
        }
        try await mark(folderPath, scanning: directory)
        try await mark(childPath, scanning: URL(filePath: folderPath + "/" + subfolder, directoryHint: .isDirectory))
        try await mark(directory.path + "/other.txt", scanning: directory)
        try #require(model.discardPile.state.marks.count == 3)

        await model.requestDiscardPileCleanup(action)
        let selection = try #require(model.cleanupConfirmation.selection)
        #expect(selection.nodes.map(\.name) == ["folder", "other.txt"])
        #expect(selection.discardPileBatch?.coveredMarks[folderPath]?.map(\.relativePath) == [subfolder + "/child.txt"])
        model.confirmPendingCleanup(action)
        try await waitUntil("the cleanup finishes") { !model.trashFlow.isMovingFiles }

        #expect(model.discardPile.isEmpty)
        #expect(model.lastErrorMessage == nil)
        #expect(try manager.contentsOfDirectory(atPath: directory.path) == ["kept.txt"])
        #expect(try manager.contentsOfDirectory(atPath: trash.path).sorted() == (action == .moveToTrash ? ["folder", "other.txt"] : []))
    }

    @Test
    func testPermanentDeletionConfirmsMarkedBatchAndKeepsUnfinishedMarks() async throws {
        let birthTime = Date(timeIntervalSince1970: 1)
        let rootPath = "/cleanup"
        let first = makeTestFileNode(
            id: rootPath + "/first", name: "first", fileIdentity: FileIdentity(device: 1, inode: 1, birthTime: birthTime)
        )
        let failed = makeTestFileNode(
            id: rootPath + "/failed", name: "failed", fileIdentity: FileIdentity(device: 1, inode: 2, birthTime: birthTime)
        )
        let unattempted = makeTestFileNode(
            id: rootPath + "/unattempted", name: "unattempted", fileIdentity: FileIdentity(device: 1, inode: 3, birthTime: birthTime)
        )
        let nodes = [first, failed, unattempted]
        let root = makeTestDirectoryNode(id: rootPath, name: "cleanup", children: nodes)
        let tree = FileTreeStore(root: root, childrenByID: [root.id: nodes])
        var deleted: [FileNodeRecord.ID] = []
        var actions = AppSystemActions.inert
        actions.moveToTrash = { _ in
            Issue.record("Permanent deletion used the Trash operation.")
            return TrashMoveOutcome(.matches)
        }
        actions.deletePermanently = { node, _, _, _, _ in
            if node.id == failed.id { return .incomplete(error: FileActionError.unsupported) }
            deleted.append(node.id)
            return .removed(coveredMarks: [])
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: tree))
        try #require(model.addNodesToDiscardPile(nodes))
        model.presentDiscardPileReview()

        await model.requestDiscardPileCleanup(.deletePermanently)
        try #require(model.cleanupConfirmation.selection?.nodes == nodes)
        model.cleanupConfirmation.cancelSelection()
        model.confirmPendingCleanup(.deletePermanently)
        #expect(model.presentationCoordinator.activeSheet == .discardPileReview)
        #expect(deleted.isEmpty)
        #expect(model.discardPile.contents.nodes == nodes)

        await model.requestDiscardPileCleanup(.deletePermanently)
        model.confirmPendingCleanup(.moveToTrash)
        #expect(model.cleanupConfirmation.selection?.nodes == nodes)
        #expect(deleted.isEmpty)

        model.confirmPendingCleanup(.deletePermanently)
        #expect(model.presentationCoordinator.activeSheet == nil)
        try await waitUntil("permanent deletion reports the incomplete item") { model.lastErrorMessage != nil }
        #expect(deleted == [first.id])
        #expect(model.discardPile.contents.nodes == [failed, unattempted])
        #expect(model.usageStats.bytesMovedToTrash == 0)
    }

    @Test
    func testPermanentDeletionRequiresCloudConfirmation() async throws {
        let birthTime = Date(timeIntervalSince1970: 1)
        let rootPath = "/Users/alex/Library/CloudStorage/Dropbox"
        let node = makeTestFileNode(
            id: rootPath + "/file.bin", name: "file.bin", fileIdentity: FileIdentity(device: 1, inode: 1, birthTime: birthTime)
        )
        let root = makeTestDirectoryNode(id: rootPath, name: "Dropbox", children: [node])
        let tree = FileTreeStore(root: root, childrenByID: [root.id: [node]])
        var deleted: [FileNodeRecord.ID] = []
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        actions.deletePermanently = { item, _, _, _, _ in
            deleted.append(item.id)
            return .removed(coveredMarks: [])
        }
        let snapshot = makeTestSnapshot(root: root, store: tree)
        let archiveURL = URL(filePath: "/tmp/queued-during-cloud-cleanup.radixscan")
        let archive = SpyScanArchiveService(previewResult: try makeArchivePreview(archiveURL: archiveURL, snapshot: snapshot))
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archive))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(snapshot)
        try #require(model.addNodesToDiscardPile([node]))
        model.confirmPendingCloudFileAction()
        model.presentDiscardPileReview()

        await model.requestDiscardPileCleanup(.deletePermanently)
        model.openScanSnapshotArchive(archiveURL)
        model.confirmPendingCleanup(.deletePermanently)
        #expect(model.cleanupConfirmation.cloudWarning?.kind == .deletePermanently)
        try #require(model.presentationCoordinator.activeDialog == .cloudFileConfirmation)
        #expect(deleted.isEmpty)

        model.confirmPendingCloudFileAction()
        try await waitUntil("cloud file was permanently deleted") { model.discardPile.isEmpty }
        #expect(deleted == [node.id])
        try await waitUntil("queued archive opens after cloud cleanup") { model.snapshots.importPreview?.archiveURL == archiveURL }
    }

    @Test
    func testClosingWindowFinishesConfirmedPermanentDeletion() async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let folderURL = fixture.appending(path: "folder", directoryHint: .isDirectory)
        try manager.createDirectory(at: folderURL.appending(path: "nested"), withIntermediateDirectories: true)
        try Data([1]).write(to: folderURL.appending(path: "nested/file.txt"))
        let folder = makeTestDirectoryNode(
            id: folderURL.path, name: folderURL.lastPathComponent, children: [],
            fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: folderURL)
        )
        let root = makeTestDirectoryNode(id: fixture.path, name: fixture.lastPathComponent, children: [folder])
        let tree = FileTreeStore(root: root, childrenByID: [root.id: [folder]])
        let gate = AsyncStream<Void>.makeStream()
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.inspectContents = { try PermanentDeletion.inspect(at: $0) }
        actions.deletePermanently = { node, url, newestChange, changeCheck, verifyCoveredMarks in
            for await _ in gate.stream {}
            return try await PermanentDeletion.remove(
                node, at: url, unchangedAfter: newestChange, changeCheck: &changeCheck,
                verifiedCoveredMarks: verifyCoveredMarks
            )
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: tree))
        try #require(model.addNodesToDiscardPile([folder]))
        await model.requestDiscardPileCleanup(.deletePermanently)
        model.confirmPendingCleanup(.deletePermanently)
        let deletion = try #require(model.trashFlow.confirmedPermanentDeletion)

        model.suspendMainWindowActivity()
        gate.continuation.finish()
        await deletion.value

        #expect(!manager.fileExists(atPath: folderURL.path))
        #expect(model.discardPile.isEmpty)
    }

    @Test
    func testPermanentDeletionKeepsFolderThatChangedAfterConfirmationWasPrepared() async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let folderURL = fixture.appending(path: "folder", directoryHint: .isDirectory)
        let scannedURL = folderURL.appending(path: "nested/scanned.txt")
        let addedURL = folderURL.appending(path: "nested/added.txt")
        try manager.createDirectory(at: scannedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: scannedURL)
        let folder = makeTestDirectoryNode(
            id: folderURL.path, name: folderURL.lastPathComponent, children: [],
            fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: folderURL)
        )
        let root = makeTestDirectoryNode(id: fixture.path, name: fixture.lastPathComponent, children: [folder])
        let tree = FileTreeStore(root: root, childrenByID: [root.id: [folder]])
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.inspectContents = { try PermanentDeletion.inspect(at: $0) }
        actions.deletePermanently = PermanentDeletion.remove
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: tree))
        try #require(model.addNodesToDiscardPile([folder]))
        await model.requestDiscardPileCleanup(.deletePermanently)
        try #require(model.cleanupConfirmation.selection?.nodes == [folder])

        try Data([2]).write(to: addedURL)
        model.confirmPendingCleanup(.deletePermanently)
        try await waitUntil("permanent deletion finishes") { !model.trashFlow.isMovingFiles }

        #expect(manager.fileExists(atPath: scannedURL.path))
        #expect(manager.fileExists(atPath: addedURL.path))
        #expect(model.discardPile.state.nodeIDs == [folder.id])
        #expect(model.lastErrorMessage == FileActionError.changedAfterConfirmation(path: folder.url.path).localizedDescription)
    }

    @Test
    func testPermanentDeletionFlagsFolderChangedSinceScanAndDeletesItOnceConfirmed() async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let folderURL = fixture.appending(path: "folder", directoryHint: .isDirectory)
        let unchangedURL = fixture.appending(path: "unchanged", directoryHint: .isDirectory)
        try manager.createDirectory(at: folderURL.appending(path: "nested"), withIntermediateDirectories: true)
        try manager.createDirectory(at: unchangedURL, withIntermediateDirectories: false)
        try Data([1]).write(to: folderURL.appending(path: "nested/scanned.txt"))
        let loader = ScanMetadataLoader()
        let folder = makeTestDirectoryNode(
            id: folderURL.path, name: folderURL.lastPathComponent, children: [],
            fileIdentity: try loader.fileSystemIdentity(at: folderURL)
        )
        let unchanged = makeTestDirectoryNode(
            id: unchangedURL.path, name: unchangedURL.lastPathComponent, children: [],
            fileIdentity: try loader.fileSystemIdentity(at: unchangedURL)
        )
        let root = makeTestDirectoryNode(id: fixture.path, name: fixture.lastPathComponent, children: [folder, unchanged])
        let tree = FileTreeStore(root: root, childrenByID: [root.id: [folder, unchanged]])
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.inspectContents = { try PermanentDeletion.inspect(at: $0) }
        actions.deletePermanently = PermanentDeletion.remove
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: tree))
        try #require(model.addNodesToDiscardPile([folder, unchanged]))
        try Data([2]).write(to: folderURL.appending(path: "nested/added.txt"))

        await model.requestDiscardPileCleanup(.deletePermanently)
        let batch = try #require(model.cleanupConfirmation.selection?.discardPileBatch)
        #expect(batch.scanDifferences == [folder.id: .changed])
        model.confirmPendingCleanup(.deletePermanently)
        try await waitUntil("permanent deletion finishes") { !model.trashFlow.isMovingFiles }

        #expect(!manager.fileExists(atPath: folderURL.path))
        #expect(!manager.fileExists(atPath: unchangedURL.path))
        #expect(model.discardPile.isEmpty)
        #expect(model.lastErrorMessage == nil)
    }

    @Test
    func testPermanentDeletionRemovesTwoMarkedHardLinksToOneFile() async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let firstURL = fixture.appending(path: "first")
        let secondURL = fixture.appending(path: "second")
        try Data([1]).write(to: firstURL)
        try manager.linkItem(at: firstURL, to: secondURL)
        let loader = ScanMetadataLoader()
        let links = try [firstURL, secondURL].map { url in
            makeTestFileNode(id: url.path, name: url.lastPathComponent, fileIdentity: try loader.fileSystemIdentity(at: url))
        }
        let root = makeTestDirectoryNode(id: fixture.path, name: fixture.lastPathComponent, children: links)
        let tree = FileTreeStore(root: root, childrenByID: [root.id: links])
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.inspectContents = { try PermanentDeletion.inspect(at: $0) }
        actions.deletePermanently = PermanentDeletion.remove
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(makeTestSnapshot(root: root, store: tree))
        try #require(model.addNodesToDiscardPile(links))

        await model.requestDiscardPileCleanup(.deletePermanently)
        try #require(model.cleanupConfirmation.selection?.nodes == links)
        model.confirmPendingCleanup(.deletePermanently)
        try await waitUntil("permanent deletion finishes") { !model.trashFlow.isMovingFiles }

        #expect(model.lastErrorMessage == nil)
        #expect(!manager.fileExists(atPath: firstURL.path))
        #expect(!manager.fileExists(atPath: secondURL.path))
        #expect(model.discardPile.isEmpty)
    }

    enum CleanupWindowState: CaseIterable {
        case active, closed, backgroundWithScan
    }

    @Test(arguments: CleanupWindowState.allCases)
    func testPartialPermanentDeletionRefreshesSurvivingFolderContents(window: CleanupWindowState) async throws {
        let target = makeTestTarget("/partial-cleanup")
        let folderPath = target.id + "/folder"
        let removed = makeTestFileNode(id: folderPath + "/removed", name: "removed")
        let remaining = makeTestFileNode(id: folderPath + "/remaining", name: "remaining")
        let folderIdentity = FileIdentity(device: 1, inode: 1, birthTime: Date(timeIntervalSince1970: 1))

        func snapshot(children: [FileNodeRecord]) -> ScanSnapshot {
            let folder = makeTestDirectoryNode(
                id: folderPath, name: "folder", children: children, fileIdentity: folderIdentity
            )
            let root = makeTestDirectoryNode(id: target.id, name: target.displayName, children: [folder])
            let store = FileTreeStore(root: root, childrenByID: [root.id: [folder], folder.id: children])
            return makeTestSnapshot(target: target, root: root, store: store)
        }

        let archiveURL = URL(filePath: "/tmp/queued-during-recovery.radixscan")
        let initialSnapshot = snapshot(children: [removed, remaining])
        let archive = SpyScanArchiveService(previewResult: try makeArchivePreview(archiveURL: archiveURL, snapshot: initialSnapshot))
        let scanService = ControlledAppModelScanService()
        var actions = AppSystemActions.inert
        var deletionStarted = false
        let deletion = AsyncStream<Void>.makeStream()
        actions.deletePermanently = { _, _, _, _, _ in
            deletionStarted = true
            if window != .active {
                for await _ in deletion.stream {}
            }
            return .incomplete(error: FileActionError.unsupported)
        }
        let model = AppModel(dependencies: makeDependencies(
            availableRecentIDs: [target.id], systemActions: actions, scanService: scanService, scanArchiveService: archive
        ))
        defer { model.cleanup() }

        model.dismissOnboarding()
        model.startScan(target)
        try await waitUntil("initial scan can publish") { !scanService.requests.isEmpty }
        scanService.yield(.finished(initialSnapshot), scanIndex: 0)
        scanService.finish(scanIndex: 0)
        try await waitUntil("folder is visible with both children") {
            model.scanState.fileTreeStore?.children(of: folderPath).count == 2
        }
        try #require(model.sidebar.activeTargetID == target.id)
        let folder = try #require(model.scanState.fileTreeStore?.node(id: folderPath))
        try #require(model.addNodesToDiscardPile([folder]))
        await model.requestDiscardPileCleanup(.deletePermanently)

        model.confirmPendingCleanup(.deletePermanently)
        if window != .active {
            try await waitUntil { deletionStarted }
            if window == .closed {
                model.suspendMainWindowActivity()
            } else {
                model.rescanEntireScan()
                try await waitUntil { scanService.requests.count == 2 }
                model.suspendBackgroundActivity()
            }
            deletion.continuation.finish()
            try await waitUntil { !model.trashFlow.isMovingFiles }
            if window == .closed {
                #expect(scanService.requests.count == 1)
            } else {
                // A late result from the overlapping scan still contains the deleted file.
                scanService.yield(.finished(initialSnapshot), scanIndex: 1)
                scanService.finish(scanIndex: 1)
                try #require(scanService.requests.count == 2)
            }
            #expect(model.discardPile.state.nodeIDs.contains(folder.id))
            model.resumeMainWindowActivity()
        } else {
            model.openScanSnapshotArchive(archiveURL)
        }

        let refreshIndex = window == .backgroundWithScan ? 2 : 1
        try await waitUntil("refresh can publish after partial deletion") { scanService.requests.count == refreshIndex + 1 }
        try #require(model.presentationCoordinator.activeDialog == .error)
        model.dismissErrorPresentation()
        scanService.yield(.finished(snapshot(children: [remaining])), scanIndex: refreshIndex)
        scanService.finish(scanIndex: refreshIndex)
        try await waitUntil("folder is visible with only its surviving child") {
            model.scanState.fileTreeStore?.children(of: folderPath).map(\.id) == [remaining.id]
        }
        if window == .active {
            try await waitUntil("queued archive opens after refresh") { model.snapshots.importPreview?.archiveURL == archiveURL }
        }
    }

    @Test(arguments: [false, true])
    func testDiscardPileTrashRemovesAliasedRowAndKeepsHardLink(markAlias: Bool) async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let canonicalPath = try #require(fixture.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        let parent = URL(filePath: canonicalPath, directoryHint: .isDirectory)
        let alternateParent = URL(filePath: "/System/Volumes/Data" + canonicalPath, directoryHint: .isDirectory)
        let folder = parent.appending(path: "folder", directoryHint: .isDirectory)
        let alias = alternateParent.appending(path: "folder", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appending(path: "marked.txt")
        let link = folder.appending(path: "keep.txt")
        let moved = fixture.appending(path: "moved.txt")
        try Data([1]).write(to: file)
        try manager.linkItem(at: file, to: link)

        var attempted: [URL] = []
        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.moveToTrash = { node in
            attempted.append(node.url)
            try manager.moveItem(at: node.url, to: moved)
            return TrashMoveOutcome(.matches, destination: moved)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }

        func display(_ parent: URL) throws -> FileNodeRecord {
            let nodes = try [file, link].map { entry in
                let url = parent.appending(path: entry.lastPathComponent)
                return makeTestFileNode(id: url.path, name: url.lastPathComponent,
                                        fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: url))
            }
            let root = makeTestDirectoryNode(id: parent.path, name: parent.lastPathComponent, children: nodes)
            let tree = FileTreeStore(root: root, childrenByID: [root.id: nodes])
            let target = ScanTarget(id: root.id, url: root.url, displayName: root.name, kind: .folder)
            model.scanState.restoreCompletedSnapshot(makeTestSnapshot(target: target, root: root, store: tree))
            return nodes[0]
        }

        let original = try display(folder)
        try #require(model.addNodesToDiscardPile([original]))
        let covered = try display(alias)
        if markAlias { try #require(model.addNodesToDiscardPile([covered])) }
        await model.requestDiscardPileCleanup(.moveToTrash)
        try #require(model.cleanupConfirmation.selection?.nodes == [original])

        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("trash and scan reconciliation finish") { !model.trashFlow.isMovingFiles }

        #expect(attempted == [original.url])
        #expect(!manager.fileExists(atPath: covered.id))
        #expect(model.discardPile.isEmpty)
        #expect(model.scanState.fileTreeStore?.node(id: covered.id) == nil)
        #expect(model.scanState.fileTreeStore?.node(id: alias.appending(path: link.lastPathComponent).path) != nil)
    }

    @Test
    func testDiscardPileTrashRemovesRowAfterCaseOnlyRename() async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let target = ScanTarget(url: fixture)
        let originalURL = target.url.appending(path: "Marked.txt")
        let renamedURL = target.url.appending(path: "marked.txt")
        let stagingURL = target.url.appending(path: "rename-tmp")
        let movedURL = target.url.appending(path: "moved.txt")
        try Data([1]).write(to: originalURL)
        guard manager.fileExists(atPath: renamedURL.path) else { return }

        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.moveToTrash = { node in
            let verification = try SystemIntegration.moveToTrash(
                node, identityVerifier: SystemIntegration.verifyTrashIdentity,
                trashItem: { try manager.moveItem(at: $0, to: movedURL) }
            )
            return TrashMoveOutcome(verification, destination: movedURL)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }

        func scan(for url: URL) async throws -> FileNodeRecord {
            model.scanState.startScan(target, options: ScanOptions())
            try await waitUntil("live scan contains \(url.lastPathComponent)") {
                model.scanState.snapshot?.isComplete == true && model.scanState.fileTreeStore?.node(id: url.path) != nil
            }
            return try #require(model.scanState.fileTreeStore?.node(id: url.path))
        }

        let original = try await scan(for: originalURL)
        try #require(model.addNodesToDiscardPile([original]))
        try manager.moveItem(at: originalURL, to: stagingURL)
        try manager.moveItem(at: stagingURL, to: renamedURL)
        let renamed = try await scan(for: renamedURL)
        await model.requestDiscardPileCleanup(.moveToTrash)
        try #require(model.cleanupConfirmation.selection?.nodes == [original])

        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("trash and scan reconciliation finish") { !model.trashFlow.isMovingFiles }

        #expect(manager.fileExists(atPath: movedURL.path))
        #expect(model.discardPile.isEmpty)
        #expect(model.scanState.fileTreeStore?.node(id: renamed.id) == nil)
    }

    @Test(arguments: [false, true])
    func testDiscardPileTrashClosesScanOfMovedFolderUnderOtherVolumePath(markDataPath: Bool) async throws {
        let fixture = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: fixture) }
        let canonicalPath = try #require(fixture.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        let visibleParent = URL(filePath: canonicalPath, directoryHint: .isDirectory)
        let dataParent = URL(filePath: "/System/Volumes/Data" + canonicalPath, directoryHint: .isDirectory)
        let markParent = markDataPath ? dataParent : visibleParent
        let displayedParent = markDataPath ? visibleParent : dataParent
        let folder = visibleParent.appending(path: "folder", directoryHint: .isDirectory)
        let moved = visibleParent.appending(path: "moved", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)

        var actions = AppSystemActions.inert
        actions.verifyTrashIdentity = { SystemIntegration.verifyTrashIdentity($0) }
        actions.moveToTrash = { node in
            let verification = try SystemIntegration.moveToTrash(
                node, identityVerifier: SystemIntegration.verifyTrashIdentity,
                trashItem: { try manager.moveItem(at: $0, to: moved) }
            )
            return TrashMoveOutcome(verification, destination: moved)
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        defer { model.cleanup() }

        func display(_ root: FileNodeRecord, children: [FileNodeRecord]) {
            let target = ScanTarget(id: root.id, url: root.url, displayName: root.name, kind: .folder)
            let tree = FileTreeStore(root: root, childrenByID: [root.id: children])
            model.scanState.restoreCompletedSnapshot(makeTestSnapshot(target: target, root: root, store: tree))
        }

        func folderNode(in parent: URL) throws -> FileNodeRecord {
            let url = parent.appending(path: folder.lastPathComponent, directoryHint: .isDirectory)
            return makeTestDirectoryNode(id: url.path, name: url.lastPathComponent, children: [],
                                         fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: url))
        }
        let marked = try folderNode(in: markParent)
        display(makeTestDirectoryNode(id: markParent.path, name: markParent.lastPathComponent, children: [marked]), children: [marked])
        try #require(model.addNodesToDiscardPile([marked]))
        let displayed = try folderNode(in: displayedParent)
        display(displayed, children: [])
        await model.requestDiscardPileCleanup(.moveToTrash)

        model.confirmPendingCleanup(.moveToTrash)
        try await waitUntil("trash and scan reconciliation finish") { !model.trashFlow.isMovingFiles }

        #expect(manager.fileExists(atPath: moved.path))
        #expect(model.discardPile.isEmpty)
        #expect(model.scanState.snapshot == nil)
    }

    @Test
    func testDiscardPileKeepsMarksMissingFromCurrentTree() {
        var actions = AppSystemActions.inert
        actions.fileExists = { _ in true }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let first = makeTestFileNode(id: "/selection/first.txt", name: "first.txt")
        let second = makeTestFileNode(id: "/selection/second.txt", name: "second.txt")
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        model.scanState.restoreCompletedSnapshot(snapshot)
        model.navigation.reconcileAfterSnapshotApplied(snapshot)
        model.addNodesToDiscardPile([first, second])
        #expect(model.discardPile.state.nodeIDs == [first.id, second.id])

        let updatedRoot = makeTestDirectoryNode(id: "/selection", name: "selection", children: [first])
        let updatedStore = FileTreeStore(root: updatedRoot, childrenByID: [updatedRoot.id: [first]])
        let updatedSnapshot = ScanSnapshot(
            id: snapshot.id,
            target: snapshot.target,
            treeStore: updatedStore,
            startedAt: snapshot.startedAt,
            finishedAt: snapshot.finishedAt,
            scanWarnings: snapshot.scanWarnings,
            isComplete: snapshot.isComplete,
            scanOptions: snapshot.scanOptions,
            source: snapshot.source
        )
        model.scanState.restoreCompletedSnapshot(updatedSnapshot)

        #expect(model.discardPile.contents.nodes == [first, second])
    }

    @Test
    func testFullDiskAccessFailureUsesInjectedActionResult() {
        var actions = AppSystemActions.inert
        actions.prepareAndOpenFullDiskAccessSettings = { false }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))

        model.prepareAndOpenFullDiskAccessSettings()

        #expect(model.lastErrorMessage == "Radix could not open Full Disk Access settings.")
    }

    @Test
    func testFullDiskAccessStatusCanRefreshThroughInjectedProbe() async throws {
        var statuses: [FullDiskAccessStatus] = [.notGranted, .granted]
        var actions = AppSystemActions.inert
        actions.fullDiskAccessStatus = {
            statuses.removeFirst()
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))

        try await waitUntil("full disk access becomes notGranted") {
            model.fullDiskAccessStatus == .notGranted
        }
        #expect(model.fullDiskAccessStatus == .notGranted)

        model.refreshFullDiskAccessStatus()

        try await waitUntil("full disk access becomes granted") {
            model.fullDiskAccessStatus == .granted
        }
        #expect(model.fullDiskAccessStatus == .granted)
    }

    @Test
    func testFullDiskAccessRefreshIgnoresSupersededProbe() async throws {
        let oldProbe = AsyncValueProbe<FullDiskAccessStatus>()
        var callCount = 0
        var oldProbeReturned = false
        var actions = AppSystemActions.inert
        actions.fullDiskAccessStatus = {
            callCount += 1
            if callCount == 1 {
                let status = await oldProbe.wait()
                oldProbeReturned = true
                return status
            }
            return .granted
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        #expect(model.fullDiskAccessStatus == .unknown)
        try await waitUntil("initial permission probe starts") { await oldProbe.isWaiting }

        model.refreshFullDiskAccessStatus()
        try await waitUntil("latest permission probe applies") { model.fullDiskAccessStatus == .granted }
        await oldProbe.resume(returning: .notGranted)
        try await waitUntil("superseded permission probe returns") { oldProbeReturned }

        #expect(model.fullDiskAccessStatus == .granted)
    }

    @Test
    func testAsyncCapacityDescriptionsDoNotDelayAvailableTargets() async throws {
        let probe = AsyncValueProbe<[String: String]>()
        let loadedTarget = makeTestTarget("/Volumes/async-loaded", kind: .volume)
        var actions = AppSystemActions.inert
        actions.defaultTargets = {
            [loadedTarget]
        }
        actions.targetCapacityDescriptions = {
            await probe.wait()
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))

        #expect(model.availableTargets == [loadedTarget])
        #expect(model.sidebar.smartTargetRows.first?.subtitle == loadedTarget.id)

        try await waitUntil("async capacity description refresh starts") {
            await probe.isWaiting
        }

        await probe.resume(returning: [loadedTarget.id: "1 GB free of 2 GB"])

        try await waitUntil("async capacity descriptions apply") {
            model.sidebar.smartTargetRows.first?.subtitle == "1 GB free of 2 GB"
        }
    }

    @Test
    func testMountedVolumeRefreshUpdatesTrashSafetyPolicy() async throws {
        let mountedVolumeURL = URL(filePath: "/Volumes/Injected", directoryHint: .isDirectory)
        let mountedVolumeNode = makeTestDirectoryNode(id: mountedVolumeURL.path, name: "Injected", children: [])
        let mountedVolumeEvents = PassthroughSubject<Void, Never>()
        var protectsMountedVolume = false
        var actions = AppSystemActions.inert
        actions.defaultTargets = { [] }
        actions.trashSafetyPolicy = {
            TrashSafetyPolicy(
                homeDirectory: URL(filePath: "/Users/example", directoryHint: .isDirectory),
                mountedVolumeURLs: protectsMountedVolume ? [mountedVolumeURL] : [],
                firmlinkEntries: []
            )
        }
        actions.mountedVolumeEvents = {
            mountedVolumeEvents.eraseToAnyPublisher()
        }

        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        #expect(mountedVolumeNode.supportsMoveToTrash(activeTarget: nil, trashSafetyPolicy: model.scanState.trashSafetyPolicy))

        protectsMountedVolume = true
        mountedVolumeEvents.send(())

        try await waitUntil("trash safety policy refresh") {
            !mountedVolumeNode.supportsMoveToTrash(activeTarget: nil, trashSafetyPolicy: model.scanState.trashSafetyPolicy)
        }
    }

    @Test
    func testCleanupCancelsAsyncCapacityDescriptionRefresh() async throws {
        let probe = AsyncValueProbe<[String: String]>()
        let loadedTarget = makeTestTarget("/Volumes/async-loaded", kind: .volume)
        var actions = AppSystemActions.inert
        actions.defaultTargets = {
            [loadedTarget]
        }
        actions.targetCapacityDescriptions = {
            await probe.wait()
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))

        try await waitUntil("async capacity description refresh starts") {
            await probe.isWaiting
        }
        let refreshTask = try #require(model.targetCapacityDescriptionsRefreshTask)

        model.cleanup()
        await probe.resume(returning: [loadedTarget.id: "1 GB free of 2 GB"])

        await refreshTask.value

        #expect(model.availableTargets == [loadedTarget])
        #expect(model.sidebar.smartTargetRows.first?.subtitle == loadedTarget.id)
    }

    @Test
    func testImportScanSnapshotRestoresReadOnlyImportedSnapshot() async throws {
        let archiveURL = URL(filePath: "/tmp/imported.radixscan", directoryHint: .isDirectory)
        let file = makeTestFileNode(id: "/imported/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/imported", name: "imported", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let importedSnapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "imported", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true,
            source: .imported(
                ImportedSnapshotContext(
                    sourceURL: archiveURL,
                    pathMode: .absolute,
                    liveActionCapability: .pathValidation
                ))
        )
        let manifest = try ScanArchiveDocument(
            exportedAt: Date(timeIntervalSince1970: 3),
            appVersion: "Tests",
            snapshot: importedSnapshot,
            pathMode: .absolute,
            sections: ScanArchiveSections(
                nodes: "nodes.jsonl",
                topology: "topology.json",
                warnings: "warnings.json",
                stats: "stats.json"
            ),
            nodeChecksum: "checksum",
            formatVersion: 4
        )
        let archiveService = SpyScanArchiveService(
            previewResult: ScanArchivePreview(
                archiveURL: archiveURL,
                archiveSize: 1,
                manifest: manifest,
                stats: ScanArchiveStatsV1(store.aggregateStats)
            ),
            importResult: ScanArchiveImportResult(
                archiveURL: archiveURL,
                snapshot: importedSnapshot,
                manifest: manifest
            )
        )
        var actions = AppSystemActions.inert
        actions.presentScanPanel = { _, _, complete in complete(archiveURL) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))

        model.presentScanPanel(.snapshot, from: nil)

        try await waitUntil("import preview presented") {
            model.snapshots.importPreview?.archiveURL == archiveURL
        }

        let previewedURLs = await archiveService.previewedURLsSnapshot()
        #expect(previewedURLs == [archiveURL])
        let importedURLsBeforeConfirm = await archiveService.importedURLsSnapshot()
        #expect(importedURLsBeforeConfirm.isEmpty)
        #expect(model.scanState.snapshot == nil)

        model.snapshots.confirmImport()

        try await waitUntil("imported snapshot restored") {
            model.scanState.snapshot?.id == importedSnapshot.id
        }

        let importedURLs = await archiveService.importedURLsSnapshot()
        #expect(importedURLs == [archiveURL])
        #expect(model.snapshots.importPreview == nil)
        #expect(model.scanState.selectedTarget == importedSnapshot.target)
        #expect(model.scanState.completedScanSnapshot == nil)
        #expect(!(model.scanState.snapshotSource.allowsFileMutation))
        #expect(model.navigation.focusedNodeID == importedSnapshot.root.id)

        model.select(nodeID: file.id)
        model.requestMoveSelectedToTrash()
        #expect(model.cleanupConfirmation.selection == nil)
        #expect(model.lastErrorMessage == "Imported snapshots are read-only.")
    }

    @Test
    func testImportPreviewDisablesStartingAnotherImport() async throws {
        let archiveURL = URL(filePath: "/tmp/import-preview.radixscan", directoryHint: .isDirectory)
        let file = makeTestFileNode(id: "/import-preview/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/import-preview", name: "import-preview", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let importedSnapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "import-preview", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true,
            source: .imported(
                ImportedSnapshotContext(
                    sourceURL: archiveURL,
                    pathMode: .absolute,
                    liveActionCapability: .pathValidation
                ))
        )
        let manifest = try ScanArchiveDocument(
            exportedAt: Date(timeIntervalSince1970: 3),
            appVersion: "Tests",
            snapshot: importedSnapshot,
            pathMode: .absolute,
            sections: ScanArchiveSections(
                nodes: "nodes.jsonl",
                topology: "topology.json",
                warnings: "warnings.json",
                stats: "stats.json"
            ),
            nodeChecksum: "checksum",
            formatVersion: 4
        )
        let archiveService = SpyScanArchiveService(
            previewResult: ScanArchivePreview(
                archiveURL: archiveURL,
                archiveSize: 1,
                manifest: manifest,
                stats: ScanArchiveStatsV1(store.aggregateStats)
            )
        )
        var actions = AppSystemActions.inert
        actions.presentScanPanel = { _, _, complete in complete(archiveURL) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))

        model.presentScanPanel(.snapshot, from: nil)
        try await waitUntil("import preview presented") {
            model.snapshots.importPreview?.archiveURL == archiveURL
        }

        #expect(!(model.canImportScanSnapshot))

        model.snapshots.cancelImport()

        #expect(model.canImportScanSnapshot)
    }

    @Test
    func testReplacedSnapshotFileIsNotImported() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let other = makeComparisonSnapshot(rootPath: "/wrong", fileSize: 99, sourceURL: fixture.urls[0])
        let model = AppModel(dependencies: makeDependencies(
            scanArchiveService: fixture.makeService(replacingImports: [fixture.urls[0]: other])
        ))
        model.importScanSnapshot(from: fixture.urls[0])
        try await waitUntil("preview is shown") { model.snapshots.importPreview != nil }
        model.snapshots.confirmImport()

        try await waitUntil("the file is refused") { model.lastErrorMessage != nil }
        #expect(model.lastErrorMessage == "“comparison-0.radixscan” is a different scan now. Open it again.")
        #expect(model.scanState.snapshot == nil)
    }

    /// Cancels when the snapshot is about to replace the scan on screen.
    @Test
    func testImportCancelledAtTheLastMomentDoesNotOpen() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let savedSnapshots = TestSavedSnapshotPersistence()
        let model = AppModel(dependencies: makeDependencies(
            savedSnapshots: savedSnapshots, scanArchiveService: fixture.makeService()
        ))
        model.importScanSnapshot(from: fixture.urls[0])
        try await waitUntil("preview is shown") { model.snapshots.importPreview != nil }
        try await waitUntil("reading the preview ends") { !model.archiveWorkflow.isRunning }
        model.snapshots.confirmImport()

        withObservationTracking { _ = model.archiveWorkflow.operation?.message } onChange: {
            Task { @MainActor in
                // The app is busy until the short pause before opening is over.
                usleep(50_000)
                #expect(model.archiveWorkflow.operation?.message == "Opening snapshot")
                model.archiveWorkflow.cancel()
            }
        }
        try await waitUntil("import is cancelled") { !model.archiveWorkflow.isRunning }
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.scanState.snapshot == nil)
        #expect(savedSnapshots.paths.isEmpty)
    }

    @Test
    func testImportScanSnapshotDefersWideRootTableMaterializationUntilAfterSnapshotPublish() async throws {
        let archiveURL = URL(filePath: "/tmp/wide-imported.radixscan", directoryHint: .isDirectory)
        let childCount = 20_000
        let children = (0..<childCount).map { index in
            makeTestFileNode(
                id: "/wide-imported/file-\(String(format: "%05d", index)).txt",
                name: "file-\(String(format: "%05d", index)).txt",
                size: Int64(childCount - index)
            )
        }
        let root = makeTestDirectoryNode(id: "/wide-imported", name: "wide-imported", children: children)
        let store = FileTreeStore(root: root, childrenByID: [root.id: children])
        let importedSnapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "wide-imported", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true,
            source: .imported(
                ImportedSnapshotContext(
                    sourceURL: archiveURL,
                    pathMode: .absolute,
                    liveActionCapability: .pathValidation
                ))
        )
        let manifest = try ScanArchiveDocument(
            exportedAt: Date(timeIntervalSince1970: 3),
            appVersion: "Tests",
            snapshot: importedSnapshot,
            pathMode: .absolute,
            sections: ScanArchiveSections(
                nodes: "nodes.jsonl",
                topology: "topology.json",
                warnings: "warnings.json",
                stats: "stats.json"
            ),
            nodeChecksum: "checksum",
            formatVersion: 4
        )
        let archiveService = SpyScanArchiveService(
            previewResult: ScanArchivePreview(
                archiveURL: archiveURL,
                archiveSize: 1,
                manifest: manifest,
                stats: ScanArchiveStatsV1(store.aggregateStats)
            ),
            importResult: ScanArchiveImportResult(
                archiveURL: archiveURL,
                snapshot: importedSnapshot,
                manifest: manifest
            )
        )
        var actions = AppSystemActions.inert
        actions.presentScanPanel = { _, _, complete in complete(archiveURL) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))
        var tableNodeCountAtSnapshotPublish: Int?
        let snapshotCancellable = model.scanState.$snapshot.sink { snapshot in
            guard snapshot?.id == importedSnapshot.id else { return }
            tableNodeCountAtSnapshotPublish = model.navigation.tableNodes.count
        }

        model.presentScanPanel(.snapshot, from: nil)
        try await waitUntil("wide import preview presented") {
            model.snapshots.importPreview?.archiveURL == archiveURL
        }

        model.snapshots.confirmImport()
        try await waitUntil("wide imported snapshot restored") {
            model.scanState.snapshot?.id == importedSnapshot.id
        }

        #expect(tableNodeCountAtSnapshotPublish == 0)
        #expect(model.navigation.focusedNodeID == root.id)

        try await waitUntil("wide imported table materialized") {
            model.navigation.tableNodes.count == childCount
        }

        withExtendedLifetime(snapshotCancellable) {}
    }

    @Test
    func testURLImportWhileScanningShowsError() async throws {
        let scanService = NeverFinishingScanService()
        let model = AppModel(dependencies: makeDependencies(scanService: scanService))
        let scanTarget = ScanTarget(
            id: "/active-scan",
            url: URL(filePath: "/active-scan", directoryHint: .isDirectory),
            displayName: "active-scan",
            kind: .folder
        )

        model.startScan(scanTarget)
        try await waitUntil("scan started") {
            model.scanState.isScanning
        }

        model.importScanSnapshot(from: URL(filePath: "/tmp/opened.radixscan", directoryHint: .isDirectory))

        #expect(model.lastErrorMessage == "Stop the current scan before importing a snapshot.")
    }

    @Test
    func testAutosavePreservesSnapshotsFromFullScanAndRescanWithSameTimestamp() async throws {
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let scanService = ControlledAppModelScanService()
        let savedSnapshots = TestSavedSnapshotPersistence()
        let model = AppModel(dependencies: makeDependencies(savedSnapshots: savedSnapshots, scanService: scanService))
        model.snapshotAutosaveFolder = folder
        let first = makeComparisonSnapshot(rootPath: "/autosave", fileSize: 42)
        let second = makeComparisonSnapshot(rootPath: "/autosave", fileSize: 100)
        model.startScan(first.target)
        try await waitUntil("full scan started") { scanService.requests.count == 1 }
        scanService.yield(.finished(first), scanIndex: 0)
        scanService.finish(scanIndex: 0)
        try await waitUntil("first result displayed") { model.scanState.snapshot?.id == first.id }
        model.rescanEntireScan()
        try await waitUntil("full rescan started") { scanService.requests.count == 2 }
        scanService.yield(.finished(second), scanIndex: 1)
        scanService.finish(scanIndex: 1)

        try await waitUntil("both scans saved") { savedSnapshots.paths.count == 2 }
        let archives = savedSnapshots.paths.map { URL(filePath: $0) }
        try await waitUntil("saving is confirmed") {
            archives.contains { $0.path == model.snapshots.exportConfirmation?.archiveURL.path }
        }
        let archiveNames = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(archiveNames.sorted() == archives.map(\.lastPathComponent).sorted())
        var sizes: [Int64] = []
        for url in archives {
            let result = try await ScanArchiveService().importSnapshot(from: url)
            sizes.append(result.snapshot.root.allocatedSize)
        }
        #expect(sizes.sorted() == [42, 100])
    }

    @Test
    func testOldConfirmationDoesNotDismissANewerOne() async throws {
        let model = AppModel(dependencies: makeDependencies(scanArchiveService: SpyScanArchiveService()))
        let waits = [AsyncValueProbe<Void>(), AsyncValueProbe<Void>()]
        let scan = makeComparisonSnapshot(rootPath: "/autosave", fileSize: 42)
        for (index, wait) in waits.enumerated() {
            model.snapshots.waitToDismissConfirmation = { await wait.wait() }
            model.snapshots.autosave(scan, in: URL(filePath: "/tmp/\(index)"))
            try await waitUntil("confirmation is shown") { await wait.isWaiting }
        }

        await waits[0].resume(returning: ())
        for _ in 0..<20 { await Task.yield() }
        #expect(model.snapshots.exportConfirmation?.archiveURL.deletingLastPathComponent().path == "/tmp/1")
        await waits[1].resume(returning: ())
        try await waitUntil("confirmation goes away") { model.snapshots.exportConfirmation == nil }
    }

    @Test
    func testVolumeOnlyAutosaveSkipsFoldersAndSavesVolumeScans() async throws {
        let scanner = ControlledAppModelScanService()
        let archive = SpyScanArchiveService()
        var preferences = AppPreferences.defaults
        preferences.scan.snapshotAutosaveFolder = FileManager.default.temporaryDirectory
        preferences.scan.autosaveVolumesOnly = true
        let model = AppModel(dependencies: makeDependencies(
            preferences: SpyAppPreferencesStore(preferences: preferences),
            scanService: scanner,
            scanArchiveService: archive
        ))
        let folder = makeComparisonSnapshot(rootPath: "/Volumes/Backup/Photos", fileSize: 42)
        let volume = makeComparisonSnapshot(rootPath: "/Volumes/Backup", fileSize: 100, targetKind: .volume)
        for (index, snapshot) in [folder, volume].enumerated() {
            model.startScan(snapshot.target)
            try await waitUntil("scan started") { scanner.requests.count == index + 1 }
            scanner.yield(.finished(snapshot), scanIndex: index)
            scanner.finish(scanIndex: index)
            try await waitUntil("scan displayed") { model.scanState.snapshot?.id == snapshot.id }
        }

        try await waitUntil("volume archived") { await archive.exportRequests.contains { $0.snapshotID == volume.id } }
        #expect(await archive.exportRequests.map(\.snapshotID) == [volume.id])
    }

    @Test
    func testUnavailableAutosaveFolderReportsErrorAndKeepsScanAvailable() async throws {
        let scanner = ControlledAppModelScanService()
        let model = AppModel(dependencies: makeDependencies(scanService: scanner))
        let missingFolder = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        model.snapshotAutosaveFolder = missingFolder
        let snapshot = makeComparisonSnapshot(rootPath: "/autosave", fileSize: 42)
        model.startScan(snapshot.target)
        try await waitUntil("scan started") { scanner.requests.count == 1 }
        scanner.yield(.finished(snapshot), scanIndex: 0)
        scanner.finish(scanIndex: 0)

        try await waitUntil("autosave error presented") { model.lastErrorMessage != nil }
        let message = try #require(model.lastErrorMessage)
        #expect(message.contains(missingFolder.path))
        #expect(!message.contains(".tmp"))
        #expect(model.snapshots.exportConfirmation == nil)
        #expect(model.scanState.snapshot?.id == snapshot.id)
        #expect(model.canExportCurrentScan)
    }

    @Test
    func testExportCurrentScanUsesInjectedPanelAndArchiveService() async throws {
        let archiveURL = URL(filePath: "/tmp/export.radixscan", directoryHint: .isDirectory)
        let archiveService = SpyScanArchiveService()
        let recorder = AppModelActionRecorder()
        var requestedDefaultFileNames: [String] = []
        var actions = AppSystemActions.inert
        actions.presentExportScanPanel = { defaultFileName in
            requestedDefaultFileNames.append(defaultFileName)
            return archiveURL
        }
        actions.reveal = { recorder.revealedURLs.append(contentsOf: $0) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))
        let file = makeTestFileNode(id: "/export/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/export", name: "Export", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let snapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "Export", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true
        )
        model.scanState.restoreCompletedSnapshot(snapshot)

        model.exportCurrentScan()

        try await waitUntil("export requested") {
            await !archiveService.exportRequestsSnapshot().isEmpty
        }

        let exportRequests = await archiveService.exportRequestsSnapshot()
        #expect(exportRequests.map(\.snapshotID) == [snapshot.id])
        #expect(exportRequests.map(\.destinationURL) == [archiveURL])
        #expect(exportRequests.map(\.pathMode) == [.absolute])
        #expect(requestedDefaultFileNames.count == 1)
        #expect(requestedDefaultFileNames[0].hasPrefix("Export "))
        #expect(!(requestedDefaultFileNames[0].hasSuffix(".radixscan")))
        #expect(model.lastErrorMessage == nil)
        try await waitUntil("export confirmation presented") {
            model.snapshots.exportConfirmation?.archiveURL == archiveURL
        }

        model.snapshots.revealExportedSnapshotInFinder()

        #expect(recorder.revealedURLs == [archiveURL])
        #expect(model.snapshots.exportConfirmation == nil)
    }

    @Test
    func testSupersededExportPanelCannotClearOrOutliveRestartedRequest() async throws {
        let staleURL = URL(filePath: "/tmp/stale-export.radixscan", directoryHint: .isDirectory)
        let currentURL = URL(filePath: "/tmp/current-export.radixscan", directoryHint: .isDirectory)
        let firstPanel = AsyncValueProbe<URL?>()
        let secondPanel = AsyncValueProbe<URL?>()
        let archiveService = SpyScanArchiveService()
        var panelRequestCount = 0
        var actions = AppSystemActions.inert
        actions.presentExportScanPanel = { _ in
            panelRequestCount += 1
            return await (panelRequestCount == 1 ? firstPanel : secondPanel).wait()
        }
        let model = AppModel(
            dependencies: makeDependencies(
                systemActions: actions,
                scanArchiveService: archiveService
            ))
        let file = makeTestFileNode(id: "/export-race/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/export-race", name: "Export Race", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        model.scanState.restoreCompletedSnapshot(
            ScanSnapshot(
                target: ScanTarget(id: root.id, url: root.url, displayName: "Export Race", kind: .folder),
                treeStore: store,
                startedAt: Date(timeIntervalSince1970: 1),
                finishedAt: Date(timeIntervalSince1970: 2),
                scanWarnings: [],
                isComplete: true
            ))

        model.exportCurrentScan()
        try await waitUntil("first export panel") {
            await firstPanel.isWaiting
        }
        let firstPanelTask = try #require(model.snapshots.exportPanelTask)
        model.cleanup()
        model.exportCurrentScan()
        try await waitUntil("second export panel") {
            await secondPanel.isWaiting
        }
        let secondPanelTask = try #require(model.snapshots.exportPanelTask)

        await firstPanel.resume(returning: staleURL)
        await firstPanelTask.value
        #expect(model.snapshots.isExportPanelPresented)

        model.cleanup()
        await secondPanel.resume(returning: currentURL)
        await secondPanelTask.value

        #expect(!(model.snapshots.isExportPanelPresented))
        let exportRequests = await archiveService.exportRequestsSnapshot()
        #expect(exportRequests.isEmpty)
    }

    @Test
    func testExportFailureUsesExportSpecificAlertTitle() async throws {
        let archiveURL = URL(filePath: "/tmp/export.invalid", directoryHint: .isDirectory)
        var actions = AppSystemActions.inert
        actions.presentExportScanPanel = { _ in archiveURL }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        let file = makeTestFileNode(id: "/failed-export/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/failed-export", name: "Failed Export", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let snapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "Failed Export", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true
        )
        model.scanState.restoreCompletedSnapshot(snapshot)

        model.exportCurrentScan()

        try await waitUntil("export failure presented") {
            model.lastErrorMessage != nil
        }

        #expect(model.errorAlertTitle == "Export Failed")
        #expect(model.snapshots.exportConfirmation == nil)
    }

    @Test
    func testExportShowsCancellableArchiveOperationWithoutClearingSnapshot() async throws {
        let archiveURL = URL(filePath: "/tmp/export-blocked.radixscan", directoryHint: .isDirectory)
        let exportProbe = AsyncValueProbe<Void>()
        let archiveService = SpyScanArchiveService(exportWaitProbe: exportProbe)
        var actions = AppSystemActions.inert
        actions.presentExportScanPanel = { _ in archiveURL }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))
        let file = makeTestFileNode(id: "/export-blocked/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/export-blocked", name: "Export", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let snapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "Export", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true
        )
        model.scanState.restoreCompletedSnapshot(snapshot)

        model.exportCurrentScan()

        try await waitUntil("export operation visible") {
            model.archiveWorkflow.operation?.kind == .export
        }

        #expect(!(model.canExportCurrentScan))
        #expect(!(model.canImportScanSnapshot))
        #expect(model.scanState.snapshot?.id == snapshot.id)

        try await waitUntil("export request waiting") {
            await exportProbe.isWaiting
        }
        await exportProbe.resume(returning: ())

        try await waitUntil("export operation cleared") {
            model.archiveWorkflow.operation == nil
        }
    }

    @Test
    func testCancelArchiveOperationCancelsExportWork() async throws {
        let archiveURL = URL(filePath: "/tmp/export-cancelled.radixscan", directoryHint: .isDirectory)
        let exportProbe = AsyncValueProbe<Void>()
        let archiveService = SpyScanArchiveService(exportWaitProbe: exportProbe)
        var actions = AppSystemActions.inert
        actions.presentExportScanPanel = { _ in archiveURL }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))
        let file = makeTestFileNode(id: "/export-cancelled/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/export-cancelled", name: "Export", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let snapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "Export", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true
        )
        model.scanState.restoreCompletedSnapshot(snapshot)

        model.exportCurrentScan()
        try await waitUntil("export request waiting") {
            await exportProbe.isWaiting
        }

        model.archiveWorkflow.cancel()
        await exportProbe.resume(returning: ())

        try await waitUntil("export cancellation recorded") {
            await archiveService.exportCancellationStatesSnapshot().count == 1
        }
        let states = await archiveService.exportCancellationStatesSnapshot()
        #expect(states == [true])
    }

    @Test
    func testCancelArchiveOperationCancelsImportPreviewWork() async throws {
        let archiveURL = URL(filePath: "/tmp/preview-cancelled.radixscan", directoryHint: .isDirectory)
        let previewProbe = AsyncValueProbe<Void>()
        let archiveService = SpyScanArchiveService(previewWaitProbe: previewProbe)
        var actions = AppSystemActions.inert
        actions.presentScanPanel = { _, _, complete in complete(archiveURL) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))

        model.presentScanPanel(.snapshot, from: nil)
        try await waitUntil("preview request waiting") {
            await previewProbe.isWaiting
        }

        model.archiveWorkflow.cancel()
        await previewProbe.resume(returning: ())

        try await waitUntil("preview cancellation recorded") {
            await archiveService.previewCancellationStatesSnapshot().count == 1
        }
        let states = await archiveService.previewCancellationStatesSnapshot()
        #expect(states == [true])
        #expect(model.snapshots.importPreview == nil)
    }

    @Test
    func testDocumentOpenWaitsUntilOnboardingDismissesBeforeReadingArchive() async throws {
        let archiveURL = URL(filePath: "/tmp/onboarding-open.radixscan", directoryHint: .isDirectory)
        let previewProbe = AsyncValueProbe<Void>()
        let archiveService = SpyScanArchiveService(previewWaitProbe: previewProbe)
        let model = AppModel(dependencies: makeDependencies(scanArchiveService: archiveService))

        #expect(model.showsOnboarding)
        #expect(model.presentationCoordinator.activeSheet == .onboarding)

        model.openScanSnapshotArchive(archiveURL)

        let previewStartedDuringOnboarding = await previewProbe.isWaiting
        #expect(!(previewStartedDuringOnboarding))
        #expect(model.presentationCoordinator.activeSheet == .onboarding)

        model.dismissOnboarding()
        try await waitUntil("queued document open starts after onboarding") {
            await previewProbe.isWaiting
        }

        model.archiveWorkflow.cancel()
        await previewProbe.resume(returning: ())
    }

    @Test
    func testDocumentOpensDuringPermanentDeletionPreviewInOrder() async throws {
        let firstURL = URL(filePath: "/tmp/first-during-delete.radixscan", directoryHint: .isDirectory)
        let secondURL = URL(filePath: "/tmp/second-during-delete.radixscan", directoryHint: .isDirectory)
        let deletion = AsyncStream<Void>.makeStream()
        var deletionStarted = false
        var actions = AppSystemActions.inert
        actions.deletePermanently = { _, _, _, _, _ in
            deletionStarted = true
            for await _ in deletion.stream { break }
            return .removed(coveredMarks: [])
        }
        let file = makeTestFileNode(
            id: "/selection/file.txt", name: "file.txt",
            fileIdentity: FileIdentity(device: 1, inode: 1, birthTime: Date(timeIntervalSince1970: 1))
        )
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let archiveService = SpyScanArchiveService(previewResultsByURL: [
            firstURL: try makeArchivePreview(archiveURL: firstURL, snapshot: snapshot),
            secondURL: try makeArchivePreview(archiveURL: secondURL, snapshot: snapshot),
        ])
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))
        defer {
            deletion.continuation.finish()
            model.cleanup()
        }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(snapshot)
        try #require(model.addNodesToDiscardPile([file]))
        await model.requestDiscardPileCleanup(.deletePermanently)
        model.confirmPendingCleanup(.deletePermanently)
        try await waitUntil("permanent deletion starts") { deletionStarted }

        model.openScanSnapshotArchive(firstURL)
        model.openScanSnapshotArchive(secondURL)
        #expect(await archiveService.previewedURLsSnapshot().isEmpty)
        deletion.continuation.finish()

        try await waitUntil("an archive preview appears after deletion") { model.snapshots.importPreview != nil }
        try #require(model.snapshots.importPreview?.archiveURL == firstURL)
        #expect(await archiveService.previewedURLsSnapshot() == [firstURL])
        model.snapshots.cancelImport()

        try await waitUntil("the second archive preview appears") { model.snapshots.importPreview?.archiveURL == secondURL }
        #expect(await archiveService.previewedURLsSnapshot() == [firstURL, secondURL])
    }

    @Test
    func testCancelArchiveOperationCancelsImportWork() async throws {
        let archiveURL = URL(filePath: "/tmp/import-cancelled.radixscan", directoryHint: .isDirectory)
        let file = makeTestFileNode(id: "/import-cancelled/file.txt", name: "file.txt")
        let root = makeTestDirectoryNode(id: "/import-cancelled", name: "import-cancelled", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let importedSnapshot = ScanSnapshot(
            target: ScanTarget(id: root.id, url: root.url, displayName: "import-cancelled", kind: .folder),
            treeStore: store,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true,
            source: .imported(
                ImportedSnapshotContext(
                    sourceURL: archiveURL,
                    pathMode: .absolute,
                    liveActionCapability: .pathValidation
                ))
        )
        let manifest = try ScanArchiveDocument(
            exportedAt: Date(timeIntervalSince1970: 3),
            appVersion: "Tests",
            snapshot: importedSnapshot,
            pathMode: .absolute,
            sections: ScanArchiveSections(
                nodes: "nodes.jsonl",
                topology: "topology.json",
                warnings: "warnings.json",
                stats: "stats.json"
            ),
            nodeChecksum: "checksum",
            formatVersion: 4
        )
        let importProbe = AsyncValueProbe<Void>()
        let archiveService = SpyScanArchiveService(
            previewResult: ScanArchivePreview(
                archiveURL: archiveURL,
                archiveSize: 1,
                manifest: manifest,
                stats: ScanArchiveStatsV1(store.aggregateStats)
            ),
            importResult: ScanArchiveImportResult(
                archiveURL: archiveURL,
                snapshot: importedSnapshot,
                manifest: manifest
            ),
            importWaitProbe: importProbe
        )
        var actions = AppSystemActions.inert
        actions.presentScanPanel = { _, _, complete in complete(archiveURL) }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))

        model.presentScanPanel(.snapshot, from: nil)
        try await waitUntil("import preview presented") {
            model.snapshots.importPreview?.archiveURL == archiveURL
        }

        model.snapshots.confirmImport()
        try await waitUntil("import request waiting") {
            await importProbe.isWaiting
        }

        model.archiveWorkflow.cancel()
        await importProbe.resume(returning: ())

        try await waitUntil("import cancellation recorded") {
            await archiveService.importCancellationStatesSnapshot().count == 1
        }
        let states = await archiveService.importCancellationStatesSnapshot()
        #expect(states == [true])
        #expect(model.scanState.snapshot == nil)
    }

    @Test
    func testStartingScanCancelsPendingImportBeforeItRestoresSnapshot() async throws {
        let archiveURL = URL(filePath: "/tmp/import-race.radixscan", directoryHint: .isDirectory)
        let importedFile = makeTestFileNode(id: "/import-race/file.txt", name: "file.txt")
        let importedRoot = makeTestDirectoryNode(id: "/import-race", name: "import-race", children: [importedFile])
        let importedStore = FileTreeStore(root: importedRoot, childrenByID: [importedRoot.id: [importedFile]])
        let importedSnapshot = ScanSnapshot(
            target: ScanTarget(id: importedRoot.id, url: importedRoot.url, displayName: "import-race", kind: .folder),
            treeStore: importedStore,
            startedAt: Date(timeIntervalSince1970: 1),
            finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [],
            isComplete: true,
            source: .imported(
                ImportedSnapshotContext(
                    sourceURL: archiveURL,
                    pathMode: .absolute,
                    liveActionCapability: .pathValidation
                ))
        )
        let manifest = try ScanArchiveDocument(
            exportedAt: Date(timeIntervalSince1970: 3),
            appVersion: "Tests",
            snapshot: importedSnapshot,
            pathMode: .absolute,
            sections: ScanArchiveSections(
                nodes: "nodes.jsonl",
                topology: "topology.json",
                warnings: "warnings.json",
                stats: "stats.json"
            ),
            nodeChecksum: "checksum",
            formatVersion: 4
        )
        let importProbe = AsyncValueProbe<Void>()
        let archiveService = SpyScanArchiveService(
            previewResult: ScanArchivePreview(
                archiveURL: archiveURL,
                archiveSize: 1,
                manifest: manifest,
                stats: ScanArchiveStatsV1(importedStore.aggregateStats)
            ),
            importResult: ScanArchiveImportResult(
                archiveURL: archiveURL,
                snapshot: importedSnapshot,
                manifest: manifest
            ),
            importWaitProbe: importProbe
        )
        var actions = AppSystemActions.inert
        actions.presentScanPanel = { _, _, complete in complete(archiveURL) }
        let scanService = NeverFinishingScanService()
        let model = AppModel(
            dependencies: makeDependencies(
                systemActions: actions,
                scanService: scanService,
                scanArchiveService: archiveService
            ))

        model.presentScanPanel(.snapshot, from: nil)
        try await waitUntil("import preview presented") {
            model.snapshots.importPreview?.archiveURL == archiveURL
        }
        model.snapshots.confirmImport()
        try await waitUntil("import request waiting") {
            await importProbe.isWaiting
        }

        let liveTarget = ScanTarget(
            id: "/live-scan",
            url: URL(filePath: "/live-scan", directoryHint: .isDirectory),
            displayName: "live-scan",
            kind: .folder
        )
        model.startScan(liveTarget)
        try await waitUntil("live scan started") {
            model.scanState.selectedTarget == liveTarget && model.scanState.isScanning
        }

        await importProbe.resume(returning: ())
        try await waitUntil("import cancellation recorded") {
            await archiveService.importCancellationStatesSnapshot().count == 1
        }

        let states = await archiveService.importCancellationStatesSnapshot()
        #expect(states == [true])
        #expect(model.scanState.selectedTarget == liveTarget)
        #expect(model.scanState.snapshot?.id != importedSnapshot.id)
    }

    @Test
    func testCompareScanSnapshotsReadsManifestsUntilConfirmed() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 35])
        let imports = AsyncValueProbe<Void>()
        defer { Task { await imports.resume(returning: ()) } }
        let archiveService = fixture.makeService(importWaitProbe: imports)
        var actions = AppSystemActions.inert
        actions.presentComparisonSnapshotPanel = { fixture.urls }
        let savedSnapshots = TestSavedSnapshotPersistence()
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: savedSnapshots, systemActions: actions, scanArchiveService: archiveService
            ))

        model.compareScanSnapshots()
        #expect(model.comparison.setup?.scans.isEmpty == true)

        model.comparison.chooseFiles()
        try await waitUntil("both snapshots are chosen") { model.comparison.setup?.canCompare == true }
        #expect(model.comparison.setup?.earlier?.snapshotID == fixture.snapshots[0].id)
        #expect(model.comparison.setup?.later?.snapshotID == fixture.snapshots[1].id)
        #expect(await archiveService.previewedURLsSnapshot() == fixture.urls)
        #expect(await archiveService.importedURLsSnapshot().isEmpty)
        // The next comparison offers them again.
        #expect(savedSnapshots.paths == fixture.urls.map(\.path))

        model.comparison.confirm()
        #expect(model.comparison.setup == nil)
        try await waitUntil("both comparison imports are suspended") { await imports.waitingCount == 2 }
        await imports.resume(returning: ())
        try await waitUntil("comparison built") { model.comparison.result?.summary.changedCount == 1 }

        #expect(Set(await archiveService.importedURLsSnapshot()) == Set(fixture.urls))
        #expect(await archiveService.maximumConcurrentImportsSnapshot() == 2)
        #expect(model.comparison.result?.before.id == fixture.snapshots[0].id)
        #expect(model.comparison.result?.after.id == fixture.snapshots[1].id)
        #expect(model.comparison.result?.rows.first?.kind == .grew)
        #expect(model.comparison.result?.rows.first?.allocatedDelta == 25)
        #expect(model.scanState.snapshot == nil)
    }

    @Test
    func testComparisonStaysOpenWhileAnotherIsChosen() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 35, 50])
        let imports = AsyncValueProbe<Void>()
        defer { Task { await imports.resume(returning: ()) } }
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService(importWaitProbe: imports)
            ))
        let first = try await ScanComparisonService().compare(before: fixture.snapshots[0], after: fixture.snapshots[1])
        let scans = try (0...1).map {
            ScanComparisonCandidate(preview: try makeArchivePreview(archiveURL: fixture.urls[$0], snapshot: fixture.snapshots[$0]))
        }
        model.comparison.show(first, of: (scans[0], scans[1]))
        let browser = try #require(model.comparison.browser)

        model.compareScanSnapshots()
        #expect(model.comparison.browser === browser)
        model.comparison.cancelSetup()
        #expect(model.comparison.setup == nil)
        #expect(model.comparison.browser === browser)

        model.compareScanSnapshots()
        try await waitUntil("saved snapshots are listed") { model.comparison.setup?.scans.count == 3 }
        #expect(model.comparison.setup?.later?.snapshotID == fixture.snapshots[1].id)
        #expect(model.comparison.setup?.earlier?.snapshotID == fixture.snapshots[0].id)
        model.comparison.chooseLater(model.comparison.setup?.scans.first?.id)
        model.comparison.confirm()
        try await waitUntil("imports are suspended") { await imports.waitingCount == 2 }
        #expect(model.comparison.browser === browser)

        await imports.resume(returning: ())
        try await waitUntil("the new comparison replaces the old one") { model.comparison.result?.id != first.id }
        #expect(model.comparison.result?.after.id == fixture.snapshots[2].id)
    }

    @Test
    func testComparisonImportConcurrencyRequiresArchivePairWithinMemoryBudget() throws {
        let oldURL = URL(filePath: "/tmp/old-budget.radixscan", directoryHint: .isDirectory)
        let newURL = URL(filePath: "/tmp/new-budget.radixscan", directoryHint: .isDirectory)
        let oldSnapshot = makeComparisonSnapshot(
            rootPath: "/comparison-budget",
            fileSize: 10,
            startedAt: Date(timeIntervalSince1970: 10),
            finishedAt: Date(timeIntervalSince1970: 20),
            sourceURL: oldURL
        )
        let newSnapshot = makeComparisonSnapshot(
            rootPath: "/comparison-budget",
            fileSize: 20,
            startedAt: Date(timeIntervalSince1970: 30),
            finishedAt: Date(timeIntervalSince1970: 40),
            sourceURL: newURL
        )
        let oldCandidate = ScanComparisonCandidate(
            preview: try makeArchivePreview(archiveURL: oldURL, snapshot: oldSnapshot)
        )
        let newCandidate = ScanComparisonCandidate(
            preview: try makeArchivePreview(archiveURL: newURL, snapshot: newSnapshot)
        )

        #expect(
            ComparisonModel.shouldLoadConcurrently(
                before: oldCandidate,
                after: newCandidate,
                physicalMemory: .max
            ))
        #expect(
            !(ComparisonModel.shouldLoadConcurrently(
                before: oldCandidate,
                after: newCandidate,
                physicalMemory: 0
            )))
        #expect(
            !(ComparisonModel.shouldLoadConcurrently(
                before: ScanComparisonCandidate(snapshot: oldSnapshot),
                after: newCandidate,
                physicalMemory: .max
            )))
    }

    @Test
    func testSupersededComparisonPanelCannotApplyLateSelection() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20])
        let archiveService = fixture.makeService()
        let firstPanel = AsyncValueProbe<[URL]>()
        let secondPanel = AsyncValueProbe<[URL]>()
        var panelRequestCount = 0
        var actions = AppSystemActions.inert
        actions.presentComparisonSnapshotPanel = {
            panelRequestCount += 1
            return await (panelRequestCount == 1 ? firstPanel : secondPanel).wait()
        }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions, scanArchiveService: archiveService))

        model.compareScanSnapshots()
        model.comparison.chooseFiles()
        try await waitUntil("first comparison panel") { await firstPanel.isWaiting }
        let firstPanelTask = try #require(model.comparison.panelTask)
        model.comparison.chooseFiles()
        try await waitUntil("second comparison panel") { await secondPanel.isWaiting }

        await secondPanel.resume(returning: [fixture.urls[1]])
        try await waitUntil("current comparison selection") { model.comparison.setup?.scans.count == 1 }
        await firstPanel.resume(returning: [fixture.urls[0]])
        await firstPanelTask.value

        #expect(model.comparison.setup?.scans.map(\.snapshotID) == [fixture.snapshots[1].id])
        #expect(await archiveService.previewedURLsSnapshot() == [fixture.urls[1]])
    }

    enum ComparisonRevealInterruption: CaseIterable, Equatable {
        case none
        case cancelled
        case marked
        case movingToTrash
        case removed
        case replacedSnapshot
        case replacedComparison
        case refreshedMetadata
    }

    @Test(arguments: ComparisonRevealInterruption.allCases)
    func testComparisonRevealClosesOnlyAfterDeferredAcceptance(
        interruption: ComparisonRevealInterruption
    ) async throws {
        let before = makeComparisonSnapshot(rootPath: "/comparison-reveal", fileSize: 10)
        let current = makeComparisonSnapshot(rootPath: "/comparison-reveal", fileSize: 20)
        let comparison = try await ScanComparisonService().compare(before: before, after: current)
        let replacement = try await ScanComparisonService().compare(before: before, after: current)
        let item = ScanComparisonItem(row: try #require(comparison.rows.first))
        let node = try #require(item.afterNode)
        let model = AppModel(dependencies: makeDependencies())
        defer { model.cleanup() }
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(current)
        model.navigation.reconcileAfterSnapshotApplied(current)
        model.comparison.show(comparison)

        model.showComparisonItemInBrowser(item)
        let pending = model.deferredViewUpdateTasks
        #expect(model.comparison.result?.id == comparison.id)

        switch interruption {
        case .none:
            break
        case .cancelled:
            model.clearSelection()
        case .marked:
            model.discardPile.replace(
                DiscardPileState(marks: [.init(node: node, treeID: current.treeStore.contentID, scannedAt: current.startedAt)])
            )
        case .movingToTrash:
            model.trashFlow.replaceOptimisticTrashVisibility(nodes: [node.id: node], snapshotID: current.id)
        case .removed:
            let removed = try #require(current.removingNode(id: node.id))
            model.scanState.restoreCompletedSnapshot(removed)
            model.navigation.reconcileAfterSnapshotApplied(removed)
        case .replacedSnapshot:
            let other = makeComparisonSnapshot(rootPath: "/comparison-reveal", fileSize: 30)
            model.scanState.restoreCompletedSnapshot(other)
            model.navigation.reconcileAfterSnapshotApplied(other)
        case .replacedComparison:
            model.comparison.show(replacement)
        case .refreshedMetadata:
            let tree = makeComparisonSnapshot(rootPath: "/comparison-reveal", fileSize: 40).treeStore
            let refreshed = ScanSnapshot(
                id: current.id, target: current.target, treeStore: tree,
                startedAt: current.startedAt, finishedAt: current.finishedAt,
                scanWarnings: [], isComplete: true
            )
            model.scanState.restoreCompletedSnapshot(refreshed)
            model.navigation.reconcileAfterSnapshotApplied(refreshed)
        }
        for task in pending { await task.value }

        if interruption == .none || interruption == .marked || interruption == .refreshedMetadata {
            #expect(model.comparison.result == nil)
            #expect(model.navigation.selectedNodeID == node.id)
            #expect(model.navigation.focusedNodeID == current.root.id)
            let expectedSize: Int64 = interruption == .refreshedMetadata ? 40 : 20
            #expect(model.navigation.selectedNode?.allocatedSize == expectedSize)
        } else {
            let expectedID = interruption == .replacedComparison ? replacement.id : comparison.id
            #expect(model.comparison.result?.id == expectedID)
            #expect(model.navigation.selectedNodeID == nil)
        }
    }

    @Test
    func testComparisonBrowserRevealRejectsAlreadyRemovedLiveNode() async throws {
        let before = makeComparisonSnapshot(rootPath: "/comparison-missing", fileSize: 10)
        let current = makeComparisonSnapshot(rootPath: "/comparison-missing", fileSize: 20)
        let comparison = try await ScanComparisonService().compare(before: before, after: current)
        let item = ScanComparisonItem(row: try #require(comparison.rows.first))
        let node = try #require(item.afterNode)
        let removed = try #require(current.removingNode(id: node.id))
        let model = AppModel(dependencies: makeDependencies())
        defer { model.cleanup() }
        model.scanState.restoreCompletedSnapshot(removed)
        model.navigation.reconcileAfterSnapshotApplied(removed)
        model.comparison.show(comparison)

        #expect(!model.canShowComparisonItemInBrowser(item))
        model.showComparisonItemInBrowser(item)
        #expect(model.comparison.result?.id == comparison.id)
        #expect(model.navigation.selectedNodeID == nil)
    }

    @Test
    func testCurrentScanIsComparedWithASavedOne() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let current = makeComparisonSnapshot(
            rootPath: ComparisonArchiveFixture.root, fileSize: 30,
            startedAt: Date(timeIntervalSince1970: 1_000), finishedAt: Date(timeIntervalSince1970: 1_010)
        )
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService()
            ))
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(current)
        #expect(model.canCompareScanSnapshots)

        model.compareScanSnapshots()
        // The scan on screen is there at once, before any file is read.
        #expect(model.comparison.setup?.later?.snapshotID == current.id)
        #expect(model.comparison.setup?.isLoading == true)
        #expect(model.comparison.setup?.canCompare == false)
        try await waitUntil("saved snapshot is listed") { model.comparison.setup?.isLoading == false }
        #expect(model.comparison.setup?.earlier?.snapshotID == fixture.snapshots[0].id)

        model.comparison.confirm()
        try await waitUntil("comparison built") { model.comparison.result?.summary.changedCount == 1 }

        #expect(model.comparison.result?.before.id == fixture.snapshots[0].id)
        #expect(model.comparison.result?.after.id == current.id)
        #expect(model.comparison.result?.rows.first?.allocatedDelta == 20)
        #expect(model.scanState.snapshot?.id == current.id)
        #expect(!(model.canUseWorkspaceCommands))
        #expect(model.isQuickLookKeyboardShortcutBlocked)

        model.closeScanComparison()
        #expect(model.canUseWorkspaceCommands)
        #expect(!(model.isQuickLookKeyboardShortcutBlocked))
    }

    @Test
    func testComparisonStopsWhenTheCurrentScanWasReplaced() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let later = Date(timeIntervalSince1970: 1_000)
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService()
            ))
        model.scanState.restoreCompletedSnapshot(
            makeComparisonSnapshot(rootPath: ComparisonArchiveFixture.root, fileSize: 30, startedAt: later, finishedAt: later))
        model.compareScanSnapshots()
        try await waitUntil("saved snapshot is listed") { model.comparison.setup?.canCompare == true }

        model.scanState.restoreCompletedSnapshot(
            makeComparisonSnapshot(rootPath: ComparisonArchiveFixture.root, fileSize: 40, startedAt: later, finishedAt: later))
        model.comparison.confirm()

        #expect(model.comparison.setup == nil)
        #expect(model.comparison.result == nil)
        #expect(model.lastErrorMessage == "Current scan changed. Start the comparison again.")
    }

    @Test
    func testAddingFilesToAComparisonSaysWhatIsWrong() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let archiveService = fixture.makeService()
        let savedSnapshots = TestSavedSnapshotPersistence()
        let model = AppModel(dependencies: makeDependencies(savedSnapshots: savedSnapshots, scanArchiveService: archiveService))
        model.compareScanSnapshots()

        model.comparison.addFiles([])
        #expect(model.comparison.setup?.errorMessage == nil)
        model.comparison.addFiles([URL(filePath: "/tmp/not-a-scan.zip")])
        #expect(model.comparison.setup?.errorMessage == "“not-a-scan.zip” isn’t a Radix snapshot.")
        #expect(await archiveService.previewedURLsSnapshot().isEmpty)

        model.comparison.addFiles([URL(filePath: "/tmp/broken.radixscan"), fixture.urls[0]])
        #expect(model.comparison.setup?.isLoading == true)
        try await waitUntil("files are read") { model.comparison.setup?.isLoading == false }
        #expect(model.comparison.setup?.errorMessage != nil)
        #expect(model.comparison.setup?.scans.count == 1)
        #expect(savedSnapshots.paths == [fixture.urls[0].path])

        // Only the list forgets it.
        model.comparison.remove(try #require(model.comparison.setup?.scans.first?.id))
        #expect(model.comparison.setup?.scans.isEmpty == true)
        #expect(savedSnapshots.paths.isEmpty)
    }

    /// Only opening and closing the setup concerns the rest of the app.
    @Test
    func testChangesToTheComparisonSetupLeaveAppWideObserversIdle() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20, 40])
        var actions = AppSystemActions.inert
        actions.fullDiskAccessStatus = { .notGranted }
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                systemActions: actions,
                scanArchiveService: fixture.makeService()
            ))
        // Radix checks this by itself at launch.
        try await waitUntil("disk access is known") { model.fullDiskAccessStatus != .unknown }
        model.compareScanSnapshots()
        var appChanged = false
        let observer = model.objectWillChange.sink { appChanged = true }
        defer { observer.cancel() }

        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 3 }
        model.comparison.choose(.snapshotFile(at: fixture.urls[0]), as: .earlier)
        model.comparison.choose(.snapshotFile(at: fixture.urls[1]), as: .later)
        #expect(model.comparison.setup?.canCompare == true)
        #expect(!appChanged)

        model.comparison.cancelSetup()
        #expect(appChanged)
    }

    /// Only the banner shows the progress of an export and where the snapshot was saved.
    @Test
    func testExportProgressLeavesAppWideObserversIdle() async throws {
        let exportProbe = AsyncValueProbe<Void>()
        var actions = AppSystemActions.inert
        actions.fullDiskAccessStatus = { .notGranted }
        actions.presentExportScanPanel = { _ in URL(filePath: "/tmp/progress.radixscan") }
        let model = AppModel(dependencies: makeDependencies(
            systemActions: actions, scanArchiveService: SpyScanArchiveService(exportWaitProbe: exportProbe)
        ))
        _ = installSelection(on: model)
        try await waitUntil("disk access is known") { model.fullDiskAccessStatus != .unknown }
        model.exportCurrentScan()
        try await waitUntil("export runs") { await exportProbe.isWaiting }
        try await waitUntil("the panel is closed") { !model.snapshots.isExportPanelPresented }

        var appChanges = 0
        let observer = model.objectWillChange.sink { appChanges += 1 }
        defer { observer.cancel() }
        let banner = ObservedChange { _ = model.archiveWorkflow.operation }
        let button = ObservedChange { _ = model.canExportCurrentScan }
        model.archiveWorkflow.updateCurrentOperation(message: "Halfway", progressFraction: 0.5)
        #expect(banner.happened)
        #expect(!button.happened)
        #expect(appChanges == 0)

        await exportProbe.resume(returning: ())
        try await waitUntil("export is confirmed") { model.snapshots.exportConfirmation != nil }
        try await waitUntil("export ends") { !model.archiveWorkflow.isRunning }
        #expect(button.happened)
        #expect(appChanges > 0)
        let changesAtTheEnd = appChanges
        model.snapshots.dismissExportConfirmation()
        #expect(appChanges == changesAtTheEnd)
    }

    /// The picker follows every change, and the buttons that open it only whether it is open.
    @Test
    func testViewsFollowOnlyTheComparisonStateTheyRead() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20])
        var actions = AppSystemActions.inert
        actions.presentComparisonSnapshotPanel = { [] }
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                systemActions: actions,
                scanArchiveService: fixture.makeService()
            ))
        model.compareScanSnapshots()

        let button = ObservedChange { _ = model.canCompareScanSnapshots }
        let listed = ObservedChange { _ = model.comparison.setup }
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 2 }
        #expect(listed.happened)
        let chosen = ObservedChange { _ = model.comparison.setup }
        model.comparison.choose(.snapshotFile(at: fixture.urls[0]), as: .earlier)
        #expect(chosen.happened)
        #expect(!button.happened)

        let panelOpened = ObservedChange { _ = model.comparison.isChoosingFiles }
        model.comparison.chooseFiles()
        #expect(panelOpened.happened)
        let panelClosed = ObservedChange { _ = model.comparison.isChoosingFiles }
        try await waitUntil("the panel closes") { !model.comparison.isChoosingFiles }
        #expect(panelClosed.happened)

        #expect(!button.happened)
        model.comparison.cancelSetup()
        #expect(button.happened)
    }

    @Test
    func testClosingTheComparisonSetupStopsReadingSnapshots() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20])
        let previews = AsyncValueProbe<Void>()
        let archiveService = fixture.makeService(previewWaitProbe: previews)
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: archiveService
            ))
        model.compareScanSnapshots()
        let loadTask = try #require(model.comparison.loadTasks.values.first)
        try await waitUntil("a preview is suspended") { await previews.isWaiting }

        model.comparison.cancelSetup()
        #expect(model.comparison.loadTasks.isEmpty)
        // A setup that opens in the meantime is another one.
        model.compareScanSnapshots()
        let setupID = model.comparison.setup?.id
        await previews.resume(returning: ())
        await loadTask.value

        #expect(await archiveService.previewedURLsSnapshot().first == fixture.urls[0])
        #expect(model.comparison.setup?.id == setupID)
        #expect(model.comparison.setup?.isLoading == true)
        model.comparison.cancelSetup()
        await previews.resume(returning: ())
    }

    @Test
    func testClickingAnEarlierScanComparesWithIt() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 35, 50])
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService()
            ))
        model.compareScanSnapshots()
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 3 }
        #expect(model.comparison.setup?.earlier == nil)
        #expect(model.comparison.setup?.later == nil)

        model.comparison.choose(.snapshotFile(at: fixture.urls[2]), as: .later)
        model.comparison.confirm(earlierID: .snapshotFile(at: fixture.urls[0]))
        try await waitUntil("comparison built") { model.comparison.result != nil }
        #expect(model.comparison.result?.before.id == fixture.snapshots[0].id)
        #expect(model.comparison.result?.after.id == fixture.snapshots[2].id)
    }

    @Test
    func testComparisonPopoverComesBackAfterTheFilePanel() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 35])
        let panel = AsyncValueProbe<Void>()
        var actions = AppSystemActions.inert
        actions.presentComparisonSnapshotPanel = {
            await panel.wait()
            return [fixture.urls[0]]
        }
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: [fixture.urls[1].path]),
                systemActions: actions, scanArchiveService: fixture.makeService()
            ))
        model.compareScanSnapshots()
        try await waitUntil("snapshot is listed") { model.comparison.setup?.isLoading == false }
        model.comparison.choose(.snapshotFile(at: fixture.urls[1]), as: .later)

        model.comparison.chooseFiles()
        try await waitUntil("the panel is open") { await panel.isWaiting }
        #expect(model.comparison.isChoosingFiles)
        // The popover closes when the panel opens.
        model.comparison.dismissPopover()
        #expect(model.comparison.setup != nil)

        await panel.resume(returning: ())
        try await waitUntil("the file is chosen") { model.comparison.setup?.canCompare == true }
        #expect(!model.comparison.isChoosingFiles)
        #expect(model.comparison.setup?.earlier?.snapshotID == fixture.snapshots[0].id)

        model.comparison.dismissPopover()
        #expect(model.comparison.setup == nil)
    }

    @Test
    func testMapOfAnOlderSnapshotIsReadFromItsContents() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 35])
        let archiveService = fixture.makeService()
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: archiveService
            ))
        model.compareScanSnapshots()
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 2 }
        model.comparison.choose(.snapshotFile(at: fixture.urls[0]), as: .earlier)
        model.comparison.choose(.snapshotFile(at: fixture.urls[1]), as: .later)
        let earlier = try #require(model.comparison.setup?.earlier)
        #expect(earlier.overview == nil)

        await model.comparison.loadOverview(for: earlier.id)
        #expect(model.comparison.setup?.earlier?.overview == ScanMapOverview(fixture.snapshots[0].treeStore))
        #expect(model.comparison.setup?.later?.overview == nil)
        #expect(await archiveService.importedURLsSnapshot() == [fixture.urls[0]])
    }

    @Test
    func testFirstComparisonCanTurnOnSavingEveryScan() async throws {
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var chosenFolder: URL?
        var actions = AppSystemActions.inert
        actions.presentSnapshotFolderPanel = { chosenFolder }
        let model = AppModel(dependencies: makeDependencies(systemActions: actions))
        model.autosaveVolumesOnly = true
        model.scanState.restoreCompletedSnapshot(makeComparisonSnapshot(rootPath: "/autosave", fileSize: 42))
        #expect(!model.autosavesCurrentScan)

        // Nothing changes when the panel is cancelled.
        model.compareScanSnapshots()
        await model.startAutosavingFromComparisonSetup()
        #expect(model.comparison.setup == nil)
        #expect(model.snapshotAutosaveFolder == nil)
        #expect(model.autosaveVolumesOnly)

        chosenFolder = folder
        model.compareScanSnapshots()
        await model.startAutosavingFromComparisonSetup()
        #expect(model.snapshotAutosaveFolder == folder)
        #expect(model.autosavesCurrentScan)
        #expect(!model.autosaveVolumesOnly)
        // The confirmation only shows for a moment, so look for the file.
        try await waitUntil("the open scan is saved") {
            SavedSnapshotStore.snapshots(inFolder: folder).count == 1 && !model.archiveWorkflow.isRunning
        }
    }

    @Test
    func testSnapshotOfAnotherFolderDoesNotReplaceTheOpenScan() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let savedSnapshots = TestSavedSnapshotPersistence()
        let model = AppModel(dependencies: makeDependencies(savedSnapshots: savedSnapshots, scanArchiveService: fixture.makeService()))
        model.scanState.restoreCompletedSnapshot(makeComparisonSnapshot(rootPath: "/open-folder", fileSize: 42))
        model.compareScanSnapshots()
        let openScan = model.comparison.setup?.later
        #expect(openScan != nil)

        model.comparison.addFiles(fixture.urls)
        try await waitUntil("the file is refused") { model.comparison.setup?.errorMessage != nil }
        #expect(model.comparison.setup?.later == openScan)
        #expect(model.comparison.setup?.scans.count == 1)
        #expect(savedSnapshots.paths.isEmpty)
    }

    @Test
    func testOpenSnapshotIsAlwaysCompared() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20, 40])
        let archiveService = fixture.makeService()
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: archiveService
            ))
        // The oldest of three.
        model.scanState.restoreCompletedSnapshot(fixture.snapshots[0])

        model.compareScanSnapshots()
        // Its file may be gone by now, so what is open counts.
        #expect(model.comparison.setup?.later?.snapshotID == fixture.snapshots[0].id)
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 3 }
        #expect(model.comparison.setup?.earlierScans.map(\.snapshotID) == [fixture.snapshots[0].id])

        model.comparison.chooseLater(.snapshotFile(at: fixture.urls[1]))
        model.comparison.confirm()
        try await waitUntil("comparison built") { model.comparison.result != nil }
        #expect(model.comparison.result?.before.id == fixture.snapshots[0].id)
        #expect(model.comparison.result?.after.id == fixture.snapshots[1].id)
        #expect(await archiveService.importedURLsSnapshot() == [fixture.urls[1]])
    }

    @Test
    func testReplacedSnapshotFileIsNotCompared() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20])
        let other = makeComparisonSnapshot(rootPath: "/wrong", fileSize: 99, sourceURL: fixture.urls[0])
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService(replacingImports: [fixture.urls[0]: other])
            ))
        model.compareScanSnapshots()
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 2 }
        model.comparison.choose(.snapshotFile(at: fixture.urls[0]), as: .earlier)
        model.comparison.choose(.snapshotFile(at: fixture.urls[1]), as: .later)

        model.comparison.confirm()
        try await waitUntil("the file is refused") { model.lastErrorMessage != nil }
        #expect(model.lastErrorMessage == "“comparison-0.radixscan” is a different scan now. Start the comparison again.")
        #expect(model.comparison.result == nil)
    }

    @Test
    func testReplacedSnapshotFileHasNoMap() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20])
        let other = makeComparisonSnapshot(rootPath: "/wrong", fileSize: 99, sourceURL: fixture.urls[0])
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService(replacingImports: [fixture.urls[0]: other])
            ))
        model.compareScanSnapshots()
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 2 }

        for url in fixture.urls { await model.comparison.loadOverview(for: .snapshotFile(at: url)) }
        let overviews = fixture.urls.map { url in
            model.comparison.setup?.scans.first { $0.id == .snapshotFile(at: url) }?.overview?.size
        }
        #expect(overviews == [nil, 20])
    }

    @Test
    func testComparingWaitsUntilFilesAreInTheTrash() async throws {
        let model = AppModel(dependencies: makeDependencies())
        model.dismissOnboarding()
        let file = installSelection(on: model)
        #expect(model.canCompareScanSnapshots)

        let move = AsyncStream<Void>.makeStream()
        model.trashFlow.startConfirmedMove([file], moveToTrash: { _ in
            for await _ in move.stream { break }
            return TrashMoveOutcome(.matches)
        }, beginMove: {}, onFinish: { _, _, _, _ in })
        #expect(!model.canCompareScanSnapshots)
        model.compareScanSnapshots()
        #expect(model.comparison.setup == nil)

        move.continuation.finish()
        try await waitUntil("files are moved") { model.canCompareScanSnapshots }
    }

    /// Removing files keeps the ID of the scan.
    @Test(arguments: [false, true])
    func testRemovedFilesStopAComparison(afterConfirming: Bool) async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let later = Date(timeIntervalSince1970: 1_000)
        let current = makeComparisonSnapshot(
            rootPath: ComparisonArchiveFixture.root, fileSize: 20, startedAt: later, finishedAt: later
        )
        let importProbe = AsyncValueProbe<Void>()
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService(importWaitProbe: importProbe)
            ))
        model.dismissOnboarding()
        model.scanState.restoreCompletedSnapshot(current)
        model.compareScanSnapshots()
        try await waitUntil("saved snapshot is listed") { model.comparison.setup?.canCompare == true }

        if afterConfirming {
            model.comparison.confirm()
            try await waitUntil("the snapshot is read") { await importProbe.isWaiting }
        }
        let removed = try #require(current.removingNode(id: "\(ComparisonArchiveFixture.root)/shared.bin"))
        #expect(removed.id == current.id)
        model.scanState.restoreCompletedSnapshot(removed)
        if afterConfirming {
            await importProbe.resume(returning: ())
        } else {
            model.comparison.confirm()
        }

        try await waitUntil("the comparison stops") { model.lastErrorMessage != nil }
        #expect(model.lastErrorMessage == "Current scan changed. Start the comparison again.")
        #expect(model.comparison.result == nil)
    }

    @Test
    func testSnapshotOpenedDuringTheSetupOpensAfterTheComparison() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20, 40])
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.prefix(2).map(\.path)),
                scanArchiveService: fixture.makeService()
            ))
        model.dismissOnboarding()
        model.compareScanSnapshots()
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 2 }
        model.comparison.choose(.snapshotFile(at: fixture.urls[0]), as: .earlier)
        model.comparison.choose(.snapshotFile(at: fixture.urls[1]), as: .later)

        model.openScanSnapshotArchive(fixture.urls[2])
        #expect(model.snapshots.importPreview == nil)
        model.comparison.confirm()
        try await waitUntil("the snapshot opens") { model.snapshots.importPreview?.archiveURL == fixture.urls[2] }
        #expect(model.comparison.result?.after.id == fixture.snapshots[1].id)
    }

    /// Refreshing a folder keeps the ID of a scan, so a snapshot saved after it has the same one.
    @Test
    func testItemIsShownInTheScanOnScreenWhenBothHaveItsID() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10])
        let open = fixture.snapshots[0]
        let refreshed = ScanSnapshot(
            id: open.id, target: open.target,
            treeStore: makeComparisonSnapshot(rootPath: ComparisonArchiveFixture.root, fileSize: 30).treeStore,
            startedAt: open.startedAt, finishedAt: open.finishedAt?.addingTimeInterval(100), scanWarnings: [], isComplete: true
        )
        let model = AppModel(dependencies: makeDependencies())
        model.scanState.restoreCompletedSnapshot(open)
        let comparison = try await ScanComparisonService().compare(before: open, after: refreshed)
        let item = ScanComparisonItem(row: try #require(comparison.rows.first))

        let saved = ScanComparisonCandidate(preview: try makeArchivePreview(archiveURL: fixture.urls[0], snapshot: refreshed))
        model.comparison.show(comparison, of: (ScanComparisonCandidate(snapshot: open), saved))
        #expect(model.comparison.currentScanNode(of: item)?.allocatedSize == 10)
    }

    @Test
    func testClosingAComparisonStopsTheNextOne() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20])
        let imports = AsyncValueProbe<Void>()
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: fixture.urls.map(\.path)),
                scanArchiveService: fixture.makeService(importWaitProbe: imports)
            ))
        model.comparison.show(
            try await ScanComparisonService().compare(before: fixture.snapshots[0], after: fixture.snapshots[1]))
        model.compareScanSnapshots()
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 2 }
        model.comparison.choose(.snapshotFile(at: fixture.urls[0]), as: .earlier)
        model.comparison.choose(.snapshotFile(at: fixture.urls[1]), as: .later)
        model.comparison.confirm()
        try await waitUntil("the files are read") { await imports.isWaiting }
        #expect(model.comparison.result != nil)

        model.closeScanComparison()
        #expect(model.comparison.result == nil)
        #expect(!model.archiveWorkflow.isRunning)
        await imports.resume(returning: ())
        try await Task.sleep(for: .milliseconds(50))
        await imports.resume(returning: ())
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.comparison.result == nil)
    }

    @Test
    func testOpenSnapshotIsReadFromMemory() async throws {
        let fixture = try ComparisonArchiveFixture(sizes: [10, 20])
        let model = AppModel(
            dependencies: makeDependencies(
                savedSnapshots: TestSavedSnapshotPersistence(paths: [fixture.urls[0].path]),
                scanArchiveService: fixture.makeService()
            ))
        model.scanState.restoreCompletedSnapshot(fixture.snapshots[1])
        #expect(!(model.canUseCurrentScanInComparisonSetup))

        model.compareScanSnapshots()
        try await waitUntil("snapshots are listed") { model.comparison.setup?.scans.count == 2 }
        #expect(model.comparison.setup?.later?.snapshotID == fixture.snapshots[1].id)
        #expect(model.comparison.setup?.later?.isCurrentScan == true)
        #expect(model.comparison.setup?.later?.isLive == false)
        #expect(model.comparison.setup?.earlier?.snapshotID == fixture.snapshots[0].id)
    }

    @Test
    func testClearingRecentLocationsForgetsSnapshots() {
        let savedSnapshots = TestSavedSnapshotPersistence(paths: ["/tmp/a.radixscan"])
        let model = AppModel(dependencies: makeDependencies(savedSnapshots: savedSnapshots))

        model.clearRecentTargets()

        #expect(savedSnapshots.paths.isEmpty)
    }

}

/// Whether anything that `read` used has changed since, as SwiftUI would see it.
@MainActor
private final class ObservedChange {
    private(set) var happened = false

    init(_ read: () -> Void) {
        withObservationTracking(read) { [weak self] in
            MainActor.assumeIsolated { self?.happened = true }
        }
    }
}

/// Saved scans of one location, a day apart, oldest first.
private struct ComparisonArchiveFixture {
    static let root = "/comparison-root"

    let urls: [URL]
    let snapshots: [ScanSnapshot]
    private let previews: [URL: ScanArchivePreview]
    private let importResults: [URL: ScanArchiveImportResult]

    init(sizes: [Int64]) throws {
        let urls = sizes.indices.map { URL(filePath: "/tmp/comparison-\($0).radixscan") }
        let snapshots = zip(urls, sizes).enumerated().map { index, scan in
            makeComparisonSnapshot(
                rootPath: Self.root, fileSize: scan.1,
                startedAt: Date(timeIntervalSince1970: Double(index) * 10),
                finishedAt: Date(timeIntervalSince1970: Double(index) * 10 + 5),
                sourceURL: scan.0
            )
        }
        self.urls = urls
        self.snapshots = snapshots
        previews = try Dictionary(uniqueKeysWithValues: zip(urls, snapshots).map {
            ($0, try makeArchivePreview(archiveURL: $0, snapshot: $1))
        })
        importResults = try Dictionary(uniqueKeysWithValues: zip(urls, snapshots).map {
            ($0, try makeArchiveImportResult(archiveURL: $0, snapshot: $1))
        })
    }

    func makeService(
        previewWaitProbe: AsyncValueProbe<Void>? = nil,
        importWaitProbe: AsyncValueProbe<Void>? = nil,
        replacingImports: [URL: ScanSnapshot] = [:]
    ) -> SpyScanArchiveService {
        let importResults = importResults.merging(replacingImports.compactMap { url, snapshot in
            (try? makeArchiveImportResult(archiveURL: url, snapshot: snapshot)).map { (url, $0) }
        }) { $1 }
        return SpyScanArchiveService(
            previewResultsByURL: previews,
            importResultsByURL: importResults,
            previewWaitProbe: previewWaitProbe,
            importWaitProbe: importWaitProbe
        )
    }
}

private actor AsyncValueProbe<Value: Sendable> {
    private var continuations: [CheckedContinuation<Value, Never>] = []

    var waitingCount: Int { continuations.count }

    var isWaiting: Bool {
        !continuations.isEmpty
    }

    func wait() async -> Value {
        await withCheckedContinuation { pendingContinuation in
            continuations.append(pendingContinuation)
        }
    }

    func resume(returning value: Value) {
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume(returning: value) }
    }
}

private final class NeverFinishingScanService: ScanEventStreaming, @unchecked Sendable {
    private var continuations: [AsyncThrowingStream<ScanProgressEvent, Error>.Continuation] = []

    func scan(
        target: ScanTarget, options: ScanOptions, materialization: ScanDirectoryMaterialization
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        AsyncThrowingStream { continuation in
            continuations.append(continuation)
        }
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
        scan(target: target, options: options)
    }
}

private final class ControlledAppModelScanService: ScanEventStreaming, @unchecked Sendable {
    private typealias Continuation = AsyncThrowingStream<ScanProgressEvent, Error>.Continuation

    private let lock = NSLock()
    private var continuations: [Continuation] = []
    private var storedRequests: [ScanTarget] = []
    private var storedOptions: [ScanOptions] = []

    var requests: [ScanTarget] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    var options: [ScanOptions] {
        lock.lock()
        defer { lock.unlock() }
        return storedOptions
    }

    func scan(
        target: ScanTarget, options: ScanOptions, materialization: ScanDirectoryMaterialization
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            continuations.append(continuation)
            storedRequests.append(target)
            storedOptions.append(options)
            lock.unlock()
        }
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
        scan(target: target, options: options)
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
private func makeDependencies(
    preferences: SpyAppPreferencesStore = SpyAppPreferencesStore(preferences: .defaults),
    recentPersistence: TestRecentTargetPersistence = TestRecentTargetPersistence(),
    savedSnapshots: TestSavedSnapshotPersistence = TestSavedSnapshotPersistence(),
    availableRecentIDs: Set<String> = [],
    systemActions: AppSystemActions = .inert,
    scanService: any ScanEventStreaming = IncrementalScanService(),
    scanArchiveService: any ScanArchiveServicing = ScanArchiveService(),
    usageStats: any AppUsageStatsPersisting = TestAppUsageStatsStore()
) -> AppDependencies {
    AppDependencies(
        preferences: preferences,
        recentTargets: RecentTargetStore(
            persistence: recentPersistence,
            isAvailable: { availableRecentIDs.contains($0.id) }
        ),
        savedSnapshots: SavedSnapshotStore(persistence: savedSnapshots),
        systemActions: systemActions,
        scanService: scanService,
        scanArchiveService: scanArchiveService,
        usageStats: usageStats
    )
}

@MainActor
@discardableResult
private func installSelection(
    on model: AppModel,
    selectNode: Bool = true,
    file inputFile: FileNodeRecord? = nil,
    isImported: Bool = false
) -> FileNodeRecord {
    let file = inputFile ?? makeTestFileNode(id: "/selection/file.txt", name: "file.txt")
    let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [file])
    let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
    let snapshot = ScanSnapshot(
        target: ScanTarget(url: root.url), treeStore: store,
        startedAt: Date(), finishedAt: Date(), scanWarnings: [], isComplete: true,
        source: isImported
            ? .imported(.init(
                sourceURL: URL(filePath: "/selection.radixscan"), pathMode: .absolute,
                liveActionCapability: .pathValidation))
            : .live
    )
    model.scanState.restoreCompletedSnapshot(snapshot)
    model.navigation.reconcileAfterSnapshotApplied(snapshot)
    model.navigation.setFocusedNodeID(root.id)

    if selectNode {
        model.select(nodeID: file.id)
    }

    return file
}

func makeArchiveImportResult(
    archiveURL: URL,
    snapshot: ScanSnapshot,
    digest: String = "checksum"
) throws -> ScanArchiveImportResult {
    let manifest = try ScanArchiveDocument(
        exportedAt: Date(timeIntervalSince1970: 3),
        appVersion: "Tests",
        snapshot: snapshot,
        pathMode: .absolute,
        sections: ScanArchiveSections(
            nodes: "nodes.jsonl",
            topology: "topology.json",
            warnings: "warnings.json",
            stats: "stats.json"
        ),
        nodeChecksum: digest,
        formatVersion: 4
    )
    return ScanArchiveImportResult(
        archiveURL: archiveURL,
        snapshot: snapshot,
        manifest: manifest
    )
}

func makeArchivePreview(
    archiveURL: URL,
    snapshot: ScanSnapshot,
    exportedAt: Date = Date(timeIntervalSince1970: 3),
    digest: String = "checksum"
) throws -> ScanArchivePreview {
    let manifest = try ScanArchiveDocument(
        exportedAt: exportedAt,
        appVersion: "Tests",
        snapshot: snapshot,
        pathMode: .absolute,
        sections: ScanArchiveSections(
            nodes: "nodes.jsonl",
            topology: "topology.json",
            warnings: "warnings.json",
            stats: "stats.json"
        ),
        nodeChecksum: digest,
        formatVersion: 4
    )
    return ScanArchivePreview(
        archiveURL: archiveURL,
        archiveSize: 1,
        manifest: manifest,
        stats: ScanArchiveStatsV1(snapshot.aggregateStats)
    )
}

private final class SpyAppPreferencesStore: AppPreferencesPersisting {
    var preferences: AppPreferences
    var savedScanPreferences: [AppScanPreferences] = []
    var savedHighestLaunchedVersions: [String] = []
    var markOnboardingCompleteCount = 0
    var markOnboardingIncompleteCount = 0

    init(preferences: AppPreferences) {
        self.preferences = preferences
    }

    func loadPreferences() -> AppPreferences {
        preferences
    }

    func saveScanPreferences(_ preferences: AppScanPreferences) {
        self.preferences.scan = preferences
        savedScanPreferences.append(preferences)
    }

    func saveReadOnlyMode(_ isEnabled: Bool) {
        preferences.isReadOnlyMode = isEnabled
    }

    func markOnboardingComplete() {
        preferences.didCompleteOnboarding = true
        markOnboardingCompleteCount += 1
    }

    func markOnboardingIncomplete() {
        preferences.didCompleteOnboarding = false
        markOnboardingIncompleteCount += 1
    }

    func saveOnboardingPage(_ page: OnboardingPage) {
        preferences.onboardingPage = page
    }

    func saveHighestLaunchedVersion(_ version: String) {
        preferences.highestLaunchedVersion = version
        savedHighestLaunchedVersions.append(version)
    }
}

@MainActor
private final class AppModelActionRecorder {
    var openedURLs: [URL] = []
    var terminalItemURLs: [URL] = []
    var revealedURLs: [URL] = []
    var revealedManyURLs: [[URL]] = []
    var copiedPathURLs: [URL] = []
    var copiedPathManyURLs: [[URL]] = []
    var movedToTrashURLs: [URL] = []
    var defaultTargets: [ScanTarget] = []
}

private actor AsyncTrashActionProbe {
    private var movedURLValues: [URL] = []
    private var finishContinuations: [CheckedContinuation<Void, Never>] = []
    private var isFinished = false

    func move(_ url: URL) async {
        movedURLValues.append(url)
        guard !isFinished else { return }

        await withCheckedContinuation { continuation in
            finishContinuations.append(continuation)
        }
    }

    func waitUntilStarted() async throws {
        try await waitUntil("trash action started") { await !self.movedURLValues.isEmpty }
    }

    func finish() {
        isFinished = true
        let continuations = finishContinuations
        finishContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    func movedURLs() -> [URL] {
        movedURLValues
    }

}
private actor SpyScanArchiveService: ScanArchiveServicing {
    struct ExportRequest: Sendable {
        let snapshotID: UUID
        let destinationURL: URL
        let pathMode: ScanArchivePathMode
    }

    private(set) var exportRequests: [ExportRequest] = []
    private(set) var previewedURLs: [URL] = []
    private(set) var importedURLs: [URL] = []
    private let previewResult: ScanArchivePreview?
    private let previewResultsByURL: [URL: ScanArchivePreview]
    private let importResult: ScanArchiveImportResult?
    private let importResultsByURL: [URL: ScanArchiveImportResult]
    private let exportWaitProbe: AsyncValueProbe<Void>?
    private let previewWaitProbe: AsyncValueProbe<Void>?
    private let importWaitProbe: AsyncValueProbe<Void>?
    private var activeImportCount = 0
    private var maximumConcurrentImportCount = 0
    private(set) var exportCancellationStates: [Bool] = []
    private(set) var previewCancellationStates: [Bool] = []
    private(set) var importCancellationStates: [Bool] = []

    init(
        previewResult: ScanArchivePreview? = nil,
        previewResultsByURL: [URL: ScanArchivePreview] = [:],
        importResult: ScanArchiveImportResult? = nil,
        importResultsByURL: [URL: ScanArchiveImportResult] = [:],
        exportWaitProbe: AsyncValueProbe<Void>? = nil,
        previewWaitProbe: AsyncValueProbe<Void>? = nil,
        importWaitProbe: AsyncValueProbe<Void>? = nil
    ) {
        self.previewResult = previewResult
        self.previewResultsByURL = previewResultsByURL
        self.importResult = importResult
        self.importResultsByURL = importResultsByURL
        self.exportWaitProbe = exportWaitProbe
        self.previewWaitProbe = previewWaitProbe
        self.importWaitProbe = importWaitProbe
    }

    func export(
        snapshot: ScanSnapshot,
        to destinationURL: URL,
        options: ScanArchiveExportOptions
    ) async throws -> ScanArchiveExportResult {
        exportRequests.append(
            ExportRequest(
                snapshotID: snapshot.id,
                destinationURL: destinationURL,
                pathMode: options.pathMode
            ))
        if let exportWaitProbe {
            await exportWaitProbe.wait()
        }
        exportCancellationStates.append(Task.isCancelled)
        return ScanArchiveExportResult(archiveURL: destinationURL)
    }

    func previewSnapshot(from sourceURL: URL) async throws -> ScanArchivePreview {
        previewedURLs.append(sourceURL)
        if let previewWaitProbe {
            await previewWaitProbe.wait()
        }
        previewCancellationStates.append(Task.isCancelled)
        if let result = previewResultsByURL[sourceURL] {
            return result
        }
        guard let previewResult else {
            throw ScanArchiveError.invalidArchivePackage("missing spy preview result")
        }
        return previewResult
    }

    func importSnapshot(
        from sourceURL: URL,
        progressReporter: ScanArchiveProgressReporter?
    ) async throws -> ScanArchiveImportResult {
        importedURLs.append(sourceURL)
        activeImportCount += 1
        maximumConcurrentImportCount = max(maximumConcurrentImportCount, activeImportCount)
        defer { activeImportCount -= 1 }
        if let importWaitProbe {
            await importWaitProbe.wait()
        }
        importCancellationStates.append(Task.isCancelled)
        if let result = importResultsByURL[sourceURL] {
            return result
        }
        guard let importResult else {
            throw ScanArchiveError.invalidArchivePackage("missing spy import result")
        }
        return importResult
    }

    func exportRequestsSnapshot() -> [ExportRequest] {
        exportRequests
    }

    func previewedURLsSnapshot() -> [URL] {
        previewedURLs
    }

    func importedURLsSnapshot() -> [URL] {
        importedURLs
    }

    func maximumConcurrentImportsSnapshot() -> Int {
        maximumConcurrentImportCount
    }

    func exportCancellationStatesSnapshot() -> [Bool] {
        exportCancellationStates
    }

    func previewCancellationStatesSnapshot() -> [Bool] {
        previewCancellationStates
    }

    func importCancellationStatesSnapshot() -> [Bool] {
        importCancellationStates
    }
}
