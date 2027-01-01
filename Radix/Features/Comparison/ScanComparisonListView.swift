import SwiftUI

/// The changes as a list. Freed and added space form one chart around the line between their columns.
struct ScanComparisonListView: View {
    @ObservedObject var browser: ScanComparisonBrowserModel
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    @Binding var showsContents: Bool
    let actions: ScanComparisonActions

    @FocusState private var isSearchFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScanComparisonFilterBar(
                browser: browser, isSearchFieldFocused: $isSearchFieldFocused, showsContents: $showsContents
            )

            if showsContents {
                Divider()

                content
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .focusedSceneValue(\.fileListFilterAction) { target in
            browser.scope = target == .entireScan ? .allChanges : .folder
            isSearchFieldFocused = true
        }
        .focusedSceneValue(\.isFileListSearchFieldFocused, isSearchFieldFocused)
        .onChange(of: browser.searchText) { _, text in
            // Results need somewhere to appear.
            if !text.isEmpty { showsContents = true }
        }
    }

    @ViewBuilder
    private var content: some View {
        if browser.listing.isEmpty {
            if browser.isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyMessage
            }
        } else {
            table
        }
    }

    private var emptyMessage: some View {
        ContentUnavailableView {
            Label("No Matching Changes", systemImage: "magnifyingglass")
        } description: {
            if browser.changeKinds.isEmpty {
                Text("Choose one or more change types to display.")
            } else {
                Text("Try a different search or adjust the filters.")
            }
        } actions: {
            if browser.isFiltered {
                Button("Show All Changes") { browser.changeKinds = ScanComparisonBrowserModel.allChangeKinds }
            }
            if browser.isSearching, browser.scope == .folder {
                Button("Search All Changes") { browser.scope = .allChanges }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var selection: Binding<String?> {
        Binding(get: { browser.selectedPath }, set: { browser.select($0) })
    }

    private var table: some View {
        let showsLocation = browser.scope == .allChanges
        let largestAmount = browser.listing.largestAmount

        return ScrollViewReader { proxy in
            Table(browser.listing, selection: selection, sortOrder: $browser.sortOrder) {
                TableColumn("Name", sortUsing: ScanComparisonRowComparator(field: .relativePath)) { item in
                    ScanComparisonNameCell(
                        item: item,
                        location: showsLocation ? item.parentPath : nil
                    )
                }
                .width(min: 180, ideal: 300)

                TableColumn("Freed", sortUsing: ScanComparisonRowComparator(field: .decrease, order: .reverse)) { item in
                    ScanComparisonAmountCell(
                        side: .freed, amount: item.reclaimedAllocatedSize, largestAmount: largestAmount
                    )
                }
                .width(min: 110, ideal: 170)
                .alignment(.trailing)

                TableColumn("Added", sortUsing: ScanComparisonRowComparator(field: .increase, order: .reverse)) { item in
                    ScanComparisonAmountCell(
                        side: .added, amount: item.increasedAllocatedSize, largestAmount: largestAmount
                    )
                }
                .width(min: 110, ideal: 170)

                TableColumn("Net Change", sortUsing: ScanComparisonRowComparator(field: .allocatedDelta, order: .reverse)) { item in
                    Text(item.allocatedDelta == 0 ? "—" : ScanComparisonText.signedSize(item.allocatedDelta))
                        .monospacedDigit()
                }
                .width(min: 84, ideal: 96)

                TableColumn("What Changed", sortUsing: ScanComparisonRowComparator(field: .changeKind)) { item in
                    Text(item.kind?.title ?? ScanComparisonText.changes(item.changeCount))
                        .foregroundStyle(.secondary)
                }
                .width(min: 84, ideal: 110)
            }
            .tableStyle(.inset)
            .alternatingRowBackgrounds(.enabled)
            .id(browser.listingGeneration)
            .accessibilityLabel("Changes")
            .accessibilityHint("Select a row to inspect it. Double-click a folder to open it.")
            .contextMenu(forSelectionType: ScanComparisonItem.ID.self) { paths in
                if let item = item(in: paths) { contextMenu(for: item) }
            } primaryAction: { paths in
                if let item = item(in: paths) { performPrimaryAction(on: item) }
            }
            .tableKeyboardFocus($focusedWorkspaceTarget, equals: .contents)
            .onAppear { scrollToSelection(proxy) }
            .onChange(of: browser.selectedPath) { _, _ in scrollToSelection(proxy) }
        }
    }

    /// Shows what was selected in the map, or the folder that was just left.
    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard focusedWorkspaceTarget != .contents, let path = browser.selectedPath else { return }
        proxy.scrollTo(path)
    }

    private func item(in paths: Set<String>) -> ScanComparisonItem? {
        guard paths.count == 1, let path = paths.first else { return nil }
        return browser.item(at: path)
    }

    @ViewBuilder
    private func contextMenu(for item: ScanComparisonItem) -> some View {
        if browser.canOpen(item.relativePath) {
            Button("Open", systemImage: "folder") { browser.open(item.relativePath) }
        }
        if browser.scope == .allChanges, item.parentPath != browser.folderPath {
            Button("Show in Enclosing Folder", systemImage: "arrow.turn.left.up") {
                browser.scope = .folder
                browser.open(item.parentPath, selecting: item.relativePath)
            }
        }
        ScanComparisonFileActions(item: item, actions: actions)
    }

    private func performPrimaryAction(on item: ScanComparisonItem) {
        if browser.canOpen(item.relativePath) {
            browser.open(item.relativePath)
        } else if actions.canShowInBrowser(item) {
            actions.showInBrowser(item)
        } else if actions.canReveal(item) {
            actions.reveal(item)
        }
    }
}

/// What can be done with the file itself, as far as it still exists in the open scan.
struct ScanComparisonFileActions: View {
    let item: ScanComparisonItem
    let actions: ScanComparisonActions

    var body: some View {
        Section {
            Button("Show in File Browser", systemImage: "list.bullet.rectangle") { actions.showInBrowser(item) }
                .disabled(!actions.canShowInBrowser(item))
            Button(FileNodeAction.revealInFinder.title, systemImage: FileNodeAction.revealInFinder.systemImageName) {
                actions.reveal(item)
            }
            .disabled(!actions.canReveal(item))
        }

        Section {
            Button(FileNodeAction.copyPath.title, systemImage: FileNodeAction.copyPath.systemImageName) {
                actions.copyPath(item)
            }
            .disabled(item.displayNode == nil)
        }
    }
}

private struct ScanComparisonNameCell: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.colorScheme) private var colorScheme

    let item: ScanComparisonItem
    /// Where the item is, if the list has more than one folder.
    let location: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.systemImageName)
                .foregroundStyle(iconStyle)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(subtitle)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var iconStyle: AnyShapeStyle {
        guard backgroundProminence != .increased else { return AnyShapeStyle(.primary) }
        return item.mainSide.map { AnyShapeStyle($0.color(in: colorScheme)) } ?? AnyShapeStyle(.secondary)
    }

    private var subtitle: String? {
        if let origin = item.movedFromRelativePath {
            return String(localized: "Moved from \(origin)", comment: "Where an item in a comparison was in the earlier scan.")
        }
        return location?.isEmpty == false ? location : nil
    }
}

/// An amount with its bar. The bars of both sides start at the line between the two columns.
private struct ScanComparisonAmountCell: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.colorScheme) private var colorScheme

    let side: ScanComparisonSide
    let amount: Int64
    let largestAmount: Int64

    var body: some View {
        if amount > 0 {
            ScanComparisonBarLayout(
                side: side, fraction: largestAmount > 0 ? Double(amount) / Double(largestAmount) : 0
            ) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(backgroundProminence == .increased
                        ? AnyShapeStyle(.primary.opacity(0.7))
                        : AnyShapeStyle(side.color(in: colorScheme)))

                Text(RadixFormatters.size(amount))
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
    }
}

/// Puts a bar at the inner edge of the column and its amount next to it. Every row leaves the
/// same room for the amount, so the bars can be compared.
private struct ScanComparisonBarLayout: Layout {
    private static let textWidth: CGFloat = 64
    private static let spacing: CGFloat = 6
    private static let barHeight: CGFloat = 10

    let side: ScanComparisonSide
    let fraction: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let text = subviews[1].sizeThatFits(.unspecified)
        let width = proposal.width.map { $0.isFinite ? $0 : 170 } ?? 170
        return CGSize(width: width, height: max(text.height, Self.barHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let barWidth = max((bounds.width - Self.textWidth - Self.spacing) * fraction, 2)
        let bar = ProposedViewSize(width: barWidth, height: Self.barHeight)
        let text = ProposedViewSize(width: max(bounds.width - barWidth - Self.spacing, 0), height: bounds.height)
        switch side {
        case .freed:
            subviews[0].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: bar)
            subviews[1].place(
                at: CGPoint(x: bounds.maxX - barWidth - Self.spacing, y: bounds.midY), anchor: .trailing, proposal: text
            )
        case .added:
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: bar)
            subviews[1].place(
                at: CGPoint(x: bounds.minX + barWidth + Self.spacing, y: bounds.midY), anchor: .leading, proposal: text
            )
        }
    }
}
