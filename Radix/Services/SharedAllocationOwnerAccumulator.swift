import Foundation

/// Assigns hard-linked storage to one path, then assigns each APFS clone
/// group's shared data-fork allocation to one distinct inode.
///
/// Hard links share every fork, while APFS clone IDs describe the data fork.
/// Keeping those stages separate preserves allocation that belongs only to a
/// clone's resource fork and prevents hard-linked paths from entering clone
/// accounting more than once.
///
/// Standalone clone claims are reduced without retaining per-file identities.
/// Callers must therefore record each standalone filesystem entry once and
/// merge only accumulators whose standalone entries are disjoint.
nonisolated struct SharedAllocationOwnerAccumulator: Equatable, Sendable {
    struct HardLinkPaths: Equatable, Sendable {
        var linkCount: UInt64
        var knownPathCount = 0

        var missingPathCount: Int { Int(clamping: linkCount) - knownPathCount }

        mutating func add(_ other: Self) {
            linkCount = max(linkCount, other.linkCount)
            knownPathCount += other.knownPathCount
        }
    }

    private struct CloneWinner: Equatable, Sendable {
        let ownerNodeID: String
        let path: String
        let cloneAllocatedSize: Int64
    }

    /// Whether this holds claims from inside a package or auto-summary, rather than those
    /// of the whole scan.
    private(set) var hasSummarizedMembers = false
    /// How many of the summarized paths belong to each hard-linked file. Even an empty one
    /// can grow through another path after the scan.
    private(set) var summarizedHardLinks: [FileIdentity: HardLinkPaths] = [:]
    private var hardLinkWinnerByIdentity: [FileIdentity: SharedAllocationClaim] = [:]
    private var standaloneCloneWinnerByIdentity: [CloneIdentity: CloneWinner] = [:]
    private var hardLinkDuplicateAllocatedSizeByOwner: [String: Int64] = [:]
    private var standaloneCloneDuplicateAllocatedSizeByOwner: [String: Int64] = [:]

    nonisolated func duplicateAllocatedSizeByOwner(
        cancellationCheck: () throws -> Void
    ) rethrows -> [String: Int64] {
        var corrections = hardLinkDuplicateAllocatedSizeByOwner
        corrections.reserveCapacity(corrections.count + standaloneCloneDuplicateAllocatedSizeByOwner.count)
        for (offset, correction) in standaloneCloneDuplicateAllocatedSizeByOwner.enumerated() {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let (ownerNodeID, allocatedSize) = correction
            corrections[ownerNodeID] = ScanIntegerMath.addingClamped(
                corrections[ownerNodeID, default: 0],
                allocatedSize
            )
        }
        var hardLinkCloneWinnerByIdentity: [CloneIdentity: CloneWinner] = [:]

        for (offset, claim) in hardLinkWinnerByIdentity.values.enumerated() {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            guard let cloneIdentity = claim.cloneIdentity,
                  claim.cloneAllocatedSize > 0 else {
                continue
            }
            if hardLinkCloneWinnerByIdentity[cloneIdentity] == nil,
               let standaloneWinner = standaloneCloneWinnerByIdentity[cloneIdentity] {
                hardLinkCloneWinnerByIdentity[cloneIdentity] = standaloneWinner
            }
            Self.recordCloneCorrection(
                identity: cloneIdentity,
                winner: CloneWinner(
                    ownerNodeID: claim.ownerNodeID,
                    path: claim.path,
                    cloneAllocatedSize: claim.cloneAllocatedSize
                ),
                winnerByIdentity: &hardLinkCloneWinnerByIdentity,
                corrections: &corrections
            )
        }
        return corrections
    }

    nonisolated var isEmpty: Bool {
        hardLinkWinnerByIdentity.isEmpty && standaloneCloneWinnerByIdentity.isEmpty
    }

    /// The claims that still compete with those of other accumulators.
    var competingClaims: [SharedAllocationClaim] {
        Array(hardLinkWinnerByIdentity.values)
            + standaloneCloneWinnerByIdentity.keys.compactMap(standaloneCloneClaim)
    }

    func hardLinkClaim(for identity: FileIdentity) -> SharedAllocationClaim? {
        hardLinkWinnerByIdentity[identity]
    }

    func standaloneCloneClaim(for identity: CloneIdentity) -> SharedAllocationClaim? {
        standaloneCloneWinnerByIdentity[identity].map { winner in
            SharedAllocationClaim(
                hardLinkIdentity: nil,
                cloneIdentity: identity,
                ownerNodeID: winner.ownerNodeID,
                path: winner.path,
                allocatedSize: winner.cloneAllocatedSize,
                cloneAllocatedSize: winner.cloneAllocatedSize
            )
        }
    }

    /// What the claims in here already have in common with each other.
    func internalDuplicateAllocatedSize(ofOwner ownerNodeID: String) -> Int64 {
        ScanIntegerMath.addingClamped(
            hardLinkDuplicateAllocatedSizeByOwner[ownerNodeID, default: 0],
            standaloneCloneDuplicateAllocatedSizeByOwner[ownerNodeID, default: 0]
        )
    }

    nonisolated var cloneIdentities: Set<CloneIdentity> {
        Set(standaloneCloneWinnerByIdentity.keys).union(hardLinkWinnerByIdentity.values.lazy.compactMap(\.cloneIdentity))
    }

    nonisolated mutating func recordSummarizedMember(_ claim: SharedAllocationClaim) {
        hasSummarizedMembers = true
        if let identity = claim.hardLinkIdentity {
            summarizedHardLinks[identity, default: HardLinkPaths(linkCount: 0)]
                .add(HardLinkPaths(linkCount: claim.linkCount, knownPathCount: 1))
        }
        record(claim)
    }

    nonisolated mutating func mergeSummaryPartial(_ other: Self) {
        hasSummarizedMembers = hasSummarizedMembers || other.hasSummarizedMembers
        summarizedHardLinks.merge(other.summarizedHardLinks) { paths, others in
            var paths = paths
            paths.add(others)
            return paths
        }
        merge(other)
    }

    nonisolated mutating func record(_ claim: SharedAllocationClaim) {
        guard claim.allocatedSize > 0 else { return }

        if let hardLinkIdentity = claim.hardLinkIdentity {
            recordHardLink(claim, identity: hardLinkIdentity)
        } else if let cloneIdentity = claim.cloneIdentity,
                  claim.cloneAllocatedSize > 0 {
            Self.recordCloneCorrection(
                identity: cloneIdentity,
                winner: CloneWinner(
                    ownerNodeID: claim.ownerNodeID,
                    path: claim.path,
                    cloneAllocatedSize: claim.cloneAllocatedSize
                ),
                winnerByIdentity: &standaloneCloneWinnerByIdentity,
                corrections: &standaloneCloneDuplicateAllocatedSizeByOwner
            )
        }
    }

    /// Merges disjoint package-local state without reconstructing discarded claims.
    nonisolated mutating func merge(_ other: Self) {
        for (ownerNodeID, allocatedSize) in other.hardLinkDuplicateAllocatedSizeByOwner {
            hardLinkDuplicateAllocatedSizeByOwner[ownerNodeID] = ScanIntegerMath.addingClamped(
                hardLinkDuplicateAllocatedSizeByOwner[ownerNodeID, default: 0],
                allocatedSize
            )
        }
        for (ownerNodeID, allocatedSize) in other.standaloneCloneDuplicateAllocatedSizeByOwner {
            standaloneCloneDuplicateAllocatedSizeByOwner[ownerNodeID] = ScanIntegerMath.addingClamped(
                standaloneCloneDuplicateAllocatedSizeByOwner[ownerNodeID, default: 0],
                allocatedSize
            )
        }
        for winner in other.hardLinkWinnerByIdentity.values {
            record(winner)
        }
        for (identity, winner) in other.standaloneCloneWinnerByIdentity {
            Self.recordCloneCorrection(
                identity: identity,
                winner: winner,
                winnerByIdentity: &standaloneCloneWinnerByIdentity,
                corrections: &standaloneCloneDuplicateAllocatedSizeByOwner
            )
        }
    }

    private nonisolated mutating func recordHardLink(_ claim: SharedAllocationClaim, identity: FileIdentity) {
        guard let currentWinner = hardLinkWinnerByIdentity[identity] else {
            hardLinkWinnerByIdentity[identity] = claim
            return
        }

        if SharedAllocationClaim.precedes(claim, currentWinner) {
            addHardLinkDuplicate(currentWinner)
            hardLinkWinnerByIdentity[identity] = claim
        } else {
            addHardLinkDuplicate(claim)
        }
    }

    private nonisolated static func recordCloneCorrection(
        identity: CloneIdentity,
        winner: CloneWinner,
        winnerByIdentity: inout [CloneIdentity: CloneWinner],
        corrections: inout [String: Int64]
    ) {
        guard let currentWinner = winnerByIdentity[identity] else {
            winnerByIdentity[identity] = winner
            return
        }

        if precedes(winner, currentWinner) {
            corrections[currentWinner.ownerNodeID] = ScanIntegerMath.addingClamped(
                corrections[currentWinner.ownerNodeID, default: 0],
                currentWinner.cloneAllocatedSize
            )
            winnerByIdentity[identity] = winner
        } else {
            corrections[winner.ownerNodeID] = ScanIntegerMath.addingClamped(
                corrections[winner.ownerNodeID, default: 0],
                winner.cloneAllocatedSize
            )
        }
    }

    private nonisolated static func precedes(_ lhs: CloneWinner, _ rhs: CloneWinner) -> Bool {
        if lhs.path == rhs.path {
            return lhs.ownerNodeID < rhs.ownerNodeID
        }
        return lhs.path < rhs.path
    }

    private nonisolated mutating func addHardLinkDuplicate(_ claim: SharedAllocationClaim) {
        hardLinkDuplicateAllocatedSizeByOwner[claim.ownerNodeID] = ScanIntegerMath.addingClamped(
            hardLinkDuplicateAllocatedSizeByOwner[claim.ownerNodeID, default: 0],
            claim.allocatedSize
        )
    }
}
