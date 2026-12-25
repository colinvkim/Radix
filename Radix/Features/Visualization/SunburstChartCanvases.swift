import SwiftUI

struct SunburstBaseCanvas: View, Equatable {
    let segments: [SunburstSegment]
    let colors: [Color]
    let renderVersion: Int

    static func == (lhs: SunburstBaseCanvas, rhs: SunburstBaseCanvas) -> Bool {
        lhs.renderVersion == rhs.renderVersion
    }

    var body: some View {
        Canvas { context, size in
            // AppKit looks a system color up again on every use, which costs more
            // than drawing the segment. Resolve the shared ones once per draw.
            let standardStroke = context.resolve(.color(SunburstChartStyler.standardStrokeColor))
            let aggregateStroke = context.resolve(.color(SunburstChartStyler.aggregateStrokeColor))
            var aggregateFill: GraphicsContext.Shading?

            for (index, segment) in segments.enumerated() {
                let path = SunburstRenderer.path(for: segment, in: size)
                let style = SunburstChartStyler.baseStyle(for: segment, cachedColor: colors[index])
                if segment.isAggregate {
                    let fill = aggregateFill ?? context.resolve(.color(style.fillColor))
                    aggregateFill = fill
                    context.fill(path, with: fill)
                    context.stroke(path, with: aggregateStroke, lineWidth: style.strokeWidth)
                } else {
                    context.fill(path, with: .color(style.fillColor))
                    context.stroke(path, with: standardStroke, lineWidth: style.strokeWidth)
                }
            }
        }
    }
}

struct SunburstSelectionOverlay: View, Equatable {
    let segments: [SunburstSelectionOverlaySegment]

    var body: some View {
        Canvas { context, size in
            for overlaySegment in segments {
                let segment = overlaySegment.segment
                let path = SunburstRenderer.path(for: segment, in: size)
                let style = SunburstChartStyler.selectionOverlayStyle(
                    for: segment,
                    role: overlaySegment.role
                )
                if style.fillOpacity > 0 {
                    context.fill(path, with: .color(style.fillColor))
                }
                context.stroke(path, with: .color(style.strokeColor), lineWidth: style.strokeWidth)
            }
        }
    }
}

struct SunburstDiscardPileOverlay: View, Equatable {
    let segments: [SunburstSegment]
    let renderVersion: Int
    let overlay: DiscardPileVisualizationOverlay

    static func == (lhs: SunburstDiscardPileOverlay, rhs: SunburstDiscardPileOverlay) -> Bool {
        lhs.renderVersion == rhs.renderVersion
            && lhs.overlay == rhs.overlay
    }

    var body: some View {
        if overlay != .empty {
            Canvas { context, size in
                for segment in segments {
                    let aggregateContainerNodeID = segment.isAggregate
                        ? segment.containerNodeID
                        : nil
                    guard let role = overlay.role(
                        for: segment.nodeID,
                        aggregateContainerNodeID: aggregateContainerNodeID
                    ) else { continue }
                    context.drawDiscardPileMark(
                        role,
                        in: SunburstRenderer.path(for: segment, in: size),
                        fillsDescendants: true
                    )
                }
            }
        }
    }
}

struct SunburstHoverOverlay: View, Equatable {
    let segment: SunburstSegment?

    var body: some View {
        Canvas { context, size in
            guard let segment else { return }

            let path = SunburstRenderer.path(for: segment, in: size)
            let style = SunburstChartStyler.hoverOverlayStyle(for: segment)
            if style.fillOpacity > 0 {
                context.fill(path, with: .color(style.fillColor))
            }
            context.stroke(path, with: .color(style.strokeColor), lineWidth: style.strokeWidth)
        }
    }
}
