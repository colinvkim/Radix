import Combine
import Foundation

nonisolated enum ScanComparisonScope: Hashable, Sendable {
    /// What is directly in the open folder.
    case folder
    /// Every single change in the open folder, at any depth.
    case allChanges
}

/// Where the user is in a comparison: the open folder, what is selected, and which changes show.
@MainActor
final class ScanComparisonBrowserModel: ObservableObject {
    typealias ChangeKinds = Set<ScanComparisonChangeKind>

    nonisolated struct WorkInput: Sendable {
        let comparison: ScanComparison
        let scope: ScanComparisonScope
        let query: ScanComparisonRowQuery
        let searchIndex: ScanComparisonSearchIndex?
        /// The current lines, when only their order changes.
        var listingToSort: ScanComparisonListing?
    }

    nonisolated struct WorkOutput: Sendable {
        let listing: ScanComparisonListing
        var searchIndex: ScanComparisonSearchIndex?
    }

    typealias Processor = @Sendable (WorkInput) async throws -> WorkOutput
    typealias Sleeper = @Sendable (UInt64) async throws -> Void

    private struct Request: Equatable {
        let scope: ScanComparisonScope
        let query: ScanComparisonRowQuery
    }

    nonisolated static let allChangeKinds = ChangeKinds(ScanComparisonChangeKind.allCases)

    let comparison: ScanComparison

    /// The open folder relative to the scanned one, which has an empty path.
    @Published private(set) var folderPath = ""
    @Published private(set) var selectedPath: String?
    @Published var scope = ScanComparisonScope.folder { didSet { refresh() } }
    @Published var searchText = "" { didSet { refresh() } }
    @Published var changeKinds = allChangeKinds {
        didSet {
            // Nothing on screen would show what is selected.
            if let selectedPath, comparison.changeTree.nodesByPath[selectedPath]?.includes(any: changeKinds) == false {
                self.selectedPath = nil
            }
            refresh()
        }
    }
    @Published var sortOrder = ScanComparisonRowComparator.defaultSortOrder { didSet { refresh() } }
    @Published private(set) var listing = ScanComparisonListing.empty
    @Published private(set) var isRefreshing = false
    /// Changes with the lines on screen, but not when they are only sorted.
    @Published private(set) var listingGeneration = 0

    private var backPaths: [String] = []
    private var forwardPaths: [String] = []

    private let searchDebounceNanoseconds: UInt64
    private let processor: Processor
    private let sleeper: Sleeper
    private var refreshTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var latestRequest: Request?
    private var displayedRequest: Request?
    private var searchIndex: ScanComparisonSearchIndex?

    init(
        comparison: ScanComparison,
        searchDebounceNanoseconds: UInt64 = 200_000_000,
        processor: @escaping Processor = ScanComparisonBrowserModel.process,
        sleeper: @escaping Sleeper = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.comparison = comparison
        self.searchDebounceNanoseconds = searchDebounceNanoseconds
        self.processor = processor
        self.sleeper = sleeper
        refresh()
    }

    // MARK: Folders

    var canGoBack: Bool { !backPaths.isEmpty }
    var canGoForward: Bool { !forwardPaths.isEmpty }
    var canGoToParent: Bool { !folderPath.isEmpty }

    /// Nil for the scanned folder.
    var folder: ScanComparisonAggregateChange? {
        comparison.changeTree.nodesByPath[folderPath]
    }

    /// The open folder and what contains it, outermost first, without the scanned folder.
    var folders: [ScanComparisonAggregateChange] {
        comparison.changeTree.nodes(to: folderPath)
    }

    func canOpen(_ path: String?) -> Bool {
        guard let path, path != folderPath else { return false }
        return path.isEmpty || !comparison.changeTree.childPaths(of: path).isEmpty
    }

    func open(_ path: String, selecting selection: String? = nil) {
        guard canOpen(path) else { return }
        backPaths.append(folderPath)
        forwardPaths = []
        show(path, selecting: selection)
    }

    func openSelection() {
        guard let selectedPath, canOpen(selectedPath) else { return }
        open(selectedPath)
    }

    func goBack() {
        guard let path = backPaths.popLast() else { return }
        forwardPaths.append(folderPath)
        // Going back up shows where the user came from.
        show(path, selecting: child(of: path, containing: folderPath))
    }

    func goForward() {
        guard let path = forwardPaths.popLast() else { return }
        backPaths.append(folderPath)
        show(path, selecting: child(of: path, containing: folderPath))
    }

    func goToParent() {
        guard canGoToParent else { return }
        open(comparison.changeTree.nodesByPath[folderPath]?.parentPath ?? "", selecting: folderPath)
    }

    private func show(_ path: String, selecting selection: String?) {
        folderPath = path
        selectedPath = selection
        refresh()
    }

    private func child(of folder: String, containing path: String) -> String? {
        let nodes = comparison.changeTree.nodes(to: path)
        guard !folder.isEmpty else { return nodes.first?.relativePath }
        guard let index = nodes.firstIndex(where: { $0.relativePath == folder }) else { return nil }
        return nodes.indices.contains(index + 1) ? nodes[index + 1].relativePath : nil
    }

    // MARK: Selection

    /// `path` can be anything the map shows, also deeper than the list.
    func select(_ path: String?) {
        guard path != selectedPath else { return }
        selectedPath = path
    }

    var selectedItem: ScanComparisonItem? {
        guard let selectedPath else { return nil }
        return item(at: selectedPath)
    }

    func item(at path: String) -> ScanComparisonItem? {
        comparison.changeTree.nodesByPath[path].map {
            ScanComparisonItem(aggregate: $0, in: comparison.rows, changeKinds: Self.allChangeKinds)
        }
    }

    // MARK: Totals

    struct KindSummary: Identifiable {
        let kind: ScanComparisonChangeKind
        let count: Int
        let allocatedDelta: Int64

        var id: ScanComparisonChangeKind { kind }
    }

    private lazy var allTotals = ScanComparisonTotals(rows: comparison.rows)

    /// The totals of the open folder.
    var totals: ScanComparisonTotals {
        folder.map(ScanComparisonTotals.init(folder:)) ?? allTotals
    }

    /// The kinds of changes in the open folder.
    var kindSummaries: [KindSummary] {
        let totals = self.totals
        return ScanComparisonChangeKind.allCases.compactMap { kind in
            totals.byKind[kind].map { KindSummary(kind: kind, count: $0.count, allocatedDelta: $0.added - $0.freed) }
        }
    }

    private lazy var movedRows = comparison.summary.movedCount > 0
        ? comparison.rows.filter { $0.kind == .moved }
        : []
    private var movedSizes: [String: Int64] = [:]

    /// How much moved into a folder from outside, minus what moved out. It changes the size of
    /// the folder without using or freeing space.
    func movedSize(into path: String) -> Int64 {
        guard !path.isEmpty, !movedRows.isEmpty else { return 0 }
        if let size = movedSizes[path] { return size }
        let size = movedRows.reduce(Int64(0)) { sum, row in
            guard let origin = row.movedFromRelativePath else { return sum }
            let isInside = FilePathContainment.remainder(of: row.relativePath, below: path) != nil
            let wasInside = FilePathContainment.remainder(of: origin, below: path) != nil
            guard isInside != wasInside else { return sum }
            let size = row.beforeAllocatedSize ?? row.afterAllocatedSize ?? 0
            return ScanIntegerMath.saturatingAdd(sum, isInside ? size : -size)
        }
        movedSizes[path] = size
        return size
    }

    // MARK: List

    var isFiltered: Bool { hiddenKindCount > 0 }

    var hiddenKindCount: Int { Self.allChangeKinds.count - changeKinds.count }

    var isSearching: Bool { query.hasSearchText }

    private var query: ScanComparisonRowQuery {
        ScanComparisonRowQuery(
            changeKinds: changeKinds, searchText: searchText, sortOrder: sortOrder, pathPrefix: folderPath
        )
    }

    private func refresh() {
        let request = Request(scope: scope, query: query)
        guard latestRequest != request else { return }

        let isTyping = latestRequest.map {
            $0.scope == request.scope && $0.query.pathPrefix == request.query.pathPrefix
                && $0.query.searchText != request.query.searchText
        } ?? false
        latestRequest = request

        refreshTask?.cancel()
        generation &+= 1
        let requestGeneration = generation
        let isSortOnly = displayedRequest?.scope == request.scope
            && displayedRequest?.query.hasSameFilters(as: request.query) == true
        let input = WorkInput(
            comparison: comparison,
            scope: request.scope,
            query: request.query,
            searchIndex: searchIndex,
            listingToSort: isSortOnly ? listing : nil
        )
        let processor = self.processor
        let sleeper = self.sleeper
        let debounceNanoseconds = isTyping ? searchDebounceNanoseconds : 0
        isRefreshing = true

        refreshTask = Task { [weak self] in
            var output: WorkOutput?
            do {
                if debounceNanoseconds > 0 { try await sleeper(debounceNanoseconds) }
                output = try await processor(input)
                try Task.checkCancellation()
            } catch {
                output = nil
            }
            guard let self, generation == requestGeneration else { return }
            if let output {
                let previous = listing
                listing = output.listing
                BackgroundReleaseQueue.shared.discard(previous)
                displayedRequest = request
                searchIndex = output.searchIndex ?? searchIndex
                if !isSortOnly { listingGeneration &+= 1 }
            }
            isRefreshing = false
            refreshTask = nil
        }
    }

    func cancel() {
        refreshTask?.cancel()
        refreshTask = nil
        generation &+= 1
        isRefreshing = false
    }

    nonisolated static func process(_ input: WorkInput) async throws -> WorkOutput {
        let task = Task.detached(priority: .userInitiated) {
            let check: CancellationCheck = { try Task.checkCancellation() }
            let query = input.query
            if let listing = input.listingToSort {
                return WorkOutput(listing: try listing.sorted(using: query.sortOrder, cancellationCheck: check))
            }
            switch input.scope {
            case .folder:
                return WorkOutput(listing: try items(in: input.comparison, query: query, check: check))
            case .allChanges:
                let rows = input.comparison.rows
                let searchIndex = try input.searchIndex ?? (
                    query.hasSearchText ? ScanComparisonSearchIndex(rows: rows, cancellationCheck: check) : nil
                )
                // The rows of a comparison are in this order already.
                let isDefaultOrder = query.sortOrder == ScanComparisonRowComparator.defaultSortOrder
                let order = try ScanComparisonRowQuery(
                    changeKinds: query.changeKinds, searchText: query.searchText,
                    sortOrder: isDefaultOrder ? [] : query.sortOrder, pathPrefix: query.pathPrefix
                ).matchingIndices(in: rows, searchIndex: searchIndex, cancellationCheck: check)
                return WorkOutput(listing: ScanComparisonListing(rows: rows, order: order), searchIndex: searchIndex)
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func items(
        in comparison: ScanComparison,
        query: ScanComparisonRowQuery,
        check: CancellationCheck
    ) throws -> ScanComparisonListing {
        let searchText = SearchNormalizer.normalize(query.searchText.trimmingCharacters(in: .whitespacesAndNewlines))
        let tree = comparison.changeTree
        var items: [ScanComparisonItem] = []
        for (offset, path) in tree.childPaths(of: query.pathPrefix ?? "").enumerated() {
            if offset.isMultiple(of: 256) { try check() }
            guard let node = tree.nodesByPath[path],
                  node.includes(any: query.changeKinds),
                  searchText.isEmpty || SearchNormalizer.normalize(node.name).contains(searchText) else { continue }
            items.append(ScanComparisonItem(aggregate: node, in: comparison.rows, changeKinds: query.changeKinds))
        }
        return ScanComparisonListing(items: try ScanComparisonRowComparator.sorted(
            items, using: query.sortOrder, cancellationCheck: check
        ))
    }
}
