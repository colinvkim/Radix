import SwiftUI

extension GraphicsContext {
    /// Draws the Discard Pile mark for one chart item. Treemap tiles sit inside
    /// their parent's tile, so a dimmed root already covers its descendants.
    /// Sunburst rings don't nest that way and pass `fillsDescendants`.
    func drawDiscardPileMark(
        _ role: DiscardPileVisualizationOverlayRole,
        in path: Path,
        fillsDescendants: Bool
    ) {
        let dimming = Shading.color(Color(nsColor: .windowBackgroundColor).opacity(0.66))
        switch role {
        case .queuedRoot:
            fill(path, with: dimming)
            stroke(
                path,
                with: .color(Color.accentColor.opacity(0.9)),
                style: StrokeStyle(lineWidth: 2, dash: [5, 3])
            )
        case .queuedDescendant, .movingToTrashDescendant:
            if fillsDescendants {
                fill(path, with: dimming)
            }
        case .containsQueuedItem:
            stroke(
                path,
                with: .color(Color.accentColor.opacity(0.72)),
                style: StrokeStyle(lineWidth: 1.75, dash: [4, 3])
            )
        case .movingToTrashRoot:
            fill(path, with: dimming)
            stroke(path, with: .color(Color.secondary.opacity(0.8)), lineWidth: 1.5)
        case .containsMovingToTrashItem:
            stroke(
                path,
                with: .color(Color.secondary.opacity(0.72)),
                style: StrokeStyle(lineWidth: 1.75, dash: [4, 3])
            )
        }
    }
}
