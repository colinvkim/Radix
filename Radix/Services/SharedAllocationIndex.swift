import Foundation
import os

/// Finds the nodes of a tree that share storage with others, so that a change needs to
/// look only at the files it affects.
///
/// It is made on first use from the arrays of a tree. The trees that later updates
/// derive from it keep using it.
nonisolated final class SharedAllocationIndex: Sendable {
    /// The hash of an identity and a node that has it. Different identities can have the
    /// same hash, and one node can have several identities.
    typealias Entry = UInt64

    private let entries = OSAllocatedUnfairLock<[Entry]?>(initialState: nil)

    static func key(of hardLink: FileIdentity) -> UInt32 { key(ofHash: hardLink.hashValue) }
    static func key(of clone: CloneIdentity) -> UInt32 { key(ofHash: clone.hashValue) }

    /// Adds the entries for one node.
    static func append(
        _ node: UnsafePointer<FileNodeRecord>,
        at index: FileTreeNodeIndex,
        summary: @autoclosure () -> SharedAllocationDeduplicator.Summary?,
        to entries: inout [Entry]
    ) {
        func append(_ key: UInt32) { entries.append(Entry(key) << 32 | Entry(index.rawValue)) }
        if node.isDirectory {
            // Many files in the folder can be clones of the same one. Finding the folder once
            // finds all of them.
            var keys = Set<UInt32>()
            for claim in summary()?.claims.competingClaims ?? [] {
                if let hardLink = claim.hardLinkIdentity { keys.insert(key(of: hardLink)) }
                if let clone = claim.cloneIdentity { keys.insert(key(of: clone)) }
            }
            keys.forEach(append)
        } else {
            if node.pointee.linkCount > 1, let hardLink = node.fileIdentity { append(key(of: hardLink)) }
            if let clone = node.cloneIdentity { append(key(of: clone)) }
        }
    }

    static func node(of entry: Entry) -> FileTreeNodeIndex {
        FileTreeNodeIndex(rawValue: UInt32(truncatingIfNeeded: entry))
    }

    static func key(of entry: Entry) -> UInt32 { UInt32(truncatingIfNeeded: entry >> 32) }

    /// All entries in the order of their keys.
    func sortedEntries(of tree: FileTreeStore) throws -> [Entry] {
        if let known = entries.withLock({ $0 }) { return known }
        let cancellation = ParallelCancellation()
        let summaries = tree.summarizedAllocations
        var result = try ParallelWork.mapRanges(of: tree.nodeIndexUpperBound, cancellation: cancellation) { range in
            var entries: [Entry] = []
            for offset in range {
                let index = FileTreeNodeIndex(rawValue: UInt32(offset))
                tree.withNode(at: index) { node in
                    Self.append(node, at: index, summary: summaries[node.id], to: &entries)
                }
            }
            return entries
        }.flatMap(\.self)
        try ParallelWork.sort(&result, cancellation: cancellation, by: <)
        let sorted = result
        entries.withLock { $0 = sorted }
        return result
    }

    private static func key(ofHash hash: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: hash)
    }
}

/// The storage that a node may share with others.
nonisolated enum SharedAllocationClaims: Equatable, Sendable {
    case file(SharedAllocationClaim)
    /// Those of the files inside a folder that the tree shows without its contents.
    case folder(SharedAllocationDeduplicator.Summary)

    init?(of node: UnsafePointer<FileNodeRecord>, in summaries: [String: SharedAllocationDeduplicator.Summary]) {
        if node.isDirectory {
            guard !summaries.isEmpty, let summary = summaries[node.id] else { return nil }
            self = .folder(summary)
        } else {
            guard node.pointee.linkCount > 1 || node.cloneIdentity != nil else { return nil }
            self.init(of: node.pointee, summary: nil)
        }
    }

    init?(of node: FileNodeRecord, summary: SharedAllocationDeduplicator.Summary?) {
        if node.isDirectory {
            guard let summary else { return nil }
            self = .folder(summary)
        } else {
            guard let claim = SharedAllocationDeduplicator.claim(for: node) else { return nil }
            self = .file(claim)
        }
    }

    /// The claims that compete with those of other nodes.
    var competing: [SharedAllocationClaim] {
        switch self {
        case .file(let claim): [claim]
        case .folder(let summary): summary.claims.competingClaims
        }
    }
}

/// Assigns shared storage again after a change. The result is the same as that of
/// `SharedAllocationDeduplicator.Rebalancer`, which looks at all files.
nonisolated struct SharedAllocationUpdate {
    private struct RemovedNode {
        let claims: SharedAllocationClaims
        let unduplicatedAllocatedSize: Int64
        let allocatedSize: Int64
    }

    private var removedNodes: [String: RemovedNode] = [:]
    private(set) var addedNodes: [(index: FileTreeNodeIndex, claims: SharedAllocationClaims)] = []

    var hasRemovedNodes: Bool { !removedNodes.isEmpty }

    mutating func remove(_ node: UnsafePointer<FileNodeRecord>, _ claims: SharedAllocationClaims) {
        removedNodes[node.id] = RemovedNode(
            claims: claims,
            unduplicatedAllocatedSize: node.pointee.unduplicatedAllocatedSize,
            allocatedSize: node.pointee.allocatedSize
        )
    }

    mutating func add(_ claims: SharedAllocationClaims, at index: FileTreeNodeIndex) {
        addedNodes.append((index, claims))
    }

    /// The nodes whose size changes. `summaries` are those of the updated tree.
    func allocatedSizeReplacements(
        in tree: borrowing FileTreeOverlay,
        summaries: [String: SharedAllocationDeduplicator.Summary],
        index: SharedAllocationIndex,
        cancellationCheck: () throws -> Void
    ) throws -> [(nodeIndex: FileTreeNodeIndex, allocatedSize: Int64)] {
        var allocatedSizes: [FileTreeNodeIndex: Int64] = [:]
        var changedClaims: [SharedAllocationClaim] = []
        var removedNodes = removedNodes
        for (index, claims) in addedNodes {
            let (id, size) = tree.withRecord(at: index) { ($0.id, $0.pointee.unduplicatedAllocatedSize) }
            // Most files of a folder that was read again are the same as before.
            if let previous = removedNodes[id], previous.unduplicatedAllocatedSize == size, previous.claims == claims {
                removedNodes[id] = nil
                allocatedSizes[index] = previous.allocatedSize
            } else {
                changedClaims += claims.competing
            }
        }
        for node in removedNodes.values { changedClaims += node.claims.competing }

        if !changedClaims.isEmpty {
            var owners = SharedAllocationOwners(
                summaries: summaries,
                entries: try index.sortedEntries(of: tree.base),
                addedEntries: tree.addedSharedAllocations
            )
            for index in owners.nodesSharing(changedClaims, in: tree) {
                try cancellationCheck()
                allocatedSizes[index] = owners.allocatedSize(at: index, in: tree)
            }
        }
        return allocatedSizes.compactMap { index, allocatedSize in
            tree.withRecord(at: index) { $0.pointee.allocatedSize } == allocatedSize ? nil : (index, allocatedSize)
        }
    }
}

/// Decides for which of the nodes that share storage it counts.
private nonisolated struct SharedAllocationOwners {
    private let summaries: [String: SharedAllocationDeduplicator.Summary]
    private let entries: [SharedAllocationIndex.Entry]
    private let addedNodes: [UInt32: [FileTreeNodeIndex]]
    private var hardLinkOwners: [FileIdentity: SharedAllocationClaim] = [:]
    private var cloneOwners: [CloneIdentity: SharedAllocationClaim?] = [:]
    /// The linked files inside a folder, by the clones they are.
    private var hardLinkedClones: [FileTreeNodeIndex: [CloneIdentity: [SharedAllocationClaim]]] = [:]

    init(
        summaries: [String: SharedAllocationDeduplicator.Summary],
        entries: [SharedAllocationIndex.Entry],
        addedEntries: [SharedAllocationIndex.Entry]
    ) {
        self.summaries = summaries
        self.entries = entries
        addedNodes = Dictionary(grouping: addedEntries, by: SharedAllocationIndex.key)
            .mapValues { $0.map(SharedAllocationIndex.node) }
    }

    /// Nodes whose size can depend on one of the claims.
    func nodesSharing(
        _ claims: [SharedAllocationClaim],
        in tree: borrowing FileTreeOverlay
    ) -> Set<FileTreeNodeIndex> {
        var result = Set<FileTreeNodeIndex>()
        var clones = Set(claims.compactMap(\.cloneIdentity))
        for hardLink in Set(claims.compactMap(\.hardLinkIdentity)) {
            for index in nodes(for: SharedAllocationIndex.key(of: hardLink), in: tree) {
                result.insert(index)
                // Another path can now stand for the file among its clones.
                if let clone = claim(of: hardLink, at: index, in: tree)?.cloneIdentity { clones.insert(clone) }
            }
        }
        for clone in clones { result.formUnion(nodes(for: SharedAllocationIndex.key(of: clone), in: tree)) }
        return result
    }

    mutating func allocatedSize(
        at index: FileTreeNodeIndex,
        in tree: borrowing FileTreeOverlay
    ) -> Int64? {
        guard let claims = claims(at: index, in: tree) else { return nil }
        let (id, size) = tree.withRecord(at: index) { ($0.id, $0.pointee.unduplicatedAllocatedSize) }
        var duplicateSize: Int64 = 0
        var minimumSize: Int64 = 0
        if case .folder(let summary) = claims {
            duplicateSize = summary.claims.internalDuplicateAllocatedSize(ofOwner: id)
            minimumSize = summary.minimumAllocatedSize
        }
        for claim in claims.competing {
            duplicateSize = ScanIntegerMath.addingClamped(duplicateSize, duplicateAllocatedSize(of: claim, in: tree))
        }
        return max(minimumSize, size - duplicateSize)
    }

    private mutating func duplicateAllocatedSize(
        of claim: SharedAllocationClaim,
        in tree: borrowing FileTreeOverlay
    ) -> Int64 {
        guard claim.allocatedSize > 0 else { return 0 }
        if let hardLink = claim.hardLinkIdentity, !claim.isSamePath(as: owner(of: hardLink, in: tree)) {
            return claim.allocatedSize
        }
        if let clone = claim.cloneIdentity, claim.cloneAllocatedSize > 0, !claim.isSamePath(as: owner(of: clone, in: tree)) {
            return claim.cloneAllocatedSize
        }
        return 0
    }

    private mutating func owner(
        of hardLink: FileIdentity,
        in tree: borrowing FileTreeOverlay
    ) -> SharedAllocationClaim? {
        if let known = hardLinkOwners[hardLink] { return known }
        let owner = nodes(for: SharedAllocationIndex.key(of: hardLink), in: tree)
            .compactMap { claim(of: hardLink, at: $0, in: tree) }
            .filter { $0.allocatedSize > 0 }
            .min(by: SharedAllocationClaim.precedes)
        hardLinkOwners[hardLink] = owner
        return owner
    }

    private mutating func owner(
        of clone: CloneIdentity,
        in tree: borrowing FileTreeOverlay
    ) -> SharedAllocationClaim? {
        if let known = cloneOwners[clone] { return known }
        var candidates: [SharedAllocationClaim] = []
        for index in nodes(for: SharedAllocationIndex.key(of: clone), in: tree) {
            let clones = switch claims(at: index, in: tree) {
            case .file(let claim): claim.cloneIdentity == clone ? [claim] : []
            case .folder(let summary):
                [summary.claims.standaloneCloneClaim(for: clone)].compactMap(\.self)
                    + hardLinks(in: summary, at: index, clonedAs: clone)
            case nil: [SharedAllocationClaim]()
            }
            for claim in clones where claim.allocatedSize > 0 && claim.cloneAllocatedSize > 0 {
                // One path of a linked file stands for all of them.
                if let hardLink = claim.hardLinkIdentity, !claim.isSamePath(as: owner(of: hardLink, in: tree)) { continue }
                candidates.append(claim)
            }
        }
        let owner = candidates.min(by: SharedAllocationClaim.precedes)
        cloneOwners[clone] = .some(owner)
        return owner
    }

    private mutating func hardLinks(
        in summary: SharedAllocationDeduplicator.Summary,
        at index: FileTreeNodeIndex,
        clonedAs clone: CloneIdentity
    ) -> [SharedAllocationClaim] {
        if hardLinkedClones[index] == nil {
            hardLinkedClones[index] = summary.claims.competingClaims.reduce(into: [:]) { result, claim in
                if claim.hardLinkIdentity != nil, let clone = claim.cloneIdentity { result[clone, default: []].append(claim) }
            }
        }
        return hardLinkedClones[index]?[clone] ?? []
    }

    private func claim(
        of hardLink: FileIdentity,
        at index: FileTreeNodeIndex,
        in tree: borrowing FileTreeOverlay
    ) -> SharedAllocationClaim? {
        switch claims(at: index, in: tree) {
        case .file(let claim): claim.hardLinkIdentity == hardLink ? claim : nil
        case .folder(let summary): summary.claims.hardLinkClaim(for: hardLink)
        case nil: nil
        }
    }

    private func claims(
        at index: FileTreeNodeIndex,
        in tree: borrowing FileTreeOverlay
    ) -> SharedAllocationClaims? {
        tree.withRecord(at: index) { SharedAllocationClaims(of: $0, in: summaries) }
    }

    /// The present nodes with the key, among a few with a different identity.
    private func nodes(for key: UInt32, in tree: borrowing FileTreeOverlay) -> [FileTreeNodeIndex] {
        let start = entries.partitioningIndex { SharedAllocationIndex.key(of: $0) >= key }
        let nodes = entries[start...].prefix { SharedAllocationIndex.key(of: $0) == key }
            .map(SharedAllocationIndex.node)
        return (nodes + (addedNodes[key] ?? [])).filter { !tree.isRemoved($0) }
    }
}
