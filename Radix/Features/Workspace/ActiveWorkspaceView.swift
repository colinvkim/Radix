import SwiftUI

struct ActiveWorkspaceView: View {
    let scanState: ScanCoordinator
    @ObservedObject var navigation: WorkspaceNavigationModel

    let snapshot: ScanSnapshot
    let focusNode: FileNodeRecord
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    let visualizationMode: ScanVisualizationMode
    let maxRenderedDepth: Int
    let showFreeSpaceInDiskMaps: Bool
    let discardPileRootNodeIDs: Set<FileNodeRecord.ID>
    let movingToTrashRootNodeIDs: Set<FileNodeRecord.ID>
    @Binding var showsContents: Bool
    let actions: WorkspaceActions

    @StateObject private var link = DiskMapLink()

    var body: some View {
        WorkspaceSplitView(
            topMinHeight: 260,
            bottomMinHeight: 200,
            collapsedBottomHeight: FileBrowserSearchFilterBar.height,
            isBottomExpanded: $showsContents
        ) {
            visualizationPane
        } bottom: {
            contentsPane
                .focusSection()
        }
        .onExitCommand {
            actions.selectNodeImmediately(nil)
        }
    }

    private var visualizationPane: some View {
        chartContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focusSection()
    }

    @ViewBuilder
    private var chartContent: some View {
        let visualizationPresentation = DiscardPileVisualizationPresentation(
            snapshot: snapshot,
            focusNode: focusNode,
            showFreeSpace: showFreeSpaceInDiskMaps,
            maxRenderedDepth: maxRenderedDepth,
            discardPileRootNodeIDs: discardPileRootNodeIDs,
            movingToTrashRootNodeIDs: movingToTrashRootNodeIDs
        )
        let visualizationInput = visualizationPresentation.visualizationInput

        Group {
            switch visualizationMode {
            case .sunburst:
                SunburstChartView(
                    rootNode: visualizationInput.rootNode,
                    parentNode: visualizationParentNode(for: visualizationInput),
                    treeStore: visualizationInput.treeStore,
                    focusedWorkspaceTarget: $focusedWorkspaceTarget,
                    selectedNodeIDs: navigation.selectedNodeIDs,
                    selectedNodeID: navigation.selectedNodeID,
                    selectedAncestorIDs: navigation.selectedAncestorIDs,
                    link: link,
                    depthLimit: maxRenderedDepth,
                    layoutID: visualizationPresentation.layoutID,
                    discardPileRootNodeIDs: visualizationPresentation.discardPileRootNodeIDs,
                    movingToTrashRootNodeIDs: visualizationPresentation.movingToTrashRootNodeIDs,
                    onSelect: actions.selectNode,
                    onQuickLook: actions.quickLook,
                    onZoom: actions.selectAndFocusNode,
                    onSegmentClick: actions.recordSunburstSegmentClick,
                    onNavigateToParent: actions.navigateToParent,
                    fileDragController: actions.fileDragController,
                    onDiscardPileDragActiveChange: actions.setDiscardPileDragActive
                )
            case .treemap:
                VStack(spacing: 0) {
                    TreemapReadoutBar(readout: .folder(
                        visualizationInput.rootNode,
                        in: visualizationInput.treeStore
                    ))
                    .padding(.horizontal, 20)
                    .padding(.top, 4)

                    TreemapChartView(
                        rootNode: visualizationInput.rootNode,
                        treeStore: visualizationInput.treeStore,
                        activeTarget: scanState.selectedTarget,
                        focusedWorkspaceTarget: $focusedWorkspaceTarget,
                        selectedNodeID: navigation.selectedNodeID,
                        link: link,
                        depthLimit: maxRenderedDepth,
                        layoutID: visualizationPresentation.layoutID,
                        discardPileRootNodeIDs: visualizationPresentation.discardPileRootNodeIDs,
                        movingToTrashRootNodeIDs: visualizationPresentation.movingToTrashRootNodeIDs,
                        onSelect: actions.selectNode,
                        onQuickLook: actions.quickLook,
                        onZoom: actions.selectAndFocusNode,
                        fileDragController: actions.fileDragController,
                        onDiscardPileDragActiveChange: actions.setDiscardPileDragActive
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var contentsPane: some View {
        FileBrowserTableView(
            scanState: scanState,
            navigation: navigation,
            focusedWorkspaceTarget: $focusedWorkspaceTarget,
            showsTable: $showsContents,
            link: link,
            hiddenNodeIDs: movingToTrashRootNodeIDs,
            discardPileRootNodeIDs: discardPileRootNodeIDs,
            fileDragController: actions.fileDragController,
            actions: fileBrowserActions,
            model: actions.makeFileBrowserModel()
        )
    }

    private func visualizationParentNode(for input: DiskMapVisualizationInput) -> FileNodeRecord? {
        guard input.rootNode.id == focusNode.id else { return nil }
        return input.treeStore.parent(of: input.rootNode.id)
    }

    private var fileBrowserActions: FileBrowserActions {
        FileBrowserActions(
            quickLook: actions.quickLook,
            selectNode: actions.selectNodeImmediately,
            selectNodes: actions.selectNodesImmediately,
            selectNodesAfterViewUpdate: actions.selectNodes,
            expandSummarizedNode: actions.expandSummarizedNode,
            zoomIntoSelection: actions.zoomIntoSelection,
            rescanFolder: actions.rescanFolder,
            selectedFileActions: actions.selectedFileActions,
            bulkFileActions: actions.bulkFileActions,
            setDiscardPileDragActive: actions.setDiscardPileDragActive
        )
    }
}
