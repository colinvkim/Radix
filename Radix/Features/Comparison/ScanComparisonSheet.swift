import SwiftUI

/// Chooses both scans of a comparison, when no scan is on screen.
struct ScanComparisonSheet: View {
    let setup: ScanComparisonSetup
    let actions: ScanComparisonPickerActions

    private static let mapSize: CGFloat = 176

    var body: some View {
        VStack(spacing: 0) {
            Text("Compare Snapshots")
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
        .acceptsDroppedSnapshots(actions.addDroppedFiles)
        .loadsComparisonOverviews(of: [setup.earlier, setup.later], using: actions.loadOverview)
    }

    private var summary: Text {
        if let scans = setup.chosenScans {
            Text(ScanComparisonText.change(from: scans.before, to: scans.after))
        } else {
            Text("Choose two snapshots of the same folder.")
        }
    }

    private var maps: some View {
        let latest = setup.later ?? setup.earlier
        let style = ScanMapOverviewStyle(later: latest?.overview, rootPath: latest?.location.path ?? "/")

        return HStack(spacing: 20) {
            map(of: setup.earlier, as: .earlier, style: style)

            Image(systemName: "arrow.right")
                .font(.title2.weight(.medium))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 58)
                .accessibilityHidden(true)

            map(of: setup.later, as: .later, style: style)
        }
    }

    private func map(
        of scan: ScanComparisonCandidate?, as slot: ScanComparisonSetup.Slot, style: ScanMapOverviewStyle
    ) -> some View {
        VStack(spacing: 0) {
            ScanComparisonPreview(overview: scan?.overview, style: style, size: Self.mapSize)
                .padding(.bottom, 12)

            menu(for: scan, as: slot)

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

    private func menu(for scan: ScanComparisonCandidate?, as slot: ScanComparisonSetup.Slot) -> some View {
        let folders = setup.folders
        let titles = folders.reduce(into: [:]) { titles, folder in
            titles.merge(ScanComparisonText.menuTitles(of: folder.scans)) { title, _ in title }
        }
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

            Button("Choose File…") { actions.chooseFiles(slot) }
        } label: {
            title
        }
        .fixedSize()
        .help(scan?.fileURL?.path ?? "")
        .accessibilityLabel(slot == .earlier ? Text("Earlier Snapshot") : Text("Later Snapshot"))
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
            .disabled(!setup.canCompare || setup.isLoadingChoice)
        }
    }
}
