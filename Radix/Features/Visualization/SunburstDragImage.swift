import AppKit
import SwiftUI

enum SunburstDragImage {
    static let size = NSSize(width: 42, height: 42)

    static func image(for segment: SunburstSegment) -> NSImage {
        NSImage(size: size, flipped: false) { bounds in
            let segmentPath = segmentGhostPath(
                for: segment,
                in: bounds.insetBy(dx: 4, dy: 4)
            )

            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = 5
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            dragColor(for: segment).withAlphaComponent(0.9).setFill()
            segmentPath.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSColor.white.withAlphaComponent(0.62).setStroke()
            segmentPath.lineWidth = 1.5
            segmentPath.stroke()

            return true
        }
    }

    private static func segmentGhostPath(for segment: SunburstSegment, in rect: NSRect) -> NSBezierPath {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outerRadius = min(rect.width, rect.height) / 2
        let innerRadius = max(outerRadius - 10, outerRadius * 0.42)
        let span = positiveAngleSpan(from: segment.startAngle.radians, to: segment.endAngle.radians)
        let displaySpan = min(max(span, .pi / 3), .pi * 1.35)
        let midpoint = segment.startAngle.radians + (span / 2) - (.pi / 2)
        let startAngle = midpoint - (displaySpan / 2)
        let endAngle = midpoint + (displaySpan / 2)

        let path = NSBezierPath()
        path.move(to: point(on: center, radius: outerRadius, angle: startAngle))
        path.appendArc(
            withCenter: center,
            radius: outerRadius,
            startAngle: degrees(-startAngle),
            endAngle: degrees(-endAngle),
            clockwise: true
        )
        path.line(to: point(on: center, radius: innerRadius, angle: endAngle))
        path.appendArc(
            withCenter: center,
            radius: innerRadius,
            startAngle: degrees(-endAngle),
            endAngle: degrees(-startAngle),
            clockwise: false
        )
        path.close()
        return path
    }

    private static func dragColor(for segment: SunburstSegment) -> NSColor {
        let components = SunburstColorResolver.components(for: segment.colorToken)
        return NSColor(
            calibratedHue: CGFloat(components.hue),
            saturation: CGFloat(components.saturation),
            brightness: CGFloat(components.brightness),
            alpha: 1
        )
    }

    private static func positiveAngleSpan(from start: Double, to end: Double) -> Double {
        let fullCircle = Double.pi * 2
        let rawSpan = end - start
        guard rawSpan > 0 else { return fullCircle }

        let remainder = rawSpan.truncatingRemainder(dividingBy: fullCircle)
        return remainder == 0 ? fullCircle : remainder
    }

    private static func point(on center: CGPoint, radius: CGFloat, angle: Double) -> CGPoint {
        CGPoint(
            x: center.x + (cos(angle) * radius),
            y: center.y - (sin(angle) * radius)
        )
    }

    private static func degrees(_ radians: Double) -> CGFloat {
        CGFloat(radians * 180 / .pi)
    }
}
