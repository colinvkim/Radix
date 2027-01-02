import Foundation
import Testing

@testable import RadixCore

struct ScanComparisonSetupTests {
    private static let home = "/Users/example"
    private static let homeLocation = ScanComparisonLocation(path: home, kind: .folder)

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
    func nothingIsChosenWhenNoFolderIsOnScreen() {
        var setup = ScanComparisonSetup()
        #expect(setup.scans.isEmpty)

        setup.addKnownScans([scan("only", root: "/Applications", day: 30)])
        #expect(setup.chosenNames.isEmpty)

        setup.addKnownScans([scan("old", day: 1), scan("new", day: 20)])
        #expect(setup.chosenNames.isEmpty)
        #expect(!setup.canCompare)
        #expect(setup.folders.map(\.title) == ["Applications", "example"])
        #expect(setup.folders.map { $0.scans.map(\.fileName) } == [["only"], ["new", "old"]])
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

    /// Versions of one scan have the same date. The names of their files say nothing.
    @Test(arguments: [("z", "a"), ("a", "z")])
    func versionsOfAScanAreInTheOrderTheyWereSaved(names: (original: String, cleaned: String)) {
        let id = UUID()
        let original = scan(names.original, day: 30, size: 90, id: id, savedAt: 100)
        let cleaned = scan(names.cleaned, day: 30, size: 10, id: id, savedAt: 200)
        for scans in [[original, cleaned], [cleaned, original]] {
            let setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: scans)
            #expect(setup.chosenNames == [names.original, names.cleaned])
        }
        #expect(original.isBeforeCleanup(of: cleaned))
        #expect(!cleaned.isBeforeCleanup(of: original))

        // Also when one of them is opened, which isn't the latest version then.
        let opened = ScanComparisonSetup(
            currentScan: scan(names.original, day: 30, size: 90, isCurrent: true, id: id, savedAt: 100),
            savedScans: [original, cleaned])
        #expect(opened.chosenNames == ["current", names.cleaned])
    }

    /// The file that the scan on screen was opened from can be replaced with a later version.
    @Test
    func replacedFileOfTheOpenScanIsAnotherScan() {
        let id = UUID()
        let current = scan("a", day: 30, size: 90, isCurrent: true, id: id, savedAt: 100)
        let unchanged = ScanComparisonSetup(currentScan: current, savedScans: [scan("a", day: 30, size: 90, id: id, savedAt: 100)])
        #expect(unchanged.scans.count == 1)
        let replaced = ScanComparisonSetup(currentScan: current, savedScans: [scan("a", day: 30, size: 10, id: id, savedAt: 200)])
        #expect(replaced.chosenNames == ["current", "a"])
    }

    /// Radix may have removed files from the scan, which keeps its ID and date.
    @Test
    func fileWithOtherContentsIsNotTheListedScan() throws {
        let url = URL(filePath: "/tmp/a.radixscan")
        let snapshot = makeComparisonSnapshot(rootPath: Self.home, fileSize: 10)
        let listed = ScanComparisonCandidate(preview: try makeArchivePreview(archiveURL: url, snapshot: snapshot, digest: "x"))
        #expect(listed.matches(try makeArchiveImportResult(archiveURL: url, snapshot: snapshot, digest: "x")))
        #expect(!listed.matches(try makeArchiveImportResult(archiveURL: url, snapshot: snapshot, digest: "y")))
    }

    @Test(arguments: [true, false])
    func choosingAReplacedFileAgainReadsItAgain(isSameScan: Bool) {
        let id = UUID()
        var setup = ScanComparisonSetup()
        setup.addKnownScans([scan("a", day: 3, size: 90, id: id, digest: "x"), scan("b", day: 10)])
        setup.choose(ids(in: setup)["a"]!, as: .earlier)
        setup.choose(ids(in: setup)["b"]!, as: .later)

        setup.addChosenScans([scan("a", day: 3, size: 10, id: isSameScan ? id : UUID(), digest: "y")], as: .earlier)

        #expect(setup.scans.count == 2)
        #expect(setup.chosenNames == ["a", "b"])
        #expect(setup.earlier?.totalAllocatedSize == 10)
        #expect(setup.errorMessage == nil)
    }

    @Test
    func versionOnScreenIsChosenAgain() {
        let id = UUID()
        let versions = [90, 50, 10].enumerated().map { index, size in
            scan("v\(index)", day: 10, size: Int64(size), id: id, savedAt: Double(index))
        }
        var setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: versions)
        #expect(setup.chosenNames == ["v1", "v2"])
        setup.chooseAgain(before: versions[0], after: versions[2])
        #expect(setup.chosenNames == ["v0", "v2"])
    }

    @Test
    func onlyFilesWithTheSameContentsAreCopies() {
        let id = UUID()
        let first = scan("first", day: 1, id: id, digest: "x")
        #expect(first.isSameScan(as: scan("copy", day: 1, id: id, digest: "x")))
        // A renamed file changes neither the size nor the counts.
        #expect(!first.isSameScan(as: scan("renamed", day: 1, id: id, digest: "y")))
        #expect(ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: [first, scan("renamed", day: 1, id: id, digest: "y")]).canCompare)
    }

    @Test
    func manyLocationsAreFast() {
        let scans = (0..<3_000).map { scan("\($0)", root: "/folder\($0)", day: Double($0)) }
        let duration = ContinuousClock().measure {
            #expect(ScanComparisonSetup(savedScans: scans).folders.count == 3_000)
        }
        #expect(duration < .seconds(1))
    }

    // MARK: Choosing

    @Test
    func choosingALaterScanKeepsTheEarlierOneWhilePossible() {
        var setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20)])
        let ids = ids(in: setup)
        setup.chooseEarlier(ids["a"])
        #expect(setup.earlier?.fileName == "a")

        setup.chooseLater(ids["b"])
        #expect(setup.chosenNames == ["a", "b"])

        // Nothing is older than the oldest scan, so it isn't offered.
        #expect(setup.laterScans.map(\.fileName) == ["c", "b"])
        setup.chooseLater(ids["a"])
        #expect(setup.chosenNames == ["a", "b"])
    }

    @Test
    func onlyAnOlderScanOfTheSameLocationCanBeTheEarlierOne() {
        var setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: [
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
        let (a, b, c) = (scan("a", day: 1), scan("b", day: 10), scan("c", day: 20))

        var middle = ScanComparisonSetup(currentScan: scan("open", day: 10, isCurrent: true))
        middle.addKnownScans([a, c])
        #expect(middle.chosenNames == ["a", "current"])
        #expect(middle.laterScans.map(\.fileName) == ["c", "current"])
        middle.chooseLater(c.id)
        #expect(middle.chosenNames == ["current", "c"])
        #expect(middle.earlierScans.map(\.fileName) == ["current"])

        var oldest = ScanComparisonSetup(currentScan: scan("open", day: 0, isCurrent: true))
        oldest.addKnownScans([a, b, c])
        #expect(oldest.chosenNames == ["current", "c"])
        #expect(oldest.earlierScans.map(\.fileName) == ["current"])
        oldest.chooseLater(b.id)
        #expect(oldest.chosenNames == ["current", "b"])
        oldest.chooseEarlier(a.id)
        #expect(oldest.chosenNames == ["current", "b"])
        oldest.addChosenScans([a])
        #expect(oldest.chosenNames == ["current", "a"])
    }

    @Test
    func openSnapshotStaysWhenOnlyAnotherFolderIsKnown() {
        var setup = ScanComparisonSetup(currentScan: scan(day: 10, isCurrent: true))
        setup.addKnownScans([scan("x", root: "/Volumes/Backup", day: 1), scan("y", root: "/Volumes/Backup", day: 2)])
        #expect(setup.later?.isCurrentScan == true)
        #expect(!setup.canCompare)
        #expect(setup.scans.count == 1)
    }

    @Test
    func waitsForAFileThatTheUserAskedFor() {
        var setup = ScanComparisonSetup()
        setup.addKnownScans([scan("a", day: 1), scan("b", day: 2)])
        #expect(!setup.isLoadingChoice)

        let first = setup.beginChoice(isLoading: true)
        #expect(setup.isLoadingChoice)
        setup.addKnownScans([scan("c", day: 3)])
        #expect(setup.isLoadingChoice)
        setup.addChosenScans([], choice: first)
        #expect(!setup.isLoadingChoice)

        _ = setup.beginChoice(isLoading: true)
        setup.choose(ids(in: setup)["a"]!, as: .earlier)
        #expect(!setup.isLoadingChoice)
    }

    /// A file that is slow to read must not replace what was chosen after it.
    @Test
    func newerChoiceWinsOverASlowFile() {
        var setup = ScanComparisonSetup(
            currentScan: scan(day: 30, isCurrent: true), savedScans: [scan("a", day: 1), scan("b", day: 10)])
        let slow = setup.beginChoice()
        let fast = setup.beginChoice()
        setup.addChosenScans([scan("fast", day: 5)], choice: fast)
        setup.addChosenScans([scan("slow", day: 6)], choice: slow)
        #expect(setup.earlier?.fileName == "fast")
        #expect(setup.scans.count == 5)

        // Nor do scans that Radix finds later, or the comparison on screen.
        setup.addKnownScans([scan("c", day: 20)])
        setup.chooseAgain(before: scan("a", day: 1), after: scan(day: 30, isCurrent: true))
        #expect(setup.earlier?.fileName == "fast")
    }

    @Test
    func choosingAgainStartsFromTheScansOnScreen() {
        let known = [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20)]
        var setup = ScanComparisonSetup(fixedLocation: Self.homeLocation)
        setup.addKnownScans(known)
        setup.chooseAgain(before: known[0], after: known[1])
        #expect(setup.chosenNames == ["a", "b"])

        // One of them is gone.
        setup.chooseAgain(before: scan("gone", day: 0), after: known[2])
        #expect(setup.chosenNames == ["a", "b"])

        setup.chooseLater(known[2].id)
        setup.chooseAgain(before: known[0], after: known[1])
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
        var setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: [scan("a", day: 1), scan("b", day: 10)])
        setup.addChosenScans([scan("c", day: 20)])

        // The scan that was the later one is what the new scan is compared with.
        #expect(setup.chosenNames == ["b", "c"])
    }

    @Test
    func twoScansOfAnotherLocationAddedTogetherAreCompared() {
        var setup = ScanComparisonSetup(savedScans: [scan("a", day: 1), scan("b", day: 2)])
        setup.addChosenScans([
            scan("backup old", root: "/Volumes/Backup", day: 5), scan("backup new", root: "/Volumes/Backup", day: 6),
        ])

        #expect(setup.chosenNames == ["backup old", "backup new"])
        #expect(setup.later?.location.path == "/Volumes/Backup")
    }

    @Test
    func scanOfAnotherLocationIsRefusedWhenTheLocationStays() {
        var setup = ScanComparisonSetup(currentScan: scan(day: 30, isCurrent: true), savedScans: [scan("a", day: 1)])
        let names = setup.chosenNames
        setup.addChosenScans([scan("backup", root: "/Volumes/Backup", day: 5)])
        #expect(setup.chosenNames == names)
        #expect(setup.scans.count == 2)
        #expect(setup.errorMessage == "“backup.radixscan” is a scan of “Backup”, not “example”.")

        // The others are still added.
        setup.addChosenScans([scan("elsewhere", root: "/tmp/example", day: 6), scan("b", day: 2)])
        #expect(setup.earlier?.fileName == "b")
        #expect(setup.errorMessage == "“elsewhere.radixscan” is a scan of “/tmp/example”, not “/Users/example”.")

        setup.addChosenScans([scan("c", day: 3)])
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

    // MARK: Folders

    @Test
    func bothScansCanBeChosenFromAnyFolder() {
        var setup = ScanComparisonSetup(savedScans: [
            scan("a", day: 1), scan("b", day: 10), scan("c", day: 20), scan("only", root: "/Applications", day: 30),
        ])
        let ids = ids(in: setup)
        setup.choose(ids["b"]!, as: .earlier)
        #expect(setup.earlier?.fileName == "b")
        #expect(setup.later == nil)
        #expect(!setup.canCompare)

        setup.choose(ids["c"]!, as: .later)
        #expect(setup.chosenNames == ["b", "c"])
        #expect(setup.canCompare)

        // The older one is always the earlier one, whichever menu it was chosen in.
        setup.choose(ids["a"]!, as: .later)
        #expect(setup.chosenNames == ["a", "b"])
        setup.choose(ids["c"]!, as: .earlier)
        #expect(setup.chosenNames == ["b", "c"])

        // Two folders can't be compared, so the other side is empty again.
        setup.choose(ids["only"]!, as: .later)
        #expect(setup.earlier == nil)
        #expect(setup.later?.fileName == "only")

        // Scans that are found later don't change it.
        setup.addKnownScans([scan("older", root: "/Applications", day: 2)])
        #expect(setup.chosenNames == ["only"])
    }

    @Test
    func addedSnapshotsFillTheEmptySides() {
        let b = scan("b", day: 10)
        var setup = ScanComparisonSetup(savedScans: [scan("listed", day: 5)])
        setup.addChosenScans([b])
        #expect(setup.earlier?.fileName == "b")
        #expect(setup.later == nil)

        setup.addChosenScans([b])
        #expect(setup.errorMessage != nil)
        setup.addChosenScans([scan("a", day: 1)])
        #expect(setup.chosenNames == ["a", "b"])
        #expect(setup.errorMessage == nil)

        setup.addChosenScans([scan("c", day: 20)])
        #expect(setup.chosenNames == ["a", "c"])
        setup.addChosenScans([scan("x", root: "/Applications", day: 3)])
        #expect(setup.chosenNames == ["x"])
    }

    @Test
    func aFileGoesToTheSideItWasPickedFor() {
        let b = scan("b", day: 10)
        var setup = ScanComparisonSetup()
        setup.addChosenScans([b], as: .later)
        #expect(setup.earlier == nil)
        #expect(setup.later?.fileName == "b")

        // The same scan on both sides says why that isn't possible.
        setup.addChosenScans([b], as: .earlier)
        #expect(setup.later?.fileName == "b")
        #expect(setup.errorMessage != nil)

        setup.addChosenScans([scan("a", day: 1)], as: .earlier)
        #expect(setup.chosenNames == ["a", "b"])
        setup.addChosenScans([scan("c", day: 20)], as: .later)
        #expect(setup.chosenNames == ["a", "c"])
    }

    @Test
    func removingAChosenScanLeavesItsSideEmpty() {
        var setup = ScanComparisonSetup()
        setup.addChosenScans([scan("a", day: 1), scan("b", day: 10)])
        setup.remove(ids(in: setup)["b"]!)
        #expect(setup.earlier?.fileName == "a")
        #expect(setup.later == nil)
    }

    @Test
    func foldersWithTheSameNameShowTheirPaths() {
        let setup = ScanComparisonSetup(savedScans: [
            scan("a1", root: "/a/Photos", day: 1), scan("a2", root: "/a/Photos", day: 2),
            scan("b1", root: "/b/Photos", day: 1), scan("b2", root: "/b/Photos", day: 2),
        ])
        #expect(setup.folders.map(\.title) == ["/a/Photos", "/b/Photos"])
    }

    @Test
    func menusAndTheSummarySayWhatIsDifferent() {
        let id = UUID()
        let old = scan("old", day: 1, size: 5)
        let before = scan("before", day: 30, size: 90, id: id, savedAt: 1)
        let after = scan("after", day: 30, size: 10, id: id, savedAt: 2)
        let titles = ScanComparisonText.menuTitles(of: [after, before, old])
        #expect(Set(titles.values).count == 3)
        #expect(titles[before.id]?.hasSuffix(RadixFormatters.size(90)) == true)
        #expect(titles[old.id]?.contains("·") == false)

        #expect(ScanComparisonText.change(from: old, to: before) == "\(ScanComparisonText.signedSize(85)) in 29 days")
        #expect(ScanComparisonText.change(from: before, to: after) == ScanComparisonText.signedSize(-80))
        #expect(ScanComparisonText.change(from: old, to: scan("same", day: 9, size: 5)) == "Same size")
    }

    // MARK: Removing

    @Test
    func removingTheEarlierScanChoosesTheOneAfterIt() {
        var setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20), scan("d", day: 30)])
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
        var setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: [scan("a", day: 1), scan("b", day: 10), scan("c", day: 20)])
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
            let setup = ScanComparisonSetup(fixedLocation: Self.homeLocation, savedScans: [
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
        savedAt: Double = 3,
        digest: String = "checksum",
        directoryHint: URL.DirectoryHint = .notDirectory
    ) -> ScanComparisonCandidate {
        let date = Date(timeIntervalSince1970: day * 86_400)
        let made = makeComparisonSnapshot(
            rootPath: root, fileSize: size, startedAt: date, finishedAt: date,
            scanOptions: options, targetKind: targetKind
        )
        let snapshot = ScanSnapshot(
            id: id, target: made.target, treeStore: made.treeStore, startedAt: date, finishedAt: date,
            scanWarnings: [], isComplete: true, scanOptions: options,
            // A name means that the scan on screen was opened from a file.
            source: isCurrent && !name.isEmpty ? .imported(ImportedSnapshotContext(
                sourceURL: URL(filePath: "/tmp/\(name).radixscan"), exportedAt: Date(timeIntervalSince1970: savedAt),
                pathMode: .absolute, liveActionCapability: .pathValidation
            )) : .live
        )
        guard !isCurrent else { return ScanComparisonCandidate(snapshot: snapshot) }
        let url = URL(filePath: "/tmp/\(name).radixscan", directoryHint: directoryHint)
        return ScanComparisonCandidate(preview: try! makeArchivePreview(
            archiveURL: url, snapshot: snapshot, exportedAt: Date(timeIntervalSince1970: savedAt), digest: digest
        ))
    }
}

private extension ScanComparisonCandidate {
    var fileName: String { isCurrentScan ? "current" : fileURL?.deletingPathExtension().lastPathComponent ?? "" }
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

        store.record([URL(filePath: "/tmp/d.radixscan"), URL(filePath: "/tmp/d.radixscan")])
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
