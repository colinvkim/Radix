import Foundation
import Testing

@testable import RadixCore

struct ScanComparisonSetupTests {
    private static let home = "/Users/example"

    // MARK: Defaults

    @Test
    func currentScanIsComparedWithTheLatestEarlierScanOfItsLocation() {
        let current = scan(day: 30, isCurrent: true)
        let setup = ScanComparisonSetup(
            currentScan: current,
            savedScans: [scan("old", day: 1), scan("recent", day: 20), scan("elsewhere", root: "/Volumes/Backup", day: 25)]
        )

        #expect(setup.later == current)
        #expect(setup.earlierScans.map(\.fileName) == ["recent", "old"])
        #expect(setup.earlier?.fileName == "recent")
        #expect(setup.canCompare)
        #expect(setup.currentSnapshotID == current.snapshotID)
        #expect(setup.chosenScans?.before.fileName == "recent")
    }

    @Test
    func nothingCanBeComparedWithoutAnEarlierScan() {
        #expect(!ScanComparisonSetup().canCompare)

        let setup = ScanComparisonSetup(currentScan: scan(day: 30, isCurrent: true))
        #expect(setup.later != nil)
        #expect(setup.earlier == nil)
        #expect(!setup.canCompare)
        #expect(setup.settingsNote(for: setup.earlier) == nil)
    }

    @Test
    func savedScansStartWithALocationThatHasTwo() {
        let setup = ScanComparisonSetup(savedScans: [
            scan("only", root: "/Volumes/Backup", day: 30), scan("old", day: 1), scan("new", day: 20),
        ])

        #expect(setup.later?.fileName == "new")
        #expect(setup.earlier?.fileName == "old")
        #expect(setup.scansByLocation.map(\.location.path) == [Self.home, "/Volumes/Backup"])
    }

    @Test
    func scansOfAnotherKindOfTargetAreNotOffered() {
        let setup = ScanComparisonSetup(
            currentScan: scan(day: 30, isCurrent: true),
            savedScans: [scan("volume", day: 1, targetKind: .volume)]
        )

        #expect(setup.earlierScans.isEmpty)
        #expect(!setup.canCompare)
    }

    // MARK: Copies of a scan

    @Test
    func savedCopyOfTheCurrentScanIsNotOffered() {
        let id = UUID()
        let setup = ScanComparisonSetup(
            currentScan: scan(day: 30, isCurrent: true, id: id),
            savedScans: [scan("copy", day: 30, id: id), scan("old", day: 1)]
        )

        #expect(setup.scans.count == 2)
        #expect(setup.earlierScans.map(\.fileName) == ["old"])
    }

    /// Radix keeps the ID and date of a scan that it moved files to the Trash from.
    @Test
    func savedCopyIsAnEarlierScanAfterCleaningUp() {
        let id = UUID()
        let setup = ScanComparisonSetup(
            currentScan: scan(day: 30, size: 10, isCurrent: true, id: id),
            savedScans: [scan("before cleanup", day: 30, size: 90, id: id)]
        )

        #expect(setup.later?.isCurrentScan == true)
        #expect(setup.earlier?.fileName == "before cleanup")
        #expect(setup.canCompare)
    }

    @Test
    func sameFileIsListedOnceHoweverItIsReached() {
        let asFile = scan("one", day: 1)
        let asFolder = scan("one", day: 1, directoryHint: .isDirectory)

        #expect(asFile.id == asFolder.id)
        #expect(ScanComparisonSetup(savedScans: [asFile, asFolder]).scans.count == 1)
    }

    // MARK: Choosing

    @Test
    func choosingALaterScanKeepsTheEarlierOneWhilePossible() {
        var setup = ScanComparisonSetup(savedScans: [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20)])
        let ids = ids(in: setup)
        setup.chooseEarlier(ids["a"])
        #expect(setup.earlier?.fileName == "a")

        setup.chooseLater(ids["b"])
        #expect(setup.chosenNames == ["a", "b"])

        // Nothing is older than the oldest scan.
        setup.chooseLater(ids["a"])
        #expect(setup.earlier == nil)
        #expect(!setup.canCompare)
    }

    @Test
    func onlyAnOlderScanOfTheSameLocationCanBeTheEarlierOne() {
        var setup = ScanComparisonSetup(savedScans: [
            scan("a", day: 1), scan("b", day: 10), scan("c", day: 20), scan("other", root: "/Volumes/Backup", day: 5),
        ])
        let ids = ids(in: setup)
        setup.chooseLater(ids["b"])

        for name in ["b", "c", "other"] {
            setup.chooseEarlier(ids[name])
            #expect(setup.chosenNames == ["a", "b"])
        }
    }

    // MARK: Adding

    @Test
    func knownScansDoNotReplaceWhatTheUserChose() {
        var setup = ScanComparisonSetup(savedScans: [scan("a", day: 1), scan("b", day: 10)])
        setup.chooseLater(ids(in: setup)["b"])

        setup.addKnownScans([scan("c", day: 20), scan("elsewhere", root: "/Volumes/Backup", day: 30)])

        #expect(setup.scans.count == 4)
        #expect(setup.chosenNames == ["a", "b"])
    }

    @Test
    func openSnapshotIsOneOfTheTwoScans() {
        let known = [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20)]

        var middle = ScanComparisonSetup()
        middle.addKnownScans(known, openID: known[1].id)
        #expect(middle.chosenNames == ["a", "b"])

        var oldest = ScanComparisonSetup()
        oldest.addKnownScans(known, openID: known[0].id)
        #expect(oldest.chosenNames == ["a", "c"])
    }

    @Test
    func choosingAgainStartsFromTheScansOnScreen() {
        let known = [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20)]
        var setup = ScanComparisonSetup(currentScan: scan(root: "/Volumes/Backup", day: 30, isCurrent: true))
        setup.addKnownScans(known)
        setup.chooseAgain(before: known[0].snapshotID, after: known[1].snapshotID)
        #expect(setup.chosenNames == ["a", "b"])

        // One of them is gone.
        setup.chooseAgain(before: UUID(), after: known[2].snapshotID)
        #expect(setup.chosenNames == ["a", "b"])

        setup.chooseLater(known[2].id)
        setup.chooseAgain(before: known[0].snapshotID, after: known[1].snapshotID)
        #expect(setup.chosenNames == ["a", "c"])
    }

    @Test
    func addedOlderScanBecomesTheEarlierOne() {
        var setup = ScanComparisonSetup(currentScan: scan(day: 30, isCurrent: true), savedScans: [scan("recent", day: 20)])
        setup.addChosenScans([scan("old", day: 1)])

        #expect(setup.later?.isCurrentScan == true)
        #expect(setup.earlier?.fileName == "old")
        #expect(setup.errorMessage == nil)
    }

    @Test
    func addedNewerScanBecomesTheLaterOne() {
        var setup = ScanComparisonSetup(savedScans: [scan("a", day: 1), scan("b", day: 10)])
        setup.addChosenScans([scan("c", day: 20)])

        // The scan that was the later one is what the new scan is compared with.
        #expect(setup.chosenNames == ["b", "c"])
    }

    @Test
    func twoScansOfAnotherLocationAddedTogetherAreCompared() {
        var setup = ScanComparisonSetup(currentScan: scan(day: 30, isCurrent: true), savedScans: [scan("a", day: 1)])
        setup.addChosenScans([
            scan("backup old", root: "/Volumes/Backup", day: 5), scan("backup new", root: "/Volumes/Backup", day: 6),
        ])

        #expect(setup.chosenNames == ["backup old", "backup new"])
        #expect(setup.scansByLocation.first?.location.path == "/Volumes/Backup")
    }

    @Test
    func scanOfAnotherLocationIsRefusedWhenTheLocationStays() {
        var setup = ScanComparisonSetup(currentScan: scan(day: 30, isCurrent: true), savedScans: [scan("a", day: 1)])
        let names = setup.chosenNames
        setup.addChosenScansOfSameLocation([scan("backup", root: "/Volumes/Backup", day: 5)])
        #expect(setup.chosenNames == names)
        #expect(setup.scans.count == 2)
        #expect(setup.errorMessage == "“backup.radixscan” is a scan of “Backup”, not “example”.")

        // The others are still added.
        setup.addChosenScansOfSameLocation([scan("elsewhere", root: "/tmp/example", day: 6), scan("b", day: 2)])
        #expect(setup.earlier?.fileName == "b")
        #expect(setup.errorMessage == "“elsewhere.radixscan” is a scan of “/tmp/example”, not “/Users/example”.")

        setup.addChosenScansOfSameLocation([scan("c", day: 3)])
        #expect(setup.earlier?.fileName == "c")
        #expect(setup.errorMessage == nil)
    }

    @Test
    func addingACopyOfTheLaterScanSaysSo() {
        let id = UUID()
        var setup = ScanComparisonSetup(currentScan: scan(day: 30, isCurrent: true, id: id), savedScans: [scan("a", day: 1)])
        setup.addChosenScans([scan("copy", day: 30, id: id)])

        #expect(setup.errorMessage == "“copy.radixscan” is a copy of the scan you’re comparing.")
        #expect(setup.earlier?.fileName == "a")

        setup.addChosenScans([scan("b", day: 2)])
        #expect(setup.errorMessage == nil)
    }

    // MARK: Removing

    @Test
    func removingTheEarlierScanChoosesTheOneAfterIt() {
        var setup = ScanComparisonSetup(savedScans: [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20), scan("d", day: 30)])
        let ids = ids(in: setup)
        setup.chooseEarlier(ids["b"])

        setup.remove(ids["b"]!)
        #expect(setup.chosenNames == ["a", "d"])
        setup.remove(ids["a"]!)
        #expect(setup.chosenNames == ["c", "d"])
        setup.remove(ids["c"]!)
        #expect(setup.earlier == nil)
        #expect(!setup.canCompare)
    }

    @Test
    func removingTheLaterScanStartsOver() {
        var setup = ScanComparisonSetup(savedScans: [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20)])
        setup.remove(ids(in: setup)["c"]!)

        #expect(setup.chosenNames == ["a", "b"])
    }

    // MARK: Settings

    @Test
    func notesDifferentAndUnknownSettingsWithoutBlocking() throws {
        var packages = ScanOptions()
        packages.treatPackagesAsDirectories = true
        // Snapshots from before cloud folders were handled separately.
        let legacy = try JSONDecoder().decode(
            ScanOptions.self,
            from: Data(
                """
                {
                  "autoSummarizeDirectories": true,
                  "cloudStorageRootPath": "/Users/example/Library/CloudStorage",
                  "exclusionPatterns": [],
                  "iCloudDriveRootPath": "/Users/example/Library/Mobile Documents",
                  "includeCloudStorage": false,
                  "includeHiddenFiles": false,
                  "treatPackagesAsDirectories": false
                }
                """.utf8)
        )

        func note(before: ScanOptions?, after: ScanOptions?) -> String? {
            let setup = ScanComparisonSetup(savedScans: [
                scan("a", day: 1, options: before), scan("b", day: 10, options: after),
            ])
            #expect(setup.canCompare)
            return setup.settingsNote(for: setup.earlier)
        }

        let different = "These scans used different settings, so some items may only look added or removed."
        #expect(note(before: ScanOptions(), after: ScanOptions()) == nil)
        #expect(note(before: ScanOptions(), after: packages) == different)
        #expect(note(before: legacy, after: ScanOptions()) == different)
        #expect(
            note(before: nil, after: ScanOptions())
                == "One of these scans doesn’t say which settings it used, so some items may only look added or removed.")
    }

    // MARK: Helpers

    private func ids(in setup: ScanComparisonSetup) -> [String: ScanComparisonCandidate.ID] {
        Dictionary(uniqueKeysWithValues: setup.scans.map { ($0.fileName, $0.id) })
    }

    // MARK: Dates

    @Test
    func datesShowTheTimeAndTheYearOnlyWhenNeeded() throws {
        // At noon here, so that the days are the same in every time zone.
        let noon = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12)))
        let day = noon.timeIntervalSince1970 / 86_400
        let later = scan(day: day, isCurrent: true)
        let sameDay = scan("same-day", day: day - 0.125)
        let sameYear = scan("same-year", day: day - 30)
        let lastYear = scan("last-year", day: day - 300)

        let dates = ScanComparisonText.dates(of: [sameDay, sameYear, lastYear, later], later: later)

        let short = Date.FormatStyle.dateTime.month(.abbreviated).day()
        #expect(dates[later.id] == later.scanDate.formatted(short.hour().minute()))
        #expect(dates[sameDay.id] == sameDay.scanDate.formatted(short.hour().minute()))
        #expect(dates[sameYear.id] == sameYear.scanDate.formatted(short))
        #expect(dates[lastYear.id] == lastYear.scanDate.formatted(short.year()))
    }

    private func scan(
        _ name: String = "",
        root: String = Self.home,
        day: Double,
        size: Int64 = 10,
        options: ScanOptions? = ScanOptions(),
        targetKind: ScanTargetKind = .folder,
        isCurrent: Bool = false,
        id: UUID = UUID(),
        directoryHint: URL.DirectoryHint = .notDirectory
    ) -> ScanComparisonCandidate {
        let date = Date(timeIntervalSince1970: day * 86_400)
        let made = makeComparisonSnapshot(
            rootPath: root, fileSize: size, startedAt: date, finishedAt: date,
            scanOptions: options, targetKind: targetKind
        )
        let snapshot = ScanSnapshot(
            id: id, target: made.target, treeStore: made.treeStore, startedAt: date, finishedAt: date,
            scanWarnings: [], isComplete: true, scanOptions: options
        )
        guard !isCurrent else { return ScanComparisonCandidate(snapshot: snapshot) }
        let url = URL(filePath: "/tmp/\(name).radixscan", directoryHint: directoryHint)
        return ScanComparisonCandidate(preview: try! makeArchivePreview(archiveURL: url, snapshot: snapshot))
    }
}

private extension ScanComparisonCandidate {
    var fileName: String { archiveURL?.deletingPathExtension().lastPathComponent ?? "current" }
}

private extension ScanComparisonSetup {
    var chosenNames: [String] { [earlier, later].compactMap { $0?.fileName } }
}

@MainActor
struct SavedSnapshotStoreTests {
    @Test
    func remembersTheLatestSnapshotsFirstAndOnce() {
        let persistence = TestSavedSnapshotPersistence()
        let store = SavedSnapshotStore(persistence: persistence, limit: 3)

        store.record([URL(filePath: "/tmp/a.radixscan"), URL(filePath: "/tmp/b.radixscan")])
        store.record([URL(filePath: "/tmp/c.radixscan")])
        store.record([URL(filePath: "/tmp/x/../a.radixscan", directoryHint: .isDirectory)])
        #expect(store.load().map(\.path) == ["/tmp/a.radixscan", "/tmp/c.radixscan", "/tmp/b.radixscan"])

        store.record([URL(filePath: "/tmp/d.radixscan")])
        #expect(store.load().map(\.lastPathComponent) == ["d.radixscan", "a.radixscan", "c.radixscan"])

        store.remove(URL(filePath: "/tmp/a.radixscan", directoryHint: .isDirectory))
        #expect(store.load().map(\.lastPathComponent) == ["d.radixscan", "c.radixscan"])

        store.clear()
        #expect(store.load().isEmpty)
    }

    @Test
    func persistsPathsInUserDefaults() throws {
        let suite = "SavedSnapshotStoreTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        SavedSnapshotStore(persistence: UserDefaultsSavedSnapshotPersistence(defaults: defaults))
            .record([URL(filePath: "/tmp/a.radixscan")])
        let reopened = SavedSnapshotStore(persistence: UserDefaultsSavedSnapshotPersistence(defaults: defaults))
        #expect(reopened.load().map(\.path) == ["/tmp/a.radixscan"])
        reopened.clear()
        #expect(defaults.object(forKey: "savedSnapshots") == nil)
    }

    @Test
    func findsOnlySnapshotsInAFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SavedSnapshotStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a.radixscan", "b.RADIXSCAN", "notes.txt", ".hidden.radixscan"] {
            try Data().write(to: folder.appending(path: name))
        }

        #expect(Set(SavedSnapshotStore.snapshots(inFolder: folder).map(\.lastPathComponent)) == ["a.radixscan", "b.RADIXSCAN"])
        #expect(SavedSnapshotStore.snapshots(inFolder: folder.appending(path: "missing")).isEmpty)
    }
}
