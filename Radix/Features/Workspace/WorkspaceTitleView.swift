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
        let trailingButtonsWidth: CGFloat = 200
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

/// The window's title: the path from the scanned folder to the open one, and what to know about this scan.
struct WorkspaceTitleView: View {
    @ObservedObject var navigation: WorkspaceNavigationModel

    let snapshot: ScanSnapshot
    let focusNode: FileNodeRecord
    let fullDiskAccessStatus: FullDiskAccessStatus
    /// Up to the edge of the map, so the path never runs into the inspector or the buttons.
    let space: WorkspaceTitleSpace
    let actions: WorkspaceActions

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            path
            WorkspaceScanStatusView(
                snapshot: snapshot,
                fullDiskAccessStatus: fullDiskAccessStatus,
                openFullDiskAccessSettings: actions.openFullDiskAccessSettings
            )
        }
        .lineLimit(1)
        .modifier(WorkspaceTitleWidth(space: space))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 4)
    }

    private var path: some View {
        let ancestors = Array(navigation.breadcrumbNodes.dropLast())

        return ViewThatFits(in: .horizontal) {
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
        .workspaceTourAnchor(.folderPath)
    }

    private func folderButtons(_ folders: ArraySlice<FileNodeRecord>) -> some View {
        ForEach(folders) { node in
            WorkspacePathFolderButton(node: node) { actions.focusNode(node.id) }
            separator
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func collapsedFoldersMenu(_ folders: ArraySlice<FileNodeRecord>) -> some View {
        Menu {
            ForEach(folders.reversed()) { node in
                Button(node.name, systemImage: symbolName(for: node)) { actions.focusNode(node.id) }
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
        } label: {
            HStack(spacing: 5) {
                Text(focusNode.name)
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
        .help(focusNode.url.path)
        .accessibilityLabel(String(
            localized: "Current location, \(focusNode.name)",
            comment: "Accessibility label for the breadcrumb button of the location currently shown."
        ))
    }

    private func symbolName(for node: FileNodeRecord) -> String {
        node.id == snapshot.root.id && snapshot.target.kind == .volume
            ? "internaldrive"
            : node.systemImageName
    }
}

private struct WorkspacePathFolderButton: View {
    let node: FileNodeRecord
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(node.name)
                .foregroundStyle(isHovered ? .primary : .secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(String(
            localized: "Show \(node.name)",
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
