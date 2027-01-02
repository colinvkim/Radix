import SwiftUI

struct SunburstSegmentDrawingStyle {
    let fillBaseColor: Color
    let fillOpacity: Double

    var fillColor: Color {
        fillBaseColor.opacity(fillOpacity)
    }
}

struct SunburstOutlineStyle {
    var fillColor = Color.clear
    let strokeColor: Color
    let strokeWidth: CGFloat
}

enum SunburstChartStyler {
    /// Width of the gap between neighboring segments and rings.
    static let gapWidth: CGFloat = 1.5

    static func baseStyle(
        for segment: SunburstSegment,
        cachedColor: Color? = nil
    ) -> SunburstSegmentDrawingStyle {
        if segment.isAggregate {
            return SunburstSegmentDrawingStyle(
                fillBaseColor: Color(nsColor: .tertiaryLabelColor),
                fillOpacity: 0.22
            )
        }
        return SunburstSegmentDrawingStyle(
            fillBaseColor: segment.colorToken.role == .normal
                ? (cachedColor ?? baseColor(for: segment))
                : baseColor(for: segment),
            fillOpacity: standardOpacity(for: segment.colorToken)
        )
    }

    static func selectionStyle(for role: SunburstSelectionRole) -> SunburstOutlineStyle {
        switch role {
        case .ancestor:
            SunburstOutlineStyle(strokeColor: .primary.opacity(0.35), strokeWidth: 1.5)
        case .selected:
            SunburstOutlineStyle(strokeColor: .primary, strokeWidth: 3)
        }
    }

    static func hoverStyle(colorScheme: ColorScheme) -> SunburstOutlineStyle {
        SunburstOutlineStyle(
            fillColor: colorScheme == .dark ? .white.opacity(0.16) : .black.opacity(0.09),
            strokeColor: .primary.opacity(0.8),
            strokeWidth: 1.5
        )
    }

    private static func baseColor(for segment: SunburstSegment) -> Color {
        if segment.colorToken.role == .freeSpace {
            return Color(nsColor: .systemGray)
        }
        return SunburstColorResolver.color(for: segment.colorToken)
    }

    /// The color of an item's icon in the list, exactly as its segment shows it.
    /// Items the map doesn't draw on their own are gray, like the group they are in.
    static func legendColor(for token: SunburstColorToken?) -> Color {
        guard let token, token.role != .aggregate else {
            return Color(nsColor: .tertiaryLabelColor)
        }
        let base = token.role == .freeSpace
            ? Color(nsColor: .systemGray)
            : SunburstColorResolver.color(for: token)
        return base.opacity(standardOpacity(for: token))
    }

    /// The inner ring is what the list names, so it is solid. What lies deeper recedes.
    private static func standardOpacity(for token: SunburstColorToken) -> Double {
        if token.role == .freeSpace {
            return 0.3
        }
        return standardOpacity(atDepth: token.depth)
    }

    static func standardOpacity(atDepth depth: Int) -> Double {
        depth == 0 ? 0.95 : max(0.3, 0.74 - (Double(depth - 1) * 0.1))
    }
}
