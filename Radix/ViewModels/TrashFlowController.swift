import Combine
import Foundation

struct DiscardPileState: Equatable, Sendable {
    struct Mark: Equatable, Sendable {
        enum IdentityComparison {
            case same
            case different
            case unknown
        }

        let node: FileNodeRecord
        let unidentifiedTreeID: UUID?
        /// Changes after this time may be missing from the scan that recorded `node`.
        let scannedAt: Date

        init(node: FileNodeRecord, treeID: UUID? = nil, scannedAt: Date) {
            self.node = node
            unidentifiedTreeID = node.fileIdentity == nil ? treeID : nil
            self.scannedAt = scannedAt
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.node == rhs.node && lhs.unidentifiedTreeID == rhs.unidentifiedTreeID
                && lhs.scannedAt == rhs.scannedAt
                && lhs.node.fileIdentity?.birthTime == rhs.node.fileIdentity?.birthTime
                && lhs.node.fileIdentity?.trashResourceIdentifier == rhs.node.fileIdentity?.trashResourceIdentifier
        }

        func matches(_ current: FileNodeRecord, treeID: UUID) -> Bool {
            guard node.id == current.id else { return false }
            if node.fileIdentity == nil {
                return unidentifiedTreeID == treeID && current.fileIdentity == nil
            }
            return Self.matchesIdentity(of: node, with: current)
        }

        static func matchesIdentity(of original: FileNodeRecord, with current: FileNodeRecord) -> Bool {
            compareIdentity(of: original, with: current) == .same
        }

        static func compareIdentity(of original: FileNodeRecord, with current: FileNodeRecord) -> IdentityComparison {
            guard original.id == current.id else { return .different }
            guard let first = original.fileIdentity, let second = current.fileIdentity else {
                return original.fileIdentity == current.fileIdentity ? .same : .different
            }
            guard !first.hasConflictingTrashEvidence(with: second) else { return .different }
            if first == second { return .same }
            guard !original.isSymbolicLink, !current.isSymbolicLink,
                  first.isFileSystemIdentity != second.isFileSystemIdentity else { return .different }
            if let identifier = first.trashResourceIdentifier, identifier == second.trashResourceIdentifier {
                return .same
            }
            if let firstDarwin = first.darwinIdentity, let secondDarwin = second.darwinIdentity {
                return firstDarwin == secondDarwin ? .same : .different
            }
            if let firstNative = first.scanFileSystemIdentity, let secondNative = second.scanFileSystemIdentity {
                return firstNative == secondNative ? .same : .different
            }
            return .unknown
        }
    }

    /// The marked nodes that are still the same ones in a tree.
    struct Matches {
        let treeContentID: UUID
        var nodeIDs: Set<FileNodeRecord.ID>
    }

    /// What was worked out from the marks, shared by copies of the state.
    private final class Cache {
        var contents: DiscardPileSnapshot?
        var matches: Matches?

        init(matches: Matches?) {
            self.matches = matches
        }
    }

    let marks: [Mark]
    private let cache: Cache

    /// `matches` saves comparing every mark with a tree when its result is already known.
    init(marks: [Mark] = [], matches: Matches? = nil) {
        self.marks = marks
        cache = Cache(matches: matches)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.marks == rhs.marks }

    var contents: DiscardPileSnapshot {
        if let contents = cache.contents { return contents }
        let nodes = marks.map(\.node)
        let contents = DiscardPileSnapshot(nodes: nodes, summary: DiscardPileSummary(nodes: nodes))
        cache.contents = contents
        return contents
    }

    var nodes: [FileNodeRecord] { contents.nodes }
    var nodeIDs: [FileNodeRecord.ID] { marks.map(\.node.id) }
    var isEmpty: Bool { marks.isEmpty }

    func matchingNodeIDs(in snapshot: ScanSnapshot?) -> Set<FileNodeRecord.ID> {
        guard let snapshot, snapshot.isComplete, snapshot.source.allowsFileMutation else { return [] }
        let tree = snapshot.treeStore
        if let matches = cache.matches, matches.treeContentID == tree.contentID { return matches.nodeIDs }
        let nodeIDs = Set(marks.compactMap { mark -> FileNodeRecord.ID? in
            guard let current = tree.node(id: mark.node.id),
                  mark.matches(current, treeID: tree.contentID) else { return nil }
            return current.id
        })
        cache.matches = Matches(treeContentID: tree.contentID, nodeIDs: nodeIDs)
        return nodeIDs
    }

    func removing(_ nodeIDs: Set<FileNodeRecord.ID>) -> DiscardPileState {
        var marks = marks
        if nodeIDs.count == 1, let nodeID = nodeIDs.first {
            guard let offset = marks.firstIndex(where: { $0.node.hasID(nodeID) }) else { return self }
            marks.remove(at: offset)
        } else {
            marks.removeAll { nodeIDs.contains($0.node.id) }
        }
        var matches = cache.matches
        for nodeID in nodeIDs { matches?.nodeIDs.remove(nodeID) }
        return DiscardPileState(marks: marks, matches: matches)
    }
}

@MainActor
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
                          path.hasPrefix(canonicalDestination + "/") else { return false }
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

    nonisolated struct PendingTrashSelection: Sendable {
        enum Scope: Sendable {
            case directMove
            case discardPile(DiscardPileCleanupAction, DiscardPileTrashBatch)
        }

        let nodes: [FileNodeRecord]
        let scope: Scope

        init(nodes: [FileNodeRecord], scope: Scope = .directMove) {
            self.nodes = nodes
            self.scope = scope
        }

        var action: DiscardPileCleanupAction {
            guard case .discardPile(let action, _) = scope else { return .moveToTrash }
            return action
        }

        var discardPileBatch: DiscardPileTrashBatch? {
            guard case .discardPile(_, let batch) = scope else { return nil }
            return batch
        }
    }

    struct PendingCloudFileAction {
        enum Kind: Equatable {
            case addToDiscardPile
            case moveToTrash
            case deletePermanently
        }

        enum Request {
            case addToDiscardPile([FileNodeRecord])
            case cleanup(PendingTrashSelection)
        }

        let request: Request
        let cloudImpact: CloudStorageLocation.Impact

        var nodes: [FileNodeRecord] {
            switch request {
            case .addToDiscardPile(let nodes): nodes
            case .cleanup(let selection): selection.nodes
            }
        }

        var kind: Kind {
            switch request {
            case .addToDiscardPile: .addToDiscardPile
            case .cleanup(let selection): selection.action == .moveToTrash ? .moveToTrash : .deletePermanently
            }
        }
    }

    struct CompletedPermanentDeletion {
        var removedNodes: [FileNodeRecord] = []
        var incompleteNode: FileNodeRecord?
        var error: (any Error)?
    }

    var onChange: (() -> Void)?

    var pendingTrashSelection: PendingTrashSelection? {
        didSet { notifyChanged() }
    }

    var pendingCloudFileAction: PendingCloudFileAction? {
        didSet { notifyChanged() }
    }

    @Published private(set) var discardPile: DiscardPileState {
        didSet { notifyChanged() }
    }
    var onDiscardPileChange: ((DiscardPileState) -> Void)?

    let discardPileUndoManager = UndoManager()

    private var historyNotifications = Set<AnyCancellable>()

    private(set) var optimisticTrashVisibility = OptimisticTrashVisibilityState()

    private var confirmedTrashMoveTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var confirmedPermanentDeletion: Task<Void, Never>?
    private var postTrashRemovalTask: Task<Void, Never>?
    private var postTrashRemovalRequests: [@MainActor () async -> Void] = []

    private(set) var isReadOnlyMode = false

    @discardableResult
    func setReadOnlyMode(_ isEnabled: Bool) -> Bool {
        guard isEnabled != isReadOnlyMode else { return true }
        guard !isMovingFiles else { return false }
        isReadOnlyMode = isEnabled
        if isEnabled {
            pendingTrashSelection = nil
            pendingCloudFileAction = nil
        }
        notifyChanged()
        return true
    }

    var isDeletingPermanently: Bool { confirmedPermanentDeletion != nil }

    var isMovingFiles: Bool {
        !confirmedTrashMoveTasks.isEmpty || isDeletingPermanently || postTrashRemovalTask != nil
    }

    init(
        pendingTrashSelection: PendingTrashSelection? = nil,
        pendingCloudFileAction: PendingCloudFileAction? = nil,
        discardPile: DiscardPileState = DiscardPileState()
    ) {
        self.pendingTrashSelection = pendingTrashSelection
        self.pendingCloudFileAction = pendingCloudFileAction
        self.discardPile = discardPile
        discardPileUndoManager.groupsByEvent = false
        discardPileUndoManager.levelsOfUndo = 50
        NotificationCenter.default.publisher(
            for: .NSUndoManagerDidUndoChange,
            object: discardPileUndoManager
        )
        .merge(with: NotificationCenter.default.publisher(
            for: .NSUndoManagerDidRedoChange,
            object: discardPileUndoManager
        ))
        .sink { [weak self] _ in self?.notifyChanged() }
        .store(in: &historyNotifications)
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

    func stageTrashRequest(
        for nodes: [FileNodeRecord],
        activeTarget: ScanTarget?,
        trashSafetyPolicy: TrashSafetyPolicy,
        fileTreeStore: FileTreeStore?
    ) throws {
        guard !isReadOnlyMode else { throw FileActionError.readOnlyMode }
        guard nodes.allSatisfy({
            $0.supportsMoveToTrash(activeTarget: activeTarget, trashSafetyPolicy: trashSafetyPolicy)
        }) else {
            throw FileActionError.unsupported
        }

        let trashNodes = Self.topLevelTrashNodes(from: nodes, fileTreeStore: fileTreeStore)
        pendingTrashSelection = PendingTrashSelection(nodes: trashNodes)
    }

    nonisolated static func prepareDiscardPileTrashRequest(
        marks: [DiscardPileState.Mark],
        action: DiscardPileCleanupAction = .moveToTrash,
        trashSafetyPolicy: TrashSafetyPolicy,
        verifyIdentity: (FileNodeRecord) -> TrashIdentityVerificationResult,
        inspectContents: (URL) throws -> PermanentDeletion.Inspection
    ) throws -> PendingTrashSelection {
        guard !marks.isEmpty else { throw FileActionError.noSelection }
        let nodes = marks.map(\.node)

        var unavailable: [DiscardPileTrashBatch.Unavailable] = []
        var eligible: [(node: FileNodeRecord, resolvedURL: URL)] = []
        for node in nodes {
            try Task.checkCancellation()
            let message: String?
            let isDirectory = node.isDirectory && !node.isSymbolicLink
            let isProtected = switch action {
            case .moveToTrash: trashSafetyPolicy.blockReason(for: node.url) != nil
            case .deletePermanently: trashSafetyPolicy.blocksPermanentDeletion(at: node.url, isDirectory: isDirectory)
            }
            if !node.supportsFileActions || isProtected {
                message = FileActionError.unsupported.localizedDescription
            } else {
                let hasIdentity = switch action {
                case .moveToTrash: node.fileIdentity != nil
                case .deletePermanently: node.fileIdentity?.scanFileSystemIdentity?.birthTime != nil
                }
                let result = hasIdentity ? verifyIdentity(node) : .missingScannedIdentity
                switch result {
                case .mismatch, .missingScannedIdentity:
                    message = String(localized: "Radix can’t verify this mark. Scan the item and mark it again.")
                default:
                    message = Self.fileActionError(for: result, node: node)?.localizedDescription
                }
            }
            if let message {
                unavailable.append(.init(node: node, message: message))
            } else {
                let url = URL(filePath: node.url.path)
                // Canonical paths recover the on-disk spelling without following
                // a final symlink or treating distinct hard links as one entry.
                let path = (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.path
                let resolvedURL = URL(filePath: path)
                if action == .deletePermanently,
                   trashSafetyPolicy.blocksPermanentDeletion(at: resolvedURL, isDirectory: isDirectory) {
                    unavailable.append(.init(node: node, message: FileActionError.unsupported.localizedDescription))
                } else {
                    eligible.append((node, resolvedURL))
                }
            }
        }

        let entriesByPath = Dictionary(eligible.map { ($0.resolvedURL.path, $0.node) }, uniquingKeysWith: { first, _ in first })
        var operations: [(node: FileNodeRecord, resolvedURL: URL)] = []
        var coveredMarks: [FileNodeRecord.ID: [DiscardPileTrashBatch.CoveredMark]] = [:]
        for (node, resolvedURL) in eligible {
            try Task.checkCancellation()
            let path = resolvedURL.path
            var covering = (id: entriesByPath[path]?.id ?? node.id, path: path)
            var parent = path
            while let separator = parent.lastIndex(of: "/"), separator != parent.startIndex {
                parent = String(parent[..<separator])
                if let ancestor = entriesByPath[parent], ancestor.isDirectory, !ancestor.isSymbolicLink {
                    covering = (ancestor.id, parent)
                }
            }
            if covering.id == node.id {
                operations.append((node, resolvedURL))
            } else {
                let relativePath = path == covering.path ? "" : String(path.dropFirst(covering.path.count + 1))
                coveredMarks[covering.id, default: []].append(.init(node: node, relativePath: relativePath))
            }
        }

        var newestChanges: [FileNodeRecord.ID: PermanentDeletion.StatusTime] = [:]
        var scanDifferences: [FileNodeRecord.ID: DiscardPileTrashBatch.ScanDifference] = [:]
        if action == .deletePermanently {
            let scanDates = Dictionary(uniqueKeysWithValues: marks.map { ($0.node.id, $0.scannedAt) })
            var checked: [(node: FileNodeRecord, resolvedURL: URL)] = []
            for (node, resolvedURL) in operations {
                do {
                    let inspection = try inspectContents(resolvedURL)
                    newestChanges[node.id] = inspection.newestChange
                    switch inspection.changed(since: scanDates[node.id] ?? .distantPast) {
                    case true?: scanDifferences[node.id] = .changed
                    case nil: scanDifferences[node.id] = .unverifiable
                    case false?: break
                    }
                    checked.append((node, resolvedURL))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let skipped = [node] + (coveredMarks.removeValue(forKey: node.id) ?? []).map(\.node)
                    unavailable += skipped.map { .init(node: $0, message: error.localizedDescription) }
                }
            }
            operations = checked
        }
        return PendingTrashSelection(
            nodes: operations.map(\.node),
            scope: .discardPile(action, DiscardPileTrashBatch(
                unavailable: unavailable,
                resolvedURLsByOperationID: Dictionary(uniqueKeysWithValues: operations.map { ($0.node.id, $0.resolvedURL) }),
                coveredMarks: coveredMarks,
                newestChanges: newestChanges,
                scanDifferences: scanDifferences
            ))
        )
    }

    func invalidateDiscardPileHistory() {
        guard discardPileUndoManager.canUndo || discardPileUndoManager.canRedo else { return }
        discardPileUndoManager.removeAllActions()
        notifyChanged()
    }

    func replaceDiscardPile(_ state: DiscardPileState) {
        invalidateDiscardPileHistory()
        guard state != discardPile else { return }
        publishDiscardPile(state)
    }

    func discardPileAdding(
        _ validatedNodes: [FileNodeRecord],
        in snapshot: ScanSnapshot
    ) -> (pile: DiscardPileState, addedNodeIDs: Set<FileNodeRecord.ID>, newNodeIDs: Set<FileNodeRecord.ID>) {
        let tree = snapshot.treeStore
        let matchesTree = snapshot.isComplete && snapshot.source.allowsFileMutation
        var updated = discardPile.marks
        var matchingIDs = discardPile.matchingNodeIDs(in: snapshot)
        let hasOnlyMatchingMarks = matchingIDs.count == updated.count
        // Rarely needed, and slow to make for a large pile.
        lazy var existingOffsets = Dictionary(
            uniqueKeysWithValues: discardPile.marks.enumerated().map { ($0.element.node.id, $0.offset) }
        )
        var newOffsets: [FileNodeRecord.ID: Int] = [:]
        var addedNodeIDs: Set<FileNodeRecord.ID> = []
        for node in validatedNodes {
            let nodeID = node.id
            let mark = DiscardPileState.Mark(node: node, treeID: tree.contentID, scannedAt: snapshot.treeReadStartedAt)
            let mayBeMarked = !hasOnlyMatchingMarks || matchingIDs.contains(nodeID)
            if let offset = newOffsets[nodeID] ?? (mayBeMarked ? existingOffsets[nodeID] : nil) {
                guard !updated[offset].matches(node, treeID: tree.contentID) else { continue }
                updated[offset] = mark
            } else {
                newOffsets[nodeID] = updated.count
                updated.append(mark)
            }
            addedNodeIDs.insert(nodeID)
            if matchesTree, let current = tree.node(id: nodeID), mark.matches(current, treeID: tree.contentID) {
                matchingIDs.insert(nodeID)
            } else {
                matchingIDs.remove(nodeID)
            }
        }

        let incomingIDs = Set(validatedNodes.map(\.id))
        let matches = { DiscardPileState.Matches(treeContentID: tree.contentID, nodeIDs: $0) }
        guard tree.areNested(
            tree.preparedNodeSet(for: matchingIDs), changed: tree.preparedNodeSet(for: incomingIDs)
        ) else {
            return (
                DiscardPileState(marks: updated, matches: matchesTree ? matches(matchingIDs) : nil),
                addedNodeIDs,
                Set(newOffsets.keys)
            )
        }

        let offsets = existingOffsets.merging(newOffsets) { _, new in new }
        var retainedIDs = matchingIDs
        let retainedMarks = updated.filter { mark in
            guard matchingIDs.contains(mark.node.id) else { return true }
            var parent = tree.parent(of: mark.node.id)
            while let ancestor = parent {
                if matchingIDs.contains(ancestor.id),
                   let offset = offsets[ancestor.id],
                   ancestor.isDirectory, !ancestor.isSymbolicLink,
                   incomingIDs.contains(ancestor.id) || incomingIDs.contains(mark.node.id),
                   updated[offset].node.fileIdentity != nil || mark.node.fileIdentity == nil {
                    retainedIDs.remove(mark.node.id)
                    addedNodeIDs.remove(mark.node.id)
                    return false
                }
                parent = tree.parent(of: ancestor.id)
            }
            return true
        }
        return (
            DiscardPileState(marks: retainedMarks, matches: matches(retainedIDs)),
            addedNodeIDs,
            addedNodeIDs.filter { newOffsets[$0] != nil }
        )
    }

    func removeMovedDiscardPileNodes(
        _ movedNodes: [FileNodeRecord],
        from originalSnapshot: ScanSnapshot?,
        includeSnapshotDescendants: Bool
    ) {
        guard !discardPile.isEmpty else { return }
        let removedByID = Dictionary(movedNodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let tree = originalSnapshot?.treeStore
        let removedSubtrees: PreparedFileTreeNodeSet? = if includeSnapshotDescendants, let tree {
            tree.preparedNodeSet(for: Set(movedNodes.compactMap { node in
                guard node.isDirectory, !node.isSymbolicLink,
                      let current = tree.node(id: node.id),
                      DiscardPileState.Mark.matchesIdentity(of: node, with: current) else { return nil }
                return node.id
            }))
        } else {
            nil
        }

        let remaining = discardPile.marks.filter { mark in
            if let node = removedByID[mark.node.id] {
                return !DiscardPileState.Mark.matchesIdentity(of: mark.node, with: node)
                    || (node.fileIdentity == nil && mark.unidentifiedTreeID != tree?.contentID)
            }
            guard let tree, let removedSubtrees,
                  tree.isNodeOrDescendant(mark.node.id, of: removedSubtrees),
                  let original = tree.node(id: mark.node.id) else { return true }
            return !mark.matches(original, treeID: tree.contentID)
        }
        if remaining != discardPile.marks { replaceDiscardPile(DiscardPileState(marks: remaining)) }
    }

    func changeDiscardPile(
        _ state: DiscardPileState,
        actionName: String
    ) {
        guard state != discardPile else { return }
        let previous = discardPile
        let isReplaying = discardPileUndoManager.isUndoing || discardPileUndoManager.isRedoing
        if !isReplaying { discardPileUndoManager.beginUndoGrouping() }
        discardPileUndoManager.registerUndo(withTarget: self) { controller in
            controller.changeDiscardPile(previous, actionName: actionName)
        }
        discardPileUndoManager.setActionName(actionName)
        if !isReplaying { discardPileUndoManager.endUndoGrouping() }
        publishDiscardPile(state)
    }

    private func publishDiscardPile(_ state: DiscardPileState) {
        onDiscardPileChange?(state)
        discardPile = state
    }

    func removeDiscardPileNodes(ids nodeIDs: Set<FileNodeRecord.ID>) {
        guard !nodeIDs.isEmpty else { return }
        changeDiscardPile(
            discardPile.removing(nodeIDs),
            actionName: String(localized: "Remove from Discard Pile", comment: "Action for unmarking items that will no longer be included in the Discard Pile.")
        )
    }

    func clearDiscardPile() {
        changeDiscardPile(
            DiscardPileState(),
            actionName: String(localized: "Clear Discard Pile", comment: "Undo action name for removing every mark from the Discard Pile.")
        )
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
