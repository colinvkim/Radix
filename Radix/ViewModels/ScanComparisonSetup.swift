import Foundation

nonisolated enum ScanComparisonCandidateSource: Hashable, Sendable {
    case archive(URL)
    case currentSnapshot(UUID)

    /// A snapshot is a folder that looks like a file, so its URL can end in a slash or not.
    /// The source is the same either way.
    static func snapshotFile(at url: URL) -> Self {
        .archive(URL(filePath: url.standardizedFileURL.path, directoryHint: .notDirectory))
    }
}

nonisolated struct ScanComparisonCandidate: Identifiable, Equatable, Sendable {
    typealias ID = ScanComparisonCandidateSource

    let source: ScanComparisonCandidateSource
    let snapshotID: UUID
    let displayName: String
    let path: String
    let targetKind: ScanTargetKind
    let scanDate: Date
    let totalAllocatedSize: Int64
    let fileCount: Int
    let directoryCount: Int
    let warningCount: Int
    let scanOptions: ScanOptions?
    /// Nil for an older snapshot until its map was read.
    fileprivate(set) var overview: ScanMapOverview?

    var id: ID { source }

    init(preview: ScanArchivePreview) {
        self.source = .snapshotFile(at: preview.archiveURL)
        self.snapshotID = preview.snapshotID
        self.displayName = preview.target.displayName
        self.path = preview.target.path
        self.targetKind = preview.target.kind
        self.scanDate = preview.finishedAt ?? preview.startedAt
        self.totalAllocatedSize = preview.totalAllocatedSize
        self.fileCount = preview.fileCount
        self.directoryCount = preview.directoryCount
        self.warningCount = preview.warningCount
        self.scanOptions = preview.scanOptions
        self.overview = preview.overview
    }

    init(snapshot: ScanSnapshot) {
        self.source = .currentSnapshot(snapshot.id)
        self.snapshotID = snapshot.id
        self.displayName = snapshot.target.displayName
        self.path = snapshot.target.url.path
        self.targetKind = snapshot.target.kind
        self.scanDate = snapshot.finishedAt ?? snapshot.startedAt
        self.totalAllocatedSize = snapshot.aggregateStats.totalAllocatedSize
        self.fileCount = snapshot.aggregateStats.fileCount
        self.directoryCount = snapshot.aggregateStats.directoryCount
        self.warningCount = snapshot.scanWarnings.count
        self.scanOptions = snapshot.scanOptions
        self.overview = ScanMapOverview(snapshot.treeStore)
    }

    var isCurrentScan: Bool { archiveURL == nil }

    var archiveURL: URL? {
        if case .archive(let url) = source { return url }
        return nil
    }

    var location: ScanComparisonLocation {
        ScanComparisonLocation(
            path: URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path,
            kind: targetKind
        )
    }

    /// Whether this is a copy of the same scan. A scan that Radix has removed files from keeps
    /// its ID and date, but isn't the same as the copy saved before.
    func isSameScan(as other: ScanComparisonCandidate) -> Bool {
        snapshotID == other.snapshotID
            && abs(scanDate.timeIntervalSince(other.scanDate)) < 1
            && totalAllocatedSize == other.totalAllocatedSize
            && fileCount == other.fileCount
            && directoryCount == other.directoryCount
    }

    /// Latest first. A saved copy of the scan on screen is the older of the two.
    fileprivate static func isLater(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.snapshotID == rhs.snapshotID, lhs.isCurrentScan != rhs.isCurrentScan { return lhs.isCurrentScan }
        if lhs.scanDate != rhs.scanDate { return lhs.scanDate > rhs.scanDate }
        if lhs.isCurrentScan != rhs.isCurrentScan { return lhs.isCurrentScan }
        return (lhs.archiveURL?.path ?? "") > (rhs.archiveURL?.path ?? "")
    }
}

nonisolated struct ScanComparisonLocation: Hashable, Sendable {
    let path: String
    let kind: ScanTargetKind
}

/// The scans that can be compared, and the two that are chosen. Only an older scan of the same
/// location can be chosen as the earlier one, so the choice can't be wrong.
nonisolated struct ScanComparisonSetup: Identifiable, Equatable, Sendable {
    let id: UUID
    /// Latest first.
    private(set) var scans: [ScanComparisonCandidate]
    private(set) var laterID: ScanComparisonCandidate.ID?
    private(set) var earlierID: ScanComparisonCandidate.ID?
    /// How many files or folders are still being read.
    var pendingLoadCount = 0
    /// Why the last file couldn't be added.
    var errorMessage: String?
    private var didChoose = false

    init(currentScan: ScanComparisonCandidate? = nil, savedScans: [ScanComparisonCandidate] = []) {
        self.id = UUID()
        self.scans = []
        merge([currentScan].compactMap { $0 } + savedScans)
        chooseDefaults(near: currentScan?.location)
    }

    var isLoading: Bool { pendingLoadCount > 0 }

    var later: ScanComparisonCandidate? { scan(laterID) }
    var earlier: ScanComparisonCandidate? { scan(earlierID) }

    /// The older scans of the later scan's location.
    var earlierScans: [ScanComparisonCandidate] {
        guard let later else { return [] }
        return earlierScans(than: later)
    }

    /// Every scan by location, the location of the later scan first.
    var scansByLocation: [(location: ScanComparisonLocation, scans: [ScanComparisonCandidate])] {
        let groups = Dictionary(grouping: scans, by: \.location)
        let first = later?.location
        return groups
            .map { (location: $0.key, scans: $0.value) }
            .sorted {
                if ($0.location == first) != ($1.location == first) { return $0.location == first }
                return $0.location.path.localizedStandardCompare($1.location.path) == .orderedAscending
            }
    }

    var chosenScans: (before: ScanComparisonCandidate, after: ScanComparisonCandidate)? {
        guard let earlier, let later else { return nil }
        return (earlier, later)
    }

    var canCompare: Bool { chosenScans != nil }

    /// What to know before comparing `before` with the later scan.
    func settingsNote(for before: ScanComparisonCandidate?) -> String? {
        guard let before, let after = later else { return nil }
        switch (before.scanOptions, after.scanOptions) {
        case let (beforeOptions?, afterOptions?) where beforeOptions != afterOptions:
            return ScanComparisonText.differentSettings
        case (nil, _), (_, nil):
            return ScanComparisonText.unknownSettings
        default:
            return nil
        }
    }

    var currentSnapshotID: UUID? {
        for case let scan? in [earlier, later] where scan.isCurrentScan { return scan.snapshotID }
        return nil
    }

    mutating func setOverview(_ overview: ScanMapOverview, for id: ScanComparisonCandidate.ID) {
        guard let index = scans.firstIndex(where: { $0.id == id }) else { return }
        scans[index].overview = overview
    }

    mutating func chooseLater(_ id: ScanComparisonCandidate.ID?) {
        guard let scan = scan(id) else { return }
        didChoose = true
        laterID = scan.id
        keepValidEarlierScan()
    }

    mutating func chooseEarlier(_ id: ScanComparisonCandidate.ID?) {
        guard let id else {
            earlierID = nil
            return
        }
        guard earlierScans.contains(where: { $0.id == id }) else { return }
        didChoose = true
        earlierID = id
    }

    /// Starts from the two scans of the comparison on screen, unless the user already chose.
    mutating func chooseAgain(before: UUID, after: UUID) {
        guard !didChoose, let later = scans.first(where: { $0.snapshotID == after }),
              let earlier = earlierScans(than: later).first(where: { $0.snapshotID == before }) else { return }
        laterID = later.id
        earlierID = earlier.id
    }

    /// Adds scans that Radix knew about, and leaves what the user chose in the meantime alone.
    /// `openID` is the imported snapshot on screen, which should be one of the two.
    mutating func addKnownScans(_ candidates: [ScanComparisonCandidate], openID: ScanComparisonCandidate.ID? = nil) {
        merge(candidates)
        guard !didChoose, later?.isCurrentScan != true else {
            keepValidEarlierScan()
            return
        }
        guard let open = scan(openID) else {
            chooseDefaults(near: later?.location)
            return
        }
        if earlierScans(than: open).isEmpty {
            chooseDefaults(near: open.location)
            if laterID != open.id { earlierID = open.id }
        } else {
            laterID = open.id
            keepValidEarlierScan()
        }
    }

    /// Like `addChosenScans(_:)`, but only takes scans of the later scan's location and says why
    /// another one isn't there.
    mutating func addChosenScansOfSameLocation(_ candidates: [ScanComparisonCandidate]) {
        guard let later, let other = candidates.first(where: { $0.location != later.location }) else {
            addChosenScans(candidates)
            return
        }
        addChosenScans(candidates.filter { $0.location == later.location })
        let usesPaths = other.displayName == later.displayName
        errorMessage = String(
            localized: "“\(other.archiveURL?.lastPathComponent ?? other.displayName)” is a scan of “\(usesPaths ? other.path : other.displayName)”, not “\(usesPaths ? later.path : later.displayName)”.",
            comment: "Shown when a snapshot of another folder is added to a comparison. The names are of the file, the folder that was scanned, and the folder being compared."
        )
    }

    /// Adds scans that the user pointed at, and chooses them.
    mutating func addChosenScans(_ candidates: [ScanComparisonCandidate]) {
        errorMessage = nil
        merge(candidates)
        // A copy of a scan in the list stands for that scan.
        let added = candidates.compactMap { candidate in
            scans.first { $0.id == candidate.id || $0.isSameScan(as: candidate) }
        }.sorted(by: ScanComparisonCandidate.isLater)
        guard let latest = added.first else { return }

        if let later {
            let earlier = earlierScans(than: later)
            if let choice = added.first(where: { scan in earlier.contains { $0.id == scan.id } }) {
                earlierID = choice.id
                return
            }
            guard latest.id != later.id else {
                if let archive = candidates.first, archive.id != later.id {
                    errorMessage = String(
                        localized: "“\(archive.archiveURL?.lastPathComponent ?? archive.displayName)” is a copy of the scan you’re comparing.",
                        comment: "Shown when a snapshot added to a comparison is the same scan as the one already chosen as the later scan."
                    )
                }
                return
            }
        }
        didChoose = true
        let previous = later
        laterID = latest.id
        let earlier = earlierScans(than: latest)
        earlierID = (added.dropFirst().first { scan in earlier.contains { $0.id == scan.id } }
            ?? previous.flatMap { scan in earlier.first { $0.id == scan.id } }
            ?? earlier.first)?.id
    }

    mutating func remove(_ id: ScanComparisonCandidate.ID) {
        let index = earlierScans.firstIndex { $0.id == id }
        scans.removeAll { $0.id == id }
        if laterID == id {
            laterID = nil
            didChoose = false
            chooseDefaults(near: nil)
        } else if earlierID == id {
            // The next one takes its place, as in other lists.
            let remaining = earlierScans
            earlierID = remaining.isEmpty ? nil : remaining[min(index ?? 0, remaining.count - 1)].id
        }
    }

    private func scan(_ id: ScanComparisonCandidate.ID?) -> ScanComparisonCandidate? {
        guard let id else { return nil }
        return scans.first { $0.id == id }
    }

    private func earlierScans(than later: ScanComparisonCandidate) -> [ScanComparisonCandidate] {
        guard let index = scans.firstIndex(where: { $0.id == later.id }) else { return [] }
        return scans[(index + 1)...].filter { $0.location == later.location }
    }

    private mutating func merge(_ candidates: [ScanComparisonCandidate]) {
        for candidate in candidates.sorted(by: ScanComparisonCandidate.isLater)
        where !scans.contains(where: { $0.id == candidate.id || $0.isSameScan(as: candidate) }) {
            scans.append(candidate)
        }
        scans.sort(by: ScanComparisonCandidate.isLater)
    }

    /// The scan on screen, or the latest one of `location`, and the one before it.
    private mutating func chooseDefaults(near location: ScanComparisonLocation?) {
        let nearby = scans.filter { $0.location == location }
        let later = nearby.first(where: \.isCurrentScan)
            ?? nearby.first
            ?? scans.first { !earlierScans(than: $0).isEmpty }
            ?? scans.first
        laterID = later?.id
        earlierID = nil
        keepValidEarlierScan()
    }

    private mutating func keepValidEarlierScan() {
        let earlier = earlierScans
        if !earlier.contains(where: { $0.id == earlierID }) { earlierID = earlier.first?.id }
    }
}
