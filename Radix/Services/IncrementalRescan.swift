import Foundation

/// Brings a scan up to date by reading only the folders that changed since. Whenever
/// the result could differ from that of a full scan, it asks for one instead.
nonisolated struct IncrementalRescan: Sendable {
    typealias OpenFileProvider = @Sendable (ParallelCancellation) throws -> Set<String>

    enum Outcome: Sendable {
        case unchanged
        case updated(FileTreeStore, warnings: [ScanWarning])
        case needsFullScan(IncrementalRescanFallbackReason, diagnostic: String? = nil)
    }

    struct Progress: Sendable {
        var path = ""
        var filesRead = 0
        var foldersRead = 0
        /// Updating the tree of a whole disk takes about as long as reading its changed folders.
        var fraction = 0.0
        var isUpdatingTree = false
    }

    fileprivate enum FolderState: Sendable {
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
    let options: ScanOptions
    let filesOpenForWriting: OpenFileProvider
    let reportProgress: @Sendable (Progress) -> Void

    private let tree: FileTreeStore
    private let target: ScanTarget
    /// Where the target really is. `/tmp` leads to `/private/tmp`, for one.
    private let physicalTargetPath: String
    private let exclusionMatcher: ScanExclusionMatcher
    private let boundaryPolicy: ScanEngine.ScanVolumeBoundaryPolicy
    private let mountPaths: Set<String>
    private let cancellation = ParallelCancellation()

    init(
        engine: ScanEngine,
        baseline: ScanSnapshot,
        options: ScanOptions,
        filesOpenForWriting: @escaping OpenFileProvider = UnloggedFileChanges.filesOpenForWriting,
        reportProgress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) throws {
        self.engine = engine
        self.baseline = baseline
        self.filesOpenForWriting = filesOpenForWriting
        self.reportProgress = reportProgress
        tree = try baseline.treeStore.materialized { try Task.checkCancellation() }
        target = baseline.target
        physicalTargetPath = Self.physicalPath(of: baseline.target.id) ?? baseline.target.id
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

    /// Reads the folders that changed since the last scan.
    func run(history: FileSystemEventHistory, relistingDirectoryPaths: [String]) async throws -> Outcome {
        try await outcome {
            for _ in 0..<2 {
                if let outcome = try await update(
                    history: history, relistingDirectoryPaths: relistingDirectoryPaths
                ) { return outcome }
            }
            return nil
        }
    }

    /// Puts a new scan of one folder in the tree. Of the others, it reads only those with
    /// another copy of a file that changed in this one.
    func replaceFolder(
        _ index: FileTreeNodeIndex, with contents: FileTreeStore, warnings: [ScanWarning]
    ) async throws -> Outcome {
        try await outcome {
            var sharedFiles = SharedFiles(looksUpCloneSources: true)
            let state = FolderState.current(.subtree(contents), warnings: warnings)
            try sharedFiles.record(state, replacing: index, in: tree, cancellation: cancellation)
            var sharing: [FileTreeNodeIndex: Bool] = [:]
            for folder in try foldersSharing(&sharedFiles) { sharing[folder] = false }
            return try await update(reading: sharing, states: [index: state], sharedFiles: &sharedFiles)
        }
    }

    func folder(at path: String) -> FileTreeNodeIndex? {
        tree.nodeIndex(id: path).flatMap { isFolder($0) ? $0 : nil }
    }

    private func outcome(of body: () async throws -> Outcome?) async throws -> Outcome {
        try await withTaskCancellationHandler {
            do {
                return try await body()
                    ?? .needsFullScan(.changedSubtreeUnavailable, diagnostic: "Folders moved while they were read.")
            } catch let error as FullScanRequired {
                return .needsFullScan(error.reason, diagnostic: error.diagnostic)
            } catch let error as FileTreeNodeIDTable.DuplicateID {
                return .needsFullScan(.treeUpdateFailed, diagnostic: String(describing: error))
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// `nil` when a folder was gone for a moment, so that it has to start over.
    private func update(
        history: FileSystemEventHistory,
        relistingDirectoryPaths: [String]
    ) async throws -> Outcome? {
        let checkpoint = history.since
        var sharedFiles = SharedFiles()
        var pending = try changedFolders(events: history.events, since: checkpoint, sharedFiles: &sharedFiles)
        let relistedPaths = relistingDirectoryPaths.filter {
            $0 == target.id || FilePathContainment.remainder(of: $0, below: target.id) != nil
                && !isExcluded($0, isFolder: true)
        }
        for path in try relistedPaths + foldersOfUnloggedChanges(since: checkpoint) {
            let index = folder(atOrAbove: path)
            pending[index] = pending[index] ?? false
        }
        for index in unreadableFoldersNowReadable() { pending[index] = pending[index] ?? false }
        for index in try foldersSharing(&sharedFiles) { pending[index] = pending[index] ?? false }
        guard !pending.isEmpty else {
            try sharedFiles.checkAllPathsAreKnown(in: tree, replacing: tree, cancellation: cancellation)
            return .unchanged
        }
        return try await update(reading: pending, sharedFiles: &sharedFiles)
    }

    private func update(
        reading folders: [FileTreeNodeIndex: Bool],
        states knownStates: [FileTreeNodeIndex: FolderState] = [:],
        sharedFiles: inout SharedFiles
    ) async throws -> Outcome? {
        var pending = folders
        var states = knownStates
        var roundCount = 0, itemCount = 0
        var progress = Progress()
        while true {
            pending = pending.filter {
                states[$0.key] == nil && !isInsideRescannedFolder($0.key, pending: pending, states: states)
            }
            guard !pending.isEmpty else { break }
            roundCount += 1
            itemCount += try self.itemCount(of: pending)
            guard roundCount <= Self.maximumRoundCount, itemCount < workLimit else {
                throw FullScanRequired(reason: .incrementalWorkTooBroad)
            }
            let refreshed = try await refresh(pending, completedCount: states.count, progress: &progress)
            pending = [:]
            for (index, state) in refreshed {
                states[index] = state
                try sharedFiles.record(state, replacing: index, in: tree, cancellation: cancellation)
                switch state {
                case .missing, .otherVolume:
                    // A disk that was mounted since covers what the tree shows here.
                    if case .otherVolume = state, isKnownBoundary(index) { continue }
                    // The parent's listing decides what became of it.
                    if let parent = tree.parentIndex(of: index) { pending[parent] = false }
                case .current(_, _, let changedFolders):
                    for folder in changedFolders { pending[folder] = false }
                }
            }
            for index in try foldersSharing(&sharedFiles) { pending[index] = false }
        }

        var updates: [FileTreeNodeIndex: FileTreeFolderUpdate] = [:]
        for case (let index, .current(let update, _, _)) in states {
            updates[index] = update
            guard case .listing(_, let children) = update else { continue }
            for case .existing(let child) in children {
                switch states[child] {
                case .missing, .otherVolume: return nil
                case .current, nil: continue
                }
            }
        }
        progress.isUpdatingTree = true
        let updated = try tree.applying(updates, cancellation: cancellation) { fraction in
            progress.fraction = 0.5 + fraction * 0.5
            reportProgress(progress)
        }
        try sharedFiles.checkAllPathsAreKnown(in: updated, replacing: tree, cancellation: cancellation)
        return .updated(updated, warnings: warnings(after: states))
    }

    // MARK: - Finding changed folders

    /// Folders to read again. The value tells whether to read everything below, too.
    private func changedFolders(
        events: [FileSystemEventRecord],
        since checkpoint: ScanIncrementalCheckpoint,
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
                   FilePathContainment.remainder(of: path, below: target.id) != nil,
                   !isExcluded(path, isFolder: false) {
                    let index = folder(atOrAbove: Self.parentPath(of: path))
                    folders[index] = folders[index] ?? false
                }
            }
            if target.id == "/", FilePathContainment.remainder(of: event.path, below: Self.dataVolumePath) != nil {
                continue
            }
            guard event.path != target.id else {
                // Changes made under another name are logged elsewhere.
                guard !event.flags.contains(.itemRenamed) else {
                    throw FullScanRequired(reason: .changedScanRoot)
                }
                folders[rootIndex] = folders[rootIndex] ?? false
                continue
            }
            guard FilePathContainment.remainder(of: event.path, below: target.id) != nil else {
                throw FullScanRequired(reason: .eventOutsideTarget)
            }
            // A folder that moved away and back can have changed under its other name.
            let covers = event.flags.isSuperset(of: [.itemRenamed, .itemIsDirectory])
            if let index = tree.nodeIndex(id: event.path), isFolder(index) {
                folders[index] = covers || folders[index] == true
            }
            let parent = Self.parentPath(of: event.path)
            guard !visitedParents.contains(parent) else { continue }
            // Only its name can matter to the folder that an excluded item is in.
            let isFolder = event.flags.contains(.itemIsDirectory)
            if event.flags.isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed]),
               isExcluded(event.path, isFolder: isFolder) { continue }
            visitedParents.insert(parent)
            guard !isExcluded(parent, isFolder: true) else { continue }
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

    private func foldersOfUnloggedChanges(since checkpoint: ScanIncrementalCheckpoint) throws -> [String] {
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
                && node.lastModified.map { $0 > recent } == true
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

    private func isExcluded(_ path: String, isFolder: Bool) -> Bool {
        exclusionMatcher.excludesKnownNormalizedPathOrAncestor(
            path, below: target.id, isDirectory: isFolder, includeHiddenFiles: options.includeHiddenFiles
        )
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
        guard target.id == "/" else {
            guard physicalTargetPath != target.id,
                  let relativePath = FilePathContainment.remainder(of: path, below: physicalTargetPath) else {
                return path
            }
            return target.id + "/" + relativePath
        }
        guard let relativePath = FilePathContainment.remainder(of: path, below: Self.dataVolumePath) else {
            return path
        }
        return TrashSafetyPolicy.startupVolumePath(forDataVolumePath: String(relativePath)) ?? path
    }

    private static func physicalPath(of path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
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
        completedCount: Int,
        progress: inout Progress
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
                progress.include(state, at: path)
                // Folders found along the way add to the total, but the bar never moves back.
                progress.fraction = max(
                    progress.fraction,
                    Double(completedCount + states.count) / Double(completedCount + folders.count) * 0.5
                )
                reportProgress(progress)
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
                children.append(.node(engine.makeFileNode(url: entry.url, metadata: metadata).sharingPath(ofParent: folder.id)))
                continue
            }
            if let error = boundaryPolicy.descentBoundaryError(
                for: entry.url,
                childDeviceID: metadata.fileIdentity?.fileSystemDeviceID,
                isMountPoint: metadata.isMountPoint
            ) {
                children.append(.node(engine.makeFileNode(url: entry.url, metadata: metadata).sharingPath(ofParent: folder.id)))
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
                children.append(.node(engine.makeFileNode(url: entry.url, metadata: metadata).sharingPath(ofParent: folder.id)))
            } else {
                guard let contents = try await rescannedSnapshot(of: entry.url) else { continue }
                children.append(.subtree(contents.treeStore))
                warnings += contents.scanWarnings
            }
        }
        let metadata = listing.directoryMetadata
        let record = FileNodeRecord.directory(
            id: folder.id,
            url: folder.explicitURL,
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
        // Only a cancelled scan ends without a result.
        throw CancellationError()
    }

    // MARK: - Hard links and clones

    /// Changed files that share storage with others. An event names one path of a
    /// hard-linked file, though the change shows at each. Clones keep their own sizes,
    /// but whether one still has a counterpart depends on the others.
    private struct SharedFiles {
        /// Needed without the log, which names the source of each clone.
        var looksUpCloneSources = false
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
                try recordFiles(under: index, in: tree, missingFrom: store, cancellation: cancellation)
                try recordFiles(in: store, missingFrom: tree, cancellation: cancellation)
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
                        if !Self.isSameFile(previous, node) {
                            record(previous)
                            record(node)
                        }
                    }
                }
                previousFiles.values.forEach { record($0) }
            }
        }

        private static func isSameFile(_ first: FileNodeRecord, _ second: FileNodeRecord) -> Bool {
            first.fileIdentity == second.fileIdentity
                && first.linkCount == second.linkCount
                && first.cloneIdentity == second.cloneIdentity
                && first.unduplicatedAllocatedSize == second.unduplicatedAllocatedSize
                && first.logicalSize == second.logicalSize
                && first.lastModified == second.lastModified
                && first.isSelfAccessible == second.isSelfAccessible
        }

        private mutating func recordFiles(
            in store: FileTreeStore,
            missingFrom other: FileTreeStore? = nil,
            cancellation: ParallelCancellation
        ) throws {
            guard let root = store.nodeIndex(id: store.rootID) else { return }
            try recordFiles(under: root, in: store, missingFrom: other, cancellation: cancellation)
        }

        private mutating func recordFiles(
            under root: FileTreeNodeIndex,
            in store: FileTreeStore,
            missingFrom other: FileTreeStore? = nil,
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
                    !node.pointee.isDirectory && (node.pointee.linkCount > 1 || node.cloneIdentity != nil)
                }
                guard isShared == true, let node = store.node(at: index) else { continue }
                if let known = other?.node(id: node.id), Self.isSameFile(known, node) { continue }
                record(node)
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
                        && node.fileIdentity.map { identities.contains($0.comparable) } == true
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
        let identities = hardLinks.union(clones.map { FileIdentity(device: $0.device, inode: $0.cloneID) })
        let identityFilter = FileIdentityFilter(identities)
        let paths = try tree.nodeIndices(cancellation: cancellation) { node in
            guard !node.pointee.isDirectory else { return false }
            // A file with one path so far can have gained another.
            return identityFilter.mayContainIdentity(of: node)
                    && node.fileIdentity.map { identities.contains($0.comparable) } == true
                || node.cloneIdentity.map(clones.contains) == true
        }
        var folders = Set(paths.compactMap { tree.parentIndex(of: $0) })
        for (id, summary) in tree.summarizedAllocations
        where summary.claims.summarizedHardLinks.keys.contains(where: { identities.contains($0.comparable) }) {
            if let index = tree.nodeIndex(id: id) { folders.insert(index) }
        }
        if files.looksUpCloneSources { folders.formUnion(foldersHidingSources(of: clones, in: &files)) }
        return folders
    }

    /// Packages and summaries with a file that was cloned for the first time. They have no
    /// trace of it yet, so its size would count twice.
    private func foldersHidingSources(
        of clones: Set<CloneIdentity>, in files: inout SharedFiles
    ) -> Set<FileTreeNodeIndex> {
        var clones = clones
        for summary in tree.summarizedAllocations.values where !clones.isEmpty {
            clones.subtract(summary.claims.cloneIdentities)
        }
        guard !clones.isEmpty, let volume = VolumeFiles(target: target) else { return [] }
        var folders = Set<FileTreeNodeIndex>()
        for clone in clones {
            guard let source = volume.path(ofFile: clone.cloneID) else { continue }
            let path = scanPath(for: source)
            if FilePathContainment.remainder(of: path, below: target.id) != nil, !isExcluded(path, isFolder: false) {
                let folder = folder(atOrAbove: Self.parentPath(of: path))
                if isOpaque(folder) {
                    folders.insert(folder)
                    continue
                }
            }
            // Another of its paths may be the hidden one.
            if volume.linkCount(ofFileAt: source) > 1 {
                let identity = volume.identity(ofFile: clone.cloneID)
                files.record(identity)
                files.requireTrace(of: identity)
            }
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
        guard stat(path, &status) == 0, statfs(path, &fileSystem) == 0 else { return nil }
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

    func linkCount(ofFileAt path: String) -> Int {
        var status = stat()
        return lstat(path, &status) == 0 ? Int(status.st_nlink) : 0
    }

    /// One of its paths, or `nil` when it no longer exists.
    func path(ofFile fileID: UInt64) -> String? {
        var fileSystemID = fileSystemID
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fsgetpath(&buffer, buffer.count, &fileSystemID, fileID) > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}

nonisolated private extension IncrementalRescan.Progress {
    mutating func include(_ state: IncrementalRescan.FolderState, at path: String) {
        self.path = path
        guard case .current(let update, _, _) = state else { return }
        switch update {
        case .subtree(let contents):
            include(contents)
        case .listing(_, let children):
            foldersRead += 1
            for child in children {
                switch child {
                case .existing: continue
                case .node(let node): if !node.isDirectory { filesRead += 1 }
                case .subtree(let contents): include(contents)
                }
            }
        }
    }

    private mutating func include(_ contents: FileTreeStore) {
        filesRead += contents.aggregateStats.fileCount
        foldersRead += contents.aggregateStats.directoryCount
    }
}
