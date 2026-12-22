import Foundation

/// Brings the scan of a whole disk up to date by reading only the folders that
/// changed since. Whenever the result could differ from that of a full scan, it
/// asks for one instead.
nonisolated struct VolumeRescan: Sendable {
    typealias OpenFileProvider = @Sendable (ParallelCancellation) throws -> Set<String>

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
        /// Another disk is mounted here, which the scan leaves out.
        case otherVolume
    }

    /// Linked files spread over many packages could otherwise lead from one to the next.
    private static let maximumRoundCount = 10

    private struct FullScanRequired: Error {
        let reason: IncrementalRescanFallbackReason
        var diagnostic: String?
    }

    private static let dataVolumePath = "/System/Volumes/Data"
    private static let serviceFolders = ["/private/var", "/Library", "/usr/local/var", "/opt/homebrew/var"]
    /// Files written this long before the last scan may still be open and growing.
    private static let recentWriteInterval: TimeInterval = 24 * 60 * 60

    let engine: ScanEngine
    let baseline: ScanSnapshot
    let checkpoint: ScanIncrementalCheckpoint
    let options: ScanOptions
    let filesOpenForWriting: OpenFileProvider
    let reportProgress: @Sendable (Progress) -> Void

    private let tree: FileTreeStore
    private let target: ScanTarget
    private let exclusionMatcher: ScanExclusionMatcher
    private let boundaryPolicy: ScanEngine.ScanVolumeBoundaryPolicy
    private let mountPaths: Set<String>
    private let cancellation = ParallelCancellation()

    init(
        engine: ScanEngine,
        baseline: ScanSnapshot,
        checkpoint: ScanIncrementalCheckpoint,
        options: ScanOptions,
        filesOpenForWriting: @escaping OpenFileProvider,
        reportProgress: @escaping @Sendable (Progress) -> Void
    ) {
        self.engine = engine
        self.baseline = baseline
        self.checkpoint = checkpoint
        self.filesOpenForWriting = filesOpenForWriting
        self.reportProgress = reportProgress
        tree = baseline.treeStore
        target = baseline.target
        boundaryPolicy = ScanEngine.volumeBoundaryPolicy(
            for: baseline.target, rootIdentity: baseline.root.fileIdentity
        )
        mountPaths = Set(ScanEngine.defaultMountedFileSystems().map(\.mountPath))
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
        var sharedFiles = SharedFiles()
        var pending = try changedFolders(events: events, sharedFiles: &sharedFiles)
        for path in try relistingDirectoryPaths + foldersOfUnloggedChanges() {
            let index = folder(atOrAbove: path)
            pending[index] = pending[index] ?? false
        }
        for index in unreadableFoldersNowReadable() { pending[index] = pending[index] ?? false }
        for index in try foldersSharing(&sharedFiles) { pending[index] = pending[index] ?? false }
        guard !pending.isEmpty else {
            try sharedFiles.checkAllPathsAreKnown(in: tree, replacing: tree, cancellation: cancellation)
            return .unchanged
        }

        var states: [FileTreeNodeIndex: FolderState] = [:]
        var updated = tree
        // Folders that were gone when they were read, and whether to read everything below.
        var hiddenFolders: [FileTreeNodeIndex: Bool] = [:]
        var roundCount = 0, itemCount = 0
        while !pending.isEmpty {
            pending = pending.filter { !isInsideRescannedFolder($0.key, pending: pending, states: states) }
            roundCount += 1
            itemCount += try self.itemCount(of: pending)
            guard roundCount <= Self.maximumRoundCount, itemCount < workLimit else {
                throw FullScanRequired(reason: .incrementalWorkTooBroad)
            }
            let requested = pending
            let refreshed = try await refresh(requested, completedCount: states.count)
            pending = [:]
            var newlyHidden: [FileTreeNodeIndex: Set<FileTreeNodeIndex>] = [:]
            for (index, state) in refreshed {
                states[index] = state
                try sharedFiles.record(state, replacing: index, in: tree, cancellation: cancellation)
                switch state {
                case .missing, .otherVolume:
                    // A disk that was mounted since covers what the tree shows here.
                    if case .otherVolume = state, isKnownBoundary(index) { continue }
                    states[index] = nil
                    hiddenFolders[index] = requested[index] == true
                    if let parent = tree.parentIndex(of: index) { newlyHidden[parent, default: []].insert(index) }
                case .current(let update, _, let changedFolders):
                    for folder in changedFolders { pending[folder] = false }
                    guard !hiddenFolders.isEmpty, case .listing(_, let children) = update else { continue }
                    for case .existing(let child) in children {
                        // It is back, and what led to it still applies.
                        if let includesContents = hiddenFolders.removeValue(forKey: child) {
                            pending[child] = includesContents
                        }
                    }
                }
            }
            // The parent's listing decides what became of a hidden folder, unless it came too early.
            // One that is hidden itself leads back here if it returns.
            for (parent, folders) in newlyHidden where hiddenFolders[parent] == nil {
                if case .current(.listing(_, let children), _, _) = states[parent],
                   shows(children, anyOf: folders) { states[parent] = nil }
                pending[parent] = pending[parent] ?? false
            }
            for index in try foldersSharing(&sharedFiles) { pending[index] = pending[index] ?? false }
            // What was read with everything below must not hold back the update.
            pending = pending.filter {
                states[$0.key] == nil && !isInsideRescannedFolder($0.key, pending: [:], states: states)
            }
            guard pending.isEmpty else { continue }

            reportProgress(.updatingTree)
            var updates: [FileTreeNodeIndex: FileTreeFolderUpdate] = [:]
            for case (let index, .current(let update, _, _)) in states { updates[index] = update }
            updated = try tree.applying(updates, cancellation: cancellation)
            for index in foldersToSummarize(in: updated, after: states)
            where !isInsideRescannedFolder(index, pending: [:], states: states) { pending[index] = true }
        }

        try sharedFiles.checkAllPathsAreKnown(in: updated, replacing: tree, cancellation: cancellation)
        return .updated(updated, warnings: warnings(after: states))
    }

    private func shows(_ children: [FileTreeFolderUpdate.Child], anyOf folders: Set<FileTreeNodeIndex>) -> Bool {
        let paths = Set(folders.compactMap { tree.node(at: $0)?.id })
        return children.contains { child in
            switch child {
            case .existing(let index): folders.contains(index)
            case .subtree(let store): paths.contains(store.rootID)
            case .node(let node): paths.contains(node.id)
            }
        }
    }

    // MARK: - Finding changed folders

    /// Folders to read again. The value tells whether to read everything below, too.
    private func changedFolders(
        events: [FileSystemEventRecord],
        sharedFiles: inout SharedFiles
    ) throws -> [FileTreeNodeIndex: Bool] {
        let volume = VolumeFiles(target: target)
        var folders: [FileTreeNodeIndex: Bool] = [:]
        var visitedParents = Set<String>()
        var linkedFileFlags: [UInt64: FileSystemEventFlags] = [:]
        for (offset, event) in events.enumerated() {
            if offset.isMultiple(of: 1_024) { try cancellation.check() }
            if let reason = event.flags.historyFallbackReason { throw FullScanRequired(reason: reason) }
            // The path may be excluded or gone by now, while the file has others.
            if event.flags.concernsLinkedFile {
                guard let fileID = event.fileID, let volume else {
                    throw FullScanRequired(reason: .sharedAllocationTopologyChanged)
                }
                sharedFiles.record(volume.identity(ofFile: fileID))
                linkedFileFlags[fileID, default: []].formUnion(event.flags)
                if let path = volume.path(ofFile: fileID).map(scanPath(for:)),
                   FilePathContainment.remainder(of: path, below: target.id) != nil {
                    let index = folder(atOrAbove: Self.parentPath(of: path))
                    folders[index] = folders[index] ?? false
                }
            }
            if target.id == "/", FilePathContainment.remainder(of: event.path, below: Self.dataVolumePath) != nil {
                continue
            }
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
        // macOS doesn't log the path of a file that gained a link, so later changes through
        // the new one lead nowhere if the tree has no trace of the file.
        if let volume {
            for (fileID, flags) in linkedFileFlags
            where flags.isSuperset(of: [.itemIsHardLink, .itemCreated])
                && volume.mayHaveOtherPaths(fileID, olderThan: checkpoint.capturedAt) {
                sharedFiles.requireTrace(of: volume.identity(ofFile: fileID))
            }
        }
        return folders
    }

    /// Granting access leaves no trace in the log.
    private func unreadableFoldersNowReadable() -> [FileTreeNodeIndex] {
        baseline.scanWarnings.compactMap { warning in
            var status = stat()
            guard warning.affectsCoverage, !isOtherVolume(warning.path), lstat(warning.path, &status) == 0 else {
                return nil
            }
            if status.st_mode & S_IFMT == S_IFDIR {
                let descriptor = open(warning.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { return nil }
                close(descriptor)
            }
            // It may be hidden in a package or summary.
            return folder(atOrAbove: warning.path)
        }
    }

    /// Folders that grew into what a full scan shows as a single item.
    private func foldersToSummarize(
        in updated: FileTreeStore,
        after states: [FileTreeNodeIndex: FolderState]
    ) -> [FileTreeNodeIndex] {
        guard options.autoSummarizeDirectories else { return [] }
        var visited = Set<FileTreeNodeIndex>()
        var folders: [FileTreeNodeIndex] = []
        for index in states.keys {
            var cursor: FileTreeNodeIndex? = index
            while let index = cursor, visited.insert(index).inserted {
                cursor = tree.parentIndex(of: index)
                if case .current(.subtree, _, _) = states[index] { continue }
                guard cursor != nil, let id = tree.node(at: index)?.id, let current = updated.nodeIndex(id: id),
                      case let eligibility = ScanEngine.autoSummaryEligibility(
                          current, in: updated, scanTarget: target, options: options
                      ), eligibility != .none,
                      // The last full scan decided against it if it qualified the same way.
                      eligibility.rawValue > ScanEngine.autoSummaryEligibility(
                          index, in: tree, scanTarget: target, options: options
                      ).rawValue else { continue }
                folders.append(index)
            }
        }
        return folders
    }

    private func foldersOfUnloggedChanges() throws -> [String] {
        let openPaths = try filesOpenForWriting(cancellation)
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
        // Processes of other users don't reveal their open files. Those that run all the
        // time keep them in these folders.
        if target.id == "/" {
            var stack = Self.serviceFolders.compactMap(tree.nodeIndex(id:))
            while let index = stack.popLast() {
                try cancellation.check()
                let children = tree.childIndices(of: index)
                stack += children
                guard children.isEmpty, let node = tree.node(at: index) else { continue }
                if node.isAutoSummarized { changedFolders.insert(node.id) } else { candidates.append(index) }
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
        pending: [FileTreeNodeIndex: Bool],
        states: [FileTreeNodeIndex: FolderState]
    ) -> Bool {
        var cursor = tree.parentIndex(of: index)
        while let ancestor = cursor {
            if pending[ancestor] == true { return true }
            if case .current(.subtree, _, _) = states[ancestor] { return true }
            cursor = tree.parentIndex(of: ancestor)
        }
        return false
    }

    private var workLimit: Int { max(tree.nodeCount / 2, 32) }

    private func itemCount(of folders: [FileTreeNodeIndex: Bool]) throws -> Int {
        var itemCount = 0
        for (index, includesContents) in folders {
            try cancellation.check()
            if includesContents, let id = tree.node(at: index)?.id {
                itemCount += tree.subtreeNodeCount(rootedAt: id, upTo: workLimit)
            } else {
                itemCount += tree.childIndices(of: index).count + 1
            }
            guard itemCount < workLimit else { break }
        }
        return itemCount
    }

    private func scanPath(for path: String) -> String {
        guard target.id == "/",
              let relativePath = FilePathContainment.remainder(of: path, below: Self.dataVolumePath) else {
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
                    if isOtherVolume(node.id) {
                        return (index, node.id, .otherVolume)
                    }
                    return (index, node.id, try await state(
                        of: node,
                        includingContents: includesContents || isOpaque(index)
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

    private func isOtherVolume(_ path: String) -> Bool {
        var status = stat()
        return path != target.id && lstat(path, &status) == 0 && boundaryPolicy.shouldStopDescent(
            childDeviceID: FileIdentity(fileSystemStatus: status).fileSystemDeviceID,
            isMountPoint: mountPaths.contains(path)
        )
    }

    /// Whether the last scan stopped at this folder for being on another volume.
    private func isKnownBoundary(_ index: FileTreeNodeIndex) -> Bool {
        guard let node = tree.node(at: index) else { return false }
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(EXDEV))
        let message = ScanWarningFactory.makeWarning(for: node.url, error: error).message
        return baseline.scanWarnings.contains { $0.path == node.id && $0.message == message }
    }

    private func state(
        of folder: FileNodeRecord,
        includingContents: Bool
    ) async throws -> FolderState {
        var status = stat()
        guard lstat(folder.id, &status) == 0 else {
            guard errno == ENOENT || errno == ENOTDIR else {
                throw FullScanRequired(reason: .directoryRelistFailed, diagnostic: "lstat: \(errno)")
            }
            guard folder.id != target.id else { throw FullScanRequired(reason: .targetIdentityUnavailable) }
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
            if let error = boundaryPolicy.descentBoundaryError(
                for: entry.url,
                childDeviceID: metadata.fileIdentity?.fileSystemDeviceID,
                isMountPoint: metadata.isMountPoint
            ) {
                children.append(.node(engine.makeFileNode(url: entry.url, metadata: metadata)))
                warnings.append(ScanWarningFactory.makeWarning(for: entry.url, error: error))
            } else if let index = tree.nodeIndex(id: entry.url.path), let known = tree.node(at: index),
               known.isDirectory, !known.isSymbolicLink,
               known.isPackage == metadata.isPackage,
               known.isSelfAccessible == metadata.isReadable,
               let identity = metadata.fileIdentity, known.fileIdentity == identity {
                children.append(.existing(index))
                if let modified = metadata.lastModified, modified > known.lastModified ?? .distantPast {
                    changedFolders.append(index)
                }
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
            // A full scan shows the date of the firmlink rather than that of its target.
            lastModified: target.id == "/" && TrashSafetyPolicy.isFirmlink(folder.id)
                ? folder.lastModified : metadata.lastModified,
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

    private static func isGone(_ path: String) -> Bool {
        var status = stat()
        return lstat(path, &status) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    /// `nil` when the folder is gone. Temporary ones come and go at any time.
    private func rescannedSnapshot(of url: URL) async throws -> ScanSnapshot? {
        // It would show the date of the firmlink's target, unlike a full scan. These folders
        // hold most of the disk anyway.
        guard target.id != "/" || !TrashSafetyPolicy.isFirmlink(url.path) else {
            throw FullScanRequired(reason: .incrementalWorkTooBroad)
        }
        do {
            for try await event in engine.scan(
                target: ScanTarget(scannedFolder: url, kind: .folder),
                options: ScanEngine.subtreeScanOptions(options, at: url, scanTarget: target),
                preservingBehaviorOf: target,
                materialization: .init(preserving: baseline)
            ) {
                // One that vanished while it was read looks empty.
                if case .finished(let snapshot) = event { return Self.isGone(url.path) ? nil : snapshot }
            }
        } catch let error where !(error is CancellationError) {
            if Self.isGone(url.path) { return nil }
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
        private var filesNeedingTrace = Set<FileIdentity>()

        mutating func record(
            _ state: FolderState,
            replacing index: FileTreeNodeIndex,
            in tree: FileTreeStore,
            cancellation: ParallelCancellation
        ) throws {
            guard case .current(let update, _, _) = state else { return }
            switch update {
            case .subtree(let store):
                try recordFiles(under: index, in: tree, cancellation: cancellation)
                try recordFiles(in: store, cancellation: cancellation)
            case .listing(_, let children):
                var keptFolders = Set<FileTreeNodeIndex>()
                var previousFiles: [String: FileNodeRecord] = [:]
                for child in children {
                    if case .existing(let child) = child { keptFolders.insert(child) }
                }
                for child in tree.childIndices(of: index) where !keptFolders.contains(child) {
                    guard let node = tree.node(at: child) else { continue }
                    if node.isDirectory { try recordFiles(under: child, in: tree, cancellation: cancellation) } else { previousFiles[node.id] = node }
                }
                for child in children {
                    switch child {
                    case .existing: continue
                    case .subtree(let store): try recordFiles(in: store, cancellation: cancellation)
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
                            || previous.lastModified != node.lastModified
                            || previous.isSelfAccessible != node.isSelfAccessible {
                            record(previous)
                            record(node)
                        }
                    }
                }
                previousFiles.values.forEach { record($0) }
            }
        }

        private mutating func recordFiles(in store: FileTreeStore, cancellation: ParallelCancellation) throws {
            guard let root = store.nodeIndex(id: store.rootID) else { return }
            try recordFiles(under: root, in: store, cancellation: cancellation)
        }

        private mutating func recordFiles(
            under root: FileTreeNodeIndex,
            in store: FileTreeStore,
            cancellation: ParallelCancellation
        ) throws {
            var stack = [root]
            while let index = stack.popLast() {
                try cancellation.check()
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

        /// Asks for a full scan unless either tree shows the file.
        mutating func requireTrace(of file: FileIdentity) {
            filesNeedingTrace.insert(file)
        }

        mutating func record(_ hardLink: FileIdentity) {
            let hardLink = hardLink.comparable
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
                        && node.pointee.fileIdentity.map { identities.contains($0.comparable) } == true
                }) {
                    guard let node = store.node(at: index), let identity = node.fileIdentity?.comparable else { continue }
                    files[identity, default: .init(linkCount: 0)]
                        .add(.init(linkCount: node.linkCount, knownPathCount: 1))
                }
                for summary in store.summarizedAllocations.values {
                    for (identity, paths) in summary.claims.summarizedHardLinks
                    where identities.contains(identity.comparable) {
                        files[identity.comparable, default: .init(linkCount: 0)].add(paths)
                    }
                }
                return files.mapValues(\.missingPathCount)
            }
            let missingBefore = try missingPathCounts(in: previous)
            let missingAfter = try missingPathCounts(in: updated)
            guard filesNeedingTrace.allSatisfy({ missingBefore[$0] != nil || missingAfter[$0] != nil }) else {
                throw FullScanRequired(reason: .sharedAllocationTopologyChanged)
            }
            for (identity, count) in missingAfter where count > max(missingBefore[identity] ?? 0, 0) {
                throw FullScanRequired(reason: .sharedAllocationTopologyChanged)
            }
        }
    }

    /// Folders with another path to a changed file, including those that hide it.
    private func foldersSharing(_ files: inout SharedFiles) throws -> Set<FileTreeNodeIndex> {
        let (hardLinks, clones) = files.takeUnresolved()
        guard !hardLinks.isEmpty || !clones.isEmpty else { return [] }
        // A file starts out with its own number as clone ID, so its first clone leads to it.
        // Later ones are found by number, because the log names the source of each clone.
        let files = hardLinks.union(clones.map { FileIdentity(device: $0.device, inode: $0.cloneID) })
        let paths = try tree.nodeIndices(cancellation: cancellation) { node in
            guard !node.pointee.isDirectory else { return false }
            // A file with one path so far can have gained another.
            return node.pointee.fileIdentity.map { files.contains($0.comparable) } == true
                || node.pointee.cloneIdentity.map(clones.contains) == true
        }
        var folders = Set(paths.compactMap { tree.parentIndex(of: $0) })
        for (id, summary) in tree.summarizedAllocations
        where summary.claims.summarizedHardLinks.keys.contains(where: { hardLinks.contains($0.comparable) }) {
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
            guard isKept(warning.path) else { return false }
            guard let index = tree.nodeIndex(id: warning.path), let state = states[index] else { return true }
            if case .otherVolume = state { return true }
            return false
        }
        for case (let index, .current(_, let current, _)) in states where !current.isEmpty {
            if let folder = tree.node(at: index), isKept(folder.id) { warnings += current }
        }
        return warnings
    }
}

/// Finds files of the scanned volume by their inode number.
private nonisolated struct VolumeFiles {
    private var status = stat()
    private var fileSystemID: fsid_t

    init?(target: ScanTarget) {
        let path = target.id == "/" ? "/System/Volumes/Data" : target.id
        var fileSystem = statfs()
        guard lstat(path, &status) == 0, statfs(path, &fileSystem) == 0 else { return nil }
        fileSystemID = fileSystem.f_fsid
    }

    func identity(ofFile fileID: UInt64) -> FileIdentity {
        FileIdentity(device: UInt64(truncatingIfNeeded: status.st_dev), inode: fileID)
    }

    /// Whether an old file has more paths than the one that can be looked up.
    func mayHaveOtherPaths(_ fileID: UInt64, olderThan date: Date) -> Bool {
        var status = stat()
        guard let path = path(ofFile: fileID) else { return errno != ENOENT && errno != ESTALE }
        guard lstat(path, &status) == 0 else { return true }
        return status.st_mode & S_IFMT == S_IFREG && status.st_nlink > 1
            && TimeInterval(status.st_birthtimespec.tv_sec) < date.timeIntervalSince1970
    }

    /// One of its paths, or `nil` when it no longer exists.
    func path(ofFile fileID: UInt64) -> String? {
        var fileSystemID = fileSystemID
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fsgetpath(&buffer, buffer.count, &fileSystemID, fileID) > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}
