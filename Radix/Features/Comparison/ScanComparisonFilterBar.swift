import SwiftUI

struct ScanComparisonFilterBar: View {
    @ObservedObject var browser: ScanComparisonBrowserModel
    @FocusState.Binding var isSearchFieldFocused: Bool
    @Binding var showsContents: Bool

    @State private var showsFilters = false

    var body: some View {
        HStack(spacing: 10) {
            scopeMenu

            TextField(prompt, text: $browser.searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFieldFocused)

            if browser.isRefreshing {
                ProgressView()
                    .controlSize(.small)
            }

            if !browser.searchText.isEmpty {
                Button {
                    browser.searchText = ""
                } label: {
                    Label("Clear Search", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear Search")
            }

            filterButton

            ContentsToggleButton(showsContents: $showsContents)
        }
        .contentsBar()
    }

    private var prompt: String {
        switch browser.scope {
        case .folder:
            String(localized: "Search this folder", comment: "Search field placeholder for the changes directly in the open folder of a comparison.")
        case .allChanges:
            String(localized: "Search all changes", comment: "Search field placeholder for every change in the open folder of a comparison, at any depth.")
        }
    }

    private var scopeMenu: some View {
        Menu {
            Picker("Show", selection: $browser.scope) {
                Text("This Folder").tag(ScanComparisonScope.folder)
                Text("All Changes Inside").tag(ScanComparisonScope.allChanges)
            }
            .pickerStyle(.inline)
            .labelsHidden()

            // No column stands for this order, so its header can't bring it back.
            Button("Sort by Amount of Change") {
                browser.sortOrder = ScanComparisonRowComparator.defaultSortOrder
            }
            .disabled(browser.sortOrder == ScanComparisonRowComparator.defaultSortOrder)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: browser.scope == .folder ? "folder" : "list.bullet.indent")
                Text(browser.scope == .folder ? "This Folder" : "All Changes Inside")
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .help("Choose which changes the list shows")
    }

    private var filterButton: some View {
        Button {
            showsFilters = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: browser.isFiltered
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle")
                Text("Filters")
                if browser.isFiltered {
                    Text(verbatim: "(\(browser.hiddenKindCount))")
                        .monospacedDigit()
                }
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .foregroundStyle(browser.isFiltered ? Color.accentColor : .secondary)
        .help("Filter by Type of Change")
        .accessibilityLabel("Filter by Type of Change")
        .accessibilityValue(filterDescription)
        .popover(isPresented: $showsFilters, arrowEdge: .bottom) {
            ScanComparisonKindFilter(browser: browser)
        }
    }

    private var filterDescription: String {
        ScanComparisonChangeKind.allCases.filter(browser.changeKinds.contains).map(\.title).formatted(.list(type: .and))
    }
}

/// Filters the map and the list.
private struct ScanComparisonKindFilter: View {
    @ObservedObject var browser: ScanComparisonBrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Show Changes")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                ForEach(ScanComparisonChangeKind.allCases) { kind in
                    GridRow {
                        Toggle(kind.title, isOn: isIncluded(kind))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(browser.comparison.summary.count(of: kind), format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .gridColumnAlignment(.trailing)
                    }
                }
            }

            if browser.isFiltered {
                Divider()

                Button("Show All Changes") { browser.changeKinds = ScanComparisonBrowserModel.allChangeKinds }
            }
        }
        .padding(16)
        .frame(width: 220, alignment: .leading)
    }

    private func isIncluded(_ kind: ScanComparisonChangeKind) -> Binding<Bool> {
        Binding(
            get: { browser.changeKinds.contains(kind) },
            set: { isIncluded in
                if isIncluded {
                    browser.changeKinds.insert(kind)
                } else {
                    browser.changeKinds.remove(kind)
                }
            }
        )
    }
}
