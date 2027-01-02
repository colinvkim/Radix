import SwiftUI

/// Chooses both scans of a comparison, when no scan is on screen.
struct ScanComparisonSheet: View {
    let setup: ScanComparisonSetup
    let actions: ScanComparisonPickerActions

    @State private var isDropTargeted = false

    private static let mapSize: CGFloat = 176

    var body: some View {
        VStack(spacing: 0) {
            Text("Compare Scans")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 20)

            maps

            summary
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .padding(.top, 18)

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
        .loadsComparisonOverviews(of: [setup.earlier, setup.later], using: actions.loadOverview)
    }

    private var summary: Text {
        if let scans = setup.chosenScans {
            Text(ScanComparisonText.change(from: scans.before, to: scans.after))
        } else {
            Text("Choose two snapshots of the same folder.")
        }
    }

    // MARK: Scans

    private var maps: some View {
        let latest = setup.later ?? setup.earlier
        let style = ScanMapOverviewStyle(later: latest?.overview, rootPath: latest?.location.path ?? "/")
        let folders = setup.folders
        let titles = folders.reduce(into: [:]) { titles, folder in
            titles.merge(ScanComparisonText.menuTitles(of: folder.scans)) { title, _ in title }
        }

        return HStack(spacing: 20) {
            map(of: setup.earlier, as: .earlier, style: style, folders: folders, titles: titles)

            Image(systemName: "arrow.right")
                .font(.title2.weight(.medium))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 58)
                .accessibilityHidden(true)

            map(of: setup.later, as: .later, style: style, folders: folders, titles: titles)
        }
    }

    private func map(
        of scan: ScanComparisonCandidate?, as slot: ScanComparisonSetup.Slot, style: ScanMapOverviewStyle,
        folders: [ScanComparisonSetup.Folder], titles: [ScanComparisonCandidate.ID: String]
    ) -> some View {
        VStack(spacing: 0) {
            ScanComparisonPreview(overview: scan?.overview, style: style, size: Self.mapSize)
                .padding(.bottom, 12)

            menu(for: scan, as: slot, folders: folders, titles: titles)

            Group {
                if let scan {
                    Text(verbatim: "\(scan.displayName) · \(RadixFormatters.size(scan.totalAllocatedSize))")
                        .help(scan.location.path)
                } else {
                    // Keeps the height.
                    Text(verbatim: " ")
                        .accessibilityHidden(true)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.top, 5)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private func menu(
        for scan: ScanComparisonCandidate?, as slot: ScanComparisonSetup.Slot,
        folders: [ScanComparisonSetup.Folder], titles: [ScanComparisonCandidate.ID: String]
    ) -> some View {
        let other = slot == .earlier ? setup.later : setup.earlier
        let title = scan.flatMap { titles[$0.id] }.map { Text($0) } ?? Text("Choose Snapshot")

        return Menu {
            Picker(selection: Binding(get: { scan?.id }, set: { if let id = $0 { actions.choose(id, slot) } })) {
                ForEach(folders) { folder in
                    Section(folder.title) {
                        ForEach(folder.scans) { scan in
                            Text(titles[scan.id] ?? "")
                                .tag(Optional(scan.id))
                                .selectionDisabled(scan.id == other?.id)
                        }
                    }
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)

            Divider()

            Button("Other Snapshot…") { actions.chooseFile(slot) }
        } label: {
            title
        }
        .fixedSize()
        .help(scan?.fileURL?.path ?? "")
        .accessibilityLabel(slot == .earlier ? Text("Earlier Scan") : Text("Later Scan"))
        .accessibilityValue(title)
    }

    private var buttons: some View {
        HStack {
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
