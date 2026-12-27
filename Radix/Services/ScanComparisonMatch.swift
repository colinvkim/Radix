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

    private let before: Side
    private let after: Side

    func beforeAllocatedSize(at index: FileTreeNodeIndex) -> Int64 { before.size(of: index) }
    func afterAllocatedSize(at index: FileTreeNodeIndex) -> Int64 { after.size(of: index) }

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
        (self.before, self.after) = (beforeSide, afterSide)

        removed = try beforeSide.unmatched(cancellation: cancellation)
        added = try afterSide.unmatched(cancellation: cancellation)
        resized = try Side.mapChunks(of: beforeSide.order, cancellation: cancellation) { [beforeSide, afterSide] indices in
            indices.compactMap { index -> (before: FileTreeNodeIndex, after: FileTreeNodeIndex)? in
                guard let counterpart = beforeSide.counterpart(of: index),
                      beforeSide.size(of: index) != afterSide.size(of: counterpart) else { return nil }
                return (index, counterpart)
            }
        }.flatMap { $0 }
    }

    /// Every node of both snapshots whose path contains that of an added or removed
    /// node, except the root of the scan.
    func parentsOfAddedAndRemoved() -> [(before: FileTreeNodeIndex, after: FileTreeNodeIndex)] {
        var pairs = before.pathAncestors(of: removed).compactMap { index in
            before.counterpart(of: index).map { (before: index, after: $0) }
        }
        let known = Set(pairs.map(\.after))
        for index in after.pathAncestors(of: added) where !known.contains(index) {
            if let counterpart = after.counterpart(of: index) { pairs.append((counterpart, index)) }
        }
        return pairs
    }
}

// MARK: - Matching

private nonisolated struct CloneMember: Sendable {
    let index: FileTreeNodeIndex
    let identity: CloneIdentity
}

private nonisolated struct Side: Sendable {
    private enum Location: UInt8 {
        /// The root, a node outside of it, or a synthetic one, which has no path.
        case notComparable
        /// The path is that of the parent in the tree, a "/", and one more component.
        case belowParent
        case elsewhere
    }

    private static let noNode = UInt32.max
    private static let nodeCountPerChunk = 16_384

    let store: FileTreeStore
    /// Parents before children, and each node followed by everything below it.
    let order: [FileTreeNodeIndex]
    /// By position in `order`, the position after everything below the node.
    private let ends: [UInt32]
    /// By node offset, like the following ones: the position in `order`.
    private let positions: [UInt32]
    private var locations: [Location]
    /// Offsets in the other tree.
    private var counterparts: [UInt32]
    private var sizes: [Int64]
    private(set) var hasNodesElsewhere = false
    private(set) var hardLinkIdentities = Set<FileIdentity>()
    fileprivate var cloneMembers: [CloneMember] = []

    private struct Chunk: Sendable {
        var hasNodesElsewhere = false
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

    private init(store: FileTreeStore, cancellation: ParallelCancellation) throws {
        let order = store.indexedNodeIndices()
        let (positions, ends) = Self.preorder(order, in: store)
        var locations = Array(repeating: Location.notComparable, count: store.nodeIndexUpperBound)
        var sizes = Array(repeating: Int64(0), count: store.nodeIndexUpperBound)

        let chunks = try locations.withUnsafeMutableBufferPointer { locations in
            try sizes.withUnsafeMutableBufferPointer { sizes in
                nonisolated(unsafe) let (locations, sizes) = (locations, sizes)
                return try Self.mapRecords(of: store, order, cancellation: cancellation) { positions, records in
                    var chunk = Chunk()
                    // Every node but the root is the child of one folder.
                    for folder in positions where ends[folder] > folder + 1 {
                        let parentID = records[folder].id
                        let isInScan = !records[folder].pointee.isSynthetic
                            && (parentID == store.rootID
                                || ScanComparisonService.isBelowRoot(parentID, rootID: store.rootID))
                        var child = folder + 1
                        while child < ends[folder] {
                            let (node, index) = (records[child], order[child])
                            child = Int(ends[child])
                            sizes[Int(index.rawValue)] = node.pointee.allocatedSize
                            let location: Location = if node.pointee.isSynthetic {
                                .notComparable
                            } else if isInScan, node.isRightBelow(parentID) {
                                .belowParent
                            } else if ScanComparisonService.isBelowRoot(node.id, rootID: store.rootID) {
                                .elsewhere
                            } else {
                                .notComparable
                            }
                            guard location != .notComparable else { continue }
                            locations[Int(index.rawValue)] = location
                            if location == .elsewhere { chunk.hasNodesElsewhere = true }
                            chunk.include(node, at: index)
                        }
                    }
                    return chunk
                }
            }
        }
        self.store = store
        self.order = order
        self.positions = positions
        self.ends = ends
        self.locations = locations
        self.sizes = sizes
        counterparts = Array(repeating: Self.noNode, count: store.nodeIndexUpperBound)
        cloneMembers = chunks.flatMap(\.cloneMembers)
        for chunk in chunks {
            hasNodesElsewhere = hasNodesElsewhere || chunk.hasNodesElsewhere
            hardLinkIdentities.formUnion(chunk.hardLinkIdentities)
        }
    }

    private static func preorder(
        _ order: [FileTreeNodeIndex],
        in store: FileTreeStore
    ) -> (positions: [UInt32], ends: [UInt32]) {
        var positions = Array(repeating: UInt32(0), count: store.nodeIndexUpperBound)
        for (position, index) in order.enumerated() { positions[Int(index.rawValue)] = UInt32(position) }
        var ends = Array(1..<UInt32(order.count + 1))
        for (position, index) in order.enumerated().reversed() {
            guard let parent = store.parentIndex(of: index) else { continue }
            let parentPosition = Int(positions[Int(parent.rawValue)])
            ends[parentPosition] = max(ends[parentPosition], ends[position])
        }
        return (positions, ends)
    }

    static func matched(
        _ before: FileTreeStore,
        _ after: FileTreeStore,
        cancellation: ParallelCancellation
    ) throws -> (before: Side, after: Side) {
        var beforeSide = try Side(store: before, cancellation: cancellation)
        var afterSide = try Side(store: after, cancellation: cancellation)
        let matching = Matching(before: beforeSide, after: afterSide)
        try beforeSide.counterparts.withUnsafeMutableBufferPointer { beforeCounterparts in
            try afterSide.counterparts.withUnsafeMutableBufferPointer { afterCounterparts in
                // An ID occurs once per tree, so no two threads write the same slot.
                nonisolated(unsafe) let counterparts = (before: beforeCounterparts, after: afterCounterparts)
                try matching.run(cancellation: cancellation) { before, after in
                    counterparts.before[Int(before.rawValue)] = after.rawValue
                    counterparts.after[Int(after.rawValue)] = before.rawValue
                }
                guard matching.before.hasNodesElsewhere || matching.after.hasNodesElsewhere else { return }
                // Some paths do not follow the tree, so a node can be missing from the
                // folder with the same path and still exist.
                _ = try mapChunks(of: matching.before.order, cancellation: cancellation) { indices in
                    for index in indices where counterparts.before[Int(index.rawValue)] == noNode
                        && matching.before.isComparable(index) {
                        guard let match = matching.before.node(index, matching.lookUp) else { continue }
                        counterparts.before[Int(index.rawValue)] = match.rawValue
                        counterparts.after[Int(match.rawValue)] = index.rawValue
                    }
                }
            }
        }
        return (beforeSide, afterSide)
    }

    /// Follows both trees from folder to folder, so that only names need comparing.
    private struct Matching: Sendable {
        /// Positions of folders that match.
        private typealias Folders = (before: Int, after: Int)
        /// How many names to try before looking for a node by its ID.
        private static let maximumSkipCount = 4

        let before: Side
        let after: Side

        func run(
            cancellation: ParallelCancellation,
            _ didMatch: @Sendable (_ before: FileTreeNodeIndex, _ after: FileTreeNodeIndex) -> Void
        ) throws {
            guard !before.order.isEmpty, !after.order.isEmpty else { return }
            try before.store.withRecords(at: before.order) { beforeRecords in
                try after.store.withRecords(at: after.order) { afterRecords in
                    let records = (before: beforeRecords, after: afterRecords)
                    var folders: [Folders] = [(0, 0)]
                    while !folders.isEmpty {
                        folders = try ParallelWork.mapRanges(
                            of: folders.count, size: 512, cancellation: cancellation
                        ) { [folders] range in
                            var next: [Folders] = []
                            for folder in folders[range] { matchChildren(of: folder, in: records, next: &next, didMatch) }
                            return next
                        }.flatMap { $0 }
                    }
                }
            }
        }

        private func matchChildren(
            of folders: Folders,
            in records: (before: FileNodeRecords, after: FileNodeRecords),
            next: inout [Folders],
            _ didMatch: (FileTreeNodeIndex, FileTreeNodeIndex) -> Void
        ) {
            let nameStarts = (
                before: records.before[folders.before].childNameStart,
                after: records.after[folders.after].childNameStart
            )
            // Unchanged stretches of both lists are in the same order.
            var expected = folders.after + 1
            let candidatesEnd = Int(after.ends[folders.after])
            var position = folders.before + 1
            while position < before.ends[folders.before] {
                let (child, index) = (position, before.order[position])
                position = Int(before.ends[child])
                guard before.locations[Int(index.rawValue)] == .belowParent else { continue }
                let node = records.before[child]

                var match: Int?
                node.withLastPathComponent(from: nameStarts.before) { name in
                    var candidate = expected
                    for _ in 0..<Self.maximumSkipCount where candidate < candidatesEnd {
                        let next = Int(after.ends[candidate])
                        if after.locations[Int(after.order[candidate].rawValue)] == .belowParent,
                           records.after[candidate].withLastPathComponent(from: nameStarts.after, { other in
                               other.count == name.count
                                   && memcmp(other.baseAddress!, name.baseAddress!, name.count) == 0
                           }) {
                            match = candidate
                            expected = next
                            return
                        }
                        candidate = next
                    }
                }
                guard let match = match ?? lookUp(node).map({ Int(after.positions[Int($0.rawValue)]) }) else { continue }
                didMatch(index, after.order[match])
                if before.ends[child] > child + 1, after.ends[match] > match + 1 { next.append((child, match)) }
            }
        }

        /// The comparable node with the same path below the root.
        func lookUp(_ node: UnsafePointer<FileNodeRecord>) -> FileTreeNodeIndex? {
            var id = node.id
            if before.store.rootID != after.store.rootID {
                guard let path = ScanComparisonService.relativePath(for: id, rootID: before.store.rootID) else { return nil }
                id = ScanComparisonService.nodeID(for: path, rootID: after.store.rootID)
            }
            return after.store.nodeIndex(id: id).flatMap { after.isComparable($0) ? $0 : nil }
        }
    }

    private static func mapRecords<Value: Sendable>(
        of store: FileTreeStore,
        _ order: [FileTreeNodeIndex],
        cancellation: ParallelCancellation,
        _ body: @Sendable (_ positions: Range<Int>, FileNodeRecords) throws -> Value
    ) throws -> [Value] {
        try store.withRecords(at: order) { records in
            try ParallelWork.mapRanges(of: order.count, size: nodeCountPerChunk, cancellation: cancellation) {
                try body($0, records)
            }
        }
    }

    static func mapChunks<Value: Sendable>(
        of indices: [FileTreeNodeIndex],
        cancellation: ParallelCancellation,
        _ body: @Sendable (ArraySlice<FileTreeNodeIndex>) throws -> Value
    ) throws -> [Value] {
        try ParallelWork.mapRanges(of: indices.count, size: nodeCountPerChunk, cancellation: cancellation) {
            try body(indices[$0])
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

    func isComparable(_ index: FileTreeNodeIndex) -> Bool {
        locations[Int(index.rawValue)] != .notComparable
    }

    /// Comparable nodes the other tree lacks, in traversal order.
    func unmatched(cancellation: ParallelCancellation) throws -> [FileTreeNodeIndex] {
        try Self.mapChunks(of: order, cancellation: cancellation) { indices in
            indices.filter { counterparts[Int($0.rawValue)] == Self.noNode && isComparable($0) }
        }.flatMap { $0 }
    }

    /// The first path in sort order. Every candidate shares the root prefix, so
    /// comparing IDs orders relative paths.
    func firstByPath(_ indices: some Collection<FileTreeNodeIndex>) -> FileTreeNodeIndex? {
        guard indices.count > 1 else { return indices.first }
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
        let filter = FileIdentityFilter(identities)
        let chunks = try Self.mapRecords(of: store, order, cancellation: cancellation) { positions, records in
            positions.compactMap { position -> (FileIdentity, FileTreeNodeIndex)? in
                let (node, index) = (records[position], order[position])
                guard node.isRealFile, filter.mayContainIdentity(of: node), isComparable(index),
                      let identity = node.fileIdentity, identities.contains(identity) else { return nil }
                return (identity, index)
            }
        }
        var files: [FileIdentity: [FileTreeNodeIndex]] = [:]
        for (identity, index) in chunks.joined() {
            files[identity, default: []].append(index)
        }
        return files
    }

    // MARK: Moving shared blocks

    /// Groups are settled in the order of the tree, which matters if the links of one
    /// file claim to belong to different groups.
    mutating func sortCloneMembers() {
        cloneMembers.sort { [positions] in positions[Int($0.index.rawValue)] < positions[Int($1.index.rawValue)] }
    }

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
    private func pathParent(of index: FileTreeNodeIndex) -> FileTreeNodeIndex? {
        switch locations[Int(index.rawValue)] {
        case .belowParent:
            return store.parentIndex(of: index).flatMap { isComparable($0) ? $0 : nil }
        case .notComparable, .elsewhere:
            var path = Substring(node(index, \.id))
            while let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) {
                path = path[..<slash]
                guard ScanComparisonService.isBelowRoot(path, rootID: store.rootID) else { return nil }
                if let found = store.nodeIndex(id: String(path)), isComparable(found) { return found }
            }
            return nil
        }
    }

    /// All comparable nodes whose path contains one of `indices`, each once.
    func pathAncestors(of indices: [FileTreeNodeIndex]) -> [FileTreeNodeIndex] {
        var ancestors: [FileTreeNodeIndex] = []
        var isKnown = Array(repeating: false, count: locations.count)
        for index in indices {
            var cursor = pathParent(of: index)
            while let ancestor = cursor, !isKnown[Int(ancestor.rawValue)] {
                isKnown[Int(ancestor.rawValue)] = true
                ancestors.append(ancestor)
                cursor = pathParent(of: ancestor)
            }
        }
        return ancestors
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
        try removeUnchangedCloneGroups(&before, &after, owners: owners, cancellation: cancellation)
        guard !before.cloneMembers.isEmpty || !after.cloneMembers.isEmpty else { return }
        before.sortCloneMembers()
        after.sortCloneMembers()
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

    /// A group with the same members and sizes in both snapshots would get the same
    /// owner in both, which makes no difference. That is true for nearly all of them.
    static func removeUnchangedCloneGroups(
        _ before: inout Side,
        _ after: inout Side,
        owners: (before: HardLinkOwners, after: HardLinkOwners),
        cancellation: ParallelCancellation
    ) throws {
        guard !before.hasNodesElsewhere, !after.hasNodesElsewhere else { return }
        let hardLinks = owners.before.isEmpty && owners.after.isEmpty
            ? nil
            : FileIdentityFilter([owners.before.keys, owners.after.keys].joined())

        func changedGroups(in side: Side, comparedWith other: Side) throws -> Set<CloneIdentity> {
            let members = side.cloneMembers
            return try ParallelWork.mapRanges(of: members.count, size: 8_192, cancellation: cancellation) { range in
                var changed = Set<CloneIdentity>()
                for member in members[range] {
                    let isUnchanged = side.counterpart(of: member.index).map { counterpart in
                        side.size(of: member.index) == other.size(of: counterpart)
                            && side.node(member.index) { node in
                                other.node(counterpart) { otherNode in
                                    otherNode.isRealFile
                                        && otherNode.cloneIdentity == member.identity
                                        && otherNode.pointee.unduplicatedAllocatedSize == node.pointee.unduplicatedAllocatedSize
                                        && otherNode.pointee.dataAllocatedSize == node.pointee.dataAllocatedSize
                                        && hardLinks?.mayContainIdentity(of: node) != true
                                        && hardLinks?.mayContainIdentity(of: otherNode) != true
                                }
                            }
                    } ?? false
                    if !isUnchanged { changed.insert(member.identity) }
                }
                return changed
            }.reduce(into: []) { $0.formUnion($1) }
        }

        let changed = try changedGroups(in: before, comparedWith: after)
            .union(changedGroups(in: after, comparedWith: before))
        func removeUnchanged(from members: inout [CloneMember]) {
            guard !changed.isEmpty else { return members = [] }
            members.removeAll { !changed.contains($0.identity) }
        }
        removeUnchanged(from: &before.cloneMembers)
        removeUnchanged(from: &after.cloneMembers)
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
        var positions = Array(repeating: Int32(-1), count: before.store.nodeIndexUpperBound)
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
                guard filter.mayContainIdentity(of: node) else { return member.index }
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
nonisolated struct FileIdentityFilter: Sendable {
    private var words = Array(repeating: UInt64(0), count: 1_024)

    init(_ identities: some Sequence<FileIdentity>) {
        for case .fileSystem(_, let inode, _, _) in identities {
            words[Int(inode >> 6 & 1_023)] |= 1 << (inode & 63)
        }
    }

    @inline(__always)
    func mayContainIdentity(of node: UnsafePointer<FileNodeRecord>) -> Bool {
        guard let inode = node.inode else { return node.fileIdentity != nil }
        return words[Int(inode >> 6 & 1_023)] & 1 << (inode & 63) != 0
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
