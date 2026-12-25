import AppKit
import SwiftUI

/// A line of caption text whose digits roll upward when they change.
///
/// `Text` with `.numericText()` redraws the line on the main thread for every frame of the roll,
/// which kept up to half a core busy for the length of a scan. Here every digit is a layer that is
/// drawn once, and the render server moves it.
struct RollingDigitsText: NSViewRepresentable {
    let text: String
    var weight = NSFont.Weight.regular

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> RollingDigitsView {
        RollingDigitsView(weight: weight)
    }

    func updateNSView(_ view: RollingDigitsView, context: Context) {
        view.setText(text, animated: !reduceMotion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RollingDigitsView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

final class RollingDigitsView: NSView {
    private static let rollDuration = 0.25
    /// Digits start one after the other, from left to right.
    private static let rollStagger = 0.02
    private static let rollDistance: CGFloat = 6

    /// One digit, or the text between two digits.
    private struct Piece {
        var text: String
        let isDigit: Bool
        let minX: CGFloat
        var glyphs: [(run: CTRun, range: CFRange)]
    }

    private struct Cell {
        let text: String
        let layer: CALayer
    }

    private let font: NSFont
    private let cellContainer = CALayer()
    private var text = ""
    private var textSize = CGSize.zero
    private var cells: [RollingDigits.Position: Cell] = [:]

    init(weight: NSFont.Weight) {
        font = .monospacedDigitSystemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize,
            weight: weight
        )
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(cellContainer)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize { textSize }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityValue() -> Any? { text }

    override func layout() {
        super.layout()
        withoutImplicitAnimations {
            cellContainer.position = CGPoint(x: bounds.midX, y: bounds.minY)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCells(animated: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateCells(animated: false)
    }

    func setText(_ newText: String, animated: Bool) {
        guard newText != text else { return }
        let hadText = !text.isEmpty
        text = newText
        updateCells(animated: animated && hadText && window != nil)
        invalidateIntrinsicContentSize()
    }

    private func updateCells(animated: Bool) {
        var color = CGColor.black
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = NSColor.secondaryLabelColor.cgColor
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text,
            attributes: [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
        ))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let scale = window?.backingScaleFactor ?? 2
        textSize = CGSize(width: ceil(width * scale) / scale, height: ceil(ascent) + ceil(descent))

        let pieces = pieces(of: line)
        withoutImplicitAnimations {
            var oldCells = cells
            var delay = 0.0
            cells.removeAll()
            for (index, position) in RollingDigits.positions(of: pieces.map(\.text)).enumerated() {
                let piece = pieces[index]
                let maxX = index + 1 < pieces.count ? pieces[index + 1].minX : width
                let oldCell = oldCells.removeValue(forKey: position)
                let layer: CALayer
                if let oldCell, !piece.isDigit || oldCell.text == piece.text {
                    layer = oldCell.layer
                    let oldX = (layer.presentation() ?? layer).position.x
                    draw(piece, maxX: maxX, descent: ceil(descent), scale: scale, in: layer)
                    if animated, oldX != layer.position.x {
                        animate(layer, "position.x", from: oldX, to: layer.position.x)
                    }
                } else {
                    layer = CALayer()
                    draw(piece, maxX: maxX, descent: ceil(descent), scale: scale, in: layer)
                    cellContainer.addSublayer(layer)
                    if let oldCell { remove(oldCell.layer, animated: animated, delay: delay) }
                    if animated {
                        animate(layer, "opacity", from: 0, to: 1, delay: delay)
                        animate(layer, "transform.translation.y", from: -Self.rollDistance, to: 0, delay: delay)
                        delay += Self.rollStagger
                    }
                }
                cells[position] = Cell(text: piece.text, layer: layer)
            }
            for cell in oldCells.values { remove(cell.layer, animated: animated) }
        }
    }

    /// The glyphs of a line in visual order. Taking them from the laid out line keeps kerning, joined
    /// scripts and mixed writing directions as they are in plain text.
    private func pieces(of line: CTLine) -> [Piece] {
        let string = text as NSString
        var pieces: [Piece] = []
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            var startsRun = true
            let count = CTRunGetGlyphCount(run)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetStringIndices(run, CFRange(), &indices)
            for index in 0..<count {
                let character = string.substring(with: string.rangeOfComposedCharacterSequence(at: indices[index]))
                let isDigit = RollingDigits.isDigit(character)
                let glyph = (run: run, range: CFRange(location: index, length: 1))
                if let last = pieces.indices.last, !isDigit, !pieces[last].isDigit {
                    pieces[last].text += character
                    if startsRun {
                        pieces[last].glyphs.append(glyph)
                    } else {
                        // Drawn together, joined letters do not darken where they overlap.
                        pieces[last].glyphs[pieces[last].glyphs.count - 1].range.length += 1
                    }
                } else {
                    pieces.append(Piece(text: character, isDigit: isDigit, minX: positions[index].x, glyphs: [glyph]))
                }
                startsRun = false
            }
        }
        return pieces
    }

    private func draw(_ piece: Piece, maxX: CGFloat, descent: CGFloat, scale: CGFloat, in layer: CALayer) {
        // Room for antialiasing and for strokes that reach past their advance.
        let margin: CGFloat = 2
        let minX = floor(piece.minX) - margin
        let size = CGSize(width: ceil(maxX) + margin - minX, height: textSize.height)
        guard let context = CGContext(
            data: nil,
            width: Int(size.width * scale),
            height: Int(size.height * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: window?.colorSpace?.cgColorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        context.scaleBy(x: scale, y: scale)
        context.textPosition = CGPoint(x: -minX, y: descent)
        for glyphs in piece.glyphs { CTRunDraw(glyphs.run, context, glyphs.range) }
        layer.contents = context.makeImage()
        layer.contentsScale = scale
        layer.bounds.size = size
        layer.anchorPoint = .zero
        layer.position = CGPoint(x: minX - textSize.width / 2, y: 0)
    }

    private func remove(_ layer: CALayer, animated: Bool, delay: TimeInterval = 0) {
        guard animated else {
            layer.removeFromSuperlayer()
            return
        }
        let shown = layer.presentation() ?? layer
        let offset = shown.value(forKeyPath: "transform.translation.y") as? CGFloat ?? 0
        let opacity = shown.opacity
        layer.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        animate(layer, "opacity", from: opacity, to: 0, delay: delay)
        animate(layer, "transform.translation.y", from: offset, to: Self.rollDistance, delay: delay)
        CATransaction.commit()
    }

    private func animate(_ layer: CALayer, _ keyPath: String, from: Any, to: Any, delay: TimeInterval = 0) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = Self.rollDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animation.beginTime = CACurrentMediaTime() + delay
        animation.fillMode = .backwards
        layer.add(animation, forKey: keyPath)
    }

    private func withoutImplicitAnimations(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}
