import Accessibility
import AppKit
import SwiftUI

struct ScanComparisonPickerActions {
    let compare: (_ earlierID: ScanComparisonCandidate.ID) -> Void
    let chooseLater: (ScanComparisonCandidate.ID) -> Void
    let chooseFiles: () -> Void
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
    let setup: ScanComparisonSetup?
    let autosavesCurrentScan: Bool
    let isPresented: Binding<Bool>
    let canOpen: () -> Bool
    let open: () -> Void
    let actions: ScanComparisonPickerActions
}

/// Opens the list of earlier scans below it.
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
            if let setup = picker.setup {
                ScanComparisonPickerView(
                    setup: setup, autosavesCurrentScan: picker.autosavesCurrentScan, actions: picker.actions
                )
            }
        }
    }
}

/// Chooses what to compare the open scan with: one click on an earlier scan. The maps show both.
struct ScanComparisonPickerView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let setup: ScanComparisonSetup
    let autosavesCurrentScan: Bool
    /// Without a scan on screen there is nothing to attach a popover to.
    let isSheet: Bool
    let actions: ScanComparisonPickerActions
    /// Worked out once, because moving the highlight draws the list again.
    private let rows: [Row]
    private let dates: [ScanComparisonCandidate.ID: String]
    private let widestDate: String

    @State private var highlightedID: ScanComparisonCandidate.ID?
    /// Where the pointer was when the keyboard moved the highlight.
    @State private var pointerAtKeyPress: NSPoint?
    @State private var isDropTargeted = false
    @FocusState private var isFocused: Bool

    private static let mapSize: CGFloat = 114
    private static let rowHeight: CGFloat = 30
    private static let visibleRowCount = 6.5

    private struct Row: Identifiable {
        let scan: ScanComparisonCandidate
        let date: String
        let age: String
        let change: String

        var id: ScanComparisonCandidate.ID { scan.id }
    }

    init(
        setup: ScanComparisonSetup, autosavesCurrentScan: Bool, isSheet: Bool = false,
        actions: ScanComparisonPickerActions
    ) {
        self.setup = setup
        self.autosavesCurrentScan = autosavesCurrentScan
        self.isSheet = isSheet
        self.actions = actions

        let later = setup.later
        let scans = setup.earlierScans
        let dates = ScanComparisonText.dates(of: scans + [later].compactMap { $0 }, later: later)
        self.dates = dates
        widestDate = scans.compactMap { dates[$0.id] }.max { $0.count < $1.count } ?? ""
        rows = later.map { later in
            scans.map { scan in
                Row(
                    scan: scan, date: dates[scan.id] ?? "", age: Self.age(of: scan, before: later),
                    change: Self.change(from: scan, to: later)
                )
            }
        } ?? []
    }

    var body: some View {
        let highlighted = rows.first { $0.id == highlightedID }?.scan ?? setup.earlier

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

                list(highlighted: highlighted)
            } else {
                emptyMessage
                    .frame(maxWidth: .infinity, minHeight: 210)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }

            if let message = setup.errorMessage {
                note(message, systemImage: "exclamationmark.triangle.fill", style: .orange)
            } else if let message = setup.settingsNote(for: highlighted) {
                note(message, systemImage: "info.circle", style: .secondary)
            }

            Divider()
                .padding(.horizontal, 16)
                .padding(.vertical, 6)

            footer
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .frame(width: 320)
        .background {
            if isDropTargeted { Color.accentColor.opacity(0.12) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            actions.addDroppedFiles(urls)
            return true
        } isTargeted: {
            isDropTargeted = $0
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onAppear { isFocused = true }
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            moveHighlight(by: press.key == .upArrow ? -1 : 1, from: highlighted)
        }
        .onKeyPress(.return) {
            guard let highlighted else { return .ignored }
            actions.compare(highlighted.id)
            return .handled
        }
        .onExitCommand(perform: actions.cancel)
        // A file that was added is the one to compare with.
        .onChange(of: setup.earlierID) { _, _ in highlightedID = nil }
        .task(id: [highlighted, setup.later].compactMap { $0 }.filter { $0.overview == nil }.map(\.id)) {
            // Reads a whole file, so not for a scan that the pointer only passes.
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            for scan in [highlighted, setup.later] {
                guard let scan, scan.overview == nil, !Task.isCancelled else { continue }
                await actions.loadOverview(scan.id)
            }
        }
    }

    // MARK: Maps

    private func maps(earlier: ScanComparisonCandidate, later: ScanComparisonCandidate) -> some View {
        let style = ScanMapOverviewStyle(later: later.overview, rootPath: later.path)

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
                if isSheet, setup.scans.count > 2 {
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
            ZStack {
                if let overview = scan.overview {
                    ScanOverviewMap(overview: overview, style: style)
                        .transition(.opacity)
                } else {
                    ScanOverviewMap.Placeholder()
                        .transition(.opacity)
                }
            }
            // A popover makes anything flexible smaller before it grows.
            .frame(width: Self.mapSize, height: Self.mapSize)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: scan.overview)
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
                ForEach(setup.scansByLocation, id: \.location) { location, scans in
                    Section(location.path) {
                        ForEach(scans) { scan in
                            Text(scan.scanDate.formatted(date: .abbreviated, time: .shortened)).tag(scan.id)
                        }
                    }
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

    // MARK: Earlier scans

    private func list(highlighted: ScanComparisonCandidate) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        rowView(row, isHighlighted: row.id == highlighted.id)
                            .id(row.id)
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(height: Self.rowHeight * min(CGFloat(rows.count), Self.visibleRowCount))
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: highlighted.id) { _, id in
                if pointerAtKeyPress != nil { proxy.scrollTo(id) }
            }
        }
    }

    private func rowView(_ row: Row, isHighlighted: Bool) -> some View {
        let selectedText = Color(nsColor: .alternateSelectedControlTextColor)
        let secondary = isHighlighted ? AnyShapeStyle(selectedText.opacity(0.85)) : AnyShapeStyle(.secondary)

        return Button { actions.compare(row.id) } label: {
            HStack(spacing: 8) {
                Text(widestDate)
                    .hidden()
                    .overlay(alignment: .leading) { Text(row.date).fixedSize() }

                Text(row.age)
                    .foregroundStyle(secondary)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Text(row.change)
                    .foregroundStyle(secondary)
                    .fixedSize()
            }
            .lineLimit(1)
            .monospacedDigit()
            .padding(.horizontal, 10)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
            .foregroundStyle(isHighlighted ? AnyShapeStyle(selectedText) : AnyShapeStyle(.primary))
            .background(
                isHighlighted ? Color(nsColor: .selectedContentBackgroundColor) : .clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(row.scan.archiveURL?.path ?? "")
        .onHover { isInside in
            // Scrolling with the keyboard moves the rows below a pointer that stays where it is.
            guard isInside, pointerAtKeyPress != NSEvent.mouseLocation else { return }
            pointerAtKeyPress = nil
            highlight(row.id)
        }
        .contextMenu {
            Button(FileNodeAction.revealInFinder.title, systemImage: FileNodeAction.revealInFinder.systemImageName) {
                actions.revealInFinder(row.id)
            }
            Button("Remove from List", systemImage: "minus.circle") { actions.remove(row.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    private func moveHighlight(
        by offset: Int, from highlighted: ScanComparisonCandidate?
    ) -> KeyPress.Result {
        guard let index = rows.firstIndex(where: { $0.id == highlighted?.id }) else { return .ignored }
        pointerAtKeyPress = NSEvent.mouseLocation
        let row = rows[min(max(index + offset, 0), rows.count - 1)]
        highlight(row.id)
        // The keyboard focus stays on the whole view, so VoiceOver doesn't notice the move.
        AccessibilityNotification.Announcement([row.date, row.age, row.change].formatted(.list(type: .and, width: .narrow))).post()
        return .handled
    }

    private func highlight(_ id: ScanComparisonCandidate.ID) {
        if highlightedID != id { highlightedID = id }
    }

    private func date(of scan: ScanComparisonCandidate) -> String {
        dates[scan.id] ?? ""
    }

    private static func age(of scan: ScanComparisonCandidate, before later: ScanComparisonCandidate) -> String {
        // Files removed in Radix since then changed the open scan, but not its date.
        later.snapshotID == scan.snapshotID
            ? String(localized: "Saved before later changes", comment: "Describes a saved copy of the open scan, from before files were removed from it.")
            : ScanComparisonText.age(of: scan.scanDate, before: later.scanDate) ?? ""
    }

    private static func change(from scan: ScanComparisonCandidate, to later: ScanComparisonCandidate) -> String {
        let delta = later.totalAllocatedSize - scan.totalAllocatedSize
        return delta == 0
            ? String(localized: "Same size", comment: "Shown next to an earlier scan that is as large as the later one.")
            : ScanComparisonText.signedSize(delta)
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
                Label("Nothing to Compare Yet", systemImage: "clock.arrow.circlepath")
            } description: {
                if !later.isCurrentScan {
                    Text("Add an older snapshot of “\(later.displayName)” to see what changed.")
                } else if autosavesCurrentScan {
                    Text("Radix saves a snapshot after each scan. Scan again later to see what changed.")
                } else {
                    Text("Save a snapshot now, and you can see what changed the next time you scan.")
                }
            } actions: {
                if later.isCurrentScan, !autosavesCurrentScan {
                    VStack(spacing: 10) {
                        Button("Save a Snapshot After Each Scan…", action: actions.saveEveryScan)
                        Button("Save Only This Scan…", action: actions.exportSnapshot)
                            .buttonStyle(.link)
                    }
                }
            }
        } else {
            ContentUnavailableView {
                Label("No Scans to Compare", systemImage: "clock.arrow.circlepath")
            } description: {
                Text("Add two snapshots of the same folder, or drag them here.")
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Button("Other Snapshot…", action: actions.chooseFiles)
                .buttonStyle(.plain)
                .help("Choose a snapshot file to compare with")

            Spacer()

            if isSheet {
                Button("Cancel", role: .cancel, action: actions.cancel)
            }
        }
    }

    private func note(_ message: String, systemImage: String, style: some ShapeStyle) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage)
                .foregroundStyle(style)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }
}
