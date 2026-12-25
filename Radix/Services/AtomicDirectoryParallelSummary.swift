import Foundation

nonisolated struct AtomicSummaryRootFallbackRequired: Error {}

nonisolated final class AtomicSummaryAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var allocatedSize: Int64 = 0
    private var logicalSize: Int64 = 0
    private var descendantFileCount = 0
    private var visitedItemCount = 0
    private var isAccessible = true
    private var warnings: [ScanWarning] = []
    private var sharedAllocationAccumulator = SharedAllocationOwnerAccumulator()

    init(seed: AtomicDirectorySummaryPartial? = nil) {
        guard let seed else { return }
        allocatedSize = seed.allocatedSize
        logicalSize = seed.logicalSize
        descendantFileCount = seed.descendantFileCount
        visitedItemCount = seed.visitedItemCount
        isAccessible = seed.isAccessible
        warnings = seed.warnings
        sharedAllocationAccumulator = seed.sharedAllocationAccumulator
    }

    func updateAccessibility(_ readable: Bool) {
        lock.lock()
        isAccessible = isAccessible && readable
        lock.unlock()
    }

    func recordWarning(for url: URL, error: Error) {
        lock.lock()
        isAccessible = false
        warnings.append(ScanWarningFactory.makeWarning(for: url, error: error))
        lock.unlock()
    }

    func merge(_ partial: AtomicDirectorySummaryPartial) {
        lock.lock()
        allocatedSize = ScanIntegerMath.addingClamped(allocatedSize, partial.allocatedSize)
        logicalSize = ScanIntegerMath.addingClamped(logicalSize, partial.logicalSize)
        descendantFileCount = ScanIntegerMath.addingClamped(
            descendantFileCount,
            partial.descendantFileCount
        )
        visitedItemCount = ScanIntegerMath.addingClamped(
            visitedItemCount,
            partial.visitedItemCount
        )
        isAccessible = isAccessible && partial.isAccessible
        warnings.append(contentsOf: partial.warnings)
        sharedAllocationAccumulator.mergeSummaryPartial(partial.sharedAllocationAccumulator)
        lock.unlock()
    }

    func makeSummary() -> AtomicDirectorySummary {
        lock.lock()
        defer { lock.unlock() }
        return AtomicDirectorySummary(
            allocatedSize: allocatedSize,
            logicalSize: logicalSize,
            descendantFileCount: descendantFileCount,
            visitedItemCount: visitedItemCount,
            isAccessible: isAccessible,
            warnings: warnings,
            sharedAllocationAccumulator: sharedAllocationAccumulator
        )
    }
}

nonisolated final class AtomicSummaryProgressReporter {
    typealias VisitHandler = (_ delta: Int, _ currentURL: URL) -> Void

    private let visitHandler: VisitHandler
    private var maximumReportedVisitedItemCount = 0

    init(visitHandler: @escaping VisitHandler) {
        self.visitHandler = visitHandler
    }

    func emit(currentURL: URL, visitedItemCount: Int) {
        let delta = visitedItemCount - maximumReportedVisitedItemCount
        guard delta > 0 else { return }
        maximumReportedVisitedItemCount = visitedItemCount
        visitHandler(delta, currentURL)
    }
}

extension AtomicDirectorySummarizer {
    nonisolated static func processPooledWorkItem(
        _ initialItem: AtomicSummaryWorkItem,
        includeHiddenFiles: Bool,
        exclusionMatcher: ScanExclusionMatcher,
        metadataLoader: ScanMetadataLoader,
        cancellationCheck: @escaping CancellationCheck,
        progressReporter: AtomicSummaryProgressReporter,
        forcesFoundationTraversal: Bool
    ) throws -> AtomicSummaryWorkResult {
        try cancellationCheck()
        var item = initialItem

        if forcesFoundationTraversal {
            return try processFoundationWorkItem(
                item,
                includeHiddenFiles: includeHiddenFiles,
                exclusionMatcher: exclusionMatcher,
                metadataLoader: metadataLoader,
                cancellationCheck: cancellationCheck,
                progressReporter: progressReporter
            )
        }

        var partial = AtomicDirectorySummaryPartial()
        var pendingItems: [AtomicSummaryWorkItem] = []
        if item.nextEntryIndex < item.bufferedEntries.count {
            try stageEntries(
                item.bufferedEntries[item.nextEntryIndex...],
                from: item,
                exclusionMatcher: exclusionMatcher,
                metadataLoader: metadataLoader,
                partial: &partial,
                pendingItems: &pendingItems,
                cancellationCheck: cancellationCheck,
                progressReporter: progressReporter
            )
            item.nextEntryIndex = item.bufferedEntries.count
        }

        var cursor = item.cursor
        if cursor == nil, item.needsCursor {
            do {
                let entryInclusion = nativeEntryInclusion(
                    under: item.url,
                    exclusionMatcher: exclusionMatcher
                )
                cursor = try BulkDirectoryEnumerator.makeCursor(
                    at: item.url,
                    expectedIdentity: item.expectedIdentity,
                    includeHiddenFiles: includeHiddenFiles,
                    loadsPackageMetadata: !item.treatPackagesAsDirectories,
                    metadataLoader: metadataLoader,
                    entryInclusion: entryInclusion,
                    cancellationCheck: cancellationCheck
                )
            } catch {
                try cancellationCheck()
                partial.recordWarning(for: item.url, error: error)
                progressReporter.emit(
                    currentURL: item.url,
                    visitedItemCount: partial.visitedItemCount
                )
                return AtomicSummaryWorkResult(partial: partial, pendingItems: pendingItems)
            }
        }

        do {
            while let batch = try cursor?.nextBatch(cancellationCheck: cancellationCheck) {
                try stageEntries(
                    batch.entries[...],
                    from: item,
                    exclusionMatcher: exclusionMatcher,
                    metadataLoader: metadataLoader,
                    partial: &partial,
                    pendingItems: &pendingItems,
                    cancellationCheck: cancellationCheck,
                    progressReporter: progressReporter,
                    entryInclusionExcludedItemCount: batch.entryInclusionExcludedItemCount
                )
            }
        } catch BulkDirectoryEnumerator.StreamError.unavailable {
            progressReporter.emit(
                currentURL: item.url,
                visitedItemCount: partial.visitedItemCount
            )
            if item.requiresRootRestartOnFallback {
                throw AtomicSummaryRootFallbackRequired()
            }
            return try processFoundationWorkItem(
                item,
                includeHiddenFiles: includeHiddenFiles,
                exclusionMatcher: exclusionMatcher,
                metadataLoader: metadataLoader,
                cancellationCheck: cancellationCheck,
                progressReporter: progressReporter
            )
        } catch {
            try cancellationCheck()
            progressReporter.emit(
                currentURL: item.url,
                visitedItemCount: partial.visitedItemCount
            )
            partial.recordWarning(for: item.url, error: error)
            return AtomicSummaryWorkResult(partial: partial, pendingItems: pendingItems)
        }

        progressReporter.emit(currentURL: item.url, visitedItemCount: partial.visitedItemCount)
        return AtomicSummaryWorkResult(partial: partial, pendingItems: pendingItems)
    }

    nonisolated static func processFoundationWorkItem(
        _ item: AtomicSummaryWorkItem,
        includeHiddenFiles: Bool,
        exclusionMatcher: ScanExclusionMatcher,
        metadataLoader: ScanMetadataLoader,
        cancellationCheck: @escaping CancellationCheck,
        progressReporter: AtomicSummaryProgressReporter,
        directoryContents: ScanEngine.DirectoryContentsProvider = ScanEngine.defaultDirectoryContents
    ) throws -> AtomicSummaryWorkResult {
        try cancellationCheck()
        func warningResult(
            for url: URL,
            error: Error,
            visitedItemCount: Int = 0
        ) -> AtomicSummaryWorkResult {
            var partial = AtomicDirectorySummaryPartial()
            partial.visitedItemCount = visitedItemCount
            partial.recordWarning(for: url, error: error)
            return AtomicSummaryWorkResult(partial: partial, pendingItems: [])
        }

        do {
            try metadataLoader.validateFileSystemIdentity(item.expectedIdentity, at: item.url)
        } catch {
            return warningResult(for: item.url, error: error)
        }

        var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants]
        if !includeHiddenFiles {
            options.insert(.skipsHiddenFiles)
        }

        let enumerationResult: ScanEngine.DirectoryEnumerationResult
        do {
            enumerationResult = try directoryContents(
                item.url,
                ScanMetadataLoader.atomicSummaryResourceKeys,
                options,
                cancellationCheck
            )
        } catch {
            try cancellationCheck()
            return warningResult(for: item.url, error: error)
        }

        do {
            try metadataLoader.validateFileSystemIdentity(item.expectedIdentity, at: item.url)
        } catch {
            let visitedItemCount = enumerationResult.urls.count
            if let currentURL = enumerationResult.urls.last {
                progressReporter.emit(currentURL: currentURL, visitedItemCount: visitedItemCount)
            }
            return warningResult(
                for: item.url,
                error: error,
                visitedItemCount: visitedItemCount
            )
        }

        var partial = AtomicDirectorySummaryPartial()
        var pendingItems: [AtomicSummaryWorkItem] = []
        let hasActiveExclusions = !exclusionMatcher.isEmpty
        for childURL in enumerationResult.urls {
            try cancellationCheck()
            partial.visitedItemCount = ScanIntegerMath.addingClamped(
                partial.visitedItemCount,
                1
            )
            if partial.visitedItemCount == 1 || partial.visitedItemCount.isMultiple(of: 64) {
                progressReporter.emit(
                    currentURL: childURL,
                    visitedItemCount: partial.visitedItemCount
                )
            }

            let hintedIsDirectory = childURL.hasDirectoryPath
            let childPath = hasActiveExclusions ? childURL.path : nil
            if let childPath,
               exclusionMatcher.excludesKnownNormalizedPath(
                   childPath,
                   isDirectory: hintedIsDirectory
               ) {
                continue
            }

            let childMetadata: NodeMetadata
            do {
                let values = try childURL.resourceValues(
                    forKeys: ScanMetadataLoader.atomicSummaryResourceKeySet
                )
                childMetadata = metadataLoader.atomicSummaryMetadata(
                    for: childURL,
                    prefetchedResourceValues: values
                )
            } catch {
                partial.recordWarning(for: childURL, error: error)
                continue
            }

            guard needsDescentAfterAccounting(
                childMetadata,
                path: childPath ?? childURL.path,
                hintedIsDirectory: hintedIsDirectory,
                hasActiveExclusions: hasActiveExclusions,
                from: item,
                exclusionMatcher: exclusionMatcher,
                partial: &partial
            ) else { continue }

            let childIdentity: FileIdentity
            do {
                childIdentity = try metadataLoader.fileSystemIdentity(at: childURL)
            } catch {
                partial.recordWarning(for: childURL, error: error)
                continue
            }
            appendDirectoryWorkItem(
                childURL,
                metadata: childMetadata,
                deviceID: childIdentity.fileSystemDeviceID,
                expectedIdentity: childIdentity,
                from: item,
                partial: &partial,
                pendingItems: &pendingItems
            )
        }

        for failure in enumerationResult.localizedFailures {
            partial.recordWarning(for: failure.url, error: failure.error)
        }
        progressReporter.emit(currentURL: item.url, visitedItemCount: partial.visitedItemCount)
        return AtomicSummaryWorkResult(partial: partial, pendingItems: pendingItems)
    }

    private nonisolated static func nativeEntryInclusion(
        under directoryURL: URL,
        exclusionMatcher: ScanExclusionMatcher
    ) -> BulkDirectoryEnumerator.EntryInclusion? {
        guard !exclusionMatcher.isEmpty else { return nil }
        let parentPath = directoryURL.path
        return { childName, isDirectory in
            !exclusionMatcher.excludesKnownNormalizedChild(
                named: childName,
                under: parentPath,
                isDirectory: isDirectory
            )
        }
    }

    private nonisolated static func stageEntries(
        _ entries: ArraySlice<DirectoryEntry>,
        from item: AtomicSummaryWorkItem,
        exclusionMatcher: ScanExclusionMatcher,
        metadataLoader: ScanMetadataLoader,
        partial: inout AtomicDirectorySummaryPartial,
        pendingItems: inout [AtomicSummaryWorkItem],
        cancellationCheck: CancellationCheck,
        progressReporter: AtomicSummaryProgressReporter,
        entryInclusionExcludedItemCount: Int? = nil
    ) throws {
        if let entryInclusionExcludedItemCount,
           entryInclusionExcludedItemCount > 0 {
            let previousVisitedItemCount = partial.visitedItemCount
            partial.visitedItemCount = ScanIntegerMath.addingClamped(
                partial.visitedItemCount,
                entryInclusionExcludedItemCount
            )
            if previousVisitedItemCount == 0
                || previousVisitedItemCount / 64 != partial.visitedItemCount / 64 {
                progressReporter.emit(
                    currentURL: item.url,
                    visitedItemCount: partial.visitedItemCount
                )
            }
        }
        let hasActiveExclusions = entryInclusionExcludedItemCount == nil
            && !exclusionMatcher.isEmpty
        for childEntry in entries {
            try cancellationCheck()
            partial.visitedItemCount += 1
            if partial.visitedItemCount == 1 || partial.visitedItemCount.isMultiple(of: 64) {
                progressReporter.emit(
                    currentURL: childEntry.url,
                    visitedItemCount: partial.visitedItemCount
                )
            }

            let hintedIsDirectory = childEntry.isDirectoryHint ?? childEntry.hasDirectoryPath
            let childPath = hasActiveExclusions ? childEntry.path : nil
            if let childPath,
               exclusionMatcher.excludesKnownNormalizedPath(
                   childPath,
                   isDirectory: hintedIsDirectory
               ) {
                continue
            }

            let childMetadata: NodeMetadata
            if let prefetchedMetadata = childEntry.metadata {
                childMetadata = prefetchedMetadata
            } else if item.reloadsMissingBufferedMetadata {
                do {
                    childMetadata = try metadataLoader.metadata(for: childEntry.url)
                } catch {
                    partial.recordWarning(for: childEntry.url, error: error)
                    continue
                }
            } else {
                partial.recordWarning(
                    for: childEntry.url,
                    error: childEntry.localizedEnumerationError ?? NSError(
                        domain: NSCocoaErrorDomain,
                        code: NSFileReadUnknownError,
                        userInfo: [NSURLErrorKey: childEntry.url]
                    )
                )
                continue
            }

            guard needsDescentAfterAccounting(
                childMetadata,
                path: childPath ?? childEntry.path,
                hintedIsDirectory: hintedIsDirectory,
                hasActiveExclusions: hasActiveExclusions,
                from: item,
                exclusionMatcher: exclusionMatcher,
                partial: &partial
            ) else { continue }

            let childURL = childEntry.url
            let childIdentity = childMetadata.fileIdentity
            appendDirectoryWorkItem(
                childURL,
                metadata: childMetadata,
                deviceID: childIdentity?.fileSystemDeviceID,
                expectedIdentity: childIdentity?.isFileSystemIdentity == true
                    && ScanEngine.verifiesDirectoryIdentity(at: childURL, named: childEntry.name)
                    ? childIdentity
                    : nil,
                from: item,
                partial: &partial,
                pendingItems: &pendingItems
            )
        }
    }

    private nonisolated static func needsDescentAfterAccounting(
        _ metadata: NodeMetadata,
        path: @autoclosure () -> String,
        hintedIsDirectory: Bool,
        hasActiveExclusions: Bool,
        from item: AtomicSummaryWorkItem,
        exclusionMatcher: ScanExclusionMatcher,
        partial: inout AtomicDirectorySummaryPartial
    ) -> Bool {
        if metadata.isDirectory != hintedIsDirectory,
           hasActiveExclusions,
           exclusionMatcher.excludesKnownNormalizedPath(path(), isDirectory: metadata.isDirectory) {
            return false
        }
        guard !metadata.isDataless else { return false }

        partial.updateAccessibility(metadata.isReadable)
        guard metadata.isDirectory else {
            partial.accumulateFile(
                metadata,
                path: path(),
                ownerNodeID: item.ownerNodeID
            )
            return false
        }
        return true
    }

    private nonisolated static func appendDirectoryWorkItem(
        _ childURL: URL,
        metadata: NodeMetadata,
        deviceID: UInt64?,
        expectedIdentity: FileIdentity?,
        from item: AtomicSummaryWorkItem,
        partial: inout AtomicDirectorySummaryPartial,
        pendingItems: inout [AtomicSummaryWorkItem]
    ) {
        if let boundaryError = item.volumeBoundaryPolicy.descentBoundaryError(
            for: childURL,
            childDeviceID: deviceID,
            isMountPoint: metadata.isMountPoint
        ) {
            partial.recordWarning(for: childURL, error: boundaryError)
            return
        }
        pendingItems.append(
            AtomicSummaryWorkItem(
                url: childURL,
                treatPackagesAsDirectories: metadata.isPackage || item.treatPackagesAsDirectories,
                ownerNodeID: item.ownerNodeID,
                expectedIdentity: expectedIdentity,
                volumeBoundaryPolicy: item.volumeBoundaryPolicy
            )
        )
    }
}
