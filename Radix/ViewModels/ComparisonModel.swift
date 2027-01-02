import Foundation
import Observation

/// Chooses the scans to compare, compares them, and keeps the comparison on screen.
@MainActor
@Observable
final class ComparisonModel {
    /// Only while the user chooses what to compare.
    private(set) var setup: ScanComparisonSetup?
    /// Tells whether there is a setup without following every change to it.
    private(set) var setupID: UUID?
    /// The comparison on screen.
    private(set) var browser: ScanComparisonBrowserModel?
    private(set) var isChoosingFiles = false

    /// Where the two scans on screen came from.
    @ObservationIgnored private var comparedScans: (before: ScanComparisonCandidate, after: ScanComparisonCandidate)?
    @ObservationIgnored private(set) var panelTask: Task<Void, Never>?
    @ObservationIgnored private var panelRequestID: UUID?
    @ObservationIgnored private(set) var loadTasks: [UUID: Task<Void, Never>] = [:]

    /// The setup opened or closed, or another comparison is on screen. Other changes only concern
    /// the views that show them.
    @ObservationIgnored var onPresentationChange: (() -> Void)?
    /// Called when Radix starts comparing.
    @ObservationIgnored var onStart: (() -> Void)?
    /// Called just before a new comparison is shown.
    @ObservationIgnored var onFinish: (() -> Void)?
    @ObservationIgnored var onError: ((_ error: any Error, _ title: String?) -> Void)?

    private let dependencies: AppDependencies
    private let scanCoordinator: ScanCoordinator
    private let archiveWorkflow: ArchiveWorkflowCoordinator

    init(dependencies: AppDependencies, scanCoordinator: ScanCoordinator, archiveWorkflow: ArchiveWorkflowCoordinator) {
        self.dependencies = dependencies
        self.scanCoordinator = scanCoordinator
        self.archiveWorkflow = archiveWorkflow
    }

    var result: ScanComparison? { browser?.comparison }

    func show(
        _ comparison: ScanComparison,
        of scans: (before: ScanComparisonCandidate, after: ScanComparisonCandidate)? = nil
    ) {
        browser?.cancel()
        comparedScans = scans
        browser = ScanComparisonBrowserModel(comparison: comparison)
        onPresentationChange?()
    }

    func close() {
        guard let browser else { return }
        browser.cancel()
        comparedScans = nil
        self.browser = nil
        onPresentationChange?()
    }

    /// Closes the setup, and stops what it is waiting for.
    func stop() {
        cancelSetup()
        panelTask = nil
        panelRequestID = nil
        isChoosingFiles = false
    }

    private func setSetup(_ newSetup: ScanComparisonSetup?) {
        // Refreshing the sheet for the same value would close its open menus.
        guard newSetup != setup else { return }
        setup = newSetup
        guard newSetup?.id != setupID else { return }
        setupID = newSetup?.id
        onPresentationChange?()
    }

    /// Changes the setup, unless it was closed or replaced in the meantime.
    private func updateSetup(id: UUID? = nil, _ change: (inout ScanComparisonSetup) -> Void) {
        guard var setup, id == nil || setup.id == id else { return }
        change(&setup)
        setSetup(setup)
    }

    // MARK: Choosing scans

    /// Lists the scans to compare: the one on screen, and the snapshots that Radix knows about.
    func begin(autosaveFolder: URL?) {
        archiveWorkflow.cancel()
        let snapshot = scanCoordinator.snapshot
        let compared = comparedScans
        setSetup(ScanComparisonSetup(
            currentScan: snapshot.flatMap { $0.isComplete ? ScanComparisonCandidate(snapshot: $0) : nil },
            fixedLocation: snapshot.map { ScanComparisonLocation($0.target) } ?? compared?.after.location
        ))

        let knownURLs = dependencies.savedSnapshots.load()
        load {
            let autosaved = autosaveFolder.map(SavedSnapshotStore.snapshots(inFolder:)) ?? []
            var seen = Set<String>()
            return (knownURLs + autosaved).filter { seen.insert($0.standardizedFileURL.path).inserted }
        } onLoaded: { [weak self] setupID, scans, _ in
            // Files that were deleted, or are on a disk that isn't connected, are just not there.
            self?.updateSetup(id: setupID) { setup in
                setup.addKnownScans(scans)
                if let compared { setup.chooseAgain(before: compared.before, after: compared.after) }
            }
        }
    }

    func cancelSetup() {
        cancelLoading()
        setSetup(nil)
    }

    /// Ignores that the popover went away for the file panel, and comes back after it.
    func dismissPopover() {
        guard !isChoosingFiles else { return }
        cancelSetup()
    }

    /// Compares the later scan with `earlierID`, or with the earlier scan that is chosen.
    func confirm(earlierID: ScanComparisonCandidate.ID? = nil) {
        if let earlierID { chooseEarlier(earlierID) }
        guard let setup, let scans = setup.chosenScans else { return }
        cancelLoading()
        if let currentScan = setup.currentScan, !isOnScreen(currentScan) {
            setSetup(nil)
            onError?(FileActionError.currentComparisonSnapshotUnavailable, nil)
            return
        }
        // Closing the setup opens a snapshot that waits for it, unless Radix is already comparing.
        compare(scans.before, scans.after)
        setSetup(nil)
    }

    private func isOnScreen(_ scan: ScanComparisonCandidate) -> Bool {
        scanCoordinator.snapshot.map(scan.matches) == true
    }

    func chooseLater(_ id: ScanComparisonCandidate.ID?) {
        updateSetup { $0.chooseLater(id) }
    }

    func choose(_ id: ScanComparisonCandidate.ID, as slot: ScanComparisonSetup.Slot) {
        updateSetup { $0.choose(id, as: slot) }
    }

    func chooseEarlier(_ id: ScanComparisonCandidate.ID?) {
        updateSetup { $0.chooseEarlier(id) }
    }

    /// Asks for snapshot files and adds them to the comparison setup.
    func chooseFiles(as slot: ScanComparisonSetup.Slot? = nil) {
        guard let setupID = setup?.id else { return }

        panelTask?.cancel()
        let requestID = UUID()
        panelRequestID = requestID
        isChoosingFiles = true
        panelTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.panelRequestID == requestID {
                    self.panelTask = nil
                    self.panelRequestID = nil
                    self.isChoosingFiles = false
                }
            }
            let urls = await self.dependencies.systemActions.presentComparisonSnapshotPanel()
            guard !Task.isCancelled,
                  self.panelRequestID == requestID,
                  self.setup?.id == setupID else {
                return
            }
            self.addFiles(urls, as: slot)
        }
    }

    /// Adds files to the comparison setup and chooses them, or says why that isn't possible.
    func addFiles(_ urls: [URL], as slot: ScanComparisonSetup.Slot? = nil) {
        guard !urls.isEmpty else { return }
        let snapshotURLs = urls.filter { $0.pathExtension.lowercased() == ScanArchiveService.fileExtension }
        guard !snapshotURLs.isEmpty else {
            updateSetup {
                $0.errorMessage = String(
                    localized: "“\(urls[0].lastPathComponent)” isn’t a Radix snapshot.",
                    comment: "Error shown when a file added to a comparison isn't a saved scan."
                )
            }
            return
        }
        var choice: Int?
        updateSetup { choice = $0.beginChoice(isLoading: true) }
        load { snapshotURLs } onLoaded: { [weak self] setupID, scans, failure in
            self?.updateSetup(id: setupID) { setup in
                self?.dependencies.savedSnapshots.record(scans.filter(setup.accepts).compactMap(\.fileURL))
                setup.addChosenScans(scans, choice: choice, as: slot)
                if let failure { setup.errorMessage = failure }
            }
        }
    }

    /// Only forgets the snapshot. The file stays where it is.
    func remove(_ id: ScanComparisonCandidate.ID) {
        guard case .archive(let url) = id else { return }
        dependencies.savedSnapshots.remove(url)
        updateSetup { $0.remove(id) }
    }

    func revealInFinder(_ id: ScanComparisonCandidate.ID) {
        guard let url = setup?.scans.first(where: { $0.id == id })?.fileURL else { return }
        dependencies.systemActions.reveal([url])
    }

    // MARK: Reading snapshots

    /// Reads the map of a snapshot that was saved without one. Reading the whole file takes a
    /// while, so this is only for a scan that the user stays on.
    func loadOverview(for id: ScanComparisonCandidate.ID) async {
        guard let setup, let scan = setup.scans.first(where: { $0.id == id }), case .archive(let url) = id,
              let overview = try? await Self.overview(of: scan, at: url, archiveService: dependencies.scanArchiveService),
              !Task.isCancelled else { return }
        updateSetup(id: setup.id) { $0.setOverview(overview, for: scan) }
    }

    @concurrent
    private nonisolated static func overview(
        of scan: ScanComparisonCandidate, at url: URL, archiveService: any ScanArchiveServicing
    ) async throws -> ScanMapOverview {
        ScanMapOverview(try await snapshot(for: scan, at: url, archiveService: archiveService).treeStore)
    }

    /// Reads only what the snapshots say about themselves, not their contents.
    private func load(
        urls: @escaping @Sendable () -> [URL],
        onLoaded: @escaping (_ setupID: UUID, _ scans: [ScanComparisonCandidate], _ failure: String?) -> Void
    ) {
        guard let setupID = setup?.id else { return }
        updateSetup { $0.pendingLoadCount += 1 }
        let archiveService = dependencies.scanArchiveService
        let taskID = UUID()
        loadTasks[taskID] = Task { [weak self] in
            let (scans, failure) = await Self.candidates(at: urls, archiveService: archiveService)
            guard !Task.isCancelled, let self else { return }
            loadTasks[taskID] = nil
            updateSetup(id: setupID) { $0.pendingLoadCount -= 1 }
            onLoaded(setupID, scans, failure)
        }
    }

    @concurrent
    private nonisolated static func candidates(
        at urls: @Sendable () -> [URL],
        archiveService: any ScanArchiveServicing
    ) async -> (scans: [ScanComparisonCandidate], failure: String?) {
        var scans: [ScanComparisonCandidate] = []
        var failure: String?
        for url in urls() {
            guard !Task.isCancelled else { break }
            do {
                scans.append(ScanComparisonCandidate(preview: try await archiveService.previewSnapshot(from: url)))
            } catch {
                failure = error.localizedDescription
            }
        }
        return (scans, failure)
    }

    private func cancelLoading() {
        panelTask?.cancel()
        loadTasks.values.forEach { $0.cancel() }
        loadTasks = [:]
    }

    // MARK: Comparing

    /// A comparison on screen stays there until the new one is ready.
    private func compare(_ before: ScanComparisonCandidate, _ after: ScanComparisonCandidate) {
        onStart?()
        let currentSnapshot = scanCoordinator.snapshot
        let archiveService = dependencies.scanArchiveService
        archiveWorkflow.start(
            kind: .compare,
            title: String(localized: "Comparing Snapshots", comment: "Progress banner title while comparing snapshots."),
            message: String(localized: "Reading archives", comment: "Progress banner message while reading archives for comparison."),
            work: {
                try await Self.compare(
                    (before, after), archiveService: archiveService, currentSnapshot: currentSnapshot
                )
            },
            onSuccess: { [weak self] comparison in
                guard let self else { return }
                if let currentScan = [before, after].first(where: \.isCurrentScan), !isOnScreen(currentScan) {
                    // Another scan on screen says enough. Files that are gone from this one don't.
                    if scanCoordinator.snapshot?.id == currentScan.snapshotID {
                        onError?(FileActionError.currentComparisonSnapshotUnavailable, nil)
                    }
                    return
                }
                onFinish?()
                show(comparison, of: (before, after))
            },
            onFailure: { [weak self] error in
                self?.onError?(error, String(localized: "Comparison Failed", comment: "Alert title shown when comparing snapshots fails."))
            }
        )
    }

    nonisolated private static func snapshot(
        for candidate: ScanComparisonCandidate,
        archiveService: any ScanArchiveServicing,
        currentSnapshot: ScanSnapshot?
    ) async throws -> ScanSnapshot {
        switch candidate.source {
        case .archive(let url):
            return try await snapshot(for: candidate, at: url, archiveService: archiveService)
        case .currentSnapshot(let id):
            guard let currentSnapshot,
                  currentSnapshot.id == id else {
                throw FileActionError.currentComparisonSnapshotUnavailable
            }
            return currentSnapshot
        }
    }

    /// Fails if the file is a different scan by now.
    nonisolated private static func snapshot(
        for candidate: ScanComparisonCandidate, at url: URL, archiveService: any ScanArchiveServicing
    ) async throws -> ScanSnapshot {
        let result = try await archiveService.importSnapshot(from: url)
        guard candidate.matches(result) else {
            throw FileActionError.comparisonSnapshotChanged(url.lastPathComponent)
        }
        return result.snapshot
    }

    /// Runs off the main actor: reading two large snapshots takes seconds.
    @concurrent
    nonisolated private static func compare(
        _ candidates: (before: ScanComparisonCandidate, after: ScanComparisonCandidate),
        archiveService: any ScanArchiveServicing,
        currentSnapshot: ScanSnapshot?
    ) async throws -> ScanComparison {
        let snapshots = try await snapshots(
            candidates: candidates, archiveService: archiveService, currentSnapshot: currentSnapshot
        )
        try Task.checkCancellation()
        return try await ScanComparisonService().compare(before: snapshots.before, after: snapshots.after)
    }

    nonisolated private static func snapshots(
        candidates: (before: ScanComparisonCandidate, after: ScanComparisonCandidate),
        archiveService: any ScanArchiveServicing,
        currentSnapshot: ScanSnapshot?
    ) async throws -> (before: ScanSnapshot, after: ScanSnapshot) {
        if shouldLoadConcurrently(
            before: candidates.before,
            after: candidates.after
        ) {
            async let before = snapshot(
                for: candidates.before,
                archiveService: archiveService,
                currentSnapshot: currentSnapshot
            )
            async let after = snapshot(
                for: candidates.after,
                archiveService: archiveService,
                currentSnapshot: currentSnapshot
            )
            return try await (before, after)
        }

        let before = try await snapshot(
            for: candidates.before,
            archiveService: archiveService,
            currentSnapshot: currentSnapshot
        )
        try Task.checkCancellation()
        let after = try await snapshot(
            for: candidates.after,
            archiveService: archiveService,
            currentSnapshot: currentSnapshot
        )
        return (before, after)
    }

    /// Real Macintosh HD archive imports use about 2.1 KB of peak working set
    /// per node when decoded concurrently. A 2.3 KB estimate plus a quarter-RAM
    /// ceiling leaves room for the app, archive buffers, and comparison output.
    nonisolated static func shouldLoadConcurrently(
        before: ScanComparisonCandidate,
        after: ScanComparisonCandidate,
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        guard case .archive = before.source,
              case .archive = after.source else {
            return false
        }

        func nodeCount(_ candidate: ScanComparisonCandidate) -> UInt64 {
            let files = UInt64(max(candidate.fileCount, 0))
            let directories = UInt64(max(candidate.directoryCount, 0))
            let (subtotal, overflow) = files.addingReportingOverflow(directories)
            guard !overflow else { return .max }
            let (total, rootOverflow) = subtotal.addingReportingOverflow(1)
            return rootOverflow ? .max : total
        }

        let (totalNodeCount, nodeCountOverflow) = nodeCount(before)
            .addingReportingOverflow(nodeCount(after))
        guard !nodeCountOverflow else { return false }
        let (estimatedWorkingSet, sizeOverflow) = totalNodeCount
            .multipliedReportingOverflow(by: 2_300)
        guard !sizeOverflow else { return false }
        return estimatedWorkingSet <= physicalMemory / 4
    }

    // MARK: Compared items

    func canRevealInFinder(_ item: ScanComparisonItem) -> Bool {
        guard let node = currentScanNode(of: item) else {
            return false
        }
        return dependencies.systemActions.fileExists(node.url)
    }

    func revealInFinder(_ item: ScanComparisonItem) {
        guard let node = currentScanNode(of: item) else {
            onError?(FileActionError.currentComparisonSnapshotUnavailable, nil)
            return
        }
        guard dependencies.systemActions.fileExists(node.url) else {
            onError?(FileActionError.unavailable(path: node.url.path), nil)
            return
        }
        dependencies.systemActions.reveal([node.url])
    }

    func copyPath(_ item: ScanComparisonItem) {
        guard let url = item.displayNode?.url else {
            onError?(FileActionError.unsupported, nil)
            return
        }
        do {
            try dependencies.systemActions.copyPaths([url])
        } catch {
            onError?(error, nil)
        }
    }

    /// The item in the scan on screen, if that is one of the two.
    func currentScanNode(of item: ScanComparisonItem) -> FileNodeRecord? {
        guard let comparison = result, let currentID = scanCoordinator.snapshot?.id else { return nil }
        // Refreshing a folder keeps the ID of a scan, so both can have the one of the scan on screen.
        if let before = comparedScans?.before, before.isCurrentScan {
            return before.snapshotID == currentID ? item.beforeNode : nil
        }
        if comparison.after.id == currentID, let node = item.afterNode { return node }
        if comparison.before.id == currentID, let node = item.beforeNode { return node }
        return nil
    }
}
