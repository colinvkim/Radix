import SwiftUI

/// A small map of a whole scan. It turns smoothly from one scan into another.
struct ScanOverviewMap: View, @MainActor Animatable {
    private var sizes: ScanMapOverviewSizes
    private let style: ScanMapOverviewStyle

    init(overview: ScanMapOverview, style: ScanMapOverviewStyle) {
        sizes = ScanMapOverviewSizes(overview)
        self.style = style
    }

    var animatableData: ScanMapOverviewSizes {
        get { sizes }
        set { sizes = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let radius = min(size.width, size.height) / 2
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            for arc in style.arcs(for: sizes) where arc.end - arc.start > 0.001 {
                let path = Self.path(of: arc, center: center, radius: radius)
                context.fill(path, with: .color(arc.color.color.opacity(SunburstChartStyler.standardOpacity(atDepth: arc.ring))))
                // Cuts the gaps out, so that the popover's own background shows in them.
                context.blendMode = .destinationOut
                context.stroke(path, with: .color(.black), lineWidth: 1)
                context.blendMode = .normal
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private static let ringEdges: [CGFloat] = [0.4, 0.7, 0.99]

    private static func path(of arc: ScanMapOverviewStyle.Arc, center: CGPoint, radius: CGFloat) -> Path {
        let start = Angle.radians(arc.start * 2 * .pi - .pi / 2)
        let end = Angle.radians(arc.end * 2 * .pi - .pi / 2)
        var path = Path()
        path.addArc(center: center, radius: ringEdges[arc.ring + 1] * radius, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: ringEdges[arc.ring] * radius, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }

    /// Stands in for a map that wasn't read yet.
    struct Placeholder: View {
        var body: some View {
            GeometryReader { geometry in
                let size = min(geometry.size.width, geometry.size.height)
                Circle()
                    .inset(by: size * 0.1525)
                    .stroke(.quaternary, lineWidth: size * 0.295)
            }
            .aspectRatio(1, contentMode: .fit)
            .accessibilityHidden(true)
        }
    }
}
