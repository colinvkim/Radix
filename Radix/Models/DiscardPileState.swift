import Foundation

struct DiscardPileState: Equatable, Sendable {
    struct Mark: Equatable, Sendable {
        enum IdentityComparison {
            case same
            case different
            case unknown
        }

        let node: FileNodeRecord
        let unidentifiedTreeID: UUID?
        /// Changes after this time may be missing from the scan that recorded `node`.
        let scannedAt: Date

        init(node: FileNodeRecord, treeID: UUID? = nil, scannedAt: Date) {
            self.node = node
            unidentifiedTreeID = node.fileIdentity == nil ? treeID : nil
            self.scannedAt = scannedAt
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.node == rhs.node && lhs.unidentifiedTreeID == rhs.unidentifiedTreeID
                && lhs.scannedAt == rhs.scannedAt
                && lhs.node.fileIdentity?.birthTime == rhs.node.fileIdentity?.birthTime
                && lhs.node.fileIdentity?.trashResourceIdentifier == rhs.node.fileIdentity?.trashResourceIdentifier
        }

        func matches(_ current: FileNodeRecord, treeID: UUID) -> Bool {
            guard node.id == current.id else { return false }
            if node.fileIdentity == nil {
                return unidentifiedTreeID == treeID && current.fileIdentity == nil
            }
            return Self.matchesIdentity(of: node, with: current)
        }

        static func matchesIdentity(of original: FileNodeRecord, with current: FileNodeRecord) -> Bool {
            compareIdentity(of: original, with: current) == .same
        }

        static func compareIdentity(of original: FileNodeRecord, with current: FileNodeRecord) -> IdentityComparison {
            guard original.id == current.id else { return .different }
            guard let first = original.fileIdentity, let second = current.fileIdentity else {
                return original.fileIdentity == current.fileIdentity ? .same : .different
            }
            guard !first.hasConflictingTrashEvidence(with: second) else { return .different }
            if first == second { return .same }
            guard !original.isSymbolicLink, !current.isSymbolicLink,
                  first.isFileSystemIdentity != second.isFileSystemIdentity else { return .different }
            if let identifier = first.trashResourceIdentifier, identifier == second.trashResourceIdentifier {
                return .same
            }
            if let firstDarwin = first.darwinIdentity, let secondDarwin = second.darwinIdentity {
                return firstDarwin == secondDarwin ? .same : .different
            }
            if let firstNative = first.scanFileSystemIdentity, let secondNative = second.scanFileSystemIdentity {
                return firstNative == secondNative ? .same : .different
            }
            return .unknown
        }
    }

    /// The marked nodes that are still the same ones in a tree.
    struct Matches {
        let treeContentID: UUID
        var nodeIDs: Set<FileNodeRecord.ID>
    }

    /// What was worked out from the marks, shared by copies of the state.
    private final class Cache {
        var contents: DiscardPileSnapshot?
        var matches: Matches?

        init(matches: Matches?) {
            self.matches = matches
        }
    }

    let marks: [Mark]
    private let cache: Cache

    /// `matches` saves comparing every mark with a tree when its result is already known.
    init(marks: [Mark] = [], matches: Matches? = nil) {
        self.marks = marks
        cache = Cache(matches: matches)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.marks == rhs.marks }

    var contents: DiscardPileSnapshot {
        if let contents = cache.contents { return contents }
        let nodes = marks.map(\.node)
        let contents = DiscardPileSnapshot(nodes: nodes, summary: DiscardPileSummary(nodes: nodes))
        cache.contents = contents
        return contents
    }

    var nodes: [FileNodeRecord] { contents.nodes }
    var nodeIDs: [FileNodeRecord.ID] { marks.map(\.node.id) }
    var isEmpty: Bool { marks.isEmpty }

    func matchingNodeIDs(in snapshot: ScanSnapshot?) -> Set<FileNodeRecord.ID> {
        guard let snapshot, snapshot.isComplete, snapshot.source.allowsFileMutation else { return [] }
        let tree = snapshot.treeStore
        if let matches = cache.matches, matches.treeContentID == tree.contentID { return matches.nodeIDs }
        let nodeIDs = Set(marks.compactMap { mark -> FileNodeRecord.ID? in
            guard let current = tree.node(id: mark.node.id),
                  mark.matches(current, treeID: tree.contentID) else { return nil }
            return current.id
        })
        cache.matches = Matches(treeContentID: tree.contentID, nodeIDs: nodeIDs)
        return nodeIDs
    }

    func removing(_ nodeIDs: Set<FileNodeRecord.ID>) -> DiscardPileState {
        var marks = marks
        if nodeIDs.count == 1, let nodeID = nodeIDs.first {
            guard let offset = marks.firstIndex(where: { $0.node.hasID(nodeID) }) else { return self }
            marks.remove(at: offset)
        } else {
            marks.removeAll { nodeIDs.contains($0.node.id) }
        }
        var matches = cache.matches
        for nodeID in nodeIDs { matches?.nodeIDs.remove(nodeID) }
        return DiscardPileState(marks: marks, matches: matches)
    }
}

struct DiscardPileSummary: Equatable, Sendable {
    let itemCount: Int
    let totalAllocatedSize: Int64

    init(nodes: [FileNodeRecord]) {
        self.itemCount = nodes.count
        self.totalAllocatedSize = nodes.reduce(into: Int64(0)) { total, node in
            total = ScanIntegerMath.addingClamped(total, node.allocatedSize)
        }
    }

    var isEmpty: Bool { itemCount == 0 }

    var markedItemsText: String {
        let size = RadixFormatters.size(totalAllocatedSize)
        return String(localized: "\(itemCount) items • \(size)", comment: "Discard Pile status showing the marked item count and total allocated size. The item count controls pluralization.")
    }
}

struct DiscardPileSnapshot: Equatable, Sendable {
    let nodes: [FileNodeRecord]
    let summary: DiscardPileSummary
}
