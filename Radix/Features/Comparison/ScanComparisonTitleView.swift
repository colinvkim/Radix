import SwiftUI

/// The window's title in a comparison: the path to the open folder, and which scans these are.
struct ScanComparisonTitleView: View {
    @ObservedObject var browser: ScanComparisonBrowserModel

    let space: WorkspaceTitleSpace
    let actions: ScanComparisonActions

    var body: some View {
        let comparison = browser.comparison
        let folders = browser.folders

        VStack(alignment: .leading, spacing: 1) {
            WorkspacePathView(
                ancestors: ancestors(of: folders),
                name: folders.last?.name ?? comparison.after.displayName,
                help: folders.last?.fileURL?.path ?? comparison.after.rootPath,
                open: { browser.open($0) }
            ) {
                menuItems(folder: folders.last)
            }

            HStack(spacing: 4) {
                Text(ScanComparisonText.dates(of: comparison))
                    .help(ScanComparisonText.fullDates(of: comparison))
                    .accessibilityLabel(ScanComparisonText.spokenDates(of: comparison))

                if !comparison.coverage.issues.isEmpty {
                    Text(verbatim: "·")
                        .accessibilityHidden(true)
                    ScanComparisonNotesButton(coverage: comparison.coverage)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
        }
        .workspaceTitle(in: space)
    }

    private func ancestors(of folders: [ScanComparisonAggregateChange]) -> [WorkspacePathFolder] {
        guard !folders.isEmpty else { return [] }
        let root = WorkspacePathFolder(
            id: "", name: browser.comparison.after.displayName, systemImage: "folder.fill"
        )
        return [root] + folders.dropLast().map {
            WorkspacePathFolder(id: $0.relativePath, name: $0.name, systemImage: "folder.fill")
        }
    }

    @ViewBuilder
    private func menuItems(folder: ScanComparisonAggregateChange?) -> some View {
        if let folder, let item = browser.item(at: folder.relativePath) {
            ScanComparisonFileActions(item: item, actions: actions)
        }

        Section {
            Button("Choose Other Scans…", systemImage: "rectangle.split.2x1", action: actions.chooseOtherScans)
                .disabled(!actions.canChooseOtherScans())
            Button("Close Comparison", systemImage: "xmark", action: actions.close)
        }
    }
}

/// Says that the scans can't be compared exactly, and why. Only present when that is so.
private struct ScanComparisonNotesButton: View {
    let coverage: ScanComparisonCoverage

    @State private var showsNotes = false

    var body: some View {
        let notes = ScanComparisonText.notes(on: coverage)

        Button {
            showsNotes = true
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .imageScale(.small)
                Text("May be inexact")
            }
            .foregroundStyle(.orange)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Some changes may be missing or only look like changes")
        .popover(isPresented: $showsNotes, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Label("About These Changes", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)

                ForEach(notes, id: \.self) { note in
                    Text(note)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(width: 320, alignment: .leading)
            // The button sits in the one-line title.
            .lineLimit(nil)
        }
    }
}
