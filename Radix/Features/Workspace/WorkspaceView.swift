import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceActions {
    let fileDragController: FileDragController
    let makeFileBrowserModel: () -> FileBrowserModel
    let quickLook: () -> Bool
    let chooseFolder: () -> Void
    let startScan: (ScanTarget) -> Void
    let stopScan: () -> Void
    let rescan: () -> Void
    let rescanFolder: (FileNodeRecord.ID) -> Void
    let canRescanCurrentFolder: () -> Bool
    let compareScans: () -> Void
    let canCompareScans: () -> Bool
    let rescanEntireScan: () -> Void
    let canRescanEntireScan: () -> Bool
    let exportSnapshot: () -> Void
    let canExportSnapshot: () -> Bool
    let goToPath: () -> Void
    let canGoToPath: () -> Bool
    let handleDroppedURLs: @MainActor ([URL]) -> Bool
    let selectNodeImmediately: (String?) -> Void
    let selectNode: (String?) -> Void
    let selectNodesImmediately: (Set<String>, String?) -> Void
    let selectNodes: (Set<String>, String?) -> Void
    let focusNode: (String?) -> Void
    let selectAndFocusNode: (String) -> Void
    let navigateBack: () -> Void
    let navigateForward: () -> Void
    let navigateToParent: () -> Void
    let expandSummarizedNode: (FileNodeRecord) -> Void
    let zoomIntoSelection: () -> Void
    let recordSunburstSegmentClick: () -> Void
    let selectedFileActions: SelectedFileActions
    let bulkFileActions: BulkFileActions
    let openFullDiskAccessSettings: () -> Void
    let setDiscardPileDragActive: (Bool) -> Void
}

struct SelectedFileActions {
    let quickLook: () -> Void
    let revealInFinder: () -> Void
    let open: () -> Void
    let openInTerminal: () -> Void
    let copyPath: () -> Void
    let moveToTrash: () -> Void

    func perform(_ action: FileNodeAction) {
        switch action {
        case .quickLook:
            quickLook()
        case .revealInFinder:
            revealInFinder()
        case .open:
            open()
        case .openInTerminal:
            openInTerminal()
        case .copyPath:
            copyPath()
        case .moveToTrash:
            moveToTrash()
        }
    }
}

struct BulkFileActions {
    let revealInFinder: ([FileNodeRecord]) -> Void
    let copyPaths: ([FileNodeRecord]) -> Void
    let addToDiscardPile: ([FileNodeRecord]) -> Void
    let directTrashOverlapsProtectedNodes: ([FileNodeRecord]) -> Bool
    let moveToTrash: ([FileNodeRecord]) -> Void
}

struct WorkspaceView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ObservedObject var scanState: ScanCoordinator
    @ObservedObject var navigation: WorkspaceNavigationModel
    @Binding var isInspectorPresented: Bool
    @Binding var showsContents: Bool
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    @Binding var visualizationMode: ScanVisualizationMode

    let maxRenderedDepth: Int
    let showFreeSpaceInDiskMaps: Bool
    let discardPileRootNodeIDs: Set<FileNodeRecord.ID>
    let movingToTrashRootNodeIDs: Set<FileNodeRecord.ID>
    let startupDiskTarget: ScanTarget?
    let fullDiskAccessStatus: FullDiskAccessStatus
    let windowWidth: CGFloat
    let actions: WorkspaceActions

    @State private var contentFrame = CGRect.zero

    var body: some View {
        Group {
            if let snapshot = scanState.snapshot,
               let focusNode = navigation.currentFocusNode {
                ActiveWorkspaceView(
                    scanState: scanState,
                    navigation: navigation,
                    snapshot: snapshot,
                    focusNode: focusNode,
                    focusedWorkspaceTarget: $focusedWorkspaceTarget,
                    visualizationMode: visualizationMode,
                    maxRenderedDepth: maxRenderedDepth,
                    showFreeSpaceInDiskMaps: showFreeSpaceInDiskMaps,
                    discardPileRootNodeIDs: discardPileRootNodeIDs,
                    movingToTrashRootNodeIDs: movingToTrashRootNodeIDs,
                    showsContents: $showsContents,
                    actions: actions
                )
                .safeAreaInset(edge: .top, spacing: 0) {
                    // The system draws the title here, and it can't be replaced.
                    if #unavailable(macOS 15.0) {
                        titleView(snapshot: snapshot, focusNode: focusNode)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if scanState.isScanning {
                ScanningWorkspaceState(
                    progress: scanState.progress,
                    selectedTarget: scanState.selectedTarget,
                    actions: actions
                )
            } else {
                EmptyWorkspaceState(
                    startupDiskTarget: startupDiskTarget,
                    actions: actions
                )
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { contentFrame = $0 }
        .overlay(alignment: .top) {
            if let folderRescanState = scanState.folderRescanState, !folderRescanState.isBackground {
                FolderRescanProgressBanner(
                    state: folderRescanState,
                    progress: scanState.progress,
                    cancel: actions.stopScan
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .topBannerTransition()
            } else if let focusedNodeID = navigation.focusedNodeID,
                      scanState.backgroundRefreshManualRescanNodeIDs.contains(focusedNodeID),
                      !scanState.isScanOperationInProgress {
                BackgroundRefreshPausedBanner(rescan: actions.rescan)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .topBannerTransition()
            } else if let notice = scanState.scanCompletionNotice {
                ScanCompletionNoticeBanner(
                    notice: notice,
                    dismiss: scanState.dismissScanCompletionNotice
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .topBannerTransition()
            }
        }
        .animation(
            TopBannerPresentation.animation(reduceMotion: reduceMotion),
            value: scanState.folderRescanState
        )
        .animation(
            TopBannerPresentation.animation(reduceMotion: reduceMotion),
            value: scanState.scanCompletionNotice
        )
        .navigationTitle(windowTitle)
        .hidingWindowToolbarBackgroundWhenAvailable()
        .replacingWindowTitleWhenAvailable(isReplaced: navigation.currentFocusNode != nil)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    actions.navigateBack()
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                }
                .disabled(!navigation.canNavigateBack)
                .help("Back")

                Button {
                    actions.navigateForward()
                } label: {
                    Label("Forward", systemImage: "chevron.forward")
                }
                .disabled(!navigation.canNavigateForward)
                .help("Forward")
            }

            if let snapshot = scanState.snapshot, let focusNode = navigation.currentFocusNode {
                if #available(macOS 26.0, *) {
                    ToolbarItem(placement: .navigation) {
                        titleView(snapshot: snapshot, focusNode: focusNode)
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else if #available(macOS 15.0, *) {
                    ToolbarItem(placement: .navigation) {
                        titleView(snapshot: snapshot, focusNode: focusNode)
                    }
                }
            }

            ToolbarItem(placement: .automatic) { Spacer() }

            ToolbarItemGroup(placement: .automatic) {
                // With a finished scan on screen, starting another one is
                // File > Scan Folder, a drop or the sidebar.
                if scanState.snapshot == nil {
                    Button {
                        actions.chooseFolder()
                    } label: {
                        Label("Choose Folder", systemImage: "folder.badge.plus")
                    }
                    .disabled(scanState.isForegroundScanOperationInProgress)
                    .help("Choose Folder")
                }

                if scanState.canStopScan {
                    Button {
                        actions.stopScan()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .help("Stop Scan")
                } else if let snapshot = scanState.snapshot, !snapshot.source.isImported {
                    Button {
                        actions.rescan()
                    } label: {
                        Label(rescanButtonTitle, systemImage: "arrow.clockwise")
                    }
                    .disabled(!actions.canRescanCurrentFolder())
                    .help(rescanButtonHelp)
                    .workspaceTourAnchor(.rescan)
                }
            }

            if scanState.snapshot != nil {
                ToolbarItem(placement: .automatic) {
                    visualizationModePicker
                }

                ToolbarItem(placement: .automatic) {
                    Button {
                        isInspectorPresented.toggle()
                    } label: {
                        Label(inspectorToggleTitle, systemImage: "sidebar.trailing")
                    }
                    .labelStyle(.iconOnly)
                    .help(inspectorToggleTitle)
                    .workspaceTourAnchor(.inspector)
                }
            }
        }
        .onDrop(of: [.fileURL], delegate: WorkspaceFolderDrop(
            controller: actions.fileDragController, handleURLs: actions.handleDroppedURLs
        ))
    }
}

private struct WorkspaceFolderDrop: DropDelegate {
    let controller: FileDragController
    let handleURLs: @MainActor ([URL]) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        !controller.isDragging && info.hasItemsConforming(to: [.fileURL])
    }

    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [.fileURL]).first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in _ = handleURLs([url]) }
        }
        return true
    }
}

private extension WorkspaceView {
    var rescanButtonTitle: String {
        guard let snapshot = scanState.snapshot,
              let focusNode = navigation.currentFocusNode,
              focusNode.id != snapshot.root.id else {
            return String(localized: "Rescan Entire Scan")
        }
        return String(
            localized: "Rescan \(focusNode.name)",
            comment: "Toolbar action that refreshes the currently focused folder."
        )
    }

    var rescanButtonHelp: String {
        guard let finishedAt = scanState.snapshot?.finishedAt else { return rescanButtonTitle }
        return rescanButtonTitle + "\n" + String(localized: "Scanned \(RadixFormatters.date(finishedAt))")
    }

    var windowTitle: String {
        guard scanState.snapshot != nil, let focusNode = navigation.currentFocusNode else {
            return "Radix"
        }
        return focusNode.name
    }

    func titleView(snapshot: ScanSnapshot, focusNode: FileNodeRecord) -> some View {
        WorkspaceTitleView(
            navigation: navigation,
            snapshot: snapshot,
            focusNode: focusNode,
            fullDiskAccessStatus: fullDiskAccessStatus,
            maxWidth: titleMaxWidth,
            actions: actions
        )
    }

    /// The toolbar gives its items as much room as they ask for, so the title has to know
    /// where the map ends.
    var titleMaxWidth: CGFloat {
        let windowButtonsWidth: CGFloat = 130
        let historyButtonsWidth: CGFloat = 96
        // They sit above the inspector once it is open, but it takes up no room yet when it starts to.
        let trailingButtonsWidth: CGFloat = 200
        let start = max(contentFrame.minX, windowButtonsWidth) + historyButtonsWidth
        let end = min(contentFrame.maxX - 12, windowWidth - trailingButtonsWidth)
        return max(end - start, 160)
    }

    var visualizationModePicker: some View {
        Picker("Disk Map Style", selection: $visualizationMode) {
            Label("Sunburst", systemImage: "chart.pie")
                .labelStyle(.iconOnly)
                .tag(ScanVisualizationMode.sunburst)
            Label("Treemap", systemImage: "rectangle.split.3x3")
                .labelStyle(.iconOnly)
                .tag(ScanVisualizationMode.treemap)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .help("Disk Map Style")
        .accessibilityLabel("Disk map style")
        .workspaceTourAnchor(.visualization)
    }

    var inspectorToggleTitle: String {
        isInspectorPresented
            ? String(localized: "Hide Inspector", comment: "Toolbar action for hiding the inspector sidebar.")
            : String(localized: "Show Inspector", comment: "Toolbar action for showing the inspector sidebar.")
    }
}

private extension View {
    @ViewBuilder
    func hidingWindowToolbarBackgroundWhenAvailable() -> some View {
        if #available(macOS 15.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            self
        }
    }

    /// The path stands in for the title, which still names the window
    /// in the Window menu and Mission Control.
    @ViewBuilder
    func replacingWindowTitleWhenAvailable(isReplaced: Bool) -> some View {
        if #available(macOS 15.0, *) {
            toolbar(removing: isReplaced ? .title : nil)
        } else {
            self
        }
    }
}
