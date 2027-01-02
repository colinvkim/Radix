import Foundation
import Observation

/// Saves scans as snapshots, and reads snapshots to open them.
@MainActor
@Observable
final class SnapshotModel {
    struct ExportConfirmation: Identifiable, Equatable {
        let id = UUID()
        let archiveURL: URL
        let title: String
    }

    private(set) var isExportPanelPresented = false
    private(set) var exportConfirmation: ExportConfirmation?
    /// The snapshot that the user is asked to import.
    private(set) var importPreview: ScanArchivePreview?

    @ObservationIgnored private(set) var exportPanelTask: Task<Void, Never>?
    @ObservationIgnored private var exportPanelRequestID: UUID?
    @ObservationIgnored private var confirmationDismissTask: Task<Void, Never>?
    @ObservationIgnored var waitToDismissConfirmation: () async -> Void = { try? await Task.sleep(for: .seconds(4)) }

    /// The export panel or the import preview opened or closed.
    @ObservationIgnored var onPresentationChange: (() -> Void)?
    @ObservationIgnored var onExportPanelClosed: (() -> Void)?
    /// Called with an imported snapshot, which replaces the scan on screen.
    @ObservationIgnored var onOpen: ((ScanSnapshot) -> Void)?
    @ObservationIgnored var onSuccess: (() -> Void)?
    @ObservationIgnored var onError: ((_ error: any Error, _ title: String?) -> Void)?

    private let dependencies: AppDependencies
    private let scanCoordinator: ScanCoordinator
    private let archiveWorkflow: ArchiveWorkflowCoordinator

    init(dependencies: AppDependencies, scanCoordinator: ScanCoordinator, archiveWorkflow: ArchiveWorkflowCoordinator) {
        self.dependencies = dependencies
        self.scanCoordinator = scanCoordinator
        self.archiveWorkflow = archiveWorkflow
    }

    /// Closes everything, and stops reading or writing.
    func stop() {
        exportPanelTask?.cancel()
        exportPanelTask = nil
        exportPanelRequestID = nil
        setExportPanelPresented(false)
        archiveWorkflow.cancel()
        dismissExportConfirmation()
        closeImportPreview()
    }

    private func setExportPanelPresented(_ isPresented: Bool) {
        guard isPresented != isExportPanelPresented else { return }
        isExportPanelPresented = isPresented
        onPresentationChange?()
    }

    private func setImportPreview(_ preview: ScanArchivePreview?) {
        guard preview?.id != importPreview?.id else { return }
        importPreview = preview
        onPresentationChange?()
    }

    // MARK: Exporting

    /// Asks where to save the scan on screen, and saves it there.
    func export(_ snapshot: ScanSnapshot) {
        let defaultFileName = Self.defaultFileName(for: snapshot)
        exportPanelTask?.cancel()
        let requestID = UUID()
        exportPanelRequestID = requestID
        setExportPanelPresented(true)
        exportPanelTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if exportPanelRequestID == requestID {
                    exportPanelTask = nil
                    exportPanelRequestID = nil
                    setExportPanelPresented(false)
                    onExportPanelClosed?()
                }
            }

            guard let destinationURL = await dependencies.systemActions.presentExportScanPanel(defaultFileName),
                  !Task.isCancelled,
                  exportPanelRequestID == requestID,
                  scanCoordinator.snapshot?.id == snapshot.id,
                  scanCoordinator.snapshot?.isComplete == true,
                  !scanCoordinator.isForegroundScanOperationInProgress,
                  !archiveWorkflow.isRunning else { return }
            export(snapshot, to: destinationURL)
        }
    }

    private func export(_ snapshot: ScanSnapshot, to destinationURL: URL) {
        dismissExportConfirmation()
        let progressReporter = ScanArchiveProgressReporter()
        let archiveService = dependencies.scanArchiveService
        let options = ScanArchiveExportOptions(
            appVersion: AppModel.bundleShortVersion ?? "unknown",
            progressReporter: progressReporter
        )
        archiveWorkflow.start(
            kind: .export,
            title: String(localized: "Exporting Snapshot", comment: "Progress banner title while exporting a scan snapshot."),
            message: String(localized: "Preparing archive", comment: "Progress banner message while preparing an exported snapshot."),
            progressReporter: progressReporter,
            work: {
                try await archiveService.export(snapshot: snapshot, to: destinationURL, options: options)
            },
            onSuccess: { [weak self] result in
                guard let self else { return }
                onSuccess?()
                dependencies.savedSnapshots.record([result.archiveURL])
                confirmExport(to: result.archiveURL, title: String(localized: "Snapshot Exported"))
            },
            onFailure: { [weak self] error in
                self?.onError?(error, String(localized: "Export Failed", comment: "Alert title shown when exporting a snapshot fails."))
            },
            onCleanup: {
                progressReporter.finish()
            }
        )
    }

    /// Saves a scan in the background. Scanning again doesn't stop that.
    func autosave(_ snapshot: ScanSnapshot, in folder: URL) {
        let destination = folder.appendingPathComponent(Self.defaultFileName(for: snapshot))
            .appendingPathExtension(ScanArchiveService.fileExtension)
        let service = dependencies.scanArchiveService
        Task.detached(priority: .utility) { [weak self] in
            do {
                let result = try await service.export(snapshot: snapshot, to: destination, options: .init(keepBoth: true))
                await self?.dependencies.savedSnapshots.record([result.archiveURL])
                await self?.confirmExport(
                    to: result.archiveURL,
                    title: String(localized: "Snapshot Saved", comment: "Confirmation after a snapshot is saved automatically.")
                )
            } catch {
                await self?.autosaveFailed(
                    AppSystemActions.isExistingDirectoryURL(folder)
                        ? error
                        : FileActionError.snapshotFolderUnavailable(path: folder.path)
                )
            }
        }
    }

    private func autosaveFailed(_ error: any Error) {
        onError?(error, String(localized: "Snapshot Autosave Failed", comment: "Alert title when a completed scan could not be saved automatically."))
    }

    func revealExportedSnapshotInFinder() {
        guard let exportConfirmation else { return }
        dependencies.systemActions.reveal([exportConfirmation.archiveURL])
        dismissExportConfirmation()
    }

    func dismissExportConfirmation() {
        confirmationDismissTask?.cancel()
        confirmationDismissTask = nil
        exportConfirmation = nil
    }

    private func confirmExport(to archiveURL: URL, title: String) {
        dismissExportConfirmation()
        exportConfirmation = ExportConfirmation(archiveURL: archiveURL, title: title)
        confirmationDismissTask = Task { [weak self, waitToDismissConfirmation] in
            await waitToDismissConfirmation()
            // The wait can be over just before a newer confirmation cancels this.
            guard !Task.isCancelled else { return }
            self?.dismissExportConfirmation()
        }
    }

    private static func defaultFileName(for snapshot: ScanSnapshot) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let dateText = formatter.string(from: snapshot.finishedAt ?? Date())
        return "\(sanitizedFileName(snapshot.target.displayName)) \(dateText)"
    }

    private static func sanitizedFileName(_ name: String) -> String {
        let invalidCharacters = CharacterSet(charactersIn: "/:")
            .union(.newlines)
            .union(.controlCharacters)
        let components = name.components(separatedBy: invalidCharacters)
        let sanitizedName = components.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        // The temporary archive also appends a UUID to the timestamped filename.
        guard !sanitizedName.isEmpty, sanitizedName.utf8.count <= 175 else {
            return String(localized: "Radix Scan", comment: "Fallback filename for an exported scan.")
        }
        return sanitizedName.hasPrefix(".") ? "Radix \(sanitizedName)" : sanitizedName
    }

    // MARK: Importing

    /// Reads what a snapshot says about itself, and asks whether to import it.
    func readImportPreview(from sourceURL: URL) {
        closeImportPreview()
        dismissExportConfirmation()
        let archiveService = dependencies.scanArchiveService
        archiveWorkflow.start(
            kind: .importPreview,
            title: String(localized: "Reading Snapshot", comment: "Progress banner title while reading an imported snapshot."),
            message: String(localized: "Reading manifest", comment: "Progress banner message while reading an imported snapshot manifest."),
            work: {
                try await archiveService.previewSnapshot(from: sourceURL)
            },
            onSuccess: { [weak self] preview in
                self?.setImportPreview(preview)
                self?.onSuccess?()
            },
            onFailure: { [weak self] error in
                self?.onError?(error, nil)
            }
        )
    }

    func confirmImport() {
        guard let importPreview, !scanCoordinator.isForegroundScanOperationInProgress,
              !isExportPanelPresented, !archiveWorkflow.isRunning else { return }
        importSnapshot(importPreview)
        closeImportPreview()
    }

    func cancelImport() {
        archiveWorkflow.cancel()
        closeImportPreview()
    }

    func closeImportPreview() {
        setImportPreview(nil)
    }

    private func importSnapshot(_ preview: ScanArchivePreview) {
        dismissExportConfirmation()
        let sourceURL = preview.archiveURL
        let progressReporter = ScanArchiveProgressReporter()
        let archiveService = dependencies.scanArchiveService
        archiveWorkflow.start(
            kind: .import,
            title: String(localized: "Importing Snapshot", comment: "Progress banner title while importing a scan snapshot."),
            message: String(localized: "Reading archive", comment: "Progress banner message while reading an imported archive."),
            progressReporter: progressReporter,
            work: {
                let result = try await archiveService.importSnapshot(from: sourceURL, progressReporter: progressReporter)
                // The file may have been replaced while the preview was open.
                guard ScanComparisonCandidate(preview: preview).matches(result) else {
                    throw FileActionError.snapshotChanged(sourceURL.lastPathComponent)
                }
                return result
            },
            onSuccess: { [weak self] result in
                guard let self else { return }
                let message = String(localized: "Opening snapshot", comment: "Progress message while opening an imported snapshot.")
                progressReporter.report(ScanArchiveProgress(phase: .openingSnapshot, message: message))
                archiveWorkflow.updateCurrentOperation(message: message, progressFraction: nil)
                try await Task.sleep(for: .milliseconds(1))
                // It can be cancelled after the sleep is over, for example by a new scan.
                try Task.checkCancellation()
                onOpen?(result.snapshot)
                dependencies.savedSnapshots.record([sourceURL])
                onSuccess?()
            },
            onFailure: { [weak self] error in
                self?.onError?(error, nil)
            },
            onCleanup: {
                progressReporter.finish()
            }
        )
    }
}
