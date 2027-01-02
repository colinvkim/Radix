import SwiftUI

struct ScanComparisonActions {
    let canShowInBrowser: (ScanComparisonItem) -> Bool
    let showInBrowser: (ScanComparisonItem) -> Void
    let canReveal: (ScanComparisonItem) -> Bool
    let reveal: (ScanComparisonItem) -> Void
    let copyPath: (ScanComparisonItem) -> Void
    let canChooseOtherScans: () -> Bool
    let chooseOtherScans: () -> Void
    let close: () -> Void
}

/// What changed between two scans, laid out like the workspace: a map, a list and the inspector.
struct ScanComparisonView: View {
    @ObservedObject var browser: ScanComparisonBrowserModel
    @Binding var isInspectorPresented: Bool
    @Binding var showsContents: Bool
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    let depthLimit: Int
    let titleSpace: WorkspaceTitleSpace
    let picker: ScanComparisonPicker
    let actions: ScanComparisonActions

    var body: some View {
        Group {
            if browser.comparison.rows.isEmpty {
                noChanges
            } else {
                WorkspaceSplitView(
                    topMinHeight: 260,
                    bottomMinHeight: 200,
                    collapsedBottomHeight: FileBrowserSearchFilterBar.height,
                    isBottomExpanded: $showsContents
                ) {
                    ScanComparisonMapView(
                        browser: browser, focusedWorkspaceTarget: $focusedWorkspaceTarget, depthLimit: depthLimit
                    )
                    .focusSection()
                } bottom: {
                    ScanComparisonListView(
                        browser: browser,
                        focusedWorkspaceTarget: $focusedWorkspaceTarget,
                        showsContents: $showsContents,
                        actions: actions
                    )
                    .focusSection()
                }
                .onExitCommand { browser.select(nil) }
            }
        }
        .focusedSceneObject(browser)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            // The system draws the title here, and it can't be replaced.
            if #unavailable(macOS 15.0) {
                title
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { titleSpace.contentFrame = $0 }
        .navigationTitle(windowTitle)
        .hidingWindowToolbarBackgroundWhenAvailable()
        .replacingWindowTitleWhenAvailable(isReplaced: true)
        .toolbar { toolbar }
    }

    private var noChanges: some View {
        let message = ScanComparisonText.noChanges(in: browser.comparison.summary)
        return ContentUnavailableView {
            Label(message.title, systemImage: "equal.circle")
        } description: {
            Text(message.description)
        } actions: {
            Button("Compare with Another Scan…", action: actions.chooseOtherScans)
                .disabled(!actions.canChooseOtherScans())
        }
    }

    private var windowTitle: String {
        String(
            localized: "Changes in \(browser.comparison.after.displayName)",
            comment: "Window title of a comparison of two scans, with the name of the scanned folder."
        )
    }

    private var title: some View {
        ScanComparisonTitleView(browser: browser, space: titleSpace, actions: actions)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button("Back", systemImage: "chevron.backward") { browser.goBack() }
                .disabled(!browser.canGoBack)
                .help("Back")

            Button("Forward", systemImage: "chevron.forward") { browser.goForward() }
                .disabled(!browser.canGoForward)
                .help("Forward")
        }

        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) { title }
                .sharedBackgroundVisibility(.hidden)
        } else if #available(macOS 15.0, *) {
            ToolbarItem(placement: .navigation) { title }
        }

        ToolbarItem(placement: .automatic) { Spacer() }

        ToolbarItem(placement: .automatic) {
            ScanComparisonButton(
                title: String(localized: "Compare with Another Scan", comment: "Toolbar action that chooses another earlier scan for the comparison."),
                picker: picker
            )
        }

        // Closing stands apart from the other buttons.
        if #available(macOS 26.0, *) { ToolbarSpacer(.fixed) }

        ToolbarItem(placement: .automatic) {
            Button("Close Comparison", systemImage: "xmark", action: actions.close)
                .labelStyle(.iconOnly)
                .help("Close the comparison and go back to the scan")
        }

        if #available(macOS 26.0, *) { ToolbarSpacer(.fixed) }

        ToolbarItem(placement: .automatic) {
            Button {
                isInspectorPresented.toggle()
            } label: {
                Label(inspectorToggleTitle, systemImage: "sidebar.trailing")
            }
            .labelStyle(.iconOnly)
            .help(inspectorToggleTitle)
        }
    }

    private var inspectorToggleTitle: String {
        isInspectorPresented
            ? String(localized: "Hide Inspector", comment: "Toolbar action for hiding the inspector sidebar.")
            : String(localized: "Show Inspector", comment: "Toolbar action for showing the inspector sidebar.")
    }
}
