import Foundation

@MainActor
final class ComparisonFlowController {
    var onChange: (() -> Void)?

    /// The comparison on screen.
    private(set) var browser: ScanComparisonBrowserModel? {
        didSet { onChange?() }
    }

    var pendingComparisonSetup: ScanComparisonSetup? {
        didSet {
            // Refreshing the sheet for the same value would close its open menus.
            if pendingComparisonSetup != oldValue { onChange?() }
        }
    }

    var scanComparison: ScanComparison? { browser?.comparison }

    func setScanComparison(_ comparison: ScanComparison?) {
        guard comparison != nil || browser != nil else { return }
        browser?.cancel()
        browser = comparison.map { ScanComparisonBrowserModel(comparison: $0) }
    }

    var hasPendingSetup: Bool {
        pendingComparisonSetup != nil
    }

    enum SetupConfirmationOutcome {
        case confirmed(before: ScanComparisonCandidate, after: ScanComparisonCandidate)
        case staleCurrentSnapshot
        case incomplete
    }

    func confirmPendingSetup(currentLiveSnapshotID: UUID?) -> SetupConfirmationOutcome {
        guard let setup = pendingComparisonSetup, let scans = setup.chosenScans else { return .incomplete }
        pendingComparisonSetup = nil
        if let currentSnapshotID = setup.currentSnapshotID, currentLiveSnapshotID != currentSnapshotID {
            return .staleCurrentSnapshot
        }
        return .confirmed(before: scans.before, after: scans.after)
    }

    /// Changes the setup, unless it was closed or replaced in the meantime.
    func updateSetup(id: UUID? = nil, _ change: (inout ScanComparisonSetup) -> Void) {
        guard var setup = pendingComparisonSetup, id == nil || setup.id == id else { return }
        change(&setup)
        pendingComparisonSetup = setup
    }
}
