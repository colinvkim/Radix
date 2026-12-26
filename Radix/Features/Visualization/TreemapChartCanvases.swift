import SwiftUI

struct TreemapBaseCanvas: View, Equatable {
    let layout: TreemapChartLayout
    let renderVersion: Int
    let colorScheme: ColorScheme
    let contentFrame: CGRect

    static func == (lhs: TreemapBaseCanvas, rhs: TreemapBaseCanvas) -> Bool {
        lhs.renderVersion == rhs.renderVersion
            && lhs.colorScheme == rhs.colorScheme
            && lhs.contentFrame == rhs.contentFrame
    }

    var body: some View {
        Canvas { context, size in
            let viewportBounds = CGRect(origin: .zero, size: size)
            context.clip(to: Path(viewportBounds))

            for (index, segment) in layout.segments.enumerated() {
                let displayRect = TreemapRenderer.displayRect(
                    for: segment,
                    in: contentFrame
                )
                guard displayRect.intersects(viewportBounds) else { continue }

                let path = tilePath(in: displayRect)
                let paint = layout.paint[index]
                let style = TreemapChartStyler.baseStyle(
                    for: segment,
                    colorScheme: colorScheme,
                    cachedFill: colorScheme == .dark ? paint.darkFill : paint.lightFill
                )
                context.fill(path, with: .color(style.fillColor))
                context.stroke(path, with: .color(style.strokeColor), lineWidth: style.strokeWidth)
            }
        }
    }
}

struct TreemapLabelCanvas: View, Equatable {
    let layout: TreemapChartLayout
    let renderVersion: Int
    let colorScheme: ColorScheme
    let contentFrame: CGRect

    @State private var lineCache = TreemapLabelLineCache()

    static func == (lhs: TreemapLabelCanvas, rhs: TreemapLabelCanvas) -> Bool {
        lhs.renderVersion == rhs.renderVersion
            && lhs.colorScheme == rhs.colorScheme
            && lhs.contentFrame == rhs.contentFrame
    }

    var body: some View {
        Canvas { context, size in
            let viewportBounds = CGRect(origin: .zero, size: size)
            context.clip(to: Path(viewportBounds))

            let labelStyle = TreemapChartStyler.labelStyle(colorScheme: colorScheme)
            let primaryColor = labelStyle.primaryColor.resolve(in: context.environment).cgColor
            let secondaryColor = labelStyle.secondaryColor.resolve(in: context.environment).cgColor
            lineCache.beginDraw()
            context.withCGContext { cgContext in
                // Canvas coordinates run downward; glyphs are drawn upward.
                cgContext.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                for (index, segment) in layout.segments.enumerated() {
                    drawLabel(
                        for: segment,
                        paint: layout.paint[index],
                        viewportBounds: viewportBounds,
                        primaryColor: primaryColor,
                        secondaryColor: secondaryColor,
                        in: cgContext
                    )
                }
            }
        }
    }

    private func drawLabel(
        for segment: TreemapSegment,
        paint: TreemapSegmentPaint,
        viewportBounds: CGRect,
        primaryColor: CGColor,
        secondaryColor: CGColor,
        in cgContext: CGContext
    ) {
        let rect = TreemapRenderer.displayRect(for: segment, in: contentFrame)
        guard rect.intersects(viewportBounds),
              rect.width >= 42,
              rect.height >= 20 else {
            return
        }

        let horizontalPadding: CGFloat = 6
        let availableWidth = rect.width - (horizontalPadding * 2)
        guard availableWidth > 18 else { return }

        let clipRect = CGRect(
            x: rect.minX + horizontalPadding,
            y: rect.minY + 3,
            width: availableWidth,
            height: segment.showsContainerHeader ? 15 : max(rect.height - 6, 0)
        )
        cgContext.saveGState()
        defer { cgContext.restoreGState() }
        cgContext.clip(to: clipRect)

        let name = truncated(segment.label, characterCount: paint.labelCharacterCount, for: availableWidth, averageCharacterWidth: 6.1)
        draw(
            lineCache.line(for: name, style: segment.showsContainerHeader ? .containerName : .name),
            at: clipRect.origin,
            color: primaryColor,
            in: cgContext
        )

        guard !segment.showsContainerHeader,
              rect.width >= 70,
              rect.height >= 42 else {
            return
        }

        draw(
            lineCache.line(for: paint.sizeLabel, style: .size),
            at: CGPoint(x: clipRect.minX, y: clipRect.minY + 17),
            color: secondaryColor,
            in: cgContext
        )
    }

    private func draw(
        _ line: TreemapLabelLineCache.Line,
        at topLeading: CGPoint,
        color: CGColor,
        in cgContext: CGContext
    ) {
        cgContext.setFillColor(color)
        cgContext.textPosition = CGPoint(x: topLeading.x, y: topLeading.y + line.baseline)
        CTLineDraw(line.ctLine, cgContext)
    }

    private func truncated(
        _ text: String,
        characterCount: Int,
        for width: CGFloat,
        averageCharacterWidth: CGFloat
    ) -> String {
        let maximumCount = max(Int(width / averageCharacterWidth), 1)
        guard characterCount > maximumCount, maximumCount > 1 else { return text }
        return String(text.prefix(maximumCount - 1)) + "…"
    }
}

struct TreemapSelectionOverlay: View, Equatable {
    let segment: TreemapSegment?
    let contentFrame: CGRect

    var body: some View {
        Canvas { context, size in
            guard let segment else { return }
            let viewportBounds = CGRect(origin: .zero, size: size)
            let displayRect = TreemapRenderer.displayRect(
                for: segment,
                in: contentFrame
            )
            guard displayRect.intersects(viewportBounds) else { return }
            context.clip(to: Path(viewportBounds))

            let style = TreemapChartStyler.selectionOverlayStyle()
            guard let accentPath = strokedTilePath(
                for: segment,
                in: contentFrame,
                lineWidth: style.strokeWidth
            ) else {
                context.fill(
                    tilePath(in: displayRect),
                    with: .color(style.strokeColor.opacity(0.72))
                )
                return
            }
            context.stroke(
                accentPath,
                with: .color(style.strokeColor),
                lineWidth: style.strokeWidth
            )
        }
    }
}

struct TreemapDiscardPileOverlay: View, Equatable {
    let segments: [TreemapSegment]
    let renderVersion: Int
    let overlay: DiscardPileVisualizationOverlay
    let contentFrame: CGRect

    static func == (lhs: TreemapDiscardPileOverlay, rhs: TreemapDiscardPileOverlay) -> Bool {
        lhs.renderVersion == rhs.renderVersion
            && lhs.overlay == rhs.overlay
            && lhs.contentFrame == rhs.contentFrame
    }

    var body: some View {
        if overlay != .empty {
            Canvas { context, size in
                let viewportBounds = CGRect(origin: .zero, size: size)
                context.clip(to: Path(viewportBounds))

                for segment in segments {
                    let aggregateContainerNodeID = segment.isAggregate
                        ? segment.containerNodeID
                        : nil
                    guard let role = overlay.role(
                        for: segment.nodeID,
                        aggregateContainerNodeID: aggregateContainerNodeID
                    ) else { continue }
                    let displayRect = TreemapRenderer.displayRect(for: segment, in: contentFrame)
                    guard displayRect.intersects(viewportBounds) else { continue }
                    context.drawDiscardPileMark(role, in: tilePath(in: displayRect), fillsDescendants: false)
                }
            }
        }
    }
}

struct TreemapHoverOverlay: View, Equatable {
    let segment: TreemapSegment?
    let colorScheme: ColorScheme
    let contentFrame: CGRect

    var body: some View {
        Canvas { context, size in
            guard let segment else { return }
            let viewportBounds = CGRect(origin: .zero, size: size)
            let displayRect = TreemapRenderer.displayRect(
                for: segment,
                in: contentFrame
            )
            guard displayRect.intersects(viewportBounds) else { return }
            context.clip(to: Path(viewportBounds))

            let path = tilePath(in: displayRect)
            let style = TreemapChartStyler.hoverOverlayStyle(colorScheme: colorScheme)
            if style.fillOpacity > 0 {
                context.fill(path, with: .color(style.fillColor.opacity(style.fillOpacity)))
            }
            if let strokePath = strokedTilePath(
                for: segment,
                in: contentFrame,
                lineWidth: style.strokeWidth
            ) {
                context.stroke(
                    strokePath,
                    with: .color(style.strokeColor),
                    lineWidth: style.strokeWidth
                )
            }
        }
    }
}

private func tilePath(
    in displayRect: CGRect,
    insetBy additionalInset: CGFloat = 0
) -> Path {
    let baseRadius = min(CGFloat(5), min(displayRect.width, displayRect.height) * 0.1)
    let maximumInset = max(min(displayRect.width, displayRect.height) / 2, 0)
    let inset = min(max(additionalInset, 0), maximumInset)
    let rect = displayRect.insetBy(dx: inset, dy: inset)
    let radius = max(baseRadius - inset, 0)
    return Path(roundedRect: rect, cornerRadius: max(radius, 0))
}

private func strokedTilePath(
    for segment: TreemapSegment,
    in contentFrame: CGRect,
    lineWidth: CGFloat
) -> Path? {
    guard let strokeRect = TreemapRenderer.strokeRect(
        for: segment,
        in: contentFrame,
        lineWidth: lineWidth
    ) else {
        return nil
    }

    let baseRadius = min(CGFloat(5), min(strokeRect.width, strokeRect.height) * 0.1)
    let radius = max(baseRadius - (lineWidth / 2), 0)
    return Path(roundedRect: strokeRect, cornerRadius: radius)
}
