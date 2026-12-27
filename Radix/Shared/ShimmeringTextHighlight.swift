import AppKit
import SwiftUI

/// A band of light that sweeps across text laid out the same way below it.
///
/// The render server moves the band, so the app does no work while it sweeps.
struct ShimmeringTextHighlight: NSViewRepresentable {
    let text: String
    var font: Font?
    var lineLimit = 1
    var reservesSpace = false
    var multilineTextAlignment: TextAlignment = .leading
    var truncationMode: Text.TruncationMode = .tail
    var frameAlignment: Alignment = .leading

    func makeNSView(context: Context) -> ShimmeringTextView {
        ShimmeringTextView(rootView: highlight(in: context.environment))
    }

    func updateNSView(_ view: ShimmeringTextView, context: Context) {
        view.textView.rootView = highlight(in: context.environment)
        view.sweepsLeftward = context.environment.layoutDirection == .rightToLeft
    }

    private func highlight(in environment: EnvironmentValues) -> AnyView {
        AnyView(
            Text(text)
                .font(font)
                .foregroundStyle(Color.primary.opacity(0.68))
                .multilineTextAlignment(multilineTextAlignment)
                .lineLimit(lineLimit, reservesSpace: reservesSpace)
                .truncationMode(truncationMode)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: frameAlignment)
                .environment(\.self, environment)
        )
    }
}

final class ShimmeringTextView: NSView {
    private static let cycleDuration = 1.7
    private static let sweepKey = "sweep"

    let textView: NSHostingView<AnyView>
    var sweepsLeftward = false {
        didSet {
            guard sweepsLeftward != oldValue else { return }
            band.removeAnimation(forKey: Self.sweepKey)
            needsLayout = true
        }
    }
    private let band = CAGradientLayer()

    init(rootView: AnyView) {
        textView = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        textView.sizingOptions = []
        addSubview(textView)
        wantsLayer = true
        band.colors = [0, 0.2, 1, 0.2, 0].map { CGColor(gray: 1, alpha: $0) }
        band.locations = [0, 0.28, 0.5, 0.72, 1]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.mask = band
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The text below already says the same.
    override func accessibilityChildren() -> [Any]? { [] }

    override func layout() {
        super.layout()
        guard textView.frame != bounds || band.animation(forKey: Self.sweepKey) == nil else { return }
        textView.frame = bounds

        let bandWidth = min(max(bounds.width * 0.42, 48), 160)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.frame = CGRect(x: -bandWidth, y: 0, width: bandWidth, height: bounds.height)
        CATransaction.commit()

        let left = -bandWidth / 2
        let right = bounds.width + bandWidth / 2
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = sweepsLeftward ? right : left
        sweep.toValue = sweepsLeftward ? left - bandWidth : right + bandWidth
        sweep.duration = Self.cycleDuration
        sweep.repeatCount = .infinity
        sweep.isRemovedOnCompletion = false
        // All sweeps share one phase, so a resize does not restart it.
        sweep.beginTime = (CACurrentMediaTime() / Self.cycleDuration).rounded(.down) * Self.cycleDuration
        band.add(sweep, forKey: Self.sweepKey)
    }
}
