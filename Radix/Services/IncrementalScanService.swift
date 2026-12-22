import Foundation
import OSLog

nonisolated final class IncrementalScanService: ScanEventStreaming, Sendable {
    private static let logger = Logger(
        subsystem: "com.colinkim.Radix",
        category: "IncrementalScan"
    )

    private enum IncrementalRescanEligibility {
        case eligible(ScanIncrementalCheckpoint)
        case ineligible(IncrementalRescanFallbackReason)
    }

    /// Small errors could add up over many quick rescans, so one now and then reads
    /// everything.
    private static let maximumBaselineAge: TimeInterval = 24 * 60 * 60

    private let engine: ScanEngine
    private let eventHistoryProvider: any FileSystemEventHistoryProviding
    private let filesOpenForWriting: IncrementalRescan.OpenFileProvider

    init(
        engine: ScanEngine = ScanEngine(),
        eventHistoryProvider: any FileSystemEventHistoryProviding = DarwinFileSystemEventHistoryProvider(),
        filesOpenForWriting: @escaping IncrementalRescan.OpenFileProvider = UnloggedFileChanges.filesOpenForWriting
    ) {
        self.engine = engine
        self.eventHistoryProvider = eventHistoryProvider
        self.filesOpenForWriting = filesOpenForWriting
    }

    nonisolated func scan(
        target: ScanTarget,
        options: ScanOptions,
        materialization: ScanDirectoryMaterialization
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        fullScan(target: target, options: options, executionMode: .full, materialization: materialization)
    }

    nonisolated func scanSubtree(
        target: ScanTarget,
        preservingBehaviorOf scanTarget: ScanTarget,
        options: ScanOptions,
        preservingExpansionsFrom baseline: ScanSnapshot?
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        engine.scan(
            target: target,
            options: options,
            preservingBehaviorOf: scanTarget,
            materialization: .init(preserving: baseline)
        )
    }

    private nonisolated func fullScan(
        target: ScanTarget,
        options: ScanOptions,
        executionMode: ScanExecutionMode,
        materialization: ScanDirectoryMaterialization
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                continuation.yield(.executionMode(executionMode))

                let checkpoint: ScanIncrementalCheckpoint?
                do {
                    checkpoint = try self.eventHistoryProvider.currentCheckpoint(for: target.url)
                } catch {
                    checkpoint = nil
                    Self.logger.info(
                        "Incremental checkpoint unavailable: \(error, privacy: .private)"
                    )
                }

                do {
                    try Task.checkCancellation()
                    for try await event in self.engine.scan(
                        target: target, options: options, preservingBehaviorOf: target, materialization: materialization
                    ) {
                        if case .finished(let snapshot) = event {
                            continuation.yield(.finished(snapshot.with(id: snapshot.id, incrementalCheckpoint: checkpoint)))
                        } else {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    nonisolated func rescan(
        target: ScanTarget,
        options: ScanOptions,
        from baseline: ScanSnapshot,
        relistingDirectoryPaths: [String]
    ) -> AsyncThrowingStream<ScanProgressEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task(priority: .userInitiated) {
                do {
                    let previousCheckpoint: ScanIncrementalCheckpoint
                    switch self.incrementalRescanEligibility(
                        baseline,
                        target: target,
                        options: options
                    ) {
                    case .eligible(let checkpoint):
                        previousCheckpoint = checkpoint
                    case .ineligible(let reason):
                        let canPreserveExpansions = target == baseline.target && baseline.scanOptions == options
                            && reason != .targetIdentityChanged
                        try await self.forwardFullScan(
                            target: target,
                            options: options,
                            preservingExpansionsFrom: canPreserveExpansions ? baseline : nil,
                            reason: reason,
                            continuation: continuation
                        )
                        return
                    }

                    let cutoff: ScanIncrementalCheckpoint
                    let history: FileSystemEventHistory
                    do {
                        cutoff = try self.eventHistoryProvider.currentCheckpoint(for: target.url)
                        history = try await self.eventHistoryProvider.history(
                            for: target.url,
                            since: previousCheckpoint,
                            through: cutoff
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try await self.forwardFullScan(
                            target: target,
                            options: options,
                            preservingExpansionsFrom: baseline,
                            reason: .eventHistoryUnavailable,
                            diagnostic: String(describing: error),
                            continuation: continuation
                        )
                        return
                    }

                    try await self.performRescan(
                        options: options,
                        baseline: baseline,
                        history: history,
                        relistingDirectoryPaths: relistingDirectoryPaths,
                        continuation: continuation
                    )
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private nonisolated func performRescan(
        options: ScanOptions,
        baseline: ScanSnapshot,
        history: FileSystemEventHistory,
        relistingDirectoryPaths: [String],
        continuation: AsyncThrowingStream<ScanProgressEvent, Error>.Continuation
    ) async throws {
        let startedAt = Date()
        let target = baseline.target
        continuation.yield(.executionMode(.incremental))
        let rescan = try IncrementalRescan(
            engine: engine,
            baseline: baseline,
            checkpoint: history.since,
            options: options,
            filesOpenForWriting: filesOpenForWriting
        ) { progress in
            var metrics = ScanMetrics()
            switch progress {
            case .reading(let path, let completed, let total):
                metrics.currentPath = path
                metrics.discoveredItems = total
                metrics.completedItems = completed
                metrics.directoriesVisited = completed
                // Updating the tree takes about as long as reading the folders.
                metrics.progressFraction = Double(completed) / Double(max(total, 1)) * 0.5
            case .updatingTree(let readFolderCount):
                metrics.directoriesVisited = readFolderCount
                metrics.currentPath = String(
                    localized: "Summarizing results…",
                    comment: "Progress text shown while a scan is finalizing."
                )
                metrics.progressFraction = 0.5
                metrics.isFinalizing = true
            }
            continuation.yield(.progress(metrics))
        }

        var tree = baseline.treeStore
        var warnings = baseline.scanWarnings
        switch try await rescan.run(events: history.events, relistingDirectoryPaths: relistingDirectoryPaths) {
        case .unchanged:
            continuation.yield(.executionMode(.incrementalNoChanges))
        case .updated(let updatedTree, let updatedWarnings):
            tree = updatedTree
            warnings = updatedWarnings
        case .needsFullScan(let reason, let diagnostic):
            try await forwardFullScan(
                target: target,
                options: options,
                preservingExpansionsFrom: baseline,
                reason: reason,
                diagnostic: diagnostic,
                continuation: continuation
            )
            return
        }

        var capacity = baseline.volumeCapacity
        if target.kind == .volume {
            capacity = try? ScanMetadataLoader()
                .currentMetadata(for: target.url, includeVolumeDetails: true)
                .volumeCapacity
            // Unlike this warning, one about the root itself still holds unless the root was read.
            warnings.removeAll { $0.path == target.id && !$0.affectsCoverage }
            if let overlappingBytes = VolumeCapacityAccounting.overlappingAllocatedBytes(in: tree, capacity: capacity) {
                warnings.append(ScanWarningFactory.makeAllocationOverlapWarning(
                    for: target.url, overlappingBytes: overlappingBytes
                ))
            }
        }
        continuation.yield(.finished(ScanSnapshot(
            target: target,
            treeStore: tree,
            startedAt: startedAt,
            treeReadStartedAt: baseline.treeReadStartedAt,
            finishedAt: Date(),
            scanWarnings: warnings,
            isComplete: true,
            scanOptions: options,
            volumeCapacity: capacity,
            source: .live,
            incrementalCheckpoint: history.through,
            preservingExpansionsFrom: baseline
        )))
        continuation.finish()
    }

    private nonisolated func forwardFullScan(
        target: ScanTarget,
        options: ScanOptions,
        preservingExpansionsFrom baseline: ScanSnapshot?,
        reason: IncrementalRescanFallbackReason,
        diagnostic: String? = nil,
        continuation: AsyncThrowingStream<ScanProgressEvent, Error>.Continuation
    ) async throws {
        if let diagnostic {
            Self.logger.notice(
                "Incremental rescan fallback: \(reason.rawValue, privacy: .public); detail: \(diagnostic, privacy: .private)"
            )
        } else {
            Self.logger.notice(
                "Incremental rescan fallback: \(reason.rawValue, privacy: .public)"
            )
        }
        for try await event in fullScan(
            target: target,
            options: options,
            executionMode: .fullFallback(reason),
            materialization: .init(preserving: baseline)
        ) {
            continuation.yield(event)
        }
        continuation.finish()
    }

    private nonisolated func incrementalRescanEligibility(
        _ baseline: ScanSnapshot,
        target: ScanTarget,
        options: ScanOptions
    ) -> IncrementalRescanEligibility {
        guard baseline.isComplete else {
            return .ineligible(.incompleteBaseline)
        }
        guard baseline.source.allowsFileMutation else {
            return .ineligible(.readOnlyBaseline)
        }
        guard baseline.target.kind == target.kind,
              baseline.target.url.standardizedFileURL.path == target.url.standardizedFileURL.path else {
            return .ineligible(.changedTarget)
        }
        guard baseline.scanOptions == options else {
            return .ineligible(.changedScanOptions)
        }
        if target.kind == .volume {
            // Elsewhere, capacity accounting adds a synthetic remainder that must come
            // from the same moment as the rest of the tree.
            guard engine.supportsVolumeRescan(of: target.url) else {
                return .ineligible(.volumeTarget)
            }
        }
        guard Date().timeIntervalSince(baseline.treeReadStartedAt) < Self.maximumBaselineAge else {
            return .ineligible(.outdatedBaseline)
        }
        guard let checkpoint = baseline.incrementalCheckpoint else {
            return .ineligible(.checkpointUnavailable)
        }
        guard let baselineIdentity = baseline.root.fileIdentity else {
            return .eligible(checkpoint)
        }

        let liveIdentity: FileIdentity
        do {
            guard let identity = try ScanMetadataLoader().currentMetadata(for: target.url).fileIdentity else {
                return .ineligible(.targetIdentityUnavailable)
            }
            liveIdentity = identity
        } catch {
            return .ineligible(.targetIdentityUnavailable)
        }
        guard liveIdentity == baselineIdentity else {
            return .ineligible(.targetIdentityChanged)
        }
        return .eligible(checkpoint)
    }
}
