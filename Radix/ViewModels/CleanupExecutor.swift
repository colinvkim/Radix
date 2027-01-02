import Foundation

/// Runs a confirmed cleanup, then updates the scan, the Discard Pile and the cached scans to match.
@MainActor
final class CleanupExecutor {
    /// Starts the scan again when it can't be updated, or returns `false` if that isn't possible now.
    typealias RestartScan = @MainActor (ScanTarget, ScanSnapshot?, ScanCoordinator.ScanCompletion?) -> Bool

    /// Files are gone, and the Discard Pile is up to date.
    var onFilesRemoved: (() -> Void)?
    var onMove: ((_ nodes: [FileNodeRecord], _ tree: FileTreeStore?) -> Void)?
    var onDeletionFinished: (() -> Void)?
    var onError: ((any Error) -> Void)?

    private let systemActions: AppSystemActions
    private let trashFlow: TrashFlowController
    private let discardPile: DiscardPileModel
    private let scanCoordinator: ScanCoordinator
    private let navigation: WorkspaceNavigationModel
    private let sidebar: SidebarModel
    private let cache: SidebarScanCacheController
    private let restartScan: RestartScan

    init(
        systemActions: AppSystemActions,
        trashFlow: TrashFlowController,
        discardPile: DiscardPileModel,
        scanCoordinator: ScanCoordinator,
        navigation: WorkspaceNavigationModel,
        sidebar: SidebarModel,
        cache: SidebarScanCacheController,
        restartScan: @escaping RestartScan
    ) {
        self.systemActions = systemActions
        self.trashFlow = trashFlow
        self.discardPile = discardPile
        self.scanCoordinator = scanCoordinator
        self.navigation = navigation
        self.sidebar = sidebar
        self.cache = cache
        self.restartScan = restartScan
    }

    func moveToTrash(
        _ nodes: [FileNodeRecord],
        discardPileBatch: TrashFlowController.DiscardPileTrashBatch?
    ) {
        let originalSnapshot = scanCoordinator.snapshot
        let originalSnapshotID = originalSnapshot?.id
        let statsFileTreeStore = originalSnapshot?.treeStore

        trashFlow.startConfirmedMove(
            nodes,
            discardPileBatch: discardPileBatch,
            moveToTrash: systemActions.moveToTrash,
            beginMove: {
                let didHide = trashFlow.hideTrashNodesDuringMove(
                    discardPileBatch?.plannedNodes(for: nodes) ?? nodes,
                    snapshotID: originalSnapshotID,
                    activeSnapshotID: scanCoordinator.snapshot?.id,
                    activeFileTreeStore: statsFileTreeStore
                )
                if didHide, let statsFileTreeStore {
                    reconcileNavigationForHiddenNodes(
                        hiddenNodeIDs: trashFlow.hiddenNodeIDs(in: scanCoordinator.snapshot?.id),
                        fileTreeStore: statsFileTreeStore
                    )
                }
            },
            onFinish: { [weak self] requested, moved, actionError, _ in
                self?.finishConfirmedTrashMove(
                    requestedNodes: requested,
                    moved: moved,
                    actionError: actionError,
                    originalSnapshot: originalSnapshot,
                    discardPileBatch: discardPileBatch
                )
            }
        )
    }

    func deletePermanently(_ nodes: [FileNodeRecord], batch: TrashFlowController.DiscardPileTrashBatch) {
        let originalSnapshot = scanCoordinator.snapshot
        trashFlow.startPermanentDeletion(
            nodes, batch: batch, delete: systemActions.deletePermanently
        ) { [weak self] completed in
            self?.finishPermanentDeletion(
                completed, batch: batch, originalSnapshot: originalSnapshot
            )
        }
    }

    private func finishConfirmedTrashMove(
        requestedNodes: [FileNodeRecord],
        moved: TrashFlowController.CompletedTrashMoves,
        actionError: Error?,
        originalSnapshot: ScanSnapshot?,
        discardPileBatch: TrashFlowController.DiscardPileTrashBatch?
    ) {
        let originalSnapshotID = originalSnapshot?.id
        let affectedMovedNodes = moved.affectedNodes
        if !moved.operations.isEmpty {
            reconcileRemovedFiles(
                affectedMovedNodes, originalSnapshot: originalSnapshot, discardPileBatch: discardPileBatch
            )
            onMove?(moved.operations, originalSnapshot?.treeStore)
        }

        trashFlow.unhideUnmovedTrashNodes(
            requestedNodes: discardPileBatch?.plannedNodes(for: requestedNodes) ?? requestedNodes,
            movedNodes: affectedMovedNodes,
            snapshotID: originalSnapshotID
        )
        if let actionError { onError?(actionError) }
    }

    private func finishPermanentDeletion(
        _ completed: TrashFlowController.CompletedPermanentDeletion,
        batch: TrashFlowController.DiscardPileTrashBatch,
        originalSnapshot: ScanSnapshot?
    ) {
        reconcileRemovedFiles(
            completed.removedNodes,
            originalSnapshot: originalSnapshot,
            discardPileBatch: batch,
            incompleteNode: completed.incompleteNode
        )
        if let error = completed.error { onError?(error) }
        onDeletionFinished?()
    }

    private func reconcileRemovedFiles(
        _ removedNodes: [FileNodeRecord],
        originalSnapshot: ScanSnapshot?,
        discardPileBatch: TrashFlowController.DiscardPileTrashBatch?,
        incompleteNode: FileNodeRecord? = nil
    ) {
        guard !removedNodes.isEmpty || incompleteNode != nil else { return }
        discardPile.invalidateHistory()
        cache.clearCache()
        reconcileScanAfterTrash(
            removedNodes,
            resolvedURLs: discardPileBatch?.resolvedURLsByOperationID ?? [:],
            originalSnapshotID: originalSnapshot?.id,
            nodesNeedingRescan: [incompleteNode].compactMap { $0 }
        )
        if !removedNodes.isEmpty {
            discardPile.removeMoved(
                removedNodes, from: originalSnapshot, includeSnapshotDescendants: discardPileBatch == nil
            )
        }
        onFilesRemoved?()
    }

    private func reconcileScanAfterTrash(
        _ movedNodes: [FileNodeRecord],
        resolvedURLs: [FileNodeRecord.ID: URL],
        originalSnapshotID: UUID?,
        nodesNeedingRescan: [FileNodeRecord]
    ) {
        guard let target = scanCoordinator.selectedTarget else { return }
        let snapshot = scanCoordinator.snapshot
        let isWholeScanInProgress = scanCoordinator.isWholeScanInProgress
        guard snapshot?.source.allowsFileMutation ?? isWholeScanInProgress else { return }

        func restart() -> Bool {
            restartScan(target, snapshot, scanCoordinator.activeScanCompletion)
        }

        let resolvedTargetPath = resolvedURLs.isEmpty ? target.id : Self.resolvedScanPath(target.url)
        func alternatePathEntries(for node: FileNodeRecord) -> [(id: String, node: FileNodeRecord)] {
            guard let resolvedPath = resolvedURLs[node.id]?.path else { return [] }
            var paths = [resolvedPath]
            if let alternate = TrashSafetyPolicy.alternateStartupVolumePath(for: resolvedPath) {
                paths.append(alternate)
            }
            if resolvedTargetPath != target.id, Self.path(resolvedPath, isWithin: resolvedTargetPath) {
                paths.append(target.id + resolvedPath.dropFirst(resolvedTargetPath.count))
            }
            return paths.filter { $0 != node.id }.map { (id: $0, node: node) }
        }
        func pathEntries(for nodes: [FileNodeRecord]) -> [(id: String, node: FileNodeRecord)] {
            nodes.map { (id: $0.id, node: $0) } + nodes.flatMap { alternatePathEntries(for: $0) }
        }
        let paths = pathEntries(for: movedNodes)
        let rescanPaths = pathEntries(for: nodesNeedingRescan)
        let targetPaths = [target.id, resolvedTargetPath]
        let rootMayHaveMoved = (paths + rescanPaths).contains { id, node in
            targetPaths.contains { targetPath in
                id == targetPath || (node.isDirectory && !node.isSymbolicLink && Self.path(targetPath, isWithin: id))
            }
        }
        if rootMayHaveMoved {
            let rootStillValid = snapshot.map {
                systemActions.verifyTrashIdentity($0.root) == .matches
            } ?? systemActions.fileExists(target.url)
            if !rootStillValid {
                clearScan(target)
                return
            }
        }

        if rescanPaths.contains(where: { entry in
            targetPaths.contains { path in
                Self.path(entry.id, isWithin: path) || Self.path(path, isWithin: entry.id)
            }
        }) {
            if !restart() { clearScan(target) }
            return
        }

        if isWholeScanInProgress,
           rootMayHaveMoved || paths.contains(where: { Self.path($0.id, isWithin: target.id) }) {
            if restart() { return }
            scanCoordinator.stopScan()
        }

        guard let snapshot else { return }
        let tree = snapshot.treeStore
        let sameSnapshot = originalSnapshotID == snapshot.id
        var summarized: [FileNodeRecord] = []
        var alternateMatches: [FileNodeRecord] = []
        var matchedIDs: Set<FileNodeRecord.ID> = []
        let matched = paths.compactMap { id, moved -> FileNodeRecord? in
            if let current = tree.node(id: id) {
                let isAlternatePath = id != moved.id
                guard !matchedIDs.contains(id), matchesMovedNode(
                    moved, current: current, sameSnapshot: sameSnapshot, requiresMissingPath: isAlternatePath
                ) else { return nil }
                if isAlternatePath { alternateMatches.append(current) }
                matchedIDs.insert(id)
                return current
            }
            if let ancestor = summarizedAncestor(of: id, in: tree) { summarized.append(ancestor) }
            return nil
        }
        if matched.contains(where: { $0.id == target.id }) {
            clearScan(target)
            return
        }

        if !summarized.isEmpty {
            cache.invalidateDisplayedNodes(summarized, in: snapshot)
            if restart() { return }
        }
        guard !matched.isEmpty else { return }

        cache.invalidateDisplayedNodes(matched, in: snapshot)
        let fallbackFocusID = matched.lazy.compactMap { self.postTrashFocusFallbackID(for: $0) }.first
        trashFlow.hideTrashNodesDuringMove(
            matched,
            snapshotID: snapshot.id,
            activeSnapshotID: snapshot.id,
            activeFileTreeStore: tree
        )
        enqueuePostTrashSnapshotRemoval(
            movedNodes: movedNodes + alternateMatches,
            hiddenIDs: Set(matched.map(\.id)),
            sameSnapshot: sameSnapshot,
            fallbackFocusID: fallbackFocusID
        )
    }

    private static func resolvedScanPath(_ url: URL) -> String {
        let path = url.path
        var ancestor = URL(filePath: path)
        // The move may have removed the scan root or one of its parents.
        while ancestor.path != "/" {
            if let resolved = try? ancestor.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath {
                return resolved + path.dropFirst(ancestor.path.count)
            }
            ancestor.deleteLastPathComponent()
        }
        return path
    }

    private func matchesMovedNode(
        _ moved: FileNodeRecord,
        current: FileNodeRecord,
        sameSnapshot: Bool,
        requiresMissingPath: Bool = false
    ) -> Bool {
        if let movedIdentity = moved.fileIdentity, let currentIdentity = current.fileIdentity,
           movedIdentity.hasConflictingTrashEvidence(with: currentIdentity) { return false }
        if moved.fileIdentity == current.fileIdentity {
            guard moved.fileIdentity != nil || sameSnapshot else { return false }
            return !requiresMissingPath || systemActions.verifyTrashIdentity(current) == .missingCurrentItem
        }
        guard let movedIdentity = moved.fileIdentity, let currentIdentity = current.fileIdentity,
              movedIdentity.isFileSystemIdentity != currentIdentity.isFileSystemIdentity else { return false }
        return systemActions.verifyTrashIdentity(current) == .missingCurrentItem
    }

    private func summarizedAncestor(of path: String, in tree: FileTreeStore) -> FileNodeRecord? {
        var ancestorPath = FilePathContainment.parentPath(of: path)
        while let parent = ancestorPath {
            if let ancestor = tree.node(id: parent) { return ancestor.isAutoSummarized ? ancestor : nil }
            ancestorPath = FilePathContainment.parentPath(of: parent)
        }
        return nil
    }

    func clearScan(_ target: ScanTarget) {
        trashFlow.cancelPostTrashSnapshotRemoval()
        scanCoordinator.clearScan()
        navigation.reset()
        if sidebar.activeTargetID == target.id {
            sidebar.setActiveTargetID(nil)
        }
        cache.clearDisplayedSnapshot()
    }

    private static func path(_ path: String, isWithin root: String) -> Bool {
        root == "/" || path == root || FilePathContainment.remainder(of: path, below: root) != nil
    }

    private func postTrashFocusFallbackID(for node: FileNodeRecord) -> FileNodeRecord.ID? {
        guard let treeStore = scanCoordinator.fileTreeStore,
              treeStore.isAncestor(node.id, of: navigation.focusedNodeID) else {
            return nil
        }

        return treeStore.parent(of: node.id)?.id ?? treeStore.root.id
    }

    private func enqueuePostTrashSnapshotRemoval(
        movedNodes: [FileNodeRecord],
        hiddenIDs: Set<FileNodeRecord.ID>,
        sameSnapshot: Bool,
        fallbackFocusID: FileNodeRecord.ID?
    ) {
        let snapshotID = scanCoordinator.snapshot?.id
        trashFlow.enqueuePostTrashSnapshotRemoval { [weak self, scanCoordinator] in
            guard scanCoordinator.snapshot?.id == snapshotID else { return }
            let didRemove = await scanCoordinator.removeNodesFromCurrentSnapshot(movedNodes) { [weak self] moved, current in
                self?.matchesMovedNode(moved, current: current, sameSnapshot: sameSnapshot) == true
            }
            guard !Task.isCancelled, let self else { return }
            trashFlow.unhideTrashNodes(hiddenIDs, snapshotID: snapshotID)

            if didRemove,
               let fallbackFocusID,
               scanCoordinator.fileTreeStore?.node(id: fallbackFocusID) != nil {
                navigation.setFocusedNodeID(fallbackFocusID)
            }
            navigation.reconcileAfterSnapshotApplied(scanCoordinator.snapshot)
        }
    }

    private func reconcileNavigationForHiddenNodes(
        hiddenNodeIDs: Set<FileNodeRecord.ID>,
        fileTreeStore: FileTreeStore
    ) {
        guard !hiddenNodeIDs.isEmpty else { return }
        let hiddenNodes = fileTreeStore.preparedNodeSet(for: hiddenNodeIDs)

        if let focusedNodeID = navigation.focusedNodeID,
           fileTreeStore.isNodeOrDescendant(focusedNodeID, of: hiddenNodes) {
            navigation.setFocusedNodeID(
                hiddenNodeFocusFallbackID(
                    for: focusedNodeID,
                    hiddenNodes: hiddenNodes,
                    fileTreeStore: fileTreeStore
                )
            )
        }

        if navigation.selectedNodeIDs.contains(where: { selectedNodeID in
               fileTreeStore.isNodeOrDescendant(selectedNodeID, of: hiddenNodes)
           }) {
            navigation.clearSelection()
        }

        navigation.reconcileFocusHistory(excluding: hiddenNodeIDs)
    }

    private func hiddenNodeFocusFallbackID(
        for nodeID: FileNodeRecord.ID,
        hiddenNodes: PreparedFileTreeNodeSet,
        fileTreeStore: FileTreeStore
    ) -> FileNodeRecord.ID? {
        var parentID = fileTreeStore.parent(of: nodeID)?.id
        while let candidateID = parentID {
            if !fileTreeStore.isNodeOrDescendant(candidateID, of: hiddenNodes) {
                return candidateID
            }
            parentID = fileTreeStore.parent(of: candidateID)?.id
        }
        return fileTreeStore.rootID
    }
}
