import SwiftUI

struct FileBrowserActions {
    let quickLook: () -> Bool
    let selectNode: (String?) -> Void
    let selectNodes: (Set<String>, String?) -> Void
    let selectNodesAfterViewUpdate: (Set<String>, String?) -> Void
    let expandSummarizedNode: (FileNodeRecord) -> Void
    let zoomIntoSelection: () -> Void
    let rescanFolder: (FileNodeRecord.ID) -> Void
    let selectedFileActions: SelectedFileActions
    let bulkFileActions: BulkFileActions
    let setDiscardPileDragActive: (Bool) -> Void
}

struct FileBrowserTableView: View {
    @Environment(\.isReadOnlyMode) private var isReadOnlyMode
    @EnvironmentObject private var tour: WorkspaceTourController
    @EnvironmentObject private var tourPresentation: WorkspaceTourPresentation
    @ObservedObject var scanState: ScanCoordinator
    @ObservedObject var navigation: WorkspaceNavigationModel
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    @Binding var showsTable: Bool
    let link: DiskMapLink
    let hiddenNodeIDs: Set<FileNodeRecord.ID>
    let discardPileRootNodeIDs: Set<FileNodeRecord.ID>
    let fileDragController: FileDragController
    let actions: FileBrowserActions

    @StateObject private var model: FileBrowserModel
    /// The map's colors for the rows on screen. The map changes before the rows do.
    @State private var legend = DiskMapLegend.empty
    @FocusState private var isSearchFieldFocused: Bool
    @State private var presentedSharedStorageNodeID: FileNodeRecord.ID?

    init(
        scanState: ScanCoordinator,
        navigation: WorkspaceNavigationModel,
        focusedWorkspaceTarget: FocusState<WorkspaceFocusTarget?>.Binding,
        showsTable: Binding<Bool>,
        link: DiskMapLink,
        hiddenNodeIDs: Set<FileNodeRecord.ID>,
        discardPileRootNodeIDs: Set<FileNodeRecord.ID>,
        fileDragController: FileDragController,
        actions: FileBrowserActions,
        model: @autoclosure @escaping () -> FileBrowserModel = FileBrowserModel()
    ) {
        self.scanState = scanState
        self.navigation = navigation
        self._focusedWorkspaceTarget = focusedWorkspaceTarget
        self._showsTable = showsTable
        self.link = link
        self.hiddenNodeIDs = hiddenNodeIDs
        self.discardPileRootNodeIDs = discardPileRootNodeIDs
        self.fileDragController = fileDragController
        self.actions = actions
        _model = StateObject(wrappedValue: model())
    }

    private var tableSelection: Binding<Set<String>> {
        Binding(
            get: {
                navigation.selectedNodeIDs.filter { model.displayedNode(id: $0) != nil }
            },
            set: { newValue in
                let currentVisibleSelection = navigation.selectedNodeIDs.filter {
                    model.displayedNode(id: $0) != nil
                }
                let selectedIDs = newValue.filter { model.displayedNode(id: $0) != nil }
                let primaryID = primarySelectionID(in: selectedIDs)
                let currentVisiblePrimary = navigation.selectedNodeID.flatMap {
                    currentVisibleSelection.contains($0) ? $0 : nil
                }

                if currentVisibleSelection != selectedIDs || currentVisiblePrimary != primaryID {
                    actions.selectNodesAfterViewUpdate(selectedIDs, primaryID)
                }
            }
        )
    }

    private var sortOrderBinding: Binding<[FileNodeTableComparator]> {
        Binding(
            get: { model.sortOrder },
            set: { newValue in
                model.setSortOrder(newValue)
            }
        )
    }

    private var searchScopeBinding: Binding<FileBrowserFindTarget> {
        Binding(
            get: { model.searchScope },
            set: { model.setSearchScope($0) }
        )
    }

    private var activeQuery: Binding<FileBrowserQuery> {
        Binding(
            get: { model.activeQuery },
            set: { model.setActiveQuery($0) }
        )
    }

    private var isSearchBarLoading: Bool {
        browserContent.isLoading || model.isRefreshingCurrentContents || model.isSearchingEntireScan
    }

    private var nodes: [FileNodeRecord] {
        browserContent.nodes
    }

    private var browserContent: BrowserContent {
        navigation.browserContent(excluding: hiddenNodeIDs)
    }

    var body: some View {
        VStack(spacing: 0) {
            FileBrowserSearchFilterBar(
                scope: searchScopeBinding,
                query: activeQuery,
                isLoading: isSearchBarLoading,
                isFocused: $isSearchFieldFocused,
                showsTable: $showsTable
            )

            if showsTable {
                Divider()

                tableContent
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: model.activeQuery) { _, query in
            // Results need somewhere to appear.
            if query != FileBrowserQuery(), !showsTable { showsTable = true }
        }
        .focusedSceneValue(\.fileListFilterAction) { target in
            model.setSearchScope(target)
            isSearchFieldFocused = true
        }
        .focusedSceneValue(
            \.isFileListSearchFieldFocused,
            isSearchFieldFocused
        )
        .onExitCommand(perform: handleExitCommand)
        .task(id: browserContent.refreshID) {
            // Replacing the rows takes longer than everything else that changes with the folder,
            // so the title and the map go first.
            await MainRunLoop.nextDrawing()
            guard !Task.isCancelled else { return }
            updateModelContent()
        }
        .onReceive(link.$legend) { nextLegend in
            guard model.isShowing(browserContent.refreshID) else { return }
            legend = nextLegend
        }
        .onDisappear {
            presentedSharedStorageNodeID = nil
            model.cleanup()
        }
    }

    private var noResultsDescription: String {
        if model.isShowingEntireScanResults {
            return String(localized: "No items anywhere in this scan match your search.", comment: "Empty state shown when an entire-scan search has no results.")
        }
        return String(localized: "Try a different search or adjust the filters.", comment: "Empty state guidance shown when searching the current contents has no results.")
    }

    @ViewBuilder
    private var tableContent: some View {
        if browserContent.isLoading ||
            (model.isRefreshingCurrentContents && !model.isDisplayingCurrentResults) {
            loadingContent(String(localized: "Loading Contents…", comment: "Progress message while the current directory contents load."))
        } else if model.isShowingEntireScanResults &&
            model.hidesRowsWhileSearching &&
            !model.isDisplayingCurrentResults {
            loadingContent(String(localized: "Searching Entire Scan…", comment: "Progress message while the entire scan is searched."))
        } else if nodes.isEmpty && !model.isShowingEntireScanResults {
            ContentUnavailableView(
                "Nothing to Show",
                systemImage: "folder",
                description: Text("Zoom into a directory with contents to populate this table.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.displayedNodes.isEmpty {
            ContentUnavailableView(
                "No Matching Items",
                systemImage: "magnifyingglass",
                description: Text(noResultsDescription)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            contentsTable
        }
    }

    private var contentsTable: some View {
        let tourFolderID = tourFolder?.id
        let tour = self.tour
        let tourPresentation = self.tourPresentation
        let tree = scanState.fileTreeStore
        let markedNodes = discardPileRootNodeIDs.isEmpty ? nil : tree?.preparedNodeSet(for: discardPileRootNodeIDs)
        func isInDiscardPile(_ id: FileNodeRecord.ID) -> Bool {
            guard let markedNodes, let tree else { return false }
            return tree.isNodeOrDescendant(id, of: markedNodes)
        }

        let legend = self.legend

        return Table(model.displayedNodes, selection: tableSelection, sortOrder: sortOrderBinding) {
            TableColumn("Name", sortUsing: FileNodeTableComparator(field: .name)) { node in
                FileBrowserNameCell(
                    node: node,
                    legend: legend,
                    subtitleOverride: subtitle(for: node),
                    isInDiscardPile: isInDiscardPile(node.id),
                    isExpanding: isExpanding(node),
                    expandAction: { expandSummarizedNode(node) },
                    presentedSharedStorageNodeID: $presentedSharedStorageNodeID
                )
                .workspaceTourAnchor(.folder, enabled: node.id == tourFolderID)
                // Table drag previews host cells outside the workspace hierarchy.
                .environmentObject(tour)
                .environmentObject(tourPresentation)
            }
            .width(min: 260, ideal: 360)

            TableColumn("Allocated", sortUsing: FileNodeTableComparator(field: .allocatedSize)) { node in
                Text(model.displayValues(for: node).allocatedSize)
                    .monospacedDigit()
            }
            .width(min: 110, ideal: 130)

            TableColumn("Kind", sortUsing: FileNodeTableComparator(field: .itemKind)) { node in
                Text(node.itemKind)
            }
            .width(min: 110, ideal: 130)

            TableColumn("Files", sortUsing: FileNodeTableComparator(field: .descendantFileCount)) { node in
                Text(
                    model.displayValues(
                        for: node,
                        hidesPackageContents: packageContentsAreHidden(for: node)
                    ).descendantCount
                )
            }
            .width(min: 70, ideal: 80)

            TableColumn("Modified", sortUsing: FileNodeTableComparator(field: .lastModified)) { node in
                Text(model.displayValues(for: node).modifiedDate)
            }
            .width(min: 150, ideal: 180)
        }
        .background {
            FileBrowserTableAdapter(
                presentation: model.presentation,
                controller: fileDragController,
                link: link,
                treeStore: scanState.fileTreeStore,
                mapSelectionID: navigation.selectedNodeIDs.count == 1 ? navigation.selectedNodeID : nil,
                onDragActiveChange: actions.setDiscardPileDragActive
            )
        }
        .id(model.tableGeneration)
        .tableStyle(.inset)
        .alternatingRowBackgrounds(.enabled)
        .accessibilityLabel("Contents table")
        .accessibilityHint("Select a row to inspect it. Double-click a folder to zoom in, or a summarized folder to expand it. Press Space for Quick Look.")
        .contextMenu(forSelectionType: FileNodeRecord.ID.self) { selectedIDs in
            fileContextMenu(for: selectedIDs, isInDiscardPile: isInDiscardPile)
        } primaryAction: { selectedIDs in
            performPrimaryAction(for: selectedIDs)
        }
        .tableKeyboardFocus($focusedWorkspaceTarget, equals: .contents)
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            return actions.quickLook() ? .handled : .ignored
        }
    }

    private var tourFolder: FileNodeRecord? {
        guard tour.isActive else { return nil }
        if let selected = navigation.selectedNode,
           model.displayedNode(id: selected.id) != nil, canZoomInto(node: selected) {
            return selected
        }
        return model.displayedNodes.first { canZoomInto(node: $0) }
    }

    private func loadingContent(_ title: String) -> some View {
        VStack {
            Spacer()
            ProgressView(title)
                .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func updateModelContent() {
        model.updateContent(browserContent)
        legend = link.legend
    }

    private func subtitle(for node: FileNodeRecord) -> String? {
        if packageContentsAreHidden(for: node) {
            var subtitleParts = [String(localized: "Package Contents Hidden")]
            if let secondaryStatusText = node.secondaryStatusText {
                subtitleParts.append(secondaryStatusText)
            }
            guard model.isShowingEntireScanResults else {
                return subtitleParts.joined(separator: " - ")
            }

            subtitleParts.append(parentPath(for: node))
            return subtitleParts.joined(separator: " - ")
        }

        guard model.isShowingEntireScanResults else {
            return node.secondaryStatusText
        }

        return parentPath(for: node)
    }

    private func parentPath(for node: FileNodeRecord) -> String {
        guard let fileTreeStore = scanState.fileTreeStore else {
            return node.url.deletingLastPathComponent().path
        }

        return fileTreeStore.parent(of: node.id)?.url.path
            ?? node.url.deletingLastPathComponent().path
    }

    private func canZoomInto(node: FileNodeRecord) -> Bool {
        node.isDirectory && scanState.fileTreeStore?.containsChildren(id: node.id) == true
    }

    private func canRequestZoom(for node: FileNodeRecord) -> Bool {
        canZoomInto(node: node)
            || FileBrowserPackageContents.areHidden(for: node, fileTreeStore: scanState.fileTreeStore)
    }

    private func isExpanding(_ node: FileNodeRecord) -> Bool {
        scanState.expandingNodeID == node.id
    }

    private func packageContentsAreHidden(for node: FileNodeRecord) -> Bool {
        model.packageContentsAreHidden(for: node)
    }

    private func expandSummarizedNode(_ node: FileNodeRecord) {
        guard !isExpanding(node) else { return }
        actions.expandSummarizedNode(node)
    }

    @ViewBuilder
    private func fileContextMenu(
        for selectedIDs: Set<FileNodeRecord.ID>,
        isInDiscardPile: (FileNodeRecord.ID) -> Bool
    ) -> some View {
        if let selection = selectionContext(for: selectedIDs) {
            let canAddToDiscardPile = selection.actionAvailability.canMoveToTrash
                && !selection.ids.allSatisfy(isInDiscardPile)
            if selection.nodes.count > 1 {
                bulkFileContextMenu(for: selection, canAddToDiscardPile: canAddToDiscardPile)
            } else {
                singleFileContextMenu(for: selection, canAddToDiscardPile: canAddToDiscardPile)
            }
        }
    }

    @ViewBuilder
    private func singleFileContextMenu(
        for selection: FileBrowserSelectionContext,
        canAddToDiscardPile: Bool
    ) -> some View {
        let node = selection.primaryNode
        let id = selection.primaryID
        fileActionButton(.quickLook, availability: selection.actionAvailability, selectedID: id)

        fileActionButton(.revealInFinder, availability: selection.actionAvailability, selectedID: id)

        fileActionButton(.open, availability: selection.actionAvailability, selectedID: id)
            .labelStyle(.titleOnly)

        fileActionButton(
            .openInTerminal,
            availability: selection.actionAvailability,
            selectedID: id
        )

        if node.isAutoSummarized {
            let expansionIsActive = isExpanding(node)
            Button(expansionIsActive ? "Expanding…" : "Expand Fully") {
                actions.selectNode(id)
                expandSummarizedNode(node)
            }
            .disabled(expansionIsActive)
        } else {
            Button("Zoom In") {
                actions.selectNode(id)
                actions.zoomIntoSelection()
            }
            .disabled(!canRequestZoom(for: node))
        }

        if node.isDirectory {
            Button("Rescan Folder") {
                actions.rescanFolder(id)
            }
            .disabled(!scanState.canRescanFolder(id: id))
        }

        Divider()

        Button("Add to Discard Pile", systemImage: "checklist") {
            actions.selectNode(id)
            actions.bulkFileActions.addToDiscardPile([node])
        }
        .disabled(!canAddToDiscardPile)

        Button(
            FileNodeAction.moveToTrash.title,
            systemImage: FileNodeAction.moveToTrash.systemImageName,
            role: .destructive
        ) {
            actions.selectNode(id)
            actions.bulkFileActions.moveToTrash([node])
        }
        .disabled(
            !selection.actionAvailability.canMoveToTrash
                || actions.bulkFileActions.directTrashOverlapsProtectedNodes(selection.nodes)
        )

        fileActionButton(.copyPath, availability: selection.actionAvailability, selectedID: id)
            .labelStyle(.titleOnly)
    }

    @ViewBuilder
    private func bulkFileContextMenu(
        for selection: FileBrowserSelectionContext,
        canAddToDiscardPile: Bool
    ) -> some View {
        Button(FileNodeAction.quickLook.title, systemImage: FileNodeAction.quickLook.systemImageName) {
            actions.selectNodes(selection.ids, selection.primaryID)
            actions.selectedFileActions.quickLook()
        }
        .disabled(!selection.actionAvailability.canPreviewWithQuickLook)

        Button("Reveal in Finder", systemImage: FileNodeAction.revealInFinder.systemImageName) {
            actions.selectNodes(selection.ids, selection.primaryID)
            actions.bulkFileActions.revealInFinder(selection.nodes)
        }
        .disabled(!selection.actionAvailability.canRevealInFinder)

        Button("Copy Paths") {
            actions.selectNodes(selection.ids, selection.primaryID)
            actions.bulkFileActions.copyPaths(selection.nodes)
        }
        .disabled(!selection.actionAvailability.canCopyPath)

        Divider()

        Button("Add to Discard Pile", systemImage: "checklist") {
            actions.selectNodes(selection.ids, selection.primaryID)
            actions.bulkFileActions.addToDiscardPile(selection.nodes)
        }
        .disabled(!canAddToDiscardPile)

        Button("Move \(selection.nodes.count) Items to Trash", systemImage: FileNodeAction.moveToTrash.systemImageName, role: .destructive) {
            actions.selectNodes(selection.ids, selection.primaryID)
            actions.bulkFileActions.moveToTrash(selection.nodes)
        }
        .disabled(
            !selection.actionAvailability.canMoveToTrash
                || actions.bulkFileActions.directTrashOverlapsProtectedNodes(selection.nodes)
        )
    }

    private func performPrimaryAction(for selectedIDs: Set<FileNodeRecord.ID>) {
        guard let selection = selectionContext(for: selectedIDs) else { return }
        guard selection.nodes.count == 1 else { return }
        let node = selection.primaryNode
        let id = selection.primaryID

        actions.selectNode(id)

        if node.isAutoSummarized && !isExpanding(node) {
            expandSummarizedNode(node)
        } else if canRequestZoom(for: node) {
            actions.zoomIntoSelection()
        } else if selection.actionAvailability.canOpen {
            actions.selectedFileActions.perform(.open)
        }
    }

    private func selectionContext(for selectedIDs: Set<FileNodeRecord.ID>) -> FileBrowserSelectionContext? {
        let nodes = model.displayedNodes(ids: selectedIDs)
        guard let firstDisplayedNode = nodes.first else {
            return nil
        }

        return FileBrowserSelectionContext(
            ids: Set(nodes.map(\.id)),
            nodes: nodes,
            primaryNode: nodes.first { $0.id == navigation.selectedNodeID } ?? firstDisplayedNode,
            actionAvailability: FileNodeActionAvailability(
                nodes: nodes,
                activeTarget: scanState.selectedTarget,
                trashSafetyPolicy: scanState.trashSafetyPolicy,
                snapshotSource: scanState.snapshotSource,
                isReadOnlyMode: isReadOnlyMode
            )
        )
    }

    private func primarySelectionID(in selectedIDs: Set<FileNodeRecord.ID>) -> FileNodeRecord.ID? {
        if let currentID = navigation.selectedNodeID,
           selectedIDs.contains(currentID) {
            return currentID
        }

        return model.firstDisplayedNodeID(in: selectedIDs)
    }

    private func handleExitCommand() {
        if model.activeQuery != FileBrowserQuery() {
            model.clearActiveQuery()
        } else if isSearchFieldFocused {
            focusedWorkspaceTarget = showsTable ? .contents : .chart
        } else {
            actions.selectNode(nil)
        }
    }

    @ViewBuilder
    private func fileActionButton(
        _ action: FileNodeAction,
        availability: FileNodeActionAvailability,
        selectedID: FileNodeRecord.ID
    ) -> some View {
        Button(action.title, systemImage: action.systemImageName) {
            actions.selectNode(selectedID)
            actions.selectedFileActions.perform(action)
        }
        .disabled(!action.isEnabled(in: availability))
    }
}

private struct FileBrowserSelectionContext {
    let ids: Set<FileNodeRecord.ID>
    let nodes: [FileNodeRecord]
    let primaryNode: FileNodeRecord
    let actionAvailability: FileNodeActionAvailability

    var primaryID: FileNodeRecord.ID {
        primaryNode.id
    }
}
