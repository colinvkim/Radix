import Foundation
import os

/// What changed in a tree since its arrays were built.
///
/// An updated tree shares the arrays of the one it came from, so that an update costs as
/// much as the change instead of the scan. The nodes in those arrays keep their indices,
/// and added nodes follow after them.
///
/// It is not copyable because reading a node would otherwise often copy all of it.
nonisolated struct FileTreeOverlay: ~Copyable, Sendable {
    private typealias NodeMembership = FileTreeStore.NodeMembership

    final class Storage: Sendable {
        let value: FileTreeOverlay
        private let nodeOrder = OSAllocatedUnfairLock<[FileTreeNodeIndex]?>(initialState: nil)

        init(_ value: consuming FileTreeOverlay) { self.value = value }

        /// Every node before its children. Only searches and comparisons need it, and they
        /// read the whole tree anyway.
        var orderedNodeIndices: [FileTreeNodeIndex] {
            if let known = nodeOrder.withLock({ $0 }) { return known }
            let order = value.preorderNodeIndices()
            nodeOrder.withLock { $0 = order }
            return order
        }
    }

    /// Added records are stored in parts, so that the next update copies few of them.
    private static let partBits = 10
    private static let noParent = UInt32.max

    /// The tree with the arrays. It has no overlay itself.
    let base: FileTreeStore
    private let baseCount: Int
    private var changes: Changes

    private struct Changes {
        /// Nodes of the base that were removed or have an entry in one of the dictionaries.
        var changedBaseNodes: NodeMembership
        var removedNodes: NodeMembership
        var removedCount = 0
        var replacedRecords: [FileTreeNodeIndex: FileNodeRecord] = [:]
        var replacedChildSpans: [FileTreeNodeIndex: FileTreeChildSpan] = [:]
        var addedRecords: [[FileNodeRecord]] = []
        var addedParents: [UInt32] = []
        var addedChildSpans: [FileTreeChildSpan] = []
        var childIndices: [FileTreeNodeIndex] = []
        /// The hashed IDs and indices of added nodes, sorted. Each update adds one list,
        /// and lists of similar size are combined.
        var addedNodeIDs: [[UInt64]] = []
        /// Keys of the added nodes for `SharedAllocationIndex`.
        var addedSharedAllocations: [SharedAllocationIndex.Entry] = []
    }

    init(base: FileTreeStore) {
        let count = base.nodeIndexUpperBound
        let noNodes = NodeMembership(nodeCapacity: count)
        self.init(base: base, baseCount: count, changes: Changes(changedBaseNodes: noNodes, removedNodes: noNodes))
    }

    private init(base: FileTreeStore, baseCount: Int, changes: Changes) {
        self.base = base
        self.baseCount = baseCount
        self.changes = changes
    }

    func copy() -> FileTreeOverlay { FileTreeOverlay(base: base, baseCount: baseCount, changes: changes) }

    var addedSharedAllocations: [SharedAllocationIndex.Entry] { changes.addedSharedAllocations }
    var rootIndex: FileTreeNodeIndex { base.nodeIndex(id: base.rootID)! }
    var nodeCount: Int { baseCount + changes.addedParents.count - changes.removedCount }
    @inline(__always)
    var nodeIndexUpperBound: Int { baseCount + changes.addedParents.count }

    /// Whether building new arrays is worth it, because removed nodes would keep too much
    /// memory in use or the next update would have to copy too much.
    var isTooLarge: Bool { !hasRoom(for: 0) }

    func hasRoom(for additionalCount: Int) -> Bool {
        let count = changes.addedParents.count + changes.removedCount + changes.replacedRecords.count
            + changes.childIndices.count + additionalCount
        return count <= max(4_096, baseCount / 4)
    }

    // MARK: - Reading

    @inline(__always)
    func isRemoved(_ index: FileTreeNodeIndex) -> Bool { changes.removedNodes.contains(index) }

    /// The record if `base` has another one or none for this node.
    @inline(__always)
    func changedRecord(at index: FileTreeNodeIndex) -> FileNodeRecord? {
        let offset = Int(index.rawValue)
        guard offset < baseCount else {
            let added = offset - baseCount
            return changes.addedRecords[added >> Self.partBits][added & (1 << Self.partBits - 1)]
        }
        return changes.changedBaseNodes.contains(index) ? changes.replacedRecords[index] : nil
    }

    func record(at index: FileTreeNodeIndex) -> FileNodeRecord {
        changedRecord(at: index) ?? base.node(at: index)!
    }

    /// Reads fields of a record without copying it.
    @inline(__always)
    func withRecord<Value>(
        at index: FileTreeNodeIndex,
        _ body: (UnsafePointer<FileNodeRecord>) throws -> Value
    ) rethrows -> Value {
        let offset = Int(index.rawValue)
        guard offset < baseCount else {
            let added = offset - baseCount
            return try changes.addedRecords[added >> Self.partBits].withUnsafeBufferPointer {
                try body($0.baseAddress! + added & (1 << Self.partBits - 1))
            }
        }
        if changes.changedBaseNodes.contains(index), let record = changes.replacedRecords[index] {
            return try withUnsafePointer(to: record, body)
        }
        return try base.withNode(at: index, body)!
    }

    /// Every record that `base` has not, with its index.
    func forEachChangedRecord(_ body: (FileTreeNodeIndex, FileNodeRecord) -> Void) {
        for (index, record) in changes.replacedRecords { body(index, record) }
        var rawIndex = UInt32(baseCount)
        for record in changes.addedRecords.joined() {
            body(FileTreeNodeIndex(rawValue: rawIndex), record)
            rawIndex += 1
        }
    }

    /// Every node with a record that `base` has not, and all folders above them. The other
    /// nodes of `base` are the same here, except for the outdated ones: these are the nodes
    /// that were removed, and the changed ones again.
    func changedNodes() -> (changed: [FileTreeNodeIndex], outdated: FileTreeStore.NodeMembership) {
        var changed: [FileTreeNodeIndex] = []
        var outdated = changes.removedNodes
        outdated.grow(toNodeCapacity: nodeIndexUpperBound)
        func include(_ index: FileTreeNodeIndex) {
            var cursor: FileTreeNodeIndex? = index
            while let index = cursor, outdated.insert(index) {
                changed.append(index)
                cursor = parentIndex(of: index)
            }
        }
        for index in changes.replacedRecords.keys { include(index) }
        for offset in baseCount..<nodeIndexUpperBound { include(FileTreeNodeIndex(rawValue: UInt32(offset))) }
        return (changed, outdated)
    }

    @inline(__always)
    func parentIndex(of index: FileTreeNodeIndex) -> FileTreeNodeIndex? {
        let offset = Int(index.rawValue)
        guard offset >= baseCount else { return base.parentIndex(of: index) }
        let parent = changes.addedParents[offset - baseCount]
        return parent == Self.noParent ? nil : FileTreeNodeIndex(rawValue: parent)
    }

    @inline(__always)
    func children(of index: FileTreeNodeIndex) -> ArraySlice<FileTreeNodeIndex> {
        childSpan(of: index).map { changes.childIndices[Self.range(of: $0)] } ?? base.childIndices(of: index)
    }

    func nodeIndex(id: String) -> FileTreeNodeIndex? {
        if let index = base.nodeIndex(id: id), !isRemoved(index) { return index }
        guard !changes.addedNodeIDs.isEmpty else { return nil }
        let firstEntry = Self.nodeIDEntry(id, at: FileTreeNodeIndex(rawValue: 0))
        for entries in changes.addedNodeIDs {
            for entry in entries[entries.partitioningIndex { $0 >= firstEntry }...] {
                guard entry >> 32 == firstEntry >> 32 else { break }
                let index = Self.nodeIndex(ofEntry: entry)
                if !isRemoved(index), withRecord(at: index, { $0.hasID(id) }) { return index }
            }
        }
        return nil
    }

    private static func nodeIDEntry(_ id: String, at index: FileTreeNodeIndex) -> UInt64 {
        (FileTreeNodeIDTable.hash(id) >> 32) << 32 | UInt64(index.rawValue)
    }

    private static func nodeIndex(ofEntry entry: UInt64) -> FileTreeNodeIndex {
        FileTreeNodeIndex(rawValue: UInt32(truncatingIfNeeded: entry))
    }

    /// Copies the order of all folders without changes from `base`.
    private func preorderNodeIndices() -> [FileTreeNodeIndex] {
        var foldersWithChanges = Set<FileTreeNodeIndex>()
        for folder in changes.replacedChildSpans.keys {
            var cursor: FileTreeNodeIndex? = folder
            while let index = cursor, foldersWithChanges.insert(index).inserted { cursor = parentIndex(of: index) }
        }
        let baseOrder = base.indexedNodeIndices()
        var positions = [UInt32](repeating: 0, count: baseCount)
        for (position, index) in baseOrder.enumerated() { positions[Int(index.rawValue)] = UInt32(position) }

        var result: [FileTreeNodeIndex] = []
        result.reserveCapacity(nodeCount)
        // Everything in a folder of `base` follows it, up to `end`.
        var stack = [(index: rootIndex, end: baseCount)]
        while let (index, end) = stack.popLast() {
            let isAdded = Int(index.rawValue) >= baseCount
            guard isAdded || foldersWithChanges.contains(index) else {
                result += baseOrder[Int(positions[Int(index.rawValue)])..<end]
                continue
            }
            result.append(index)
            var ends: [FileTreeNodeIndex: Int] = [:]
            if !isAdded {
                var end = end
                for child in base.childIndices(of: index).reversed() {
                    ends[child] = end
                    end = Int(positions[Int(child.rawValue)])
                }
            }
            for child in children(of: index).reversed() { stack.append((child, ends[child] ?? 0)) }
        }
        return result
    }

    @inline(__always)
    private static func range(of span: FileTreeChildSpan) -> Range<Int> {
        Int(span.start)..<Int(span.start) + Int(span.count)
    }

    @inline(__always)
    private func childSpan(of index: FileTreeNodeIndex) -> FileTreeChildSpan? {
        let offset = Int(index.rawValue)
        guard offset < baseCount else { return changes.addedChildSpans[offset - baseCount] }
        return changes.changedBaseNodes.contains(index) ? changes.replacedChildSpans[index] : nil
    }

    // MARK: - Changing

    /// The caller has to take it out of the list of its parent, and remove its children.
    mutating func remove(_ index: FileTreeNodeIndex) {
        guard changes.removedNodes.insert(index) else { return }
        changes.removedCount += 1
        guard Int(index.rawValue) < baseCount else { return }
        changes.changedBaseNodes.insert(index)
        changes.replacedRecords[index] = nil
        changes.replacedChildSpans[index] = nil
    }

    /// Reserves space for the children, which the caller sets afterward.
    /// `addNodeIDs(from:)` makes the new nodes known by their IDs.
    mutating func append(
        _ record: FileNodeRecord,
        parent: FileTreeNodeIndex,
        childCount: Int = 0
    ) -> FileTreeNodeIndex {
        precondition(nodeIndexUpperBound < Int(UInt32.max), "FileTreeStore exceeds its node-index capacity.")
        let index = FileTreeNodeIndex(rawValue: UInt32(nodeIndexUpperBound))
        if changes.addedParents.count & (1 << Self.partBits - 1) == 0 {
            changes.addedRecords.append([])
            changes.addedRecords[changes.addedRecords.count - 1].reserveCapacity(1 << Self.partBits)
        }
        changes.addedRecords[changes.addedRecords.count - 1].append(record)
        changes.addedParents.append(parent.rawValue)
        changes.addedChildSpans.append(reserveChildren(count: childCount))
        changes.removedNodes.grow(toNodeCapacity: nodeIndexUpperBound)
        return index
    }

    mutating func replaceRecord(at index: FileTreeNodeIndex, with record: FileNodeRecord) {
        let offset = Int(index.rawValue)
        if offset < baseCount {
            changes.changedBaseNodes.insert(index)
            changes.replacedRecords[index] = record
        } else {
            let added = offset - baseCount
            changes.addedRecords[added >> Self.partBits][added & (1 << Self.partBits - 1)] = record
        }
    }

    mutating func setChildren(of parent: FileTreeNodeIndex, to children: some Collection<FileTreeNodeIndex>) {
        var span = childSpan(of: parent)
        if span == nil || Int(span!.count) < children.count { span = reserveChildren(count: children.count) }
        span!.count = UInt32(children.count)
        changes.childIndices.replaceSubrange(Self.range(of: span!), with: children)
        if Int(parent.rawValue) < baseCount {
            changes.changedBaseNodes.insert(parent)
            changes.replacedChildSpans[parent] = span!
        } else {
            changes.addedChildSpans[Int(parent.rawValue) - baseCount] = span!
        }
    }

    mutating func setChild(of parent: FileTreeNodeIndex, at position: Int, to child: FileTreeNodeIndex) {
        if childSpan(of: parent) == nil { setChildren(of: parent, to: base.childIndices(of: parent)) }
        changes.childIndices[Int(childSpan(of: parent)!.start) + position] = child
    }

    mutating func addSharedAllocations(
        of node: FileNodeRecord,
        summary: SharedAllocationDeduplicator.Summary?,
        at index: FileTreeNodeIndex
    ) {
        withUnsafePointer(to: node) {
            SharedAllocationIndex.append($0, at: index, summary: summary, to: &changes.addedSharedAllocations)
        }
    }

    /// Without this, a folder that is read again and again would leave the keys of all the
    /// files it ever had.
    mutating func forgetSharedAllocationsOfRemovedNodes() {
        let removedNodes = changes.removedNodes
        changes.addedSharedAllocations.removeAll { removedNodes.contains(SharedAllocationIndex.node(of: $0)) }
    }

    /// Makes the nodes from `firstOffset` on known by their IDs, which must be unique.
    mutating func addNodeIDs(from firstOffset: Int) throws {
        var entries: [UInt64] = []
        entries.reserveCapacity(nodeIndexUpperBound - firstOffset)
        for offset in firstOffset..<nodeIndexUpperBound {
            let index = FileTreeNodeIndex(rawValue: UInt32(offset))
            let id = withRecord(at: index) { $0.id }
            guard nodeIndex(id: id) == nil else { throw FileTreeNodeIDTable.DuplicateID(offset: offset) }
            entries.append(Self.nodeIDEntry(id, at: index))
        }
        guard !entries.isEmpty else { return }
        entries.sort()
        for (position, entry) in entries.enumerated() {
            for other in entries[(position + 1)...] {
                guard other >> 32 == entry >> 32 else { break }
                let id = withRecord(at: Self.nodeIndex(ofEntry: entry)) { $0.id }
                guard !withRecord(at: Self.nodeIndex(ofEntry: other), { $0.hasID(id) }) else {
                    throw FileTreeNodeIDTable.DuplicateID(offset: Int(Self.nodeIndex(ofEntry: other).rawValue))
                }
            }
        }
        while let last = changes.addedNodeIDs.last, last.count <= entries.count * 2 {
            changes.addedNodeIDs.removeLast()
            entries = last.filter { !isRemoved(Self.nodeIndex(ofEntry: $0)) } + entries
        }
        entries.sort()
        changes.addedNodeIDs.append(entries)
    }

    private mutating func reserveChildren(count: Int) -> FileTreeChildSpan {
        guard count > 0 else { return FileTreeChildSpan() }
        let span = FileTreeChildSpan(start: UInt32(changes.childIndices.count), count: UInt32(count))
        changes.childIndices.append(contentsOf: repeatElement(FileTreeNodeIndex(rawValue: 0), count: count))
        return span
    }
}
