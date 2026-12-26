import Combine
import Foundation

enum FileBrowserFindTarget: Equatable, Sendable {
    case currentContents
    case entireScan
}

struct BrowserPresentation {
    let nodes: FileNodeList
    let context: FileBrowserDisplayContext
    private let rowsByNodeID: FileNodeList.RowLookup

    fileprivate init(state: FileBrowserDisplayState) {
        nodes = state.nodes
        context = state.context
        rowsByNodeID = state.rowsByNodeID
    }

    func row(for nodeID: FileNodeRecord.ID) -> Int? {
        rowsByNodeID[nodeID]
    }
}

@MainActor
final class FileBrowserModel: ObservableObject {
    @Published private(set) var currentContentsQuery = FileBrowserQuery()
    @Published private(set) var entireScanQuery = FileBrowserQuery()
    @Published private(set) var searchScope: FileBrowserFindTarget = .currentContents
    @Published private(set) var sortOrder = [FileNodeTableComparator(field: .allocatedSize, order: .reverse)]
    @Published private(set) var isSearchingEntireScan = false
    /// Whether to replace the previous rows while a search of the entire scan runs.
    /// Most searches finish so soon that this would only make the table flicker.
    @Published private(set) var hidesRowsWhileSearching = false
    @Published private(set) var isRefreshingCurrentContents = false
    @Published private var displayState = FileBrowserDisplayState()

    private let searchService: any FileSearching
    private let displayService = FileBrowserDisplayService()
    private let searchDebounceDuration: Duration
    private let slowSearchDelay: Duration
    private let currentContentsAsyncThreshold: Int
    private let releases: BackgroundReleaseQueue
    private var searchTask: Task<Void, Never>?
    private var slowSearchTask: Task<Void, Never>?
    private var searchIndexPruneTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var content = BrowserContent.empty
    private var contentRevision = 0
    private var needsRefreshAfterCleanup = false

    private var nodes: [FileNodeRecord] { content.nodes }
    private var snapshotID: UUID? { content.snapshotID }
    private var fileTreeStore: FileTreeStore? { content.fileTreeStore }
    private var hiddenNodeIDs: Set<FileNodeRecord.ID> { content.hiddenNodeIDs }

    init(
        searchService: any FileSearching = FileSearchService(),
        searchDebounceDuration: Duration = .milliseconds(50),
        slowSearchDelay: Duration = .milliseconds(150),
        currentContentsAsyncThreshold: Int = 512,
        releases: BackgroundReleaseQueue = .shared
    ) {
        self.searchService = searchService
        self.searchDebounceDuration = searchDebounceDuration
        self.slowSearchDelay = slowSearchDelay
        self.currentContentsAsyncThreshold = currentContentsAsyncThreshold
        self.releases = releases
    }

    deinit {
        searchTask?.cancel()
        slowSearchTask?.cancel()
        searchIndexPruneTask?.cancel()
    }

    var activeQuery: FileBrowserQuery {
        switch searchScope {
        case .currentContents:
            currentContentsQuery
        case .entireScan:
            entireScanQuery
        }
    }

    var presentation: BrowserPresentation {
        BrowserPresentation(state: displayState)
    }

    var displayedNodes: FileNodeList {
        displayState.nodes
    }

    var tableGeneration: Int { displayState.tableGeneration }

    var isDisplayingCurrentResults: Bool {
        displayState.context == currentDisplayContext
    }

    func displayedNode(id: FileNodeRecord.ID) -> FileNodeRecord? {
        displayState.node(id: id)
    }

    func displayedNodes(ids: Set<FileNodeRecord.ID>) -> [FileNodeRecord] {
        displayState.nodes(ids: ids)
    }

    func firstDisplayedNodeID(in ids: Set<FileNodeRecord.ID>) -> FileNodeRecord.ID? {
        displayState.firstNodeID(in: ids)
    }

    func displayValues(
        for node: FileNodeRecord,
        hidesPackageContents: Bool = false
    ) -> FileBrowserNodeDisplayValues {
        displayState.displayValues(for: node, hidesPackageContents: hidesPackageContents)
    }

    func packageContentsAreHidden(for node: FileNodeRecord) -> Bool {
        FileBrowserPackageContents.areHidden(for: node, fileTreeStore: fileTreeStore)
    }

    var isShowingEntireScanResults: Bool {
        searchScope == .entireScan && entireScanQuery.isActive
    }

    var isFilteringCurrentContents: Bool {
        searchScope == .currentContents && currentContentsQuery.isActive
    }

    /// Whether the rows come from this content, not from the folder before it.
    func isShowing(_ refreshID: BrowserContent.RefreshID) -> Bool {
        content.refreshID == refreshID
    }

    func updateContent(_ content: BrowserContent) {
        let nextSnapshotID = content.snapshotID
        let previousSnapshotID = snapshotID
        guard needsRefreshAfterCleanup || self.content.refreshID != content.refreshID else {
            return
        }

        let previousContext = currentDisplayContext
        let requiresRefresh = needsRefreshAfterCleanup
        needsRefreshAfterCleanup = false
        contentRevision += 1
        if nodes.count > 512 { releases.discard(nodes) }
        if fileTreeStore?.contentID != content.fileTreeStore?.contentID,
           let oldStore = fileTreeStore, oldStore.backingNodeCapacity > 512 {
            releases.discard(oldStore)
        }
        self.content = content
        pruneSearchIndexesIfNeeded(previousSnapshotID: previousSnapshotID, nextSnapshotID: nextSnapshotID)
        if requiresRefresh || currentDisplayContext != previousContext {
            refreshDisplayedNodes()
        }
    }

    func showCurrentContents() {
        currentContentsQuery = FileBrowserQuery()
        searchScope = .currentContents
        refreshDisplayedNodes()
    }

    /// Each scope keeps its own query. Without one, the entire scan starts with that of
    /// the current contents. The other way, the current contents show again.
    func setSearchScope(_ scope: FileBrowserFindTarget) {
        guard searchScope != scope else { return }
        searchScope = scope
        if scope == .entireScan, !entireScanQuery.isActive {
            entireScanQuery = currentContentsQuery
        }
        refreshDisplayedNodes()
    }

    func setActiveQuery(_ query: FileBrowserQuery) {
        switch searchScope {
        case .currentContents:
            guard currentContentsQuery != query else { return }
            currentContentsQuery = query
        case .entireScan:
            guard entireScanQuery != query else { return }
            entireScanQuery = query
        }
        refreshDisplayedNodes()
    }

    func clearActiveQuery() {
        setActiveQuery(FileBrowserQuery())
    }

    func setSortOrder(_ order: [FileNodeTableComparator]) {
        guard sortOrder != order else { return }
        sortOrder = order
        refreshDisplayedNodes()
    }

    func cleanup() {
        let canceledDisplayRefresh = isSearchingEntireScan || isRefreshingCurrentContents
        cancelPendingSearch(clearLoading: true)
        needsRefreshAfterCleanup = needsRefreshAfterCleanup || canceledDisplayRefresh
        searchIndexPruneTask?.cancel()
        searchIndexPruneTask = nil
    }

    private func pruneSearchIndexesIfNeeded(previousSnapshotID: UUID?, nextSnapshotID: UUID?) {
        guard previousSnapshotID != nil,
              previousSnapshotID != nextSnapshotID else { return }

        searchIndexPruneTask?.cancel()
        searchIndexPruneTask = Task { [searchService, fileTreeStore] in
            guard !Task.isCancelled else { return }
            await searchService.pruneIndexes(keeping: fileTreeStore)
        }
    }

    private func cancelPendingSearch(clearLoading: Bool) {
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
        if clearLoading {
            setIsSearchingEntireScan(false)
            setIsRefreshingCurrentContents(false)
        }
    }

    private var currentDisplayContext: FileBrowserDisplayContext {
        FileBrowserDisplayContext(
            source: isShowingEntireScanResults
                ? .entireScan
                : .currentContents(contentID: content.contentID, revision: contentRevision),
            snapshotID: snapshotID,
            treeContentID: fileTreeStore?.contentID,
            query: activeQuery,
            sortOrder: sortOrder,
            hiddenNodeIDs: hiddenNodeIDs
        )
    }

    private func refreshDisplayedNodes() {
        cancelPendingSearch(clearLoading: false)

        if isShowingEntireScanResults {
            setIsRefreshingCurrentContents(false)
            scheduleEntireScanSearch()
        } else {
            setIsSearchingEntireScan(false)
            rebuildCurrentContentsResults()
        }
    }

    private func rebuildCurrentContentsResults() {
        let query = isFilteringCurrentContents ? currentContentsQuery : FileBrowserQuery()
        let displayContext = currentDisplayContext

        guard shouldRefreshCurrentContentsAsynchronously(nodes) else {
            let visibleNodes = FileBrowserResults.visibleNodes(
                nodes,
                hiddenNodeIDs: hiddenNodeIDs,
                fileTreeStore: fileTreeStore
            )
            setIsRefreshingCurrentContents(false)
            // This throws only when it is cancelled, and nothing cancels it here.
            let displayedNodes = try? FileBrowserResults.filteredAndSortedCurrentContents(
                visibleNodes,
                query: query,
                sortOrder: sortOrder,
                fileTreeStore: fileTreeStore
            )
            applyDisplayedNodes(displayedNodes ?? [], context: displayContext)
            return
        }

        scheduleCurrentContentsRefresh(
            nodes: nodes,
            query: query,
            displayContext: displayContext
        )
    }

    private func shouldRefreshCurrentContentsAsynchronously(_ nodes: [FileNodeRecord]) -> Bool {
        !nodes.isEmpty && nodes.count >= currentContentsAsyncThreshold
    }

    private func scheduleCurrentContentsRefresh(
        nodes: [FileNodeRecord],
        query: FileBrowserQuery,
        displayContext: FileBrowserDisplayContext
    ) {
        let sortOrder = sortOrder
        let fileTreeStore = fileTreeStore
        let hiddenNodeIDs = hiddenNodeIDs
        let request = FileBrowserDisplayRequest(
            generation: searchGeneration,
            displayContext: displayContext
        )
        let debounceDuration = query.hasText ? searchDebounceDuration : Duration.zero

        setIsRefreshingCurrentContents(true)
        searchTask = Task.detached(priority: .userInitiated) { [weak self, displayService, releases] in
            do {
                await releases.waitForPendingReleases()
                try Task.checkCancellation()
                let projection = try await displayService.currentContentsProjection(
                    nodes,
                    query: query,
                    sortOrder: sortOrder,
                    hiddenNodeIDs: hiddenNodeIDs,
                    fileTreeStore: fileTreeStore,
                    debounceDuration: debounceDuration
                )
                try Task.checkCancellation()

                await MainActor.run { [weak self] in
                    guard let self,
                          isCurrent(request) else {
                        return
                    }

                    applyDisplayedProjection(projection, context: request.displayContext)
                    setIsRefreshingCurrentContents(false)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self,
                          isCurrent(request) else {
                        return
                    }

                    setIsRefreshingCurrentContents(false)
                }
            }
        }
    }

    private func scheduleEntireScanSearch() {
        guard let snapshotID, let fileTreeStore else {
            setIsSearchingEntireScan(false)
            applyDisplayedNodes([], context: currentDisplayContext)
            return
        }

        let query = entireScanQuery
        let sortOrder = sortOrder
        let debounceDuration = query.hasText ? searchDebounceDuration : Duration.zero
        let hiddenNodeIDs = hiddenNodeIDs
        let request = FileBrowserDisplayRequest(
            generation: searchGeneration,
            displayContext: currentDisplayContext
        )

        setIsSearchingEntireScan(true)
        hideRowsIfSearchIsSlow()
        searchTask = Task.detached(priority: .userInitiated) { [weak self, searchService, releases] in
            do {
                try await Task.sleep(for: debounceDuration)
                await releases.waitForPendingReleases()
                try Task.checkCancellation()
                let matchedNodes = try await searchService.search(
                    snapshotID: snapshotID,
                    treeStore: fileTreeStore,
                    query: query,
                    sortOrder: sortOrder,
                    excludingSubtreesRootedAt: hiddenNodeIDs
                )
                let projection = try FileBrowserDisplayProjection(
                    nodes: matchedNodes,
                    cancellationCheck: { try Task.checkCancellation() }
                )
                try Task.checkCancellation()

                await MainActor.run { [weak self] in
                    guard let self,
                          isCurrent(request) else {
                        return
                    }

                    applyDisplayedProjection(projection, context: request.displayContext)
                    setIsSearchingEntireScan(false)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self,
                          isCurrent(request) else {
                        return
                    }

                    setIsSearchingEntireScan(false)
                    applyDisplayedNodes([], context: request.displayContext)
                }
            }
        }
    }

    private func isCurrent(_ request: FileBrowserDisplayRequest) -> Bool {
        searchGeneration == request.generation &&
            currentDisplayContext == request.displayContext
    }

    private func applyDisplayedNodes(
        _ nodes: [FileNodeRecord],
        context: FileBrowserDisplayContext
    ) {
        applyDisplayedProjection(
            FileBrowserDisplayProjection(nodes: nodes),
            context: context
        )
    }

    private func applyDisplayedProjection(
        _ projection: FileBrowserDisplayProjection,
        context: FileBrowserDisplayContext
    ) {
        if displayState.nodes.isLargeToRelease {
            releases.discard((displayState.nodes, displayState.rowsByNodeID, displayState.displayValueCache))
        }
        displayState = FileBrowserDisplayState(
            projection: projection,
            context: context,
            replacing: displayState
        )
    }

    private func setIsSearchingEntireScan(_ isSearching: Bool) {
        guard isSearchingEntireScan != isSearching else { return }
        isSearchingEntireScan = isSearching
        if !isSearching {
            slowSearchTask?.cancel()
            slowSearchTask = nil
            hidesRowsWhileSearching = false
        }
    }

    /// Typing restarts the search but not the delay, so old rows never stay for long.
    private func hideRowsIfSearchIsSlow() {
        // "No Matching Items" would be wrong about the new query.
        guard !displayState.nodes.isEmpty,
              displayState.context.differsOnlyInQueryOrSortOrder(from: currentDisplayContext) else {
            slowSearchTask?.cancel()
            slowSearchTask = nil
            if !hidesRowsWhileSearching { hidesRowsWhileSearching = true }
            return
        }
        guard slowSearchTask == nil, !hidesRowsWhileSearching else { return }
        slowSearchTask = Task { [weak self, slowSearchDelay] in
            guard (try? await Task.sleep(for: slowSearchDelay)) != nil else { return }
            self?.hidesRowsWhileSearching = true
        }
    }

    private func setIsRefreshingCurrentContents(_ isRefreshing: Bool) {
        guard isRefreshingCurrentContents != isRefreshing else { return }
        isRefreshingCurrentContents = isRefreshing
    }
}
