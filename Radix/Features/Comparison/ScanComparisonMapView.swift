import SwiftUI

/// The changes in the open folder as a treemap: what was freed on the left, what was added on
/// the right, each as large as its amount.
struct ScanComparisonMapView: View {
    @ObservedObject var browser: ScanComparisonBrowserModel
    @FocusState.Binding var focusedWorkspaceTarget: WorkspaceFocusTarget?
    let depthLimit: Int

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var model = ScanComparisonMapModel()
    @State private var isHoveringHeader = false
    @State private var retryGeneration = 0

    private struct LayoutTaskID: Hashable {
        let layoutID: String
        let size: CGSize
    }

    private var request: ScanComparisonMapRequest {
        ScanComparisonMapRequest(
            comparison: browser.comparison, folderPath: browser.folderPath,
            changeKinds: browser.changeKinds, depthLimit: depthLimit, totals: browser.totals
        )
    }

    var body: some View {
        let request = self.request
        let layoutID = "\(request.id)|\(retryGeneration)"
        let presentation = ChartLayoutPresentationState(readiness: model.layoutReadiness, layoutID: layoutID)
        let folderReadout = self.folderReadout
        let hoveredReadout = presentation.canUseRenderedLayout ? self.hoveredReadout : nil

        GeometryReader { geometry in
            let tile = TreemapFolderTileLayout(size: geometry.size)
            let map = ScanComparisonMapGeometry(
                content: tile.content, freed: request.amount(on: .freed), added: request.amount(on: .added)
            )
            ZStack {
                TreemapFolderTile(
                    folder: folderReadout, item: hoveredReadout, layout: tile, showsUpArrow: isHoveringHeader
                )
                .equatable()

                if map.sides.isEmpty {
                    emptyMessage
                        .frame(width: tile.content.width, height: tile.content.height)
                        .position(x: tile.content.midX, y: tile.content.midY)
                } else {
                    ForEach(map.sides, id: \.side) { side in
                        heading(side)
                    }

                    tiles(in: tile.content, presentation: presentation)
                        .id(model.layoutReadiness.renderedLayoutID)
                        .transition(.opacity)

                    ChartLoadingOverlay(
                        presentation: presentation, showsEmptyProgress: false, requestID: layoutID
                    )
                }
            }
            .allowsHitTesting(false)
            .contentShape(Rectangle())
            .overlay {
                interaction(tile: tile, isEnabled: presentation.canUseRenderedLayout)
            }
            .overlay(alignment: .bottom) {
                if presentation.showsFailure, let failure = model.layoutReadiness.failure {
                    ChartLayoutFailureBanner(failure: failure) { retryGeneration += 1 }
                        .padding(18)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.layoutReadiness.renderedLayoutID)
            .task(id: LayoutTaskID(layoutID: layoutID, size: tile.content.size)) {
                await model.load(request, size: tile.content.size, layoutID: layoutID)
            }
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Map of changes"))
        .accessibilityValue(accessibilityValue(folderReadout))
        .accessibilityHint(Text("Use the arrow keys to select a change. Press Command-Down Arrow to open a folder, and Command-Up Arrow to go up. The list below has the same changes."))
        .onChange(of: browser.folderPath) { _, _ in clearHover() }
    }

    // MARK: Words

    private var folderReadout: DiskMapReadout {
        .comparedFolder(
            browser.item(at: browser.folderPath),
            movedSize: browser.comparison.movedSizes[browser.folderPath] ?? 0,
            in: browser.comparison
        )
    }

    private var hoveredReadout: DiskMapReadout? {
        guard let segment = model.hoveredSegment else { return nil }
        if let nodeID = segment.nodeID, let item = browser.item(at: ScanComparisonSide.path(ofNodeID: nodeID)) {
            return .changedItem(item, inFolder: browser.folderPath, of: browser.comparison)
        }
        guard let side = ScanComparisonSide(nodeID: segment.containerNodeID) else { return nil }
        var readout = DiskMapReadout.smallerItems(
            label: segment.label, size: segment.totalSize, count: segment.groupedItemCount ?? 0
        )
        readout.detail = readout.detail.map { "\($0) · \(ScanComparisonText.amount(segment.totalSize, on: side))" }
        readout.location = DiskMapReadout.location(
            of: ScanComparisonSide.path(ofNodeID: segment.containerNodeID),
            inFolder: browser.folderPath, of: browser.comparison
        )
        return readout
    }

    private func accessibilityValue(_ folderReadout: DiskMapReadout) -> String {
        guard let item = browser.selectedItem else {
            return [
                folderReadout.accessibilityDescription,
                ScanComparisonText.freed(request.amount(on: .freed)),
                ScanComparisonText.added(request.amount(on: .added)),
            ].joined(separator: ", ")
        }
        return DiskMapReadout.changedItem(item, inFolder: browser.folderPath, of: browser.comparison)
            .accessibilityDescription
    }

    private func heading(_ side: ScanComparisonMapGeometry.Side) -> some View {
        HStack(spacing: 6) {
            ScanComparisonSwatch(side: side.side)
            Text(ScanComparisonText.amount(side.amount, on: side.side))
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7)
        .frame(width: side.heading.width, height: side.heading.height, alignment: .leading)
        .position(x: side.heading.midX, y: side.heading.midY)
        .transaction { $0.animation = nil }
    }

    private var emptyMessage: some View {
        let reason = browser.totals.emptyMapReason(for: browser.changeKinds)
        let isHidden = reason == .hiddenByFilter
        return ContentUnavailableView {
            Label {
                isHidden ? Text("No Matching Changes") : Text("Nothing Was Freed or Added")
            } icon: {
                Image(systemName: isHidden ? "line.3.horizontal.decrease.circle" : "equal.circle")
            }
        } description: {
            switch reason {
            case .hiddenByFilter: Text("The changes here are hidden by the filter.")
            case .onlyMoved: Text("Items were only moved. See the list below.")
            case .noSpaceChanged: Text("The changes here don’t affect how much space is used. See the list below.")
            }
        }
    }

    // MARK: Tiles

    private func tiles(in frame: CGRect, presentation: ChartLayoutPresentationState) -> some View {
        let bounds = CGRect(origin: .zero, size: frame.size)
        return ZStack {
            TreemapBaseCanvas(
                layout: model.layout, renderVersion: model.layoutVersion,
                colorScheme: colorScheme, contentFrame: bounds
            )
            .equatable()

            TreemapHoverOverlay(
                segment: presentation.canUseRenderedLayout ? model.hoveredSegment : nil,
                colorScheme: colorScheme, contentFrame: bounds
            )
            .equatable()

            TreemapLabelCanvas(
                layout: model.layout, renderVersion: model.layoutVersion,
                colorScheme: colorScheme, contentFrame: bounds
            )
            .equatable()

            // A folder with both kinds of changes has a tile on both sides.
            ForEach(model.segments(at: browser.selectedPath)) { segment in
                TreemapSelectionOverlay(segment: segment, contentFrame: bounds).equatable()
            }
        }
        .frame(width: frame.width, height: frame.height)
        .position(x: frame.midX, y: frame.midY)
        .compositingGroup()
    }

    // MARK: Pointer and keyboard

    private func interaction(tile: TreemapFolderTileLayout, isEnabled: Bool) -> some View {
        ChartInteractionOverlay(
            attachViewport: { _ in },
            onHover: { location in
                guard let location else { return clearHover() }
                isHoveringHeader = browser.canGoToParent && tile.header.contains(location)
                model.hover(over: isEnabled ? segment(at: location, in: tile.content) : nil)
            },
            onClick: { location, clickCount in
                if tile.header.contains(location) {
                    if clickCount == 1, browser.canGoToParent { browser.goToParent() }
                    return
                }
                guard isEnabled else { return }
                click(segment(at: location, in: tile.content), clickCount: clickCount)
            },
            onQuickLook: { false },
            onMove: { direction in
                guard isEnabled, let path = model.nextPath(
                    from: browser.selectedPath, moving: direction, in: tile.content.size
                ) else { return false }
                clearHover()
                browser.select(path)
                return true
            },
            onPan: { _, _ in },
            onMagnify: { _, _ in },
            canStartPan: { _ in false },
            fileDragItem: { _ in nil },
            onDiscardPileDragActiveChange: { _ in },
            help: { location in
                guard browser.canGoToParent, tile.header.contains(location) else { return nil }
                let parent = browser.folders.dropLast().last?.name ?? browser.comparison.after.displayName
                return String(localized: "Go up to \(parent)", comment: "Tooltip for the sunburst chart center navigation affordance.")
            },
            isPanEnabled: false
        )
        .focused($focusedWorkspaceTarget, equals: .chart)
        .accessibilityHidden(true)
    }

    private func segment(at location: CGPoint, in frame: CGRect) -> TreemapSegment? {
        guard frame.contains(location) else { return nil }
        return model.layout.segment(
            at: CGPoint(x: location.x - frame.minX, y: location.y - frame.minY), in: frame.size
        )
    }

    private func click(_ segment: TreemapSegment?, clickCount: Int) {
        guard let nodeID = segment?.nodeID else {
            browser.select(nil)
            return
        }
        let path = ScanComparisonSide.path(ofNodeID: nodeID)
        if clickCount == 2, browser.canOpen(path) {
            browser.open(path)
        } else {
            browser.select(path)
        }
    }

    private func clearHover() {
        isHoveringHeader = false
        model.hover(over: nil)
    }
}
