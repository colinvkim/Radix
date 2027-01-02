import Foundation
import Observation

/// Moves files to the Trash or deletes them, and hides them from the scan meanwhile.
@MainActor
@Observable
final class TrashFlowController {
    struct OptimisticTrashVisibilityState: Equatable, Sendable {
        let nodes: [FileNodeRecord.ID: FileNodeRecord]
        let snapshotID: UUID?

        init(nodes: [FileNodeRecord.ID: FileNodeRecord] = [:], snapshotID: UUID? = nil) {
            self.nodes = nodes
            self.snapshotID = nodes.isEmpty ? nil : snapshotID
        }

        var nodeIDs: Set<FileNodeRecord.ID> { Set(nodes.keys) }
    }

    nonisolated struct DiscardPileTrashBatch: Sendable {
        struct Unavailable: Sendable {
            let node: FileNodeRecord
            let message: String
        }

        struct CoveredMark: Sendable {
            let node: FileNodeRecord
            let relativePath: String
        }

        let unavailable: [Unavailable]
        let resolvedURLsByOperationID: [FileNodeRecord.ID: URL]
        let coveredMarks: [FileNodeRecord.ID: [CoveredMark]]
        enum ScanDifference: Sendable {
            case changed
            /// The volume's clock is not this Mac's, so the scan time cannot be compared.
            case unverifiable
        }

        /// The newest change the confirmation read in each permanent deletion.
        /// The deletion stops at anything newer.
        let newestChanges: [FileNodeRecord.ID: PermanentDeletion.StatusTime]
        /// Permanent deletions whose contents may differ from their scan.
        let scanDifferences: [FileNodeRecord.ID: ScanDifference]

        func plannedNodes(for operations: [FileNodeRecord]) -> [FileNodeRecord] {
            operations + operations.flatMap { coveredMarks[$0.id]?.map(\.node) ?? [] }
        }

        func verifyCoveredMarks(for operation: FileNodeRecord, at destination: URL) -> [FileNodeRecord] {
            lazy var canonicalDestination = try? destination.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
            return verifyCoveredMarks(for: operation) { node, relativePath in
                let movedURL = relativePath.isEmpty ? destination : destination.appending(path: relativePath)
                if relativePath.isEmpty {
                    let original = SystemIntegration.verifyTrashIdentity(node)
                    guard original == .missingCurrentItem || original == .mismatch else { return false }
                } else {
                    // A replaced intermediate directory could redirect this path outside Trash.
                    guard let canonicalDestination,
                          let path = try? movedURL.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
                          FilePathContainment.remainder(of: path, below: canonicalDestination) != nil else { return false }
                }
                return SystemIntegration.verifyTrashIdentity(node, at: movedURL) == .matches
            }
        }

        func verifyCoveredMarks(
            for operation: FileNodeRecord, matches: (FileNodeRecord, String) -> Bool
        ) -> [FileNodeRecord] {
            (coveredMarks[operation.id] ?? []).compactMap { mark in
                matches(mark.node, mark.relativePath) ? mark.node : nil
            }
        }
    }

    struct CompletedTrashMoves {
        var operations: [FileNodeRecord] = []
        var coveredMarks: [FileNodeRecord] = []

        var affectedNodes: [FileNodeRecord] { operations + coveredMarks }
    }

    nonisolated enum DiscardPileCleanupAction: Sendable {
        case moveToTrash
        case deletePermanently
    }

    struct CompletedPermanentDeletion {
        var removedNodes: [FileNodeRecord] = []
        var incompleteNode: FileNodeRecord?
        var error: (any Error)?
    }

    @ObservationIgnored var onChange: (() -> Void)?

    private(set) var optimisticTrashVisibility = OptimisticTrashVisibilityState()

    private var confirmedTrashMoveTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var confirmedPermanentDeletion: Task<Void, Never>?
    private var postTrashRemovalTask: Task<Void, Never>?
    @ObservationIgnored private var postTrashRemovalRequests: [@MainActor () async -> Void] = []

    private(set) var isReadOnlyMode = false

    @discardableResult
    func setReadOnlyMode(_ isEnabled: Bool) -> Bool {
        guard isEnabled != isReadOnlyMode else { return true }
        guard !isMovingFiles else { return false }
        isReadOnlyMode = isEnabled
        notifyChanged()
        return true
    }

    var isDeletingPermanently: Bool { confirmedPermanentDeletion != nil }

    var isMovingFiles: Bool {
        !confirmedTrashMoveTasks.isEmpty || isDeletingPermanently || postTrashRemovalTask != nil
    }

    isolated deinit {
        cancelConfirmedFileOperations()
        cancelPostTrashSnapshotRemoval()
    }

    func cancelConfirmedTrashMoves() {
        for task in confirmedTrashMoveTasks.values { task.cancel() }
    }

    func cancelConfirmedFileOperations() {
        cancelConfirmedTrashMoves()
        confirmedPermanentDeletion?.cancel()
    }

    func cancelPostTrashSnapshotRemoval() {
        guard let task = postTrashRemovalTask else { return }
        postTrashRemovalRequests.removeAll()
        task.cancel()
        postTrashRemovalTask = nil
        notifyChanged()
    }

    @discardableResult
    func replaceOptimisticTrashVisibility(
        nodes: [FileNodeRecord.ID: FileNodeRecord],
        snapshotID: UUID?
    ) -> Bool {
        let updatedState = OptimisticTrashVisibilityState(nodes: nodes, snapshotID: snapshotID)
        guard updatedState != optimisticTrashVisibility else { return false }
        optimisticTrashVisibility = updatedState
        notifyChanged()
        return true
    }

    @discardableResult
    func clearOptimisticTrashVisibility() -> Bool {
        replaceOptimisticTrashVisibility(nodes: [:], snapshotID: nil)
    }

    func hiddenNodeIDs(in snapshotID: UUID?) -> Set<FileNodeRecord.ID> {
        guard optimisticTrashVisibility.snapshotID == snapshotID else { return [] }
        return optimisticTrashVisibility.nodeIDs
    }

    func syncOptimisticTrashVisibility(with snapshot: ScanSnapshot?) {
        guard optimisticTrashVisibility.snapshotID != nil else { return }
        guard let snapshot,
              optimisticTrashVisibility.snapshotID == snapshot.id else {
            clearOptimisticTrashVisibility()
            return
        }

        let retained = optimisticTrashVisibility.nodes.filter { id, previous in
            guard let current = snapshot.treeStore.node(id: id) else { return false }
            return DiscardPileState.Mark.matchesIdentity(of: previous, with: current)
        }
        replaceOptimisticTrashVisibility(nodes: retained, snapshotID: snapshot.id)
    }

    static func topLevelTrashNodes(
        from nodes: [FileNodeRecord],
        fileTreeStore: FileTreeStore?
    ) -> [FileNodeRecord] {
        guard let fileTreeStore else { return nodes }
        let nodesByID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return fileTreeStore.topLevelNodeIDs(from: nodes.map(\.id)).compactMap { nodesByID[$0] }
    }

    nonisolated static func fileActionError(
        for result: TrashIdentityVerificationResult,
        node: FileNodeRecord
    ) -> Error? {
        switch result {
        case .matches:
            return nil
        case .missingCurrentItem:
            return FileActionError.unavailable(path: node.url.path)
        case .missingScannedIdentity:
            return FileActionError.missingScannedIdentity(path: node.url.path)
        case .mismatch:
            return FileActionError.changedSinceScan(path: node.url.path)
        case .metadataUnavailable(let reason):
            return FileActionError.currentIdentityUnavailable(path: node.url.path, reason: reason)
        }
    }

    @discardableResult
    func hideTrashNodesDuringMove(
        _ nodes: [FileNodeRecord],
        snapshotID: UUID?,
        activeSnapshotID: UUID?,
        activeFileTreeStore: FileTreeStore?
    ) -> Bool {
        guard let snapshotID,
              activeSnapshotID == snapshotID,
              let activeFileTreeStore else {
            return false
        }

        let matched = nodes.compactMap { node -> FileNodeRecord? in
            guard let current = activeFileTreeStore.node(id: node.id),
                  DiscardPileState.Mark.matchesIdentity(of: node, with: current) else { return nil }
            return current
        }
        let nodeIDs = Set(activeFileTreeStore.topLevelNodeIDs(from: matched.map(\.id)))
        guard !nodeIDs.isEmpty else { return false }

        var hiddenNodes = optimisticTrashVisibility.snapshotID == snapshotID
            ? optimisticTrashVisibility.nodes
            : [:]
        for node in matched where nodeIDs.contains(node.id) {
            hiddenNodes[node.id] = node
        }
        replaceOptimisticTrashVisibility(nodes: hiddenNodes, snapshotID: snapshotID)
        return true
    }

    func unhideUnmovedTrashNodes(
        requestedNodes: [FileNodeRecord],
        movedNodes: [FileNodeRecord],
        snapshotID: UUID?
    ) {
        let movedNodeIDs = Set(movedNodes.map(\.id))
        let unmovedNodeIDs = Set(requestedNodes.map(\.id)).subtracting(movedNodeIDs)
        unhideTrashNodes(unmovedNodeIDs, snapshotID: snapshotID)
    }

    func unhideTrashNodes(_ nodeIDs: Set<FileNodeRecord.ID>, snapshotID: UUID?) {
        guard !nodeIDs.isEmpty, let snapshotID,
              optimisticTrashVisibility.snapshotID == snapshotID else { return }
        replaceOptimisticTrashVisibility(
            nodes: optimisticTrashVisibility.nodes.filter { !nodeIDs.contains($0.key) },
            snapshotID: snapshotID
        )
    }

    func startConfirmedMove(
        _ nodes: [FileNodeRecord],
        discardPileBatch: DiscardPileTrashBatch? = nil,
        moveToTrash: @escaping @MainActor (FileNodeRecord) async throws -> TrashMoveOutcome,
        beginMove: () -> Void,
        onFinish: @escaping @MainActor (_ requested: [FileNodeRecord], _ moved: CompletedTrashMoves, _ actionError: Error?, _ wasCancelled: Bool) -> Void
    ) {
        guard !isReadOnlyMode else {
            onFinish(nodes, CompletedTrashMoves(), FileActionError.readOnlyMode, false)
            return
        }
        guard !isDeletingPermanently else {
            onFinish(nodes, CompletedTrashMoves(), FileActionError.unsupported, false)
            return
        }
        let requestID = UUID()
        confirmedTrashMoveTasks[requestID] = Task { [weak self] in
            var moved = CompletedTrashMoves()
            var actionError: Error?
            var wasCancelled = false
            for node in nodes {
                do {
                    try Task.checkCancellation()
                    let outcome = try await moveToTrash(node)
                    if let identityError = Self.fileActionError(for: outcome.verification, node: node) {
                        actionError = identityError
                        break
                    }
                    moved.operations.append(node)
                    if let discardPileBatch, discardPileBatch.coveredMarks[node.id] != nil, let destination = outcome.destination {
                        let covered = await Task.detached(priority: .userInitiated) {
                            discardPileBatch.verifyCoveredMarks(for: node, at: destination)
                        }.value
                        moved.coveredMarks.append(contentsOf: covered)
                    }
                } catch is CancellationError {
                    wasCancelled = true
                    break
                } catch {
                    actionError = error
                    break
                }
            }

            onFinish(nodes, moved, actionError, wasCancelled)
            self?.confirmedTrashMoveTasks.removeValue(forKey: requestID)
            self?.notifyChanged()
        }
        beginMove()
        notifyChanged()
    }

    func startPermanentDeletion(
        _ nodes: [FileNodeRecord],
        batch: DiscardPileTrashBatch,
        delete: @escaping AppSystemActions.DeletePermanently,
        onFinish: @escaping @MainActor (CompletedPermanentDeletion) -> Void
    ) {
        guard !isReadOnlyMode, !isMovingFiles else {
            let error: FileActionError = isReadOnlyMode ? .readOnlyMode : .unsupported
            onFinish(CompletedPermanentDeletion(error: error))
            return
        }

        confirmedPermanentDeletion = Task(priority: .userInitiated) { [weak self] in
            var completed = CompletedPermanentDeletion()
            var changeCheck = PermanentDeletion.ChangeCheck()
            for node in nodes {
                do {
                    try Task.checkCancellation()
                    guard let url = batch.resolvedURLsByOperationID[node.id],
                          let newestChange = batch.newestChanges[node.id] else {
                        throw FileActionError.unsupported
                    }
                    switch try await delete(
                        node, url, newestChange, &changeCheck, { batch.verifyCoveredMarks(for: node, matches: $0) }
                    ) {
                    case .removed(let coveredMarks):
                        completed.removedNodes.append(node)
                        completed.removedNodes.append(contentsOf: coveredMarks)
                        continue
                    case .unchanged(let verification):
                        completed.error = Self.fileActionError(for: verification, node: node)
                    case .changedAfterConfirmation:
                        completed.error = FileActionError.changedAfterConfirmation(path: node.url.path)
                    case .incomplete(let error):
                        completed.incompleteNode = node
                        if !(error is CancellationError) { completed.error = error }
                    }
                } catch is CancellationError {
                    break
                } catch {
                    completed.error = error
                }
                break
            }
            self?.confirmedPermanentDeletion = nil
            onFinish(completed)
            self?.notifyChanged()
        }
        notifyChanged()
    }

    func enqueuePostTrashSnapshotRemoval(_ removal: @escaping @MainActor () async -> Void) {
        postTrashRemovalRequests.append(removal)
        guard postTrashRemovalTask == nil else { return }

        postTrashRemovalTask = Task { [weak self] in
            while !Task.isCancelled, let removal = self?.postTrashRemovalRequests.first {
                self?.postTrashRemovalRequests.removeFirst()
                await removal()
            }
            guard !Task.isCancelled else { return }
            self?.postTrashRemovalTask = nil
            self?.notifyChanged()
        }
        notifyChanged()
    }

    private func notifyChanged() {
        onChange?()
    }
}
