import CoreGraphics

nonisolated struct ChartViewportTransform: Equatable {
    static let identity = ChartViewportTransform()
    static let minimumScale: CGFloat = 1
    static let maximumScale: CGFloat = 4
    static let zoomInFactor: CGFloat = 1.25
    static let zoomOutFactor: CGFloat = 0.8

    var scale: CGFloat
    var offset: CGSize

    init(scale: CGFloat = Self.minimumScale, offset: CGSize = .zero) {
        let clampedScale = Self.clampedScale(scale)
        self.scale = clampedScale
        self.offset = clampedScale <= Self.minimumScale ? .zero : offset
    }

    var isZoomed: Bool {
        scale > Self.minimumScale
    }

    func frame(for baseFrame: CGRect) -> CGRect {
        let size = CGSize(
            width: baseFrame.width * scale,
            height: baseFrame.height * scale
        )

        return CGRect(
            x: baseFrame.midX - (size.width / 2) + offset.width,
            y: baseFrame.midY - (size.height / 2) + offset.height,
            width: size.width,
            height: size.height
        )
    }

    func localChartPoint(
        for point: CGPoint,
        in baseFrame: CGRect
    ) -> (point: CGPoint, size: CGSize)? {
        let frame = frame(for: baseFrame)
        guard frame.contains(point) else { return nil }

        return (
            CGPoint(
                x: point.x - frame.minX,
                y: point.y - frame.minY
            ),
            frame.size
        )
    }

    func zoomed(
        by factor: CGFloat,
        anchor: CGPoint?,
        in baseFrame: CGRect
    ) -> ChartViewportTransform {
        let nextScale = Self.clampedScale(scale * factor)
        guard nextScale > Self.minimumScale else {
            return .identity
        }

        let anchor = anchor ?? CGPoint(x: baseFrame.midX, y: baseFrame.midY)
        let currentCenter = CGPoint(
            x: baseFrame.midX + offset.width,
            y: baseFrame.midY + offset.height
        )
        let scaleRatio = nextScale / scale
        let nextCenter = CGPoint(
            x: anchor.x - ((anchor.x - currentCenter.x) * scaleRatio),
            y: anchor.y - ((anchor.y - currentCenter.y) * scaleRatio)
        )
        let nextOffset = CGSize(
            width: nextCenter.x - baseFrame.midX,
            height: nextCenter.y - baseFrame.midY
        )

        return ChartViewportTransform(scale: nextScale, offset: nextOffset)
            .constrained(to: baseFrame)
    }

    func panned(by delta: CGSize, in baseFrame: CGRect) -> ChartViewportTransform {
        guard isZoomed else { return .identity }

        let nextOffset = CGSize(
            width: offset.width + delta.width,
            height: offset.height + delta.height
        )

        return ChartViewportTransform(scale: scale, offset: nextOffset)
            .constrained(to: baseFrame)
    }

    func revealing(
        point: CGPoint,
        within baseFrame: CGRect,
        padding: CGFloat = 0
    ) -> ChartViewportTransform {
        guard isZoomed else { return .identity }

        let maximumPadding = max(min(baseFrame.width, baseFrame.height) / 2, 0)
        let safeFrame = baseFrame.insetBy(
            dx: min(max(padding, 0), maximumPadding),
            dy: min(max(padding, 0), maximumPadding)
        )
        let horizontalOffset: CGFloat
        if point.x < safeFrame.minX {
            horizontalOffset = safeFrame.minX - point.x
        } else if point.x > safeFrame.maxX {
            horizontalOffset = safeFrame.maxX - point.x
        } else {
            horizontalOffset = 0
        }

        let verticalOffset: CGFloat
        if point.y < safeFrame.minY {
            verticalOffset = safeFrame.minY - point.y
        } else if point.y > safeFrame.maxY {
            verticalOffset = safeFrame.maxY - point.y
        } else {
            verticalOffset = 0
        }

        return panned(
            by: CGSize(width: horizontalOffset, height: verticalOffset),
            in: baseFrame
        )
    }

    func constrained(to baseFrame: CGRect) -> ChartViewportTransform {
        let nextScale = Self.clampedScale(scale)
        guard nextScale > Self.minimumScale else {
            return .identity
        }

        let maximumXOffset = max(0, baseFrame.width * (nextScale - 1) / 2)
        let maximumYOffset = max(0, baseFrame.height * (nextScale - 1) / 2)
        let nextOffset = CGSize(
            width: offset.width.clamped(to: -maximumXOffset...maximumXOffset),
            height: offset.height.clamped(to: -maximumYOffset...maximumYOffset)
        )

        return ChartViewportTransform(scale: nextScale, offset: nextOffset)
    }

    private static func clampedScale(_ scale: CGFloat) -> CGFloat {
        scale.clamped(to: minimumScale...maximumScale)
    }
}

private extension Comparable {
    nonisolated func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
