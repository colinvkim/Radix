import SwiftUI

struct RadixCommands: Commands {
    @ObservedObject var appModel: AppModel
    @ObservedObject var scanState: ScanCoordinator
    @ObservedObject var navigation: WorkspaceNavigationModel
    @ObservedObject var workspaceTour: WorkspaceTourController
    @FocusedValue(\.isDiscardPileUndoContext) private var isDiscardPileUndoContext
    @FocusedValue(\.isWorkspaceWindowFocused) private var isWorkspaceWindowFocused
    @FocusedValue(\.fileListFilterAction) private var fileListFilterAction
    @FocusedValue(\.isFileListSearchFieldFocused) private var isFileListSearchFieldFocused
    @FocusedValue(\.chartViewportAction) private var chartViewportAction
    @FocusedValue(\.showsContents) private var showsContents
    @FocusedObject private var comparison: ScanComparisonBrowserModel?

    var body: some Commands {
        let selectionIsInDiscardPile = appModel.selectionIsInDiscardPile
        let discardPileSelectionTitle: LocalizedStringKey = selectionIsInDiscardPile
            ? "Review Discard Pile"
            : "Add to Discard Pile"
        let selectedActionAvailability = navigation.selectionAvailability(
            activeTarget: scanState.selectedTarget,
            trashSafetyPolicy: scanState.trashSafetyPolicy,
            snapshotSource: scanState.snapshotSource,
            isReadOnlyMode: appModel.isReadOnlyMode
        )

        if isDiscardPileUndoContext == true {
            CommandGroup(replacing: .undoRedo) {
                Button { appModel.undoDiscardPileChange() } label: {
                    Text(verbatim: appModel.discardPile.undoManager.undoMenuItemTitle)
                }
                .keyboardShortcut("z")
                .disabled(!appModel.canUndoDiscardPileChange)

                Button { appModel.redoDiscardPileChange() } label: {
                    Text(verbatim: appModel.discardPile.undoManager.redoMenuItemTitle)
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!appModel.canRedoDiscardPileChange)
            }
        }

        SidebarCommands()
        if canUseMapCommands {
            InspectorCommands()
        } else {
            CommandGroup(after: .sidebar) {
                Button("Show Inspector", systemImage: "sidebar.trailing") {}
                    .keyboardShortcut("i", modifiers: [.command, .control])
                    .disabled(true)
            }
        }

        CommandGroup(after: .help) {
            Button("Take a Quick Tour") {
                appModel.startWorkspaceTour()
            }
            .disabled(isWorkspaceWindowFocused != true || !appModel.canStartWorkspaceTour)

            Button("Stop Tour") {
                workspaceTour.stop()
            }
            .disabled(isWorkspaceWindowFocused != true || !workspaceTour.isActive)
        }

        CommandGroup(after: .sidebar) {
            Button {
                showsContents?.wrappedValue.toggle()
            } label: {
                Text(verbatim: WorkspaceContentsVisibility.title(isShown: showsContents?.wrappedValue == true))
            }
            .keyboardShortcut("l", modifiers: [.command, .control])
            .disabled(!canUseMapCommands || comparison?.comparison.rows.isEmpty == true)
        }

        CommandGroup(after: .toolbar) {
            Button("Zoom In", systemImage: "plus.magnifyingglass") {
                chartViewportAction?(.zoomIn)
            }
            .keyboardShortcut("+", modifiers: [.command])
            .disabled(
                !canUseWorkspaceCommands ||
                    chartViewportAction == nil ||
                    scanState.snapshot == nil
            )

            Button("Zoom Out", systemImage: "minus.magnifyingglass") {
                chartViewportAction?(.zoomOut)
            }
            .keyboardShortcut("-", modifiers: [.command])
            .disabled(
                !canUseWorkspaceCommands ||
                    chartViewportAction == nil ||
                    scanState.snapshot == nil
            )

            Button("Actual Size") {
                chartViewportAction?(.reset)
            }
            .keyboardShortcut("0", modifiers: [.command])
            .disabled(
                !canUseWorkspaceCommands ||
                    chartViewportAction == nil ||
                    scanState.snapshot == nil
            )
        }

        CommandGroup(replacing: .newItem) {
            Button("Scan Folder…") {
                appModel.presentScanPanel(.folder, from: NSApp.keyWindow)
            }
            .keyboardShortcut("o")
            .disabled(isWorkspaceWindowFocused != true || scanState.isForegroundScanOperationInProgress)

            Button("Import Snapshot…", systemImage: "square.and.arrow.down") {
                appModel.presentScanPanel(.snapshot, from: NSApp.keyWindow)
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(isWorkspaceWindowFocused != true || !appModel.canImportScanSnapshot)

            Button("Export Snapshot…", systemImage: "square.and.arrow.up") {
                appModel.exportCurrentScan()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(isWorkspaceWindowFocused != true || !appModel.canExportCurrentScan)

            Divider()

            Button("Compare Scans…") {
                appModel.compareScanSnapshots()
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(isWorkspaceWindowFocused != true || !appModel.canCompareScanSnapshots)

            if appModel.comparison.result != nil {
                Button("Close Comparison") {
                    appModel.closeScanComparison()
                }
                .disabled(!canUseComparisonCommands)
            }

            Divider()

            Button("Rescan Current Folder") {
                appModel.rescan()
            }
            .keyboardShortcut("r")
            .disabled(!canUseWorkspaceCommands || !appModel.canRescanCurrentFolder)

            Button("Rescan Entire Scan") {
                appModel.rescanEntireScan()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!canUseWorkspaceCommands || !appModel.canRescanEntireScan)

            Button("Stop Scan", systemImage: "stop") {
                appModel.stopScan()
            }
            .keyboardShortcut(".")
            .disabled(isWorkspaceWindowFocused != true || !scanState.canStopScan)

            Divider()

            selectedFileActionCommand(
                .quickLook,
                availability: selectedActionAvailability,
                shortcut: "y"
            )

            selectedFileActionCommand(
                .open,
                availability: selectedActionAvailability,
                shortcut: "o",
                modifiers: [.command, .shift]
            )
            .labelStyle(.titleOnly)

            Button(
                FileNodeAction.openInTerminal.title,
                systemImage: FileNodeAction.openInTerminal.systemImageName
            ) {
                commandSelectedFileActions.perform(.openInTerminal)
            }
            .disabled(
                !canUseWorkspaceCommands ||
                    !FileNodeAction.openInTerminal.isEnabled(in: selectedActionAvailability)
            )

            selectedFileActionCommand(
                .revealInFinder,
                availability: selectedActionAvailability,
                shortcut: "j",
                modifiers: [.command, .shift]
            )

            Divider()

            Button(discardPileSelectionTitle, systemImage: "checklist") {
                if selectionIsInDiscardPile {
                    appModel.presentDiscardPileReview()
                } else {
                    appModel.addSelectedNodesToDiscardPile()
                }
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(
                !canUseWorkspaceCommands ||
                    (!selectionIsInDiscardPile
                        && !selectedActionAvailability.canMoveToTrash)
            )

            selectedFileActionCommand(
                .moveToTrash,
                availability: selectedActionAvailability,
                shortcut: .delete
            )
        }

        CommandGroup(after: .pasteboard) {
            selectedFileActionCommand(
                .copyPath,
                availability: selectedActionAvailability,
                shortcut: "c",
                modifiers: [.command, .shift]
            )
            .labelStyle(.titleOnly)
        }

        CommandGroup(after: .textEditing) {
            Menu("Find") {
                Button("Search Current Contents") {
                    fileListFilterAction?(.currentContents)
                }
                .keyboardShortcut("f")
                .disabled(!canUseMapCommands || fileListFilterAction == nil)

                Button(comparison == nil ? "Search Entire Scan" : "Search All Changes") {
                    fileListFilterAction?(.entireScan)
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!canUseMapCommands || fileListFilterAction == nil)
            }
        }

        CommandMenu("Navigate") {
            Button("Back", systemImage: "chevron.left") {
                if let comparison { comparison.goBack() } else { appModel.navigateBack() }
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(!canUseMapCommands || !(comparison?.canGoBack ?? navigation.canNavigateBack))

            Button("Forward", systemImage: "chevron.forward") {
                if let comparison { comparison.goForward() } else { appModel.navigateForward() }
            }
            .keyboardShortcut("]", modifiers: [.command])
            .disabled(!canUseMapCommands || !(comparison?.canGoForward ?? navigation.canNavigateForward))

            Divider()

            Button("Go to Path…") {
                appModel.presentGoToPath()
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(!canUseWorkspaceCommands || !appModel.canGoToPath)

            Button("Go to Parent", systemImage: "arrow.up") {
                if let comparison { comparison.goToParent() } else { appModel.navigateToParent() }
            }
            .keyboardShortcut(.upArrow, modifiers: [.command])
            .disabled(!canUseMapCommands || !(comparison?.canGoToParent ?? navigation.canNavigateToParent))

            Divider()

            Button("Zoom Into Selection") {
                if let comparison { comparison.openSelection() } else { appModel.zoomIntoSelection() }
            }
            .keyboardShortcut(.downArrow, modifiers: [.command])
            .disabled(!canUseMapCommands || !(comparison.map { $0.canOpen($0.selectedPath) } ?? appModel.canZoomIntoSelection))

            Button("Back to Scan Root") {
                if let comparison { comparison.open("") } else { appModel.resetFocusToRoot() }
            }
            .disabled(!canUseMapCommands || !(comparison?.canGoToParent ?? !navigation.isFocusedAtRoot))
        }
    }

    private var canUseWorkspaceCommands: Bool {
        isWorkspaceWindowFocused == true && appModel.canUseWorkspaceCommands
            && appModel.presentationCoordinator.activeDestination == nil
    }

    private var canUseComparisonCommands: Bool {
        isWorkspaceWindowFocused == true && appModel.comparison.result != nil
            && appModel.presentationCoordinator.activeDestination == nil
    }

    /// The commands for the map, the list and the inspector, which a comparison has too.
    private var canUseMapCommands: Bool {
        // Without its model the commands would reach the workspace behind the comparison.
        if appModel.comparison.result != nil { return canUseComparisonCommands && comparison != nil }
        return canUseWorkspaceCommands && scanState.snapshot != nil
    }

    private var commandSelectedFileActions: SelectedFileActions {
        .selection(of: appModel) { appModel.toggleQuickLookForSelected() }
    }

    private func selectedFileActionCommand(
        _ action: FileNodeAction,
        availability: FileNodeActionAvailability,
        shortcut: KeyEquivalent,
        modifiers: EventModifiers = [.command]
    ) -> some View {
        Button(action.title, systemImage: action.systemImageName) {
            commandSelectedFileActions.perform(action)
        }
        .keyboardShortcut(shortcut, modifiers: modifiers)
        .disabled(
            !canUseWorkspaceCommands ||
                !action.isEnabled(in: availability) ||
                (action == .moveToTrash &&
                    (appModel.directTrashOverlapsProtectedNodes(navigation.selectedNodes) || isFileListSearchFieldFocused == true))
        )
    }
}
