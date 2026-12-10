import AppKit
import SwiftUI

struct ChartInteractionOverlay: NSViewRepresentable {
    let attachViewport: (NSView) -> Void
    let onHover: (CGPoint?) -> Void
    let onClick: (CGPoint, Int) -> Void
    let onQuickLook: () -> Bool
    let onMove: (ChartSpatialSelectionDirection) -> Bool
    let onPan: (CGSize, CGPoint) -> Void
    let onMagnify: (CGPoint, CGFloat) -> Void
    let canStartPan: (CGPoint) -> Bool
    let fileDragItem: (CGPoint) -> ChartFileDragItem?
    let onDiscardPileDragActiveChange: (Bool) -> Void
    var help: (CGPoint) -> String? = { _ in nil }
    let isPanEnabled: Bool

    func makeNSView(context: Context) -> ChartViewportInteractionView {
        let view = ChartViewportInteractionView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: ChartViewportInteractionView, context: Context) {
        update(nsView)
    }

    private func update(_ view: ChartViewportInteractionView) {
        attachViewport(view)
        view.onHover = onHover
        view.onClick = onClick
        view.onMove = onMove
        view.onQuickLook = onQuickLook
        view.onPan = onPan
        view.onMagnify = onMagnify
        view.canStartPan = canStartPan
        view.fileDragItem = fileDragItem
        view.onDragActiveChange = onDiscardPileDragActiveChange
        view.help = help
        view.isPanEnabled = isPanEnabled
    }
}
