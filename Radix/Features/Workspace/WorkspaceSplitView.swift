import AppKit
import SwiftUI

/// Pure SwiftUI replacement for `VSplitView` whose bottom pane can close down to
/// its header. Dragging the divider opens and closes it too.
///
/// `VSplitView` (NSSplitView-backed) combined with `.inspector` makes AppKit
/// re-enter the Update Constraints in Window pass until NSWindow throws
/// `NSGenericException` ("more Update Constraints in Window passes than there
/// are views in the window"), crashing the app once scan content is visible.
struct WorkspaceSplitView<Top: View, Bottom: View>: View {
    private static var dividerHitHeight: CGFloat { 9 }
    private static var dividerLineHeight: CGFloat { 1 }
    private static var keyboardResizeStep: CGFloat { 24 }

    let topMinHeight: CGFloat
    let bottomMinHeight: CGFloat
    let collapsedBottomHeight: CGFloat
    @Binding var isBottomExpanded: Bool
    private let top: Top
    private let bottom: Bottom

    @SceneStorage("workspaceSplitTopFraction") private var topFraction = 0.56
    @State private var dragStartFraction: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isResizeHandleFocused: Bool

    init(
        topMinHeight: CGFloat,
        bottomMinHeight: CGFloat,
        collapsedBottomHeight: CGFloat,
        isBottomExpanded: Binding<Bool>,
        @ViewBuilder top: () -> Top,
        @ViewBuilder bottom: () -> Bottom
    ) {
        self.topMinHeight = topMinHeight
        self.bottomMinHeight = bottomMinHeight
        self.collapsedBottomHeight = collapsedBottomHeight
        _isBottomExpanded = isBottomExpanded
        self.top = top()
        self.bottom = bottom()
    }

    var body: some View {
        GeometryReader { proxy in
            let contentHeight = max(proxy.size.height - Self.dividerLineHeight, 0)
            let topHeight = topHeight(forContentHeight: contentHeight)

            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    top
                        .frame(maxWidth: .infinity)
                        .frame(height: topHeight)
                        .clipped()

                    Divider()
                        .frame(height: Self.dividerLineHeight)

                    bottom
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        // Moves the pane as one piece while it opens and closes.
                        .geometryGroup()
                }

                resizeHandle(contentHeight: contentHeight)
                    .offset(y: topHeight + (Self.dividerLineHeight / 2) - (Self.dividerHitHeight / 2))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }

    private func resizeHandle(contentHeight: CGFloat) -> some View {
        PaneResizeHandle(
            onDragChanged: { translationHeight in
                guard contentHeight > 0 else { return }

                let baseFraction = dragStartFraction
                    ?? topHeight(forContentHeight: contentHeight) / contentHeight
                dragStartFraction = baseFraction
                let fraction = baseFraction + (translationHeight / contentHeight)
                let bottomHeight = (1 - fraction) * contentHeight
                let opensBottom = bottomHeight > (collapsedBottomHeight + bottomMinHeight) / 2
                if opensBottom {
                    topFraction = clampedFraction(fraction, contentHeight: contentHeight)
                }
                setBottomExpanded(opensBottom)
            },
            onDragEnded: {
                dragStartFraction = nil
            }
        )
        .frame(maxWidth: .infinity)
        .frame(height: Self.dividerHitHeight)
        .contentShape(Rectangle())
        .focusable()
        .focused($isResizeHandleFocused)
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            let offset = press.key == .upArrow
                ? -Self.keyboardResizeStep
                : Self.keyboardResizeStep
            adjustTopHeight(by: offset, contentHeight: contentHeight)
            return .handled
        }
        .overlay {
            if isResizeHandleFocused {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(height: 2)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel("Resize panes")
        .accessibilityValue(
            Text(
                contentHeight > 0 ? topHeight(forContentHeight: contentHeight) / contentHeight : 0,
                format: .percent.precision(.fractionLength(0))
            )
        )
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                adjustTopHeight(by: Self.keyboardResizeStep, contentHeight: contentHeight)
            case .decrement:
                adjustTopHeight(by: -Self.keyboardResizeStep, contentHeight: contentHeight)
            @unknown default:
                break
            }
        }
    }

    private func setBottomExpanded(_ isExpanded: Bool) {
        guard isExpanded != isBottomExpanded else { return }
        withAnimation(WorkspaceContentsVisibility.animation(reduceMotion: reduceMotion)) {
            isBottomExpanded = isExpanded
        }
    }

    private func adjustTopHeight(by offset: CGFloat, contentHeight: CGFloat) {
        guard contentHeight > 0 else { return }
        dragStartFraction = nil
        guard isBottomExpanded else {
            if offset < 0 { setBottomExpanded(true) }
            return
        }
        topFraction = clampedFraction(
            topFraction + (offset / contentHeight),
            contentHeight: contentHeight
        )
    }

    private func topHeight(forContentHeight contentHeight: CGFloat) -> CGFloat {
        guard isBottomExpanded else {
            return max(contentHeight - collapsedBottomHeight, 0)
        }
        return clampedFraction(topFraction, contentHeight: contentHeight) * contentHeight
    }

    private func clampedFraction(_ fraction: CGFloat, contentHeight: CGFloat) -> CGFloat {
        guard contentHeight > 0 else { return fraction }

        let minimums = constrainedMinimumHeights(for: contentHeight)
        let lowerBound = minimums.top / contentHeight
        let upperBound = max((contentHeight - minimums.bottom) / contentHeight, lowerBound)
        return min(max(fraction, lowerBound), upperBound)
    }

    private func constrainedMinimumHeights(for totalHeight: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
        let minimumHeight = topMinHeight + bottomMinHeight
        guard minimumHeight > 0, totalHeight < minimumHeight else {
            return (topMinHeight, bottomMinHeight)
        }

        let scale = max(totalHeight, 0) / minimumHeight
        return (topMinHeight * scale, bottomMinHeight * scale)
    }
}

private struct PaneResizeHandle: NSViewRepresentable {
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: HandleView, context: Context) {
        nsView.onDragChanged = onDragChanged
        nsView.onDragEnded = onDragEnded
        nsView.invalidateCursorRects()
    }

    final class HandleView: NSView {
        var onDragChanged: (CGFloat) -> Void = { _ in }
        var onDragEnded: () -> Void = {}

        private var dragStartY: CGFloat?
        private var trackingArea: NSTrackingArea?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refreshTracking()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            refreshTracking()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()

            if let trackingArea {
                removeTrackingArea(trackingArea)
            }

            guard !bounds.isEmpty else {
                trackingArea = nil
                return
            }

            let options: NSTrackingArea.Options = [
                .activeAlways,
                .cursorUpdate,
                .enabledDuringMouseDrag,
                .inVisibleRect,
                .mouseEnteredAndExited,
                .mouseMoved
            ]
            let trackingArea = NSTrackingArea(
                rect: bounds,
                options: options,
                owner: self
            )
            addTrackingArea(trackingArea)
            self.trackingArea = trackingArea
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .resizeUpDown)
        }

        override func cursorUpdate(with event: NSEvent) {
            showResizeCursor()
        }

        override func mouseEntered(with event: NSEvent) {
            showResizeCursor()
        }

        override func mouseMoved(with event: NSEvent) {
            showResizeCursor()
        }

        override func mouseExited(with event: NSEvent) {
            if dragStartY == nil {
                NSCursor.arrow.set()
            }
        }

        override func mouseDown(with event: NSEvent) {
            dragStartY = event.locationInWindow.y
            showResizeCursor()
        }

        override func mouseDragged(with event: NSEvent) {
            let dragStartY = dragStartY ?? event.locationInWindow.y
            self.dragStartY = dragStartY

            onDragChanged(dragStartY - event.locationInWindow.y)
            showResizeCursor()
        }

        override func mouseUp(with event: NSEvent) {
            dragStartY = nil
            onDragEnded()
            showResizeCursor()
        }

        func refreshTracking() {
            invalidateCursorRects()
            updateTrackingAreas()
        }

        func invalidateCursorRects() {
            window?.invalidateCursorRects(for: self)
        }

        private func showResizeCursor() {
            NSCursor.resizeUpDown.set()
        }
    }
}
