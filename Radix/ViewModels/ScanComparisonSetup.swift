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

nonisolated struct ScanComparisonLocation: Hashable, Sendable {
    let path: String
    let kind: ScanTargetKind

    init(path: String, kind: ScanTargetKind) {
        self.path = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path
        self.kind = kind
    }

    init(_ target: ScanTarget) {
        self.init(path: target.url.path, kind: target.kind)
    }
}

nonisolated struct ScanComparisonCandidate: Identifiable, Equatable, Sendable {
    typealias ID = ScanComparisonCandidateSource

    let source: ScanComparisonCandidateSource
    let snapshotID: UUID
    let displayName: String
    let location: ScanComparisonLocation
    let scanDate: Date
    /// Nil for a live scan, which is newer than each copy of it that was saved.
    let savedAt: Date?
    /// Where the scan is saved, also when it is the one on screen.
    let fileURL: URL?
    private let contentDigest: ScanArchiveContentDigest?
    /// The contents of the scan on screen. Removing files changes them, but not the scan's ID.
    private let treeContentID: UUID?
    let totalAllocatedSize: Int64
    let fileCount: Int
    let directoryCount: Int
    let scanOptions: ScanOptions?
    /// Nil for an older snapshot until its map was read.
    fileprivate(set) var overview: ScanMapOverview?

    var id: ID { source }

    init(preview: ScanArchivePreview) {
        self.source = .snapshotFile(at: preview.archiveURL)
        self.snapshotID = preview.snapshotID
        self.displayName = preview.target.displayName
        self.location = ScanComparisonLocation(path: preview.target.path, kind: preview.target.kind)
        self.scanDate = preview.finishedAt ?? preview.startedAt
        self.savedAt = preview.exportedAt
        self.fileURL = preview.archiveURL.standardizedFileURL
        self.contentDigest = preview.contentDigest
        self.treeContentID = nil
        self.totalAllocatedSize = preview.totalAllocatedSize
        self.fileCount = preview.fileCount
        self.directoryCount = preview.directoryCount
        self.scanOptions = preview.scanOptions
        self.overview = preview.overview
    }

    /// The scan on screen, which can be an opened snapshot.
    init(snapshot: ScanSnapshot) {
        self.source = .currentSnapshot(snapshot.id)
        self.snapshotID = snapshot.id
        self.displayName = snapshot.target.displayName
        self.location = ScanComparisonLocation(snapshot.target)
        self.scanDate = snapshot.comparisonDate
        if case .imported(let context) = snapshot.source {
            self.savedAt = context.exportedAt ?? .distantPast
            self.fileURL = context.sourceURL.standardizedFileURL
        } else {
            self.savedAt = nil
            self.fileURL = nil
        }
        self.contentDigest = nil
        self.treeContentID = snapshot.treeStore.contentID
        self.totalAllocatedSize = snapshot.aggregateStats.totalAllocatedSize
        self.fileCount = snapshot.aggregateStats.fileCount
        self.directoryCount = snapshot.aggregateStats.directoryCount
        self.scanOptions = snapshot.scanOptions
        self.overview = ScanMapOverview(snapshot.treeStore)
    }

    var isCurrentScan: Bool {
        if case .currentSnapshot = source { return true }
        return false
    }

    var isLive: Bool { savedAt == nil }

    /// Whether this is a copy of the same scan. A scan that Radix has removed files from keeps
    /// its ID and date, but isn't the same as the copy saved before.
    func isSameScan(as other: ScanComparisonCandidate) -> Bool {
        guard snapshotID == other.snapshotID else { return false }
        if isCurrentScan != other.isCurrentScan, let fileURL, fileURL.path == other.fileURL?.path {
            // The file may have been replaced since it was opened.
            return savedAt == other.savedAt
        }
        if let contentDigest, let digest = other.contentDigest, contentDigest.isKnownToDiffer(from: digest) { return false }
        return hasSameDate(as: other)
            && totalAllocatedSize == other.totalAllocatedSize
            && fileCount == other.fileCount
            && directoryCount == other.directoryCount
    }

    /// Whether files were removed in Radix from this saved copy of a scan to get `later`.
    func isBeforeCleanup(of later: ScanComparisonCandidate) -> Bool {
        snapshotID == later.snapshotID && hasSameDate(as: later)
            && totalAllocatedSize > later.totalAllocatedSize
    }

    /// Whether what was read from the file is still the scan that was listed.
    func matches(_ result: ScanArchiveImportResult) -> Bool {
        let snapshot = result.snapshot
        // Removing files in Radix changes only the contents.
        if let contentDigest, contentDigest.isKnownToDiffer(from: ScanArchiveContentDigest(result.manifest)) { return false }
        return snapshotID == snapshot.id
            && location == ScanComparisonLocation(snapshot.target)
            && abs(scanDate.timeIntervalSince(snapshot.comparisonDate)) < 1
    }

    /// Whether the scan on screen still has the contents that were listed.
    func matches(_ snapshot: ScanSnapshot) -> Bool {
        snapshotID == snapshot.id && treeContentID == snapshot.treeStore.contentID
    }

    /// Snapshot files only have whole seconds.
    private func hasSameDate(as other: ScanComparisonCandidate) -> Bool {
        abs(scanDate.timeIntervalSince(other.scanDate)) < 1
    }

    /// Latest first. Versions of one scan have the same date, and only differ in when they were saved.
    fileprivate static func isLater(_ lhs: Self, _ rhs: Self) -> Bool {
        let (lhsSecond, rhsSecond) = (lhs.scanSecond, rhs.scanSecond)
        if lhsSecond != rhsSecond { return lhsSecond > rhsSecond }
        let (lhsSaved, rhsSaved) = (lhs.savedAt ?? .distantFuture, rhs.savedAt ?? .distantFuture)
        if lhsSaved != rhsSaved { return lhsSaved > rhsSaved }
        return (lhs.fileURL?.path ?? "") > (rhs.fileURL?.path ?? "")
    }

    private var scanSecond: Double { scanDate.timeIntervalSinceReferenceDate.rounded(.down) }
}

private nonisolated extension ScanSnapshot {
    var comparisonDate: Date { finishedAt ?? startedAt }
}

/// The scans that can be compared, and the two that are chosen. Only an older scan of the same
/// location can be chosen as the earlier one, so the choice can't be wrong. With a scan on screen,
/// it is always one of the two. With nothing on screen, the user chooses both.
nonisolated struct ScanComparisonSetup: Identifiable, Equatable, Sendable {
    let id: UUID
    /// The folder on screen. Nil when scans of any folder can be compared, and none is chosen at first.
    let fixedLocation: ScanComparisonLocation?
    private let currentID: ScanComparisonCandidate.ID?
    /// Latest first.
    private(set) var scans: [ScanComparisonCandidate]
    private(set) var laterID: ScanComparisonCandidate.ID?
    private(set) var earlierID: ScanComparisonCandidate.ID?
    /// How many files or folders are still being read.
    var pendingLoadCount = 0
    /// Why the last file couldn't be added.
    var errorMessage: String?
    private var didChoose = false
    /// Counts what the user chose or asked for, so that a slow file doesn't replace a newer choice.
    private var latestChoice = 0
    /// Whether a file that the user asked for is still being read, and nothing else was chosen since.
    private(set) var isLoadingChoice = false

    init(
        currentScan: ScanComparisonCandidate? = nil,
        fixedLocation: ScanComparisonLocation? = nil,
        savedScans: [ScanComparisonCandidate] = []
    ) {
        self.id = UUID()
        self.fixedLocation = currentScan?.location ?? fixedLocation
        self.currentID = currentScan?.id
        self.scans = currentScan.map { [$0] } ?? []
        merge(savedScans)
        chooseDefaults()
    }

    var isLoading: Bool { pendingLoadCount > 0 }

    var later: ScanComparisonCandidate? { scan(laterID) }
    var earlier: ScanComparisonCandidate? { scan(earlierID) }

    /// What the later scan can be compared with.
    var earlierScans: [ScanComparisonCandidate] {
        guard let later else { return [] }
        return earlierScans(than: later)
    }

    /// The scans of the folder on screen that have an earlier one to compare them with.
    var laterScans: [ScanComparisonCandidate] {
        guard let current = scans.firstIndex(where: { $0.id == currentID }) else { return Array(scans.dropLast()) }
        return Array(scans[...current].prefix(scans.count - 1))
    }

    struct Folder: Identifiable, Equatable {
        let location: ScanComparisonLocation
        let title: String
        /// Latest first.
        let scans: [ScanComparisonCandidate]

        var id: ScanComparisonLocation { location }
    }

    var folders: [Folder] {
        let groups = Dictionary(grouping: scans, by: \.location)
        let uses = groups.values.reduce(into: [String: Int]()) { $0[$1[0].displayName, default: 0] += 1 }
        return groups
            .map { location, scans in
                let name = scans[0].displayName
                return Folder(location: location, title: uses[name, default: 0] > 1 ? location.path : name, scans: scans)
            }
            .sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.location.path < $1.location.path : order == .orderedAscending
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

    var currentScan: ScanComparisonCandidate? { scan(currentID) }

    /// Does nothing if the file was added again with another scan in the meantime.
    mutating func setOverview(_ overview: ScanMapOverview, for scan: ScanComparisonCandidate) {
        guard let index = scans.firstIndex(of: scan) else { return }
        scans[index].overview = overview
    }

    // MARK: Choosing

    mutating func chooseLater(_ id: ScanComparisonCandidate.ID?) {
        guard let scan = scan(id), !earlierScans(than: scan).isEmpty else { return }
        beginChoice()
        didChoose = true
        laterID = scan.id
        keepValidEarlierScan()
    }

    enum Slot {
        case earlier, later
    }

    /// Chooses any scan, when nothing is on screen. The older of the two always becomes the earlier
    /// one. A scan of another folder replaces both, because they can't be compared.
    mutating func choose(_ id: ScanComparisonCandidate.ID, as slot: Slot) {
        guard fixedLocation == nil, let scan = scan(id) else { return }
        beginChoice()
        errorMessage = nil
        didChoose = true
        guard let other = slot == .earlier ? later : earlier, other.location == scan.location, other.id != scan.id else {
            (earlierID, laterID) = slot == .earlier ? (scan.id, nil) : (nil, scan.id)
            return
        }
        (earlierID, laterID) = ScanComparisonCandidate.isLater(scan, other) ? (other.id, scan.id) : (scan.id, other.id)
    }

    mutating func chooseEarlier(_ id: ScanComparisonCandidate.ID?) {
        guard let id, earlierScans.contains(where: { $0.id == id }) else { return }
        beginChoice()
        didChoose = true
        earlierID = id
    }

    /// Starts from the two scans of the comparison on screen, unless the user already chose.
    mutating func chooseAgain(before: ScanComparisonCandidate, after: ScanComparisonCandidate) {
        func listed(_ scan: ScanComparisonCandidate) -> ScanComparisonCandidate? {
            scans.first { $0.id == scan.id && $0.snapshotID == scan.snapshotID }
        }
        guard !didChoose, let later = listed(after), let earlier = listed(before),
              earlierScans(than: later).contains(where: { $0.id == earlier.id }) else { return }
        laterID = later.id
        earlierID = earlier.id
    }

    // MARK: Adding

    /// Adds scans that Radix knew about, and leaves what the user chose in the meantime alone.
    mutating func addKnownScans(_ candidates: [ScanComparisonCandidate]) {
        merge(candidates)
        guard fixedLocation != nil else { return }
        if didChoose {
            keepValidEarlierScan()
        } else {
            chooseDefaults()
        }
    }

    /// Call it when the user asks for something, and give the result to `addChosenScans`.
    @discardableResult
    mutating func beginChoice(isLoading: Bool = false) -> Int {
        latestChoice += 1
        isLoadingChoice = isLoading
        return latestChoice
    }

    func accepts(_ candidate: ScanComparisonCandidate) -> Bool {
        fixedLocation == nil || candidate.location == fixedLocation
    }

    /// Adds scans that the user pointed at, and chooses them unless there is a choice newer than
    /// `choice`. A single one goes to `slot`. Says why a scan isn't there.
    mutating func addChosenScans(_ candidates: [ScanComparisonCandidate], choice: Int? = nil, as slot: Slot? = nil) {
        errorMessage = nil
        merge(candidates)
        if choice == nil || choice == latestChoice {
            isLoadingChoice = false
            choose(candidates.filter(accepts), as: slot)
        }
        if let other = candidates.first(where: { !accepts($0) }) { errorMessage = message(refusing: other) }
    }

    private mutating func choose(_ candidates: [ScanComparisonCandidate], as slot: Slot?) {
        // A copy of a scan in the list stands for that scan.
        let added = candidates.compactMap { candidate in
            scans.first { $0.id == candidate.id || $0.isSameScan(as: candidate) }
        }.sorted(by: ScanComparisonCandidate.isLater)
        guard let latest = added.first else { return }
        guard fixedLocation != nil else { return chooseFreely(added, as: slot) }

        let onlyOther = currentID == nil ? nil : added.first { $0.id != currentID }
        if let current = scan(currentID), let onlyOther {
            let isEarlier = ScanComparisonCandidate.isLater(current, onlyOther)
            (laterID, earlierID) = isEarlier ? (current.id, onlyOther.id) : (onlyOther.id, current.id)
            didChoose = true
            return
        }
        if let later {
            let earlier = earlierScans(than: later)
            if let choice = added.first(where: { scan in earlier.contains { $0.id == scan.id } }) {
                earlierID = choice.id
                didChoose = true
                return
            }
            guard latest.id != later.id, latest.id != currentID else {
                if let archive = candidates.first, archive.id != later.id {
                    errorMessage = message(refusingCopy: archive)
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

    /// Chooses added scans when nothing is on screen: two of one folder, or else the latest one.
    private mutating func chooseFreely(_ added: [ScanComparisonCandidate], as slot: Slot?) {
        for (index, later) in added.enumerated() {
            guard let earlier = added[(index + 1)...].first(where: { $0.location == later.location && $0.id != later.id }) else { continue }
            didChoose = true
            (earlierID, laterID) = (earlier.id, later.id)
            return
        }
        let scan = added[0]
        guard scan.id != earlierID, scan.id != laterID else {
            errorMessage = message(refusingCopy: scan)
            return
        }
        let isOlder = later.map { ScanComparisonCandidate.isLater($0, scan) } ?? false
        choose(scan.id, as: slot ?? (earlier == nil || isOlder ? .earlier : .later))
    }

    private func message(refusingCopy scan: ScanComparisonCandidate) -> String {
        String(
            localized: "“\(scan.fileURL?.lastPathComponent ?? scan.displayName)” is a copy of the scan you’re comparing.",
            comment: "Shown when a snapshot added to a comparison is the same scan as one that is already chosen."
        )
    }

    private func message(refusing other: ScanComparisonCandidate) -> String {
        let path = fixedLocation?.path ?? ""
        let name = scans.first?.displayName ?? URL(filePath: path).lastPathComponent
        let usesPaths = other.displayName == name
        return String(
            localized: "“\(other.fileURL?.lastPathComponent ?? other.displayName)” is a scan of “\(usesPaths ? other.location.path : other.displayName)”, not “\(usesPaths ? path : name)”.",
            comment: "Shown when a snapshot of another folder is added to a comparison. The names are of the file, the folder that was scanned, and the folder being compared."
        )
    }

    mutating func remove(_ id: ScanComparisonCandidate.ID) {
        guard id != currentID else { return }
        let index = earlierScans.firstIndex { $0.id == id }
        scans.removeAll { $0.id == id }
        guard fixedLocation != nil else {
            if laterID == id { laterID = nil }
            if earlierID == id { earlierID = nil }
            return
        }
        if laterID == id {
            didChoose = false
            chooseDefaults()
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
        let older = scans[(index + 1)...].filter { $0.location == later.location }
        guard let currentID, later.id != currentID else { return older }
        return older.filter { $0.id == currentID }
    }

    private mutating func merge(_ candidates: [ScanComparisonCandidate]) {
        // A file that was replaced since it was listed is another scan.
        for candidate in candidates where scan(candidate.id).map({ !$0.isSameScan(as: candidate) }) == true {
            remove(candidate.id)
        }
        var ids = Set(scans.map(\.id))
        var versions = Dictionary(grouping: scans, by: \.snapshotID)
        // Of several copies, the one that was saved first has the date of that version.
        for candidate in candidates.filter(accepts).sorted(by: ScanComparisonCandidate.isLater).reversed()
        where !ids.contains(candidate.id)
            && versions[candidate.snapshotID]?.contains(where: { $0.isSameScan(as: candidate) }) != true {
            scans.append(candidate)
            ids.insert(candidate.id)
            versions[candidate.snapshotID, default: []].append(candidate)
        }
        scans.sort(by: ScanComparisonCandidate.isLater)
    }

    /// The scan on screen and the one before it, or else the latest scan that has one before it.
    private mutating func chooseDefaults() {
        guard fixedLocation != nil else { return }
        let choices = laterScans
        laterID = (choices.first { $0.id == currentID } ?? choices.first ?? scan(currentID) ?? scans.first)?.id
        earlierID = nil
        keepValidEarlierScan()
    }

    private mutating func keepValidEarlierScan() {
        let earlier = earlierScans
        if !earlier.contains(where: { $0.id == earlierID }) { earlierID = earlier.first?.id }
    }
}
