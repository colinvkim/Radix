import Foundation
import Testing
import os

@testable import RadixCore

/// Compares search and sorting with short implementations that do the obvious thing.
struct FileSearchReferenceTests {
    private static let plainPieces = [
        "a", "A", "ab", "B", "b", "file", "older", "Z", "z", "0", "1", "02", "10", "2", ".", "-", "_", " ", "~",
    ]
    private static let unusualPieces = [
        "é", "e\u{301}", "ö", "한", "\u{1112}\u{1161}\u{11AB}", "ß", "ﬁ", "İ", "ı", "Σ", "ς", "\u{212A}", "\u{037E}",
        "\u{200D}", "\u{034F}", "\u{FE0F}", "👩‍💻", "👍🏽", "\r", "\n", "\\", "%41", "#", ";", "\t",
        "12345678901234567890",
    ]

    @Test(arguments: 0..<8)
    func testRandomTreesMatchReference(seed: UInt64) async throws {
        var random = SplitMix(state: seed)
        for _ in 0..<12 {
            let store = Self.randomStore(nodeCount: 60, unusualPieces: Self.unusualPieces, using: &random)
            var stores = [store]
            if let folder = store.indexedNodeIndices().compactMap({ store.node(at: $0) })
                .filter({ store.containsChildren(id: $0.id) }).randomElement(using: &random),
               let scope = try store.logicalScope(rootedAt: folder.id, cancellationCheck: {}) {
                stores.append(scope)
            }
            for store in stores {
                let service = FileSearchService()
                let snapshotID = UUID()
                for _ in 0..<25 {
                    try await Self.expectReferenceResults(
                        for: Self.randomQuery(in: store, using: &random),
                        sortOrder: Self.randomSortOrder(using: &random),
                        hiding: Self.randomHiddenIDs(in: store, using: &random),
                        in: store,
                        service: service,
                        snapshotID: snapshotID
                    )
                }
            }
        }
    }

    /// Large enough that folders and the files in them land in different chunks, and
    /// that the sort runs in parallel and trusts the approximate order.
    ///
    /// `localizedStandardCompare` contradicts itself for a few names that mix unusual
    /// characters, so many of those have no single correct order.
    @Test
    func testLargeTreeMatchesReference() async throws {
        var random = SplitMix(state: 99)
        let store = Self.randomStore(
            nodeCount: FileSearchIndex.chunkSize + 15_000,
            unusualPieces: ["é", "ö", "ß"],
            using: &random
        )
        let service = FileSearchService()
        let snapshotID = UUID()
        for text in ["", "b/a"] {
            try await Self.expectReferenceResults(
                for: FileBrowserQuery(
                    text: text,
                    allocatedSize: text.isEmpty ? .init(relation: .atLeast, bytes: 1) : nil
                ),
                sortOrder: [FileNodeTableComparator(field: .allocatedSize, order: .reverse)],
                hiding: [],
                in: store,
                service: service,
                snapshotID: snapshotID
            )
        }
    }

    /// The same service searches a tree, its updates and then the tree itself again.
    @Test(arguments: 0..<8)
    func testUpdatedTreesMatchReference(seed: UInt64) async throws {
        var random = SplitMix(state: 1_000 + seed)
        for _ in 0..<4 {
            let original = Self.randomStore(nodeCount: 80, unusualPieces: Self.unusualPieces, using: &random)
            let service = FileSearchService()
            var stores = [original]
            for step in 0..<6 {
                stores.append(try Self.randomUpdate(of: stores.last!, step: step, using: &random))
            }
            #expect(stores.contains { $0.sharedTree != nil })
            for store in stores + [stores[2], original] {
                for _ in 0..<8 {
                    try await Self.expectReferenceResults(
                        for: Self.randomQuery(in: store, using: &random),
                        sortOrder: Self.randomSortOrder(using: &random),
                        hiding: Self.randomHiddenIDs(in: store, using: &random),
                        in: store,
                        service: service,
                        snapshotID: UUID()
                    )
                }
                if Bool.random(using: &random) { await service.pruneIndexes(keeping: store) }
            }
        }
    }

    /// Removing something without a size leaves the folder around it as it was.
    @Test
    func testRemovedEmptyItemIsNotFound() async throws {
        let items = ["a", "ab"].map { makeTestDirectoryNode(id: "/root/\($0)", name: $0, children: []) }
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: items)
        let tree = try FileTreeStore(root: root, childrenByID: [root.id: items]).rebuilt(with: [:], cancellationCheck: {})
        let service = FileSearchService()
        for (tree, expected) in [
            (tree, ["/root/a", "/root/ab"]),
            (try tree.removingSubtrees(rootedAt: ["/root/a"], cancellationCheck: {}), ["/root/ab"]),
        ] {
            for query in [FileBrowserQuery(text: "a"), FileBrowserQuery(text: "root/a"), FileBrowserQuery(itemKind: .folder)] {
                let results = try await service.search(snapshotID: UUID(), treeStore: tree, query: query, sortOrder: [])
                #expect(results.map(\.id) == expected)
            }
        }
    }

    @Test
    func testLargeUpdatedTreeMatchesReference() async throws {
        var random = SplitMix(state: 98)
        let original = Self.randomStore(
            nodeCount: FileSearchIndex.chunkSize + 500, unusualPieces: ["é", "ö", "ß"], using: &random
        )
        let service = FileSearchService()
        var store = original
        for step in 0..<2 {
            for text in ["", "b/a"] {
                try await Self.expectReferenceResults(
                    for: FileBrowserQuery(
                        text: text, allocatedSize: text.isEmpty ? .init(relation: .atLeast, bytes: 1) : nil
                    ),
                    sortOrder: [FileNodeTableComparator(field: .allocatedSize, order: .reverse)],
                    hiding: [],
                    in: store,
                    service: service,
                    snapshotID: UUID()
                )
            }
            store = try Self.randomUpdate(of: store, step: step, using: &random)
        }
        #expect(store.sharedTree?.tree.contentID == original.contentID)
    }

    @Test
    func testCertainOrderMatchesLocalizedStandardCompare() {
        let order = ApproximateTextOrder()
        var random = SplitMix(state: 7)
        var certainCount = 0
        for _ in 0..<40_000 {
            let start = Self.randomText(maximumPieceCount: 3, using: &random)
            let lhs = start + Self.randomText(maximumPieceCount: 4, using: &random)
            let rhs = start + Self.randomText(maximumPieceCount: 4, using: &random)
            let result = order.compare(lhs, rhs)
            guard result.isCertain else { continue }
            certainCount += 1
            #expect(
                lhs.localizedStandardCompare(rhs).rawValue == result.order.signum(),
                "\(lhs.debugDescription) and \(rhs.debugDescription)"
            )
        }
        // Some languages, such as Danish, sort pairs of letters as one.
        if order.compare("a", "b").isCertain { #expect(certainCount > 5_000) }
    }

    /// `localizedStandardCompare` puts "a２" before "ä1" and "ä1" before "a２". Sorting
    /// must still finish and keep every row.
    @Test
    func testContradictoryNamesDoNotStallSorting() throws {
        let names = (0..<FileNodeSorting.maximumCountForDirectSort).map(String.init)
            + ["a２", "b", "ä1", "0０", "００", "000"]
        let nodes = ["/a", "/b"].flatMap { folder in
            names.map { makeTestFileNode(id: "\(folder)/\($0)", name: $0) }
        }

        let sorted = try FileBrowserResults.sorted(nodes, sortOrder: [FileNodeTableComparator(field: .name)])

        #expect(sorted.count == nodes.count)
        #expect(Set(sorted.map(\.id)) == Set(nodes.map(\.id)))
    }

    /// Folding removes the accent and joins U+0600 with the "/" after it. The random
    /// tests leave that out, because a complete folded path no longer has that "/".
    @Test
    func testSeparatorThatFoldingJoinsStillMatches() async throws {
        let child = makeTestFileNode(id: "/root/a\u{0600}\u{0301}/x", name: "x")
        let accented = makeTestFileNode(id: "/root/a\u{0600}\u{0301}/xé", name: "xé")
        let renamed = makeTestFileNode(id: "/root/a\u{0600}\u{0301}/xy", name: "other")
        let folder = makeTestDirectoryNode(id: "/root/a\u{0600}\u{0301}", name: "a\u{0600}\u{0301}", children: [child, accented, renamed])
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [folder])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [folder], folder.id: [child, accented, renamed]])

        for (text, expected) in [
            ("/x", [child, accented, renamed]), ("/xé", [accented]),
            ("/a\u{0600}\u{0301}/x", [child, accented, renamed]),
        ] {
            let results = try await FileSearchService().search(
                snapshotID: UUID(), treeStore: store, query: FileBrowserQuery(text: text), sortOrder: []
            )
            #expect(Set(results.map(\.id)) == Set(expected.map(\.id)), "\(text.debugDescription)")
        }
    }

    /// Two regional indicators in a row are one character, a flag.
    @Test
    func testCharactersThatJoinAcrossTheSeparatorDoNotMatchOthers() async throws {
        let child = makeTestFileNode(id: "/🇨/猫/x", name: "x")
        let cat = makeTestDirectoryNode(id: "/🇨/猫", name: "猫", children: [child])
        let folder = makeTestDirectoryNode(id: "/🇨", name: "🇨", children: [cat])
        let root = makeTestDirectoryNode(id: "/", name: "/", children: [folder])
        let store = FileTreeStore(root: root, childrenByID: ["/": [folder], folder.id: [cat], cat.id: [child]])

        for (text, expected) in [("🇨/🇦", []), ("🇨/猫", [cat, child])] {
            let results = try await FileSearchService().search(
                snapshotID: UUID(), treeStore: store, query: FileBrowserQuery(text: text), sortOrder: []
            )
            #expect(Set(results.map(\.id)) == Set(expected.map(\.id)), "\(text)")
        }
    }

    @Test(arguments: 0..<4)
    func testNamesFoldTogetherLikeAlone(seed: UInt64) {
        var random = SplitMix(state: seed)
        for _ in 0..<200 {
            let names = (0..<20).map { _ in Self.randomText(maximumPieceCount: 3, using: &random) }
                .filter { seed.isMultiple(of: 2) || !$0.contains { $0.isNewline } }
            let folded = SearchNormalizer.normalize(names)
            #expect(folded.map { Array($0.utf8) } == names.map { Array(SearchNormalizer.normalize($0).utf8) })
        }
    }

    /// Cancels in the middle of sorting the first parts, each of which takes about
    /// 100,000 comparisons.
    @Test
    func testParallelSortStopsSoonAfterCancellation() {
        var numbers = (0..<150_000).map { $0 &* 7_919 % 150_001 }
        let cancellation = ParallelCancellation()
        let comparisonCount = OSAllocatedUnfairLock(initialState: 0)

        #expect(throws: CancellationError.self) {
            try ParallelWork.sort(&numbers, cancellation: cancellation) { lhs, rhs in
                let count = comparisonCount.withLock { count in
                    count += 1
                    return count
                }
                if count == 1_000 { cancellation.cancel() }
                return lhs < rhs
            }
        }

        #expect(comparisonCount.withLock { $0 } < 50_000)
    }

    // MARK: - Reference

    private static func expectReferenceResults(
        for query: FileBrowserQuery,
        sortOrder: [FileNodeTableComparator],
        hiding hiddenIDs: Set<String>,
        in store: FileTreeStore,
        service: FileSearchService,
        snapshotID: UUID
    ) async throws {
        let nodes = store.indexedNodeIndices().compactMap { store.node(at: $0) }
        let hiddenNodes = store.preparedNodeSet(for: hiddenIDs)
        let matches = nodes.filter {
            $0.id != store.rootID && query.isActive && referenceMatches($0, query)
                && !store.isNodeOrDescendant($0.id, of: hiddenNodes)
        }
        let results = try await service.search(
            snapshotID: snapshotID,
            treeStore: store,
            query: query,
            sortOrder: sortOrder,
            excludingSubtreesRootedAt: hiddenIDs
        )
        let expected = referenceSorted(matches, by: sortOrder, in: store).map(\.id)
        expectSameIDs(results.map(\.id), expected, "\(query) \(sortOrder)")

        let currentContents = try FileBrowserResults.filteredAndSortedCurrentContents(
            nodes.filter { $0.id != store.rootID && !store.isNodeOrDescendant($0.id, of: hiddenNodes) },
            query: query,
            sortOrder: sortOrder,
            fileTreeStore: store
        )
        if query.isActive { expectSameIDs(currentContents.map(\.id), expected, "\(query) \(sortOrder)") }

        let projection = FileBrowserDisplayProjection(nodes: results, cancellationCheck: {})
        for (row, id) in expected.enumerated().prefix(100) { #expect(projection.rowsByNodeID[id] == row) }
        #expect(projection.rowsByNodeID[store.rootID] == nil)
    }

    /// Reports the first difference instead of thousands of paths.
    private static func expectSameIDs(_ ids: [String], _ expected: [String], _ context: String) {
        #expect(ids.count == expected.count, "\(context)")
        if let row = zip(ids, expected).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
            Issue.record("Row \(row) is \(ids[row].debugDescription), not \(expected[row].debugDescription): \(context)")
        }
    }

    private static func referenceMatches(_ node: FileNodeRecord, _ query: FileBrowserQuery) -> Bool {
        if let size = query.allocatedSize, !size.matches(node.allocatedSize) { return false }
        if let kind = query.itemKind {
            guard !node.isSymbolicLink, !node.isSynthetic else { return false }
            guard kind == (node.isPackage ? .package : node.isDirectory ? .folder : .file) else { return false }
        }
        let text = SearchNormalizer.normalize(query.trimmedText)
        if text.isEmpty || SearchNormalizer.normalize("\(node.displayName)\n\(node.itemKind)").contains(text) {
            return true
        }
        guard query.trimmedText.contains("/") || query.trimmedText.contains("\\") else { return false }
        return SearchNormalizer.normalize(node.url.path).contains(text.replacingOccurrences(of: "\\", with: "/"))
    }

    private static func referenceSorted(
        _ nodes: [FileNodeRecord],
        by sortOrder: [FileNodeTableComparator],
        in store: FileTreeStore
    ) -> [FileNodeRecord] {
        guard !sortOrder.isEmpty else { return nodes }
        func fileCount(_ node: FileNodeRecord) -> Int {
            FileBrowserPackageContents.areHidden(for: node, fileTreeStore: store) ? 0 : node.descendantFileCount
        }
        return nodes.enumerated().sorted { lhs, rhs in
            for comparator in sortOrder {
                var result = comparator.compare(lhs.element, rhs.element)
                if comparator.field == .descendantFileCount {
                    let counts = FileNodeSortComparison.compare(fileCount(lhs.element), fileCount(rhs.element))
                    result = FileNodeSortComparison.applying(comparator.order, to: counts)
                }
                if result != .orderedSame { return result == .orderedAscending }
            }
            for (lhsText, rhsText) in [
                (lhs.element.displayName, rhs.element.displayName), (lhs.element.id, rhs.element.id),
            ] {
                let result = lhsText.localizedStandardCompare(rhsText)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    // MARK: - Random input

    private static func randomText(
        maximumPieceCount: Int,
        unusualPieces: [String] = unusualPieces,
        using random: inout SplitMix
    ) -> String {
        (0..<Int.random(in: 1...maximumPieceCount, using: &random))
            .map { _ in
                // Mostly plain names, as on a real disk.
                (Int.random(in: 0..<3, using: &random) == 0 ? unusualPieces : plainPieces)
                    .randomElement(using: &random)!
            }.joined()
    }

    private static func randomStore(
        nodeCount: Int,
        unusualPieces: [String],
        using random: inout SplitMix
    ) -> FileTreeStore {
        let rootID = ["/", "/root", "/root/é"].randomElement(using: &random)!
        var folders = [rootID]
        var childrenByID: [String: [FileNodeRecord]] = [:]
        var usedIDs: Set<String> = [rootID]
        while usedIDs.count < nodeCount {
            let parent = folders.randomElement(using: &random)!
            let name = randomText(
                maximumPieceCount: nodeCount > 1_000 ? 7 : 3,
                unusualPieces: unusualPieces,
                using: &random
            )
            let id = (parent.hasSuffix("/") ? parent : parent + "/") + name
            guard usedIDs.insert(id).inserted else { continue }
            let isFolder = Int.random(in: 0..<5, using: &random) == 0
            let isUnusual = Int.random(in: 0..<12, using: &random) == 0
            let url: URL? = switch Int.random(in: 0..<16, using: &random) {
            case 0: URL(filePath: "/elsewhere/\(name)")
            case 1: URL(string: "relative-node")
            case 2..<8: URL(filePath: id)
            default: nil
            }
            childrenByID[parent, default: []].append(node(
                id: id, url: url, name: isUnusual ? "Other é" : name, isFolder: isFolder, using: &random
            ))
            if isFolder { folders.append(id) }
        }
        let root = node(id: rootID, url: nil, name: "root", isFolder: true, isPlain: true, using: &random)
        return FileTreeStore(root: root, childrenByID: childrenByID)
    }

    /// Removes, adds and changes items in a few folders, or removes some with all below them.
    private static func randomUpdate(
        of store: FileTreeStore, step: Int, using random: inout SplitMix
    ) throws -> FileTreeStore {
        let indices = store.indexedNodeIndices()
        if Int.random(in: 0..<4, using: &random) == 0 {
            let id = store.node(at: indices.dropFirst().randomElement(using: &random)!)!.id
            return try store.removingSubtrees(rootedAt: [id], cancellationCheck: {})
        }
        var updates: [FileTreeNodeIndex: FileTreeFolderUpdate] = [:]
        let folders = indices.filter { store.node(at: $0)!.isDirectory }
        for number in 0..<3 {
            let folder = folders.randomElement(using: &random)!
            let record = store.node(at: folder)!
            var children = store.childIndices(of: folder)
                .filter { _ in Int.random(in: 0..<8, using: &random) != 0 }
                .map { child -> FileTreeFolderUpdate.Child in
                    let isFolder = store.node(at: child)!.isDirectory
                    guard !isFolder, Bool.random(using: &random) else { return .existing(child) }
                    return .node(store.node(at: child)!.replacingAllocatedSize(4_096))
                }
            for _ in 0..<Int.random(in: 0..<3, using: &random) {
                let name = "\(step)-\(number)-\(children.count)" + randomText(maximumPieceCount: 3, using: &random)
                children.append(.node(node(
                    id: (record.id.hasSuffix("/") ? record.id : record.id + "/") + name,
                    url: nil, name: name, isFolder: Bool.random(using: &random), using: &random
                )))
            }
            updates[folder] = .listing(record, children: children)
        }
        return try store.applying(updates, cancellation: ParallelCancellation())
    }

    private static func node(
        id: String,
        url: URL?,
        name: String,
        isFolder: Bool,
        isPlain: Bool = false,
        using random: inout SplitMix
    ) -> FileNodeRecord {
        func occasionally() -> Bool { !isPlain && Int.random(in: 0..<10, using: &random) == 0 }
        return FileNodeRecord(
            id: id,
            url: url,
            name: name,
            isDirectory: isFolder,
            isSymbolicLink: !isFolder && occasionally(),
            allocatedSize: Int64.random(in: 0..<4, using: &random) * 4_096,
            logicalSize: 1,
            descendantFileCount: Int.random(in: 0..<3, using: &random),
            lastModified: occasionally()
                ? nil : Date(timeIntervalSinceReferenceDate: Double.random(in: -2...2, using: &random).rounded()),
            isPackage: isFolder && occasionally(),
            isAccessible: true,
            isSelfAccessible: true,
            isSynthetic: !isFolder && occasionally(),
            isAutoSummarized: isFolder && occasionally()
        )
    }

    private static func randomQuery(in store: FileTreeStore, using random: inout SplitMix) -> FileBrowserQuery {
        let index = store.indexedNodeIndices().randomElement(using: &random)!
        let node = store.node(at: index)!
        let source = Array([
            node.url.path, node.url.path, node.id, "\(node.displayName)\n\(node.itemKind)", node.name,
        ].randomElement(using: &random)!)
        var text = ""
        if !source.isEmpty {
            let start = Int.random(in: 0..<source.count, using: &random)
            text = String(source[start..<Int.random(in: start...min(source.count, start + 8), using: &random)])
        }
        switch Int.random(in: 0..<10, using: &random) {
        case 0: text = randomText(maximumPieceCount: 2, using: &random)
        case 1: text = text.replacingOccurrences(of: "/", with: "\\")
        case 2: text = text.uppercased()
        default: break
        }
        return FileBrowserQuery(
            text: text,
            itemKind: Int.random(in: 0..<5, using: &random) == 0
                ? [.file, .folder, .package].randomElement(using: &random) : nil,
            allocatedSize: Int.random(in: 0..<5, using: &random) == 0
                ? .init(relation: [.greaterThan, .atLeast, .lessThan, .atMost].randomElement(using: &random)!, bytes: 4_096)
                : nil
        )
    }

    private static func randomSortOrder(using random: inout SplitMix) -> [FileNodeTableComparator] {
        (0..<Int.random(in: 0...3, using: &random)).map { _ in
            FileNodeTableComparator(
                field: [.name, .allocatedSize, .itemKind, .descendantFileCount, .lastModified]
                    .randomElement(using: &random)!,
                order: Bool.random(using: &random) ? .forward : .reverse
            )
        }
    }

    private static func randomHiddenIDs(in store: FileTreeStore, using random: inout SplitMix) -> Set<String> {
        guard Int.random(in: 0..<4, using: &random) == 0 else { return [] }
        let indices = store.indexedNodeIndices().dropFirst()
        return Set((0..<2).compactMap { _ in indices.randomElement(using: &random).flatMap { store.node(at: $0)?.id } })
    }
}
