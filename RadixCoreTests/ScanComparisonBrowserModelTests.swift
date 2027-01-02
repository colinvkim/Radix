import Foundation
import Testing

@testable import RadixCore

@MainActor
struct ScanComparisonBrowserModelTests {
    // MARK: Folders

    @Test
    func opensFoldersAndGoesBackToWhereItCameFrom() async throws {
        let model = try await makeModel()
        #expect(model.folders.isEmpty)
        #expect(!model.canGoBack && !model.canGoForward && !model.canGoToParent)

        model.open("Users")
        model.open("Users/ann")
        #expect(model.folders.map(\.relativePath) == ["Users", "Users/ann"])
        #expect(model.selectedPath == nil)

        model.goBack()
        #expect(model.folderPath == "Users")
        #expect(model.selectedPath == "Users/ann")
        model.goBack()
        #expect(model.folderPath == "")
        #expect(model.selectedPath == "Users")
        #expect(!model.canGoBack)

        model.goForward()
        model.goForward()
        #expect(model.folderPath == "Users/ann")
        #expect(!model.canGoForward)

        model.goToParent()
        #expect(model.folderPath == "Users")
        #expect(model.selectedPath == "Users/ann")
        #expect(model.canGoBack)
    }

    @Test
    func openingAnotherFolderForgetsTheWayForward() async throws {
        let model = try await makeModel()
        model.open("Users/ann")
        model.goBack()
        #expect(model.canGoForward)

        model.open("Apps")
        #expect(!model.canGoForward)
        model.goToParent()
        #expect(model.folderPath == "")
        #expect(!model.canGoToParent)
    }

    @Test
    func opensOnlyFoldersWithChangesInside() async throws {
        let model = try await makeModel()
        for path in ["Users/ann/new.bin", "missing", ""] {
            #expect(!model.canOpen(path))
            model.open(path)
            #expect(model.folderPath == "")
        }
        #expect(!model.canOpen(nil))

        model.select("Users/ann/new.bin")
        model.openSelection()
        #expect(model.folderPath == "")
        model.select("Users/ann")
        model.openSelection()
        #expect(model.folderPath == "Users/ann")
    }

    // MARK: List

    @Test
    func listsWhatIsInTheFolderOrEveryChangeInside() async throws {
        let model = try await makeModel()
        #expect(model.listing.map(\.relativePath) == ["Users", "Apps"])
        #expect(model.listing.map(\.changeCount) == [3, 1])
        #expect(model.listing.largestAmount == 110)

        model.scope = .allChanges
        try await settle(model)
        #expect(model.listing.map(\.name) == ["new.bin", "old.bin", "app.bin", "grown.bin"])

        model.open("Users")
        try await settle(model)
        #expect(model.listing.map(\.name) == ["new.bin", "old.bin", "grown.bin"])

        model.scope = .folder
        try await settle(model)
        #expect(model.listing.map(\.relativePath) == ["Users/ann", "Users/bob"])
    }

    @Test
    func foldersCountOnlyTheChosenKinds() async throws {
        let model = try await makeModel()
        #expect(!model.isFiltered)

        model.changeKinds = [.grew]
        try await settle(model)
        #expect(model.isFiltered)
        let users = try #require(model.listing.first)
        #expect(model.listing.count == 1)
        #expect(users.allocatedDelta == 10)
        #expect(users.changeCount == 1)

        // The inspector says what really happened, whatever the list shows.
        #expect(model.item(at: "Users")?.allocatedDelta == 60)
        #expect(model.kindSummaries.map(\.kind) == ScanComparisonChangeKind.allCases.filter { [.added, .removed, .grew].contains($0) })

        // What the filter hides can't stay selected.
        model.select("Users")
        model.changeKinds = [.removed]
        #expect(model.selectedPath == "Users")
        model.changeKinds = []
        #expect(model.selectedPath == nil)
        try await settle(model)
        #expect(model.listing.isEmpty)
    }

    @Test
    func searchLooksAtNamesInTheFolderAndPathsInsideIt() async throws {
        let model = try await makeModel()
        model.searchText = " USERS "
        try await settle(model)
        #expect(model.isSearching)
        #expect(model.listing.map(\.name) == ["Users"])

        model.searchText = "bob"
        try await settle(model)
        #expect(model.listing.isEmpty)
        model.scope = .allChanges
        try await settle(model)
        #expect(model.listing.map(\.name) == ["old.bin"])
    }

    @Test
    func sortsBothListsTheSameWay() async throws {
        let model = try await makeModel()
        model.sortOrder = [ScanComparisonRowComparator(field: .decrease, order: .reverse)]
        try await settle(model)
        #expect(model.listing.map(\.name) == ["Users", "Apps"])
        model.sortOrder = [ScanComparisonRowComparator(field: .allocatedDelta)]
        try await settle(model)
        #expect(model.listing.map(\.name) == ["Apps", "Users"])

        model.scope = .allChanges
        try await settle(model)
        #expect(model.listing.map(\.name) == ["old.bin", "grown.bin", "app.bin", "new.bin"])
    }

    @Test
    func sortingKeepsTheLinesAndTheSelection() async throws {
        let recorder = ComparisonProcessorRecorder()
        let model = try await makeModel { try await recorder.process($0) }
        model.select("Users")
        let generation = model.listingGeneration

        model.sortOrder = [ScanComparisonRowComparator(field: .name)]
        try await settle(model)
        #expect(model.listing.map(\.name) == ["Apps", "Users"])
        #expect(model.listingGeneration == generation)
        #expect(await recorder.sortOnly == [false, true])

        // Going back to an earlier value of a filter isn't sorting.
        model.searchText = "x"
        model.searchText = ""
        model.sortOrder = ScanComparisonRowComparator.defaultSortOrder
        try await settle(model)
        #expect(model.listing.map(\.name) == ["Users", "Apps"])
        #expect(model.selectedPath == "Users")
    }

    @Test
    func showingAnItemInItsFolderLeavesTheSearch() async throws {
        let model = try await makeModel()
        model.scope = .allChanges
        model.searchText = "ann/"
        try await settle(model)
        let item = try #require(model.listing.first { $0.name == "new.bin" })

        model.showInFolder(item)
        try await settle(model)
        #expect(model.folderPath == item.parentPath)
        #expect(model.selectedPath == item.relativePath)
        #expect(model.listing.contains { $0.relativePath == item.relativePath })
    }

    @Test
    func namesAreSortedWithoutTheirFolders() async throws {
        let model = ScanComparisonBrowserModel(
            comparison: try await ScanComparisonService().compare(
                before: makeComparisonTree([(path: "A/keep", size: 1, inode: 4), (path: "Z/keep", size: 1, inode: 5)]),
                after: makeComparisonTree([
                    (path: "A/zebra", size: 100, inode: 2), (path: "Z/apple", size: 100, inode: 3),
                    (path: "A/keep", size: 1, inode: 4), (path: "Z/keep", size: 1, inode: 5),
                ])
            ), searchDebounceNanoseconds: 0)
        model.scope = .allChanges
        model.sortOrder = [ScanComparisonRowComparator(field: .name)]
        try await settle(model)
        let names = model.listing.map(\.name)
        #expect(names == ["apple", "zebra"])
    }

    // MARK: Moves

    @Test
    func movedSizeCountsOnlyWhatCrossesTheFolder() async throws {
        func snapshot(_ paths: [(String, UInt64)]) -> ScanSnapshot {
            makeComparisonTree(paths.map { (path: $0.0, size: 100, inode: $0.1) })
        }
        let model = ScanComparisonBrowserModel(
            comparison: try await ScanComparisonService().compare(
                before: snapshot([("a/one", 1), ("a/two", 2), ("b/stays", 3), ("ab/three", 4), ("ab/stays", 5)]),
                after: snapshot([("b/\u{301}one", 1), ("a/renamed", 2), ("b/stays", 3), ("a/three", 4), ("ab/stays", 5)])
            ), searchDebounceNanoseconds: 0)
        #expect(model.comparison.summary.movedCount == 3)

        #expect(model.comparison.movedSizes["b"] == 100)
        #expect(model.comparison.movedSizes["ab"] == -100)
        // One moved out, one moved in, and one only has another name.
        #expect(model.comparison.movedSizes["a", default: 0] == 0)
        #expect(model.comparison.movedSizes[""] == nil)
    }

    // MARK: Background work

    @Test
    func linesStayUntilTheNewOnesAreReady() async throws {
        let gate = ComparisonProcessorGate()
        let model = ScanComparisonBrowserModel(
            comparison: try await makeComparison(), searchDebounceNanoseconds: 0, processor: { try await gate.process($0) }
        )
        try await waitUntil { await gate.requestCount == 1 }
        await gate.resumeRequest(at: 0)
        try await waitUntil { model.listing.count == 2 }

        model.open("Users")
        try await waitUntil { await gate.requestCount == 2 }
        #expect(model.isRefreshing)
        #expect(model.listing.map(\.relativePath) == ["Users", "Apps"])

        await gate.resumeRequest(at: 1)
        try await waitUntil { !model.isRefreshing }
        #expect(model.listing.map(\.relativePath) == ["Users/ann", "Users/bob"])
    }

    @Test
    func olderResultCannotReplaceANewerOne() async throws {
        let gate = ComparisonProcessorGate()
        let model = ScanComparisonBrowserModel(
            comparison: try await makeComparison(), searchDebounceNanoseconds: 0, processor: { try await gate.process($0) }
        )
        try await waitUntil { await gate.requestCount == 1 }
        model.open("Users")
        try await waitUntil { await gate.requestCount == 2 }

        await gate.resumeRequest(at: 1)
        try await waitUntil { !model.isRefreshing }
        await gate.resumeRequest(at: 0)
        for _ in 0..<20 { await Task.yield() }

        #expect(model.listing.map(\.relativePath) == ["Users/ann", "Users/bob"])
    }

    @Test
    func cancelStopsWaitingForTheResult() async throws {
        let gate = ComparisonProcessorGate()
        let model = ScanComparisonBrowserModel(
            comparison: try await makeComparison(), searchDebounceNanoseconds: 0, processor: { try await gate.process($0) }
        )
        try await waitUntil { await gate.requestCount == 1 }
        model.cancel()
        #expect(!model.isRefreshing)

        await gate.resumeRequest(at: 0)
        for _ in 0..<20 { await Task.yield() }
        #expect(model.listing.isEmpty)
    }

    @Test
    func typingWaitsForAPause() async throws {
        let recorder = ComparisonProcessorRecorder()
        let model = ScanComparisonBrowserModel(
            comparison: try await makeComparison(),
            searchDebounceNanoseconds: 1,
            processor: { try await recorder.process($0) },
            sleeper: { _ in
                await Task.yield()
                try Task.checkCancellation()
            }
        )
        try await waitUntil { await recorder.searchTexts.count == 1 }

        model.searchText = "a"
        model.searchText = "ap"
        model.searchText = "app"
        try await settle(model)

        #expect(await recorder.searchTexts == ["", "app"])
        #expect(model.listing.map(\.name) == ["Apps"])
    }

    // MARK: Helpers

    /// Users: +100 and +10 in ann, -50 in bob. Apps: +30.
    private func makeComparison() async throws -> ScanComparison {
        try await ScanComparisonService().compare(
            before: makeComparisonTree([
                (path: "Users/ann/grown.bin", size: 5, inode: nil), (path: "Users/bob/old.bin", size: 50, inode: nil),
                (path: "Users/bob/kept.bin", size: 7, inode: nil), (path: "Apps/kept.bin", size: 7, inode: nil),
            ]),
            after: makeComparisonTree([
                (path: "Users/ann/grown.bin", size: 15, inode: nil), (path: "Users/ann/new.bin", size: 100, inode: nil),
                (path: "Users/bob/kept.bin", size: 7, inode: nil), (path: "Apps/kept.bin", size: 7, inode: nil),
                (path: "Apps/app.bin", size: 30, inode: nil),
            ])
        )
    }

    private func makeModel(
        processor: @escaping ScanComparisonBrowserModel.Processor = ScanComparisonBrowserModel.process
    ) async throws -> ScanComparisonBrowserModel {
        let model = ScanComparisonBrowserModel(
            comparison: try await makeComparison(), searchDebounceNanoseconds: 0, processor: processor
        )
        try await settle(model)
        return model
    }

    private func settle(_ model: ScanComparisonBrowserModel) async throws {
        try await waitUntil { !model.isRefreshing }
    }
}

/// A scan of `/scan` with files at the given relative paths.
func makeComparisonTree(_ files: [(path: String, size: Int64, inode: UInt64?)]) -> ScanSnapshot {
    var childrenByID: [String: [FileNodeRecord]] = [:]
    func folder(_ id: String, below parts: [(rest: ArraySlice<Substring>, size: Int64, inode: UInt64?)]) -> FileNodeRecord {
        var children: [FileNodeRecord] = []
        var names: [Substring] = []
        for part in parts where !names.contains(part.rest.first!) { names.append(part.rest.first!) }
        for name in names {
            let inside = parts.filter { $0.rest.first == name }
            let childID = "\(id)/\(name)"
            if inside.count == 1, inside[0].rest.count == 1 {
                children.append(makeTestFileNode(
                    id: childID, name: String(name), size: inside[0].size,
                    fileIdentity: inside[0].inode.map { FileIdentity(device: 1, inode: $0) }
                ))
            } else {
                children.append(folder(childID, below: inside.map { ($0.rest.dropFirst(), $0.size, $0.inode) }))
            }
        }
        childrenByID[id] = children
        let name = id.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? id
        return makeTestDirectoryNode(id: id, name: name, children: children)
    }
    // Split at bytes: a name can start with a combining mark.
    let root = folder("/scan", below: files.map { file in
        let parts = file.path.unicodeScalars.split(separator: "/").map { Substring($0) }
        return (parts[...], file.size, file.inode)
    })
    return makeTestSnapshot(root: root, store: FileTreeStore(root: root, childrenByID: childrenByID))
}

private actor ComparisonProcessorGate {
    private(set) var requestCount = 0
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]

    func process(_ input: ScanComparisonBrowserModel.WorkInput) async throws -> ScanComparisonBrowserModel.WorkOutput {
        let index = requestCount
        requestCount += 1
        await withCheckedContinuation { continuations[index] = $0 }
        return try await ScanComparisonBrowserModel.process(input)
    }

    func resumeRequest(at index: Int) {
        continuations.removeValue(forKey: index)?.resume()
    }
}

private actor ComparisonProcessorRecorder {
    private(set) var searchTexts: [String] = []
    private(set) var sortOnly: [Bool] = []

    func process(_ input: ScanComparisonBrowserModel.WorkInput) async throws -> ScanComparisonBrowserModel.WorkOutput {
        searchTexts.append(input.query.searchText)
        sortOnly.append(input.listingToSort != nil)
        return try await ScanComparisonBrowserModel.process(input)
    }
}
