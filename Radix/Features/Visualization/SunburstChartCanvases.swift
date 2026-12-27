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
            // than drawing the segment. Resolve the shared one once per draw.
            var aggregateFill: GraphicsContext.Shading?
            var gaps = Path()
            for (index, segment) in segments.enumerated() {
                let path = SunburstRenderer.path(for: segment, in: size)
                let style = SunburstChartStyler.baseStyle(for: segment, cachedColor: colors[index])
                if segment.isAggregate {
                    let fill = aggregateFill ?? context.resolve(.color(style.fillColor))
                    aggregateFill = fill
                    context.fill(path, with: fill)
                } else {
                    context.fill(path, with: .color(style.fillColor))
                }
                gaps.addPath(path)
            }
            context.blendMode = .destinationOut
            context.stroke(gaps, with: .color(.black), lineWidth: SunburstChartStyler.gapWidth)
        }
    }
}

struct SunburstSelectionOverlay: View, Equatable {
    let segments: [SunburstSelectionOverlaySegment]

    var body: some View {
        Canvas { context, size in
            for overlaySegment in segments {
                let path = SunburstRenderer.path(for: overlaySegment.segment, in: size)
                let style = SunburstChartStyler.selectionStyle(for: overlaySegment.role)
                context.stroke(
                    path,
                    with: .color(style.strokeColor),
                    style: StrokeStyle(lineWidth: style.strokeWidth, lineJoin: .round)
                )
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
    let colorScheme: ColorScheme

    var body: some View {
        Canvas { context, size in
            guard let segment else { return }

            let path = SunburstRenderer.path(for: segment, in: size)
            let style = SunburstChartStyler.hoverStyle(colorScheme: colorScheme)
            context.fill(path, with: .color(style.fillColor))
            context.stroke(path, with: .color(style.strokeColor), lineWidth: style.strokeWidth)
        }
    }
}
