import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        OnboardingFlowView(
            step: $appModel.onboardingPage,
            status: appModel.fullDiskAccessStatus,
            openSettings: { appModel.prepareAndOpenFullDiskAccessSettingsFromOnboarding() },
            finish: { startsTour in appModel.completeOnboarding(startsTour: startsTour) }
        )
        .background(ModalTerminationBehavior())
        .onAppear { appModel.refreshFullDiskAccessStatus() }
    }
}

private struct ModalTerminationBehavior: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowView {
        WindowView()
    }

    func updateNSView(_ nsView: WindowView, context: Context) {}

    final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.preventsApplicationTerminationWhenModal = false
        }
    }
}
