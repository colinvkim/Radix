import Foundation

nonisolated struct AtomicDirectorySummarizer: Sendable {
    #if DEBUG
    typealias ProfileReporter = @Sendable (ScanAutoSummaryProfileEvent) -> Void
    #endif

    let metadataLoader: ScanMetadataLoader
    let diagnostics: ScanDiagnosticsContext?
    let summaryPool: AtomicDirectorySummaryPool
    let volumeBoundaryPolicy: ScanEngine.ScanVolumeBoundaryPolicy
    #if DEBUG
    let profileReporter: ProfileReporter?
    #endif

    init(
        metadataLoader: ScanMetadataLoader,
        diagnostics: ScanDiagnosticsContext? = nil,
        summaryPool: AtomicDirectorySummaryPool,
        volumeBoundaryPolicy: ScanEngine.ScanVolumeBoundaryPolicy = .unrestricted
    ) {
        self.metadataLoader = metadataLoader
        self.diagnostics = diagnostics
        self.summaryPool = summaryPool
        self.volumeBoundaryPolicy = volumeBoundaryPolicy
        #if DEBUG
        self.profileReporter = nil
        #endif
    }

    #if DEBUG
    init(
        metadataLoader: ScanMetadataLoader,
        diagnostics: ScanDiagnosticsContext? = nil,
        summaryPool: AtomicDirectorySummaryPool,
        volumeBoundaryPolicy: ScanEngine.ScanVolumeBoundaryPolicy = .unrestricted,
        profileReporter: ProfileReporter?
    ) {
        self.metadataLoader = metadataLoader
        self.diagnostics = diagnostics
        self.summaryPool = summaryPool
        self.volumeBoundaryPolicy = volumeBoundaryPolicy
        self.profileReporter = profileReporter
    }
    #endif

    private enum AtomicSummaryGate {
        case immediateChildren
        case descendantProbe
    }

    func isAtomicSummaryCandidate(
        url: URL,
        childEntries: [DirectoryEntry],
        isNodeDependencyLayout: Bool,
        minFileCount: Int,
        maxAverageFileSize: Int64,
        allowsDescendantProbe: Bool = true,
        cancellationCheck: CancellationCheck
    ) throws -> Bool {
        try atomicSummaryGate(
            childEntries: childEntries,
            isNodeDependencyLayout: isNodeDependencyLayout,
            minFileCount: minFileCount,
            maxAverageFileSize: maxAverageFileSize,
            allowsDescendantProbe: allowsDescendantProbe,
            cancellationCheck: cancellationCheck
        ) != nil
    }

    private func atomicSummaryGate(
        childEntries: [DirectoryEntry],
        isNodeDependencyLayout: Bool,
        minFileCount: Int,
        maxAverageFileSize: Int64,
        allowsDescendantProbe: Bool,
        cancellationCheck: CancellationCheck
    ) throws -> AtomicSummaryGate? {
        guard !childEntries.isEmpty else { return nil }
        if childEntries.count >= minFileCount,
           try immediateChildrenSuggestAtomicDirectory(
               childEntries,
               maxAverageFileSize: maxAverageFileSize,
               cancellationCheck: cancellationCheck
           ) {
            return .immediateChildren
        }
        guard allowsDescendantProbe,
              shouldRunDescendantAtomicProbe(
                  childEntries: childEntries,
                  minFileCount: minFileCount,
                  isNodeDependencyLayout: isNodeDependencyLayout
              ) else {
            return nil
        }
        return .descendantProbe
    }

    func summaryDecisionIfNeeded(
        url: URL,
        childEntries: [DirectoryEntry],
        metadata: NodeMetadata,
        expectedRootIdentity: FileIdentity? = nil,
        includeHiddenFiles: Bool,
        treatPackagesAsDirectories: Bool,
        isNodeDependencyLayout: Bool,
        minFileCount: Int,
        maxAverageFileSize: Int64,
        progressWeight: Double = 0,
        exclusionMatcher: ScanExclusionMatcher,
        cancellationCheck: @escaping CancellationCheck,
        metrics: inout ScanMetrics,
        continuation: AsyncThrowingStream<ScanProgressEvent, Error>.Continuation,
        emissionState: inout ScanEmissionState
    ) async throws -> AtomicDirectorySummaryDecision {
        try cancellationCheck()
        guard let gate = try atomicSummaryGate(
            childEntries: childEntries,
            isNodeDependencyLayout: isNodeDependencyLayout,
            minFileCount: minFileCount,
            maxAverageFileSize: maxAverageFileSize,
            allowsDescendantProbe: true,
            cancellationCheck: cancellationCheck
        ) else {
            return AtomicDirectorySummaryDecision(
                summary: nil,
                reusableDirectoryListings: [:],
                descendantProbeFullyExhausted: false
            )
        }

        let resumeState: AtomicDirectoryProbeResumeState?
        switch gate {
        case .immediateChildren:
            let directDirectoryCount = childEntries.reduce(into: 0) { count, childEntry in
                if childEntry.metadata?.isDirectory == true {
                    count += 1
                }
            }
            if directDirectoryCount <= max(8, childEntries.count / 10) {
                var partial = AtomicDirectorySummaryPartial()
                partial.updateAccessibility(metadata.isReadable)
                resumeState = AtomicDirectoryProbeResumeState(
                    partial: partial,
                    workItems: [AtomicSummaryWorkItem(
                        url: url,
                        treatPackagesAsDirectories: treatPackagesAsDirectories,
                        ownerNodeID: url.path,
                        expectedIdentity: expectedRootIdentity,
                        volumeBoundaryPolicy: volumeBoundaryPolicy,
                        bufferedEntries: childEntries,
                        needsCursor: false,
                        reloadsMissingBufferedMetadata: true
                    )],
                    visitedItemCount: 0
                )
            } else {
                resumeState = nil
            }
        case .descendantProbe:
            let outcome = try descendantAtomicProbeProfile(
                at: url,
                rootEntries: childEntries,
                rootMetadata: metadata,
                includeHiddenFiles: includeHiddenFiles,
                treatPackagesAsDirectories: treatPackagesAsDirectories,
                isNodeDependencyLayout: isNodeDependencyLayout,
                minFileCount: minFileCount,
                maxAverageFileSize: maxAverageFileSize,
                exclusionMatcher: exclusionMatcher,
                cancellationCheck: cancellationCheck,
                metrics: &metrics,
                continuation: continuation,
                emissionState: &emissionState
            )
            let isAccepted = outcome.profile.suggestsAtomicDirectory(
                minFileCount: minFileCount,
                maxAverageFileSize: maxAverageFileSize
            )
            #if DEBUG
            profileReporter?(.probeCompleted(
                visitedItemCount: outcome.visitedItemCount,
                wasAccepted: isAccepted
            ))
            #endif
            guard isAccepted else {
                return AtomicDirectorySummaryDecision(
                    summary: nil,
                    reusableDirectoryListings: outcome.reusableDirectoryListings,
                    descendantProbeFullyExhausted: outcome.fullyExhausted
                )
            }
            resumeState = outcome.resumeState
        }

        let summary = try await summarize(
            at: url,
            includeHiddenFiles: includeHiddenFiles,
            treatPackagesAsDirectories: treatPackagesAsDirectories,
            progressWeight: progressWeight,
            progressKind: .autoSummary,
            representedItemCount: childEntries.count,
            ownerNodeID: url.path,
            expectedRootIdentity: expectedRootIdentity,
            exclusionMatcher: exclusionMatcher,
            cancellationCheck: cancellationCheck,
            metrics: metrics,
            continuation: continuation,
            resumeState: resumeState
        )
        #if DEBUG
        profileReporter?(.directorySummarized(
            descendantFileCount: summary.descendantFileCount
        ))
        #endif
        return AtomicDirectorySummaryDecision(
            summary: summary,
            reusableDirectoryListings: [:],
            descendantProbeFullyExhausted: false
        )
    }

    func summarize(
        at url: URL,
        includeHiddenFiles: Bool = true,
        treatPackagesAsDirectories: Bool,
        progressWeight: Double = 0,
        progressKind: AtomicSummaryProgressKind = .autoSummary,
        representedItemCount: Int = 0,
        ownerNodeID: String,
        expectedRootIdentity: FileIdentity? = nil,
        exclusionMatcher: ScanExclusionMatcher,
        cancellationCheck: @escaping CancellationCheck,
        metrics: ScanMetrics,
        continuation: AsyncThrowingStream<ScanProgressEvent, Error>.Continuation,
        resumeState: AtomicDirectoryProbeResumeState? = nil
    ) async throws -> AtomicDirectorySummary {
        try cancellationCheck()
        #if DEBUG
        let summaryStart = diagnostics?.start()
        #endif
        let summary = try await summaryPool.summarize(
            AtomicSummaryPoolRequest(
                url: url,
                expectedRootIdentity: expectedRootIdentity,
                includeHiddenFiles: includeHiddenFiles,
                treatPackagesAsDirectories: treatPackagesAsDirectories,
                progressWeight: progressWeight,
                progressKind: progressKind,
                representedItemCount: representedItemCount,
                ownerNodeID: ownerNodeID,
                exclusionMatcher: exclusionMatcher,
                metadataLoader: metadataLoader,
                volumeBoundaryPolicy: volumeBoundaryPolicy,
                cancellationCheck: cancellationCheck,
                metrics: metrics,
                continuation: continuation,
                resumeState: resumeState
            )
        )
        #if DEBUG
        diagnostics?.record(
            operation: "atomic.summary.pool",
            url: url,
            startedAt: summaryStart,
            itemCount: summary.descendantFileCount
        )
        #endif
        return summary
    }
}
