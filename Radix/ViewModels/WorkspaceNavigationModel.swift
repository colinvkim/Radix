import Combine
import Foundation

struct WorkspaceNavigationState: Equatable {
    static let emptyTableContentID = "no-snapshot|no-focus"

    fileprivate struct TableSource: Hashable, Sendable {
        let treeContentID: UUID
        let directoryID: FileNodeRecord.ID
    }

    fileprivate enum TableMaterialization: Hashable, Sendable {
        case unrequested
        case loading(TableSource)
        case loaded(TableSource)

        var source: TableSource? {
            switch self {
            case .unrequested: nil
            case .loading(let source), .loaded(let source): source
            }
        }

        var pendingSource: TableSource? {
            if case .loading(let source) = self { return source }
            return nil
        }
    }

    fileprivate var scanSource: ScanBrowserSource?
    var snapshotID: UUID? { scanSource?.snapshotID }
    var fileTreeStore: FileTreeStore? { scanSource?.treeStore }
    var selectedNodeID: FileNodeRecord.ID?
    var selectedNodeIDs: Set<FileNodeRecord.ID>
    var focusedNodeID: FileNodeRecord.ID?
    var focusBackStack: [FileNodeRecord.ID]
    var focusForwardStack: [FileNodeRecord.ID]
    fileprivate(set) var tableNodes: [FileNodeRecord]
    fileprivate(set) var tableContentID: String
    fileprivate(set) var tableContentRevision: Int
    var selectedAncestorIDs: Set<FileNodeRecord.ID>
    fileprivate var tableMaterialization: TableMaterialization = .unrequested

    static let empty = WorkspaceNavigationState(
        scanSource: nil,
        selectedNodeID: nil,
        selectedNodeIDs: [],
        focusedNodeID: nil,
        focusBackStack: [],
        focusForwardStack: [],
        tableNodes: [],
        tableContentID: Self.emptyTableContentID,
        tableContentRevision: 0,
        selectedAncestorIDs: []
    )

    static func == (lhs: WorkspaceNavigationState, rhs: WorkspaceNavigationState) -> Bool {
        lhs.snapshotID == rhs.snapshotID &&
            lhs.fileTreeStore?.contentID == rhs.fileTreeStore?.contentID &&
            lhs.selectedNodeID == rhs.selectedNodeID &&
            lhs.selectedNodeIDs == rhs.selectedNodeIDs &&
            lhs.focusedNodeID == rhs.focusedNodeID &&
            lhs.focusBackStack == rhs.focusBackStack &&
            lhs.focusForwardStack == rhs.focusForwardStack &&
            lhs.tableContentID == rhs.tableContentID &&
            lhs.tableContentRevision == rhs.tableContentRevision &&
            lhs.tableMaterialization == rhs.tableMaterialization &&
            lhs.selectedAncestorIDs == rhs.selectedAncestorIDs
    }
}

struct BrowserContent: Sendable {
    struct RefreshID: Hashable, Sendable {
        fileprivate let snapshotID: UUID?
        fileprivate let treeContentID: UUID?
        fileprivate let contentID: String
        fileprivate let revision: Int
        fileprivate let materialization: WorkspaceNavigationState.TableMaterialization
        fileprivate let hiddenNodeIDs: Set<FileNodeRecord.ID>
    }

    static let empty = BrowserContent(state: .empty, hiddenNodeIDs: [])

    private let scanSource: ScanBrowserSource?
    let nodes: [FileNodeRecord]
    let contentID: String
    let hiddenNodeIDs: Set<FileNodeRecord.ID>
    let isLoading: Bool
    let refreshID: RefreshID

    var snapshotID: UUID? { scanSource?.snapshotID }
    var fileTreeStore: FileTreeStore? { scanSource?.treeStore }

    fileprivate init(state: WorkspaceNavigationState, hiddenNodeIDs: Set<FileNodeRecord.ID>) {
        scanSource = state.scanSource
        nodes = state.tableNodes
        contentID = state.tableContentID
        self.hiddenNodeIDs = hiddenNodeIDs
        isLoading = state.tableMaterialization.pendingSource != nil
        refreshID = RefreshID(
            snapshotID: state.snapshotID,
            treeContentID: state.fileTreeStore?.contentID,
            contentID: state.tableContentID,
            revision: state.tableContentRevision,
            materialization: state.tableMaterialization,
            hiddenNodeIDs: hiddenNodeIDs
        )
    }
}

private extension WorkspaceNavigationState {
    var resolvedFocusNode: FileNodeRecord? {
        fileTreeStore?.node(id: focusedNodeID) ?? fileTreeStore?.root
    }

    func applyingScanContext(
        _ snapshot: ScanSnapshot?,
        loadTableNodesImmediately: Bool = true
    ) -> WorkspaceNavigationState {
        var next = self
        next.scanSource = snapshot?.browserSource

        guard let snapshot else {
            next.selectedNodeID = nil
            next.selectedNodeIDs = []
            next.focusedNodeID = nil
            next.focusBackStack = []
            next.focusForwardStack = []
            return next.refreshedDerivedState()
        }

        next.clearMissingNavigationReferences()
        if next.focusedNodeID == nil {
            next.focusedNodeID = snapshot.root.id
        }
        return next.refreshedDerivedState(loadTableNodesImmediately: loadTableNodesImmediately)
    }

    func reconcilingAfterSnapshotApplied(_ snapshot: ScanSnapshot?) -> WorkspaceNavigationState {
        var next = self
        next.scanSource = snapshot?.browserSource
        next.focusBackStack = []
        next.focusForwardStack = []

        guard let snapshot else {
            next.selectedNodeID = nil
            next.selectedNodeIDs = []
            next.focusedNodeID = nil
            return next.refreshedDerivedState()
        }

        if next.focusedNodeID == nil || snapshot.treeStore.node(id: next.focusedNodeID) == nil {
            var ancestorID = focusedNodeID
            while let missingID = ancestorID, snapshot.treeStore.node(id: missingID) == nil {
                ancestorID = fileTreeStore?.parentID(of: missingID)
            }
            next.focusedNodeID = ancestorID ?? snapshot.root.id
        }

        next.clearMissingSelectionReferences()

        return next.refreshedDerivedState()
    }

    func selecting(_ nodeID: FileNodeRecord.ID?) -> WorkspaceNavigationState {
        var next = self

        guard let nodeID,
              fileTreeStore?.node(id: nodeID) != nil else {
            next.selectedNodeID = nil
            next.selectedNodeIDs = []
            return next.refreshedSelectionState()
        }

        next.selectedNodeID = nodeID
        next.selectedNodeIDs = [nodeID]
        return next.refreshedSelectionState()
    }

    func selecting(
        _ nodeIDs: Set<FileNodeRecord.ID>,
        primaryNodeID: FileNodeRecord.ID?
    ) -> WorkspaceNavigationState {
        guard let fileTreeStore else {
            return selecting(nil)
        }

        // Filtering makes a new set even if all of the IDs stay.
        let validIDs = fileTreeStore.containsAll(nodeIDs)
            ? nodeIDs
            : nodeIDs.filter { fileTreeStore.nodeIndex(id: $0) != nil }
        guard !validIDs.isEmpty else {
            return selecting(nil)
        }

        var next = self
        next.selectedNodeIDs = validIDs

        if let primaryNodeID,
           validIDs.contains(primaryNodeID) {
            next.selectedNodeID = primaryNodeID
        } else if let selectedNodeID,
                  validIDs.contains(selectedNodeID) {
            next.selectedNodeID = selectedNodeID
        } else {
            next.selectedNodeID = next.firstSelectedID(in: validIDs)
        }

        return next.refreshedSelectionState()
    }

    func selectingAndFocusing(_ nodeID: FileNodeRecord.ID) -> WorkspaceNavigationState {
        guard fileTreeStore?.node(id: nodeID) != nil else {
            return selecting(nil)
        }

        var next = self
        next.selectedNodeID = nodeID
        next.selectedNodeIDs = [nodeID]

        if next.focusedNodeID != nodeID {
            if let currentFocusID = next.focusedNodeID {
                next.focusBackStack.append(currentFocusID)
            }
            next.focusForwardStack.removeAll()
            next.focusedNodeID = nodeID
        }

        return next.refreshedDerivedState()
    }

    func revealing(_ nodeID: FileNodeRecord.ID) -> WorkspaceNavigationState {
        guard fileTreeStore?.node(id: nodeID) != nil else {
            return selecting(nil)
        }

        let focusTarget = fileTreeStore?.parent(of: nodeID)?.id ?? nodeID
        var next = self
        if next.focusedNodeID != focusTarget {
            if let currentFocusID = next.focusedNodeID {
                next.focusBackStack.append(currentFocusID)
            }
            next.focusForwardStack.removeAll()
            next.focusedNodeID = focusTarget
        }
        next.selectedNodeID = nodeID
        next.selectedNodeIDs = [nodeID]

        return next.refreshedDerivedState()
    }

    func settingFocusedNodeID(_ nodeID: FileNodeRecord.ID?) -> WorkspaceNavigationState {
        guard let nodeID else {
            var next = self
            next.focusedNodeID = nil
            return next.refreshedDerivedState()
        }

        return focusing(nodeID, recordHistory: false)
    }

    func focusing(_ nodeID: FileNodeRecord.ID?, recordHistory: Bool) -> WorkspaceNavigationState {
        guard let nodeID,
              fileTreeStore?.node(id: nodeID) != nil,
              focusedNodeID != nodeID else {
            return self
        }

        var next = self
        if recordHistory, let currentFocusID = next.focusedNodeID {
            next.focusBackStack.append(currentFocusID)
            next.focusForwardStack.removeAll()
        }

        next.focusedNodeID = nodeID
        next.clearSelectionIfNeeded(forFocus: nodeID)
        return next.refreshedDerivedState()
    }

    func navigatingBack() -> WorkspaceNavigationState {
        var next = self
        guard let previousFocusID = next.focusBackStack.popLast(),
              next.fileTreeStore?.node(id: previousFocusID) != nil else {
            return self
        }

        if let currentFocusID = next.focusedNodeID {
            next.focusForwardStack.append(currentFocusID)
        }

        next.focusedNodeID = previousFocusID
        next.clearSelectionIfNeeded(forFocus: previousFocusID)
        return next.refreshedDerivedState()
    }

    func navigatingForward() -> WorkspaceNavigationState {
        var next = self
        guard let nextFocusID = next.focusForwardStack.popLast(),
              next.fileTreeStore?.node(id: nextFocusID) != nil else {
            return self
        }

        if let currentFocusID = next.focusedNodeID {
            next.focusBackStack.append(currentFocusID)
        }

        next.focusedNodeID = nextFocusID
        next.clearSelectionIfNeeded(forFocus: nextFocusID)
        return next.refreshedDerivedState()
    }

    func reconcilingFocusHistory(
        excluding excludedNodeIDs: Set<FileNodeRecord.ID>
    ) -> WorkspaceNavigationState {
        guard let fileTreeStore else { return self }

        let excludedNodes = fileTreeStore.preparedNodeSet(for: excludedNodeIDs)
        let currentFocusID = focusedNodeID
        var next = self
        next.focusBackStack = focusBackStack.filter { nodeID in
            nodeID != currentFocusID
                && !fileTreeStore.isNodeOrDescendant(nodeID, of: excludedNodes)
        }
        next.focusForwardStack = focusForwardStack.filter { nodeID in
            nodeID != currentFocusID
                && !fileTreeStore.isNodeOrDescendant(nodeID, of: excludedNodes)
        }
        return next
    }

    func navigatingToParent() -> WorkspaceNavigationState {
        guard let focusNode = resolvedFocusNode,
              let parent = fileTreeStore?.parent(of: focusNode.id) else {
            return self
        }

        return focusing(parent.id, recordHistory: true)
    }

    func resettingFocusToRoot() -> WorkspaceNavigationState {
        guard let rootID = fileTreeStore?.root.id else { return self }

        var next = focusing(rootID, recordHistory: true)
        next.selectedNodeID = nil
        next.selectedNodeIDs = []
        return next.refreshedSelectionState()
    }

    mutating func clearMissingNavigationReferences() {
        guard let fileTreeStore else { return }

        clearMissingSelectionReferences()

        if let focusedNodeID,
           fileTreeStore.node(id: focusedNodeID) == nil {
            self.focusedNodeID = nil
        }

        focusBackStack = focusBackStack.filter { fileTreeStore.node(id: $0) != nil }
        focusForwardStack = focusForwardStack.filter { fileTreeStore.node(id: $0) != nil }
    }

    mutating func clearMissingSelectionReferences() {
        guard let fileTreeStore else {
            selectedNodeID = nil
            selectedNodeIDs = []
            return
        }

        selectedNodeIDs = selectedNodeIDs.filter { fileTreeStore.node(id: $0) != nil }

        if let selectedNodeID,
           fileTreeStore.node(id: selectedNodeID) != nil {
            selectedNodeIDs.insert(selectedNodeID)
        } else {
            selectedNodeID = nil
        }

        if selectedNodeID == nil {
            selectedNodeID = firstSelectedID(in: selectedNodeIDs)
        }
    }

    mutating func clearSelectionIfNeeded(forFocus nodeID: FileNodeRecord.ID) {
        guard let selectedNodeID, let fileTreeStore else { return }
        guard fileTreeStore.isAncestor(nodeID, of: selectedNodeID) else {
            self.selectedNodeID = nil
            selectedNodeIDs = []
            return
        }

        if selectedNodeIDs.count > 1 {
            selectedNodeIDs = selectedNodeIDs.filter { fileTreeStore.isAncestor(nodeID, of: $0) }
        }
    }

    func refreshedDerivedState(loadTableNodesImmediately: Bool = true) -> WorkspaceNavigationState {
        refreshedSelectionState().refreshedTableState(loadNodes: loadTableNodesImmediately)
    }

    func refreshedSelectionState() -> WorkspaceNavigationState {
        var next = self

        guard let fileTreeStore else {
            next.selectedNodeID = nil
            next.selectedNodeIDs = []
            next.selectedAncestorIDs = []
            return next
        }

        guard let selectedNodeID = next.selectedNodeID else {
            next.selectedAncestorIDs = []
            return next
        }

        next.selectedAncestorIDs = Set(fileTreeStore.path(to: selectedNodeID).map(\.id))
        return next
    }

    func refreshedTableState(loadNodes: Bool = true) -> WorkspaceNavigationState {
        var next = self
        let focusNode = next.resolvedFocusNode
        next.tableContentID = [
            next.snapshotID?.uuidString ?? "no-snapshot",
            focusNode?.id ?? "no-focus"
        ].joined(separator: "|")

        guard loadNodes,
              let fileTreeStore,
              let focusNode,
              let directory = focusNode.isDirectory ? focusNode : fileTreeStore.parent(of: focusNode.id) else {
            next.tableMaterialization = .unrequested
            next.replaceTableNodes([])
            return next
        }

        let source = TableSource(treeContentID: fileTreeStore.contentID, directoryID: directory.id)
        guard tableMaterialization.source != source else { return next }

        if fileTreeStore.childCount(of: directory.id) > 512 {
            next.tableMaterialization = .loading(source)
            next.replaceTableNodes([])
        } else {
            next.tableMaterialization = .loaded(source)
            next.replaceTableNodes(fileTreeStore.children(of: directory.id))
        }
        return next
    }

    mutating func replaceTableNodes(_ nodes: [FileNodeRecord]) {
        guard tableNodes != nodes else { return }
        tableNodes = nodes
        tableContentRevision &+= 1
    }

    func firstSelectedID(in nodeIDs: Set<FileNodeRecord.ID>) -> FileNodeRecord.ID? {
        guard nodeIDs.count > 1 else { return nodeIDs.first }
        return tableNodes.first(where: { nodeIDs.contains($0.id) })?.id ?? nodeIDs.min()
    }
}

@MainActor
final class WorkspaceNavigationModel: ObservableObject {
    @Published private(set) var state = WorkspaceNavigationState.empty {
        didSet { derivedSelection = DerivedSelection() }
    }

    /// Answers about the selection that several views need. They take long for thousands of nodes.
    private struct DerivedSelection {
        var nodes: FileTreeNodeSelection?
        var summary: (treeContentID: UUID?, summary: InspectorSelectionSummary)?
        var supportsMoveToTrash: (target: ScanTarget?, policy: TrashSafetyPolicy, value: Bool)?
    }
    private var derivedSelection = DerivedSelection()

    typealias TableLoader = @Sendable (FileTreeStore, String) async throws -> [FileNodeRecord]
    private let tableLoader: TableLoader
    private let releases: BackgroundReleaseQueue
    private var tableLoadTask: Task<Void, Never>?
    private var tableLoadSource: WorkspaceNavigationState.TableSource?

    init(tableLoader: TableLoader? = nil, releases: BackgroundReleaseQueue = .shared) {
        self.releases = releases
        let service = FileBrowserDisplayService()
        self.tableLoader = tableLoader ?? { store, directoryID in
            try await service.children(in: store, directoryID: directoryID)
        }
    }

    deinit { tableLoadTask?.cancel() }

    var selectedNodeID: String? {
        state.selectedNodeID
    }

    var selectedNodeIDs: Set<String> {
        state.selectedNodeIDs
    }

    var focusedNodeID: String? {
        state.focusedNodeID
    }

    var onSelectionChanged: (() -> Void)?

    var selectedAncestorIDs: Set<String> {
        state.selectedAncestorIDs
    }

    var currentFocusNode: FileNodeRecord? {
        state.resolvedFocusNode
    }

    var currentFocusNodeParent: FileNodeRecord? {
        guard let focusNode = currentFocusNode else { return nil }
        return state.fileTreeStore?.parent(of: focusNode.id)
    }

    var selectedNode: FileNodeRecord? {
        state.fileTreeStore?.node(id: selectedNodeID)
    }

    var selectedNodes: [FileNodeRecord] { selection.nodes }

    private var selection: FileTreeNodeSelection {
        if let selection = derivedSelection.nodes { return selection }
        let selection = state.fileTreeStore?.selection(
            of: state.selectedNodeIDs,
            listing: state.tableNodes.isEmpty ? nil : state.tableMaterialization.source?.directoryID
        ) ?? FileTreeNodeSelection(nodes: [])
        derivedSelection.nodes = selection
        return selection
    }

    /// Totals and counts of the selected nodes that `fileTreeStore` still has.
    func selectionSummary(in fileTreeStore: FileTreeStore?) -> InspectorSelectionSummary {
        if let cached = derivedSelection.summary, cached.treeContentID == fileTreeStore?.contentID {
            return cached.summary
        }
        let summary = InspectorSelectionSummary(selection: selection, fileTreeStore: fileTreeStore)
        derivedSelection.summary = (fileTreeStore?.contentID, summary)
        return summary
    }

    /// The actions that apply to all selected nodes.
    func selectionAvailability(
        activeTarget: ScanTarget?,
        trashSafetyPolicy: TrashSafetyPolicy,
        snapshotSource: ScanSnapshotSource,
        isReadOnlyMode: Bool
    ) -> FileNodeActionAvailability {
        FileNodeActionAvailability(
            nodes: selectedNodes,
            snapshotSource: snapshotSource,
            supportsMoveToTrash: !isReadOnlyMode && selectionSupportsMoveToTrash(
                activeTarget: activeTarget, trashSafetyPolicy: trashSafetyPolicy
            )
        )
    }

    private func selectionSupportsMoveToTrash(
        activeTarget: ScanTarget?, trashSafetyPolicy: TrashSafetyPolicy
    ) -> Bool {
        if let cached = derivedSelection.supportsMoveToTrash,
           cached.target == activeTarget, cached.policy == trashSafetyPolicy {
            return cached.value
        }
        let value = selectedNodes.allSatisfy {
            $0.supportsMoveToTrash(activeTarget: activeTarget, trashSafetyPolicy: trashSafetyPolicy)
        }
        derivedSelection.supportsMoveToTrash = (activeTarget, trashSafetyPolicy, value)
        return value
    }

    var selectedNodeParent: FileNodeRecord? {
        state.fileTreeStore?.parent(of: selectedNode?.id)
    }

    var breadcrumbNodes: [FileNodeRecord] {
        guard let fileTreeStore = state.fileTreeStore else { return [] }
        return fileTreeStore.path(to: focusedNodeID)
    }

    var canZoomIntoSelection: Bool {
        guard let fileTreeStore = state.fileTreeStore, let selectedNode else { return false }
        return selectedNode.isDirectory && fileTreeStore.containsChildren(id: selectedNode.id)
    }

    var canNavigateBack: Bool {
        !state.focusBackStack.isEmpty
    }

    var canNavigateForward: Bool {
        !state.focusForwardStack.isEmpty
    }

    var canNavigateToParent: Bool {
        currentFocusNodeParent != nil
    }

    var isFocusedAtRoot: Bool {
        guard let rootID = state.fileTreeStore?.root.id else { return true }
        return (focusedNodeID ?? rootID) == rootID
    }

    func updateScanContext(snapshot: ScanSnapshot?, loadTableNodesImmediately: Bool = true) {
        publish(state.applyingScanContext(snapshot, loadTableNodesImmediately: loadTableNodesImmediately))
    }

    func browserContent(excluding hiddenNodeIDs: Set<FileNodeRecord.ID> = []) -> BrowserContent {
        BrowserContent(state: state, hiddenNodeIDs: hiddenNodeIDs)
    }

    func refreshTableNodesForCurrentContext() {
        publish(state.refreshedTableState())
    }

    func reset() {
        publish(.empty)
    }

    func restore(_ savedState: WorkspaceNavigationState) {
        publish(savedState.refreshedTableState())
    }

    func select(nodeID: String?) {
        publish(state.selecting(nodeID))
    }

    func select(nodeIDs: Set<String>, primaryNodeID: String?) {
        publish(state.selecting(nodeIDs, primaryNodeID: primaryNodeID))
    }

    func selectAndFocus(nodeID: String) {
        publish(state.selectingAndFocusing(nodeID))
    }

    func reveal(nodeID: String) {
        publish(state.revealing(nodeID))
    }

    func setFocusedNodeID(_ nodeID: String?) {
        publish(state.settingFocusedNodeID(nodeID))
    }

    func focus(nodeID: String?) {
        publish(state.focusing(nodeID, recordHistory: true))
    }

    func clearSelection() {
        publish(state.selecting(nil))
    }

    func navigateBack() {
        publish(state.navigatingBack())
    }

    func navigateForward() {
        publish(state.navigatingForward())
    }

    func reconcileFocusHistory(excluding excludedNodeIDs: Set<FileNodeRecord.ID>) {
        publish(state.reconcilingFocusHistory(excluding: excludedNodeIDs))
    }

    func navigateToParent() {
        publish(state.navigatingToParent())
    }

    func resetFocusToRoot() {
        publish(state.resettingFocusToRoot())
    }

    func reconcileAfterSnapshotApplied(_ snapshot: ScanSnapshot?) {
        publish(state.reconcilingAfterSnapshotApplied(snapshot))
    }

    private func publish(_ nextState: WorkspaceNavigationState) {
        guard nextState != state else { return }

        let oldSelectionID = state.selectedNodeID
        let oldSelectionIDs = state.selectedNodeIDs
        if state.tableContentRevision != nextState.tableContentRevision, state.tableNodes.count > 512 {
            releases.discard(state.tableNodes)
        }
        if state.fileTreeStore?.contentID != nextState.fileTreeStore?.contentID,
           let store = state.fileTreeStore, store.backingNodeCapacity > 512 {
            releases.discard(store)
        }
        state = nextState

        if oldSelectionID != nextState.selectedNodeID || oldSelectionIDs != nextState.selectedNodeIDs {
            onSelectionChanged?()
        }
        refreshPendingTableLoad()
    }

    private func refreshPendingTableLoad() {
        let source = state.tableMaterialization.pendingSource
        guard source != tableLoadSource else { return }
        tableLoadTask?.cancel()
        tableLoadTask = nil
        tableLoadSource = source
        guard let source, let store = state.fileTreeStore else { return }
        tableLoadTask = Task.detached(priority: .userInitiated) { [weak self, tableLoader, releases] in
            do {
                await releases.waitForPendingReleases()
                try Task.checkCancellation()
                let nodes = try await tableLoader(store, source.directoryID)
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    guard !Task.isCancelled, let self,
                          state.tableMaterialization == .loading(source) else { return }
                    var next = state
                    next.tableMaterialization = .loaded(source)
                    next.replaceTableNodes(nodes)
                    publish(next)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard !Task.isCancelled, let self, state.tableMaterialization == .loading(source) else { return }
                    var next = state
                    next.tableMaterialization = .unrequested
                    publish(next)
                }
            }
        }
    }
}
