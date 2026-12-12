import Foundation

nonisolated struct ScanCacheKey: Hashable, Sendable {
    let targetID: String
    let options: ScanOptions

    init(target: ScanTarget, options: ScanOptions) {
        targetID = target.id
        self.options = options
    }
}

private nonisolated struct ScanCacheSnapshotVersion: Equatable {
    let id: UUID
    let contentID: UUID
    let checkpoint: ScanIncrementalCheckpoint?

    init(_ snapshot: ScanSnapshot) {
        id = snapshot.id
        contentID = snapshot.treeStore.contentID
        checkpoint = snapshot.incrementalCheckpoint
    }
}

nonisolated struct FileTransferReconciliationRequest: Sendable {
    let snapshot: ScanSnapshot
    let options: ScanOptions
    let forcedDirectoryPaths: [String]
    let generation: UInt64
    fileprivate let cacheKey: ScanCacheKey
    fileprivate let wasCached: Bool
    fileprivate let isFollowUp: Bool
}

// The cache remains synchronous on the main actor; only discarded ownership
// crosses to the release queue. Admission pauses until that queue drains.
@MainActor
final class CompletedScanCache {
    private let maxTotalNodeCount: Int
    private let releases: BackgroundReleaseQueue
    private var snapshotsByKey: [ScanCacheKey: ScanSnapshot] = [:]
    private var keysByRecency: [ScanCacheKey] = []
    private var totalNodeCount = 0

    init(
        maxTotalNodeCount: Int,
        releaseQueue: DispatchQueue = DispatchQueue(label: "com.colinkim.Radix.snapshot-release", qos: .utility)
    ) {
        self.maxTotalNodeCount = max(maxTotalNodeCount, 1)
        self.releases = BackgroundReleaseQueue(queue: releaseQueue)
    }

    var retainedEntries: [(key: ScanCacheKey, snapshot: ScanSnapshot)] {
        keysByRecency.reversed().compactMap { key in
            snapshotsByKey[key].map { (key, $0) }
        }
    }

    func snapshot(for key: ScanCacheKey) -> ScanSnapshot? {
        guard let snapshot = snapshotsByKey[key] else { return nil }
        markRecentlyUsed(key)
        return snapshot
    }

    func mostRecentSnapshot(
        matchingOrContaining target: ScanTarget,
        options: ScanOptions
    ) -> ScanSnapshot? {
        for key in keysByRecency.reversed() where key.options == options {
            guard let snapshot = snapshotsByKey[key],
                  key.targetID == target.id || snapshot.treeStore.node(id: target.id) != nil else {
                continue
            }

            markRecentlyUsed(key)
            return snapshot
        }

        return nil
    }

    func store(_ snapshot: ScanSnapshot, for key: ScanCacheKey, replacing keys: Set<ScanCacheKey> = []) {
        guard snapshot.isComplete else { return }
        let backingID = snapshot.treeStore.backingStorageID
        // Keep one entry per backing tree. A cached parent can produce every
        // contained scope without accumulating additional scope bitsets.
        if keys.isEmpty, let containingKey = keysByRecency.last(where: { candidate in
            guard candidate.options == key.options, let cached = snapshotsByKey[candidate] else { return false }
            return cached.treeStore.backingStorageID == backingID
                && cached.treeStore.node(id: snapshot.target.id) != nil
                && (candidate != key || cached.id == snapshot.id)
        }) {
            if containingKey != key { removeSnapshot(for: key) }
            markRecentlyUsed(containingKey)
            return
        }

        // No new ownership while cleanup is pending: even repeated clear/store
        // calls can enqueue only the cache contents present at the first eviction.
        // Invalidate stale entries when an incoming scan cannot be cached.
        guard !releases.isReleasing else {
            removeAll()
            return
        }

        let supersededKeys = keysByRecency.filter { candidate in
            candidate == key || keys.contains(candidate)
                || snapshotsByKey[candidate]?.treeStore.backingStorageID == backingID
        }
        for candidate in supersededKeys { removeSnapshot(for: candidate) }
        snapshotsByKey[key] = snapshot
        totalNodeCount += snapshot.treeStore.backingNodeCapacity
        markRecentlyUsed(key)
        // One oversized backing tree remains available for folder navigation.
        // The budget takes precedence over retaining older independent scans.
        while totalNodeCount > maxTotalNodeCount, snapshotsByKey.count > 1,
              let oldestKey = keysByRecency.first {
            removeSnapshot(for: oldestKey)
        }
    }

    func removeAll() {
        for snapshot in snapshotsByKey.values { releases.discard(snapshot) }
        snapshotsByKey.removeAll()
        keysByRecency.removeAll()
        totalNodeCount = 0
    }

    func waitForPendingReleases() async {
        await releases.waitForPendingReleases()
    }

    private func markRecentlyUsed(_ key: ScanCacheKey) {
        keysByRecency.removeAll { $0 == key }
        keysByRecency.append(key)
    }

    private func removeSnapshot(for key: ScanCacheKey) {
        guard let nodeCount = snapshotsByKey[key]?.treeStore.backingNodeCapacity else { return }
        totalNodeCount -= nodeCount
        releases.discard(snapshotsByKey.removeValue(forKey: key)!)
        keysByRecency.removeAll { $0 == key }
    }
}

private struct FileTransferValidation {
    enum Phase {
        case initialPending(generation: UInt64)
        case awaitingLateValidation
        case followUpPending(generation: UInt64)
    }

    var sourcePaths: Set<String>
    var phase: Phase

    var generation: UInt64? {
        switch phase {
        case .initialPending(let generation), .followUpPending(let generation): generation
        case .awaitingLateValidation: nil
        }
    }

    var isFollowUp: Bool {
        if case .followUpPending = phase { return true }
        return false
    }
}

@MainActor
final class SidebarScanCacheController {
    typealias TargetActivityCheck = @MainActor @Sendable (ScanTarget) -> Bool
    typealias SnapshotRestoration = @MainActor @Sendable (ScanSnapshot, ScanTarget) -> Void
    typealias ScanStart = @MainActor @Sendable (ScanTarget) -> Void

    private let snapshotTransformService: any ScanSnapshotTransforming
    private let completedScanCache: CompletedScanCache
    private var activeScanCacheKey: ScanCacheKey?
    private var displayedScanCacheKey: ScanCacheKey?
    private var movedDisplayedNodes: (snapshotID: UUID, nodes: [FileNodeRecord])?
    private var sidebarScopeTask: Task<Void, Never>?
    private var sidebarScopeID: UUID?
    private var cacheGeneration: UInt64 = 0
    private var transferGeneration: UInt64 = 0
    private var transferValidationByKey: [ScanCacheKey: FileTransferValidation] = [:]
    // Expansion can replace a scoped child's backing. Its original parent
    // remains the canonical baseline until a new scan starts for that child.
    private var containingKeyByScope: [ScanCacheKey: ScanCacheKey] = [:]

    init(
        maxTotalNodeCount: Int,
        snapshotTransformService: any ScanSnapshotTransforming = ScanSnapshotTransformService(),
        releaseQueue: DispatchQueue = DispatchQueue(label: "com.colinkim.Radix.snapshot-release", qos: .utility)
    ) {
        self.snapshotTransformService = snapshotTransformService
        self.completedScanCache = CompletedScanCache(
            maxTotalNodeCount: maxTotalNodeCount,
            releaseQueue: releaseQueue
        )
    }

    func resetTransientState() {
        cancelPendingSidebarTargetRestore()
        activeScanCacheKey = nil
        clearDisplayedSnapshot()
    }

    func cancelPendingSidebarTargetRestore() {
        sidebarScopeID = nil
        sidebarScopeTask?.cancel()
        sidebarScopeTask = nil
    }

    func clearActiveScanTracking() {
        activeScanCacheKey = nil
    }

    func clearDisplayedSnapshot() {
        displayedScanCacheKey = nil
        movedDisplayedNodes = nil
    }

    func invalidateDisplayedNodes(_ nodes: [FileNodeRecord], in snapshot: ScanSnapshot) {
        let previous = movedDisplayedNodes?.snapshotID == snapshot.id
            ? movedDisplayedNodes?.nodes.filter { Self.mayContain($0, in: snapshot) } ?? []
            : []
        movedDisplayedNodes = (snapshot.id, previous + nodes)
    }

    private func isReusable(_ snapshot: ScanSnapshot) -> Bool {
        guard let moved = movedDisplayedNodes else { return true }
        if moved.snapshotID == snapshot.id && moved.nodes.contains(where: { Self.mayContain($0, in: snapshot) }) {
            return false
        }
        movedDisplayedNodes = nil
        return true
    }

    private static func mayContain(_ node: FileNodeRecord, in snapshot: ScanSnapshot) -> Bool {
        guard let current = snapshot.treeStore.node(id: node.id) else { return false }
        return DiscardPileState.Mark.compareIdentity(of: node, with: current) != .different
    }

    func clearCache() {
        cacheGeneration &+= 1
        completedScanCache.removeAll()
        transferValidationByKey.removeAll()
        containingKeyByScope.removeAll()
    }

    func markExternalFileTransfer(sourceDirectoryPaths: [String], currentSnapshot: ScanSnapshot?) {
        let paths = Set(sourceDirectoryPaths.map { URL(filePath: $0).standardizedFileURL.path })
        var keys = Set(completedScanCache.retainedEntries.compactMap { entry in
            entry.snapshot.source.allowsFileMutation ? entry.key : nil
        })
        if let currentSnapshot, currentSnapshot.source.allowsFileMutation,
           let key = cacheKey(for: currentSnapshot) {
            keys.insert(key)
        }
        retainTransferTracking(for: keys)
        transferGeneration += 1
        for key in keys {
            transferValidationByKey[key] = FileTransferValidation(
                sourcePaths: (transferValidationByKey[key]?.sourcePaths ?? []).union(paths),
                phase: .initialPending(generation: transferGeneration)
            )
        }
    }

    /// A receiver may finish writing after the drag session ends. Revalidate
    /// retained transfer-related scans once on activation or cached navigation.
    @discardableResult
    func markForValidationOnActivation(currentSnapshot: ScanSnapshot?) -> Bool {
        guard !transferValidationByKey.isEmpty else { return false }
        var keys = Set(completedScanCache.retainedEntries.map(\.key))
        if let currentSnapshot, currentSnapshot.source.allowsFileMutation,
           let key = cacheKey(for: currentSnapshot) {
            keys.insert(key)
        }
        retainTransferTracking(for: keys)
        guard !transferValidationByKey.isEmpty else { return false }
        transferGeneration += 1
        for (key, var validation) in transferValidationByKey {
            switch validation.phase {
            case .followUpPending:
                continue
            case .initialPending, .awaitingLateValidation:
                validation.phase = .followUpPending(generation: transferGeneration)
                transferValidationByKey[key] = validation
            }
        }
        return true
    }

    func fileTransferReconciliationRequest(for snapshot: ScanSnapshot) -> FileTransferReconciliationRequest? {
        guard !transferValidationByKey.isEmpty,
              snapshot.isComplete, snapshot.source.allowsFileMutation,
              let displayedKey = cacheKey(for: snapshot) else { return nil }
        let entries = completedScanCache.retainedEntries
        let containingEntry = entries.first { entry in
            entry.key == containingKeyByScope[displayedKey]
                && entry.snapshot.source.allowsFileMutation
                && entry.snapshot.treeStore.node(id: snapshot.target.id) != nil
        } ?? entries.first { entry in
            entry.snapshot.source.allowsFileMutation
                && entry.key.options == displayedKey.options
                && entry.snapshot.treeStore.node(id: snapshot.target.id) != nil
                && entry.snapshot.treeStore.backingStorageID == snapshot.treeStore.backingStorageID
        }
        let key = containingEntry?.key ?? displayedKey
        let baseline = containingEntry?.snapshot ?? snapshot
        let validations = [transferValidationByKey[key], transferValidationByKey[displayedKey]].compactMap { $0 }
        let validation = mergeTransferValidations(validations)
        guard let generation = validation.generation else { return nil }
        transferValidationByKey[key] = validation
        // A scoped child retains the parent's nil exclusion root and summary
        // settings. Scan the retained parent with its original target/options.
        let rootPath = baseline.target.url.standardizedFileURL.path
        let forcedPaths = Set(validation.sourcePaths.compactMap { path -> String? in
            if Self.path(path, isContainedIn: rootPath) { return path }
            if Self.path(rootPath, isContainedIn: path) { return rootPath }
            return nil
        })
        return FileTransferReconciliationRequest(
            snapshot: baseline,
            options: key.options,
            forcedDirectoryPaths: forcedPaths.sorted(),
            generation: generation,
            cacheKey: key,
            wasCached: containingEntry != nil,
            isFollowUp: validation.isFollowUp
        )
    }

    @discardableResult
    func completeFileTransferReconciliation(
        _ request: FileTransferReconciliationRequest,
        refreshedSnapshot: ScanSnapshot
    ) async -> Bool {
        await completedScanCache.waitForPendingReleases()
        guard !Task.isCancelled,
              refreshedSnapshot.isComplete, refreshedSnapshot.source.allowsFileMutation,
              refreshedSnapshot.target == request.snapshot.target,
              transferValidationByKey[request.cacheKey]?.generation == request.generation else { return false }
        let entries = completedScanCache.retainedEntries
        if let cached = entries.first(where: { $0.key == request.cacheKey })?.snapshot {
            guard ScanCacheSnapshotVersion(cached) == ScanCacheSnapshotVersion(request.snapshot) else { return false }
        } else if request.wasCached {
            return false
        }
        let relatedKeys = Set(entries.compactMap { entry in
            entry.snapshot.treeStore.backingStorageID == request.snapshot.treeStore.backingStorageID
                && entry.key.options == request.options ? entry.key : nil
        }).union(containingKeyByScope.compactMap { scope, parent in
            parent == request.cacheKey ? scope : nil
        }).union([request.cacheKey])
        var validation = mergeTransferValidations(relatedKeys.compactMap { transferValidationByKey[$0] })
        completedScanCache.store(refreshedSnapshot, for: request.cacheKey, replacing: relatedKeys)
        for key in relatedKeys {
            transferValidationByKey.removeValue(forKey: key)
        }
        if !request.isFollowUp {
            validation.phase = .awaitingLateValidation
            transferValidationByKey[request.cacheKey] = validation
        }
        return true
    }

    private func cacheKey(for snapshot: ScanSnapshot) -> ScanCacheKey? {
        if let options = snapshot.scanOptions {
            return ScanCacheKey(target: snapshot.target, options: options)
        }
        if let displayedScanCacheKey, displayedScanCacheKey.targetID == snapshot.target.id {
            return displayedScanCacheKey
        }
        return nil
    }

    private func retainTransferTracking(for keys: Set<ScanCacheKey>) {
        transferValidationByKey = transferValidationByKey.filter { keys.contains($0.key) }
    }

    private func mergeTransferValidations(_ validations: [FileTransferValidation]) -> FileTransferValidation {
        var merged = validations.max { ($0.generation ?? 0) < ($1.generation ?? 0) }
            ?? FileTransferValidation(sourcePaths: [], phase: .awaitingLateValidation)
        merged.sourcePaths = validations.reduce(into: Set<String>()) { $0.formUnion($1.sourcePaths) }
        return merged
    }

    private func inheritTransferTracking(for key: ScanCacheKey, from snapshot: ScanSnapshot) {
        guard !transferValidationByKey.isEmpty else { return }
        var validations = completedScanCache.retainedEntries.compactMap { entry in
            entry.key.options == key.options
                && entry.snapshot.treeStore.backingStorageID == snapshot.treeStore.backingStorageID
                ? transferValidationByKey[entry.key] : nil
        }
        if let existing = transferValidationByKey[key] { validations.append(existing) }
        guard !validations.isEmpty else { return }
        var validation = mergeTransferValidations(validations)
        if case .awaitingLateValidation = validation.phase {
            transferGeneration += 1
            validation.phase = .followUpPending(generation: transferGeneration)
        }
        transferValidationByKey[key] = validation
    }

    private static func path(_ path: String, isContainedIn rootPath: String) -> Bool {
        rootPath == "/" || path == rootPath || path.hasPrefix(rootPath + "/")
    }

    func prepareForScanStart(target: ScanTarget, options: ScanOptions) {
        let key = ScanCacheKey(target: target, options: options)
        activeScanCacheKey = key
        containingKeyByScope.removeValue(forKey: key)
        clearDisplayedSnapshot()
    }

    func currentScanExclusionRootPath(currentSnapshot: ScanSnapshot?) -> String? {
        displayedScanCacheKey?.options.exclusionRootPath
            ?? activeScanCacheKey?.options.exclusionRootPath
            ?? currentSnapshot?.target.url.path
    }

    func handleCompletedScanSnapshot(_ snapshot: ScanSnapshot) {
        defer {
            activeScanCacheKey = nil
        }

        guard let cacheKey = activeScanCacheKey ?? displayedScanCacheKey,
              cacheKey.targetID == snapshot.target.id else {
            return
        }

        if isReusable(snapshot) {
            completedScanCache.store(snapshot, for: cacheKey)
        }
        displayedScanCacheKey = cacheKey
    }

    @discardableResult
    func applyCachedOrContainedSidebarTarget(
        _ target: ScanTarget,
        options: ScanOptions,
        currentSnapshot: ScanSnapshot?,
        isTargetActive: @escaping TargetActivityCheck,
        cancelDeferredScanStart: () -> Void,
        restoreSnapshot: @escaping SnapshotRestoration,
        startScan: @escaping ScanStart
    ) -> Bool {
        let cacheKey = ScanCacheKey(target: target, options: options)
        let currentSnapshot = currentSnapshot.flatMap { isReusable($0) ? $0 : nil }
        if let currentSnapshot,
           currentSnapshot.target.id == target.id,
           displayedScanCacheKey == cacheKey {
            applyExactCachedSnapshot(
                currentSnapshot,
                cacheKey: cacheKey,
                currentSnapshot: currentSnapshot,
                cancelDeferredScanStart: cancelDeferredScanStart,
                restoreSnapshot: restoreSnapshot
            )
            return false
        }

        if scheduleContainedSidebarTargetRestore(
            target,
            options: options,
            from: currentSnapshot,
            currentSnapshot: currentSnapshot,
            isTargetActive: isTargetActive,
            cancelDeferredScanStart: cancelDeferredScanStart,
            restoreSnapshot: restoreSnapshot,
            startScan: startScan
        ) {
            return false
        }

        if let cachedSnapshot = completedScanCache.mostRecentSnapshot(
            matchingOrContaining: target,
            options: options
        ) {
            if cachedSnapshot.target.id == target.id {
                applyExactCachedSnapshot(
                    cachedSnapshot,
                    cacheKey: cacheKey,
                    currentSnapshot: currentSnapshot,
                    cancelDeferredScanStart: cancelDeferredScanStart,
                    restoreSnapshot: restoreSnapshot
                )
                return false
            }

            if scheduleContainedSidebarTargetRestore(
                target,
                options: options,
                from: cachedSnapshot,
                currentSnapshot: currentSnapshot,
                isTargetActive: isTargetActive,
                cancelDeferredScanStart: cancelDeferredScanStart,
                restoreSnapshot: restoreSnapshot,
                startScan: startScan
            ) {
                return false
            }
        }

        if let cachedSnapshot = completedScanCache.snapshot(for: cacheKey) {
            applyExactCachedSnapshot(
                cachedSnapshot,
                cacheKey: cacheKey,
                currentSnapshot: currentSnapshot,
                cancelDeferredScanStart: cancelDeferredScanStart,
                restoreSnapshot: restoreSnapshot
            )
            return false
        }

        return true
    }

    private func applyExactCachedSnapshot(
        _ snapshot: ScanSnapshot,
        cacheKey: ScanCacheKey,
        currentSnapshot: ScanSnapshot?,
        cancelDeferredScanStart: () -> Void,
        restoreSnapshot: SnapshotRestoration
    ) {
        inheritTransferTracking(for: cacheKey, from: snapshot)
        cancelPendingSidebarTargetRestore()
        cancelDeferredScanStart()
        activeScanCacheKey = nil
        displayedScanCacheKey = cacheKey
        if currentSnapshot?.id != snapshot.id {
            restoreSnapshot(snapshot, snapshot.target)
        }
    }

    private func scheduleContainedSidebarTargetRestore(
        _ target: ScanTarget,
        options: ScanOptions,
        from containingSnapshot: ScanSnapshot?,
        currentSnapshot: ScanSnapshot?,
        isTargetActive: @escaping TargetActivityCheck,
        cancelDeferredScanStart: () -> Void,
        restoreSnapshot: @escaping SnapshotRestoration,
        startScan: @escaping ScanStart
    ) -> Bool {
        guard let containingSnapshot,
              containingSnapshot.target.id != target.id,
              canScope(containingSnapshot, using: options, currentSnapshot: currentSnapshot),
              containingSnapshot.treeStore.node(id: target.id) != nil else {
            return false
        }

        cancelDeferredScanStart()
        let initialContainingKey = ScanCacheKey(target: containingSnapshot.target, options: options)
        let canonicalKey = containingKeyByScope[initialContainingKey] ?? initialContainingKey
        let canonicalVersion = completedScanCache.snapshot(for: canonicalKey).map(ScanCacheSnapshotVersion.init)
        let scopeID = UUID()
        let scopeCacheGeneration = cacheGeneration
        sidebarScopeID = scopeID
        sidebarScopeTask = Task { @MainActor [weak self, snapshotTransformService] in
            do {
                guard let self else { return }
                var baseline = containingSnapshot
                var containingKey = initialContainingKey
                while true {
                    let scopedSnapshot = try await snapshotTransformService.scopedSnapshot(baseline, to: target)
                    // A scan completed during cleanup may have missed admission.
                    // Retain its parent before publishing a scope, so returning to
                    // that parent still works without another filesystem scan.
                    await completedScanCache.waitForPendingReleases()
                    try Task.checkCancellation()
                    guard isCurrentSidebarScope(scopeID) else { return }
                    guard isTargetActive(target) else {
                        clearSidebarScope(scopeID)
                        return
                    }
                    guard cacheGeneration == scopeCacheGeneration else {
                        clearSidebarScope(scopeID)
                        startScan(target)
                        return
                    }
                    let canonicalParent = completedScanCache.snapshot(for: canonicalKey)
                    let changedCanonicalParent = canonicalParent.flatMap { latest in
                        canonicalVersion != nil && ScanCacheSnapshotVersion(latest) != canonicalVersion ? latest : nil
                    }
                    if let latest = changedCanonicalParent ?? completedScanCache.snapshot(for: containingKey),
                       ScanCacheSnapshotVersion(latest) != ScanCacheSnapshotVersion(baseline) {
                        // Reconciliation replaced the parent while scoping was
                        // suspended. Derive the same selected target from that
                        // replacement and re-check after the next suspension.
                        baseline = latest
                        containingKey = ScanCacheKey(target: latest.target, options: options)
                        continue
                    }
                    clearSidebarScope(scopeID)
                    guard let scopedSnapshot else {
                        startScan(target)
                        return
                    }
                    completedScanCache.store(baseline, for: containingKey)
                    let retainedEntries = completedScanCache.retainedEntries
                    let originalParent = containingKeyByScope[containingKey]
                    let scopeParentKey = (retainedEntries.first { entry in
                        entry.key == originalParent && entry.snapshot.treeStore.node(id: target.id) != nil
                    } ?? retainedEntries.first { entry in
                        entry.key.options == options
                            && entry.snapshot.treeStore.node(id: target.id) != nil
                            && entry.snapshot.treeStore.backingStorageID == baseline.treeStore.backingStorageID
                    })?.key ?? containingKey
                    containingKeyByScope[ScanCacheKey(target: target, options: options)] = scopeParentKey
                    restoreScopedSidebarTarget(scopedSnapshot, target: target, options: options, restoreSnapshot: restoreSnapshot)
                    return
                }
            } catch is CancellationError {
                if let self, isCurrentSidebarScope(scopeID) {
                    clearSidebarScope(scopeID)
                }
                return
            } catch {
                guard let self,
                      isCurrentSidebarScope(scopeID) else {
                    return
                }
                guard isTargetActive(target) else {
                    clearSidebarScope(scopeID)
                    return
                }

                clearSidebarScope(scopeID)
                startScan(target)
            }
        }
        return true
    }

    private func isCurrentSidebarScope(_ scopeID: UUID) -> Bool {
        sidebarScopeID == scopeID
    }

    private func clearSidebarScope(_ scopeID: UUID) {
        guard isCurrentSidebarScope(scopeID) else { return }

        sidebarScopeID = nil
        sidebarScopeTask = nil
    }

    private func restoreScopedSidebarTarget(
        _ scopedSnapshot: ScanSnapshot,
        target: ScanTarget,
        options: ScanOptions,
        restoreSnapshot: SnapshotRestoration
    ) {
        activeScanCacheKey = nil
        let cacheKey = ScanCacheKey(target: target, options: options)
        displayedScanCacheKey = cacheKey
        inheritTransferTracking(for: cacheKey, from: scopedSnapshot)
        restoreSnapshot(scopedSnapshot, target)
    }

    private func canScope(
        _ snapshot: ScanSnapshot,
        using options: ScanOptions,
        currentSnapshot: ScanSnapshot?
    ) -> Bool {
        guard currentSnapshot?.id == snapshot.id else {
            return true
        }

        return displayedScanCacheKey?.options == options
    }
}
