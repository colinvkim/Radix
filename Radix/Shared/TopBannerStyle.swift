import SwiftUI

enum TopBannerPresentation {
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.2)
    }
}

private struct TopBannerSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .floatingSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .frame(maxWidth: 560)
    }
}

extension View {
    func topBannerSurface() -> some View {
        modifier(TopBannerSurfaceModifier())
    }

    func topBannerTransition() -> some View {
        transition(.move(edge: .top).combined(with: .opacity))
    }
}
