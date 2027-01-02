import Accessibility
import AppKit
import SwiftUI

struct ScanComparisonPickerActions {
    let compare: (_ earlierID: ScanComparisonCandidate.ID) -> Void
    let chooseLater: (ScanComparisonCandidate.ID) -> Void
    /// Only when nothing is on screen.
    let choose: (ScanComparisonCandidate.ID, ScanComparisonSetup.Slot) -> Void
    /// For one of the two scans, or for the earlier scan of the one on screen.
    let chooseFiles: (ScanComparisonSetup.Slot?) -> Void
    let addDroppedFiles: ([URL]) -> Void
    let remove: (ScanComparisonCandidate.ID) -> Void
    let revealInFinder: (ScanComparisonCandidate.ID) -> Void
    let loadOverview: (ScanComparisonCandidate.ID) async -> Void
    let saveEveryScan: () -> Void
    let exportSnapshot: () -> Void
    let cancel: () -> Void
}

/// What the toolbar button needs to open the picker.
struct ScanComparisonPicker {
    let comparison: ComparisonModel
    let autosavesCurrentScan: Bool
    let isPresented: Binding<Bool>
    let canOpen: () -> Bool
    let open: () -> Void
    let actions: ScanComparisonPickerActions
}

struct ScanComparisonButton: View {
    let title: String
    let picker: ScanComparisonPicker

    var body: some View {
        Button {
            if picker.isPresented.wrappedValue {
                picker.isPresented.wrappedValue = false
            } else {
                picker.open()
            }
        } label: {
            Label(title, systemImage: "clock.arrow.circlepath")
        }
        .labelStyle(.iconOnly)
        .help(title)
        .disabled(!picker.isPresented.wrappedValue && !picker.canOpen())
        .popover(isPresented: picker.isPresented, arrowEdge: .bottom) {
            ScanComparisonSetupReader(comparison: picker.comparison) { setup in
                ScanComparisonPickerView(
                    setup: setup, autosavesCurrentScan: picker.autosavesCurrentScan, actions: picker.actions
                )
            }
        }
    }
}

/// Reads the setup itself, so that a change to it updates only what is inside.
struct ScanComparisonSetupReader<Content: View>: View {
    let comparison: ComparisonModel
    @ViewBuilder let content: (ScanComparisonSetup) -> Content

    var body: some View {
        if let setup = comparison.setup {
            content(setup)
        }
    }
}

/// Chooses what to compare the open scan with: one click on an earlier scan. The maps show both.
struct ScanComparisonPickerView: View {
    let setup: ScanComparisonSetup
    let autosavesCurrentScan: Bool
    let actions: ScanComparisonPickerActions
    /// Worked out once, because moving the highlight draws the list again.
    private let rows: [ScanComparisonPickerList.Row]
    private let dates: [ScanComparisonCandidate.ID: String]
    private let widestDate: String

    /// The maps keep showing this scan while "Other Snapshot…" is highlighted.
    @State private var highlightedID: ScanComparisonCandidate.ID?
    @State private var isOtherHighlighted = false
    /// Where the pointer was when the keyboard moved the highlight.
    @State private var pointerAtKeyPress: NSPoint?
    @FocusState private var isFocused: Bool

    private static let mapSize: CGFloat = 114

    init(
        setup: ScanComparisonSetup, autosavesCurrentScan: Bool, actions: ScanComparisonPickerActions
    ) {
        self.setup = setup
        self.autosavesCurrentScan = autosavesCurrentScan
        self.actions = actions

        let later = setup.later
        let scans = setup.earlierScans
        let dates = ScanComparisonText.dates(of: scans + [later].compactMap { $0 }, later: later)
        self.dates = dates
        widestDate = scans.compactMap { dates[$0.id] }.max { $0.count < $1.count } ?? ""
        rows = later.map { later in
            scans.map { scan in
                ScanComparisonPickerList.Row(
                    id: scan.id, date: dates[scan.id] ?? "", age: Self.age(of: scan, before: later),
                    change: ScanComparisonText.sizeChange(from: scan, to: later), fileURL: scan.fileURL, canRemove: !scan.isCurrentScan
                )
            }
        } ?? []
    }

    var body: some View {
        let highlighted = setup.earlierScans.first { $0.id == highlightedID } ?? setup.earlier

        VStack(alignment: .leading, spacing: 0) {
            if let later = setup.later, let highlighted {
                maps(earlier: highlighted, later: later)
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                    .padding(.bottom, 14)

                Divider()
                    .padding(.horizontal, 16)

                Text("What changed since…")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 6)

                ScanComparisonPickerList(
                    rows: rows, widestDate: widestDate,
                    highlightedID: isOtherHighlighted ? nil : highlighted.id,
                    scrollsToHighlight: pointerAtKeyPress != nil, actions: actions, pointAt: point
                )
            } else {
                emptyMessage
                    .frame(maxWidth: .infinity, minHeight: 140)
                    // As for the maps: a popover would leave parts out to save space.
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(20)
            }

            ScanComparisonSetupNote(setup: setup, earlier: highlighted)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, rows.isEmpty ? 16 : 4)

            if !rows.isEmpty {
                Divider()
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                otherSnapshotRow
                    .padding(.horizontal, 6)
                    .padding(.bottom, 10)
            }
        }
        .frame(width: 340)
        .acceptsDroppedSnapshots(actions.addDroppedFiles)
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onAppear { isFocused = true }
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            guard !rows.isEmpty else { return .ignored }
            moveHighlight(by: press.key == .upArrow ? -1 : 1, from: highlighted)
            return .handled
        }
        .onKeyPress(.return) {
            if isOtherHighlighted {
                actions.chooseFiles(nil)
            } else if let highlighted {
                actions.compare(highlighted.id)
            } else {
                return .ignored
            }
            return .handled
        }
        .onExitCommand(perform: actions.cancel)
        // A file that was added is the one to compare with.
        .onChange(of: setup.earlierID) { _, _ in
            highlightedID = nil
            isOtherHighlighted = false
        }
        .loadsComparisonOverviews(of: highlighted == nil ? [] : [highlighted, setup.later], using: actions.loadOverview)
    }

    // MARK: Maps

    private func maps(earlier: ScanComparisonCandidate, later: ScanComparisonCandidate) -> some View {
        let style = ScanMapOverviewStyle(later: later.overview, rootPath: later.location.path)

        return HStack(spacing: 14) {
            map(of: earlier, style: style) {
                Text(date(of: earlier))
            }

            Image(systemName: "arrow.right")
                .font(.title3.weight(.medium))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 36)
                .accessibilityHidden(true)

            map(of: later, style: style) {
                if setup.laterScans.count > 1 {
                    laterScanMenu(later)
                } else {
                    Text(date(of: later))
                }
            }
        }
    }

    private func map(
        of scan: ScanComparisonCandidate, style: ScanMapOverviewStyle, @ViewBuilder date: () -> some View
    ) -> some View {
        VStack(spacing: 1) {
            ScanComparisonPreview(overview: scan.overview, style: style, size: Self.mapSize)
                .padding(.bottom, 7)

            date()
                .fontWeight(.medium)
                .lineLimit(1)

            Text(RadixFormatters.size(scan.totalAllocatedSize))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private func laterScanMenu(_ later: ScanComparisonCandidate) -> some View {
        Menu {
            Picker("Later Scan", selection: Binding(get: { later.id }, set: { actions.chooseLater($0) })) {
                let titles = ScanComparisonText.menuTitles(of: setup.scans)
                ForEach(setup.laterScans) { scan in
                    Text(titles[scan.id] ?? "").tag(scan.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Text(date(of: later))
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
        .fixedSize()
        .accessibilityLabel(Text("Later Scan"))
        .accessibilityValue(Text(date(of: later)))
        .help("The later of the two scans")
    }

    // MARK: Highlight

    /// The pointer is over a row, or over "Other Snapshot…" when `id` is nil.
    private func point(at id: ScanComparisonCandidate.ID?) {
        // Scrolling with the keyboard moves the rows below a pointer that stays where it is.
        guard pointerAtKeyPress != NSEvent.mouseLocation else { return }
        pointerAtKeyPress = nil
        isOtherHighlighted = id == nil
        if let id { highlightedID = id }
    }

    private func moveHighlight(by offset: Int, from highlighted: ScanComparisonCandidate?) {
        pointerAtKeyPress = NSEvent.mouseLocation
        // "Other Snapshot…" comes after the last scan.
        let current = isOtherHighlighted ? nil : rows.firstIndex { $0.id == highlighted?.id }
        let index = min(max((current ?? rows.count) + offset, 0), rows.count)
        isOtherHighlighted = index == rows.count
        var description = Self.otherSnapshotTitle
        if !isOtherHighlighted {
            let row = rows[index]
            highlightedID = row.id
            description = [row.date, row.age, row.change].formatted(.list(type: .and, width: .narrow))
        }
        // The keyboard focus stays on the whole view, so VoiceOver doesn't notice the move.
        AccessibilityNotification.Announcement(description).post()
    }

    private func date(of scan: ScanComparisonCandidate) -> String {
        dates[scan.id] ?? ""
    }

    private static func age(of scan: ScanComparisonCandidate, before later: ScanComparisonCandidate) -> String {
        // Removing files in Radix changes a scan, but not its date.
        scan.isBeforeCleanup(of: later)
            ? String(localized: "Before you removed files", comment: "Describes a saved copy of a scan, from before files were removed from it.")
            : ScanComparisonText.age(of: scan.scanDate, before: later.scanDate) ?? ""
    }

    // MARK: Nothing to choose

    @ViewBuilder
    private var emptyMessage: some View {
        if setup.isLoading {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text("Looking for Snapshots"))
        } else if let later = setup.later {
            ContentUnavailableView {
                emptyTitle(Text("Nothing to Compare Yet"))
            } description: {
                if !later.isLive {
                    Text("Add an older snapshot of “\(later.displayName)” to see what changed.")
                } else if autosavesCurrentScan {
                    Text("Radix saves a snapshot after each scan. Scan again later to see what changed.")
                }
            } actions: {
                if later.isLive, !autosavesCurrentScan {
                    VStack(spacing: 10) {
                        Button("Save a Snapshot After Each Scan…", action: actions.saveEveryScan)
                        Button("Save Only This Scan…", action: actions.exportSnapshot)
                            .buttonStyle(.link)
                        otherSnapshotButton
                            .buttonStyle(.link)
                    }
                } else {
                    otherSnapshotButton
                }
            }
        } else {
            ContentUnavailableView {
                emptyTitle(Text("No Snapshots Yet"))
            } description: {
                Text("Add two snapshots of the same folder, or drag them here.")
            } actions: {
                otherSnapshotButton
            }
        }
    }

    /// Closer together than in a label, whose spacing is for a whole window.
    private func emptyTitle(_ title: Text) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            title
                .bold()
        }
    }

    // MARK: Other snapshots

    private static var otherSnapshotTitle: String {
        String(localized: "Other Snapshot…", comment: "Below the list of earlier scans. Opens a panel to choose a snapshot file to compare with.")
    }

    private var otherSnapshotButton: some View {
        Button(Self.otherSnapshotTitle) { actions.chooseFiles(nil) }
            .help("Choose a snapshot file to compare with")
    }

    private var otherSnapshotRow: some View {
        otherSnapshotButton
            .buttonStyle(ScanComparisonPickerRowStyle(isHighlighted: isOtherHighlighted))
            .onHover { isInside in
                if isInside {
                    point(at: nil)
                } else if pointerAtKeyPress == nil {
                    isOtherHighlighted = false
                }
            }
    }
}
