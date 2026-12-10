import AppKit

enum TreemapDragImage {
    static let size = NSSize(width: 54, height: 38)

    static func image(for segment: TreemapSegment, appearance: NSAppearance) -> NSImage {
        NSImage(size: size, flipped: false) { bounds in
            let tileRect = bounds.insetBy(dx: 4, dy: 4)
            let path = NSBezierPath(roundedRect: tileRect, xRadius: 6, yRadius: 6)

            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = 5
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            dragColor(for: segment, appearance: appearance).withAlphaComponent(0.9).setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSColor.white.withAlphaComponent(0.62).setStroke()
            path.lineWidth = 1.5
            path.stroke()
            return true
        }
    }

    private static func dragColor(for segment: TreemapSegment, appearance: NSAppearance) -> NSColor {
        let colorAppearance: TreemapColorAppearance = appearance.bestMatch(
            from: [.darkAqua, .aqua]
        ) == .darkAqua ? .dark : .light
        let components = TreemapColorResolver.components(
            for: segment.colorToken,
            appearance: colorAppearance
        )
        return NSColor(
            calibratedHue: CGFloat(components.hue),
            saturation: CGFloat(components.saturation),
            brightness: CGFloat(components.brightness),
            alpha: 1
        )
    }
}
