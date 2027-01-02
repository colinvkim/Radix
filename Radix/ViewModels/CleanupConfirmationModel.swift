import Foundation
import Observation

/// What the user is asked before items are moved to the Trash or deleted. It never changes files.
@MainActor
@Observable
final class CleanupConfirmationModel {
    nonisolated struct Selection: Sendable {
        enum Scope: Sendable {
            case directMove
            case discardPile(TrashFlowController.DiscardPileCleanupAction, TrashFlowController.DiscardPileTrashBatch)
        }

        let nodes: [FileNodeRecord]
        let scope: Scope

        init(nodes: [FileNodeRecord], scope: Scope = .directMove) {
            self.nodes = nodes
            self.scope = scope
        }

        var action: TrashFlowController.DiscardPileCleanupAction {
            guard case .discardPile(let action, _) = scope else { return .moveToTrash }
            return action
        }

        var discardPileBatch: TrashFlowController.DiscardPileTrashBatch? {
            guard case .discardPile(_, let batch) = scope else { return nil }
            return batch
        }
    }

    struct CloudWarning {
        enum Kind: Equatable {
            case addToDiscardPile
            case moveToTrash
            case deletePermanently
        }

        enum Request {
            case addToDiscardPile([FileNodeRecord])
            case cleanup(Selection)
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

    /// The items to confirm.
    private(set) var selection: Selection? {
        didSet { onChange?() }
    }
    /// The second question, for items in cloud storage.
    private(set) var cloudWarning: CloudWarning? {
        didSet { onChange?() }
    }
    private var preparation: (id: UUID, task: Task<Selection, any Error>)? {
        didSet { onPreparingChange?() }
    }

    /// There is something else to ask, or nothing anymore.
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onPreparingChange: (() -> Void)?

    private let systemActions: AppSystemActions

    init(systemActions: AppSystemActions) {
        self.systemActions = systemActions
    }

    /// Whether the items in the Discard Pile are being checked.
    var isPreparing: Bool { preparation != nil }

    var discardPileSelection: Selection? {
        selection?.discardPileBatch == nil ? nil : selection
    }

    func ask(about selection: Selection) {
        self.selection = selection
    }

    /// Asks before moving items to the Trash that aren't in the Discard Pile.
    func requestTrashMove(
        of nodes: [FileNodeRecord],
        activeTarget: ScanTarget?,
        trashSafetyPolicy: TrashSafetyPolicy,
        fileTreeStore: FileTreeStore?
    ) throws {
        guard nodes.allSatisfy({
            $0.supportsMoveToTrash(activeTarget: activeTarget, trashSafetyPolicy: trashSafetyPolicy)
        }) else {
            throw FileActionError.unsupported
        }

        let trashNodes = TrashFlowController.topLevelTrashNodes(from: nodes, fileTreeStore: fileTreeStore)
        selection = Selection(nodes: trashNodes)
    }

    /// Checks the items in the Discard Pile, and asks about them if `canAsk` still allows it then.
    func prepare(
        marks: [DiscardPileState.Mark],
        action: TrashFlowController.DiscardPileCleanupAction,
        trashSafetyPolicy: TrashSafetyPolicy,
        canAsk: () throws -> Bool
    ) async throws {
        let verifyIdentity = systemActions.verifyTrashIdentity
        let inspectContents = systemActions.inspectContents
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try Self.selection(
                for: marks, action: action, trashSafetyPolicy: trashSafetyPolicy,
                verifyIdentity: verifyIdentity, inspectContents: inspectContents
            )
        }
        preparation = (id, task)
        defer {
            if preparation?.id == id { preparation = nil }
        }

        let selection = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, preparation?.id == id, self.selection == nil, cloudWarning == nil,
              try canAsk() else { return }
        self.selection = selection
    }

    func cancelPreparation() {
        guard let preparation else { return }
        preparation.task.cancel()
        self.preparation = nil
    }

    /// Asks again if some of the items are in cloud storage, and returns whether it did.
    func warnAboutCloudStorage(
        for request: CloudWarning.Request,
        nodes: some Sequence<FileNodeRecord>,
        and urls: some Sequence<URL> = []
    ) -> Bool {
        guard let impact = CloudStorageLocation.impact(
            ofPaths: nodes.map { $0.explicitURL?.path ?? $0.id } + urls.map(\.path),
            cloudRootExists: systemActions.fileExists
        ) else { return false }
        cloudWarning = CloudWarning(request: request, cloudImpact: impact)
        return true
    }

    func cancelSelection() {
        selection = nil
    }

    func cancelCloudWarning() {
        cloudWarning = nil
    }

    /// Checks the marks against the disk, and works out what to do for them.
    nonisolated static func selection(
        for marks: [DiscardPileState.Mark],
        action: TrashFlowController.DiscardPileCleanupAction = .moveToTrash,
        trashSafetyPolicy: TrashSafetyPolicy,
        verifyIdentity: (FileNodeRecord) -> TrashIdentityVerificationResult,
        inspectContents: (URL) throws -> PermanentDeletion.Inspection
    ) throws -> Selection {
        guard !marks.isEmpty else { throw FileActionError.noSelection }
        let nodes = marks.map(\.node)

        var unavailable: [TrashFlowController.DiscardPileTrashBatch.Unavailable] = []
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
                    message = TrashFlowController.fileActionError(for: result, node: node)?.localizedDescription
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
        var coveredMarks: [FileNodeRecord.ID: [TrashFlowController.DiscardPileTrashBatch.CoveredMark]] = [:]
        for (node, resolvedURL) in eligible {
            try Task.checkCancellation()
            let path = resolvedURL.path
            var covering = (id: entriesByPath[path]?.id ?? node.id, path: path)
            var ancestorPath = FilePathContainment.parentPath(of: path)
            while let parent = ancestorPath, parent != "/" {
                if let ancestor = entriesByPath[parent], ancestor.isDirectory, !ancestor.isSymbolicLink {
                    covering = (ancestor.id, parent)
                }
                ancestorPath = FilePathContainment.parentPath(of: parent)
            }
            if covering.id == node.id {
                operations.append((node, resolvedURL))
            } else {
                let relativePath = FilePathContainment.remainder(of: path, below: covering.path).map(String.init) ?? ""
                coveredMarks[covering.id, default: []].append(.init(node: node, relativePath: relativePath))
            }
        }

        var newestChanges: [FileNodeRecord.ID: PermanentDeletion.StatusTime] = [:]
        var scanDifferences: [FileNodeRecord.ID: TrashFlowController.DiscardPileTrashBatch.ScanDifference] = [:]
        if action == .deletePermanently {
            let scanDates = Dictionary(uniqueKeysWithValues: marks.map { ($0.node.id, $0.scannedAt) })
            var checked: [(node: FileNodeRecord, resolvedURL: URL)] = []
            for (node, resolvedURL) in operations {
                try Task.checkCancellation()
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
        return Selection(
            nodes: operations.map(\.node),
            scope: .discardPile(action, TrashFlowController.DiscardPileTrashBatch(
                unavailable: unavailable,
                resolvedURLsByOperationID: Dictionary(uniqueKeysWithValues: operations.map { ($0.node.id, $0.resolvedURL) }),
                coveredMarks: coveredMarks,
                newestChanges: newestChanges,
                scanDifferences: scanDifferences
            ))
        )
    }
}
