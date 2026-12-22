import Foundation

nonisolated enum ScanSnapshotTransformError: Error, Sendable {
    /// One folder isn't enough, as when the other path of a linked file is unknown.
    case needsRescanOfOtherFolders
}

nonisolated protocol ScanSnapshotTransforming: Sendable {
    func replacingNode(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning]
    ) async throws -> ScanSnapshot?

    func replacingNodeForSubtreeRescan(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning],
        volumeCapacity: VolumeCapacitySnapshot?,
        reconcilesVolumeCapacity: Bool
    ) async throws -> ScanSnapshot?

    func removingNodes(
        in snapshot: ScanSnapshot,
        ids targetIDs: [String]
    ) async throws -> ScanSnapshot?

    func scopedSnapshot(
        _ snapshot: ScanSnapshot,
        to target: ScanTarget
    ) async throws -> ScanSnapshot?
}

actor ScanSnapshotTransformService {
    private let engine: ScanEngine

    init(engine: ScanEngine = ScanEngine()) {
        self.engine = engine
    }

    func replacingNode(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning] = []
    ) async throws -> ScanSnapshot? {
        let cancellation = ParallelCancellation()
        return try await withTaskCancellationHandler {
            try snapshot.replacingNode(
                id: targetID,
                with: replacement,
                additionalWarnings: additionalWarnings,
                cancellation: cancellation
            )
        } onCancel: {
            cancellation.cancel()
        }
    }

    func replacingNodeForSubtreeRescan(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        additionalWarnings: [ScanWarning] = [],
        volumeCapacity: VolumeCapacitySnapshot?,
        reconcilesVolumeCapacity: Bool
    ) async throws -> ScanSnapshot? {
        let updated: ScanSnapshot?
        if targetID == snapshot.treeStore.rootID {
            updated = try await replacingNode(
                in: snapshot, id: targetID, with: replacement, additionalWarnings: additionalWarnings
            )
        } else {
            updated = try await replacingFolder(
                in: snapshot, id: targetID, with: replacement, warnings: additionalWarnings
            )
        }
        return updated?.updatedAfterSubtreeRescan(
            finishedAt: Date(),
            volumeCapacity: volumeCapacity,
            reconcilesVolumeCapacity: reconcilesVolumeCapacity
        )
    }

    private func replacingFolder(
        in snapshot: ScanSnapshot,
        id targetID: String,
        with replacement: FileTreeStore,
        warnings: [ScanWarning]
    ) async throws -> ScanSnapshot? {
        let rescan = try IncrementalRescan(
            engine: engine, baseline: snapshot, options: snapshot.scanOptions ?? ScanOptions()
        )
        guard let folder = rescan.folder(at: targetID) else { return nil }
        switch try await rescan.replaceFolder(folder, with: replacement, warnings: warnings) {
        case .unchanged:
            return snapshot
        case .updated(let tree, let warnings):
            return snapshot.replacingTree(with: tree, warnings: warnings)
        case .needsFullScan:
            throw ScanSnapshotTransformError.needsRescanOfOtherFolders
        }
    }

    func removingNodes(
        in snapshot: ScanSnapshot,
        ids targetIDs: [String]
    ) async throws -> ScanSnapshot? {
        try snapshot.removingNodes(
            ids: targetIDs,
            cancellationCheck: {
                try Task.checkCancellation()
            }
        )
    }

    func scopedSnapshot(
        _ snapshot: ScanSnapshot,
        to target: ScanTarget
    ) async throws -> ScanSnapshot? {
        try snapshot.scoped(
            to: target,
            cancellationCheck: {
                try Task.checkCancellation()
            }
        )
    }
}

extension ScanSnapshotTransformService: ScanSnapshotTransforming {}
