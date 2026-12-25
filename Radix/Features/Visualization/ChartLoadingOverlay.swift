import SwiftUI

struct ChartLoadingOverlay<RequestID: Hashable>: View {
    let presentation: ChartLayoutPresentationState
    let showsEmptyProgress: Bool
    let requestID: RequestID
    @State private var progressRequestID: RequestID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if !presentation.canUseRenderedLayout {
                Color(nsColor: .windowBackgroundColor)
                    .opacity(0.28)

                if presentation.isAwaitingLayout, progressRequestID == requestID {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading Disk Map…")
                            .font(.callout)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .floatingSurface(in: Capsule())
                    .padding(.bottom, 14)
                    .transition(.opacity)
                }
            } else if showsEmptyProgress {
                ProgressView()
                    .controlSize(.small)
                    .padding(.bottom, 22)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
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
