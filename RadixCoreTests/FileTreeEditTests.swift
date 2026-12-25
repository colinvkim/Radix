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

private extension FileTreeStore {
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
    clone: CloneIdentity? = nil, isSymbolicLink: Bool = false, isAccessible: Bool = true, isSummarized: Bool = false,
    fileCount: Int = 0
) -> FileNodeRecord {
    FileNodeRecord(
        id: path, url: nil, name: path.split(separator: "/").last.map(String.init) ?? "/", isDirectory: directory,
        isSymbolicLink: isSymbolicLink, allocatedSize: size, dataAllocatedSize: dataSize, logicalSize: size / 2,
        descendantFileCount: fileCount, lastModified: nil, fileIdentity: FileIdentity(device: 1, inode: inode),
        linkCount: links, cloneIdentity: clone, isPackage: false, isAccessible: isAccessible,
        isSelfAccessible: isAccessible, isSynthetic: false, isAutoSummarized: isSummarized
    )
}

/// Small trees in which equal sizes, equal names and shared storage are common.
private struct TreeGenerator {
    private var random: SplitMix
    private var nextName = 0

    init(seed: UInt64) { random = SplitMix(state: seed) }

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
                    node(folder.id, directory: true, size: 0, inode: 1, isAccessible: chance(0.9)),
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
        for child in tree.children(of: folderID).shuffled(using: &random) where chance(0.8) {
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
            let path = "\(folderID)/new-\(uniqueNumber())"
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
            for _ in 0..<(1 + generator.number(below: 5)) {
                let child = "\(path)/\(generator.uniqueNumber())"
                if depth > 0, generator.chance(0.45) {
                    if generator.chance(0.15) {
                        let (folder, summary) = generator.summarizedFolder(at: child)
                        children.append(folder)
                        summaries[child] = summary
                    } else {
                        children.append(node(
                            child, directory: true, size: 0, inode: 1, isAccessible: generator.chance(0.95)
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
        )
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
        let folder = node(
            path, directory: true, size: size, inode: 1, isAccessible: chance(0.95), isSummarized: true, fileCount: count
        )
        return (folder, SharedAllocationDeduplicator.Summary(claims: claims, minimumAllocatedSize: folderSize))
    }

    private mutating func uniqueNumber() -> Int {
        nextName += 1
        return nextName
    }
}
