import AppKit
import CoreText

/// Typeset treemap labels, kept from one draw to the next. Most labels keep
/// their text while the chart resizes, and typesetting costs more than drawing.
@MainActor
final class TreemapLabelLineCache {
    enum Style: Hashable {
        case name, containerName, size

        fileprivate var font: NSFont {
            switch self {
            case .name: .systemFont(ofSize: 11, weight: .medium)
            case .containerName: .systemFont(ofSize: 11, weight: .semibold)
            case .size: .systemFont(ofSize: 10, weight: .regular)
            }
        }
    }

    struct Line {
        let ctLine: CTLine
        /// Distance from the top of the label to its baseline.
        let baseline: CGFloat
    }

    private struct Key: Hashable {
        let text: String
        let style: Style
    }

    private var lines: [Key: Line] = [:]
    private var previousLines: [Key: Line] = [:]

    /// Starts a draw. Lines the last draw didn't use are dropped.
    func beginDraw() {
        previousLines = lines
        lines.removeAll(keepingCapacity: true)
    }

    /// The line takes its color from the graphics context's fill color.
    func line(for text: String, style: Style) -> Line {
        let key = Key(text: text, style: style)
        if let line = lines[key] { return line }
        let line = previousLines[key] ?? Self.makeLine(text, style: style)
        lines[key] = line
        return line
    }

    private static func makeLine(_ text: String, style: Style) -> Line {
        // A file name can contain line breaks, which a single line would drop.
        let singleLineText = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let font = style.font
        let string = NSAttributedString(string: singleLineText, attributes: [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ])
        // The label font's own ascent keeps baselines level when a script falls
        // back to a taller font.
        return Line(
            ctLine: CTLineCreateWithAttributedString(string),
            baseline: font.ascender.rounded(.up)
        )
    }
}
