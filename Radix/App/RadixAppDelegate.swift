import AppKit

final class RadixAppDelegate: NSObject, NSApplicationDelegate {
    weak var appModel: AppModel?

    /// Closing the main window also quits Radix. A permanent deletion stopped
    /// partway leaves a partly deleted folder, so quitting waits for it. If the
    /// deletion ends with an error, Radix stays open so the error can be read.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let deletion = appModel?.trashFlow.confirmedPermanentDeletion else { return .terminateNow }
        Task {
            await deletion.value
            sender.reply(toApplicationShouldTerminate: appModel?.lastErrorMessage == nil)
        }
        return .terminateLater
    }
}
