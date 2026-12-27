import SwiftUI

extension View {
    /// Background for the few controls and messages that float over the map. From macOS 26,
    /// the glass of an interactive one reacts to clicks.
    func floatingSurface(in shape: some InsettableShape, isInteractive: Bool = false) -> some View {
        modifier(FloatingSurfaceModifier(shape: shape, isInteractive: isInteractive))
    }
}

/// Holds a floating surface that comes and goes. From macOS 26 its glass forms and dissolves,
/// which takes a glass container and no other transition: a fade would hide it.
struct FloatingSurfacePresence<Content: View>: View {
    static var duration: Double {
        if #available(macOS 26.0, *) { 0.2 } else { 0.12 }
    }

    @ViewBuilder let content: Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                content.glassEffectTransition(.materialize)
            }
        } else {
            content
        }
    }
}

private struct FloatingSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let isInteractive: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            // Glass alone takes on the map's saturated colors and loses its text.
            content
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.7), in: shape)
                .glassEffect(.regular.interactive(isInteractive), in: shape)
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
        }
    }
}
