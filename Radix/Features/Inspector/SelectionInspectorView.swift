import SwiftUI

struct SelectionInspectorActions {
    let selectNodeAfterViewUpdate: (String?) -> Void
    let selectAndFocusNodeAfterViewUpdate: (String) -> Void
    let expandSummarizedNode: (FileNodeRecord) -> Void
    let selectedFileActions: SelectedFileActions
    let removeDiscardPileNode: (FileNodeRecord.ID) -> Void
    let presentDiscardPileReview: () -> Void
    let bulkFileActions: BulkFileActions
    let openFullDiskAccessSettings: () -> Void
}

struct SelectionInspectorView: View {
    @Environment(\.isReadOnlyMode) private var isReadOnlyMode
    @ObservedObject var scanState: ScanCoordinator
    @ObservedObject var navigation: WorkspaceNavigationModel
    let fullDiskAccessStatus: FullDiskAccessStatus
    let discardPileRootNodeIDs: Set<FileNodeRecord.ID>
    let actions: SelectionInspectorActions

    var body: some View {
        let selectedNodes = navigation.selectedNodes

        Group {
            if selectedNodes.count > 1 {
                multiSelectionView
            } else if let node = navigation.selectedNode {
                singleSelectionView(node)
            } else {
                InspectorNoSelectionView()
            }
        }
    }

    private var multiSelectionView: some View {
        let summary = navigation.selectionSummary(in: scanState.fileTreeStore)
        let availability = selectionAvailability(isReadOnlyMode: isReadOnlyMode)
        // Removing a node removes what is inside it, so only the outermost nodes matter.
        let isRemovalEligible = summary.topLevelSelectedCount == summary.selectedCount
            ? selectionAvailability(isReadOnlyMode: false).canMoveToTrash
            : FileNodeActionAvailability(
                nodes: summary.topLevelSelectedNodes,
                activeTarget: scanState.selectedTarget,
                trashSafetyPolicy: scanState.trashSafetyPolicy,
                snapshotSource: scanState.snapshotSource
            ).canMoveToTrash
        let canMarkOrMoveSelection = summary.missingSelectedNodeCount == 0
            && isRemovalEligible
            && !isReadOnlyMode
        let warnings = relevantWarnings(for: summary.topLevelSelectedNodes)

        return InspectorMultiSelectionView(
            summary: summary,
            percentOfScan: selectionPercentOfScanText(summary) ?? "—",
            availability: availability,
            canAddSelectionToDiscardPile: canMarkOrMoveSelection
                && !areInDiscardPile(summary.topLevelSelectedNodes),
            canMoveSelectionToTrash: canMarkOrMoveSelection
                && !actions.bulkFileActions.directTrashOverlapsProtectedNodes(summary.topLevelSelectedNodes),
            availabilityNotice: multiSelectionAvailabilityNotice(
                summary: summary,
                removalIsEligible: isRemovalEligible
            ),
            warnings: warnings,
            fullDiskAccessAdvice: fullDiskAccessAdvice(for: warnings),
            selectedNodeIDs: navigation.selectedNodeIDs,
            actions: currentSelectionActions,
            openFullDiskAccessSettings: actions.openFullDiskAccessSettings
        )
    }

    /// Views skip updates that only bring new closures, so these look the selection up again.
    private var currentSelectionActions: InspectorMultiSelectionActions {
        InspectorMultiSelectionActions(
            revealInFinder: { actions.bulkFileActions.revealInFinder(navigation.selectedNodes) },
            copyPaths: { actions.bulkFileActions.copyPaths(navigation.selectedNodes) },
            addToDiscardPile: {
                let summary = navigation.selectionSummary(in: scanState.fileTreeStore)
                actions.bulkFileActions.addToDiscardPile(summary.topLevelSelectedNodes)
            },
            moveToTrash: {
                let summary = navigation.selectionSummary(in: scanState.fileTreeStore)
                actions.bulkFileActions.moveToTrash(summary.topLevelSelectedNodes)
            }
        )
    }

    private func selectionAvailability(isReadOnlyMode: Bool) -> FileNodeActionAvailability {
        navigation.selectionAvailability(
            activeTarget: scanState.selectedTarget,
            trashSafetyPolicy: scanState.trashSafetyPolicy,
            snapshotSource: scanState.snapshotSource,
            isReadOnlyMode: isReadOnlyMode
        )
    }

    private func singleSelectionView(_ node: FileNodeRecord) -> some View {
        let availability = FileNodeActionAvailability(
            node: node,
            activeTarget: scanState.selectedTarget,
            trashSafetyPolicy: scanState.trashSafetyPolicy,
            snapshotSource: scanState.snapshotSource,
            isReadOnlyMode: isReadOnlyMode
        )
        let warnings = relevantWarnings(for: [node])
        let largestChildren = largestChildren(of: node)
        let discardPileMembership = discardPileMembership(for: node)

        return VStack(spacing: 0) {
            Form {
                InspectorSummarySection(
                    node: node,
                    availability: availability,
                    allowsMoveToTrash: !actions.bulkFileActions.directTrashOverlapsProtectedNodes([node]),
                    actions: actions.selectedFileActions
                )

                InspectorStorageSection(
                    allocatedSize: node.allocatedSize,
                    percentOfParent: selectedNodePercentOfParentText,
                    percentOfScan: selectedNodePercentOfScanText ?? "—"
                )

                if node.cloneIdentity != nil || node.mayShareDataBlocks {
                    InspectorSharedStorageSection(node: node)
                }

                if !warnings.isEmpty {
                    InspectorWarningsSection(
                        selectionName: node.displayName,
                        warnings: warnings,
                        fullDiskAccessAdvice: fullDiskAccessAdvice(for: warnings),
                        openFullDiskAccessSettings: actions.openFullDiskAccessSettings
                    )
                }

                if let discardPileMembership {
                    InspectorDiscardPileSection(
                        queuedRootName: discardPileMembership.isRoot
                            ? nil
                            : discardPileMembership.rootNode.name
                    )
                }

                if let notice = singleSelectionAvailabilityNotice(for: node) {
                    InspectorAvailabilityNotice(kind: notice)
                }

                if canExpandSummarizedSelection(node) {
                    InspectorSummarizedSection {
                        actions.expandSummarizedNode(node)
                    }
                }

                if !largestChildren.isEmpty {
                    InspectorLargestChildrenSection(children: largestChildren) { child in
                        selectLargestChild(child)
                    }
                }

                if !node.isSynthetic {
                    InspectorDetailsSection(
                        kind: node.itemKind(activeTarget: scanState.selectedTarget),
                        modified: RadixFormatters.date(node.lastModified)
                    )
                }
            }
            .formStyle(.grouped)
            .contentMargins(.horizontal, 0, for: .scrollContent)

            if availability.canRevealInFinder
                || availability.canMoveToTrash
                || discardPileMembership != nil {
                InspectorActionBar(
                    canRevealInFinder: availability.canRevealInFinder,
                    discardPileAction: discardPileAction(
                        membership: discardPileMembership,
                        availability: availability
                    ),
                    revealInFinder: { actions.selectedFileActions.perform(.revealInFinder) },
                    performDiscardPileAction: performDiscardPileAction
                )
            }
        }
    }

    private func discardPileMembership(
        for node: FileNodeRecord
    ) -> InspectorDiscardPileMembership? {
        guard !discardPileRootNodeIDs.isEmpty,
              let fileTreeStore = scanState.fileTreeStore,
              let rootNode = fileTreeStore.path(to: node.id).reversed().first(where: {
                  discardPileRootNodeIDs.contains($0.id)
              }) else {
            return nil
        }

        return InspectorDiscardPileMembership(
            rootNode: rootNode,
            isRoot: rootNode.id == node.id
        )
    }

    private func areInDiscardPile(_ nodes: [FileNodeRecord]) -> Bool {
        guard let first = nodes.first else { return true }
        guard discardPileMembership(for: first) != nil,
              let fileTreeStore = scanState.fileTreeStore else { return false }
        let markedNodes = fileTreeStore.preparedNodeSet(for: discardPileRootNodeIDs)
        return nodes.allSatisfy { fileTreeStore.isNodeOrDescendant($0.id, of: markedNodes) }
    }

    private func discardPileAction(
        membership: InspectorDiscardPileMembership?,
        availability: FileNodeActionAvailability
    ) -> InspectorDiscardPileAction? {
        if let membership {
            return membership.isRoot ? .remove : .review
        }
        return availability.canMoveToTrash ? .add : nil
    }

    private func performDiscardPileAction(_ action: InspectorDiscardPileAction) {
        switch action {
        case .add:
            if let node = navigation.selectedNode { actions.bulkFileActions.addToDiscardPile([node]) }
        case .remove:
            if let node = navigation.selectedNode { actions.removeDiscardPileNode(node.id) }
        case .review:
            actions.presentDiscardPileReview()
        }
    }

    private func relevantWarnings(for nodes: [FileNodeRecord]) -> [ScanWarning] {
        scanState.snapshot?.warnings(inside: nodes) ?? []
    }

    private func fullDiskAccessAdvice(for warnings: [ScanWarning]) -> FullDiskAccessAdvice {
        PermissionAdvisor.fullDiskAccessAdvice(
            for: warnings,
            fullDiskAccessStatus: fullDiskAccessStatus,
            snapshotSource: scanState.snapshotSource
        )
    }

    private func largestChildren(of node: FileNodeRecord) -> [FileNodeRecord] {
        guard node.isDirectory, let fileTreeStore = scanState.fileTreeStore else {
            return []
        }
        return fileTreeStore.childrenPrefix(of: node.id, maxCount: 3)
    }

    private var selectedNodePercentOfParentText: String? {
        guard let selectedNode = navigation.selectedNode,
              let parent = navigation.selectedNodeParent else { return nil }
        return RadixFormatters.percentage(part: selectedNode.allocatedSize, total: parent.allocatedSize)
    }

    private var selectedNodePercentOfScanText: String? {
        guard let selectedNode = navigation.selectedNode,
              let root = scanState.snapshot?.root else { return nil }
        return RadixFormatters.percentage(part: selectedNode.allocatedSize, total: root.allocatedSize)
    }

    private func selectionPercentOfScanText(_ summary: InspectorSelectionSummary) -> String? {
        guard let root = scanState.snapshot?.root else { return nil }
        return RadixFormatters.percentage(part: summary.allocatedSize, total: root.allocatedSize)
    }

    private func singleSelectionAvailabilityNotice(
        for node: FileNodeRecord
    ) -> InspectorAvailabilityNoticeKind? {
        if scanState.snapshotSource.isImported {
            return .savedScan
        }
        if scanState.selectedTarget?.kind == .volume,
           scanState.selectedTarget?.id == node.id {
            return .scanRoot
        }
        if scanState.trashSafetyPolicy.protects(node) {
            return .protectedLocation
        }
        if isReadOnlyMode && node.supportsFileActions {
            return .readOnlyMode
        }
        return nil
    }

    private func multiSelectionAvailabilityNotice(
        summary: InspectorSelectionSummary,
        removalIsEligible: Bool
    ) -> InspectorAvailabilityNoticeKind? {
        if scanState.snapshotSource.isImported {
            return .savedScan
        }
        if summary.selectedStorageCategoryCount > 0 {
            return .limitedSelection
        }
        if summary.missingSelectedNodeCount > 0 {
            return nil
        }
        if !removalIsEligible {
            return .protectedSelection
        }
        if isReadOnlyMode {
            return .readOnlyMode
        }
        return nil
    }

    private func canExpandSummarizedSelection(_ node: FileNodeRecord) -> Bool {
        node.isAutoSummarized && !scanState.snapshotSource.isImported
    }

    private func selectLargestChild(_ child: FileNodeRecord) {
        guard child.isDirectory,
              scanState.fileTreeStore?.containsChildren(id: child.id) == true else {
            actions.selectNodeAfterViewUpdate(child.id)
            return
        }

        actions.selectAndFocusNodeAfterViewUpdate(child.id)
    }
}

private struct InspectorDiscardPileMembership {
    let rootNode: FileNodeRecord
    let isRoot: Bool
}
