import Combine
import Foundation
import Observation

/// The items that are marked for deletion, and the history of marking them. It never touches files.
@MainActor
@Observable
final class DiscardPileModel {
    private(set) var state: DiscardPileState
    /// The marked items that are still the same ones in the scan on screen.
    private(set) var nodeIDsInScan: Set<FileNodeRecord.ID> = []

    /// The marks or their history changed, or other marks are in the scan on screen.
    @ObservationIgnored var onChange: (() -> Void)?

    let undoManager = UndoManager()
    @ObservationIgnored private var historyNotifications = Set<AnyCancellable>()
    @ObservationIgnored private var snapshot: ScanSnapshot?

    init(_ state: DiscardPileState = DiscardPileState()) {
        self.state = state
        undoManager.groupsByEvent = false
        undoManager.levelsOfUndo = 50
        NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange, object: undoManager)
            .merge(with: NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange, object: undoManager))
            .sink { [weak self] _ in self?.onChange?() }
            .store(in: &historyNotifications)
    }

    var isEmpty: Bool { state.isEmpty }
    var contents: DiscardPileSnapshot { state.contents }

    /// Tells which scan is on screen.
    func showScan(_ snapshot: ScanSnapshot?) {
        self.snapshot = snapshot
        let nodeIDs = state.matchingNodeIDs(in: snapshot)
        guard nodeIDs != nodeIDsInScan else { return }
        nodeIDsInScan = nodeIDs
        onChange?()
    }

    func invalidateHistory() {
        guard undoManager.canUndo || undoManager.canRedo else { return }
        undoManager.removeAllActions()
        onChange?()
    }

    /// Changes the marks for good, so what could be undone before is forgotten.
    func replace(_ newState: DiscardPileState) {
        invalidateHistory()
        guard newState != state else { return }
        publish(newState)
    }

    /// The marks with more items, which must be valid. Doesn't change anything yet.
    func adding(
        _ validatedNodes: [FileNodeRecord],
        in snapshot: ScanSnapshot
    ) -> (pile: DiscardPileState, addedNodeIDs: Set<FileNodeRecord.ID>, newNodeIDs: Set<FileNodeRecord.ID>) {
        let tree = snapshot.treeStore
        let matchesTree = snapshot.isComplete && snapshot.source.allowsFileMutation
        let omissions = DiscardPileState.Omissions(of: snapshot)
        var updated = state.marks
        var matchingIDs = state.matchingNodeIDs(in: snapshot)
        let hasOnlyMatchingMarks = matchingIDs.count == updated.count
        // Rarely needed, and slow to make for a large pile.
        lazy var existingOffsets = Dictionary(
            uniqueKeysWithValues: state.marks.enumerated().map { ($0.element.node.id, $0.offset) }
        )
        var newOffsets: [FileNodeRecord.ID: Int] = [:]
        var addedNodeIDs: Set<FileNodeRecord.ID> = []
        for node in validatedNodes {
            let nodeID = node.id
            let mark = DiscardPileState.Mark(
                node: node, treeID: tree.contentID, scannedAt: snapshot.treeReadStartedAt, omissions: omissions
            )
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

    /// Forgets the marks of items that are gone now.
    func removeMoved(
        _ movedNodes: [FileNodeRecord],
        from originalSnapshot: ScanSnapshot?,
        includeSnapshotDescendants: Bool
    ) {
        guard !state.isEmpty else { return }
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

        let remaining = state.marks.filter { mark in
            if let node = removedByID[mark.node.id] {
                return !DiscardPileState.Mark.matchesIdentity(of: mark.node, with: node)
                    || (node.fileIdentity == nil && mark.unidentifiedTreeID != tree?.contentID)
            }
            guard let tree, let removedSubtrees,
                  tree.isNodeOrDescendant(mark.node.id, of: removedSubtrees),
                  let original = tree.node(id: mark.node.id) else { return true }
            return !mark.matches(original, treeID: tree.contentID)
        }
        if remaining != state.marks { replace(DiscardPileState(marks: remaining)) }
    }

    /// Changes the marks in a way that can be undone.
    func change(_ newState: DiscardPileState, actionName: String) {
        guard newState != state else { return }
        let previous = state
        let isReplaying = undoManager.isUndoing || undoManager.isRedoing
        if !isReplaying { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: self) { model in
            model.change(previous, actionName: actionName)
        }
        undoManager.setActionName(actionName)
        if !isReplaying { undoManager.endUndoGrouping() }
        publish(newState)
    }

    private func publish(_ newState: DiscardPileState) {
        nodeIDsInScan = newState.matchingNodeIDs(in: snapshot)
        state = newState
        onChange?()
    }

    func remove(ids nodeIDs: Set<FileNodeRecord.ID>) {
        guard !nodeIDs.isEmpty else { return }
        change(
            state.removing(nodeIDs),
            actionName: String(localized: "Remove from Discard Pile", comment: "Action for unmarking items that will no longer be included in the Discard Pile.")
        )
    }

    func clear() {
        change(
            DiscardPileState(),
            actionName: String(localized: "Clear Discard Pile", comment: "Undo action name for removing every mark from the Discard Pile.")
        )
    }
}
