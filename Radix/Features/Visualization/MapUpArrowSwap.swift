import SwiftUI

/// Fades between what the map says about the open folder and the arrow that offers the way up.
struct MapUpArrowSwap<Words: View, Arrow: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let showsUpArrow: Bool
    @ViewBuilder let words: Words
    @ViewBuilder let arrow: Arrow

    var body: some View {
        ZStack {
            layer(words, isShown: !showsUpArrow)
            layer(arrow, isShown: showsUpArrow)
        }
    }

    /// Animates only the opacity, so the words themselves still change at once.
    private func layer(_ content: some View, isShown: Bool) -> some View {
        content.animation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
            $0.opacity(isShown ? 1 : 0)
        }
    }
}
