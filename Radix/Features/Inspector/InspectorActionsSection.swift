import SwiftUI

enum InspectorDiscardPileAction {
    case add
    case remove
    case review

    var title: String {
        switch self {
        case .add:
            String(
                localized: "Add to Discard Pile",
                comment: "Action for marking the selected item for possible deletion."
            )
        case .remove:
            String(
                localized: "Remove from Discard Pile",
                comment: "Inspector action for removing the selected item from the Discard Pile."
            )
        case .review:
            String(
                localized: "Review Discard Pile",
                comment: "Inspector action for reviewing the queued ancestor of the selected item."
            )
        }
    }

    var systemImageName: String {
        self == .remove ? "minus.circle" : "checklist"
    }
}

/// Stays as it is while the same actions apply, so they must act on the current selection.
struct InspectorActionBar: View, Equatable {
    let canRevealInFinder: Bool
    let discardPileAction: InspectorDiscardPileAction?
    let revealInFinder: () -> Void
    let performDiscardPileAction: (InspectorDiscardPileAction) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.canRevealInFinder == rhs.canRevealInFinder && lhs.discardPileAction == rhs.discardPileAction
    }

    var body: some View {
        InspectorActionBarLayout { buttons }
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            if canRevealInFinder {
                Button {
                    revealInFinder()
                } label: {
                    Label(
                        FileNodeAction.revealInFinder.title,
                        systemImage: FileNodeAction.revealInFinder.systemImageName
                    )
                    .frame(maxWidth: .infinity)
                }
                .inspectorActionStyle(isProminent: false)
            }

            if let discardPileAction {
                Button {
                    performDiscardPileAction(discardPileAction)
                } label: {
                    Label(discardPileAction.title, systemImage: discardPileAction.systemImageName)
                        .frame(maxWidth: .infinity)
                }
                .inspectorActionStyle(isProminent: true)
            }
        }
    }
}

/// Actions on top of each other at the bottom of the inspector.
struct InspectorActionBarLayout<Buttons: View>: View {
    @ViewBuilder let buttons: Buttons

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 8) { buttons }
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 16)
        } else {
            VStack(spacing: 0) {
                Divider()

                buttons
                    .controlSize(.regular)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                    .background(.bar)
            }
        }
    }
}

extension View {
    /// Keeps the actions at the bottom of the inspector. From macOS 26 they float over the
    /// details, which scroll behind them.
    @ViewBuilder
    func inspectorActionBar(_ bar: (some View)?) -> some View {
        if #available(macOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0) { bar }
        } else {
            VStack(spacing: 0) {
                self
                bar
            }
        }
    }

    @ViewBuilder
    func inspectorActionStyle(isProminent: Bool) -> some View {
        if #available(macOS 26.0, *) {
            if isProminent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else if isProminent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }
}
