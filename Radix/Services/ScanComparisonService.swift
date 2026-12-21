import Foundation

nonisolated struct ComparedSnapshotSummary: Equatable, Sendable {
    let id: UUID
    let displayName: String
    let rootPath: String
    let startedAt: Date
    let finishedAt: Date?
    let sourceURL: URL?

    init(snapshot: ScanSnapshot) {
        self.id = snapshot.id
        self.displayName = snapshot.target.displayName
        self.rootPath = snapshot.target.url.path
        self.startedAt = snapshot.startedAt
        self.finishedAt = snapshot.finishedAt
        if case .imported(let context) = snapshot.source {
            self.sourceURL = context.sourceURL
        } else {
            self.sourceURL = nil
        }
    }

    var comparisonDate: Date {
        finishedAt ?? startedAt
    }
}

nonisolated enum ScanComparisonChangeKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case added
    case removed
    case grew
    case shrank
    case moved

    var id: String { rawValue }

    var title: String {
        switch self {
        case .added:
            return String(localized: "Added", comment: "Comparison change type for an item present only in the later scan.")
        case .removed:
            return String(localized: "Removed", comment: "Comparison change type for an item present only in the earlier scan.")
        case .grew:
            return String(localized: "Grew", comment: "Comparison change type for an item whose size increased.")
        case .shrank:
            return String(localized: "Shrank", comment: "Comparison change type for an item whose size decreased.")
        case .moved:
            return String(localized: "Moved", comment: "Comparison change type for an item whose location changed.")
        }
    }

    var sortRank: Int {
        switch self {
        case .added:
            return 0
        case .removed:
            return 1
        case .grew:
            return 2
        case .shrank:
            return 3
        case .moved:
            return 4
        }
    }
}

nonisolated struct ScanComparisonSummary: Equatable, Sendable {
    let beforeAllocatedSize: Int64
    let afterAllocatedSize: Int64
    let beforeLogicalSize: Int64
    let afterLogicalSize: Int64
    let beforeFileCount: Int
    let afterFileCount: Int
    let beforeDirectoryCount: Int
    let afterDirectoryCount: Int
    let beforeWarningCount: Int
    let afterWarningCount: Int
    let addedCount: Int
    let removedCount: Int
    let grewCount: Int
    let shrankCount: Int
    let movedCount: Int
    /// Sum of positive allocated deltas represented by the final, non-overlapping rows.
    let grossIncreasedAllocatedSize: Int64
    /// Sum of reclaimed allocated bytes represented by the final, non-overlapping rows.
    let grossReclaimedAllocatedSize: Int64

    init(
        before: ScanSnapshot,
        after: ScanSnapshot,
        addedCount: Int,
        removedCount: Int,
        grewCount: Int,
        shrankCount: Int,
        movedCount: Int,
        grossIncreasedAllocatedSize: Int64,
        grossReclaimedAllocatedSize: Int64
    ) {
        self.beforeAllocatedSize = before.aggregateStats.totalAllocatedSize
        self.afterAllocatedSize = after.aggregateStats.totalAllocatedSize
        self.beforeLogicalSize = before.aggregateStats.totalLogicalSize
        self.afterLogicalSize = after.aggregateStats.totalLogicalSize
        self.beforeFileCount = before.aggregateStats.fileCount
        self.afterFileCount = after.aggregateStats.fileCount
        self.beforeDirectoryCount = before.aggregateStats.directoryCount
        self.afterDirectoryCount = after.aggregateStats.directoryCount
        self.beforeWarningCount = before.scanWarnings.count
        self.afterWarningCount = after.scanWarnings.count

        self.addedCount = addedCount
        self.removedCount = removedCount
        self.grewCount = grewCount
        self.shrankCount = shrankCount
        self.movedCount = movedCount
        self.grossIncreasedAllocatedSize = grossIncreasedAllocatedSize
        self.grossReclaimedAllocatedSize = grossReclaimedAllocatedSize
    }

    var allocatedDelta: Int64 {
        afterAllocatedSize - beforeAllocatedSize
    }

    var logicalDelta: Int64 {
        afterLogicalSize - beforeLogicalSize
    }

    var fileCountDelta: Int {
        afterFileCount - beforeFileCount
    }

    var directoryCountDelta: Int {
        afterDirectoryCount - beforeDirectoryCount
    }

    var warningCountDelta: Int {
        afterWarningCount - beforeWarningCount
    }

    /// Items at the same relative path in both scans whose tracked size changed.
    var changedCount: Int {
        grewCount + shrankCount
    }

}

nonisolated struct ScanComparisonRow: Identifiable, Equatable, Sendable {
    let id: String
    let relativePath: String
    let name: String
    let kind: ScanComparisonChangeKind
    let beforeNode: FileNodeRecord?
    let afterNode: FileNodeRecord?
    let beforeAllocatedSize: Int64?
    let afterAllocatedSize: Int64?
    let beforeLogicalSize: Int64?
    let afterLogicalSize: Int64?
    let isDirectory: Bool
    let itemKind: String
    let beforeDescendantFileCount: Int?
    let afterDescendantFileCount: Int?
    let lastModified: Date?
    /// The former relative path for an unambiguous file move or rename.
    ///
    /// A non-`nil` value is only produced when the same `FileIdentity` appears exactly once
    /// among the visible removed paths and exactly once among the visible added paths.
    let movedFromRelativePath: String?

    init(
        relativePath: String,
        kind: ScanComparisonChangeKind,
        beforeNode: FileNodeRecord?,
        afterNode: FileNodeRecord?,
        beforeAllocatedSize: Int64? = nil,
        afterAllocatedSize: Int64? = nil,
        movedFromRelativePath: String? = nil
    ) {
        let displayNode = afterNode ?? beforeNode
        self.id = "\(kind.rawValue):\(relativePath)"
        self.relativePath = relativePath
        self.name = displayNode?.name ?? URL(filePath: relativePath).lastPathComponent
        self.kind = kind
        self.beforeNode = beforeNode
        self.afterNode = afterNode
        self.beforeAllocatedSize = beforeNode.map { beforeAllocatedSize ?? $0.allocatedSize }
        self.afterAllocatedSize = afterNode.map { afterAllocatedSize ?? $0.allocatedSize }
        self.beforeLogicalSize = beforeNode?.logicalSize
        self.afterLogicalSize = afterNode?.logicalSize
        self.isDirectory = displayNode?.isDirectory ?? false
        self.itemKind = displayNode?.itemKind ?? String(localized: "Item")
        self.beforeDescendantFileCount = beforeNode?.descendantFileCount
        self.afterDescendantFileCount = afterNode?.descendantFileCount
        self.lastModified = afterNode?.lastModified ?? beforeNode?.lastModified
        self.movedFromRelativePath = movedFromRelativePath
    }

    var allocatedDelta: Int64 {
        (afterAllocatedSize ?? 0) - (beforeAllocatedSize ?? 0)
    }

    var logicalDelta: Int64 {
        (afterLogicalSize ?? 0) - (beforeLogicalSize ?? 0)
    }

    var absoluteAllocatedDelta: Int64 {
        abs(allocatedDelta)
    }

    /// The filesystem location this row points at — the after node when present (added, grew,
    /// shrank), otherwise the before node (removed). Used for Finder reveal and path copy.
    var fileURL: URL? {
        (afterNode ?? beforeNode)?.url
    }
}

/// Inclusive change totals for one path in the comparison hierarchy.
///
/// Every final, non-overlapping evidence row contributes to each of its path ancestors. Growth
/// and reclamation remain separate so a high-churn, zero-net folder cannot disappear.
nonisolated struct ScanComparisonAggregateChange: Identifiable, Equatable, Sendable {
    let id: String
    let relativePath: String
    let name: String
    let parentPath: String?
    let childPaths: [String]
    let directChangeKind: ScanComparisonChangeKind?
    let beforeNode: FileNodeRecord?
    let afterNode: FileNodeRecord?
    let increasedAllocatedSize: Int64
    let reclaimedAllocatedSize: Int64
    let addedCount: Int
    let removedCount: Int
    let grewCount: Int
    let shrankCount: Int
    let movedCount: Int
    let increasedAllocatedSizeByKind: [ScanComparisonChangeKind: Int64]
    let reclaimedAllocatedSizeByKind: [ScanComparisonChangeKind: Int64]

    var allocatedDelta: Int64 {
        increasedAllocatedSize - reclaimedAllocatedSize
    }

    var grossChangedAllocatedSize: Int64 {
        ScanIntegerMath.saturatingAdd(increasedAllocatedSize, reclaimedAllocatedSize)
    }

    var affectedCount: Int {
        addedCount + removedCount + grewCount + shrankCount + movedCount
    }

    var isDirectory: Bool {
        (afterNode ?? beforeNode)?.isDirectory ?? !childPaths.isEmpty
    }

    var fileURL: URL? {
        (afterNode ?? beforeNode)?.url
    }

    func changeCount(for kind: ScanComparisonChangeKind) -> Int {
        switch kind {
        case .added: addedCount
        case .removed: removedCount
        case .grew: grewCount
        case .shrank: shrankCount
        case .moved: movedCount
        }
    }

    func includes(any changeKinds: Set<ScanComparisonChangeKind>) -> Bool {
        changeKinds.contains { changeCount(for: $0) > 0 }
    }

    func increasedAllocatedSize(for changeKinds: Set<ScanComparisonChangeKind>) -> Int64 {
        changeKinds.reduce(0) {
            ScanIntegerMath.saturatingAdd(
                $0,
                increasedAllocatedSizeByKind[$1, default: 0]
            )
        }
    }

    func reclaimedAllocatedSize(for changeKinds: Set<ScanComparisonChangeKind>) -> Int64 {
        changeKinds.reduce(0) {
            ScanIntegerMath.saturatingAdd(
                $0,
                reclaimedAllocatedSizeByKind[$1, default: 0]
            )
        }
    }

    func impact(for kind: ScanComparisonChangeKind) -> Int64 {
        if kind == .moved {
            return Int64(movedCount)
        }
        return ScanIntegerMath.saturatingAdd(
            increasedAllocatedSizeByKind[kind, default: 0],
            reclaimedAllocatedSizeByKind[kind, default: 0]
        )
    }

    func impact(for changeKinds: Set<ScanComparisonChangeKind>) -> Int64 {
        var storageImpact: Int64 = 0
        var hasStorageKind = false
        for kind in changeKinds where kind != .moved {
            hasStorageKind = true
            storageImpact = ScanIntegerMath.saturatingAdd(storageImpact, impact(for: kind))
        }
        if hasStorageKind { return storageImpact }
        return changeKinds.contains(.moved) ? Int64(movedCount) : 0
    }
}


nonisolated enum ScanComparisonConfidence: String, Equatable, Sendable {
    /// Both scans are complete, target the same root, use matching known options, and report
    /// no scan warnings.
    case high
    /// The comparison is usable, but warning coverage or unknown scan options limit certainty.
    case limited
    /// A fundamental mismatch means the result should be treated as forensic, not a baseline.
    case low
}

nonisolated enum ScanComparisonCoverageIssue: Hashable, Sendable {
    case differentTargets
    case differentScanOptions
    case unknownScanOptions
    case beforeIncomplete
    case afterIncomplete
    case beforeWarnings(Int)
    case afterWarnings(Int)
}

/// Facts about whether two snapshots cover comparable filesystem state.
///
/// This is deliberately descriptive rather than blocking: callers can reserve low-confidence
/// comparisons for an advanced workflow while still explaining why the result is uncertain.
nonisolated struct ScanComparisonCoverage: Equatable, Sendable {
    let confidence: ScanComparisonConfidence
    let issues: [ScanComparisonCoverageIssue]
    let beforeWarningCount: Int
    let afterWarningCount: Int
    let targetsMatch: Bool
    let scanOptionsMatch: Bool?
    let beforeIsComplete: Bool
    let afterIsComplete: Bool

    init(before: ScanSnapshot, after: ScanSnapshot) {
        self.beforeWarningCount = before.scanWarnings.count
        self.afterWarningCount = after.scanWarnings.count
        self.targetsMatch = before.target.id == after.target.id
        self.beforeIsComplete = before.isComplete
        self.afterIsComplete = after.isComplete

        switch (before.scanOptions, after.scanOptions) {
        case let (beforeOptions?, afterOptions?):
            self.scanOptionsMatch = beforeOptions == afterOptions
        default:
            self.scanOptionsMatch = nil
        }

        var issues: [ScanComparisonCoverageIssue] = []
        if !targetsMatch {
            issues.append(.differentTargets)
        }
        if scanOptionsMatch == false {
            issues.append(.differentScanOptions)
        } else if scanOptionsMatch == nil {
            issues.append(.unknownScanOptions)
        }
        if !beforeIsComplete {
            issues.append(.beforeIncomplete)
        }
        if !afterIsComplete {
            issues.append(.afterIncomplete)
        }
        if beforeWarningCount > 0 {
            issues.append(.beforeWarnings(beforeWarningCount))
        }
        if afterWarningCount > 0 {
            issues.append(.afterWarnings(afterWarningCount))
        }
        self.issues = issues

        if !targetsMatch || scanOptionsMatch == false || !beforeIsComplete || !afterIsComplete {
            self.confidence = .low
        } else if !issues.isEmpty {
            self.confidence = .limited
        } else {
            self.confidence = .high
        }
    }
}

nonisolated struct ScanComparison: Identifiable, Equatable, Sendable {
    let id: UUID
    let before: ComparedSnapshotSummary
    let after: ComparedSnapshotSummary
    let summary: ScanComparisonSummary
    let coverage: ScanComparisonCoverage
    let rows: [ScanComparisonRow]
    /// Inclusive path rollups built from the final, non-overlapping evidence rows.
    let changeTree: ScanComparisonChangeTree

    init(
        beforeSnapshot: ScanSnapshot,
        afterSnapshot: ScanSnapshot,
        rows: [ScanComparisonRow],
        summary: ScanComparisonSummary,
        changeTree: ScanComparisonChangeTree
    ) {
        self.id = UUID()
        self.before = ComparedSnapshotSummary(snapshot: beforeSnapshot)
        self.after = ComparedSnapshotSummary(snapshot: afterSnapshot)
        self.rows = rows
        self.summary = summary
        self.coverage = ScanComparisonCoverage(before: beforeSnapshot, after: afterSnapshot)
        self.changeTree = changeTree
    }
}

nonisolated enum ScanComparisonProfilePhase: String, CaseIterable, Sendable {
    case prepareInputs = "prepare_inputs"
    case inspectSharedNodes = "inspect_shared_nodes"
    case hydrateAncestors = "hydrate_ancestors"
    case classifyPaths = "classify_paths"
    case buildRows = "build_rows"
    case sortRows = "sort_rows"
    case buildChangeTree = "build_change_tree"
    case finalize
}

nonisolated struct ScanComparisonService: Sendable {
    private let profileReporter: (@Sendable (ScanComparisonProfilePhase, Duration) -> Void)?

    init(
        profileReporter: (@Sendable (ScanComparisonProfilePhase, Duration) -> Void)? = nil
    ) {
        self.profileReporter = profileReporter
    }

    private func profileStart() -> ContinuousClock.Instant? {
        profileReporter == nil ? nil : ContinuousClock.now
    }

    private func finishProfile(
        _ phase: ScanComparisonProfilePhase,
        startedAt: ContinuousClock.Instant?
    ) {
        guard let profileReporter, let startedAt else { return }
        profileReporter(phase, startedAt.duration(to: .now))
    }

    func compare(before: ScanSnapshot, after: ScanSnapshot) async throws -> ScanComparison {
        try Task.checkCancellation()
        let matchingStartedAt = profileStart()
        let match = try await ScanComparisonMatch(before: before.treeStore, after: after.treeStore)
        finishProfile(.prepareInputs, startedAt: matchingStartedAt)

        let sharedInspectionStartedAt = profileStart()
        var beforeNodes: [String: FileNodeRecord] = [:]
        var afterNodes: [String: FileNodeRecord] = [:]
        var allocatedSizes: (before: [String: Int64], after: [String: Int64]) = ([:], [:])
        var paths = PathPartition(added: [], removed: [], shared: [])
        let (beforeStore, afterStore) = (before.treeStore, after.treeStore)

        for index in match.removed {
            try Task.checkCancellation()
            guard let node = beforeStore.node(at: index),
                  let path = Self.relativePath(for: node.id, rootID: beforeStore.rootID) else { continue }
            paths.removed.insert(path)
            beforeNodes[path] = node
            allocatedSizes.before[path] = match.beforeAllocatedSize(at: index)
        }
        for index in match.added {
            try Task.checkCancellation()
            guard let node = afterStore.node(at: index),
                  let path = Self.relativePath(for: node.id, rootID: afterStore.rootID) else { continue }
            paths.added.insert(path)
            afterNodes[path] = node
            allocatedSizes.after[path] = match.afterAllocatedSize(at: index)
        }
        for pair in match.resized {
            try Task.checkCancellation()
            guard let beforeNode = beforeStore.node(at: pair.before), let afterNode = afterStore.node(at: pair.after),
                  let path = Self.relativePath(for: beforeNode.id, rootID: beforeStore.rootID) else { continue }
            paths.shared.append(path)
            beforeNodes[path] = beforeNode
            afterNodes[path] = afterNode
            allocatedSizes.before[path] = match.beforeAllocatedSize(at: pair.before)
            allocatedSizes.after[path] = match.afterAllocatedSize(at: pair.after)
        }
        finishProfile(.inspectSharedNodes, startedAt: sharedInspectionStartedAt)

        let ancestorHydrationStartedAt = profileStart()
        let ancestorPaths = Self.changedPathAncestors(
            addedPaths: paths.added,
            removedPaths: paths.removed,
            sharedPaths: paths.shared
        )
        Self.addNodes(at: ancestorPaths, from: beforeStore, to: &beforeNodes)
        Self.addNodes(at: ancestorPaths, from: afterStore, to: &afterNodes)
        finishProfile(.hydrateAncestors, startedAt: ancestorHydrationStartedAt)

        return try makeComparison(
            before: before,
            after: after,
            beforeNodes: beforeNodes,
            afterNodes: afterNodes,
            pathPartition: paths,
            allocatedSizes: allocatedSizes
        )
    }

    private func makeComparison(
        before: ScanSnapshot,
        after: ScanSnapshot,
        beforeNodes: [String: FileNodeRecord],
        afterNodes: [String: FileNodeRecord],
        pathPartition: PathPartition,
        allocatedSizes: (before: [String: Int64], after: [String: Int64])
    ) throws -> ScanComparison {
        let pathClassificationStartedAt = profileStart()
        let addedPaths = pathPartition.added
        let removedPaths = pathPartition.removed
        let sharedPaths = pathPartition.shared
        let materializationBoundaryPaths = Self.materializationBoundaryPaths(
            addedPaths: addedPaths,
            removedPaths: removedPaths,
            beforeNodes: beforeNodes,
            afterNodes: afterNodes,
            beforeStore: before.treeStore,
            afterStore: after.treeStore
        )
        let visibleAddedPaths = Self.visibleTopLevelPaths(
            in: addedPaths,
            excludingDescendantsOf: materializationBoundaryPaths,
            nodes: afterNodes,
            treeStore: after.treeStore
        )
        let visibleRemovedPaths = Self.visibleTopLevelPaths(
            in: removedPaths,
            excludingDescendantsOf: materializationBoundaryPaths,
            nodes: beforeNodes,
            treeStore: before.treeStore
        )
        let warningBoundaries = Self.warningBoundaryPaths(in: before)
            .union(Self.warningBoundaryPaths(in: after))
        let warningBoundaryIndex = RelativePathPrefixTree(paths: warningBoundaries)
        // A warning represents unknown coverage, never proof that a path was created or
        // deleted. Suppress a collapsed ancestor row too when it contains a warning boundary.
        let coveredAddedPaths = visibleAddedPaths.filter { !warningBoundaryIndex.overlaps($0) }
        let coveredRemovedPaths = visibleRemovedPaths.filter { !warningBoundaryIndex.overlaps($0) }
        let movedPathPairs = try Self.movedPathPairs(
            beforeNodes: beforeNodes,
            afterNodes: afterNodes,
            removedPaths: coveredRemovedPaths,
            addedPaths: coveredAddedPaths,
            beforeRootIdentity: before.root.fileIdentity,
            afterRootIdentity: after.root.fileIdentity
        )
        let movedRemovedPaths = Set(movedPathPairs.map(\.beforeRelativePath))
        let movedAddedPaths = Set(movedPathPairs.map(\.afterRelativePath))
        finishProfile(.classifyPaths, startedAt: pathClassificationStartedAt)

        let rowBuildingStartedAt = profileStart()
        var rows: [ScanComparisonRow] = []
        rows.reserveCapacity(coveredAddedPaths.count + coveredRemovedPaths.count)

        for movedPathPair in movedPathPairs {
            try Task.checkCancellation()
            rows.append(ScanComparisonRow(
                relativePath: movedPathPair.afterRelativePath,
                kind: .moved,
                beforeNode: beforeNodes[movedPathPair.beforeRelativePath],
                afterNode: afterNodes[movedPathPair.afterRelativePath],
                beforeAllocatedSize: allocatedSizes.before[movedPathPair.beforeRelativePath],
                afterAllocatedSize: allocatedSizes.after[movedPathPair.afterRelativePath],
                movedFromRelativePath: movedPathPair.beforeRelativePath
            ))
        }

        for relativePath in coveredAddedPaths.subtracting(movedAddedPaths) {
            try Task.checkCancellation()
            rows.append(ScanComparisonRow(
                relativePath: relativePath,
                kind: .added,
                beforeNode: nil,
                afterNode: afterNodes[relativePath],
                afterAllocatedSize: allocatedSizes.after[relativePath]
            ))
        }

        for relativePath in coveredRemovedPaths.subtracting(movedRemovedPaths) {
            try Task.checkCancellation()
            rows.append(ScanComparisonRow(
                relativePath: relativePath,
                kind: .removed,
                beforeNode: beforeNodes[relativePath],
                afterNode: nil,
                beforeAllocatedSize: allocatedSizes.before[relativePath]
            ))
        }

        for relativePath in sharedPaths {
            try Task.checkCancellation()
            guard let beforeNode = beforeNodes[relativePath],
                  let afterNode = afterNodes[relativePath] else {
                continue
            }
            let beforeAllocatedSize = allocatedSizes.before[relativePath] ?? beforeNode.allocatedSize
            let afterAllocatedSize = allocatedSizes.after[relativePath] ?? afterNode.allocatedSize
            let delta = afterAllocatedSize - beforeAllocatedSize
            guard delta != 0, !warningBoundaryIndex.overlaps(relativePath) else { continue }
            // A normal materialized directory's aggregate is already represented by descendant
            // additions, removals, and size changes. This includes a directory that was empty
            // in one snapshot and gained or lost indexed children in the other; emitting its
            // aggregate too would double-count those child rows. Opaque leaf directories remain
            // direct evidence because their descendants were not indexed.
            let beforeHasIndexedChildren = before.treeStore.containsChildren(id: beforeNode.id)
            let afterHasIndexedChildren = after.treeStore.containsChildren(id: afterNode.id)
            let beforeIsOpaque = Self.isOpaqueDirectory(
                beforeNode,
                hasIndexedChildren: beforeHasIndexedChildren
            )
            let afterIsOpaque = Self.isOpaqueDirectory(
                afterNode,
                hasIndexedChildren: afterHasIndexedChildren
            )
            let isRedundantDirectory = beforeNode.isDirectory && afterNode.isDirectory
                && !beforeIsOpaque
                && !afterIsOpaque
                && (beforeHasIndexedChildren || afterHasIndexedChildren)
            guard !isRedundantDirectory else { continue }
            rows.append(ScanComparisonRow(
                relativePath: relativePath,
                kind: delta > 0 ? .grew : .shrank,
                beforeNode: beforeNode,
                afterNode: afterNode,
                beforeAllocatedSize: beforeAllocatedSize,
                afterAllocatedSize: afterAllocatedSize
            ))
        }
        finishProfile(.buildRows, startedAt: rowBuildingStartedAt)

        try Task.checkCancellation()
        let rowSortingStartedAt = profileStart()
        let sortedRows = try ScanComparisonRowComparator.sorted(
            rows, using: ScanComparisonRowComparator.defaultSortOrder,
            cancellationCheck: { try Task.checkCancellation() }
        )
        finishProfile(.sortRows, startedAt: rowSortingStartedAt)

        let changeTreeStartedAt = profileStart()
        let changeTreeBuild = try Self.changeTree(
            from: sortedRows,
            beforeNodes: beforeNodes,
            afterNodes: afterNodes
        )
        finishProfile(.buildChangeTree, startedAt: changeTreeStartedAt)

        let finalizationStartedAt = profileStart()
        let rowAggregate = changeTreeBuild.rowAggregate
        let summary = ScanComparisonSummary(
            before: before,
            after: after,
            addedCount: rowAggregate.addedCount,
            removedCount: rowAggregate.removedCount,
            grewCount: rowAggregate.grewCount,
            shrankCount: rowAggregate.shrankCount,
            movedCount: rowAggregate.movedCount,
            grossIncreasedAllocatedSize: rowAggregate.increasedAllocatedSize,
            grossReclaimedAllocatedSize: rowAggregate.reclaimedAllocatedSize
        )
        let comparison = ScanComparison(
            beforeSnapshot: before,
            afterSnapshot: after,
            rows: sortedRows,
            summary: summary,
            changeTree: changeTreeBuild.tree
        )
        finishProfile(.finalize, startedAt: finalizationStartedAt)
        return comparison
    }

    private struct PathPartition {
        var added: Set<String>
        var removed: Set<String>
        var shared: [String]
    }

    private static func addNodes(
        at relativePaths: Set<String>,
        from treeStore: FileTreeStore,
        to nodes: inout [String: FileNodeRecord]
    ) {
        for relativePath in relativePaths where nodes[relativePath] == nil {
            let id = nodeID(for: relativePath, rootID: treeStore.rootID)
            nodes[relativePath] = fileNode(id: id, in: treeStore)
        }
    }

    private static func fileNode(id: String, in treeStore: FileTreeStore) -> FileNodeRecord? {
        guard let node = treeStore.node(id: id), !node.isSynthetic else { return nil }
        return node
    }

    static func nodeID(for relativePath: String, rootID: String) -> String {
        if rootID == "/" {
            return "/" + relativePath
        }
        return rootID + (rootID.hasSuffix("/") ? "" : "/") + relativePath
    }

    static func relativePath(for nodeID: String, rootID: String) -> String? {
        if let prefixLength = rootPrefixLength(of: nodeID, rootID: rootID) {
            let path = nodeID.utf8.dropFirst(prefixLength)
            return path.isEmpty ? nil : String(Substring(path))
        }
        guard nodeID != rootID else { return nil }

        if rootID == "/" {
            let relativePath = nodeID.trimmingPrefix("/")
            return relativePath.isEmpty ? nil : relativePath
        }

        let rootPrefix = rootID.hasSuffix("/") ? rootID : rootID + "/"
        guard nodeID.hasPrefix(rootPrefix) else { return nil }
        let relativePath = String(nodeID.dropFirst(rootPrefix.count))
        return relativePath.isEmpty ? nil : relativePath
    }

    /// Whether `relativePath(for:rootID:)` has a value, without building it.
    static func isBelowRoot(_ nodeID: some StringProtocol, rootID: String) -> Bool {
        if let prefixLength = rootPrefixLength(of: nodeID, rootID: rootID) {
            return nodeID.utf8.count > prefixLength
        }
        return relativePath(for: String(nodeID), rootID: rootID) != nil
    }

    /// The length of the root and its separator when `nodeID` starts with those
    /// exact bytes. IDs may still match by canonical equivalence when it doesn't.
    private static func rootPrefixLength(of nodeID: some StringProtocol, rootID: String) -> Int? {
        let slash = UInt8(ascii: "/")
        return nodeID.utf8.withContiguousStorageIfAvailable { path in
            rootID.utf8.withContiguousStorageIfAvailable { root -> Int? in
                guard let rootBytes = root.baseAddress, path.count >= root.count,
                      memcmp(path.baseAddress!, rootBytes, root.count) == 0 else { return nil }
                if root.last == slash { return root.count }
                return path.count > root.count && path[root.count] == slash ? root.count + 1 : nil
            } ?? nil
        } ?? nil
    }

    private static func visibleTopLevelPaths(
        in paths: Set<String>,
        excludingDescendantsOf boundaryPaths: Set<String>,
        nodes: [String: FileNodeRecord],
        treeStore: FileTreeStore
    ) -> Set<String> {
        var ancestorIndices = Set<FileTreeNodeIndex>()
        ancestorIndices.reserveCapacity(paths.count + boundaryPaths.count)
        for relativePath in paths {
            if let node = nodes[relativePath],
               let nodeIndex = treeStore.nodeIndex(id: node.id) {
                ancestorIndices.insert(nodeIndex)
            }
        }
        for relativePath in boundaryPaths {
            if let node = nodes[relativePath],
               let nodeIndex = treeStore.nodeIndex(id: node.id) {
                ancestorIndices.insert(nodeIndex)
            }
        }

        return Set(paths.filter { relativePath in
            guard let node = nodes[relativePath],
                  let nodeIndex = treeStore.nodeIndex(id: node.id) else {
                return false
            }
            return !treeStore.hasAncestor(in: ancestorIndices, of: nodeIndex)
        })
    }

    private struct MovedPathPair: Sendable {
        let beforeRelativePath: String
        let afterRelativePath: String
    }

    private enum ComparableMoveIdentity: Hashable {
        case exact(FileIdentity)
        case darwin(FileIdentity.DarwinIdentity)
    }

    private struct MoveCandidateOccurrence {
        let firstRelativePath: String
        var count: Int
    }

    private struct MoveIdentityContext {
        var volumeTokens: [UInt64: UInt64] = [:]
        var ambiguousDevices = Set<UInt64>()
        var nativeIdentities = Set<FileIdentity>()

        mutating func includeVolumeIdentity(_ identity: FileIdentity?) {
            guard let device = identity?.fileSystemDeviceID,
                  let token = identity?.darwinIdentity?.volumeToken,
                  !ambiguousDevices.contains(device) else { return }
            if let previous = volumeTokens[device], previous != token {
                volumeTokens.removeValue(forKey: device)
                ambiguousDevices.insert(device)
            } else {
                volumeTokens[device] = token
            }
        }
    }

    /// Matches only a one-to-one regular-file identity that is visible as both a removal and an
    /// addition. Hard links, directories, aliases, and synthetic nodes are intentionally
    /// excluded because a path-level move inference would be ambiguous for them.
    private static func movedPathPairs(
        beforeNodes: [String: FileNodeRecord],
        afterNodes: [String: FileNodeRecord],
        removedPaths: Set<String>,
        addedPaths: Set<String>,
        beforeRootIdentity: FileIdentity?,
        afterRootIdentity: FileIdentity?
    ) throws -> [MovedPathPair] {
        guard !removedPaths.isEmpty, !addedPaths.isEmpty else { return [] }
        // Device numbers are local to a scan. Inspect the same candidate paths and
        // ancestors in both comparison strategies, without traversing unrelated nodes.
        let identityPaths = removedPaths.union(addedPaths).union(changedPathAncestors(
            addedPaths: addedPaths, removedPaths: removedPaths, sharedPaths: []
        ))
        let beforeContext = try moveIdentityContext(
            in: beforeNodes, paths: identityPaths, candidatePaths: removedPaths,
            rootIdentity: beforeRootIdentity
        )
        let afterContext = try moveIdentityContext(
            in: afterNodes, paths: identityPaths, candidatePaths: addedPaths,
            rootIdentity: afterRootIdentity
        )
        let removedCandidates = try moveCandidateOccurrences(
            in: beforeNodes,
            paths: removedPaths,
            context: beforeContext,
            otherContext: afterContext
        )
        let addedCandidates = try moveCandidateOccurrences(
            in: afterNodes,
            paths: addedPaths,
            context: afterContext,
            otherContext: beforeContext
        )

        return try removedCandidates.compactMap { identity, removedOccurrence -> MovedPathPair? in
            try Task.checkCancellation()
            guard removedOccurrence.count == 1,
                  let addedOccurrence = addedCandidates[identity],
                  addedOccurrence.count == 1 else {
                return nil
            }
            return MovedPathPair(
                beforeRelativePath: removedOccurrence.firstRelativePath,
                afterRelativePath: addedOccurrence.firstRelativePath
            )
        }
    }

    private static func moveIdentityContext(
        in nodes: [String: FileNodeRecord],
        paths: Set<String>,
        candidatePaths: Set<String>,
        rootIdentity: FileIdentity?
    ) throws -> MoveIdentityContext {
        var context = MoveIdentityContext()
        context.includeVolumeIdentity(rootIdentity)
        for path in paths {
            try Task.checkCancellation()
            guard let node = nodes[path], let identity = node.fileIdentity else { continue }
            context.includeVolumeIdentity(identity)
            if candidatePaths.contains(path), identity.isFileSystemIdentity,
               movableFileIdentity(for: node) != nil {
                context.nativeIdentities.insert(identity)
            }
        }
        return context
    }

    private static func moveCandidateOccurrences(
        in nodes: [String: FileNodeRecord],
        paths: Set<String>,
        context: MoveIdentityContext,
        otherContext: MoveIdentityContext
    ) throws -> [ComparableMoveIdentity: MoveCandidateOccurrence] {
        var occurrences: [ComparableMoveIdentity: MoveCandidateOccurrence] = [:]
        occurrences.reserveCapacity(paths.count)
        for relativePath in paths {
            try Task.checkCancellation()
            guard let node = nodes[relativePath],
                  let identity = moveIdentity(
                    for: node, context: context, otherContext: otherContext
                  ) else {
                continue
            }
            if var occurrence = occurrences[identity] {
                occurrence.count += 1
                occurrences[identity] = occurrence
            } else {
                occurrences[identity] = MoveCandidateOccurrence(
                    firstRelativePath: relativePath,
                    count: 1
                )
            }
        }
        return occurrences
    }

    private static func moveIdentity(
        for node: FileNodeRecord,
        context: MoveIdentityContext,
        otherContext: MoveIdentityContext
    ) -> ComparableMoveIdentity? {
        guard let identity = movableFileIdentity(for: node) else { return nil }

        if let darwinIdentity = identity.darwinIdentity {
            return .darwin(darwinIdentity)
        }
        // Bulk records borrow a preserved token only for their own device;
        // an APFS startup scan may span multiple volumes.
        if case .fileSystem(let device, let inode, _, _) = identity {
            guard !context.ambiguousDevices.contains(device) else { return nil }
            if let volumeToken = context.volumeTokens[device] {
                return .darwin(FileIdentity.DarwinIdentity(fileID: inode, volumeToken: volumeToken))
            }
            // Older native archives have no volume token. Preserve their existing
            // device/inode match only when the other scan has that native identity;
            // a device number alone cannot bridge them to a legacy resource ID.
            if otherContext.nativeIdentities.contains(identity),
               !otherContext.ambiguousDevices.contains(device),
               let volumeToken = otherContext.volumeTokens[device] {
                return .darwin(FileIdentity.DarwinIdentity(fileID: inode, volumeToken: volumeToken))
            }
        }
        return .exact(identity)
    }

    private static func movableFileIdentity(for node: FileNodeRecord) -> FileIdentity? {
        guard node.isRealFile, node.linkCount == 1 else {
            return nil
        }
        return node.fileIdentity
    }

    private struct AggregateAccumulator {
        let parentPath: String?
        var directChangeKind: ScanComparisonChangeKind?
        var increasedAllocatedSize: Int64 = 0
        var reclaimedAllocatedSize: Int64 = 0
        var addedCount = 0
        var removedCount = 0
        var grewCount = 0
        var shrankCount = 0
        var movedCount = 0
        var increasedAllocatedSizeByKind: [ScanComparisonChangeKind: Int64] = [:]
        var reclaimedAllocatedSizeByKind: [ScanComparisonChangeKind: Int64] = [:]

        mutating func include(_ row: ScanComparisonRow, isDirect: Bool) {
            if isDirect {
                directChangeKind = row.kind
            }
            if row.allocatedDelta > 0 {
                increasedAllocatedSize = ScanIntegerMath.saturatingAdd(
                    increasedAllocatedSize,
                    row.allocatedDelta
                )
                increasedAllocatedSizeByKind[row.kind, default: 0] =
                    ScanIntegerMath.saturatingAdd(
                        increasedAllocatedSizeByKind[row.kind, default: 0],
                        row.allocatedDelta
                    )
            } else if row.allocatedDelta < 0 {
                reclaimedAllocatedSize = ScanIntegerMath.saturatingAdd(
                    reclaimedAllocatedSize,
                    -row.allocatedDelta
                )
                reclaimedAllocatedSizeByKind[row.kind, default: 0] =
                    ScanIntegerMath.saturatingAdd(
                        reclaimedAllocatedSizeByKind[row.kind, default: 0],
                        -row.allocatedDelta
                    )
            }
            switch row.kind {
            case .added:
                addedCount += 1
            case .removed:
                removedCount += 1
            case .grew:
                grewCount += 1
            case .shrank:
                shrankCount += 1
            case .moved:
                movedCount += 1
            }
        }
    }

    private struct ChangeTreeBuildOutput {
        let tree: ScanComparisonChangeTree
        let rowAggregate: AggregateAccumulator
    }

    private struct RelativePathInterner {
        private struct Node {
            let path: String
            var children: [Substring: Int] = [:]
        }

        private var nodes = [Node(path: "")]

        var rootChildIndices: Dictionary<Substring, Int>.Values {
            nodes[0].children.values
        }

        var nodeIndices: Range<Int> {
            1..<nodes.count
        }

        func path(at index: Int) -> String {
            nodes[index].path
        }

        func childIndices(of index: Int) -> Dictionary<Substring, Int>.Values {
            nodes[index].children.values
        }

        mutating func intern(_ component: Substring, under parentIndex: Int) -> Int {
            if let index = nodes[parentIndex].children[component] {
                return index
            }

            let parentPath = nodes[parentIndex].path
            let path = parentPath.isEmpty
                ? String(component)
                : parentPath + "/" + component
            let index = nodes.count
            nodes.append(Node(path: path))
            nodes[parentIndex].children[component] = index
            return index
        }
    }

    /// Builds inclusive path rollups from the final evidence partition. Using the finalized rows
    /// is essential: raw directory sizes would double-count materialized descendants and bypass
    /// warning-boundary and hard-link normalization.
    private static func changeTree(
        from rows: [ScanComparisonRow],
        beforeNodes: [String: FileNodeRecord],
        afterNodes: [String: FileNodeRecord]
    ) throws -> ChangeTreeBuildOutput {
        guard !rows.isEmpty else {
            return ChangeTreeBuildOutput(
                tree: .empty,
                rowAggregate: AggregateAccumulator(parentPath: nil)
            )
        }
        var pathInterner = RelativePathInterner()
        var accumulators = [AggregateAccumulator(parentPath: nil)]
        accumulators.reserveCapacity(rows.count + 1)

        for row in rows {
            try Task.checkCancellation()
            accumulators[0].include(row, isDirect: false)
            let components = row.relativePath.pathComponents
            var parentIndex = 0
            var parentPath: String?
            for (index, component) in components.enumerated() {
                let pathIndex = pathInterner.intern(component, under: parentIndex)
                let path = pathInterner.path(at: pathIndex)
                if pathIndex == accumulators.count {
                    accumulators.append(AggregateAccumulator(parentPath: parentPath))
                }
                accumulators[pathIndex].include(row, isDirect: index == components.count - 1)

                parentPath = path
                parentIndex = pathIndex
            }
        }

        func nodeSort(_ lhsIndex: Int, _ rhsIndex: Int) -> Bool {
            let lhs = accumulators[lhsIndex]
            let rhs = accumulators[rhsIndex]
            let lhsGross = ScanIntegerMath.saturatingAdd(
                lhs.increasedAllocatedSize,
                lhs.reclaimedAllocatedSize
            )
            let rhsGross = ScanIntegerMath.saturatingAdd(
                rhs.increasedAllocatedSize,
                rhs.reclaimedAllocatedSize
            )
            if lhsGross != rhsGross { return lhsGross > rhsGross }
            return pathInterner.path(at: lhsIndex)
                .localizedStandardCompare(pathInterner.path(at: rhsIndex)) == .orderedAscending
        }

        var nodesByPath: [String: ScanComparisonAggregateChange] = [:]
        nodesByPath.reserveCapacity(accumulators.count - 1)
        for nodeIndex in pathInterner.nodeIndices {
            try Task.checkCancellation()
            let path = pathInterner.path(at: nodeIndex)
            let accumulator = accumulators[nodeIndex]
            let displayNode = afterNodes[path] ?? beforeNodes[path]
            var childIndices = Array(pathInterner.childIndices(of: nodeIndex))
            let sortedChildren = try CancellableSort.sorted(
                &childIndices, cancellationCheck: { try Task.checkCancellation() }, by: nodeSort
            )
            let childPaths = try sortedChildren.map { index in
                try Task.checkCancellation()
                return pathInterner.path(at: index)
            }
            nodesByPath[path] = ScanComparisonAggregateChange(
                id: path,
                relativePath: path,
                name: displayNode?.name ?? URL(filePath: path).lastPathComponent,
                parentPath: accumulator.parentPath,
                childPaths: childPaths,
                directChangeKind: accumulator.directChangeKind,
                beforeNode: beforeNodes[path],
                afterNode: afterNodes[path],
                increasedAllocatedSize: accumulator.increasedAllocatedSize,
                reclaimedAllocatedSize: accumulator.reclaimedAllocatedSize,
                addedCount: accumulator.addedCount,
                removedCount: accumulator.removedCount,
                grewCount: accumulator.grewCount,
                shrankCount: accumulator.shrankCount,
                movedCount: accumulator.movedCount,
                increasedAllocatedSizeByKind: accumulator.increasedAllocatedSizeByKind,
                reclaimedAllocatedSizeByKind: accumulator.reclaimedAllocatedSizeByKind
            )
        }

        var unsortedRoots = Array(pathInterner.rootChildIndices)
        let rootIndices = try CancellableSort.sorted(
            &unsortedRoots, cancellationCheck: { try Task.checkCancellation() }, by: nodeSort
        )
        let rootPaths = try rootIndices.map { index in
            try Task.checkCancellation()
            return pathInterner.path(at: index)
        }
        return ChangeTreeBuildOutput(
            tree: ScanComparisonChangeTree(rootPaths: rootPaths, nodesByPath: nodesByPath),
            rowAggregate: accumulators[0]
        )
    }

    private static func warningBoundaryPaths(in snapshot: ScanSnapshot) -> Set<String> {
        Set(snapshot.scanWarnings.compactMap { warning in
            guard warning.affectsCoverage else { return nil }
            return relativeWarningPath(warning.path, rootID: snapshot.treeStore.rootID)
        })
    }

    private static func relativeWarningPath(_ warningPath: String, rootID: String) -> String? {
        guard warningPath == rootID else {
            return relativePath(for: warningPath, rootID: rootID)
        }
        // An empty relative path represents a warning at the scan root and therefore affects
        // every addition/removal in the snapshot.
        return ""
    }

    private struct RelativePathPrefixTree {
        private struct Node {
            var isTerminal = false
            var children: [Substring: Int] = [:]
        }

        private var nodes = [Node()]

        init(paths: Set<String>) {
            for path in paths {
                insert(path)
            }
        }

        func overlaps(_ path: String) -> Bool {
            if nodes[0].isTerminal { return true }
            if nodes.count == 1 { return false }

            var nodeIndex = 0
            for component in path.pathComponents {
                guard let childIndex = nodes[nodeIndex].children[component] else {
                    return false
                }
                nodeIndex = childIndex
                if nodes[nodeIndex].isTerminal {
                    return true
                }
            }

            // A child means `path` is a collapsed ancestor of at least one
            // warning boundary, which is equally uncertain.
            return !nodes[nodeIndex].children.isEmpty
        }

        private mutating func insert(_ path: String) {
            let components = path.pathComponents
            guard !components.isEmpty else {
                nodes[0].isTerminal = true
                return
            }

            var nodeIndex = 0
            for component in components {
                if let childIndex = nodes[nodeIndex].children[component] {
                    nodeIndex = childIndex
                    continue
                }

                let childIndex = nodes.count
                nodes.append(Node())
                nodes[nodeIndex].children[component] = childIndex
                nodeIndex = childIndex
            }
            nodes[nodeIndex].isTerminal = true
        }
    }

    private static func materializationBoundaryPaths(
        addedPaths: Set<String>,
        removedPaths: Set<String>,
        beforeNodes: [String: FileNodeRecord],
        afterNodes: [String: FileNodeRecord],
        beforeStore: FileTreeStore,
        afterStore: FileTreeStore
    ) -> Set<String> {
        let candidatePaths = changedPathAncestors(
            addedPaths: addedPaths,
            removedPaths: removedPaths,
            sharedPaths: []
        )

        return Set(candidatePaths.filter { relativePath in
            guard let beforeNode = beforeNodes[relativePath],
                  let afterNode = afterNodes[relativePath] else {
                return false
            }
            // A file/directory replacement is represented by the shared path's delta.
            // Its indexed descendants must not also contribute additions or removals.
            if beforeNode.isDirectory != afterNode.isDirectory {
                return true
            }
            guard beforeNode.isDirectory else { return false }

            let beforeHasChildren = beforeStore.containsChildren(id: beforeNode.id)
            let afterHasChildren = afterStore.containsChildren(id: afterNode.id)
            guard beforeHasChildren != afterHasChildren else { return false }

            return Self.isOpaqueDirectory(beforeNode, hasIndexedChildren: beforeHasChildren)
                || Self.isOpaqueDirectory(afterNode, hasIndexedChildren: afterHasChildren)
        })
    }

    private static func changedPathAncestors(
        addedPaths: Set<String>,
        removedPaths: Set<String>,
        sharedPaths: [String]
    ) -> Set<String> {
        var candidatePaths = Set<String>()

        func includeAncestors(of relativePath: String) {
            var searchStart = relativePath.startIndex
            while let slashIndex = relativePath.utf8[searchStart...].firstIndex(of: UInt8(ascii: "/")) {
                let ancestorPath = String(relativePath[..<slashIndex])
                if !ancestorPath.isEmpty {
                    candidatePaths.insert(ancestorPath)
                }
                searchStart = relativePath.utf8.index(after: slashIndex)
            }
        }

        for relativePath in addedPaths {
            includeAncestors(of: relativePath)
        }
        for relativePath in removedPaths {
            includeAncestors(of: relativePath)
        }
        for relativePath in sharedPaths {
            includeAncestors(of: relativePath)
        }
        return candidatePaths
    }

    private static func isOpaqueDirectory(
        _ node: FileNodeRecord,
        hasIndexedChildren: Bool
    ) -> Bool {
        guard node.isDirectory, !hasIndexedChildren else { return false }
        return node.isAutoSummarized || node.isPackage || !node.isAccessible
    }
}

nonisolated extension String {
    /// The parts between slashes. A slash followed by a combining mark forms one
    /// `Character`, so splitting by character would join such a name to its parent.
    var pathComponents: [Substring] {
        utf8.split(separator: UInt8(ascii: "/")).map { Substring($0) }
    }
}

private nonisolated extension String {
    func trimmingPrefix(_ prefix: String) -> String {
        guard hasPrefix(prefix) else { return self }
        return String(dropFirst(prefix.count))
    }
}

private nonisolated extension FileNodeRecord {
    var isRealFile: Bool {
        !isDirectory && !isSymbolicLink && !isSynthetic
    }
}
