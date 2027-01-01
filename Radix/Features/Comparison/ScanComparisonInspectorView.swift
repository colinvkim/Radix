import SwiftUI

/// The selected change, or without a selection the open folder and the two scans.
struct ScanComparisonInspectorView: View {
    @ObservedObject var browser: ScanComparisonBrowserModel
    let actions: ScanComparisonActions

    var body: some View {
        Group {
            if let item = browser.selectedItem {
                itemDetails(item)
            } else {
                overview
            }
        }
        .formStyle(.grouped)
        .contentMargins(.horizontal, 0, for: .scrollContent)
    }

    // MARK: Selection

    private func itemDetails(_ item: ScanComparisonItem) -> some View {
        let canShowInBrowser = actions.canShowInBrowser(item)
        let canReveal = actions.canReveal(item)

        return Form {
            Section {
                InspectorHeader(
                    systemImage: item.systemImageName,
                    title: item.name,
                    path: item.displayNode?.url.path ?? item.relativePath
                )
            }

            Section {
                ScanComparisonBalance(
                    delta: item.allocatedDelta,
                    freed: item.reclaimedAllocatedSize, added: item.increasedAllocatedSize,
                    sizes: item.sizes, movedSize: browser.movedSize(into: item.relativePath)
                )
            }

            if let origin = item.movedFromRelativePath {
                Section {
                    detail("Moved From", origin)
                }
            }

            Section {
                LabeledContent("What Changed") {
                    Text(item.kind?.title ?? ScanComparisonText.changes(item.changeCount))
                }
                LabeledContent("Kind", value: item.itemKind)
                if let modified = item.displayNode?.lastModified {
                    LabeledContent("Modified", value: RadixFormatters.date(modified))
                }
            }

            if !canShowInBrowser, !canReveal {
                Section {
                    Text(item.afterNode == nil
                        ? "This item isn’t in the later scan anymore."
                        : "Open the later scan to see this item in the file browser or in Finder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .inspectorActionBar(canShowInBrowser || canReveal ? InspectorActionBarLayout {
            VStack(spacing: 8) {
                if canReveal {
                    actionButton(FileNodeAction.revealInFinder.title, systemImage: FileNodeAction.revealInFinder.systemImageName) {
                        actions.reveal(item)
                    }
                }
                if canShowInBrowser {
                    actionButton(
                        String(localized: "Show in File Browser", comment: "Action that shows a changed item in the scan."),
                        systemImage: "list.bullet.rectangle", isProminent: true
                    ) {
                        actions.showInBrowser(item)
                    }
                }
            }
        } : nil)
    }

    private func detail(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func actionButton(
        _ title: String, systemImage: String, isProminent: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity)
        }
        .inspectorActionStyle(isProminent: isProminent)
    }

    // MARK: Overview

    private var overview: some View {
        let comparison = browser.comparison
        let folder = browser.item(at: browser.folderPath)
        let notes = ScanComparisonText.notes(on: comparison.coverage)

        return Form {
            Section {
                InspectorHeader(
                    systemImage: folder?.systemImageName ?? "folder.fill",
                    title: folder?.name ?? comparison.after.displayName,
                    path: folder?.displayNode?.url.path ?? comparison.after.rootPath
                )
            }

            Section {
                if let folder {
                    ScanComparisonBalance(
                        delta: folder.allocatedDelta,
                        freed: folder.reclaimedAllocatedSize, added: folder.increasedAllocatedSize,
                        sizes: folder.sizes, movedSize: browser.movedSize(into: folder.relativePath)
                    )
                } else {
                    ScanComparisonBalance(
                        delta: comparison.summary.allocatedDelta,
                        freed: comparison.summary.grossReclaimedAllocatedSize,
                        added: comparison.summary.grossIncreasedAllocatedSize,
                        sizes: nil, movedSize: 0
                    )
                }
            }

            if !comparison.rows.isEmpty {
                Section("Changes") {
                    kindsTable
                }
            }

            Section("Scans") {
                scansTable(comparison)
            }

            if !notes.isEmpty {
                Section("Notes") {
                    ForEach(notes, id: \.self) { note in
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var kindsTable: some View {
        Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 8) {
            ForEach(browser.kindSummaries) { summary in
                GridRow {
                    Text(summary.kind.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .gridColumnAlignment(.leading)
                    Text(summary.count, format: .number)
                        .foregroundStyle(.secondary)
                    Text(summary.allocatedDelta == 0 ? "—" : ScanComparisonText.signedSize(summary.allocatedDelta))
                }
                .lineLimit(1)
                .accessibilityElement(children: .combine)
            }
        }
        .monospacedDigit()
    }

    private func scansTable(_ comparison: ScanComparison) -> some View {
        let summary = comparison.summary

        return Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Color.clear
                    .gridCellUnsizedAxes([.horizontal, .vertical])
                Text("Earlier")
                Text("Later")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if Calendar.current.isDate(comparison.before.comparisonDate, inSameDayAs: comparison.after.comparisonDate) {
                row("Time", time(comparison.before), time(comparison.after))
            } else {
                row("Date", day(comparison.before), day(comparison.after))
            }
            row("Size", RadixFormatters.size(summary.beforeAllocatedSize), RadixFormatters.size(summary.afterAllocatedSize))
            row("Files", summary.beforeFileCount.formatted(), summary.afterFileCount.formatted())
            row("Folders", summary.beforeDirectoryCount.formatted(), summary.afterDirectoryCount.formatted())
            if summary.beforeWarningCount > 0 || summary.afterWarningCount > 0 {
                row("Warnings", summary.beforeWarningCount.formatted(), summary.afterWarningCount.formatted())
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity)
    }

    private func day(_ scan: ComparedSnapshotSummary) -> String {
        scan.comparisonDate.formatted(date: .abbreviated, time: .omitted)
    }

    private func time(_ scan: ComparedSnapshotSummary) -> String {
        scan.comparisonDate.formatted(date: .omitted, time: .shortened)
    }

    private func row(_ title: LocalizedStringKey, _ before: String, _ after: String) -> some View {
        GridRow {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .gridColumnAlignment(.leading)
            Text(before)
                .foregroundStyle(.secondary)
            Text(after)
        }
        .lineLimit(1)
        // Dates are longer in some languages.
        .minimumScaleFactor(0.75)
        .accessibilityElement(children: .combine)
    }
}

private struct InspectorHeader: View {
    let systemImage: String
    let title: String
    let path: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)

                Text(path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
            }
        }
    }
}

/// The net change, and what it is made of.
private struct ScanComparisonBalance: View {
    let delta: Int64
    let freed: Int64
    let added: Int64
    let sizes: String?
    /// What moved in or out is part of the sizes, but not of the change.
    let movedSize: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(ScanComparisonText.signedSize(delta))
                        .font(.title2.weight(.semibold).monospacedDigit())
                    Text("Net Change")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)

                Group {
                    if let sizes { Text(sizes) }
                    if let moved = ScanComparisonText.moved(movedSize) { Text(moved) }
                }
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            if freed > 0 || added > 0 {
                ScanComparisonBalanceBar(freed: freed, added: added)

                HStack {
                    if freed > 0 { legend(.freed, freed) }
                    Spacer(minLength: 8)
                    if added > 0 { legend(.added, added) }
                }
            }
        }
    }

    private func legend(_ side: ScanComparisonSide, _ amount: Int64) -> some View {
        HStack(spacing: 5) {
            ScanComparisonSwatch(side: side, size: 8)
            Text(ScanComparisonText.amount(amount, on: side))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private extension ScanComparisonItem {
    var sizes: String? {
        guard let beforeAllocatedSize, let afterAllocatedSize else { return nil }
        return ScanComparisonText.sizes(before: beforeAllocatedSize, after: afterAllocatedSize)
    }
}
