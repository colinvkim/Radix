import CoreFoundation

@MainActor
enum MainRunLoop {
    /// Waits until the changes made so far have been drawn, so slower work can follow them.
    static func nextDrawing() async {
        await nextCommit()
        // SwiftUI draws a view that fades in on the refresh after the one that adds it.
        try? await Task.sleep(for: .milliseconds(17))
        await nextCommit()
    }

    private static func nextCommit() async {
        await withCheckedContinuation { continuation in
            // Core Animation commits in an observer of the same activity with a lower order.
            let observer = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
            ) { _, _ in
                continuation.resume()
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
    }
}
