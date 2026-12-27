import Foundation
import Testing

@testable import RadixCore

/// An update of a few folders has to lead to the same tree as building it again.
struct FileTreeEditTests {
    @Test(arguments: 0..<100)
    func testUpdatesMatchTreeThatWasBuiltAgain(seed: UInt64) throws {
        var generator = TreeGenerator(seed: seed)
        var tree = generator.tree()
        // Never contains the results of the code under test.
        var reference = tree
        for step in 0..<8 {
            if generator.chance(0.25), let removedIDs = generator.removal(from: tree) {
                tree = try tree.removingSubtrees(rootedAt: removedIDs, cancellationCheck: {})
                reference = try reference.rebuilt(removing: removedIDs)
            } else {
                let updates = generator.updates(to: tree)
                let updated = try tree.applying(
                    updates.mapValues { $0.update(in: tree) }.keyed(in: tree), cancellation: ParallelCancellation()
                )
                reference = try reference.rebuilt(
                    with: updates.mapValues { $0.update(in: reference) }.keyed(in: reference), cancellationCheck: {}
                )
                // Folders that nothing touched keep their place.
                #expect(updated.nodeIndex(id: tree.rootID) == tree.nodeIndex(id: tree.rootID))
                tree = updated
            }
            try expectEqual(tree, reference, "seed \(seed), step \(step)")
        }

        let folders = reference.indexedNodeIndices().compactMap { reference.node(at: $0) }.filter(\.isDirectory)
        let folder = generator.element(of: folders).id
        try expectEqual(
            #require(tree.logicalScope(rootedAt: folder)), #require(reference.logicalScope(rootedAt: folder)), "scope"
        )
        try expectEqual(
            #require(tree.subtree(rootedAt: folder)), #require(reference.subtree(rootedAt: folder)), "subtree"
        )
        try expectEqual(tree.rebuilt(with: [:], cancellationCheck: {}), reference, "new arrays")
        let indices = tree.indexedNodeIndices()
        #expect(tree.withRecords(at: indices) { records in indices.indices.map { records[$0].pointee } }
            == indices.map { tree.node(at: $0)! })
    }

    /// Trees that share arrays with one another, changed in every way there is and with
    /// names that come back after they were removed, for folders and files alike.
    @Test(arguments: 0..<40)
    func testBranchingHistoriesMatchTreesThatWereBuiltAgain(seed: UInt64) async throws {
        var generator = TreeGenerator(seed: 10_000 + seed, reusesNames: true)
        let first = generator.tree()
        var branches = [(tree: first, reference: first)]
        for step in 0..<24 {
            let (tree, reference) = generator.element(of: branches)
            let comment = "seed \(seed), step \(step)"
            let next: (tree: FileTreeStore, reference: FileTreeStore)
            switch generator.number(below: 10) {
            case 0, 1:
                guard let removedIDs = generator.removal(from: tree) else { continue }
                next = (
                    try tree.removingSubtrees(rootedAt: removedIDs, cancellationCheck: {}),
                    try reference.rebuilt(removing: removedIDs)
                )
                let scope = try #require(tree.logicalScope(rootedAt: tree.rootID))
                try expectEqual(
                    scope.removingSubtrees(rootedAt: removedIDs, cancellationCheck: {}), next.reference, "\(comment), scope"
                )
            case 2:
                let used = tree.root.allocatedSize + Int64(generator.number(below: 3)) * 100_000_000
                next = (tree.reconciled(usedCapacity: used), reference.withRemainder(usedCapacity: used))
            case 3:
                let folders = tree.indexedNodeIndices().compactMap { tree.node(at: $0) }.filter(\.isDirectory)
                let folder = generator.element(of: folders).id
                let scope = try #require(tree.logicalScope(rootedAt: folder))
                let expected = try #require(reference.subtree(rootedAt: folder))
                try expectEqual(scope, expected, "\(comment), scope")
                try expectEqual(scope.materialized(cancellationCheck: {}), expected, "\(comment), subtree")
                if let removedIDs = generator.removal(from: scope) {
                    try expectEqual(
                        scope.removingSubtrees(rootedAt: removedIDs, cancellationCheck: {}),
                        expected.rebuilt(removing: removedIDs), "\(comment), part of scope"
                    )
                }
                continue
            default:
                let updates = generator.updates(to: tree)
                next = (
                    try tree.applying(
                        updates.mapValues { $0.update(in: tree) }.keyed(in: tree), cancellation: ParallelCancellation()
                    ),
                    try reference.rebuilt(
                        with: updates.mapValues { $0.update(in: reference) }.keyed(in: reference), cancellationCheck: {}
                    )
                )
            }
            try expectEqual(next.tree, next.reference, comment)
            if branches.count < 5 { branches.append(next) } else { branches[generator.number(below: 5)] = next }
        }
        for branch in branches {
            try expectEqual(branch.tree, branch.reference, "seed \(seed), earlier tree")
            try await expectSameUse(branch.tree, branch.reference, "seed \(seed)")
        }
        let (before, after) = (generator.element(of: branches), generator.element(of: branches))
        let service = ScanComparisonService()
        let comparison = try await service.compare(before: snapshot(of: before.tree), after: snapshot(of: after.tree))
        let expected = try await service.compare(before: snapshot(of: before.reference), after: snapshot(of: after.reference))
        #expect(comparison.rows == expected.rows)
        #expect(comparison.summary == expected.summary)
    }

    @Test
    func testRemovingOwnerOfSharedStorageOutsideFolder() throws {
        let clone = CloneIdentity(device: 1, cloneID: 9)
        func file(_ path: String, inode: UInt64, links: UInt64 = 1, clone: CloneIdentity? = nil) -> FileNodeRecord {
            node(path, directory: false, size: 1_000, inode: inode, links: links, clone: clone)
        }
        let folders = ["/root/a", "/root/b", "/root/c"].map { node($0, directory: true, size: 0, inode: 1) }
        let tree = try FileTreeStore(root: node("/root", directory: true, size: 0, inode: 1), childrenByID: [
            "/root": folders,
            // Every path of the linked file is a clone, too.
            "/root/a": [file("/root/a/link", inode: 5, links: 2, clone: clone)],
            "/root/b": [file("/root/b/link", inode: 5, links: 2, clone: clone), file("/root/b/clone", inode: 6, clone: clone)],
            "/root/c": [file("/root/c/clone", inode: 7, clone: clone)],
        ]).rebuilt(with: [:], cancellationCheck: {})
        #expect(tree.root.allocatedSize == 1_000)
        #expect(tree.node(id: "/root/a/link")?.allocatedSize == 1_000)

        let withoutOwner = try tree.removingSubtrees(rootedAt: ["/root/a"], cancellationCheck: {})
        #expect(withoutOwner.node(id: "/root/b/clone")?.allocatedSize == 1_000)
        #expect(withoutOwner.node(id: "/root/b/link")?.allocatedSize == 0)
        #expect(withoutOwner.childIDs(of: "/root") == ["/root/b", "/root/c"])

        let last = try withoutOwner.removingSubtrees(rootedAt: ["/root/b"], cancellationCheck: {})
        #expect(last.node(id: "/root/c/clone")?.allocatedSize == 1_000)
        #expect(last.root.allocatedSize == 1_000)
        // The trees it came from stay as they were.
        #expect(tree.childIDs(of: "/root") == ["/root/a", "/root/b", "/root/c"])
        #expect(tree.node(id: "/root/c/clone")?.allocatedSize == 0)
    }

    @Test
    func testUpdateRejectsNodeThatExistsElsewhere() throws {
        let tree = FileTreeStore(root: node("/root", directory: true, size: 0, inode: 1), childrenByID: [
            "/root": [node("/root/a", directory: true, size: 0, inode: 2), node("/root/b", directory: false, size: 1, inode: 3)],
        ])
        let folder = try #require(tree.nodeIndex(id: "/root/a"))
        let update = FileTreeFolderUpdate.listing(
            node("/root/a", directory: true, size: 0, inode: 2),
            children: [.node(node("/root/b", directory: false, size: 1, inode: 3))]
        )
        #expect(throws: FileTreeNodeIDTable.DuplicateID.self) {
            try tree.applying([folder: update], cancellation: ParallelCancellation())
        }
    }

    @Test
    func testManyUpdatesLeadToNewArrays() throws {
        var generator = TreeGenerator(seed: 1)
        let folder = node("/root/a", directory: true, size: 0, inode: 2)
        var tree = FileTreeStore(root: node("/root", directory: true, size: 0, inode: 1), childrenByID: ["/root": [folder]])
        for round in 0..<8 {
            let files = (0..<1_000).map { file in
                node("/root/a/\(round)-\(file)", directory: false, size: Int64(generator.number(below: 9)), inode: 100)
            }
            let contents = FileTreeStore(root: folder, childrenByID: ["/root/a": files])
            tree = try #require(try tree.replacingSubtrees(["/root/a": contents]))
            #expect(tree.nodeCount == 1_002)
            #expect(tree.childIDs(of: "/root/a") == contents.childIDs(of: "/root/a"))
        }
        #expect(tree.backingNodeCapacity < 5_000)
    }

    /// They share what the first of them has to make for all.
    @Test
    func testTreesFromSameBaseCanChangeAtTheSameTime() async throws {
        var generator = TreeGenerator(seed: 5, reusesNames: true)
        for _ in 0..<20 {
            let base = generator.tree()
            let updates = generator.updates(to: base)
            let tree = try base.applying(
                updates.mapValues { $0.update(in: base) }.keyed(in: base), cancellation: ParallelCancellation()
            )
            let ids = Array(tree.indexedNodeIDs().dropFirst())
            guard !ids.isEmpty else { continue }
            let fresh = try tree.rebuilt(with: [:], cancellationCheck: {})
            try await withThrowingTaskGroup(of: Void.self) { group in
                for id in ids.prefix(8) {
                    for source in [base, tree, fresh] where source.node(id: id) != nil {
                        group.addTask {
                            try expectEqual(
                                source.removingSubtrees(rootedAt: [id], cancellationCheck: {}),
                                source.rebuilt(removing: [id]), "without \(id)"
                            )
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    @Test
    func testReadingSummarizedFolderAgainForgetsItsPreviousFiles() throws {
        func contents(round: Int) -> FileTreeStore {
            var claims = SharedAllocationOwnerAccumulator()
            for file in 0..<200 {
                claims.recordSummarizedMember(SharedAllocationClaim(
                    hardLinkIdentity: FileIdentity(device: 1, inode: UInt64(file)), cloneIdentity: nil,
                    ownerNodeID: "/root/a", path: "/root/a/\(file)", allocatedSize: Int64(round), cloneAllocatedSize: 0,
                    linkCount: 2
                ))
            }
            var contents = FileTreeStore(root: node(
                "/root/a", directory: true, size: 200 * Int64(round), inode: 2, isSummarized: true, fileCount: 200
            ))
            contents.summarizedAllocations["/root/a"] = SharedAllocationDeduplicator.Summary(
                claims: claims, minimumAllocatedSize: 0
            )
            return contents
        }
        var tree = FileTreeStore(root: node("/root", directory: true, size: 0, inode: 1), childrenByID: [
            "/root": [node("/root/a", directory: true, size: 0, inode: 2)],
        ])
        for round in 1...50 {
            tree = try #require(try tree.replacingSubtrees(["/root/a": contents(round: round)]))
            #expect(tree.root.allocatedSize == 200 * Int64(round))
        }
        let overlay = try #require(tree.overlay)
        #expect(overlay.value.addedSharedAllocations.count == 200)
    }
}

private func expectEqual(_ tree: FileTreeStore, _ expected: FileTreeStore, _ comment: String) throws {
    let expectedIDs = expected.indexedNodeIDs()
    try #require(tree.indexedNodeIDs() == expectedIDs, "\(comment)")
    #expect(tree.nodeCount == expected.nodeCount, "\(comment)")
    for id in expectedIDs {
        let index = try #require(tree.nodeIndex(id: id), "\(comment)")
        let node = try #require(tree.node(at: index))
        try #require(node == expected.node(id: id), "\(comment)")
        try #require(tree.childIDs(of: id) == expected.childIDs(of: id), "\(comment)")
        try #require(tree.parentID(of: id) == expected.parentID(of: id), "\(comment)")
        #expect(tree.withNode(at: index) { $0.pointee } == node)
    }
    let (stats, expectedStats) = (tree.aggregateStats, expected.aggregateStats)
    #expect(stats.totalAllocatedSize == expectedStats.totalAllocatedSize, "\(comment)")
    #expect(stats.totalLogicalSize == expectedStats.totalLogicalSize, "\(comment)")
    #expect(stats.fileCount == expectedStats.fileCount, "\(comment)")
    #expect(stats.directoryCount == expectedStats.directoryCount, "\(comment)")
    #expect(stats.accessibleItemCount == expectedStats.accessibleItemCount, "\(comment)")
    #expect(stats.inaccessibleItemCount == expectedStats.inaccessibleItemCount, "\(comment)")
    #expect(tree.summarizedAllocations == expected.summarizedAllocations, "\(comment)")
}

private func snapshot(of tree: FileTreeStore) -> ScanSnapshot { makeTestSnapshot(root: tree.root, store: tree) }

/// Reads the trees the way the rest of the app does.
private func expectSameUse(_ tree: FileTreeStore, _ expected: FileTreeStore, _ comment: String) async throws {
    let ids = expected.indexedNodeIDs()
    #expect(tree.nodesByID == expected.nodesByID, "\(comment)")
    #expect(tree.childIDsByID == expected.childIDsByID, "\(comment)")
    let folders = Set(ids.enumerated().filter { $0.offset % 5 == 2 }.map(\.element))
    let (members, expectedMembers) = (tree.subtreeMembership(rootedAt: folders) {}, expected.subtreeMembership(rootedAt: folders) {})
    for id in ids {
        #expect(tree.path(to: id) == expected.path(to: id), "\(comment)")
        #expect(tree.children(of: id) == expected.children(of: id), "\(comment)")
        #expect(tree.subtreeNodeCount(rootedAt: id, upTo: 7) == expected.subtreeNodeCount(rootedAt: id, upTo: 7), "\(comment)")
        #expect(members.contains(tree.nodeIndex(id: id)!) == expectedMembers.contains(expected.nodeIndex(id: id)!), "\(comment)")
        #expect(Array(tree.node(id: id)!.id.utf8) == Array(expected.node(id: id)!.id.utf8), "\(comment)")
    }
    let files = try [tree, expected].map { tree in
        try tree.nodeIndices(cancellation: ParallelCancellation()) { !$0.pointee.isDirectory }.map { tree.node(at: $0)!.id }.sorted()
    }
    #expect(files[0] == files[1], "\(comment)")

    for text in ["1", "e", "/1/"] {
        let found = try await [tree, expected].asyncMap { tree in
            Array(try await FileSearchService().search(
                snapshotID: UUID(), treeStore: tree, query: FileBrowserQuery(text: text),
                sortOrder: [], excludingSubtreesRootedAt: Set(folders.prefix(2))
            ))
        }
        #expect(found[0] == found[1], "\(comment), search for \(text)")
    }

    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = directory.appending(path: "scan.radixscan")
    let service = ScanArchiveService()
    _ = try await service.export(snapshot: snapshot(of: tree), to: archive, options: .init())
    let imported = try await service.importSnapshot(from: archive).snapshot.treeStore
    #expect(imported.indexedNodeIDs() == ids, "\(comment)")
    for id in ids {
        #expect(imported.node(id: id)?.allocatedSize == expected.node(id: id)?.allocatedSize, "\(comment)")
    }
}

private extension Array {
    func asyncMap<Value>(_ transform: (Element) async throws -> Value) async rethrows -> [Value] {
        var result: [Value] = []
        for element in self { result.append(try await transform(element)) }
        return result
    }
}

private extension FileTreeStore {
    func reconciled(usedCapacity: Int64) -> FileTreeStore {
        VolumeCapacityAccounting.reconciledStore(
            self, target: ScanTarget(url: URL(filePath: rootID, directoryHint: .isDirectory), kind: .volume),
            capacity: VolumeCapacitySnapshot(totalCapacity: usedCapacity, availableCapacity: 0), hasActiveExclusions: false
        )
    }

    /// The same without changing this tree.
    func withRemainder(usedCapacity: Int64) -> FileTreeStore {
        var (nodes, childIDs) = (nodesByID, childIDsByID)
        let hadRemainder = children(of: rootID).contains(where: \.isSynthetic)
        var rootChildren = children(of: rootID).filter { !$0.isSynthetic }
        for child in children(of: rootID) where child.isSynthetic { nodes[child.id] = nil }
        let missing = usedCapacity - rootChildren.reduce(0) { $0 + $1.allocatedSize }
        if missing > 0, hadRemainder || missing >= 64 * 1_024 * 1_024 {
            let remainder = FileNodeRecord(
                id: rootID + "\0#system-unattributed", url: URL(filePath: rootID, directoryHint: .isDirectory),
                name: "System & Unattributed", isDirectory: false,
                isSymbolicLink: false, allocatedSize: missing, logicalSize: 0, descendantFileCount: 0, lastModified: nil,
                isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: true, isAutoSummarized: false
            )
            rootChildren.append(remainder)
            nodes[remainder.id] = remainder
        }
        childIDs[rootID] = Self.sortedChildren(rootChildren).map(\.id)
        var tree = FileTreeStore(rootID: rootID, nodesByID: nodes, childIDsByID: childIDs)
        tree.summarizedAllocations = summarizedAllocations
        return tree
    }

    /// Like a scan, puts the children of every folder in order.
    var sortingUpdates: [FileTreeNodeIndex: FileTreeFolderUpdate] {
        var updates: [FileTreeNodeIndex: FileTreeFolderUpdate] = [:]
        for index in indexedNodeIndices() where !childIndices(of: index).isEmpty {
            updates[index] = .listing(node(at: index)!, children: childIndices(of: index).map { .existing($0) })
        }
        return updates
    }

    func rebuilt(removing removedIDs: [String]) throws -> FileTreeStore {
        var updates: [FileTreeNodeIndex: FileTreeFolderUpdate] = [:]
        let removed = Set(topLevelNodeIDs(from: removedIDs))
        for parentID in Set(removed.compactMap { parentID(of: $0) }) {
            let children = childIDs(of: parentID).filter { !removed.contains($0) }
            let folder = Self.repairingDirectoryRecord(try #require(node(id: parentID)))
            updates[try #require(nodeIndex(id: parentID))] = .listing(
                folder, children: children.map { .existing(nodeIndex(id: $0)!) }
            )
        }
        return try rebuilt(with: updates, cancellationCheck: {})
    }
}

/// An update that does not depend on the indices of one tree.
private indirect enum Update {
    enum Child {
        case existing(String)
        case node(FileNodeRecord)
        case subtree(FileTreeStore)
    }

    case listing(FileNodeRecord, [Child])
    case subtree(FileTreeStore)

    func update(in tree: FileTreeStore) -> FileTreeFolderUpdate {
        switch self {
        case .subtree(let contents): .subtree(contents)
        case .listing(let folder, let children):
            .listing(folder, children: children.map { child in
                switch child {
                case .existing(let id): .existing(tree.nodeIndex(id: id)!)
                case .node(let node): .node(node)
                case .subtree(let contents): .subtree(contents)
                }
            })
        }
    }
}

private extension [String: FileTreeFolderUpdate] {
    func keyed(in tree: FileTreeStore) -> [FileTreeNodeIndex: FileTreeFolderUpdate] {
        Dictionary<FileTreeNodeIndex, FileTreeFolderUpdate>(uniqueKeysWithValues: map { (tree.nodeIndex(id: $0)!, $1) })
    }
}

private func node(
    _ path: String, directory: Bool, size: Int64, dataSize: Int64? = nil, inode: UInt64, links: UInt64 = 1,
    clone: CloneIdentity? = nil, isSymbolicLink: Bool = false, isAccessible: Bool = true, isPackage: Bool = false,
    isSummarized: Bool = false, fileCount: Int = 0
) -> FileNodeRecord {
    FileNodeRecord(
        id: path, url: nil, name: path.split(separator: "/").last.map(String.init) ?? "/", isDirectory: directory,
        isSymbolicLink: isSymbolicLink, allocatedSize: size, dataAllocatedSize: dataSize, logicalSize: size / 2,
        descendantFileCount: fileCount, lastModified: nil, fileIdentity: FileIdentity(device: 1, inode: inode),
        linkCount: links, cloneIdentity: clone, isPackage: isPackage, isAccessible: isAccessible,
        isSelfAccessible: isAccessible, isSynthetic: false, isAutoSummarized: isSummarized
    )
}

/// Small trees in which equal sizes, equal names and shared storage are common.
private struct TreeGenerator {
    /// Among them are different spellings of the same name.
    private static let names = ["1", "2", "3", "e", "caf\u{E9}", "cafe\u{301}", "\u{AC00}", "\u{1100}\u{1161}", "1 1"]

    private let reusesNames: Bool
    private var random: SplitMix
    private var nextName = 0

    init(seed: UInt64, reusesNames: Bool = false) {
        self.reusesNames = reusesNames
        random = SplitMix(state: seed)
    }

    /// A name for a new child of a folder that has others already.
    private mutating func childPath(in folder: String, besides paths: inout Set<String>) -> String {
        if reusesNames {
            let path = "\(folder)/\(element(of: Self.names))"
            if paths.insert(path).inserted { return path }
        }
        let path = "\(folder)/\(uniqueNumber() + 10)"
        paths.insert(path)
        return path
    }

    mutating func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &random) < probability }
    mutating func number(below bound: Int) -> Int { Int.random(in: 0..<bound, using: &random) }
    mutating func element<Element>(of elements: [Element]) -> Element { elements.randomElement(using: &random)! }

    mutating func tree() -> FileTreeStore {
        contents(at: "/root", depth: 4)
    }

    mutating func removal(from tree: FileTreeStore) -> [String]? {
        let ids = tree.indexedNodeIDs().dropFirst()
        guard !ids.isEmpty else { return nil }
        return (0...number(below: 3)).map { _ in element(of: Array(ids)) }
    }

    mutating func updates(to tree: FileTreeStore) -> [String: Update] {
        let folders = tree.indexedNodeIndices().compactMap { tree.node(at: $0) }
            .filter { $0.isDirectory && !$0.isSymbolicLink }
        var updates: [String: Update] = [:]
        for _ in 0...number(below: 4) {
            let folder = element(of: folders)
            guard updates[folder.id] == nil else { continue }
            if folder.id != tree.rootID, chance(0.4) {
                updates[folder.id] = .subtree(
                    chance(0.5) ? contents(at: folder.id, depth: 2) : similarContents(of: folder.id, in: tree)
                )
            } else {
                updates[folder.id] = .listing(
                    node(
                        folder.id, directory: true, size: 0, inode: 1, isAccessible: chance(0.9), isPackage: chance(0.2)
                    ),
                    children(of: folder.id, in: tree)
                )
            }
        }
        return updates
    }

    /// Keeps most children, as when a folder was read again.
    private mutating func children(of folderID: String, in tree: FileTreeStore) -> [Update.Child] {
        guard chance(0.95) else { return [] }
        var children: [Update.Child] = []
        var paths = Set<String>()
        for child in tree.children(of: folderID).shuffled(using: &random) where chance(0.8) {
            paths.insert(child.id)
            if child.isDirectory {
                children.append(chance(0.8) ? .existing(child.id) : .subtree(similarContents(of: child.id, in: tree)))
            } else if chance(0.8) {
                children.append(.node(child.replacingAllocatedSize(child.unduplicatedAllocatedSize)))
            } else {
                // The same file under another name.
                let name = "\(folderID)/renamed-\(uniqueNumber())"
                children.append(.node(node(
                    name, directory: false, size: child.unduplicatedAllocatedSize, dataSize: child.dataAllocatedSize,
                    inode: 1_000, links: 1, clone: child.cloneIdentity
                )))
            }
        }
        for _ in 0..<number(below: 3) {
            let path = childPath(in: folderID, besides: &paths)
            children.append(chance(0.3) ? .subtree(contents(at: path, depth: 1)) : .node(file(at: path)))
        }
        return children
    }

    /// A new scan of the folder, in which shared storage is assigned as if there was nothing else.
    private mutating func similarContents(of folderID: String, in tree: FileTreeStore) -> FileTreeStore {
        let previous = tree.subtree(rootedAt: folderID)!
        guard previous.nodeCount > 1, chance(0.7) else { return previous }
        let ids = Array(previous.indexedNodeIDs().dropFirst())
        return try! previous.rebuilt(removing: [element(of: ids)])
    }

    private mutating func contents(at path: String, depth: Int) -> FileTreeStore {
        var childrenByID: [String: [FileNodeRecord]] = [:]
        var summaries: [String: SharedAllocationDeduplicator.Summary] = [:]
        let isEmpty = depth < 4 && chance(0.1)
        if depth < 4, chance(0.15) {
            let (folder, summary) = summarizedFolder(at: path)
            var store = FileTreeStore(root: folder)
            store.summarizedAllocations[path] = summary
            return try! store.rebuilt(with: [:], cancellationCheck: {})
        }
        func add(_ path: String, _ depth: Int, _ generator: inout Self) {
            var children: [FileNodeRecord] = []
            var paths = Set<String>()
            for _ in 0..<(1 + generator.number(below: 5)) {
                let child = generator.childPath(in: path, besides: &paths)
                if depth > 0, generator.chance(0.45) {
                    if generator.chance(0.15) {
                        let (folder, summary) = generator.summarizedFolder(at: child)
                        children.append(folder)
                        summaries[child] = summary
                    } else {
                        children.append(node(
                            child, directory: true, size: 0, inode: 1, isAccessible: generator.chance(0.95),
                            isPackage: generator.chance(0.2)
                        ))
                        if generator.chance(0.9) { add(child, depth - 1, &generator) }
                    }
                } else {
                    children.append(generator.file(at: child))
                }
            }
            childrenByID[path] = children
        }
        if !isEmpty { add(path, depth, &self) }
        var store = FileTreeStore(root: node(path, directory: true, size: 0, inode: 1), childrenByID: childrenByID)
        store.summarizedAllocations = summaries
        return try! store.rebuilt(with: store.sortingUpdates, cancellationCheck: {})
    }

    private mutating func file(at path: String) -> FileNodeRecord {
        let shared = sharedFile()
        return node(
            path, directory: false, size: shared.size, dataSize: shared.dataSize, inode: shared.inode,
            links: shared.links, clone: shared.clone, isSymbolicLink: chance(0.05), isAccessible: chance(0.95)
        ).sharingPath(ofParent: String(path[..<path.lastIndex(of: "/")!]))
    }

    private mutating func sharedFile() -> (size: Int64, dataSize: Int64, inode: UInt64, links: UInt64, clone: CloneIdentity?) {
        let clone = chance(0.4) ? CloneIdentity(device: 1, cloneID: UInt64(number(below: 5))) : nil
        let isLinked = chance(0.3)
        let size = Int64(number(below: 5)) * 100
        return (size, max(size - Int64(number(below: 2)) * 50, 0), UInt64(isLinked ? number(below: 5) : 1_000 + uniqueNumber()), isLinked ? 3 : 1, clone)
    }

    private mutating func summarizedFolder(at path: String) -> (FileNodeRecord, SharedAllocationDeduplicator.Summary?) {
        var claims = SharedAllocationOwnerAccumulator()
        let folderSize = Int64(number(below: 2)) * 50
        var size = folderSize
        let count = 1 + number(below: 5)
        for _ in 0..<count {
            let shared = sharedFile()
            size += shared.size
            guard shared.links > 1 || shared.clone != nil else { continue }
            claims.recordSummarizedMember(SharedAllocationClaim(
                hardLinkIdentity: shared.links > 1 ? FileIdentity(device: 1, inode: shared.inode) : nil,
                cloneIdentity: shared.clone, ownerNodeID: path, path: "\(path)/\(uniqueNumber())",
                allocatedSize: shared.size, cloneAllocatedSize: shared.dataSize, linkCount: shared.links
            ))
        }
        let isPackage = chance(0.5)
        let folder = node(
            path, directory: true, size: size, inode: 1, isAccessible: chance(0.95),
            isPackage: isPackage, isSummarized: !isPackage, fileCount: count
        )
        return (folder, SharedAllocationDeduplicator.Summary(claims: claims, minimumAllocatedSize: folderSize))
    }

    private mutating func uniqueNumber() -> Int {
        nextName += 1
        return nextName
    }
}
