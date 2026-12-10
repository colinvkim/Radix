import SwiftUI

struct ChartLoadingOverlay<RequestID: Hashable>: View {
    let presentation: ChartLayoutPresentationState
    let showsEmptyProgress: Bool
    let requestID: RequestID
    @State private var progressRequestID: RequestID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if !presentation.canUseRenderedLayout {
                Color(nsColor: .windowBackgroundColor)
                    .opacity(0.28)

                if presentation.isAwaitingLayout, progressRequestID == requestID {
                    ProgressView("Loading Disk Map…")
                        .controlSize(.small)
                        .transition(.opacity)
                }
            } else if showsEmptyProgress {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .allowsHitTesting(false)
        .animation(
            reduceMotion ? .linear(duration: 0.01) : .easeOut(duration: 0.12),
            value: progressRequestID
        )
        .task(id: presentation.isAwaitingLayout ? requestID : nil) {
            progressRequestID = nil
            guard presentation.isAwaitingLayout else { return }
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            progressRequestID = requestID
        }
    }
}
