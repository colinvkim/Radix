import Foundation

/// Brings the scan of a whole disk up to date by reading only the folders that
/// changed since. Whenever the result could differ from that of a full scan, it
/// asks for one instead.
nonisolated struct VolumeRescan: Sendable {
    enum Outcome: Sendable {
        case unchanged
        case updated(FileTreeStore, warnings: [ScanWarning])
        case needsFullScan(IncrementalRescanFallbackReason, diagnostic: String? = nil)
    }

    enum Progress: Sendable {
        case reading(path: String, completed: Int, total: Int)
        case updatingTree
    }

    private enum FolderState: Sendable {
        /// `changedFolders` are folders within it that changed without an event.
        case current(FileTreeFolderUpdate, warnings: [ScanWarning], changedFolders: [FileTreeNodeIndex] = [])
        case missing
    }

    private struct FullScanRequired: Error {
        let reason: IncrementalRescanFallbackReason
        var diagnostic: String?
    }

    /// Files written this long before the last scan may still be open and growing.
    private static let recentWriteInterval: TimeInterval = 24 * 60 * 60

    let engine: ScanEngine
    let baseline: ScanSnapshot
    let checkpoint: ScanIncrementalCheckpoint
    let options: ScanOptions
    let filesOpenForWriting: @Sendable () -> Set<String>
    let reportProgress: @Sendable (Progress) -> Void

    private let tree: FileTreeStore
    private let target: ScanTarget
    private let exclusionMatcher: ScanExclusionMatcher
    private let cancellation = ParallelCancellation()

    init(
        engine: ScanEngine,
        baseline: ScanSnapshot,
        checkpoint: ScanIncrementalCheckpoint,
        options: ScanOptions,
        filesOpenForWriting: @escaping @Sendable () -> Set<String>,
        reportProgress: @escaping @Sendable (Progress) -> Void
    ) {
        self.engine = engine
        self.baseline = baseline
        self.checkpoint = checkpoint
        self.filesOpenForWriting = filesOpenForWriting
        self.reportProgress = reportProgress
        tree = baseline.treeStore
        target = baseline.target
        exclusionMatcher = ScanExclusionMatcher(
            patterns: options.exclusionPatterns,
            rootPath: options.exclusionRootPath ?? baseline.target.url.path
        )
        var folderOptions = options
        if folderOptions.exclusionRootPath == nil {
            folderOptions.exclusionRootPath = baseline.target.url.path
        }
        self.options = folderOptions
    }

    func run(events: [FileSystemEventRecord], relistingDirectoryPaths: [String]) async throws -> Outcome {
        try await withTaskCancellationHandler {
            do {
                return try await update(events: events, relistingDirectoryPaths: relistingDirectoryPaths)
            } catch let error as FullScanRequired {
                return .needsFullScan(error.reason, diagnostic: error.diagnostic)
            } catch let error as FileTreeNodeIDTable.DuplicateID {
                return .needsFullScan(.treeUpdateFailed, diagnostic: String(describing: error))
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func update(
        events: [FileSystemEventRecord],
        relistingDirectoryPaths: [String]
    ) async throws -> Outcome {
        var pending = try changedFolders(events: events)
        for path in try relistingDirectoryPaths + foldersOfUnloggedChanges() {
            let index = folder(atOrAbove: path)
            pending[index] = pending[index] ?? false
        }
        guard !pending.isEmpty else { return .unchanged }

        var states: [FileTreeNodeIndex: FolderState] = [:]
        var sharedFiles = SharedFiles()
        while !pending.isEmpty {
            pending = pending.filter { index, _ in !isInsideRescannedFolder(index, pending: pending) }
            try checkWorkLimit(pending)
            let refreshed = try await refresh(pending, completedCount: states.count)
            pending = [:]
            for (index, state) in refreshed {
                states[index] = state
                sharedFiles.record(state, replacing: index, in: tree)
                switch state {
                case .missing:
                    // Its parent's listing decides what became of it.
                    if let parent = tree.parentIndex(of: index) { pending[parent] = false }
                case .current(_, _, let changedFolders):
                    for folder in changedFolders { pending[folder] = false }
                }
            }
            for index in try foldersSharing(&sharedFiles) { pending[index] = false }
            pending = pending.filter { states[$0.key] == nil }
        }

        reportProgress(.updatingTree)
        var updates: [FileTreeNodeIndex: FileTreeFolderUpdate] = [:]
        for case (let index, .current(let update, _, _)) in states { updates[index] = update }
        let updated = try tree.applying(updates, cancellation: cancellation)
        try sharedFiles.checkAllPathsAreKnown(in: updated, replacing: tree, cancellation: cancellation)
        return .updated(updated, warnings: warnings(after: states))
    }

    // MARK: - Finding changed folders

    /// Folders to read again. The value tells whether to read everything below, too.
    private func changedFolders(events: [FileSystemEventRecord]) throws -> [FileTreeNodeIndex: Bool] {
        var folders: [FileTreeNodeIndex: Bool] = [:]
        var visitedParents = Set<String>()
        for (offset, event) in events.enumerated() {
            if offset.isMultiple(of: 1_024) { try cancellation.check() }
            if let reason = event.flags.historyFallbackReason { throw FullScanRequired(reason: reason) }
            guard event.path != target.id else {
                guard !event.flags.contains(.mustScanSubdirectories) else {
                    throw FullScanRequired(reason: .changedScanRoot)
                }
                folders[rootIndex] = folders[rootIndex] ?? false
                continue
            }
            guard FilePathContainment.remainder(of: event.path, below: target.id) != nil else {
                throw FullScanRequired(reason: .eventOutsideTarget)
            }
            // A folder that moved away and back can have changed under its other name.
            let covers = event.flags.contains(.mustScanSubdirectories)
                || event.flags.isSuperset(of: [.itemRenamed, .itemIsDirectory])
            if let index = tree.nodeIndex(id: event.path), isFolder(index) {
                folders[index] = covers || folders[index] == true
            }
            let parent = Self.parentPath(of: event.path)
            guard visitedParents.insert(parent).inserted,
                  !exclusionMatcher.excludesKnownNormalizedPathOrAncestor(
                      parent, below: target.id, isDirectory: true, includeHiddenFiles: options.includeHiddenFiles
                  ) else { continue }
            let index = folder(atOrAbove: parent)
            folders[index] = folders[index] ?? false
        }
        return folders
    }

    private func foldersOfUnloggedChanges() throws -> [String] {
        let openPaths = filesOpenForWriting()
        var candidates: [FileTreeNodeIndex] = []
        var changedFolders = Set<String>()
        for path in openPaths {
            let path = scanPath(for: path)
            if let index = tree.nodeIndex(id: path) {
                candidates.append(index)
            } else if FilePathContainment.remainder(of: path, below: target.id) != nil,
                      isOpaque(folder(atOrAbove: Self.parentPath(of: path))),
                      // Allow for a write that raced the start of the last scan.
                      let modified = UnloggedFileChanges.modificationDate(ofFileAt: path),
                      modified > checkpoint.capturedAt.addingTimeInterval(-60) {
                changedFolders.insert(Self.parentPath(of: path))
            }
        }
        let recent = checkpoint.capturedAt.addingTimeInterval(-Self.recentWriteInterval)
        candidates += try tree.nodeIndices(cancellation: cancellation) { node in
            !node.pointee.isDirectory && !node.pointee.isSynthetic
                && node.pointee.lastModified.map { $0 > recent } == true
        }
        let chunkSize = 1_024
        let outdated = try ParallelWork.map(
            count: (candidates.count + chunkSize - 1) / chunkSize, cancellation: cancellation
        ) { [candidates] chunk in
            candidates[chunk * chunkSize..<min((chunk + 1) * chunkSize, candidates.count)].compactMap { index in
                tree.node(at: index).flatMap { node in
                    !node.isDirectory && UnloggedFileChanges.isOutdated(node) ? Self.parentPath(of: node.id) : nil
                }
            }
        }
        for paths in outdated { changedFolders.formUnion(paths) }
        return Array(changedFolders)
    }

    /// The folder at `path`, or else the closest one above it that the tree contains.
    private func folder(atOrAbove path: String) -> FileTreeNodeIndex {
        var path = path
        while path != target.id, path != "/" {
            if let index = tree.nodeIndex(id: path), isFolder(index) { return index }
            path = Self.parentPath(of: path)
        }
        return rootIndex
    }

    private var rootIndex: FileTreeNodeIndex {
        guard let index = tree.nodeIndex(id: tree.rootID) else {
            preconditionFailure("A tree always contains its root.")
        }
        return index
    }

    private func isFolder(_ index: FileTreeNodeIndex) -> Bool {
        tree.withNode(at: index) { $0.pointee.isDirectory && !$0.pointee.isSymbolicLink } ?? false
    }

    /// Whether the tree shows this folder without its contents.
    private func isOpaque(_ index: FileTreeNodeIndex) -> Bool {
        tree.childIndices(of: index).isEmpty
            && tree.withNode(at: index) { $0.pointee.isPackage || $0.pointee.isAutoSummarized } == true
    }

    private func isInsideRescannedFolder(
        _ index: FileTreeNodeIndex,
        pending: [FileTreeNodeIndex: Bool]
    ) -> Bool {
        var cursor = tree.parentIndex(of: index)
        while let ancestor = cursor {
            if pending[ancestor] == true { return true }
            cursor = tree.parentIndex(of: ancestor)
        }
        return false
    }

    private func checkWorkLimit(_ folders: [FileTreeNodeIndex: Bool]) throws {
        let limit = max(tree.nodeCount / 2, 32)
        var itemCount = 0
        for (index, includesContents) in folders {
            if includesContents, let id = tree.node(at: index)?.id {
                itemCount += tree.subtreeNodeCount(rootedAt: id, upTo: limit)
            } else {
                itemCount += tree.childIndices(of: index).count + 1
            }
            guard itemCount < limit else { throw FullScanRequired(reason: .incrementalWorkTooBroad) }
        }
    }

    private func scanPath(for path: String) -> String {
        guard target.id == "/",
              let relativePath = FilePathContainment.remainder(of: path, below: "/System/Volumes/Data") else {
            return path
        }
        return TrashSafetyPolicy.startupVolumePath(forDataVolumePath: String(relativePath)) ?? path
    }

    private static func parentPath(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")), slash != path.utf8.startIndex else {
            return "/"
        }
        return String(path[..<slash])
    }

    // MARK: - Reading folders

    private func refresh(
        _ folders: [FileTreeNodeIndex: Bool],
        completedCount: Int
    ) async throws -> [(FileTreeNodeIndex, FolderState)] {
        let boundaryPolicy = ScanEngine.volumeBoundaryPolicy(for: target, rootIdentity: baseline.root.fileIdentity)
        let folders = Array(folders)
        var states: [(FileTreeNodeIndex, FolderState)] = []
        states.reserveCapacity(folders.count)
        try await withThrowingTaskGroup(of: (FileTreeNodeIndex, String, FolderState).self) { group in
            var next = 0
            func addNext() {
                guard next < folders.count else { return }
                let (index, includesContents) = folders[next]
                next += 1
                group.addTask {
                    guard let node = tree.node(at: index) else {
                        throw FullScanRequired(reason: .changedSubtreeUnavailable)
                    }
                    return (index, node.id, try await state(
                        of: node,
                        includingContents: includesContents || isOpaque(index),
                        boundaryPolicy: boundaryPolicy
                    ))
                }
            }
            for _ in 0..<ScanEngine.shallowRelistWorkerLimit(for: options) { addNext() }
            while let (index, path, state) = try await group.next() {
                states.append((index, state))
                reportProgress(.reading(
                    path: path, completed: completedCount + states.count, total: completedCount + folders.count
                ))
                addNext()
            }
        }
        return states
    }

    private func state(
        of folder: FileNodeRecord,
        includingContents: Bool,
        boundaryPolicy: ScanEngine.ScanVolumeBoundaryPolicy
    ) async throws -> FolderState {
        var status = stat()
        guard lstat(folder.id, &status) == 0 else {
            guard errno == ENOENT || errno == ENOTDIR else {
                throw FullScanRequired(reason: .directoryRelistFailed, diagnostic: "lstat: \(errno)")
            }
            return .missing
        }
        let isRoot = folder.id == target.id
        if includingContents {
            guard !isRoot else { throw FullScanRequired(reason: .changedScanRoot) }
            return try await rescannedState(of: folder.url)
        }
        let listing: ScanEngine.ShallowDirectoryListing
        do {
            listing = try await engine.shallowDirectoryListing(
                at: folder.url, scanTarget: target, options: options, classificationWorkerLimit: 1
            )
        } catch let error where !(error is CancellationError) {
            guard !isRoot else {
                throw FullScanRequired(reason: .directoryRelistFailed, diagnostic: String(describing: error))
            }
            return try await rescannedState(of: folder.url)
        }
        guard let identity = listing.directoryMetadata.fileIdentity, identity == folder.fileIdentity else {
            guard !isRoot else { throw FullScanRequired(reason: .targetIdentityChanged) }
            return try await rescannedState(of: folder.url)
        }

        var children: [FileTreeFolderUpdate.Child] = []
        children.reserveCapacity(listing.entries.count)
        var warnings: [ScanWarning] = []
        var changedFolders: [FileTreeNodeIndex] = []
        for entry in listing.entries {
            try Task.checkCancellation()
            guard entry.localizedEnumerationError == nil, let metadata = entry.metadata else {
                guard !isRoot else { throw FullScanRequired(reason: .directoryRelistFailed) }
                return try await rescannedState(of: folder.url)
            }
            guard metadata.isDirectory, !metadata.isSymbolicLink else {
                children.append(.node(engine.makeFileNode(url: entry.url, metadata: metadata)))
                continue
            }
            if let index = tree.nodeIndex(id: entry.url.path), let known = tree.node(at: index),
               known.isDirectory, !known.isSymbolicLink,
               known.isPackage == metadata.isPackage,
               known.isSelfAccessible == metadata.isReadable,
               let identity = metadata.fileIdentity, known.fileIdentity == identity {
                children.append(.existing(index))
                if let modified = metadata.lastModified, modified > known.lastModified ?? .distantPast {
                    changedFolders.append(index)
                }
            } else if let error = boundaryPolicy.descentBoundaryError(
                for: entry.url,
                childDeviceID: metadata.fileIdentity?.fileSystemDeviceID,
                isMountPoint: metadata.isMountPoint
            ) {
                children.append(.node(engine.makeFileNode(url: entry.url, metadata: metadata)))
                warnings.append(ScanWarningFactory.makeWarning(for: entry.url, error: error))
            } else if metadata.isDataless {
                children.append(.node(engine.makeFileNode(url: entry.url, metadata: metadata)))
            } else {
                guard let contents = try await rescannedSnapshot(of: entry.url) else { continue }
                children.append(.subtree(contents.treeStore))
                warnings += contents.scanWarnings
            }
        }
        let metadata = listing.directoryMetadata
        let record = FileNodeRecord.directory(
            id: folder.id,
            url: folder.url,
            name: folder.name,
            children: [],
            lastModified: metadata.lastModified,
            fileIdentity: metadata.fileIdentity,
            linkCount: metadata.linkCount,
            isPackage: metadata.isPackage,
            isAccessible: metadata.isReadable
        )
        return .current(
            .listing(record, children: children), warnings: warnings, changedFolders: changedFolders
        )
    }

    private func rescannedState(of url: URL) async throws -> FolderState {
        guard let snapshot = try await rescannedSnapshot(of: url) else { return .missing }
        return .current(.subtree(snapshot.treeStore), warnings: snapshot.scanWarnings)
    }

    /// `nil` when the folder is gone. Temporary ones come and go at any time.
    private func rescannedSnapshot(of url: URL) async throws -> ScanSnapshot? {
        do {
            for try await event in engine.scan(
                target: ScanTarget(scannedFolder: url, kind: .folder),
                options: ScanEngine.subtreeScanOptions(options, at: url, scanTarget: target),
                preservingBehaviorOf: target,
                materialization: .init(preserving: baseline)
            ) {
                if case .finished(let snapshot) = event { return snapshot }
            }
        } catch let error where !(error is CancellationError) {
            var status = stat()
            if lstat(url.path, &status) != 0, errno == ENOENT || errno == ENOTDIR { return nil }
            throw FullScanRequired(reason: .subtreeRescanFailed, diagnostic: String(describing: error))
        }
        try Task.checkCancellation()
        throw FullScanRequired(reason: .subtreeResultUnavailable)
    }

    // MARK: - Hard links and clones

    /// Changed files that share storage with others. An event names one path of a
    /// hard-linked file, though the change shows at each. Clones keep their own sizes,
    /// but whether one still has a counterpart depends on the others.
    private struct SharedFiles {
        private var changedHardLinks = Set<FileIdentity>()
        private var changedClones = Set<CloneIdentity>()
        private var unresolvedHardLinks = Set<FileIdentity>()
        private var unresolvedClones = Set<CloneIdentity>()

        mutating func record(_ state: FolderState, replacing index: FileTreeNodeIndex, in tree: FileTreeStore) {
            guard case .current(let update, _, _) = state else { return }
            switch update {
            case .subtree(let store):
                recordFiles(under: index, in: tree)
                recordFiles(in: store)
            case .listing(_, let children):
                var keptFolders = Set<FileTreeNodeIndex>()
                var previousFiles: [String: FileNodeRecord] = [:]
                for child in children {
                    if case .existing(let child) = child { keptFolders.insert(child) }
                }
                for child in tree.childIndices(of: index) where !keptFolders.contains(child) {
                    guard let node = tree.node(at: child) else { continue }
                    if node.isDirectory { recordFiles(under: child, in: tree) } else { previousFiles[node.id] = node }
                }
                for child in children {
                    switch child {
                    case .existing: continue
                    case .subtree(let store): recordFiles(in: store)
                    case .node(let node):
                        guard let previous = previousFiles.removeValue(forKey: node.id) else {
                            record(node)
                            continue
                        }
                        if previous.fileIdentity != node.fileIdentity
                            || previous.linkCount != node.linkCount
                            || previous.cloneIdentity != node.cloneIdentity
                            || previous.unduplicatedAllocatedSize != node.unduplicatedAllocatedSize
                            || previous.logicalSize != node.logicalSize
                            || previous.lastModified != node.lastModified {
                            record(previous)
                            record(node)
                        }
                    }
                }
                previousFiles.values.forEach { record($0) }
            }
        }

        private mutating func recordFiles(in store: FileTreeStore) {
            guard let root = store.nodeIndex(id: store.rootID) else { return }
            recordFiles(under: root, in: store)
        }

        private mutating func recordFiles(under root: FileTreeNodeIndex, in store: FileTreeStore) {
            var stack = [root]
            while let index = stack.popLast() {
                let children = store.childIndices(of: index)
                stack.append(contentsOf: children)
                if children.isEmpty, !store.summarizedAllocations.isEmpty,
                   let node = store.node(at: index), let summary = store.summarizedAllocations[node.id] {
                    summary.claims.summarizedHardLinks.keys.forEach { record($0) }
                    summary.claims.cloneIdentities.forEach { record($0) }
                }
                let isShared = store.withNode(at: index) { node in
                    !node.pointee.isDirectory && (node.pointee.linkCount > 1 || node.pointee.cloneIdentity != nil)
                }
                if isShared == true, let node = store.node(at: index) { record(node) }
            }
        }

        private mutating func record(_ node: FileNodeRecord) {
            guard !node.isDirectory else { return }
            if node.linkCount > 1, let identity = node.fileIdentity { record(identity) }
            if let clone = node.cloneIdentity { record(clone) }
        }

        private mutating func record(_ hardLink: FileIdentity) {
            if changedHardLinks.insert(hardLink).inserted { unresolvedHardLinks.insert(hardLink) }
        }

        private mutating func record(_ clone: CloneIdentity) {
            if changedClones.insert(clone).inserted { unresolvedClones.insert(clone) }
        }

        mutating func takeUnresolved() -> (hardLinks: Set<FileIdentity>, clones: Set<CloneIdentity>) {
            defer { (unresolvedHardLinks, unresolvedClones) = ([], []) }
            return (unresolvedHardLinks, unresolvedClones)
        }

        /// A path may be hidden in a summarized folder, where a file that had one path
        /// left no trace. Its size would then count twice.
        func checkAllPathsAreKnown(
            in updated: FileTreeStore,
            replacing previous: FileTreeStore,
            cancellation: ParallelCancellation
        ) throws {
            let identities = changedHardLinks
            guard !identities.isEmpty else { return }
            func missingPathCounts(in store: FileTreeStore) throws -> [FileIdentity: Int] {
                var files: [FileIdentity: SharedAllocationOwnerAccumulator.HardLinkPaths] = [:]
                for index in try store.nodeIndices(cancellation: cancellation, where: { node in
                    !node.pointee.isDirectory && node.pointee.linkCount > 1
                        && node.pointee.unduplicatedAllocatedSize > 0
                        && node.pointee.fileIdentity.map(identities.contains) == true
                }) {
                    guard let node = store.node(at: index), let identity = node.fileIdentity else { continue }
                    files[identity, default: .init(linkCount: 0)]
                        .add(.init(linkCount: node.linkCount, knownPathCount: 1))
                }
                for summary in store.summarizedAllocations.values {
                    for (identity, paths) in summary.claims.summarizedHardLinks where identities.contains(identity) {
                        files[identity, default: .init(linkCount: 0)].add(paths)
                    }
                }
                return files.mapValues(\.missingPathCount)
            }
            let missingBefore = try missingPathCounts(in: previous)
            for (identity, count) in try missingPathCounts(in: updated) where count > max(missingBefore[identity] ?? 0, 0) {
                throw FullScanRequired(reason: .sharedAllocationTopologyChanged)
            }
        }
    }

    /// Folders with another path to a changed file, including those that hide it.
    private func foldersSharing(_ files: inout SharedFiles) throws -> Set<FileTreeNodeIndex> {
        let (hardLinks, clones) = files.takeUnresolved()
        guard !hardLinks.isEmpty || !clones.isEmpty else { return [] }
        let paths = try tree.nodeIndices(cancellation: cancellation) { node in
            guard !node.pointee.isDirectory else { return false }
            // A file with one path so far can have gained another.
            return (!hardLinks.isEmpty && node.pointee.fileIdentity.map(hardLinks.contains) == true)
                || node.pointee.cloneIdentity.map(clones.contains) == true
        }
        var folders = Set(paths.compactMap { tree.parentIndex(of: $0) })
        for (id, summary) in tree.summarizedAllocations
        where hardLinks.contains(where: { summary.claims.summarizedHardLinks[$0] != nil }) {
            if let index = tree.nodeIndex(id: id) { folders.insert(index) }
        }
        return folders
    }

    // MARK: - Warnings

    /// Keeps the warnings about everything that was not read again.
    private func warnings(after states: [FileTreeNodeIndex: FolderState]) -> [ScanWarning] {
        var keptChildren: [FileTreeNodeIndex: Set<FileTreeNodeIndex>] = [:]
        for case (let index, .current(.listing(_, let children), _, _)) in states {
            keptChildren[index] = Set(children.compactMap { child in
                if case .existing(let index) = child { return index }
                return nil
            })
        }
        /// Whether the folders above took over their old entry for this path.
        func isKept(_ path: String) -> Bool {
            var path = path
            while path != target.id, path != "/" {
                let index = tree.nodeIndex(id: path)
                path = Self.parentPath(of: path)
                guard let parent = tree.nodeIndex(id: path), states[parent] != nil else { continue }
                guard let index, keptChildren[parent]?.contains(index) == true else { return false }
            }
            return true
        }
        var warnings = baseline.scanWarnings.filter { warning in
            warning.path != target.id
                && tree.nodeIndex(id: warning.path).map { states[$0] == nil } != false
                && isKept(warning.path)
        }
        for case (let index, .current(_, let current, _)) in states where !current.isEmpty {
            if let folder = tree.node(at: index), isKept(folder.id) { warnings += current }
        }
        return warnings
    }
}
