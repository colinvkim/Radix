import Foundation

struct DiscardPileState: Equatable, Sendable {
    /// What a scan left out, and so didn't count in the sizes of its folders.
    final class Omissions: Sendable {
        private let exclusions: ScanExclusionMatcher
        private let includesHiddenFiles: Bool

        init?(of snapshot: ScanSnapshot) {
            guard let options = snapshot.scanOptions,
                  !options.includeHiddenFiles || !options.exclusionPatterns.isEmpty else { return nil }
            exclusions = ScanExclusionMatcher(
                patterns: options.exclusionPatterns,
                rootPath: options.exclusionRootPath ?? snapshot.target.url.path
            )
            includesHiddenFiles = options.includeHiddenFiles
        }

        func contain(_ node: FileNodeRecord, below folderPath: String) -> Bool {
            exclusions.excludesKnownNormalizedPathOrAncestor(
                node.id, below: folderPath, isDirectory: node.isDirectory, includeHiddenFiles: includesHiddenFiles
            )
        }
    }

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
        private let omissions: Omissions?

        init(node: FileNodeRecord, treeID: UUID? = nil, scannedAt: Date, omissions: Omissions? = nil) {
            self.node = node
            unidentifiedTreeID = node.fileIdentity == nil ? treeID : nil
            self.scannedAt = scannedAt
            self.omissions = omissions
        }

        var isFolder: Bool { node.isDirectory && !node.isSymbolicLink }

        /// Whether the size of this folder includes an item below it.
        func counts(_ other: FileNodeRecord) -> Bool {
            omissions?.contain(other, below: node.id) != true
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
        let contents = DiscardPileSnapshot(nodes: nodes, summary: DiscardPileSummary(marks: marks))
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

    /// The marked items below some folders that a tree doesn't have, such as hidden files.
    func nodes(
        below folders: [FileNodeRecord], missingFrom tree: FileTreeStore
    ) -> some Sequence<FileNodeRecord> {
        var index = FolderPathIndex<Void>()
        for folder in folders where folder.isDirectory && !folder.isSymbolicLink { index.insert((), at: folder.id) }
        return (index.isEmpty ? [] : marks).lazy.map(\.node).filter { [index] node in
            index.contains(node.id) && tree.node(id: node.id) == nil
        }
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
    /// Without what is already part of another marked folder. Items marked in different
    /// scans can be inside each other.
    let totalAllocatedSize: Int64

    init(marks: [DiscardPileState.Mark]) {
        itemCount = marks.count
        var folders = FolderPathIndex<DiscardPileState.Mark>()
        for mark in marks where mark.isFolder { folders.insert(mark, at: mark.node.id) }
        totalAllocatedSize = marks.reduce(into: Int64(0)) { total, mark in
            let node = mark.node
            if !folders.isEmpty, folders.contains(node.id, where: { $0.counts(node) }) { return }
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
