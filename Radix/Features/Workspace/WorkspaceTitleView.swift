import Combine
import SwiftUI

/// How much room the title has. The toolbar gives its items as much as they ask for, so the
/// title has to know where the map ends.
@MainActor
final class WorkspaceTitleSpace: ObservableObject {
    @Published private(set) var maxWidth: CGFloat = 160

    var windowWidth: CGFloat = 0 {
        didSet { update() }
    }
    var contentFrame = CGRect.zero {
        didSet { update() }
    }

    private func update() {
        let windowButtonsWidth: CGFloat = 130
        let historyButtonsWidth: CGFloat = 96
        // They sit above the inspector once it is open, but it takes up no room yet when it starts to.
        let trailingButtonsWidth: CGFloat = 240
        let start = max(contentFrame.minX, windowButtonsWidth) + historyButtonsWidth
        let end = min(contentFrame.maxX - 12, windowWidth - trailingButtonsWidth)
        let width = max(end - start, 160)
        if width != maxWidth { maxWidth = width }
    }
}

private struct WorkspaceTitleWidth: ViewModifier {
    @ObservedObject var space: WorkspaceTitleSpace

    func body(content: Content) -> some View {
        content.frame(maxWidth: space.maxWidth, alignment: .leading)
    }
}

extension View {
    /// Lays out the two lines of the title up to the edge of the map, so they never run into
    /// the inspector or the buttons.
    func workspaceTitle(in space: WorkspaceTitleSpace) -> some View {
        lineLimit(1)
            .modifier(WorkspaceTitleWidth(space: space))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 4)
    }
}

/// The window's title: the path from the scanned folder to the open one, and what to know about this scan.
struct WorkspaceTitleView: View {
    @ObservedObject var navigation: WorkspaceNavigationModel

    let snapshot: ScanSnapshot
    let focusNode: FileNodeRecord
    let fullDiskAccessStatus: FullDiskAccessStatus
    let space: WorkspaceTitleSpace
    let actions: WorkspaceActions

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            WorkspacePathView(
                ancestors: navigation.breadcrumbNodes.dropLast().map {
                    WorkspacePathFolder(id: $0.id, name: $0.name, systemImage: symbolName(for: $0))
                },
                name: focusNode.name,
                help: focusNode.url.path,
                open: { actions.focusNode($0) }
            ) {
                menuItems
            }
            .workspaceTourAnchor(.folderPath)

            WorkspaceScanStatusView(
                snapshot: snapshot,
                fullDiskAccessStatus: fullDiskAccessStatus,
                openFullDiskAccessSettings: actions.openFullDiskAccessSettings
            )
        }
        .workspaceTitle(in: space)
    }

    @ViewBuilder
    private var menuItems: some View {
        Section {
            Button("Go to Path…", systemImage: "arrow.turn.down.right", action: actions.goToPath)
                .disabled(!actions.canGoToPath())
            if !snapshot.source.isImported {
                Button(FileNodeAction.revealInFinder.title, systemImage: FileNodeAction.revealInFinder.systemImageName) {
                    actions.bulkFileActions.revealInFinder([focusNode])
                }
            }
            Button(FileNodeAction.copyPath.title, systemImage: FileNodeAction.copyPath.systemImageName) {
                actions.bulkFileActions.copyPaths([focusNode])
            }
        }

        Section {
            if !snapshot.source.isImported {
                Button("Rescan Entire Scan", systemImage: "arrow.clockwise", action: actions.rescanEntireScan)
                    .disabled(!actions.canRescanEntireScan())
            }
            Button("Compare Scans…", systemImage: "rectangle.split.2x1", action: actions.compareScans)
                .disabled(!actions.canCompareScans())
            Button("Export Snapshot…", systemImage: "square.and.arrow.up", action: actions.exportSnapshot)
                .disabled(!actions.canExportSnapshot())
        }
    }

    private func symbolName(for node: FileNodeRecord) -> String {
        node.id == snapshot.root.id && snapshot.target.kind == .volume
            ? "internaldrive"
            : node.systemImageName
    }
}

struct WorkspacePathFolder: Identifiable {
    let id: String
    let name: String
    let systemImage: String
}

/// The path to the open folder. Each folder on it opens with a click, and the last one has a menu.
struct WorkspacePathView<MenuItems: View>: View {
    /// Outermost first, without the open folder.
    let ancestors: [WorkspacePathFolder]
    let name: String
    let help: String
    let open: (WorkspacePathFolder.ID) -> Void
    @ViewBuilder let menuItems: MenuItems

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(WorkspacePathLayout.collapsedAncestors(count: ancestors.count), id: \.self) { collapsed in
                HStack(spacing: 5) {
                    folderButtons(ancestors[..<collapsed.lowerBound])
                    if !collapsed.isEmpty {
                        collapsedFoldersMenu(ancestors[collapsed])
                        separator
                    }
                    folderButtons(ancestors[collapsed.upperBound...])

                    currentFolderMenu
                }
            }
        }
        .font(.title3)
    }

    private func folderButtons(_ folders: ArraySlice<WorkspacePathFolder>) -> some View {
        ForEach(folders) { folder in
            WorkspacePathFolderButton(name: folder.name) { open(folder.id) }
            separator
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func collapsedFoldersMenu(_ folders: ArraySlice<WorkspacePathFolder>) -> some View {
        Menu {
            ForEach(folders.reversed()) { folder in
                Button(folder.name, systemImage: folder.systemImage) { open(folder.id) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
                .frame(minWidth: 18, minHeight: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Show More Folders")
        .accessibilityLabel("Show More Folders")
    }

    private var currentFolderMenu: some View {
        Menu {
            menuItems
        } label: {
            HStack(spacing: 5) {
                Text(name)
                    .fontWeight(.semibold)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(help)
        .accessibilityLabel(String(
            localized: "Current location, \(name)",
            comment: "Accessibility label for the breadcrumb button of the location currently shown."
        ))
    }
}

private struct WorkspacePathFolderButton: View {
    let name: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(name)
                .foregroundStyle(isHovered ? .primary : .secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(String(
            localized: "Show \(name)",
            comment: "Accessibility label for a breadcrumb button that navigates to an ancestor location."
        ))
        .accessibilityHint(String(localized: "Navigates to this location.", comment: "Accessibility hint for ancestor breadcrumb buttons."))
    }
}

/// When the scan was made, whether files can be changed, and whether anything is missing.
private struct WorkspaceScanStatusView: View {
    @Environment(\.isReadOnlyMode) private var isReadOnlyMode

    let snapshot: ScanSnapshot
    let fullDiskAccessStatus: FullDiskAccessStatus
    let openFullDiskAccessSettings: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if snapshot.source.isImported || isReadOnlyMode {
                HStack(spacing: 3) {
                    Image(systemName: "lock.fill")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    if snapshot.source.isImported {
                        Text("Read-only snapshot")
                    } else {
                        Text("Read-only", tableName: "Interface")
                    }
                }
                .help(snapshot.source.isImported
                    ? Text("Imported snapshots are read-only.")
                    : Text("File cleanup actions are disabled.", tableName: "Interface"))
                dot
            }

            Group {
                if snapshot.source.isImported {
                    Text(scanDay)
                } else {
                    Text("Scanned \(scanDay)")
                }
            }
            .help(RadixFormatters.date(scanDate))

            if !snapshot.scanWarnings.isEmpty {
                dot
                WorkspaceWarningsButton(
                    snapshot: snapshot,
                    fullDiskAccessStatus: fullDiskAccessStatus,
                    openFullDiskAccessSettings: openFullDiskAccessSettings
                )
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        // The path gives way first; this has to stay readable.
        .fixedSize()
    }

    private var scanDate: Date { snapshot.finishedAt ?? snapshot.startedAt }

    /// The time is in the tooltip.
    private var scanDay: String {
        scanDate.formatted(date: .abbreviated, time: .omitted)
    }

    private var dot: some View {
        Text(verbatim: "·")
            .accessibilityHidden(true)
    }
}
