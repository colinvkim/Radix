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
        itemKind: String? = nil,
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
        self.itemKind = itemKind ?? displayNode?.itemKind ?? String(localized: "Item")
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
        let (beforeStore, afterStore) = (before.treeStore, after.treeStore)
        let boundaries = match.parentsOfAddedAndRemoved().filter { pair in
            Self.isMaterializationBoundary(pair, before: beforeStore, after: afterStore)
        }
        let warningBoundaries = Self.warningBoundaryPaths(in: before)
            .union(Self.warningBoundaryPaths(in: after))
        let warningBoundaryIndex = RelativePathPrefixTree(paths: warningBoundaries)

        var beforeNodes: [String: FileNodeRecord] = [:]
        var afterNodes: [String: FileNodeRecord] = [:]
        // A warning represents unknown coverage, never proof that a path was created or
        // deleted. Suppress a collapsed ancestor row too when it contains a warning boundary.
        var removed: [ComparedNode] = []
        for index in Self.topLevelNodes(match.removed, excludingDescendantsOf: boundaries.map(\.before), in: beforeStore) {
            try Task.checkCancellation()
            guard let node = beforeStore.node(at: index),
                  let path = Self.relativePath(for: node.id, rootID: beforeStore.rootID),
                  !warningBoundaryIndex.overlaps(path) else { continue }
            beforeNodes[path] = node
            removed.append(ComparedNode(path: path, node: node, allocatedSize: match.beforeAllocatedSize(at: index)))
        }
        var added: [ComparedNode] = []
        for index in Self.topLevelNodes(match.added, excludingDescendantsOf: boundaries.map(\.after), in: afterStore) {
            try Task.checkCancellation()
            guard let node = afterStore.node(at: index),
                  let path = Self.relativePath(for: node.id, rootID: afterStore.rootID),
                  !warningBoundaryIndex.overlaps(path) else { continue }
            afterNodes[path] = node
            added.append(ComparedNode(path: path, node: node, allocatedSize: match.afterAllocatedSize(at: index)))
        }

        var resized: [(before: ComparedNode, after: ComparedNode)] = []
        for pair in match.resized where !Self.isRedundantDirectory(pair, before: beforeStore, after: afterStore) {
            try Task.checkCancellation()
            guard let beforeNode = beforeStore.node(at: pair.before), let afterNode = afterStore.node(at: pair.after),
                  let path = Self.relativePath(for: beforeNode.id, rootID: beforeStore.rootID),
                  !warningBoundaryIndex.overlaps(path) else { continue }
            beforeNodes[path] = beforeNode
            afterNodes[path] = afterNode
            resized.append((
                ComparedNode(path: path, node: beforeNode, allocatedSize: match.beforeAllocatedSize(at: pair.before)),
                ComparedNode(path: path, node: afterNode, allocatedSize: match.afterAllocatedSize(at: pair.after))
            ))
        }
        finishProfile(.inspectSharedNodes, startedAt: sharedInspectionStartedAt)

        let ancestorHydrationStartedAt = profileStart()
        let evidenceAncestorPaths = Self.ancestorPaths(of: [removed, added].joined().map(\.path))
        let ancestorPaths = Self.ancestorPaths(of: resized.map(\.before.path), addingTo: evidenceAncestorPaths)
        Self.addNodes(at: ancestorPaths, from: beforeStore, to: &beforeNodes)
        Self.addNodes(at: ancestorPaths, from: afterStore, to: &afterNodes)
        finishProfile(.hydrateAncestors, startedAt: ancestorHydrationStartedAt)

        let pathClassificationStartedAt = profileStart()
        let movedPathPairs = try Self.movedPathPairs(
            beforeNodes: beforeNodes,
            afterNodes: afterNodes,
            removedPaths: removed.map(\.path),
            addedPaths: added.map(\.path),
            ancestorPaths: evidenceAncestorPaths,
            beforeRootIdentity: before.root.fileIdentity,
            afterRootIdentity: after.root.fileIdentity
        )
        let movedRemovedPaths = Set(movedPathPairs.map(\.beforeRelativePath))
        let movedAddedPaths = Set(movedPathPairs.map(\.afterRelativePath))
        finishProfile(.classifyPaths, startedAt: pathClassificationStartedAt)

        let rowBuildingStartedAt = profileStart()
        // Localizing the kind of every row takes longer than all else about it.
        let kindTitles = FileNodeKindLabel.allCases.map(\.title)
        var rows: [ScanComparisonRow] = []
        rows.reserveCapacity(added.count + removed.count + resized.count)
        func appendRow(
            _ kind: ScanComparisonChangeKind,
            before: ComparedNode? = nil,
            after: ComparedNode? = nil
        ) throws {
            try Task.checkCancellation()
            guard let displayed = after ?? before else { return }
            rows.append(ScanComparisonRow(
                relativePath: displayed.path,
                kind: kind,
                beforeNode: before?.node,
                afterNode: after?.node,
                beforeAllocatedSize: before?.allocatedSize,
                afterAllocatedSize: after?.allocatedSize,
                itemKind: kindTitles[displayed.node.kindLabel.rawValue],
                movedFromRelativePath: kind == .moved ? before?.path : nil
            ))
        }

        var movedFrom: [String: ComparedNode] = [:]
        for node in removed {
            if movedRemovedPaths.contains(node.path) {
                movedFrom[node.path] = node
            } else {
                try appendRow(.removed, before: node)
            }
        }
        var movedTo: [String: ComparedNode] = [:]
        for node in added {
            if movedAddedPaths.contains(node.path) {
                movedTo[node.path] = node
            } else {
                try appendRow(.added, after: node)
            }
        }
        for pair in movedPathPairs {
            try appendRow(.moved, before: movedFrom[pair.beforeRelativePath], after: movedTo[pair.afterRelativePath])
        }
        for pair in resized {
            let kind: ScanComparisonChangeKind = pair.after.allocatedSize > pair.before.allocatedSize ? .grew : .shrank
            try appendRow(kind, before: pair.before, after: pair.after)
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

    private struct ComparedNode {
        let path: String
        let node: FileNodeRecord
        let allocatedSize: Int64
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
        guard let path = FilePathContainment.remainder(of: nodeID, below: rootID), !path.isEmpty else { return nil }
        return String(path)
    }

    /// Whether `relativePath(for:rootID:)` has a value, without building it.
    static func isBelowRoot(_ nodeID: some StringProtocol, rootID: String) -> Bool {
        if let prefixLength = FilePathContainment.exactPrefixLength(of: nodeID, below: rootID) {
            return nodeID.utf8.count > prefixLength
        }
        return relativePath(for: String(nodeID), rootID: rootID) != nil
    }

    /// The nodes that no other of them and none of the boundaries contain.
    private static func topLevelNodes(
        _ nodes: [FileTreeNodeIndex],
        excludingDescendantsOf boundaries: [FileTreeNodeIndex],
        in treeStore: FileTreeStore
    ) -> [FileTreeNodeIndex] {
        guard !nodes.isEmpty else { return [] }
        var hidesDescendants = Array(repeating: false, count: treeStore.nodeIndexUpperBound)
        for index in nodes { hidesDescendants[Int(index.rawValue)] = true }
        for index in boundaries { hidesDescendants[Int(index.rawValue)] = true }
        return nodes.filter { index in
            var cursor = treeStore.parentIndex(of: index)
            while let ancestor = cursor {
                if hidesDescendants[Int(ancestor.rawValue)] { return false }
                cursor = treeStore.parentIndex(of: ancestor)
            }
            return true
        }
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
        removedPaths: [String],
        addedPaths: [String],
        ancestorPaths: Set<String>,
        beforeRootIdentity: FileIdentity?,
        afterRootIdentity: FileIdentity?
    ) throws -> [MovedPathPair] {
        guard !removedPaths.isEmpty, !addedPaths.isEmpty else { return [] }
        // Device numbers are local to a scan. Inspect the same candidate paths and
        // ancestors in both comparison strategies, without traversing unrelated nodes.
        let beforeContext = try moveIdentityContext(
            in: beforeNodes, candidatePaths: removedPaths, otherPaths: [ancestorPaths, Set(addedPaths)].joined(),
            rootIdentity: beforeRootIdentity
        )
        let afterContext = try moveIdentityContext(
            in: afterNodes, candidatePaths: addedPaths, otherPaths: [ancestorPaths, Set(removedPaths)].joined(),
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
        candidatePaths: [String],
        otherPaths: some Sequence<String>,
        rootIdentity: FileIdentity?
    ) throws -> MoveIdentityContext {
        var context = MoveIdentityContext()
        context.includeVolumeIdentity(rootIdentity)
        for path in otherPaths {
            try Task.checkCancellation()
            context.includeVolumeIdentity(nodes[path]?.fileIdentity)
        }
        for path in candidatePaths {
            try Task.checkCancellation()
            guard let node = nodes[path], let identity = node.fileIdentity else { continue }
            context.includeVolumeIdentity(identity)
            if identity.isFileSystemIdentity,
               movableFileIdentity(for: node) != nil {
                context.nativeIdentities.insert(identity)
            }
        }
        return context
    }

    private static func moveCandidateOccurrences(
        in nodes: [String: FileNodeRecord],
        paths: [String],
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

        var grossAllocatedSize: Int64 {
            ScanIntegerMath.saturatingAdd(increasedAllocatedSize, reclaimedAllocatedSize)
        }

        /// Adds the totals of a path inside this one.
        mutating func include(_ child: Self) {
            increasedAllocatedSize = ScanIntegerMath.saturatingAdd(increasedAllocatedSize, child.increasedAllocatedSize)
            reclaimedAllocatedSize = ScanIntegerMath.saturatingAdd(reclaimedAllocatedSize, child.reclaimedAllocatedSize)
            increasedAllocatedSizeByKind.merge(child.increasedAllocatedSizeByKind, uniquingKeysWith: ScanIntegerMath.saturatingAdd)
            reclaimedAllocatedSizeByKind.merge(child.reclaimedAllocatedSizeByKind, uniquingKeysWith: ScanIntegerMath.saturatingAdd)
            addedCount += child.addedCount
            removedCount += child.removedCount
            grewCount += child.grewCount
            shrankCount += child.shrankCount
            movedCount += child.movedCount
        }

        mutating func include(_ row: ScanComparisonRow) {
            directChangeKind = row.kind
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

    /// Numbers paths and all paths that contain them, parents first.
    private struct RelativePathTree {
        private(set) var paths = [""]
        private(set) var parents = [0]
        private(set) var children: [[Int]] = [[]]
        private var indices: [String: Int] = [:]

        mutating func reserveCapacity(_ count: Int) {
            paths.reserveCapacity(count)
            parents.reserveCapacity(count)
            children.reserveCapacity(count)
            indices.reserveCapacity(count)
        }

        /// The path must have neither empty components nor a "/" at an end.
        mutating func index(of path: String) -> Int {
            // A loop, because a deep folder would need too much of a worker thread's stack.
            var missing: [String] = []
            var parent = 0
            var next = path
            while true {
                if let index = indices[next] {
                    parent = index
                    break
                }
                missing.append(next)
                guard let slash = next.utf8.lastIndex(of: UInt8(ascii: "/")) else { break }
                next = String(next[..<slash])
            }
            for path in missing.reversed() {
                let index = paths.count
                // Spelled like its parent, which can use another Unicode form of the same name.
                let slash = path.utf8.lastIndex(of: UInt8(ascii: "/"))
                let path = if let slash { paths[parent] + path[slash...] } else { path }
                paths.append(path)
                parents.append(parent)
                children.append([])
                children[parent].append(index)
                indices[path] = index
                parent = index
            }
            return parent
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
                rowAggregate: AggregateAccumulator()
            )
        }
        var tree = RelativePathTree()
        tree.reserveCapacity(rows.count * 2)
        var accumulators: [AggregateAccumulator] = [AggregateAccumulator()]
        accumulators.reserveCapacity(rows.count * 2)

        for row in rows {
            try Task.checkCancellation()
            let index = tree.index(of: row.relativePath.withoutEmptyPathComponents)
            while accumulators.count < tree.paths.count { accumulators.append(AggregateAccumulator()) }
            accumulators[index].include(row)
        }
        // Each parent comes before its children, so all of them are complete when added to it.
        for index in accumulators.indices.dropFirst().reversed() {
            accumulators[tree.parents[index]].include(accumulators[index])
        }
        let textOrder = ApproximateTextOrder.current(forComparing: tree.paths.count)

        func nodeSort(_ lhsIndex: Int, _ rhsIndex: Int) -> Bool {
            let lhsGross = accumulators[lhsIndex].grossAllocatedSize
            let rhsGross = accumulators[rhsIndex].grossAllocatedSize
            if lhsGross != rhsGross { return lhsGross > rhsGross }
            return textOrder.localizedStandardCompare(tree.paths[lhsIndex], tree.paths[rhsIndex]) == .orderedAscending
        }
        func sortedChildPaths(of index: Int) throws -> [String] {
            var children = tree.children[index]
            return try CancellableSort.sorted(
                &children, cancellationCheck: { try Task.checkCancellation() }, by: nodeSort
            ).map { tree.paths[$0] }
        }

        var nodesByPath: [String: ScanComparisonAggregateChange] = [:]
        nodesByPath.reserveCapacity(accumulators.count - 1)
        for index in accumulators.indices.dropFirst() {
            try Task.checkCancellation()
            let path = tree.paths[index]
            let accumulator = accumulators[index]
            let (beforeNode, afterNode) = (beforeNodes[path], afterNodes[path])
            nodesByPath[path] = ScanComparisonAggregateChange(
                id: path,
                relativePath: path,
                name: (afterNode ?? beforeNode)?.name ?? URL(filePath: path).lastPathComponent,
                parentPath: tree.parents[index] == 0 ? nil : tree.paths[tree.parents[index]],
                childPaths: try sortedChildPaths(of: index),
                directChangeKind: accumulator.directChangeKind,
                beforeNode: beforeNode,
                afterNode: afterNode,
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

        return ChangeTreeBuildOutput(
            tree: ScanComparisonChangeTree(rootPaths: try sortedChildPaths(of: 0), nodesByPath: nodesByPath),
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

    /// Whether only one snapshot can list what the node contains.
    private static func isMaterializationBoundary(
        _ pair: (before: FileTreeNodeIndex, after: FileTreeNodeIndex),
        before: FileTreeStore,
        after: FileTreeStore
    ) -> Bool {
        guard let beforeNode = before.node(at: pair.before), let afterNode = after.node(at: pair.after) else { return false }
        // A file/directory replacement is represented by the shared path's delta.
        // Its indexed descendants must not also contribute additions or removals.
        if beforeNode.isDirectory != afterNode.isDirectory { return true }
        guard beforeNode.isDirectory else { return false }

        let beforeHasChildren = !before.childIndices(of: pair.before).isEmpty
        let afterHasChildren = !after.childIndices(of: pair.after).isEmpty
        guard beforeHasChildren != afterHasChildren else { return false }
        return isOpaqueDirectory(beforeNode, hasIndexedChildren: beforeHasChildren)
            || isOpaqueDirectory(afterNode, hasIndexedChildren: afterHasChildren)
    }

    /// A normal materialized directory's aggregate is already represented by descendant
    /// additions, removals, and size changes. This includes a directory that was empty
    /// in one snapshot and gained or lost indexed children in the other; emitting its
    /// aggregate too would double-count those child rows. Opaque leaf directories remain
    /// direct evidence because their descendants were not indexed.
    private static func isRedundantDirectory(
        _ pair: (before: FileTreeNodeIndex, after: FileTreeNodeIndex),
        before: FileTreeStore,
        after: FileTreeStore
    ) -> Bool {
        let beforeHasChildren = !before.childIndices(of: pair.before).isEmpty
        let afterHasChildren = !after.childIndices(of: pair.after).isEmpty
        guard beforeHasChildren || afterHasChildren,
              let beforeNode = before.node(at: pair.before), let afterNode = after.node(at: pair.after) else { return false }
        return beforeNode.isDirectory && afterNode.isDirectory
            && !isOpaqueDirectory(beforeNode, hasIndexedChildren: beforeHasChildren)
            && !isOpaqueDirectory(afterNode, hasIndexedChildren: afterHasChildren)
    }

    private static func ancestorPaths(
        of relativePaths: some Sequence<String>,
        addingTo knownAncestors: Set<String> = []
    ) -> Set<String> {
        var ancestors = knownAncestors
        for relativePath in relativePaths {
            var path = relativePath[...]
            while let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")), slash > path.startIndex {
                path = path[..<slash]
                // The ancestors of a known one are known too.
                guard ancestors.insert(String(path)).inserted else { break }
            }
        }
        return ancestors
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
    var withoutEmptyPathComponents: String {
        var path = self
        let hasEmptyComponent = path.withUTF8 { path in
            path.first == 0x2F || path.last == 0x2F
                || zip(path, path.dropFirst()).contains { $0 == 0x2F && $1 == 0x2F }
        }
        return hasEmptyComponent ? pathComponents.joined(separator: "/") : self
    }

    var pathComponents: [Substring] {
        utf8.split(separator: UInt8(ascii: "/")).map { Substring($0) }
    }
}

private nonisolated extension FileNodeRecord {
    var isRealFile: Bool {
        !isDirectory && !isSymbolicLink && !isSynthetic
    }
}
