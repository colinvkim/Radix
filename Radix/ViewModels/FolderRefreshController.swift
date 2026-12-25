//
//  FolderRefreshController.swift
//  Radix
//

import Foundation

struct FolderRefreshClock {
    var now: @MainActor () -> ContinuousClock.Instant
    var sleep: @MainActor (Duration) async throws -> Void

    static let continuous = Self(
        now: { .now },
        sleep: { try await Task.sleep(for: $0) }
    )
}

/// Watches the scan as a whole, but only refreshes the directory being browsed.
/// Dirty paths survive navigation and subtree replacements of the same scan.
@MainActor
final class FolderRefreshController {
    private struct WatchIdentity: Equatable {
        let snapshotID: UUID
        let targetPath: String
        let options: ScanOptions?
    }

    private nonisolated enum ChangeScope {
        case contents
        case subtree
    }

    /// The folders one batch of events changed.
    private nonisolated struct FolderChanges: Sendable {
        private(set) var scopes: [String: ChangeScope] = [:]
        private(set) var inArrivalOrder: [(path: String, scope: ChangeScope)] = []

        mutating func record(at path: String, scope: ChangeScope) {
            inArrivalOrder.append((path, scope))
            if scopes[path] != .subtree { scopes[path] = scope }
        }
    }

    private struct Change {
        let scope: ChangeScope
        let version: UInt64
        let receivedAt: ContinuousClock.Instant
        let firstReceivedAt: ContinuousClock.Instant
    }

    private struct LatestChange {
        let receivedAt: ContinuousClock.Instant
        let firstReceivedAt: ContinuousClock.Instant
    }

    private struct Refresh {
        let nodeID: String
        let path: String
        let version: UInt64
        let startedAt: ContinuousClock.Instant
    }

    private let watcher: any FileSystemChangeWatching
    private let debounce: Duration
    private let maximumDelay: Duration
    private let minimumRefreshInterval: Duration
    private let maximumPendingPaths: Int
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (Duration) async throws -> Void
    private let makeExclusionMatcher: @Sendable ([String], String) -> ScanExclusionMatcher
    private let directoryExists: @MainActor (String) -> Bool
    private let requestRefresh: @MainActor (String) -> Bool
    private var watchIdentity: WatchIdentity?
    private var snapshot: ScanSnapshot?
    private var focusedNodeID: String?
    private var canRefresh = false
    private var watchTask: Task<Void, Never>?
    private var scheduledTask: Task<Void, Never>?
    private var scheduledNodeID: String?
    private var scheduledDue: ContinuousClock.Instant?
    private var scheduledGeneration = 0
    private var version: UInt64 = 0
    private var pendingChanges: [String: Change] = [:]
    // An ancestor event (including an overflow marker at the scan root) remains
    // dirty for other folders after one subtree has been refreshed.
    private var acknowledgedScopes: [String: UInt64] = [:]
    private var blockedScopes: [String: UInt64] = [:]
    /// The last answer of `latestChange(in:)`. Thousands of folders can be
    /// pending while batches, hover, and progress updates keep asking.
    private var knownLatestChange: (folder: String, change: LatestChange?)?
    private var inFlight: Refresh?
    private var nextRefreshNotBefore: ContinuousClock.Instant?

    init(
        watcher: any FileSystemChangeWatching = DarwinFileSystemChangeWatcher(),
        debounce: Duration = .seconds(1),
        maximumDelay: Duration = .seconds(5),
        minimumRefreshInterval: Duration = .seconds(5),
        maximumPendingPaths: Int = 4_096,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @MainActor (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        makeExclusionMatcher: @escaping @Sendable ([String], String) -> ScanExclusionMatcher = {
            ScanExclusionMatcher(patterns: $0, rootPath: $1)
        },
        directoryExists: @escaping @MainActor (String) -> Bool,
        requestRefresh: @escaping @MainActor (String) -> Bool
    ) {
        self.watcher = watcher
        self.debounce = max(debounce, .zero)
        self.maximumDelay = max(maximumDelay, .zero)
        self.minimumRefreshInterval = max(minimumRefreshInterval, .zero)
        self.maximumPendingPaths = max(maximumPendingPaths, 1)
        self.now = now
        self.sleep = sleep
        self.makeExclusionMatcher = makeExclusionMatcher
        self.directoryExists = directoryExists
        self.requestRefresh = requestRefresh
    }

    deinit {
        watchTask?.cancel()
        scheduledTask?.cancel()
    }

    func update(snapshot: ScanSnapshot?, focusedNodeID: String?, canRefresh: Bool) {
        let identity = snapshot.flatMap { snapshot -> WatchIdentity? in
            guard snapshot.isComplete, !snapshot.source.isImported else { return nil }
            return WatchIdentity(
                snapshotID: snapshot.id,
                targetPath: snapshot.target.url.path,
                options: snapshot.scanOptions
            )
        }
        if identity != watchIdentity {
            reset()
            watchIdentity = identity
        }
        self.snapshot = identity == nil ? nil : snapshot
        self.focusedNodeID = focusedNodeID
        self.canRefresh = canRefresh
        if let identity, watchTask == nil, let snapshot {
            startWatching(snapshot: snapshot, identity: identity)
        }
        scheduleRefresh()
    }

    func refreshStarted(nodeID: String) {
        guard inFlight == nil, watchIdentity != nil,
              let node = snapshot?.treeStore.node(id: nodeID) else { return }
        cancelScheduledRefresh()
        inFlight = Refresh(nodeID: nodeID, path: node.url.path, version: version, startedAt: now())
    }

    func refreshFinished(nodeID: String, result: FolderRescanResult) {
        guard let refresh = inFlight, refresh.nodeID == nodeID else { return }
        inFlight = nil
        knownLatestChange = nil
        switch result {
        case .updated:
            pendingChanges = pendingChanges.filter { path, change in
                change.version > refresh.version || !Self.contains(path, in: refresh.path)
            }
            acknowledge(path: refresh.path, through: refresh.version)
            blockedScopes.removeValue(forKey: refresh.path)
        case .failed:
            // A failure waits for another relevant event or a manual update,
            // rather than endlessly retrying unchanged, unavailable contents.
            blockedScopes[refresh.path] = refresh.version
            boundScopeRecords(&blockedScopes)
        case .cancelled:
            // Window/interaction changes can cancel useful work temporarily.
            // Keep its changes pending so reopening resumes without a new event.
            break
        }
        applyCooldown(after: refresh)
        scheduleRefresh()
    }

    /// An explicit Stop action suppresses the work already known at that
    /// moment. Lifecycle cancellation, by contrast, keeps it eligible to resume.
    func pauseCurrentRefresh() {
        guard let refresh = inFlight else { return }
        blockedScopes[refresh.path] = version
        boundScopeRecords(&blockedScopes)
        knownLatestChange = nil
        inFlight = nil
        applyCooldown(after: refresh)
        cancelScheduledRefresh()
    }

    private func reset() {
        watchTask?.cancel()
        watchTask = nil
        cancelScheduledRefresh()
        pendingChanges.removeAll(keepingCapacity: true)
        acknowledgedScopes.removeAll(keepingCapacity: true)
        blockedScopes.removeAll(keepingCapacity: true)
        knownLatestChange = nil
        inFlight = nil
        nextRefreshNotBefore = nil
        version = 0
    }

    private func startWatching(snapshot: ScanSnapshot, identity: WatchIdentity) {
        // Captured one by one: the task must not keep the scan's tree alive.
        let target = snapshot.target.url
        let checkpoint = snapshot.incrementalCheckpoint
        let options = snapshot.scanOptions ?? ScanOptions()
        watchTask = Task { [weak self, watcher, makeExclusionMatcher] in
            await Self.watch(
                with: watcher,
                target: target,
                since: checkpoint,
                options: options,
                makeExclusionMatcher: makeExclusionMatcher,
                receive: { self?.receive($0, identity: identity) }
            )
        }
    }

    /// Builds and package installs cause thousands of events a second, so only
    /// the folders they changed reach the main actor.
    @concurrent
    private nonisolated static func watch(
        with watcher: any FileSystemChangeWatching,
        target: URL,
        since checkpoint: ScanIncrementalCheckpoint?,
        options: ScanOptions,
        makeExclusionMatcher: @escaping @Sendable ([String], String) -> ScanExclusionMatcher,
        receive: @MainActor (FolderChanges) -> Void
    ) async {
        guard !Task.isCancelled else { return }
        let targetPath = target.path
        let (events, matcher) = await prepareWatch(
            watcher: watcher,
            targetURL: target,
            checkpoint: checkpoint,
            patterns: options.exclusionPatterns,
            rootPath: options.exclusionRootPath ?? targetPath,
            makeExclusionMatcher: makeExclusionMatcher
        )
        guard !Task.isCancelled else { return }
        do {
            for try await batch in events {
                let changes = folderChanges(in: batch, targetPath: targetPath, options: options, matcher: matcher)
                guard !changes.scopes.isEmpty else { continue }
                await MainActor.run {
                    // The scan can end or be replaced while a batch is on its way.
                    if !Task.isCancelled { receive(changes) }
                }
            }
        } catch {
            // Unsupported/non-local locations and startup failures retain
            // manual refresh. A failed watcher is not a filesystem change.
        }
    }

    private nonisolated static func prepareWatch(
        watcher: any FileSystemChangeWatching,
        targetURL: URL,
        checkpoint: ScanIncrementalCheckpoint?,
        patterns: [String],
        rootPath: String,
        makeExclusionMatcher: @escaping @Sendable ([String], String) -> ScanExclusionMatcher
    ) async -> (AsyncThrowingStream<[FileSystemEventRecord], Error>, ScanExclusionMatcher) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let changes = watcher.changes(for: targetURL, since: checkpoint)
                let matcher = makeExclusionMatcher(patterns, rootPath)
                continuation.resume(returning: (changes, matcher))
            }
        }
    }

    private nonisolated static func folderChanges(
        in events: [FileSystemEventRecord],
        targetPath: String,
        options: ScanOptions,
        matcher: ScanExclusionMatcher
    ) -> FolderChanges {
        let uncertainFlags: FileSystemEventFlags = [
            .userDropped, .kernelDropped, .eventIDsWrapped, .rootChanged,
            .volumeMounted, .volumeUnmounted
        ]
        let mutationFlags: FileSystemEventFlags = [
            .itemCreated, .itemRemoved, .itemRenamed, .itemModified,
            .itemMetadataModified, .itemCloned, .itemIsHardLink,
            .itemIsLastHardLink, .mustScanSubdirectories
        ]
        var changes = FolderChanges()
        for event in events {
            if !event.flags.intersection(uncertainFlags).isEmpty {
                changes.record(at: targetPath, scope: .subtree)
                continue
            }
            let isFile = event.flags.contains(.itemIsFile) || event.flags.contains(.itemIsSymbolicLink)
            guard !event.flags.intersection(mutationFlags).isEmpty,
                  contains(event.path, in: targetPath),
                  !matcher.excludesKnownNormalizedPathOrAncestor(
                      event.path,
                      below: targetPath,
                      isDirectory: !isFile,
                      includeHiddenFiles: options.includeHiddenFiles
                  )
            else { continue }
            let path = isFile ? parentPath(of: event.path) ?? "/" : event.path
            let changesMembership = !isFile
                && !event.flags.intersection([.itemCreated, .itemRemoved, .itemRenamed]).isEmpty
            let scope: ChangeScope = changesMembership || event.flags.contains(.mustScanSubdirectories)
                ? .subtree : .contents
            changes.record(at: path, scope: scope)
            if changesMembership, path != targetPath {
                changes.record(at: parentPath(of: path) ?? "/", scope: .contents)
            }
        }
        return changes
    }

    private func receive(_ changes: FolderChanges, identity: WatchIdentity) {
        guard watchIdentity == identity, snapshot != nil else { return }
        version += 1
        let receivedAt = now()
        if pendingChanges.count + changes.scopes.count <= maximumPendingPaths {
            for (path, scope) in changes.scopes {
                recordChange(at: path, scope: scope, receivedAt: receivedAt)
            }
        } else {
            // Only what arrives after the pending changes collapse is kept
            // apart from the root marker.
            for (path, scope) in changes.inArrivalOrder {
                recordChange(at: path, scope: scope, receivedAt: receivedAt)
            }
        }
        scheduleRefresh()
    }

    private func recordChange(at path: String, scope: ChangeScope, receivedAt: ContinuousClock.Instant) {
        let previous = pendingChanges[path]
        let firstReceivedAt = previous.flatMap {
            $0.version > Self.latestVersion(in: blockedScopes, covering: path) ? $0.firstReceivedAt : nil
        }
        let change = Change(
            scope: previous?.scope == .subtree ? .subtree : scope,
            version: version,
            receivedAt: receivedAt,
            firstReceivedAt: firstReceivedAt ?? receivedAt
        )
        if previous == nil, pendingChanges.count >= maximumPendingPaths,
           let rootPath = watchIdentity?.targetPath {
            // Never discard unseen changes: collapse to a conservative root
            // marker. Each visited folder can acknowledge it independently.
            let firstReceivedAt = pendingChanges.values.reduce(change.firstReceivedAt) { min($0, $1.firstReceivedAt) }
            pendingChanges = [rootPath: Change(
                scope: .subtree, version: version, receivedAt: receivedAt, firstReceivedAt: firstReceivedAt
            )]
            acknowledgedScopes.removeAll(keepingCapacity: true)
            knownLatestChange = nil
            return
        }
        pendingChanges[path] = change
        if previous != nil, firstReceivedAt == nil {
            knownLatestChange = nil
        } else if let (folder, latest) = knownLatestChange, Self.isChange(change.scope, at: path, relevantTo: folder) {
            // Nothing blocks or acknowledges a change that has only just arrived.
            knownLatestChange = (folder, LatestChange(
                receivedAt: receivedAt,
                firstReceivedAt: min(latest?.firstReceivedAt ?? receivedAt, change.firstReceivedAt)
            ))
        }
    }

    private static func isChange(_ scope: ChangeScope, at path: String, relevantTo folder: String) -> Bool {
        contains(path, in: folder) || (scope == .subtree && contains(folder, in: path))
    }

    private func focusedDirectory() -> FileNodeRecord? {
        guard canRefresh, let snapshot,
              let node = snapshot.treeStore.node(id: focusedNodeID),
              node.isDirectory, !node.isSymbolicLink, !node.isSynthetic,
              node.isSelfAccessible,
              !(snapshot.target.kind == .volume && node.id == snapshot.root.id)
        else { return nil }
        return node
    }

    private func latestChange(in folder: String) -> LatestChange? {
        if let knownLatestChange, knownLatestChange.folder == folder { return knownLatestChange.change }
        let blockedVersion = Self.latestVersion(in: blockedScopes, covering: folder)
        let acknowledgedVersion = Self.latestVersion(in: acknowledgedScopes, covering: folder)
        var latest: Change?
        var firstReceivedAt: ContinuousClock.Instant?
        for (path, change) in pendingChanges where change.version > blockedVersion {
            let intersects = Self.contains(path, in: folder)
                || (change.scope == .subtree && change.version > acknowledgedVersion && Self.contains(folder, in: path))
            if intersects {
                firstReceivedAt = min(firstReceivedAt ?? change.firstReceivedAt, change.firstReceivedAt)
                if change.version > (latest?.version ?? 0) { latest = change }
            }
        }
        let change = latest.flatMap { latest in
            firstReceivedAt.map { LatestChange(receivedAt: latest.receivedAt, firstReceivedAt: $0) }
        }
        knownLatestChange = (folder, change)
        return change
    }

    private func scheduleRefresh() {
        guard inFlight == nil, let node = focusedDirectory(),
              let change = latestChange(in: node.url.path) else {
            cancelScheduledRefresh()
            return
        }
        let due = max(
            min(change.receivedAt.advanced(by: debounce), change.firstReceivedAt.advanced(by: maximumDelay)),
            nextRefreshNotBefore ?? change.receivedAt
        )
        // Progress, hover, and unrelated filesystem activity may update the
        // context repeatedly. Preserve an unchanged timer and its boundary.
        guard scheduledTask == nil || scheduledNodeID != node.id || scheduledDue != due else { return }
        cancelScheduledRefresh()
        scheduledNodeID = node.id
        scheduledDue = due
        let delay = max(now().duration(to: due), .zero)
        let generation = scheduledGeneration
        let sleep = sleep
        scheduledTask = Task { [weak self] in
            do {
                if delay > .zero { try await sleep(delay) }
                guard !Task.isCancelled else { return }
                self?.beginRefresh(generation: generation)
            } catch {
                // Cancellation is used when focus, interaction eligibility,
                // or the trailing debounce boundary changes.
            }
        }
    }

    private func cancelScheduledRefresh() {
        scheduledGeneration += 1
        scheduledTask?.cancel()
        scheduledTask = nil
        scheduledNodeID = nil
        scheduledDue = nil
    }

    private func beginRefresh(generation: Int) {
        guard generation == scheduledGeneration, inFlight == nil,
              let node = focusedDirectory(), latestChange(in: node.url.path) != nil else { return }
        scheduledTask = nil
        scheduledNodeID = nil
        scheduledDue = nil
        guard let target = existingRefreshTarget(for: node) else { return }
        let refresh = Refresh(nodeID: target.id, path: target.url.path, version: version, startedAt: now())
        inFlight = refresh
        if !requestRefresh(target.id), inFlight?.nodeID == target.id {
            // Eligibility can change before its deferred UI observation arrives.
            // A rejected start leaves changes pending for the next readiness update.
            inFlight = nil
        }
    }

    private func existingRefreshTarget(for node: FileNodeRecord) -> FileNodeRecord? {
        guard let store = snapshot?.treeStore else { return nil }
        var candidate = node
        while !directoryExists(candidate.url.path) {
            guard let parent = store.parent(of: candidate.id) else { return nil }
            candidate = parent
        }
        return candidate
    }

    private func applyCooldown(after refresh: Refresh) {
        let finishedAt = now()
        let elapsed = max(refresh.startedAt.duration(to: finishedAt), .zero)
        // Leave real idle time between scans. Expensive selected folders get
        // proportionally more rest instead of scanning continually under writes.
        let cooldown = max(minimumRefreshInterval, elapsed * 2)
        nextRefreshNotBefore = finishedAt.advanced(by: cooldown)
    }

    private func acknowledge(path: String, through version: UInt64) {
        acknowledgedScopes = acknowledgedScopes.filter { scope, acknowledgedVersion in
            !Self.contains(scope, in: path) || acknowledgedVersion > version
        }
        acknowledgedScopes[path] = version
        boundScopeRecords(&acknowledgedScopes)
    }

    private func boundScopeRecords(_ scopes: inout [String: UInt64]) {
        guard scopes.count > maximumPendingPaths,
              let oldest = scopes.min(by: { $0.value < $1.value })?.key else { return }
        scopes.removeValue(forKey: oldest)
    }

    /// The version recorded for a path or the latest of its ancestors.
    private static func latestVersion(in scopes: [String: UInt64], covering path: String) -> UInt64 {
        guard !scopes.isEmpty else { return 0 }
        return sequence(first: path, next: parentPath).reduce(0) { max($0, scopes[$1] ?? 0) }
    }

    /// `URL.deletingLastPathComponent()` for an absolute path, about 100 times faster.
    private nonisolated static func parentPath(of path: String) -> String? {
        guard path != "/" else { return nil }
        let slash = UInt8(ascii: "/")
        var end = path.utf8[...]
        while end.last == slash { end.removeLast() }
        guard let separator = end.lastIndex(of: slash) else { return "/" }
        end = end[..<separator]
        while end.last == slash { end.removeLast() }
        return end.isEmpty ? "/" : String(Substring(end))
    }

    private nonisolated static func contains(_ path: String, in root: String) -> Bool {
        FilePathContainment.remainder(of: path, below: root) != nil || path == root
    }
}
