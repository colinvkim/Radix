import Foundation

/// Pairs the nodes of two snapshots by their path below the scan root, and moves
/// blocks shared by hard links and clones to the same owner in both, so that a
/// scan that merely credited another link first does not look like a change.
///
/// Everything here is keyed by node index. Paths of a large scan cost far more to
/// build and hash than the comparison itself, so only results turn into strings.
nonisolated struct ScanComparisonMatch: Sendable {
    /// Paths found only in the earlier or later snapshot.
    let removed: [FileTreeNodeIndex]
    let added: [FileTreeNodeIndex]
    /// Pairs whose allocated size differs once shared blocks have the same owner.
    let resized: [(before: FileTreeNodeIndex, after: FileTreeNodeIndex)]

    private let beforeSizes: [Int64]
    private let afterSizes: [Int64]

    func beforeAllocatedSize(at index: FileTreeNodeIndex) -> Int64 { beforeSizes[Int(index.rawValue)] }
    func afterAllocatedSize(at index: FileTreeNodeIndex) -> Int64 { afterSizes[Int(index.rawValue)] }

    init(before: FileTreeStore, after: FileTreeStore) async throws {
        let cancellation = ParallelCancellation()
        self = try await withTaskCancellationHandler {
            try Self(before: before, after: after, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private init(before: FileTreeStore, after: FileTreeStore, cancellation: ParallelCancellation) throws {
        var (beforeSide, afterSide) = try Side.matched(before, after, cancellation: cancellation)
        try Self.settleSharedAllocations(&beforeSide, &afterSide, cancellation: cancellation)

        var resized: [(before: FileTreeNodeIndex, after: FileTreeNodeIndex)] = []
        for (position, index) in beforeSide.order.enumerated() {
            if position.isMultiple(of: 65_536) { try cancellation.check() }
            guard let counterpart = beforeSide.counterpart(of: index),
                  beforeSide.size(of: index) != afterSide.size(of: counterpart) else { continue }
            resized.append((index, counterpart))
        }
        self.removed = beforeSide.unmatched
        self.added = afterSide.unmatched
        self.resized = resized
        self.beforeSizes = beforeSide.sizes
        self.afterSizes = afterSide.sizes
    }
}

// MARK: - Matching

private nonisolated struct CloneMember: Sendable {
    let index: FileTreeNodeIndex
    let identity: CloneIdentity
}

private nonisolated struct Side {
    private static let noNode = UInt32.max
    private static let unresolved = UInt32.max - 1
    private static let nodeCountPerChunk = 16_384

    let store: FileTreeStore
    let order: [FileTreeNodeIndex]
    /// Offsets in the other tree, by node offset in this one.
    private(set) var counterparts: [UInt32]
    private(set) var sizes: [Int64]
    /// Comparable nodes the other tree lacks, in traversal order.
    private(set) var unmatched: [FileTreeNodeIndex] = []
    private(set) var hardLinkIdentities = Set<FileIdentity>()
    private(set) var cloneMembers: [CloneMember] = []
    private var pathParents: [UInt32] = []

    private struct Chunk: Sendable {
        var unmatched: [FileTreeNodeIndex] = []
        var hardLinkIdentities = Set<FileIdentity>()
        var cloneMembers: [CloneMember] = []

        mutating func include(_ node: UnsafePointer<FileNodeRecord>, at index: FileTreeNodeIndex) {
            guard node.isRealFile else { return }
            if node.pointee.linkCount > 1, let identity = node.fileIdentity {
                hardLinkIdentities.insert(identity)
            }
            if let identity = node.cloneIdentity {
                cloneMembers.append(CloneMember(index: index, identity: identity))
            }
        }
    }

    private init(store: FileTreeStore) {
        self.store = store
        self.order = store.indexedNodeIndices()
        self.counterparts = Array(repeating: Self.noNode, count: store.nodeIndexUpperBound)
        self.sizes = Array(repeating: 0, count: store.nodeIndexUpperBound)
    }

    static func matched(
        _ before: FileTreeStore,
        _ after: FileTreeStore,
        cancellation: ParallelCancellation
    ) throws -> (before: Side, after: Side) {
        var beforeSide = Side(store: before)
        var afterSide = Side(store: after)
        let sharesRoot = before.rootID == after.rootID

        // An ID occurs once per tree, so no two iterations write the same slot.
        try beforeSide.scan(counterpartsOfOther: &afterSide.counterparts, cancellation: cancellation) {
            node, expected in
            // Unchanged stretches of two trees usually sit in the same order, and
            // comparing one ID is much cheaper than hashing it.
            var movedID: String?
            if !sharesRoot {
                guard let path = ScanComparisonService.relativePath(for: node.id, rootID: before.rootID) else {
                    return nil
                }
                movedID = ScanComparisonService.nodeID(for: path, rootID: after.rootID)
            }
            let match: FileTreeNodeIndex
            if let expected, after.withNode(at: expected, { other in
                movedID.map(other.hasID) ?? other.hasSameID(as: node)
            }) == true {
                match = expected
            } else if let found = after.nodeIndex(id: movedID ?? node.id) {
                match = found
            } else {
                return nil
            }
            return after.withNode(at: match, \.pointee.isSynthetic) == false ? match : nil
        }
        try afterSide.scan(cancellation: cancellation)
        return (beforeSide, afterSide)
    }

    /// Finds each comparable node's counterpart and gathers what later steps need.
    private mutating func scan(
        counterpartsOfOther: inout [UInt32],
        cancellation: ParallelCancellation,
        match: @Sendable (_ node: UnsafePointer<FileNodeRecord>, _ expected: FileTreeNodeIndex?) -> FileTreeNodeIndex?
    ) throws {
        let (store, order, rootID) = (store, order, store.rootID)
        let chunks = try counterparts.withUnsafeMutableBufferPointer { counterparts in
            try counterpartsOfOther.withUnsafeMutableBufferPointer { others in
                try sizes.withUnsafeMutableBufferPointer { sizes in
                    nonisolated(unsafe) let (counterparts, others, sizes) = (counterparts, others, sizes)
                    return try Self.mapChunks(of: order, cancellation: cancellation) { indices in
                        var chunk = Chunk()
                        var expected: FileTreeNodeIndex?
                        for index in indices {
                            store.withNode(at: index) { node in
                                sizes[Int(index.rawValue)] = node.pointee.allocatedSize
                                guard Self.isComparable(node, rootID: rootID) else { return }
                                chunk.include(node, at: index)
                                guard let counterpart = match(node, expected) else {
                                    chunk.unmatched.append(index)
                                    return
                                }
                                counterparts[Int(index.rawValue)] = counterpart.rawValue
                                others[Int(counterpart.rawValue)] = index.rawValue
                                expected = FileTreeNodeIndex(rawValue: counterpart.rawValue + 1)
                            }
                        }
                        return chunk
                    }
                }
            }
        }
        merge(chunks)
    }

    /// Scans the tree whose counterparts the other tree's scan already filled in.
    private mutating func scan(cancellation: ParallelCancellation) throws {
        let (store, order, counterparts, rootID) = (store, order, counterparts, store.rootID)
        let chunks = try sizes.withUnsafeMutableBufferPointer { sizes in
            nonisolated(unsafe) let sizes = sizes
            return try Self.mapChunks(of: order, cancellation: cancellation) { indices in
                var chunk = Chunk()
                for index in indices {
                    store.withNode(at: index) { node in
                        sizes[Int(index.rawValue)] = node.pointee.allocatedSize
                        guard Self.isComparable(node, rootID: rootID) else { return }
                        chunk.include(node, at: index)
                        if counterparts[Int(index.rawValue)] == Self.noNode {
                            chunk.unmatched.append(index)
                        }
                    }
                }
                return chunk
            }
        }
        merge(chunks)
    }

    private mutating func merge(_ chunks: [Chunk]) {
        unmatched = chunks.flatMap(\.unmatched)
        cloneMembers = chunks.flatMap(\.cloneMembers)
        for chunk in chunks { hardLinkIdentities.formUnion(chunk.hardLinkIdentities) }
    }

    private static func isComparable(_ node: UnsafePointer<FileNodeRecord>, rootID: String) -> Bool {
        guard !node.pointee.isSynthetic else { return false }
        if let parentID = node.sharedParentID,
           parentID == rootID || ScanComparisonService.isBelowRoot(parentID, rootID: rootID) {
            return true
        }
        return ScanComparisonService.isBelowRoot(node.id, rootID: rootID)
    }

    private static func mapChunks<Value: Sendable>(
        of indices: [FileTreeNodeIndex],
        cancellation: ParallelCancellation,
        _ body: @Sendable (ArraySlice<FileTreeNodeIndex>) throws -> Value
    ) throws -> [Value] {
        try ParallelWork.map(
            count: (indices.count + nodeCountPerChunk - 1) / nodeCountPerChunk, cancellation: cancellation
        ) { chunk in
            let start = chunk * nodeCountPerChunk
            return try body(indices[start..<min(start + nodeCountPerChunk, indices.count)])
        }
    }

    // MARK: Lookups

    /// Every index held by a side comes from its own tree.
    @inline(__always)
    func node<Value>(_ index: FileTreeNodeIndex, _ body: (UnsafePointer<FileNodeRecord>) -> Value) -> Value {
        store.withNode(at: index, body)!
    }

    func counterpart(of index: FileTreeNodeIndex) -> FileTreeNodeIndex? {
        let offset = counterparts[Int(index.rawValue)]
        return offset == Self.noNode ? nil : FileTreeNodeIndex(rawValue: offset)
    }

    func size(of index: FileTreeNodeIndex) -> Int64 {
        sizes[Int(index.rawValue)]
    }

    /// The first path in sort order. Every candidate shares the root prefix, so
    /// comparing IDs orders relative paths.
    func firstByPath(_ indices: some Sequence<FileTreeNodeIndex>) -> FileTreeNodeIndex? {
        var first: (index: FileTreeNodeIndex, id: String)?
        for index in indices {
            let id = node(index, \.id)
            if first.map({ id < $0.id }) ?? true { first = (index, id) }
        }
        return first?.index
    }

    /// Returns every comparable real file whose identity is in `identities`.
    func realFiles(
        withIdentityIn identities: Set<FileIdentity>,
        cancellation: ParallelCancellation
    ) throws -> [FileIdentity: [FileTreeNodeIndex]] {
        guard !identities.isEmpty else { return [:] }
        let (store, rootID, filter) = (store, store.rootID, FileIdentityFilter(identities))
        let chunks = try Self.mapChunks(of: order, cancellation: cancellation) { indices in
            indices.compactMap { index -> (FileIdentity, FileTreeNodeIndex)? in
                store.withNode(at: index) { node in
                    guard node.isRealFile, filter.mayContain(node.fileIdentity),
                          let identity = node.fileIdentity, identities.contains(identity),
                          Self.isComparable(node, rootID: rootID) else { return nil }
                    return (identity, index)
                } ?? nil
            }
        }
        var files: [FileIdentity: [FileTreeNodeIndex]] = [:]
        for (identity, index) in chunks.joined() {
            files[identity, default: []].append(index)
        }
        return files
    }

    // MARK: Moving shared blocks

    /// Replaces the sizes of one ownership group, unless that would change its
    /// total. Then an opaque or out-of-scope owner holds the difference, and
    /// comparison metadata cannot tell which.
    mutating func settle(_ claims: [(index: FileTreeNodeIndex, size: Int64)]) {
        var netAdjustment: Int64 = 0
        for claim in claims {
            let (next, overflow) = netAdjustment.addingReportingOverflow(claim.size - size(of: claim.index))
            guard !overflow else { return }
            netAdjustment = next
        }
        guard netAdjustment == 0 else { return }

        for claim in claims {
            let adjustment = claim.size - size(of: claim.index)
            guard adjustment != 0 else { continue }
            sizes[Int(claim.index.rawValue)] = claim.size
            var cursor = claim.index
            while let parent = pathParent(of: cursor) {
                let offset = Int(parent.rawValue)
                sizes[offset] = ScanIntegerMath.saturatingAdd(sizes[offset], adjustment)
                cursor = parent
            }
        }
    }

    /// The nearest comparable node whose path contains `index`, excluding the
    /// root. This is the tree parent except around explicitly located nodes.
    private mutating func pathParent(of index: FileTreeNodeIndex) -> FileTreeNodeIndex? {
        if pathParents.isEmpty {
            pathParents = Array(repeating: Self.unresolved, count: sizes.count)
        }
        let offset = Int(index.rawValue)
        if pathParents[offset] == Self.unresolved {
            pathParents[offset] = resolvePathParent(of: index)?.rawValue ?? Self.noNode
        }
        return pathParents[offset] == Self.noNode ? nil : FileTreeNodeIndex(rawValue: pathParents[offset])
    }

    private func resolvePathParent(of index: FileTreeNodeIndex) -> FileTreeNodeIndex? {
        var path = Substring(node(index, \.id))
        while let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) {
            path = path[..<slash]
            guard ScanComparisonService.isBelowRoot(path, rootID: store.rootID) else { return nil }
            if let treeParent = store.parentIndex(of: index),
               node(treeParent, { !$0.pointee.isSynthetic && $0.id == path }) {
                return treeParent
            }
            if let found = store.nodeIndex(id: String(path)), !node(found, \.pointee.isSynthetic) {
                return found
            }
        }
        return nil
    }
}

// MARK: - Shared allocations

private nonisolated extension ScanComparisonMatch {
    typealias HardLinkOwners = [FileIdentity: FileTreeNodeIndex]

    static func settleSharedAllocations(
        _ before: inout Side,
        _ after: inout Side,
        cancellation: ParallelCancellation
    ) throws {
        // Clones build on the owners and sizes that hard links leave behind.
        let owners = try settleHardLinks(&before, &after, cancellation: cancellation)
        try settleClones(&before, &after, owners: owners, cancellation: cancellation)
    }

    static func settleHardLinks(
        _ before: inout Side,
        _ after: inout Side,
        cancellation: ParallelCancellation
    ) throws -> (before: HardLinkOwners, after: HardLinkOwners) {
        // One snapshot may have only a single link left, which then still counts
        // as a member because the other snapshot names its identity.
        let identities = before.hardLinkIdentities.union(after.hardLinkIdentities)
        let beforeGroups = try before.realFiles(withIdentityIn: identities, cancellation: cancellation)
        let afterGroups = try after.realFiles(withIdentityIn: identities, cancellation: cancellation)
        var owners: (before: HardLinkOwners, after: HardLinkOwners) = ([:], [:])

        for identity in identities {
            try cancellation.check()
            let beforeGroup = beforeGroups[identity] ?? []
            let afterGroup = afterGroups[identity] ?? []
            let afterMembers = NodeGroup(afterGroup[...])
            let shared = beforeGroup.filter { before.counterpart(of: $0).map(afterMembers.contains) ?? false }
            let sharedOwner = before.firstByPath(shared)
            if let owner = sharedOwner ?? before.firstByPath(beforeGroup) {
                owners.before[identity] = owner
                settleHardLinkGroup(beforeGroup, owner: owner, in: &before)
            }
            if let owner = sharedOwner.flatMap(before.counterpart) ?? after.firstByPath(afterGroup) {
                owners.after[identity] = owner
                settleHardLinkGroup(afterGroup, owner: owner, in: &after)
            }
        }
        return owners
    }

    static func settleHardLinkGroup(_ group: [FileTreeNodeIndex], owner: FileTreeNodeIndex, in side: inout Side) {
        let groupSize = group.map { side.node($0, \.pointee.unduplicatedAllocatedSize) }.max() ?? 0
        side.settle(group.map { ($0, $0 == owner ? groupSize : 0) })
    }

    static func settleClones(
        _ before: inout Side,
        _ after: inout Side,
        owners: (before: HardLinkOwners, after: HardLinkOwners),
        cancellation: ParallelCancellation
    ) throws {
        guard !before.cloneMembers.isEmpty || !after.cloneMembers.isEmpty else { return }
        let groups = CloneGroups(before: before, after: after, owners: owners)

        // Clone metadata disappears when only one full-clone member remains, so a
        // group known to one snapshot may still have its last file in the other.
        let beforeFiles = try before.realFiles(
            withIdentityIn: groups.identities(of: groups.after, missingFrom: groups.before, in: after),
            cancellation: cancellation
        )
        let afterFiles = try after.realFiles(
            withIdentityIn: groups.identities(of: groups.before, missingFrom: groups.after, in: before),
            cancellation: cancellation
        )

        let hasHardLinks = !owners.before.isEmpty || !owners.after.isEmpty
        for group in 0..<groups.count {
            if group.isMultiple(of: 1_024) { try cancellation.check() }
            var beforePaths = groups.before[group]
            var afterPaths = groups.after[group]
            if hasHardLinks {
                // Links of one file share their owner, which must count only once.
                beforePaths = withoutRepeats(beforePaths)
                afterPaths = withoutRepeats(afterPaths)
            }
            if beforePaths.isEmpty {
                beforePaths = remainingMember(
                    of: afterPaths, in: before, other: after, files: beforeFiles, owners: owners.before
                )
            }
            if afterPaths.isEmpty {
                afterPaths = remainingMember(
                    of: beforePaths, in: after, other: before, files: afterFiles, owners: owners.after
                )
            }
            let owner = stableCloneOwner(beforePaths, afterPaths, before: before, after: after)
            if let beforeOwner = owner?.before ?? before.firstByPath(beforePaths) {
                settleCloneGroup(beforePaths, owner: beforeOwner, in: &before)
            }
            if let afterOwner = owner?.after ?? after.firstByPath(afterPaths) {
                settleCloneGroup(afterPaths, owner: afterOwner, in: &after)
            }
        }
    }

    static func withoutRepeats(_ group: ArraySlice<FileTreeNodeIndex>) -> ArraySlice<FileTreeNodeIndex> {
        guard group.count > 1 else { return group }
        if group.count <= 16, group.indices.allSatisfy({ !group[..<$0].contains(group[$0]) }) { return group }
        var seen = Set<FileTreeNodeIndex>()
        return group.filter { seen.insert($0).inserted }[...]
    }

    static func settleCloneGroup(_ group: ArraySlice<FileTreeNodeIndex>, owner: FileTreeNodeIndex, in side: inout Side) {
        side.settle(group.map { index in
            side.node(index) { node in
                let size = node.pointee.unduplicatedAllocatedSize
                return (index, index == owner ? size : max(size - node.pointee.dataAllocatedSize, 0))
            }
        })
    }

    /// Finds the one stable file that outlived a clone group. Several remaining
    /// members may have diverged, so those are not carried forward.
    static func remainingMember(
        of otherPaths: ArraySlice<FileTreeNodeIndex>,
        in side: Side,
        other: Side,
        files: [FileIdentity: [FileTreeNodeIndex]],
        owners: HardLinkOwners
    ) -> ArraySlice<FileTreeNodeIndex> {
        var candidate: FileTreeNodeIndex?
        for otherPath in otherPaths {
            let match: FileTreeNodeIndex?
            if let identity = other.node(otherPath, \.fileIdentity) {
                match = files[identity].flatMap { owners[identity] ?? side.firstByPath($0) }
            } else {
                match = other.counterpart(of: otherPath).flatMap { side.node($0, \.isRealFile) ? $0 : nil }
            }
            guard let match, match != candidate else { continue }
            guard candidate == nil else { return [] }
            candidate = match
        }
        return candidate.map { [$0] } ?? []
    }

    /// Chooses an owner present in both snapshots: the first shared path, or else
    /// the first pair of paths that name the same file.
    static func stableCloneOwner(
        _ beforePaths: ArraySlice<FileTreeNodeIndex>,
        _ afterPaths: ArraySlice<FileTreeNodeIndex>,
        before: Side,
        after: Side
    ) -> (before: FileTreeNodeIndex, after: FileTreeNodeIndex)? {
        guard !beforePaths.isEmpty, !afterPaths.isEmpty else { return nil }
        let afterMembers = NodeGroup(afterPaths)
        let shared = beforePaths.filter { before.counterpart(of: $0).map(afterMembers.contains) ?? false }
        if let owner = before.firstByPath(shared), let counterpart = before.counterpart(of: owner) {
            return (owner, counterpart)
        }
        var afterByIdentity: [FileIdentity: [FileTreeNodeIndex]] = [:]
        for path in afterPaths {
            guard let identity = after.node(path, \.fileIdentity) else { continue }
            afterByIdentity[identity, default: []].append(path)
        }
        let renamed = beforePaths.filter { path in
            before.node(path, \.fileIdentity).map { afterByIdentity[$0] != nil } ?? false
        }
        guard let owner = before.firstByPath(renamed), let identity = before.node(owner, \.fileIdentity),
              let counterpart = after.firstByPath(afterByIdentity[identity] ?? []) else { return nil }
        return (owner, counterpart)
    }
}

/// Clone members of both snapshots by group. A hard-linked member stands for all
/// of its links through their owner.
private nonisolated struct CloneGroups {
    /// Group members back to back, so that many small groups need no arrays of their own.
    struct Members {
        private var starts: [Int]
        private var indices: [FileTreeNodeIndex]

        init(_ indices: [FileTreeNodeIndex], groups: [Int32], groupCount: Int) {
            starts = Array(repeating: 0, count: groupCount + 1)
            for group in groups { starts[Int(group) + 1] += 1 }
            for group in 0..<groupCount { starts[group + 1] += starts[group] }
            var ends = starts
            self.indices = Array(repeating: FileTreeNodeIndex(rawValue: 0), count: indices.count)
            for (index, group) in zip(indices, groups) {
                self.indices[ends[Int(group)]] = index
                ends[Int(group)] += 1
            }
        }

        subscript(group: Int) -> ArraySlice<FileTreeNodeIndex> {
            indices[starts[group]..<starts[group + 1]]
        }
    }

    let count: Int
    let before: Members
    let after: Members

    init(
        before: Side,
        after: Side,
        owners: (before: ScanComparisonMatch.HardLinkOwners, after: ScanComparisonMatch.HardLinkOwners)
    ) {
        var groupByIdentity: [CloneIdentity: Int32] = [:]
        func group(of identity: CloneIdentity) -> Int32 {
            if let group = groupByIdentity[identity] { return group }
            let group = Int32(groupByIdentity.count)
            groupByIdentity[identity] = group
            return group
        }

        let beforeGroups = before.cloneMembers.map { group(of: $0.identity) }
        // Most members stay in their group, which is quicker to confirm than to hash.
        var positions = Array(repeating: Int32(-1), count: before.sizes.count)
        for (position, member) in before.cloneMembers.enumerated() {
            positions[Int(member.index.rawValue)] = Int32(position)
        }
        let afterGroups = after.cloneMembers.map { member in
            if let counterpart = after.counterpart(of: member.index) {
                let position = Int(positions[Int(counterpart.rawValue)])
                if position >= 0, before.cloneMembers[position].identity == member.identity {
                    return beforeGroups[position]
                }
            }
            return group(of: member.identity)
        }

        count = groupByIdentity.count
        self.before = Members(
            Self.representatives(in: before, owners: owners.before), groups: beforeGroups, groupCount: count
        )
        self.after = Members(
            Self.representatives(in: after, owners: owners.after), groups: afterGroups, groupCount: count
        )
    }

    private static func representatives(
        in side: Side,
        owners: ScanComparisonMatch.HardLinkOwners
    ) -> [FileTreeNodeIndex] {
        guard !owners.isEmpty else { return side.cloneMembers.map(\.index) }
        let filter = FileIdentityFilter(owners.keys)
        return side.cloneMembers.map { member in
            side.node(member.index) { node in
                guard filter.mayContain(node.fileIdentity) else { return member.index }
                return node.fileIdentity.flatMap { owners[$0] } ?? member.index
            }
        }
    }

    /// Identities to look for in the snapshot that no longer lists a group.
    func identities(of groups: Members, missingFrom others: Members, in side: Side) -> Set<FileIdentity> {
        var identities = Set<FileIdentity>()
        for group in 0..<count where others[group].isEmpty {
            for index in groups[group] {
                if let identity = side.node(index, \.fileIdentity) { identities.insert(identity) }
            }
        }
        return identities
    }
}

/// Rules out most identities without hashing them, since few files are linked.
private nonisolated struct FileIdentityFilter: Sendable {
    private var words = Array(repeating: UInt64(0), count: 1_024)

    init(_ identities: some Sequence<FileIdentity>) {
        for case .fileSystem(_, let inode, _, _) in identities {
            words[Int(inode >> 6 & 1_023)] |= 1 << (inode & 63)
        }
    }

    @inline(__always)
    func mayContain(_ identity: FileIdentity?) -> Bool {
        switch identity {
        case .fileSystem(_, let inode, _, _): words[Int(inode >> 6 & 1_023)] & 1 << (inode & 63) != 0
        case .resourceIdentifier: true
        case nil: false
        }
    }
}

/// Membership tests for groups that are nearly always tiny.
private nonisolated struct NodeGroup {
    private let indices: ArraySlice<FileTreeNodeIndex>
    private let set: Set<FileTreeNodeIndex>?

    init(_ indices: ArraySlice<FileTreeNodeIndex>) {
        self.indices = indices
        set = indices.count > 16 ? Set(indices) : nil
    }

    func contains(_ index: FileTreeNodeIndex) -> Bool {
        set?.contains(index) ?? indices.contains(index)
    }
}

private nonisolated extension UnsafePointer<FileNodeRecord> {
    var isRealFile: Bool {
        !pointee.isDirectory && !pointee.isSymbolicLink && !pointee.isSynthetic
    }
}
