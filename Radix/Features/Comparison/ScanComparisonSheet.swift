import SwiftUI

/// Chooses both scans of a comparison, when no scan is on screen.
struct ScanComparisonSheet: View {
    let setup: ScanComparisonSetup
    let actions: ScanComparisonPickerActions

    @State private var isDropTargeted = false

    private static let mapSize: CGFloat = 176

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.bottom, 20)

            if let earlier = setup.earlier, let later = setup.later {
                maps(earlier: earlier, later: later)

                Text(ScanComparisonText.change(from: earlier, to: later))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .padding(.top, 18)
            } else {
                emptyMessage
                    .frame(maxWidth: .infinity, minHeight: 210)
            }

            ScanComparisonSetupNote(setup: setup, earlier: setup.earlier)
                .padding(.top, 10)

            buttons
                .padding(.top, 24)
        }
        .padding(20)
        .frame(width: 500)
        .background {
            if isDropTargeted { Color.accentColor.opacity(0.12) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            actions.addDroppedFiles(urls)
            return true
        } isTargeted: {
            isDropTargeted = $0
        }
        .loadsComparisonOverviews(earlier: setup.earlier, later: setup.later, using: actions.loadOverview)
    }

    private var header: some View {
        HStack {
            Text("Compare Scans")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 20)

            let folders = setup.folders
            if folders.count > 1, let later = setup.later {
                Picker("Folder", selection: Binding(get: { later.location }, set: { actions.chooseFolder($0) })) {
                    ForEach(folders) { folder in
                        Text(folder.title).tag(folder.location)
                    }
                }
                .frame(maxWidth: 300, alignment: .trailing)
                .fixedSize(horizontal: folders.allSatisfy { $0.title.count < 30 }, vertical: true)
                .help(later.location.path)
            } else if let later = setup.later {
                Text(later.displayName)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(later.location.path)
            }
        }
        // The same with and without the menu.
        .frame(height: 24)
    }

    // MARK: Scans

    private func maps(earlier: ScanComparisonCandidate, later: ScanComparisonCandidate) -> some View {
        let style = ScanMapOverviewStyle(later: later.overview, rootPath: later.location.path)
        let titles = ScanComparisonText.menuTitles(of: setup.scans.filter { $0.location == later.location })

        return HStack(spacing: 20) {
            map(of: earlier, style: style) {
                menu(Text("Earlier Scan"), scans: setup.earlierScans, titles: titles, selection: earlier.id) {
                    actions.chooseEarlier($0)
                }
            }

            Image(systemName: "arrow.right")
                .font(.title2.weight(.medium))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 58)
                .accessibilityHidden(true)

            map(of: later, style: style) {
                menu(
                    Text("Later Scan"), scans: setup.laterScans.filter { $0.location == later.location },
                    titles: titles, selection: later.id
                ) {
                    actions.chooseLater($0)
                }
            }
        }
    }

    private func map(
        of scan: ScanComparisonCandidate, style: ScanMapOverviewStyle, @ViewBuilder menu: () -> some View
    ) -> some View {
        VStack(spacing: 0) {
            ScanComparisonPreview(overview: scan.overview, style: style, size: Self.mapSize)
                .padding(.bottom, 12)

            menu()

            Text(RadixFormatters.size(scan.totalAllocatedSize))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .padding(.top, 5)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private func menu(
        _ label: Text, scans: [ScanComparisonCandidate], titles: [ScanComparisonCandidate.ID: String],
        selection: ScanComparisonCandidate.ID, choose: @escaping (ScanComparisonCandidate.ID) -> Void
    ) -> some View {
        Picker(selection: Binding(get: { selection }, set: choose)) {
            ForEach(scans) { scan in
                Text(titles[scan.id] ?? "").tag(scan.id)
            }
        } label: {
            label
        }
        .labelsHidden()
        .fixedSize()
        .help(scans.first { $0.id == selection }?.fileURL?.path ?? "")
    }

    // MARK: Nothing to choose

    @ViewBuilder
    private var emptyMessage: some View {
        if setup.isLoading {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text("Looking for Snapshots"))
        } else {
            ContentUnavailableView {
                ScanComparisonEmptyTitle(title: setup.later == nil ? Text("No Snapshots Yet") : Text("One More Snapshot Needed"))
            } description: {
                if let later = setup.later {
                    Text("Add another snapshot of “\(later.displayName)”, or drag it here.")
                } else {
                    Text("Add two snapshots of the same folder, or drag them here.")
                }
            } actions: {
                Button("Add Snapshots…", action: actions.chooseFiles)
            }
        }
    }

    private var buttons: some View {
        HStack {
            if setup.canCompare {
                Button("Add Snapshots…", action: actions.chooseFiles)
            }
            Spacer()
            Button("Cancel", role: .cancel, action: actions.cancel)
                .keyboardShortcut(.cancelAction)
            Button("Compare") {
                if let earlier = setup.earlier { actions.compare(earlier.id) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!setup.canCompare)
        }
    }
}
