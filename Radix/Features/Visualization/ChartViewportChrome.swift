import SwiftUI

struct ChartViewportChrome<HoverCard: View>: ViewModifier {
    let accessibilityLabel: Text
    let accessibilityValue: String
    let accessibilityHint: Text
    let transform: ChartViewportTransform
    let canAdjustViewport: Bool
    let layoutFailure: ChartLayoutFailure?
    let retryLayout: () -> Void
    let performViewportAction: (ChartViewportAction) -> Void
    let hoverCard: HoverCard
    @State private var isPointerInside = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .clipped()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(accessibilityValue)
            .accessibilityHint(accessibilityHint)
            .accessibilityAction(named: String(localized: "Zoom In", comment: "Accessibility action for zooming into the disk map.")) {
                performViewportAction(.zoomIn)
            }
            .accessibilityAction(named: String(localized: "Zoom Out", comment: "Accessibility action for zooming out of the disk map.")) {
                performViewportAction(.zoomOut)
            }
            .accessibilityAction(named: String(localized: "Reset Zoom", comment: "Accessibility action for resetting the disk map zoom.")) {
                performViewportAction(.reset)
            }
            .overlay(alignment: .topLeading) {
                hoverCard
            }
            .overlay(alignment: .bottomTrailing) {
                FloatingSurfacePresence {
                    if canAdjustViewport, transform.isZoomed || isPointerInside {
                        ChartViewportControls(transform: transform, onAction: performViewportAction)
                            .padding(14)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let layoutFailure {
                    ChartLayoutFailureBanner(failure: layoutFailure, retry: retryLayout)
                        .padding(18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onHover { isInside in
                withAnimation(reduceMotion ? nil : .easeOut(duration: FloatingSurfacePresence<EmptyView>.duration)) { isPointerInside = isInside }
            }
            .focusedSceneValue(\.chartViewportAction, performViewportAction)
    }
}

extension View {
    func chartViewportChrome<HoverCard: View>(
        accessibilityLabel: Text,
        accessibilityValue: String,
        accessibilityHint: Text,
        transform: ChartViewportTransform,
        canAdjustViewport: Bool,
        layoutFailure: ChartLayoutFailure?,
        retryLayout: @escaping () -> Void,
        performViewportAction: @escaping (ChartViewportAction) -> Void,
        @ViewBuilder hoverCard: () -> HoverCard
    ) -> some View {
        modifier(ChartViewportChrome(
            accessibilityLabel: accessibilityLabel,
            accessibilityValue: accessibilityValue,
            accessibilityHint: accessibilityHint,
            transform: transform,
            canAdjustViewport: canAdjustViewport,
            layoutFailure: layoutFailure,
            retryLayout: retryLayout,
            performViewportAction: performViewportAction,
            hoverCard: hoverCard()
        ))
    }
}
