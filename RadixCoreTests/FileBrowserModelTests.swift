import Combine
import Foundation
import Testing

@testable import RadixCore

extension FileBrowserModel {
    @MainActor
    fileprivate func setActiveSearchText(_ text: String) {
        var query = activeQuery
        query.text = text
        setActiveQuery(query)
    }
}

struct FileBrowserModelTests {
    @MainActor
    @Test
    func testCurrentContentsSortsFiltersAndFindsDisplayedNodes() {
        let small = makeTestFileNode(id: "/root/small.txt", name: "small.txt", size: 10)
        let large = makeTestFileNode(id: "/root/large.log", name: "large.log", size: 30)
        let nested = makeTestFileNode(id: "/root/Folder/nested.txt", name: "nested.txt", size: 20)
        let folder = makeTestDirectoryNode(id: "/root/Folder", name: "Folder", children: [nested])
        let model = FileBrowserModel()

        model.updateContent(makeBrowserTestNavigation(children: [small, large, folder]).browserContent())

        #expect(model.displayedNodes.map(\.id) == [large.id, folder.id, small.id])
        #expect(model.displayedNode(id: large.id)?.name == "large.log")

        model.setActiveSearchText("small")
        #expect(model.displayedNodes.map(\.id) == [small.id])

        model.setActiveSearchText("")
        model.setSortOrder([FileNodeTableComparator(field: .name)])
        #expect(model.displayedNodes.map(\.id) == [folder.id, large.id, small.id])
    }

    @MainActor
    @Test
    func testCurrentContentsRefreshesRowsWhenIDsStayTheSame() throws {
        let small = makeTestFileNode(id: "/root/small.txt", name: "small.txt", size: 10)
        let large = makeTestFileNode(id: "/root/large.log", name: "large.log", size: 30)
        let model = FileBrowserModel()
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [small, large])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [small, large]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let navigation = makeBrowserTestNavigation(snapshot: snapshot)

        model.updateContent(navigation.browserContent())
        #expect(model.displayedNodes.map(\.id) == [large.id, small.id])
        #expect(model.displayedNode(id: small.id)?.allocatedSize == 10)

        let resizedSmall = makeTestFileNode(id: small.id, name: small.name, size: 100)
        let replacementRoot = makeTestDirectoryNode(id: root.id, name: root.name, children: [resizedSmall, large])
        let replacementStore = FileTreeStore(root: replacementRoot, childrenByID: [root.id: [resizedSmall, large]])
        let updatedSnapshot = try #require(snapshot.replacingNode(id: root.id, with: replacementStore))
        navigation.updateScanContext(snapshot: updatedSnapshot)
        var publishedChange = false
        let subscription = model.objectWillChange.sink { _ in publishedChange = true }
        withExtendedLifetime(subscription) {
            model.updateContent(navigation.browserContent())
        }

        #expect(publishedChange)
        #expect(model.displayedNodes.map(\.id) == [small.id, large.id])
        #expect(model.displayedNode(id: small.id)?.allocatedSize == 100)
    }

    @Test(arguments: [
        (".pdf", ["/root/reports/quarterly.pdf", "/root/docs/resume.pdf"]),
        ("resume", ["/root/docs/resume.pdf"]),
        ("report", ["/root/reports/quarterly.pdf"]),
        ("/library/caches", ["/root/Library/Caches/cache.db"]),
        ("\\library\\caches", ["/root/Library/Caches/cache.db"]),
        ("Library", []),
        (String(repeating: "한", count: 12).decomposedStringWithCanonicalMapping, ["/root/korean"]),
    ])
    func testCurrentContentsAndEntireScanSearchUseSameNormalizedRules(query: String, expectedIDs: [String]) async throws
    {
        let resume = makeTestFileNode(id: "/root/docs/resume.pdf", name: "Résumé.pdf", size: 10)
        let report = makeTestFileNode(id: "/root/reports/quarterly.pdf", name: "REPORT.PDF", size: 20)
        let cache = makeTestFileNode(id: "/root/Library/Caches/cache.db", name: "cache.db", size: 30)
        let ignored = makeTestFileNode(id: "/root/other.bin", name: "other.bin", size: 40)
        let korean = makeTestFileNode(id: "/root/korean", name: String(repeating: "한", count: 12), size: 1)
        let nodes = [resume, report, cache, ignored, korean]
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: nodes)
        let store = FileTreeStore(root: root, childrenByID: [root.id: nodes])
        let service = FileSearchService()
        let snapshotID = UUID()
        let sortOrder = [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]
        let currentContentsResults = try FileBrowserResults.filteredAndSortedCurrentContents(
            nodes,
            query: FileBrowserQuery(text: query),
            sortOrder: sortOrder,
            fileTreeStore: store
        )
        let entireScanResults = try await service.search(
            snapshotID: snapshotID,
            treeStore: store,
            query: FileBrowserQuery(text: query),
            sortOrder: sortOrder
        )

        #expect(currentContentsResults.map(\.id) == expectedIDs, "Current contents query: \(query)")
        #expect(entireScanResults.map(\.id) == expectedIDs, "Entire scan query: \(query)")
    }

    @Test(arguments: [
        ("/root/\u{FE0F}x", "/root/\u{FE0F}x", "\u{FE0F}x", ["/root/\u{FE0F}x"]),
        ("/root/\u{034F}x", "/root/\u{034F}x", "\u{034F}x", ["/root/\u{034F}x"]),
        ("imported-child", "/detached/\u{FE0F}x", "\u{FE0F}x", ["imported-child"]),
        ("imported-child", "/detached/\u{034F}x", "\u{034F}x", ["imported-child"]),
    ])
    func testPathSearchMatchesNamesBeginningWithCombiningMarks(
        id: String,
        path: String,
        name: String,
        expectedIDs: [String]
    ) async throws {
        let file = makeSearchTestFileNode(id: id, path: path, name: name)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [file])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [file]])
        let query = FileBrowserQuery(text: "/x")
        let currentContentsResults = try FileBrowserResults.filteredAndSortedCurrentContents(
            [file],
            query: query,
            sortOrder: [],
            fileTreeStore: store
        )
        let entireScanResults = try await FileSearchService().search(
            snapshotID: UUID(),
            treeStore: store,
            query: query,
            sortOrder: []
        )

        #expect(currentContentsResults.map(\.id) == expectedIDs)
        #expect(entireScanResults.map(\.id) == expectedIDs)
    }

    @Test(arguments: [
        ("a", "\u{200D}x", "a/", [] as [String]),
        ("a", "\u{200D}x", "a/\u{200D}x/", ["/root/a/\u{200D}x/target"]),
        ("x\u{0600}", "a", "/a", [] as [String]),
        ("x\u{0600}", "a", "x\u{0600}/a/", ["/root/x\u{0600}/a/target"]),
    ])
    func testPathSearchPreservesGraphemeBoundariesAcrossDirectories(
        outerName: String,
        innerName: String,
        queryText: String,
        expectedIDs: [String]
    ) async throws {
        let file = makeTestFileNode(id: "/root/\(outerName)/\(innerName)/target", name: "target")
        let inner = makeTestDirectoryNode(id: "/root/\(outerName)/\(innerName)", name: innerName, children: [file])
        let outer = makeTestDirectoryNode(id: "/root/\(outerName)", name: outerName, children: [inner])
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [outer])
        let store = FileTreeStore(
            root: root,
            childrenByID: [root.id: [outer], outer.id: [inner], inner.id: [file]]
        )
        let query = FileBrowserQuery(text: queryText)
        let currentContentsResults = try FileBrowserResults.filteredAndSortedCurrentContents(
            [file], query: query, sortOrder: [], fileTreeStore: store
        )
        let entireScanResults = try await FileSearchService().search(
            snapshotID: UUID(), treeStore: store, query: query, sortOrder: []
        )

        #expect(currentContentsResults.map(\.id) == expectedIDs)
        #expect(entireScanResults.map(\.id) == expectedIDs)
    }

    @Test
    func testEntireScanSearchCannotObserveLogicalScopeSiblings() async throws {
        let visible = makeTestFileNode(
            id: "/root/Home/report-visible.pdf",
            name: "report-visible.pdf",
            size: 20
        )
        let home = makeTestDirectoryNode(id: "/root/Home", name: "Home", children: [visible])
        let outside = makeTestFileNode(
            id: "/root/report-outside.pdf",
            name: "report-outside.pdf",
            size: 30
        )
        let unrelatedNodes = (0..<4_100).map { offset in
            makeTestFileNode(
                id: "/root/unrelated-\(offset).dat",
                name: "unrelated-\(offset).dat",
                size: 1
            )
        }
        let rootChildren = [home, outside] + unrelatedNodes
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: rootChildren)
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: rootChildren,
                home.id: [visible],
            ])
        let scope = try #require(store.logicalScope(rootedAt: home.id))
        let service = FileSearchService()
        let snapshotID = UUID()

        let metadataResults = try await service.search(
            snapshotID: snapshotID,
            treeStore: scope,
            query: FileBrowserQuery(allocatedSize: .init(relation: .atLeast, bytes: 0)),
            sortOrder: []
        )
        let visibleResults = try await service.search(
            snapshotID: snapshotID,
            treeStore: scope,
            query: FileBrowserQuery(text: "\\HOME\\REPORT-VIS"),
            sortOrder: [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]
        )
        let siblingResults = try await service.search(
            snapshotID: snapshotID,
            treeStore: scope,
            query: FileBrowserQuery(text: "/root/report-outside"),
            sortOrder: []
        )

        #expect(metadataResults.map(\.id) == [visible.id])
        #expect(visibleResults.map(\.id) == [visible.id])
        #expect(siblingResults.isEmpty)
        #expect(scope.node(id: outside.id) == nil)
    }

    @Test
    func testSearchExcludesHiddenNodesAndDescendantsWithAndWithoutTextIndex() async throws {
        let nested = makeTestFileNode(id: "/root/folder/inner/report-nested.txt", name: "report-nested.txt", size: 30)
        let inner = makeTestDirectoryNode(id: "/root/folder/inner", name: "inner", children: [nested])
        let sibling = makeTestFileNode(id: "/root/folder/report-sibling.txt", name: "report-sibling.txt", size: 20)
        let folder = makeTestDirectoryNode(id: "/root/folder", name: "folder", children: [inner, sibling])
        let hiddenFile = makeTestFileNode(id: "/root/report-hidden.txt", name: "report-hidden.txt", size: 50)
        let visible = makeTestFileNode(id: "/root/report-visible.txt", name: "report-visible.txt", size: 10)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [folder, hiddenFile, visible])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [folder, hiddenFile, visible],
                folder.id: [inner, sibling],
                inner.id: [nested],
            ])
        let service = FileSearchService()
        let snapshotID = UUID()
        let sortOrder = [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]
        let metadataQuery = FileBrowserQuery(itemKind: .file)

        let metadataBeforeIndex = try await service.search(
            snapshotID: snapshotID,
            treeStore: store,
            query: metadataQuery,
            sortOrder: sortOrder,
            excludingSubtreesRootedAt: [inner.id, hiddenFile.id]
        )
        let textResults = try await service.search(
            snapshotID: snapshotID,
            treeStore: store,
            query: FileBrowserQuery(text: "report"),
            sortOrder: sortOrder,
            excludingSubtreesRootedAt: [folder.id]
        )
        let metadataFromIndex = try await service.search(
            snapshotID: snapshotID,
            treeStore: store,
            query: metadataQuery,
            sortOrder: sortOrder,
            excludingSubtreesRootedAt: [inner.id, hiddenFile.id]
        )
        let unhidden = try await service.search(
            snapshotID: snapshotID,
            treeStore: store,
            query: metadataQuery,
            sortOrder: sortOrder
        )

        #expect(metadataBeforeIndex.map(\.id) == [sibling.id, visible.id])
        #expect(textResults.map(\.id) == [hiddenFile.id, visible.id])
        #expect(metadataFromIndex.map(\.id) == [sibling.id, visible.id])
        #expect(unhidden.map(\.id) == [hiddenFile.id, nested.id, sibling.id, visible.id])
    }

    @Test
    func testStructuredQueryCombinesTextKindAndAllocatedSizeAcrossScopes() async throws {
        let smallTarget = makeTestFileNode(
            id: "/root/small-target.bin",
            name: "small-target.bin",
            size: 499_999_999
        )
        let boundaryTarget = makeTestFileNode(
            id: "/root/boundary-target.bin",
            name: "boundary-target.bin",
            size: 500_000_000
        )
        let largeTarget = makeTestFileNode(
            id: "/root/large-target.bin",
            name: "large-target.bin",
            size: 500_000_001
        )
        let largeOther = makeTestFileNode(
            id: "/root/large-other.bin",
            name: "large-other.bin",
            size: 700_000_000
        )
        let largeFolder = makeTestDirectoryNode(
            id: "/root/target-folder",
            name: "target-folder",
            children: [largeOther]
        )
        let nodes = [smallTarget, boundaryTarget, largeTarget, largeFolder]
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: nodes)
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: nodes,
                largeFolder.id: [largeOther],
            ])
        let query = FileBrowserQuery(
            text: "target",
            itemKind: .file,
            allocatedSize: FileBrowserAllocatedSizeFilter(
                relation: .greaterThan,
                bytes: 500_000_000
            )
        )
        let sortOrder = [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]

        let currentContentsResults = try FileBrowserResults.filteredAndSortedCurrentContents(
            nodes,
            query: query,
            sortOrder: sortOrder,
            fileTreeStore: store
        )
        let entireScanResults = try await FileSearchService().search(
            snapshotID: UUID(),
            treeStore: store,
            query: query,
            sortOrder: sortOrder
        )

        #expect(currentContentsResults.map(\.id) == [largeTarget.id])
        #expect(entireScanResults.map(\.id) == [largeTarget.id])
    }

    @Test
    func testMetadataSearchPreservesKindsSizesAndOrderBeforeAndAfterTextSearch() async throws {
        let file = makeTestFileNode(id: "/root/a.txt", name: "a.txt", size: 10)
        let nested = makeTestFileNode(id: "/root/folder/b.txt", name: "b.txt", size: 20)
        let folder = makeTestDirectoryNode(id: "/root/folder", name: "folder", children: [nested])
        let payload = makeTestFileNode(id: "/root/app/c.txt", name: "c.txt", size: 30)
        let package = makeTestDirectoryNode(id: "/root/app", name: "app", children: [payload], isPackage: true)
        let link = makeTestFileNode(id: "/root/link", name: "link", size: 20, isSymbolicLink: true)
        let synthetic = makeTestFileNode(id: "/root/other", name: "other", size: 20, isSynthetic: true)
        let children = [file, folder, package, link, synthetic]
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: children)
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: children,
                folder.id: [nested],
                package.id: [payload],
            ])
        let service = FileSearchService()
        let snapshotID = UUID()
        let cases: [(query: FileBrowserQuery, expected: [String])] = [
            (FileBrowserQuery(text: " \n ", itemKind: .file), [payload.id, nested.id, file.id]),
            (FileBrowserQuery(itemKind: .folder), [folder.id]),
            (FileBrowserQuery(itemKind: .package), [package.id]),
            (
                FileBrowserQuery(allocatedSize: .init(relation: .atLeast, bytes: 20)),
                [package.id, payload.id, folder.id, nested.id, link.id, synthetic.id]
            ),
            (
                FileBrowserQuery(itemKind: .file, allocatedSize: .init(relation: .greaterThan, bytes: 20)),
                [payload.id]
            ),
        ]

        for hasTextIndex in [false, true] {
            if hasTextIndex {
                let textMatches = try await service.search(
                    snapshotID: snapshotID,
                    treeStore: store,
                    query: FileBrowserQuery(text: "/folder/b"),
                    sortOrder: []
                )
                #expect(textMatches.map(\.id) == [nested.id])
            }
            for searchCase in cases {
                let results = try await service.search(
                    snapshotID: snapshotID,
                    treeStore: store,
                    query: searchCase.query,
                    sortOrder: []
                )
                #expect(results.map(\.id) == searchCase.expected)
            }
        }
    }

    @Test
    func testAllocatedSizeRelationsHandleExactBoundary() {
        let boundary: Int64 = 500_000_000

        #expect(!(FileBrowserAllocatedSizeFilter(relation: .greaterThan, bytes: boundary).matches(boundary)))
        #expect(FileBrowserAllocatedSizeFilter(relation: .atLeast, bytes: boundary).matches(boundary))
        #expect(!(FileBrowserAllocatedSizeFilter(relation: .lessThan, bytes: boundary).matches(boundary)))
        #expect(FileBrowserAllocatedSizeFilter(relation: .atMost, bytes: boundary).matches(boundary))
    }

    @Test
    func testSizeUnitsPreserveEditablePrecisionAndRejectInvalidByteCounts() {
        let fractionalKilobytes: Int64 = 1_500
        let unit = FileBrowserSizeUnit.bestUnit(for: fractionalKilobytes)
        let reopenedValue = Double(fractionalKilobytes) / Double(unit.bytes)

        #expect(unit == .kilobytes)
        #expect(unit.byteCount(for: reopenedValue) == fractionalKilobytes)
        let format = FloatingPointFormatStyle<Double>.number
            .precision(.fractionLength(0...FileBrowserSizeUnit.editingFractionDigits))
            .locale(Locale(identifier: "en_US"))
        #expect(reopenedValue.formatted(format) == "1.5")
        let megabyteUnit = FileBrowserSizeUnit.bestUnit(for: 1_230_000)
        let fractionalMegabytes = Double(1_230_000) / Double(megabyteUnit.bytes)
        #expect(megabyteUnit == .megabytes)
        #expect(fractionalMegabytes.formatted(format) == "1.23")
        #expect(megabyteUnit.byteCount(for: fractionalMegabytes) == 1_230_000)
        #expect(FileBrowserSizeUnit.bestUnit(for: 500_000_000) == .megabytes)
        #expect(FileBrowserSizeUnit.bestUnit(for: 1_500_000_000) == .gigabytes)
        #expect(FileBrowserSizeUnit.bestUnit(for: 1_234_560) == .kilobytes)
        #expect(FileBrowserSizeUnit.kilobytes.byteCount(for: 1.234) == 1_234)
        #expect(FileBrowserSizeUnit.megabytes.byteCount(for: -.infinity) == nil)
        #expect(FileBrowserSizeUnit.megabytes.byteCount(for: -1) == nil)
        #expect(
            FileBrowserSizeUnit.kilobytes.byteCount(
                for: Double(Int64.max) / Double(FileBrowserSizeUnit.kilobytes.bytes)
            ) == nil)
    }

    @MainActor
    @Test
    func testEntireScanSupportsStructuredFilterWithoutSearchText() async throws {
        let small = makeTestFileNode(id: "/root/small.bin", name: "small.bin", size: 100)
        let large = makeTestFileNode(id: "/root/large.bin", name: "large.bin", size: 1_000)
        let folder = makeTestDirectoryNode(id: "/root/folder", name: "folder", children: [large])
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [small, folder])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [small, folder],
                folder.id: [large],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let model = FileBrowserModel(searchDebounceDuration: .zero)

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveQuery(
            FileBrowserQuery(
                itemKind: .file,
                allocatedSize: FileBrowserAllocatedSizeFilter(relation: .greaterThan, bytes: 500)
            )
        )

        #expect(model.isShowingEntireScanResults)
        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [large.id])
    }

    @MainActor
    @Test
    func testSearchScopesKeepTheirQueriesAndEntireScanStartsWithTheCurrentOne() {
        let model = FileBrowserModel()
        let currentContentsQuery = FileBrowserQuery(
            itemKind: .folder,
            allocatedSize: FileBrowserAllocatedSizeFilter(
                relation: .atLeast,
                bytes: 500_000_000
            )
        )
        let entireScanQuery = FileBrowserQuery(
            itemKind: .package
        )

        model.setActiveQuery(currentContentsQuery)
        model.setSearchScope(.entireScan)
        #expect(model.activeQuery == currentContentsQuery)

        model.setActiveQuery(entireScanQuery)
        model.setSearchScope(.currentContents)
        #expect(model.activeQuery == currentContentsQuery)

        model.clearActiveQuery()
        #expect(model.activeQuery == FileBrowserQuery())

        model.setSearchScope(.entireScan)
        #expect(model.activeQuery == entireScanQuery)

        model.setSearchScope(.currentContents)
        #expect(model.activeQuery == FileBrowserQuery())
    }

    @MainActor
    @Test
    func testFirstDisplayedNodeIDFollowsDisplayOrder() {
        let large = makeTestFileNode(id: "/root/large.txt", name: "large.txt", size: 30)
        let medium = makeTestFileNode(id: "/root/medium.txt", name: "medium.txt", size: 20)
        let small = makeTestFileNode(id: "/root/small.txt", name: "small.txt", size: 10)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [small, large, medium])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [small, large, medium]])
        let model = FileBrowserModel(searchDebounceDuration: .zero)

        model.updateContent(
            makeBrowserTestNavigation(snapshot: makeTestSnapshot(root: root, store: store)).browserContent()
        )

        #expect(model.displayedNodes.map(\.id) == [large.id, medium.id, small.id])
        #expect(model.firstDisplayedNodeID(in: [small.id, medium.id]) == medium.id)
        #expect(model.firstDisplayedNodeID(in: [small.id, "/root/missing.txt"]) == small.id)
        #expect(model.firstDisplayedNodeID(in: ["/root/missing.txt"]) == nil)
    }

    @MainActor
    @Test
    func testCurrentContentsHideDiscardPileQueuedNodes() async throws {
        let hiddenFile = makeTestFileNode(id: "/root/hidden.txt", name: "hidden.txt", size: 40)
        let visibleFile = makeTestFileNode(id: "/root/visible.txt", name: "visible.txt", size: 10)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [hiddenFile, visibleFile])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [hiddenFile, visibleFile]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let model = FileBrowserModel(
            searchDebounceDuration: .zero,
            currentContentsAsyncThreshold: 1
        )

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent(excluding: [hiddenFile.id]))

        try await waitForCurrentContentsRefreshToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [visibleFile.id])

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())

        try await waitForCurrentContentsRefreshToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [hiddenFile.id, visibleFile.id])
    }

    @Test
    func testHiddenNodeFilteringChecksCancellation() throws {
        let nodes = (0..<600).map { index in
            makeTestFileNode(id: "/root/file-\(index).txt", name: "file-\(index).txt")
        }
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: nodes)
        let store = FileTreeStore(root: root, childrenByID: [root.id: nodes])
        let probe = CancellationProbe(throwOnCheck: 3)

        #expect(throws: CancellationError.self) {
            try FileBrowserResults.visibleNodes(
                nodes,
                hiddenNodeIDs: [nodes[0].id],
                fileTreeStore: store,
                cancellationCheck: probe.check
            )
        }
    }

    @MainActor
    @Test
    func testEntireScanSearchHidesDescendantsOfExcludedFolders() async throws {
        let hiddenTarget = makeTestFileNode(id: "/root/folder/target-hidden.txt", name: "target-hidden.txt", size: 40)
        let hiddenFolder = makeTestDirectoryNode(id: "/root/folder", name: "folder", children: [hiddenTarget])
        let visibleTarget = makeTestFileNode(id: "/root/target-visible.txt", name: "target-visible.txt", size: 10)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [hiddenFolder, visibleTarget])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [hiddenFolder, visibleTarget],
                hiddenFolder.id: [hiddenTarget],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let model = FileBrowserModel(searchDebounceDuration: .zero)

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent(excluding: [hiddenFolder.id]))
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")

        try await waitForSearchToFinish(model)

        #expect(model.displayedNodes.map(\.id) == [visibleTarget.id])
    }

    @Test
    func testEqualSortValuesFallBackToNameAndID() async throws {
        let beta = makeTestFileNode(id: "/root/beta.txt", name: "Beta.txt", size: 10)
        let alphaB = makeTestFileNode(id: "/root/b-alpha.txt", name: "Alpha.txt", size: 10)
        let alphaA = makeTestFileNode(id: "/root/a-alpha.txt", name: "Alpha.txt", size: 10)
        let sortOrder = [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]

        let currentContents = try FileBrowserResults.filteredAndSortedCurrentContents(
            [beta, alphaB, alphaA],
            query: FileBrowserQuery(),
            sortOrder: sortOrder
        )
        #expect(currentContents.map(\.id) == [alphaA.id, alphaB.id, beta.id])

        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [beta, alphaB, alphaA])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [beta, alphaB, alphaA]])
        let service = FileSearchService()
        let searchResults = try await service.search(
            snapshotID: UUID(),
            treeStore: store,
            query: FileBrowserQuery(text: "txt"),
            sortOrder: sortOrder
        )

        #expect(searchResults.map(\.id) == [alphaA.id, alphaB.id, beta.id])
    }

    @Test
    func testSortsByDisplayedFileCountAndModifiedDateColumns() throws {
        let older = Date(timeIntervalSince1970: 10)
        let newer = Date(timeIntervalSince1970: 20)
        let packagePayloads = [
            makeTestFileNode(id: "/root/Sample.app/a.dat", name: "a.dat"),
            makeTestFileNode(id: "/root/Sample.app/b.dat", name: "b.dat"),
            makeTestFileNode(id: "/root/Sample.app/c.dat", name: "c.dat"),
        ]
        let hiddenPackage = makeTestDirectoryNode(
            id: "/root/Sample.app",
            name: "Sample.app",
            children: packagePayloads,
            isPackage: true
        )
        let smallFolder = makeTestDirectoryNode(
            id: "/root/small",
            name: "small",
            children: [
                makeTestFileNode(id: "/root/small/a.txt", name: "a.txt", lastModified: older)
            ]
        )
        let largeFolder = makeTestDirectoryNode(
            id: "/root/large",
            name: "large",
            children: [
                makeTestFileNode(id: "/root/large/a.txt", name: "a.txt", lastModified: older),
                makeTestFileNode(id: "/root/large/b.txt", name: "b.txt", lastModified: newer),
            ]
        )
        let oldFile = makeTestFileNode(id: "/root/old.txt", name: "old.txt", lastModified: older)
        let newFile = makeTestFileNode(id: "/root/new.txt", name: "new.txt", lastModified: newer)
        let unknownFile = makeTestFileNode(id: "/root/unknown.txt", name: "unknown.txt")

        let fileCountResults = try FileBrowserResults.filteredAndSortedCurrentContents(
            [smallFolder, largeFolder, hiddenPackage, oldFile],
            query: FileBrowserQuery(),
            sortOrder: [FileNodeTableComparator(field: .descendantFileCount, order: .reverse)]
        )
        #expect(fileCountResults.map(\.id) == [largeFolder.id, oldFile.id, smallFolder.id, hiddenPackage.id])

        let root = makeTestDirectoryNode(
            id: "/root",
            name: "root",
            children: [hiddenPackage, largeFolder, oldFile]
        )
        let visiblePackageStore = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [hiddenPackage, largeFolder, oldFile],
                hiddenPackage.id: packagePayloads,
            ])
        let visibleFileCountResults = try FileBrowserResults.filteredAndSortedCurrentContents(
            [largeFolder, hiddenPackage, oldFile],
            query: FileBrowserQuery(),
            sortOrder: [FileNodeTableComparator(field: .descendantFileCount, order: .reverse)],
            fileTreeStore: visiblePackageStore
        )
        #expect(visibleFileCountResults.map(\.id) == [hiddenPackage.id, largeFolder.id, oldFile.id])

        let modifiedResults = try FileBrowserResults.filteredAndSortedCurrentContents(
            [newFile, unknownFile, oldFile],
            query: FileBrowserQuery(),
            sortOrder: [FileNodeTableComparator(field: .lastModified)]
        )
        #expect(modifiedResults.map(\.id) == [unknownFile.id, oldFile.id, newFile.id])
    }

    @Test
    func testDisplayProjectionChecksCancellationDuringIndexing() throws {
        let nodes = (0..<600).map { index in
            makeTestFileNode(id: "/root/file-\(index).txt", name: "file-\(index).txt")
        }
        let probe = CancellationProbe(throwOnCheck: 3)

        #expect(throws: CancellationError.self) {
            try FileBrowserDisplayProjection(
                nodes: FileNodeList(nodes),
                cancellationCheck: probe.check
            )
        }
    }

    @Test(arguments: [600, 20_000], [[], [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]])
    func testNodeSortingHonorsCancellation(count: Int, sortOrder: [FileNodeTableComparator]) {
        let nodes = (0..<count).map { index in
            makeTestFileNode(id: "/root/file-\(index).txt", name: "file-\(index).txt", size: Int64(index))
        }
        let cancellation = ParallelCancellation()
        cancellation.cancel()

        #expect(throws: CancellationError.self) {
            try FileBrowserResults.sorted(
                nodes,
                sortOrder: sortOrder,
                cancellation: cancellation
            )
        }
    }

    @Test
    func testLargeSortPreservesOrderAcrossSortedRuns() throws {
        let nodes = (0..<20_000).map { index in
            if index.isMultiple(of: 3) {
                return makeTestSummarizedDirectoryNode(
                    id: "/root/folder-\(index)",
                    name: "folder-\(index)",
                    size: Int64(index),
                    descendantFileCount: index % 7
                )
            }
            return makeTestFileNode(
                id: "/root/file-\(index).dat",
                name: "file-\(index).dat",
                size: Int64(index)
            )
        }

        let sortedNodes = try FileBrowserResults.sorted(
            nodes,
            sortOrder: [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]
        )

        #expect(sortedNodes.map(\.id) == nodes.reversed().map(\.id))

        let sortOrder = [
            FileNodeTableComparator(field: .itemKind),
            FileNodeTableComparator(field: .descendantFileCount, order: .reverse),
            FileNodeTableComparator(field: .allocatedSize, order: .reverse),
        ]
        let expected = nodes.sorted { lhs, rhs in
            for comparator in sortOrder {
                let result = comparator.compare(lhs, rhs)
                if result != .orderedSame {
                    return result == .orderedAscending
                }
            }
            return false  // Allocated sizes are unique in this fixture.
        }
        #expect(try FileBrowserResults.sorted(nodes, sortOrder: sortOrder).map(\.id) == expected.map(\.id))
    }

    @Test
    func testSortOrderMatchesTableComparators() throws {
        let older = Date(timeIntervalSince1970: 10)
        let newer = Date(timeIntervalSince1970: 20)
        let alpha = makeTestFileNode(id: "/root/alpha.txt", name: "alpha.txt", size: 10, lastModified: newer)
        let beta = makeTestFileNode(id: "/root/beta.txt", name: "beta.txt", size: 30)
        let folder = makeTestDirectoryNode(
            id: "/root/folder",
            name: "folder",
            children: [
                makeTestFileNode(id: "/root/folder/a.txt", name: "a.txt", size: 10, lastModified: older),
                makeTestFileNode(id: "/root/folder/b.txt", name: "b.txt", size: 10, lastModified: older),
            ]
        )
        let nodes = [folder, beta, alpha]

        let nameResults = try FileBrowserResults.sorted(
            nodes,
            sortOrder: [FileNodeTableComparator(field: .name)]
        )
        #expect(nameResults.map(\.id) == [alpha.id, beta.id, folder.id])

        let sizeResults = try FileBrowserResults.sorted(
            nodes,
            sortOrder: [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]
        )
        #expect(sizeResults.map(\.id) == [beta.id, folder.id, alpha.id])

        let kindResults = try FileBrowserResults.sorted(
            nodes,
            sortOrder: [FileNodeTableComparator(field: .itemKind)]
        )
        #expect(kindResults.map(\.id) == [alpha.id, beta.id, folder.id])

        let countResults = try FileBrowserResults.sorted(
            nodes,
            sortOrder: [FileNodeTableComparator(field: .descendantFileCount, order: .reverse)]
        )
        #expect(countResults.map(\.id) == [folder.id, alpha.id, beta.id])

        let modifiedResults = try FileBrowserResults.sorted(
            nodes,
            sortOrder: [FileNodeTableComparator(field: .lastModified)]
        )
        #expect(modifiedResults.map(\.id) == [beta.id, folder.id, alpha.id])
    }

    @Test
    func testSortOrderUsesSecondaryDescriptorBeforeDeterministicFallback() throws {
        let older = Date(timeIntervalSince1970: 10)
        let newer = Date(timeIntervalSince1970: 20)
        let alpha = makeTestFileNode(
            id: "/root/alpha.txt",
            name: "alpha.txt",
            size: 10,
            lastModified: older
        )
        let zeta = makeTestFileNode(
            id: "/root/zeta.txt",
            name: "zeta.txt",
            size: 10,
            lastModified: newer
        )

        let secondaryResult = try FileBrowserResults.sorted(
            [alpha, zeta],
            sortOrder: [
                FileNodeTableComparator(field: .allocatedSize, order: .reverse),
                FileNodeTableComparator(field: .lastModified, order: .reverse),
            ]
        )
        let fallbackResult = try FileBrowserResults.sorted(
            [zeta, alpha],
            sortOrder: [
                FileNodeTableComparator(field: .allocatedSize, order: .reverse)
            ]
        )

        #expect(secondaryResult.map(\.id) == [zeta.id, alpha.id])
        #expect(fallbackResult.map(\.id) == [alpha.id, zeta.id])
    }

    @Test
    func testNameOrderMatchesLocalizedStandardCompare() throws {
        let names = [
            "file2", "file10", "file02", "File2", "FILE10", "1.10", "1.9", "v1.2.10", "v1.2.9",
            "readme", "README", "ReadMe", "e", "é", "e\u{301}", "É", "è", "Ä", "A\u{308}", "a", "ä",
            "résumé", "re\u{301}sume\u{301}", "resume", "ß", "ss", "ﬁle", "ＡＢＣ", "ABC", "abc",
            "ｱ", "ア", "ガ", "カ\u{3099}", "日本語", "中文", "한국어", "Ελληνικά", "Кириллица", "العربية",
            "١٢٣", "123", "🙂", "👍🏽", ".hidden", "_x", "-x", " space", "item-0001.dat", "item-1.dat",
        ]
        let nodes = ["/b", "/a"].flatMap { folder in
            names.enumerated().map { offset, name in
                makeTestFileNode(id: "\(folder)/\(name)", name: name, size: Int64(offset % 3))
            }
        }

        for comparator in [
            FileNodeTableComparator(field: .name),
            FileNodeTableComparator(field: .name, order: .reverse),
            FileNodeTableComparator(field: .allocatedSize, order: .reverse),
        ] {
            let expected = nodes.sorted { lhs, rhs in
                var result = comparator.compare(lhs, rhs)
                if result == .orderedSame {
                    result = lhs.displayName.localizedStandardCompare(rhs.displayName)
                }
                if result == .orderedSame {
                    result = lhs.id.localizedStandardCompare(rhs.id)
                }
                return result == .orderedAscending
            }
            let sortedIDs = try FileBrowserResults.sorted(nodes, sortOrder: [comparator]).map(\.id)
            #expect(sortedIDs == expected.map(\.id))
        }
    }

    @MainActor
    @Test
    func testLargeCurrentContentsFilterPublishesLatestQuery() async throws {
        let small = makeTestFileNode(id: "/root/small.txt", name: "small.txt", size: 10)
        let large = makeTestFileNode(id: "/root/large.log", name: "large.log", size: 30)
        let other = makeTestFileNode(id: "/root/other.bin", name: "other.bin", size: 20)
        let model = FileBrowserModel(
            searchDebounceDuration: .milliseconds(40),
            currentContentsAsyncThreshold: 1
        )

        model.updateContent(makeBrowserTestNavigation(children: [small, large, other]).browserContent())
        #expect(!(model.isDisplayingCurrentResults))
        try await waitForCurrentContentsRefreshToFinish(model)
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == [large.id, other.id, small.id])

        model.setActiveSearchText("small")
        #expect(model.isRefreshingCurrentContents)
        #expect(!(model.isDisplayingCurrentResults))
        #expect(model.displayedNodes.map(\.id) == [large.id, other.id, small.id])

        model.setActiveSearchText("large")

        try await waitForCurrentContentsRefreshToFinish(model)
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == [large.id])

    }

    @MainActor
    @Test
    func testLargeCurrentContentsRefreshAppliesWithEmptyEntireScanSearch() async throws {
        let small = makeTestFileNode(id: "/root/small.txt", name: "small.txt", size: 10)
        let large = makeTestFileNode(id: "/root/large.log", name: "large.log", size: 30)
        let other = makeTestFileNode(id: "/root/other.bin", name: "other.bin", size: 20)
        let model = FileBrowserModel(
            searchDebounceDuration: .zero,
            currentContentsAsyncThreshold: 1
        )

        model.updateContent(makeBrowserTestNavigation(children: [small, large, other]).browserContent())
        try await waitForCurrentContentsRefreshToFinish(model)

        model.setSearchScope(.entireScan)

        #expect(model.isRefreshingCurrentContents)
        try await waitForCurrentContentsRefreshToFinish(model)
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == [large.id, other.id, small.id])
    }

    @MainActor
    @Test
    func testLargeCurrentContentsUpdateWithSameContentIDMarksRowsStale() async throws {
        let old = makeTestFileNode(id: "/root/old.txt", name: "old.txt", size: 10)
        let new = makeTestFileNode(id: "/root/new.txt", name: "new.txt", size: 20)
        let model = FileBrowserModel(
            searchDebounceDuration: .milliseconds(40),
            currentContentsAsyncThreshold: 1
        )
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [old])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [old]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let navigation = makeBrowserTestNavigation(snapshot: snapshot)

        model.updateContent(navigation.browserContent())
        try await waitForCurrentContentsRefreshToFinish(model)
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == [old.id])

        let replacementRoot = makeTestDirectoryNode(id: root.id, name: root.name, children: [new])
        let replacementStore = FileTreeStore(root: replacementRoot, childrenByID: [root.id: [new]])
        let updatedSnapshot = try #require(snapshot.replacingNode(id: root.id, with: replacementStore))
        navigation.updateScanContext(snapshot: updatedSnapshot)
        model.updateContent(navigation.browserContent())

        #expect(model.isRefreshingCurrentContents)
        #expect(!(model.isDisplayingCurrentResults))
        #expect(model.displayedNodes.map(\.id) == [old.id])

        try await waitForCurrentContentsRefreshToFinish(model)
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == [new.id])
    }

    @MainActor
    @Test
    func testDisplayStateBuildsRowPresentationValues() {
        let modifiedDate = Date(timeIntervalSince1970: 1_234_567)
        let file = makeTestFileNode(
            id: "/root/file.txt",
            name: "file.txt",
            size: 1_024,
            lastModified: modifiedDate
        )
        let folder = makeTestDirectoryNode(
            id: "/root/folder",
            name: "folder",
            children: [
                makeTestFileNode(id: "/root/folder/a.txt", name: "a.txt", size: 1),
                makeTestFileNode(id: "/root/folder/b.txt", name: "b.txt", size: 1),
            ]
        )
        let package = makeTestDirectoryNode(
            id: "/root/Sample.app",
            name: "Sample.app",
            children: [
                makeTestFileNode(id: "/root/Sample.app/Contents/MacOS/Sample", name: "Sample", size: 1)
            ],
            isPackage: true
        )
        let model = FileBrowserModel()

        model.updateContent(makeBrowserTestNavigation(children: [file, folder, package]).browserContent())

        let fileValues = model.displayValues(for: file)
        let folderValues = model.displayValues(for: folder)
        let visiblePackageValues = model.displayValues(for: package)
        let hiddenPackageValues = model.displayValues(for: package, hidesPackageContents: true)

        #expect(fileValues.allocatedSize == "1 KB")
        #expect(fileValues.descendantCount == "1")
        #expect(fileValues.modifiedDate == RadixFormatters.date(modifiedDate))
        #expect(folderValues.descendantCount == "2")
        #expect(visiblePackageValues.descendantCount == "1")
        #expect(hiddenPackageValues.descendantCount == "—")
    }

    @Test
    func testSearchServiceMatchesAncestorAndBoundaryPathQueries() async throws {
        let resume = makeTestFileNode(
            id: "/root/Archívé/Projects/Résumé.pdf",
            name: "Résumé.pdf"
        )
        let report = makeTestFileNode(
            id: "/root/Archívé/Projects/Report.txt",
            name: "Report.txt"
        )
        let projects = makeTestDirectoryNode(
            id: "/root/Archívé/Projects",
            name: "Projects",
            children: [resume, report]
        )
        let archive = makeTestDirectoryNode(
            id: "/root/Archívé",
            name: "Archívé",
            children: [projects]
        )
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [archive])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [archive],
                archive.id: [projects],
                projects.id: [resume, report],
            ])
        let service = FileSearchService()
        let snapshotID = UUID()
        let cases: [(query: String, expectedIDs: Set<String>)] = [
            ("/archive", [archive.id, projects.id, resume.id, report.id]),
            ("hive/pro", [projects.id, resume.id, report.id]),
            ("projects/resu", [resume.id]),
            ("\\ARCHÍVE\\PROJECTS\\RÉSU", [resume.id]),
            ("/archive/projects/", [resume.id, report.id]),
        ]

        for searchCase in cases {
            let results = try await service.search(
                snapshotID: snapshotID,
                treeStore: store,
                query: FileBrowserQuery(text: searchCase.query),
                sortOrder: []
            )

            #expect(Set(results.map(\.id)) == searchCase.expectedIDs, "Query: \(searchCase.query)")
            #expect(results.count == searchCase.expectedIDs.count)
        }
    }

    @Test
    func testSearchServiceReplacesIndexForDifferentTreeWithSameSnapshotID() async throws {
        let snapshotID = UUID()
        let originalFile = makeSearchTestFileNode(
            id: "stable-file",
            path: "/root/old/alpha.txt",
            name: "alpha.txt"
        )
        let originalFolder = makeTestDirectoryNode(
            id: "/root/old",
            name: "old",
            children: [originalFile]
        )
        let originalRoot = makeTestDirectoryNode(id: "/root", name: "root", children: [originalFolder])
        let originalStore = FileTreeStore(
            root: originalRoot,
            childrenByID: [
                originalRoot.id: [originalFolder],
                originalFolder.id: [originalFile],
            ]
        )
        let replacementFile = makeSearchTestFileNode(
            id: originalFile.id,
            path: "/root/new/beta.txt",
            name: "beta.txt"
        )
        let replacementRoot = makeTestDirectoryNode(
            id: originalRoot.id,
            name: originalRoot.name,
            children: [replacementFile]
        )
        let replacementStore = FileTreeStore(
            root: replacementRoot,
            childrenByID: [replacementRoot.id: [replacementFile]]
        )
        let service = FileSearchService()

        let originalMatches = try await service.search(
            snapshotID: snapshotID,
            treeStore: originalStore,
            query: FileBrowserQuery(text: "/old/alpha"),
            sortOrder: []
        )
        let replacementMetadataMatches = try await service.search(
            snapshotID: snapshotID,
            treeStore: replacementStore,
            query: FileBrowserQuery(itemKind: .file),
            sortOrder: []
        )
        let replacementMatches = try await service.search(
            snapshotID: snapshotID,
            treeStore: replacementStore,
            query: FileBrowserQuery(text: "/new/beta"),
            sortOrder: []
        )
        let stalePathMatches = try await service.search(
            snapshotID: snapshotID,
            treeStore: replacementStore,
            query: FileBrowserQuery(text: "/old/alpha"),
            sortOrder: []
        )
        let restoredOriginalMatches = try await service.search(
            snapshotID: snapshotID,
            treeStore: originalStore,
            query: FileBrowserQuery(text: "/old/alpha"),
            sortOrder: []
        )

        #expect(originalMatches.map(\.name) == ["alpha.txt"])
        #expect(replacementMetadataMatches.map(\.name) == ["beta.txt"])
        #expect(replacementMatches.map(\.name) == ["beta.txt"])
        #expect(stalePathMatches.isEmpty)
        #expect(restoredOriginalMatches.map(\.name) == ["alpha.txt"])
    }

    @Test
    func testSearchServicePruningAndRepeatedSearchesPreserveResults() async throws {
        let match = makeTestFileNode(id: "/root/target.txt", name: "target.txt")
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [match])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [match]])
        let service = FileSearchService()
        let snapshotID = UUID()

        func resultIDs() async throws -> [String] {
            try await service.search(
                snapshotID: snapshotID,
                treeStore: store,
                query: FileBrowserQuery(text: "/root/target"),
                sortOrder: []
            ).map(\.id)
        }

        let baseline = try await resultIDs()
        #expect(baseline == [match.id])
        let repeated = try await resultIDs()
        #expect(repeated == baseline)

        await service.pruneIndexes(keeping: store)
        let retained = try await resultIDs()
        #expect(retained == baseline)

        await service.pruneIndexes(keeping: FileTreeStore(root: root))
        let rebuiltAfterSnapshotPrune = try await resultIDs()
        #expect(rebuiltAfterSnapshotPrune == baseline)

        await service.pruneIndexes(keeping: nil)
        let rebuiltAfterFullPrune = try await resultIDs()
        #expect(rebuiltAfterFullPrune == baseline)
    }

    @Test
    func testSearchServiceHonorsPreCancellationAndRemainsReusable() async throws {
        let target = makeTestFileNode(id: "/root/target.txt", name: "target.txt")
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [target])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [target]])
        for query in [FileBrowserQuery(text: "target"), FileBrowserQuery(itemKind: .file)] {
            let service = FileSearchService()
            let snapshotID = UUID()

            let cancelledColdSearch = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await service.search(
                    snapshotID: snapshotID,
                    treeStore: store,
                    query: query,
                    sortOrder: []
                )
            }
            await assertCancellation(of: cancelledColdSearch)

            let warmedResults = try await service.search(
                snapshotID: snapshotID,
                treeStore: store,
                query: query,
                sortOrder: []
            )
            #expect(warmedResults.map(\.id) == [target.id])

            let cancelledWarmSearch = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await service.search(
                    snapshotID: snapshotID,
                    treeStore: store,
                    query: query,
                    sortOrder: []
                )
            }
            await assertCancellation(of: cancelledWarmSearch)

            let repeatedResults = try await service.search(
                snapshotID: snapshotID,
                treeStore: store,
                query: query,
                sortOrder: []
            )
            #expect(repeatedResults.map(\.id) == warmedResults.map(\.id))
        }
    }

    @Test
    func testSearchHandlesExceptionalPathsAndDisplayNames() async throws {
        let synthetic = makeSearchTestFileNode(
            id: "synthetic-child",
            path: "/scan",
            name: "Synthetic Usage",
            isSynthetic: true
        )
        let detached = makeSearchTestFileNode(
            id: "detached-child",
            path: "/detached/place/odd.bin",
            name: "Odd"
        )
        let renamed = makeSearchTestFileNode(
            id: "renamed-child",
            path: "/scan/on-disk.txt",
            name: "Friendly Résumé"
        )
        let repeatedSeparator = makeSearchTestFileNode(
            id: "repeated-separator-child",
            path: "/scan//double-only.bin",
            name: "Repeated Separator"
        )
        let repeatedRootSeparator = makeSearchTestFileNode(
            id: "repeated-root-separator-child",
            path: "//leading-only.bin",
            name: "Repeated Root Separator"
        )
        let relative = makeSearchTestFileNode(
            id: "relative-child",
            path: "unused",
            name: "Relative",
            url: URL(string: "relative-node")!
        )
        let overlappingPrefixFile = makeSearchTestFileNode(
            id: "/scan/abababa/ababa.txt",
            path: "/scan/abababa/ababa.txt",
            name: "ababa.txt"
        )
        let overlappingPrefixFolder = makeTestDirectoryNode(
            id: "/scan/abababa",
            name: "abababa",
            children: [overlappingPrefixFile]
        )
        let scan = makeTestDirectoryNode(
            id: "/scan",
            name: "scan",
            children: [
                synthetic,
                detached,
                renamed,
                repeatedSeparator,
                repeatedRootSeparator,
                relative,
                overlappingPrefixFolder,
            ]
        )
        let root = makeTestDirectoryNode(id: "/", name: "/", children: [scan])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [scan],
                scan.id: [
                    synthetic,
                    detached,
                    renamed,
                    repeatedSeparator,
                    repeatedRootSeparator,
                    relative,
                    overlappingPrefixFolder,
                ],
                overlappingPrefixFolder.id: [overlappingPrefixFile],
            ])
        let service = FileSearchService()
        let snapshotID = UUID()
        let allNodes = [scan, synthetic, detached, renamed, repeatedSeparator, repeatedRootSeparator,
                        relative, overlappingPrefixFolder, overlappingPrefixFile]
        let pathQueries = [
            "/", "//", "/scan", "/scan/", "/scan/synthetic", "/detached/place/odd",
            "/scan/friendly", "/scan/on-disk", "/scan//double-only", "/scan/double-only",
            "//leading-only", "/leading-only", "ababab/ababa", "/scan/abababa/ababa",
        ]
        var cases = pathQueries.map { text in
            (text, Set(allNodes.filter { $0.url.path.contains(text) }.map(\.id)))
        }
        cases.append(("friendly resume", [renamed.id]))
        cases.append(("\\SCAN\\ON-DISK", [renamed.id]))

        for (queryText, expectedIDs) in cases {
            let query = FileBrowserQuery(text: queryText)
            let results = try await service.search(
                snapshotID: snapshotID,
                treeStore: store,
                query: query,
                sortOrder: []
            )

            #expect(results.map(\.id).sorted() == expectedIDs.sorted(), "Query: \(queryText)")
        }
    }

    @MainActor
    @Test
    func testEntireScanPublishesSortedMatchesAfterSearchCompletes() async throws {
        let smallTarget = makeTestFileNode(id: "/root/target-small.txt", name: "target-small.txt", size: 5)
        let largeTarget = makeTestFileNode(id: "/root/target-large.txt", name: "target-large.txt", size: 50)
        let other = makeTestFileNode(id: "/root/other.log", name: "other.log", size: 10)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [smallTarget, largeTarget, other])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [smallTarget, largeTarget, other]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let model = FileBrowserModel(searchDebounceDuration: .zero)

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        #expect(!(model.isDisplayingCurrentResults))

        try await waitForSearchToFinish(model)
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == [largeTarget.id, smallTarget.id])
    }

    @MainActor
    @Test
    func testEntireScanSearchRefreshesForNewTreeContentWithSameSnapshotAndVisibleRows() async throws {
        let visible = makeTestFileNode(id: "/root/current/visible.txt", name: "visible.txt", size: 10)
        let current = makeTestDirectoryNode(id: "/root/current", name: "current", children: [visible])
        let alpha = makeTestFileNode(id: "/root/archive/alpha.txt", name: "alpha.txt", size: 20)
        let archive = makeTestDirectoryNode(id: "/root/archive", name: "archive", children: [alpha])
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [archive, current])
        let store = FileTreeStore(
            root: root,
            childrenByID: [
                root.id: [archive, current],
                archive.id: [alpha],
                current.id: [visible],
            ])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let model = FileBrowserModel(searchDebounceDuration: .zero)
        let navigation = makeBrowserTestNavigation(snapshot: snapshot, focusedNodeID: current.id)

        model.updateContent(navigation.browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("alpha")
        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [alpha.id])

        let beta = makeTestFileNode(id: "/root/archive/beta.txt", name: "beta.txt", size: 20)
        let replacementArchive = makeTestDirectoryNode(
            id: archive.id,
            name: archive.name,
            children: [beta]
        )
        let replacementStore = FileTreeStore(
            root: replacementArchive,
            childrenByID: [replacementArchive.id: [beta]]
        )
        let updatedSnapshot = try #require(snapshot.replacingNode(id: archive.id, with: replacementStore))

        navigation.updateScanContext(snapshot: updatedSnapshot)
        model.updateContent(navigation.browserContent())
        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.isEmpty)

        model.setActiveSearchText("beta")
        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [beta.id])
    }

    @MainActor
    @Test
    func testCompletedEntireScanSearchSurvivesFolderNavigation() async throws {
        let initial = makeTestFileNode(id: "/root/initial.txt", name: "initial.txt", size: 10)
        let latest = makeTestFileNode(id: "/root/folder/latest.txt", name: "latest.txt", size: 15)
        let folder = makeTestDirectoryNode(id: "/root/folder", name: "folder", children: [latest])
        let target = makeTestFileNode(id: "/root/target.txt", name: "target.txt", size: 20)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [initial, folder, target])
        let store = FileTreeStore(
            root: root,
            childrenByID: [root.id: [initial, folder, target], folder.id: [latest]]
        )
        let snapshot = makeTestSnapshot(root: root, store: store)
        let query = SearchNormalizer.normalize("target")
        let service = DelayedFileSearchService(
            delayedQuery: "delayed",
            delayedIDs: [],
            immediateIDsByQuery: [query: [target.id]]
        )
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        let navigation = makeBrowserTestNavigation(snapshot: snapshot)
        model.updateContent(navigation.browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == ["/root/target.txt"])
        let acceptedContext = model.presentation.context

        navigation.setFocusedNodeID(folder.id)
        model.updateContent(navigation.browserContent())

        #expect(!(model.isSearchingEntireScan))
        #expect(model.isDisplayingCurrentResults)
        #expect(model.presentation.context == acceptedContext)
        #expect(model.displayedNodes.map(\.id) == ["/root/target.txt"])
        try await waitForSearchToFinish(model)
        #expect(await service.startCount(for: query) == 1)

        model.clearActiveQuery()

        #expect(!(model.isSearchingEntireScan))
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == ["/root/folder/latest.txt"])
    }

    @MainActor
    @Test
    func testTableIsReplacedWhenRowsBeforeOrAfterAreMany() {
        func state(rowCount: Int, replacing previous: FileBrowserDisplayState?) -> FileBrowserDisplayState {
            let nodes = (0..<rowCount).map { makeTestFileNode(id: "/root/\($0)", name: "\($0)") }
            return FileBrowserDisplayState(
                projection: FileBrowserDisplayProjection(nodes: nodes),
                context: .empty,
                replacing: previous
            )
        }

        let small = state(rowCount: 10, replacing: nil)
        let otherSmall = state(rowCount: 20, replacing: small)
        let large = state(rowCount: 6_000, replacing: otherSmall)
        let smallAgain = state(rowCount: 10, replacing: large)

        #expect(otherSmall.tableGeneration == small.tableGeneration)
        #expect(large.tableGeneration != otherSmall.tableGeneration)
        #expect(smallAgain.tableGeneration != large.tableGeneration)
    }

    @MainActor
    @Test
    func testRowsStayVisibleUntilSearchIsSlow() async throws {
        let first = makeTestFileNode(id: "/root/first.txt", name: "first.txt")
        let second = makeTestFileNode(id: "/root/second.txt", name: "second.txt")
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [first, second])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [first, second]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let service = DelayedFileSearchService(
            delayedQuery: "second",
            delayedIDs: [second.id],
            immediateIDsByQuery: ["first": [first.id]]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(
            searchService: service,
            searchDebounceDuration: .zero,
            slowSearchDelay: .milliseconds(100)
        )
        defer { model.cleanup() }
        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())

        // The folder's rows are not results of any search.
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("first")
        #expect(model.hidesRowsWhileSearching)
        try await waitForSearchToFinish(model)
        #expect(!model.hidesRowsWhileSearching)

        model.setActiveSearchText("second")
        #expect(!model.hidesRowsWhileSearching)
        #expect(model.displayedNodes.map(\.id) == [first.id])
        try await waitUntil("rows to hide") { model.hidesRowsWhileSearching }

        try await service.waitUntilStarted("second")
        try await service.releaseDelayedResults()
        try await waitForSearchToFinish(model)
        #expect(!model.hidesRowsWhileSearching)
        #expect(model.displayedNodes.map(\.id) == [second.id])
    }

    @MainActor
    @Test
    func testInFlightEntireScanSearchSurvivesFolderNavigation() async throws {
        let initial = makeTestFileNode(id: "/root/initial.txt", name: "initial.txt", size: 10)
        let latest = makeTestFileNode(id: "/root/folder/latest.txt", name: "latest.txt", size: 15)
        let folder = makeTestDirectoryNode(id: "/root/folder", name: "folder", children: [latest])
        let target = makeTestFileNode(id: "/root/target.txt", name: "target.txt", size: 20)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [initial, folder, target])
        let store = FileTreeStore(
            root: root,
            childrenByID: [root.id: [initial, folder, target], folder.id: [latest]]
        )
        let snapshot = makeTestSnapshot(root: root, store: store)
        let query = SearchNormalizer.normalize("target")
        let service = DelayedFileSearchService(
            delayedQuery: query,
            delayedIDs: [target.id],
            immediateIDsByQuery: [:]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        let navigation = makeBrowserTestNavigation(snapshot: snapshot)
        model.updateContent(navigation.browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        try await service.waitUntilStarted(query)

        navigation.setFocusedNodeID(folder.id)
        model.updateContent(navigation.browserContent())
        #expect(model.isSearchingEntireScan)

        try await service.releaseDelayedResults()
        try await waitForSearchToFinish(model)

        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == ["/root/target.txt"])
        #expect(await service.completedCancellationStates == [false])
        #expect(await service.startCount(for: query) == 1)

        model.setSearchScope(.currentContents)

        #expect(!(model.isSearchingEntireScan))
        #expect(model.isDisplayingCurrentResults)
        #expect(model.displayedNodes.map(\.id) == ["/root/folder/latest.txt"])
    }

    @MainActor
    @Test
    func testDelayedEntireScanResultCannotReplaceNewerQuery() async throws {
        let slow = makeTestFileNode(id: "/root/slow.txt", name: "slow.txt", size: 5)
        let fast = makeTestFileNode(id: "/root/fast.txt", name: "fast.txt", size: 10)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [slow, fast])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [slow, fast]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let slowQuery = SearchNormalizer.normalize("slow")
        let fastQuery = SearchNormalizer.normalize("fast")
        let service = DelayedFileSearchService(
            delayedQuery: slowQuery,
            delayedIDs: [slow.id],
            immediateIDsByQuery: [fastQuery: [fast.id]]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("slow")
        try await service.waitUntilStarted(slowQuery)

        model.setActiveSearchText("fast")

        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [fast.id])

        try await service.releaseDelayedResults()
        #expect(await service.completedCancellationStates == [true])
        #expect(model.displayedNodes.map(\.id) == [fast.id])
    }

    @MainActor
    @Test
    func testSwitchingToCurrentContentsClearsWholeScanLoadingAndIgnoresLateResult() async throws {
        let current = makeTestFileNode(id: "/root/current/current.log", name: "current.log", size: 10)
        let wholeScanOnly = makeTestFileNode(id: "/root/archive/target.txt", name: "target.txt", size: 20)
        let currentFolder = makeTestDirectoryNode(id: "/root/current", name: "current", children: [current])
        let archive = makeTestDirectoryNode(id: "/root/archive", name: "archive", children: [wholeScanOnly])
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [currentFolder, archive])
        let store = FileTreeStore(
            root: root,
            childrenByID: [root.id: [currentFolder, archive], currentFolder.id: [current], archive.id: [wholeScanOnly]]
        )
        let snapshot = makeTestSnapshot(root: root, store: store)
        let query = SearchNormalizer.normalize("target")
        let service = DelayedFileSearchService(
            delayedQuery: query,
            delayedIDs: [wholeScanOnly.id],
            immediateIDsByQuery: [:]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot, focusedNodeID: currentFolder.id).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        try await service.waitUntilStarted(query)
        #expect(model.isSearchingEntireScan)

        model.setSearchScope(.currentContents)

        #expect(!(model.isSearchingEntireScan))
        #expect(model.displayedNodes.map(\.id) == [current.id])

        try await service.releaseDelayedResults()
        #expect(await service.completedCancellationStates == [true])
        #expect(model.displayedNodes.map(\.id) == [current.id])
    }

    @MainActor
    @Test
    func testCleanupCancelsActiveSearchAndKeepsCurrentRows() async throws {
        let current = makeTestFileNode(id: "/root/current/current.txt", name: "current.txt", size: 10)
        let wholeScanOnly = makeTestFileNode(id: "/root/archive/target.txt", name: "target.txt", size: 20)
        let currentFolder = makeTestDirectoryNode(id: "/root/current", name: "current", children: [current])
        let archive = makeTestDirectoryNode(id: "/root/archive", name: "archive", children: [wholeScanOnly])
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [currentFolder, archive])
        let store = FileTreeStore(
            root: root,
            childrenByID: [root.id: [currentFolder, archive], currentFolder.id: [current], archive.id: [wholeScanOnly]]
        )
        let snapshot = makeTestSnapshot(root: root, store: store)
        let query = SearchNormalizer.normalize("target")
        let service = DelayedFileSearchService(
            delayedQuery: query,
            delayedIDs: [wholeScanOnly.id],
            immediateIDsByQuery: [:]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot, focusedNodeID: currentFolder.id).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        try await service.waitUntilStarted(query)

        model.cleanup()

        #expect(!(model.isSearchingEntireScan))
        try await service.releaseDelayedResults()
        #expect(await service.completedCancellationStates == [true])
        #expect(model.displayedNodes.map(\.id) == [current.id])
    }

    @MainActor
    @Test
    func testSameContentRestartsCancelledSearch() async throws {
        let target = makeTestFileNode(id: "/root/target.txt", name: "target.txt", size: 20)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [target])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [target]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let query = SearchNormalizer.normalize("target")
        let service = DelayedFileSearchService(
            delayedQuery: query,
            delayedIDs: [target.id],
            immediateIDsByQuery: [:]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        try await service.waitUntilStarted(query)
        model.cleanup()

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())

        try await waitForStartCount(service, query: query, count: 2)
        #expect(model.isSearchingEntireScan)
        try await service.releaseDelayedResults()
        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [target.id])
        model.cleanup()
    }

    @MainActor
    @Test
    func testCleanupAfterCompletedSearchDoesNotForceSameContentRefresh() async throws {
        let target = makeTestFileNode(id: "/root/target.txt", name: "target.txt", size: 20)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [target])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [target]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let query = SearchNormalizer.normalize("target")
        let service = DelayedFileSearchService(
            delayedQuery: "delayed",
            delayedIDs: [],
            immediateIDsByQuery: [query: [target.id]]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        try await waitForSearchToFinish(model)
        let initialStartCount = await service.startCount(for: query)
        #expect(initialStartCount == 1)

        model.cleanup()
        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())

        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [target.id])
        let finalStartCount = await service.startCount(for: query)
        #expect(finalStartCount == 1)
    }

    @MainActor
    @Test
    func testSameContentUpdateDoesNotRestartActiveSearch() async throws {
        let target = makeTestFileNode(id: "/root/target.txt", name: "target.txt", size: 20)
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: [target])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [target]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let query = SearchNormalizer.normalize("target")
        let service = DelayedFileSearchService(
            delayedQuery: query,
            delayedIDs: [target.id],
            immediateIDsByQuery: [:]
        )
        defer { Task { try? await service.releaseDelayedResults() } }
        let model = FileBrowserModel(searchService: service, searchDebounceDuration: .zero)
        defer { model.cleanup() }

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())
        model.setSearchScope(.entireScan)
        model.setActiveSearchText("target")
        try await service.waitUntilStarted(query)

        model.updateContent(makeBrowserTestNavigation(snapshot: snapshot).browserContent())

        try await service.releaseDelayedResults()
        try await waitForSearchToFinish(model)
        #expect(model.displayedNodes.map(\.id) == [target.id])
        let startCount = await service.startCount(for: query)
        #expect(startCount == 1)
        model.cleanup()
    }
}

@MainActor
private func waitForSearchToFinish(
    _ model: FileBrowserModel,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await waitUntil("file browser search", sourceLocation: sourceLocation) {
        !model.isSearchingEntireScan
    }
}

private func waitForStartCount(
    _ service: DelayedFileSearchService,
    query: String,
    count: Int,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await waitUntil("file browser search to start", sourceLocation: sourceLocation) {
        await service.startCount(for: query) >= count
    }
}

private func assertCancellation<T>(
    of task: Task<T, Error>,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        _ = try await task.value
        Issue.record("Expected cancellation", sourceLocation: sourceLocation)
    } catch is CancellationError {
    } catch {
        Issue.record("Expected CancellationError, got \(error)", sourceLocation: sourceLocation)
    }
}

private func makeSearchTestFileNode(
    id: String,
    path: String,
    name: String,
    isSynthetic: Bool = false,
    url: URL? = nil
) -> FileNodeRecord {
    FileNodeRecord(
        id: id,
        url: url ?? URL(filePath: path),
        name: name,
        isDirectory: false,
        isSymbolicLink: false,
        allocatedSize: 1,
        logicalSize: 1,
        descendantFileCount: 1,
        lastModified: nil,
        isPackage: false,
        isAccessible: true,
        isSelfAccessible: true,
        isSynthetic: isSynthetic,
        isAutoSummarized: false
    )
}

@MainActor
private func waitForCurrentContentsRefreshToFinish(
    _ model: FileBrowserModel,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await waitUntil("current contents refresh", sourceLocation: sourceLocation) {
        !model.isRefreshingCurrentContents
    }
}

private actor DelayedFileSearchService: FileSearching {
    private let delayedQuery: String
    private let delayedIDs: [FileNodeRecord.ID]
    private let immediateIDsByQuery: [String: [FileNodeRecord.ID]]
    // Deliberately ignore cancellation to exercise rejection of late results.
    private var delayedContinuations: [CheckedContinuation<Void, Never>] = []
    private(set) var completedCancellationStates: [Bool] = []
    private var startCountByQuery: [String: Int] = [:]

    init(
        delayedQuery: String,
        delayedIDs: [FileNodeRecord.ID],
        immediateIDsByQuery: [String: [FileNodeRecord.ID]]
    ) {
        self.delayedQuery = delayedQuery
        self.delayedIDs = delayedIDs
        self.immediateIDsByQuery = immediateIDsByQuery
    }

    func search(
        snapshotID: UUID,
        treeStore: FileTreeStore,
        query: FileBrowserQuery,
        sortOrder: [FileNodeTableComparator],
        excludingSubtreesRootedAt hiddenNodeIDs: Set<FileNodeRecord.ID>
    ) async throws -> FileNodeList {
        let normalizedQuery = query.prepared().normalizedText
        markStarted(normalizedQuery)

        let matchedIDs: [FileNodeRecord.ID]
        if normalizedQuery == delayedQuery {
            await withCheckedContinuation { delayedContinuations.append($0) }
            completedCancellationStates.append(Task.isCancelled)
            matchedIDs = delayedIDs
        } else {
            matchedIDs = immediateIDsByQuery[normalizedQuery] ?? []
        }

        return FileNodeList(try FileBrowserResults.sorted(
            matchedIDs.compactMap { treeStore.nodesByID[$0] },
            sortOrder: sortOrder,
            fileTreeStore: treeStore
        ))
    }

    func pruneIndexes(keeping treeStore: FileTreeStore?) async {}

    func releaseDelayedResults() async throws {
        let expected = completedCancellationStates.count + delayedContinuations.count
        let continuations = delayedContinuations
        delayedContinuations.removeAll()
        continuations.forEach { $0.resume() }
        try await waitUntil("released search work returned") {
            await self.completedCancellationStates.count == expected
        }
    }

    func waitUntilStarted(_ query: String) async throws {
        try await waitUntil("search started for \(query)") { await self.startCount(for: query) > 0 }
    }

    func startCount(for query: String) -> Int {
        startCountByQuery[query, default: 0]
    }

    private func markStarted(_ query: String) {
        startCountByQuery[query, default: 0] += 1
    }
}
