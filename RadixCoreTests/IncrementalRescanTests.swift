import Darwin
import Foundation
import os
import Testing
@testable import RadixCore

/// Runs one test at a time: they write many files, which would hold the threads that
/// tests elsewhere wait for.
@Suite(.serialized)
struct IncrementalRescanTests {
    @Test(arguments: 1...6)
    func testRandomChangesMatchFullScan(seed: UInt64) async throws {
        let disk = try TestDisk(kind: seed.isMultiple(of: 2) ? .folder : .volume)
        defer { disk.remove() }
        var random = SplitMix(state: seed)
        for folder in 0..<8 {
            for file in 0..<6 { try disk.write("d\(folder)/f\(file)", bytes: Int(random.next() % 40_000)) }
        }
        try disk.write("d0/deep/er/f", bytes: 9_000)
        // Enough unchanged files to keep the changes a small part of the disk.
        for file in 0..<300 { try disk.write("still/f\(file)", bytes: 0) }
        try disk.write("Thing.app/Contents/binary", bytes: 30_000)
        try disk.write("d1/Other.app/Contents/binary", bytes: 30_000)
        var current = try await disk.fullScan()

        for _ in 0..<6 {
            for _ in 0..<Int(random.next() % 8 + 1) { try disk.changeSomething(using: &random) }
            let (updated, modes) = try await disk.rescan(from: current)
            let expected = try await disk.fullScan()
            // Linking to a file hidden in a package is the one change that can't be followed.
            #expect(
                modes == [.incremental] || modes == [.incremental, .fullFallback(.sharedAllocationTopologyChanged)],
                "seed \(seed)")
            try expectSameScan(updated, expected, "seed \(seed)")
            current = updated
        }
    }

    /// A folder rescan reads only that folder, but its files can share storage with others.
    @Test(arguments: 1...6)
    func testRescannedFolderMatchesFullScan(seed: UInt64) async throws {
        let disk = try TestDisk(kind: seed.isMultiple(of: 2) ? .folder : .volume)
        defer { disk.remove() }
        var random = SplitMix(state: seed)
        for folder in 0..<4 {
            for file in 0..<6 { try disk.write("d\(folder)/f\(file)", bytes: Int(random.next() % 40_000)) }
        }
        try disk.write("d1/Other.app/Contents/binary", bytes: 30_000)
        try disk.write("d0/Inner.app/Contents/binary", bytes: 30_000)
        for file in 0..<300 { try disk.write("still/f\(file)", bytes: 0) }
        var current = try await disk.fullScan()

        var fallbackCount = 0
        for _ in 0..<12 {
            for _ in 0..<Int(random.next() % 5 + 1) { try disk.changeSomething(in: "d0", using: &random) }
            let updated: ScanSnapshot
            do {
                updated = try await disk.rescanFolder("d0", from: current)
            } catch ScanSnapshotTransformError.needsRescanOfOtherFolders {
                // The other path of a linked file can be hidden in a package.
                let rescan = try await disk.rescan(from: current)
                try expectSameScan(rescan.snapshot, try await disk.fullScan(), "seed \(seed)", ignoresSharingLabel: true)
                fallbackCount += 1
                current = rescan.snapshot
                continue
            }
            // Nothing in the folder tells of a clone that was deleted again.
            try expectSameScan(updated, try await disk.fullScan(), "seed \(seed)", ignoresSharingLabel: true)
            current = updated
        }
        #expect(fallbackCount < 6, "seed \(seed)")
    }

    @Test
    func testRescannedFolderFindsSourceOfLinkedClone() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/original", bytes: 90_000)
        try disk.write("b/Files.app/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.clone("a/original", "b/Files.app/one")
        try disk.link("b/Files.app/one", "b/Files.app/two")

        try expectSameScan(try await disk.rescanFolder("b", from: baseline), try await disk.fullScan())
    }

    /// Looking up a file by number gives only one of its paths, which may not be part of the scan.
    @Test(arguments: [true, false], [true, false])
    func testRescannedFolderFindsHiddenSourceWithPathElsewhere(isKnownLink: Bool, looksUpOtherPath: Bool) async throws {
        let disk = try TestDisk()
        let elsewhere = try TestDisk()
        defer { disk.remove(); elsewhere.remove() }
        try disk.write("a/file", bytes: 1_000)
        try disk.write("b/Files.app/source", bytes: 90_000)
        func link() throws {
            try #require(Darwin.link(disk.path("b/Files.app/source"), elsewhere.path("link")) == 0)
        }
        if isKnownLink { try link() }
        let baseline = try await disk.fullScan()
        if !isKnownLink { try link() }
        try disk.clone("b/Files.app/source", "a/clone")
        // The last path that was used is the one that a lookup gives.
        var status = stat()
        try #require(lstat(looksUpOtherPath ? elsewhere.path("link") : disk.path("b/Files.app/source"), &status) == 0)

        do {
            let updated = try await disk.rescanFolder("a", from: baseline)
            try expectSameScan(updated, try await disk.fullScan())
        } catch ScanSnapshotTransformError.needsRescanOfOtherFolders {
            #expect(!isKnownLink)
        }
    }

    /// These have no clones, and exFAT has no hard links either.
    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["RADIX_MOUNT_TESTS"] == "1",
            "Set RADIX_MOUNT_TESTS=1 to mount a RAM disk. macOS asks for access to each new volume."),
        arguments: ["hfs", "exfat"])
    func testRandomChangesOnOtherFileSystems(fileSystem: String) async throws {
        let mount = try TestDisk()
        defer { mount.remove() }
        let mounted = try await RAMDiskVolume(
            mountedAt: URL(filePath: mount.target.id), fileSystem: fileSystem, megabytes: 64)
        defer { mounted.detach() }
        let disk = TestDisk(
            root: URL(filePath: mount.path("folder"), directoryHint: .isDirectory), kind: .folder,
            supportsClones: false, supportsHardLinks: fileSystem == "hfs")
        try FileManager.default.createDirectory(atPath: disk.target.id, withIntermediateDirectories: false)
        var random = SplitMix(state: 1)
        for folder in 0..<8 {
            for file in 0..<6 { try disk.write("d\(folder)/f\(file)", bytes: Int(random.next() % 40_000)) }
        }
        // exFAT gives an empty file another number each time it is looked up.
        for file in 0..<300 { try disk.write("still/f\(file)", bytes: 1) }
        var current = try await disk.fullScan()

        for _ in 0..<40 {
            for _ in 0..<Int(random.next() % 8 + 1) { try disk.changeSomething(using: &random) }
            let (updated, modes) = try await disk.rescan(from: current)
            #expect(modes == [.incremental])
            let expected = try await disk.fullScan()
            if fileSystem == "hfs" { try expectSameScan(updated, expected) }
            // The date that exFAT gives for a folder depends on how it is read.
            #expect(sizes(in: updated) == sizes(in: expected), "\(fileSystem)")
            current = updated
        }
    }

    /// Folders come and go while they are read. The log tells the next rescan about it.
    @Test(arguments: 1...6)
    func testNextRescanCorrectsChangesDuringRescan(seed: UInt64) async throws {
        let disk = try TestDisk(kind: seed.isMultiple(of: 2) ? .folder : .volume)
        defer { disk.remove() }
        var random = SplitMix(state: seed)
        for folder in 0..<8 {
            for file in 0..<6 { try disk.write("d\(folder)/f\(file)", bytes: Int(random.next() % 40_000)) }
        }
        for file in 0..<300 { try disk.write("still/f\(file)", bytes: 0, logs: false) }
        try disk.write("d1/Other.app/Contents/binary", bytes: 30_000)
        var current = try await disk.fullScan()

        for _ in 0..<6 {
            for _ in 0..<4 { try disk.changeSomething(using: &random) }
            var concurrent = SplitMix(state: random.next())
            current = try await disk.rescan(from: current, whileRunning: { disk in
                for _ in 0..<4 {
                    usleep(UInt32(concurrent.next() % 1_500))
                    if concurrent.next() % 3 == 0 {
                        try disk.hideForAMoment("d\(concurrent.next() % 8)", using: &concurrent)
                    } else {
                        try disk.changeSomething(using: &concurrent)
                    }
                }
            }).snapshot
            let (updated, _) = try await disk.rescan(from: current)
            try expectSameScan(updated, try await disk.fullScan(), "seed \(seed)")
            current = updated
        }
    }

    @Test(arguments: [ScanTargetKind.volume, .folder])
    func testSpaceMovesToRemainingCopies(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        try disk.write("a/clone", bytes: 40_000)
        try disk.clone("a/clone", "b/clone")
        try disk.write("a/link", bytes: 80_000)
        try disk.link("a/link", "b/link")
        try disk.write("a/single", bytes: 120_000)
        let baseline = try await disk.fullScan()
        #expect(baseline.treeStore.node(id: disk.path("b"))?.allocatedSize == 0)

        try disk.delete("a/clone")
        try disk.delete("a/link")
        try disk.link("a/single", "c/second")
        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        #expect(try #require(updated.treeStore.node(id: disk.path("b"))).allocatedSize >= 120_000)
        #expect(updated.treeStore.node(id: disk.path("c"))?.allocatedSize == 0)
        #expect(updated.treeStore.node(id: disk.path("a/single"))?.linkCount == 2)
        try expectSameScan(updated, try await disk.fullScan())
    }

    /// Neither write is in the change log, as for files that stay open.
    @Test(arguments: [true, false])
    func testFindsWritesMissingFromTheLog(isKnownToBeOpen: Bool) async throws {
        let disk = try TestDisk(kind: isKnownToBeOpen ? .folder : .volume)
        defer { disk.remove() }
        try disk.write("logs/open.log", bytes: 1_000)
        try disk.write("Library.photoslibrary/database", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.write("logs/open.log", bytes: 90_000, logs: false)
        let changed = ["logs/open.log"] + (isKnownToBeOpen ? ["Library.photoslibrary/database"] : [])
        if isKnownToBeOpen { try disk.write("Library.photoslibrary/database", bytes: 70_000, logs: false) }

        let (updated, modes) = try await disk.rescan(
            from: baseline,
            openFiles: isKnownToBeOpen ? changed : [],
            checksRecentFiles: !isKnownToBeOpen
        )

        #expect(modes == [.incremental])
        #expect(updated.treeStore.node(id: disk.path("logs/open.log"))?.logicalSize == 90_000)
        try expectSameScan(updated, try await disk.fullScan())
    }

    /// The log names the path that a file was changed through, not its others.
    @Test(arguments: [true, false])
    func testFollowsFileChangedThroughUnknownPath(isExcluded: Bool) async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        disk.options.exclusionPatterns = ["build"]
        try disk.write("src/data", bytes: 20_000)
        try disk.write("src/original", bytes: 40_000)
        try disk.write("Thing.app/data", bytes: 1_000)
        if isExcluded { try disk.link("src/data", "build/data") }
        let baseline = try await disk.fullScan()

        if isExcluded {
            try disk.write("build/data", bytes: 90_000)
        } else {
            try disk.withTemporaryLink(to: "src/data") { try disk.write($0, bytes: 90_000) }
            try disk.withTemporaryLink(to: "Thing.app/data") { try disk.write($0, bytes: 70_000) }
            try disk.withTemporaryLink(to: "src/original") { try disk.clone($0, "src/copy") }
        }
        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        #expect(updated.treeStore.node(id: disk.path("src/data"))?.logicalSize == 90_000)
        try expectSameScan(updated, try await disk.fullScan())
    }

    @Test(arguments: [ScanTargetKind.volume, .folder])
    func testHardLinksShareMetadata(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        try disk.write("a/file", bytes: 1_000)
        try disk.link("a/file", "b/file")
        try disk.write("a/empty", bytes: 0)
        try disk.link("a/empty", "Thing.app/empty")
        let baseline = try await disk.fullScan()

        chmod(disk.path("a/file"), 0)
        disk.log("a/file", [.itemMetadataModified, .itemIsFile], fileID: 0)
        // Grows without taking up space.
        truncate(disk.path("a/empty"), 500_000)
        disk.log("a/empty", [.itemModified, .itemIsFile], fileID: 0)
        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        #expect(updated.treeStore.node(id: disk.path("b/file"))?.isAccessible == false)
        #expect(updated.treeStore.node(id: disk.path("Thing.app"))?.logicalSize == 500_000)
        try expectSameScan(updated, try await disk.fullScan())
    }

    @Test
    func testFindsFolderThatBecameReadable() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        let locked = ["a/locked", "Thing.app/Contents/locked"]
        try disk.write("Thing.app/file", bytes: 1_000)
        for folder in locked {
            try disk.write(folder + "/file", bytes: 9_000)
            chmod(disk.path(folder), 0)
        }
        let baseline = try await disk.fullScan()
        #expect(baseline.scanWarnings.count == 2)

        for folder in locked { chmod(disk.path(folder), 0o755) }
        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        #expect(updated.scanWarnings.isEmpty)
        try expectSameScan(updated, try await disk.fullScan())
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["RADIX_MOUNT_TESTS"] == "1",
        "Set RADIX_MOUNT_TESTS=1 to mount a RAM disk. macOS asks for access to each new volume."))
    func testLeavesOutOtherDisks() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/mount/hidden", bytes: 1_000)
        let uncovered = try await disk.fullScan()
        let mounted: RAMDiskVolume
        do {
            mounted = try await RAMDiskVolume(mountedAt: URL(filePath: disk.path("a/mount")))
        } catch {
            try Test.cancel("This test needs to mount a RAM disk: \(error)")
        }
        defer { mounted.detach() }

        // The volume's own root is a mount point, too.
        let volume = TestDisk(root: URL(filePath: disk.path("a/mount"), directoryHint: .isDirectory))
        try volume.write("file", bytes: 1_000)
        let (reread, modes) = try await volume.rescan(
            from: try await volume.fullScan().adding(warningsAbout: [volume.target.id]),
            engine: ScanEngine(volumeFileSystemTypeProvider: { _ in "apfs" })
        )
        #expect(modes == [.incremental])
        #expect(reread.scanWarnings.isEmpty)

        disk.log("a/mount", [.itemMetadataModified, .itemIsDirectory])
        let (coveredDespiteWarning, _) = try await disk.rescan(
            from: uncovered.adding(warningsAbout: [disk.path("a/mount")]))
        #expect(coveredDespiteWarning.treeStore.node(id: disk.path("a/mount/hidden")) == nil)
        let (covered, _) = try await disk.rescan(from: uncovered)
        #expect(covered.treeStore.node(id: disk.path("a/mount/hidden")) == nil)
        try expectSameScan(covered, try await disk.fullScan())

        let baseline = try await disk.fullScan()
        #expect(try await disk.rescan(from: baseline).modes == [.incremental, .incrementalNoChanges])
        #expect(baseline.scanWarnings.map(\.path) == [disk.path("a/mount")])

        try await Task.sleep(for: .seconds(1.1))
        try disk.write("a/mount/other", bytes: 50_000)
        let (updated, _) = try await disk.rescan(from: baseline)
        #expect(updated.treeStore.node(id: disk.path("a/mount/other")) == nil)
        try expectSameScan(updated, try await disk.fullScan())

        try disk.write("a/file", bytes: 1_000)
        let (again, _) = try await disk.rescan(from: updated)
        try expectSameScan(again, try await disk.fullScan())
    }

    /// Part of a larger scan that already covers the folder.
    @Test
    func testRescansPartOfLargerScan() async throws {
        let whole = try TestDisk()
        defer { whole.remove() }
        try whole.write("part/a/file", bytes: 20_000)
        try whole.link("part/a/file", "other/link")
        try whole.write("other/file", bytes: 1_000)
        let part = TestDisk(
            root: URL(filePath: whole.path("part"), directoryHint: .isDirectory), kind: .folder)
        let baseline = try #require(try await whole.fullScan().scoped(to: part.target, cancellationCheck: {}))
            .with(id: UUID(), incrementalCheckpoint: try await part.fullScan().incrementalCheckpoint)
        try part.write("a/new", bytes: 1_000)

        let (updated, modes) = try await part.rescan(from: baseline, relisting: [whole.path("other")])

        #expect(modes == [.incremental])
        #expect(updated.treeStore.node(id: whole.path("other")) == nil)
        try expectSameScan(updated, try await part.fullScan())
    }

    /// Files are often moved out of folders that a scan doesn't cover.
    @Test
    func testRelistingElsewhereReadsNothing() async throws {
        let disk = try TestDisk(kind: .folder)
        defer { disk.remove() }
        disk.options.exclusionPatterns = ["build"]
        try disk.write("a/file", bytes: 1_000)
        try disk.write("build/file", bytes: 1_000)
        let baseline = try await disk.fullScan()

        let elsewhere = ["/", "/private/tmp", disk.target.id + "2/a", disk.path("build")]
        #expect(try await disk.rescan(from: baseline, relisting: elsewhere).modes == [.incremental, .incrementalNoChanges])
        #expect(try await disk.rescan(from: baseline, relisting: [disk.path("a")]).modes == [.incremental])
    }

    /// Changes made under the other name are logged elsewhere.
    @Test
    func testRenamedScanFolderNeedsFullScan() async throws {
        let disk = try TestDisk(kind: .folder)
        defer { disk.remove() }
        try disk.write("a/b/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.write("a/b/new", bytes: 50_000, logs: false)
        disk.log("", [.itemRenamed, .itemIsDirectory])

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental, .fullFallback(.changedScanRoot)])
        try expectSameScan(updated, try await disk.fullScan())
    }

    /// It doesn't tell which linked files are among the changes.
    @Test(arguments: [ScanTargetKind.volume, .folder])
    func testMergedEventNeedsFullScan(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        for index in 0..<20 { try disk.write("top/store/f\(index)", bytes: 5_000) }
        for index in 0..<40 { try disk.write("still/f\(index)", bytes: 0) }
        try disk.link("top/store/f3", "working/.alias")
        disk.options = ScanOptions(includeHiddenFiles: false)
        disk.options.autoSummarizeMinFileCount = 20
        disk.options.autoSummarizeMaxAverageFileSize = 100_000
        let baseline = try await disk.fullScan()
        #expect(baseline.treeStore.node(id: disk.path("top/store"))?.isAutoSummarized == true)
        try disk.write("working/.alias", bytes: 90_000, logs: false)
        disk.log("working", [.mustScanSubdirectories, .itemIsDirectory])

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental, .fullFallback(.eventHistoryUnavailable)])
        #expect(updated.treeStore.node(id: disk.path("top/store"))?.logicalSize == 185_000)
    }

    @Test
    func testChangeToExcludedFileReadsNothing() async throws {
        let disk = try TestDisk(kind: .folder)
        defer { disk.remove() }
        disk.options.includeHiddenFiles = false
        for index in 0..<50 { try disk.write("f\(index)", bytes: 0) }
        try disk.write(".DS_Store", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.write(".DS_Store", bytes: 2_000)

        #expect(try await disk.rescan(from: baseline).modes == [.incremental, .incrementalNoChanges])
    }

    @Test
    func testManyChangesNeedFullScan() async throws {
        let disk = try TestDisk(kind: .folder)
        defer { disk.remove() }
        for index in 0..<50 { try disk.write("a/f\(index)", bytes: 0) }
        let baseline = try await disk.fullScan()
        try disk.write("a/new", bytes: 0)

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental, .fullFallback(.incrementalWorkTooBroad)])
        try expectSameScan(updated, try await disk.fullScan())
    }

    /// A slash and the mark after it form a single `Character`.
    @Test
    func testExclusionSeparatesNamesStartingWithCombiningMark() {
        let matcher = ScanExclusionMatcher(patterns: ["p*x"], rootPath: "/scan")
        func excludes(_ path: String) -> Bool {
            matcher.excludesKnownNormalizedPathOrAncestor(
                path, below: "/scan", isDirectory: true, includeHiddenFiles: true)
        }
        #expect(!excludes("/scan/p/\u{301}x"))
        #expect(excludes("/scan/a/pqx"))
        #expect(excludes("/scan/pax/\u{301}y"))
        for isCaseSensitive in [true, false] {
            let matcher = ScanExclusionMatcher(
                patterns: ["*/x"], rootPath: "/scan", volumeSupportsCaseSensitiveNames: isCaseSensitive)
            #expect(matcher.excludesKnownNormalizedPath("/scan/\u{301}d/x", isDirectory: false))
            #expect(matcher.excludesKnownNormalizedPath("/scan/d/x", isDirectory: false))
            #expect(!matcher.excludesKnownNormalizedPath("/other/d/x", isDirectory: false))
        }
    }

    /// macOS doesn't log every change to a folder, but its date tells.
    @Test
    func testFindsChangedFolderByItsDate() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/b/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.write("a/b/unlogged", bytes: 50_000, logs: false)
        try disk.write("a/logged", bytes: 1_000)

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        #expect(updated.treeStore.node(id: disk.path("a/b/unlogged")) != nil)
        try expectSameScan(updated, try await disk.fullScan())
    }

    @Test
    func testFolderVanishingDuringRescanIsLeftOut() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.write("a/new1/file", bytes: 1_000)
        try disk.write("a/new2/file", bytes: 1_000)
        let folder = disk.path("a")
        // Reading the first new folder removes the second, which was listed already.
        let engine = ScanEngine(directoryContents: { url, keys, options, cancellationCheck in
            let contents = try ScanEngine.defaultDirectoryContents(
                url: url, keys: keys, options: options, cancellationCheck: cancellationCheck)
            if url.path == folder + "/new1" { try FileManager.default.removeItem(atPath: folder + "/new2") }
            return contents.urls.sorted { $0.path < $1.path }
        }, volumeFileSystemTypeProvider: { _ in "apfs" })

        let (updated, modes) = try await disk.rescan(from: baseline, engine: engine)

        #expect(modes == [.incremental])
        #expect(updated.treeStore.node(id: folder + "/new1/file") != nil)
        #expect(updated.treeStore.node(id: folder + "/new2") == nil)
    }

    @Test(arguments: [ScanTargetKind.volume, .folder])
    func testUnchangedDiskReusesTree(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        try disk.write("a/file", bytes: 1_000)
        let baseline = try await disk.fullScan()

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental, .incrementalNoChanges])
        #expect(updated.treeStore.contentID == baseline.treeStore.contentID)
        #expect((updated.volumeCapacity != nil) == (kind == .volume))
        #expect(updated.treeReadStartedAt == baseline.treeReadStartedAt)
    }

    /// A summarized folder keeps no record of a file with a single path, so its size
    /// would count twice once another path appears elsewhere.
    @Test(arguments: [ScanTargetKind.volume, .folder])
    func testLinkToFileHiddenInSummary(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        for index in 0..<20 { try disk.write("top/store/f\(index)", bytes: 5_000) }
        disk.options.autoSummarizeDirectories = true
        disk.options.autoSummarizeMinFileCount = 20
        disk.options.autoSummarizeMaxAverageFileSize = 100_000
        let baseline = try await disk.fullScan()
        #expect(baseline.treeStore.node(id: disk.path("top/store"))?.isAutoSummarized == true)

        try disk.link("top/store/f3", "used/f3")
        let (updated, modes) = try await disk.rescan(from: baseline)

        // It depends on which path of the file macOS reports.
        #expect(
            modes == [.incremental] || modes == [.incremental, .fullFallback(.sharedAllocationTopologyChanged)])
        try expectSameScan(updated, try await disk.fullScan())

        // Now that the summary knows of the link, a change to it can be followed.
        try disk.write("used/f3", bytes: 50_000)
        let (again, laterModes) = try await disk.rescan(from: updated)
        #expect(laterModes == [.incremental])
        try expectSameScan(again, try await disk.fullScan())
    }

    /// The log then names only the excluded path.
    @Test(arguments: [false, true])
    func testWriteThroughExcludedLinkToFileHiddenInSummary(rescansBetween: Bool) async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        for index in 0..<20 { try disk.write("top/store/f\(index)", bytes: 5_000) }
        try disk.write("build/other", bytes: 0)
        disk.options.exclusionPatterns = ["build"]
        disk.options.autoSummarizeDirectories = true
        disk.options.autoSummarizeMinFileCount = 20
        disk.options.autoSummarizeMaxAverageFileSize = 100_000
        var baseline = try await disk.fullScan()
        #expect(baseline.treeStore.node(id: disk.path("top/store"))?.isAutoSummarized == true)

        try disk.link("top/store/f3", "build/f3")
        if rescansBetween { baseline = try await disk.rescan(from: baseline).snapshot }
        try disk.write("build/f3", bytes: 90_000)
        let (updated, _) = try await disk.rescan(from: baseline)

        #expect(updated.treeStore.node(id: disk.path("top/store"))?.logicalSize == 185_000)
        try expectSameScan(updated, try await disk.fullScan())
    }

    /// Its links lead back into the folder, which was read already.
    @Test
    func testFolderReadWithContentsKeepsItsUpdate() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        for index in 0..<200 { try disk.write("still/f\(index)", bytes: 0) }
        try disk.write("cache/sub/a", bytes: 1_000)
        try disk.link("cache/sub/a", "cache/sub/b")
        let baseline = try await disk.fullScan()
        try disk.write("cache/new", bytes: 50_000, logs: false)
        try disk.write("other", bytes: 9_000)
        disk.log("cache", [.itemRenamed, .itemIsDirectory])

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        #expect(updated.treeStore.node(id: disk.path("cache/new")) != nil)
        try expectSameScan(updated, try await disk.fullScan())
    }

    @Test
    func testFolderVanishingAfterItsParentWasReadIsLeftOut() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/gone/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.write("a/new", bytes: 1_000)
        try disk.write("a/gone/unlogged", bytes: 1_000, logs: false)
        let gone = disk.path("a/gone")
        // Its date in the listing of the parent leads here.
        let engine = ScanEngine(directoryContents: { url, keys, options, cancellationCheck in
            if url.path == gone { try? FileManager.default.removeItem(atPath: gone) }
            return try ScanEngine.defaultDirectoryContents(
                url: url, keys: keys, options: options, cancellationCheck: cancellationCheck).urls
        }, volumeFileSystemTypeProvider: { _ in "apfs" })

        let (updated, modes) = try await disk.rescan(from: baseline, engine: engine)

        #expect(modes == [.incremental])
        #expect(!FileManager.default.fileExists(atPath: gone))
        #expect(updated.treeStore.node(id: gone) == nil)
        #expect(updated.treeStore.node(id: disk.path("a/new")) != nil)
    }

    /// A rescan starts over once when that happens.
    @Test(arguments: [1, 2])
    func testFolderHiddenForAMomentIsReadAgain(times: Int) async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/cache/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        try disk.write("a/cache/new", bytes: 1_000)
        let (parent, cache, away) = (disk.path("a"), disk.path("a/cache"), disk.path("away"))
        let readCount = OSAllocatedUnfairLock(initialState: 0)
        let engine = ScanEngine(directoryContents: { url, keys, options, check in
            if url.path == cache, readCount.withLock({ $0 += 1; return $0 }) <= times { rename(cache, away) }
            if url.path == parent { rename(away, cache) }
            return try ScanEngine.defaultDirectoryContents(
                url: url, keys: keys, options: options, cancellationCheck: check).urls
        }, volumeFileSystemTypeProvider: { _ in "apfs" })

        let (updated, modes) = try await disk.rescan(from: baseline, engine: engine)

        #expect(modes == (times == 1 ? [.incremental] : [.incremental, .fullFallback(.changedSubtreeUnavailable)]))
        #expect(updated.treeStore.node(id: cache + "/new") != nil)
    }

    /// Folders that can't be read in bulk give their files another kind of identity.
    @Test
    func testFollowsLinkToFileReadThroughFoundation() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("src/data", bytes: 1_000)
        for folder in ["b", "c", "d"] { try disk.link("src/data", folder + "/data") }
        let baseline = try await disk.fullScan(engine: ScanEngine(directoryContents: { url, keys, options, check in
            try ScanEngine.defaultDirectoryContents(url: url, keys: keys, options: options, cancellationCheck: check).urls
        }, volumeFileSystemTypeProvider: { _ in "apfs" }))

        try disk.write("src/data", bytes: 90_000)
        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        for folder in ["src", "b", "c", "d"] {
            #expect(updated.treeStore.node(id: disk.path(folder + "/data"))?.logicalSize == 90_000)
        }
    }

    @Test
    func testRetriesFilesThatCouldNotBeRead() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("Thing.app/file", bytes: 1_000)
        try disk.write("a/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
            .adding(warningsAbout: ["Thing.app/file", "a/file"].map(disk.path) + [disk.target.id])

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental])
        #expect(updated.scanWarnings.isEmpty)
    }

    /// Neither path is visible in the tree.
    @Test(arguments: [ScanTargetKind.volume, .folder])
    func testLinkBetweenPackages(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        try disk.write("A.app/binary", bytes: 50_000)
        try disk.write("B.app/binary", bytes: 1_000)
        let baseline = try await disk.fullScan()

        try disk.link("A.app/binary", "B.app/link")
        let (updated, modes) = try await disk.rescan(from: baseline)
        // It depends on which path of the file macOS reports.
        #expect(
            modes == [.incremental] || modes == [.incremental, .fullFallback(.sharedAllocationTopologyChanged)])
        try expectSameScan(updated, try await disk.fullScan())

        // Now both packages know of the link.
        try disk.delete("A.app/binary")
        let (again, laterModes) = try await disk.rescan(from: updated)
        #expect(laterModes == [.incremental])
        try expectSameScan(again, try await disk.fullScan())
    }

    @Test(arguments: [ScanTargetKind.volume, .folder])
    func testWarningsFollowUnreadableFolders(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        for folder in ["kept/locked", "opened/locked", "deleted/locked"] {
            try disk.write(folder + "/file", bytes: 1_000)
            chmod(disk.path(folder), 0)
        }
        let baseline = try await disk.fullScan()
        #expect(baseline.scanWarnings.count == 3)

        chmod(disk.path("opened/locked"), 0o755)
        disk.log("opened/locked", [.itemMetadataModified, .itemIsDirectory])
        chmod(disk.path("deleted/locked"), 0o755)
        try disk.delete("deleted")
        try disk.write("kept/new", bytes: 1_000)
        try disk.write("closed/file", bytes: 1_000)
        chmod(disk.path("closed"), 0)
        let (updated, modes) = try await disk.rescan(from: baseline)
        let expected = try await disk.fullScan()
        for folder in ["kept/locked", "closed"] { chmod(disk.path(folder), 0o755) }

        #expect(modes == [.incremental])
        #expect(Set(updated.scanWarnings.map(\.path)) == [disk.path("kept/locked"), disk.path("closed")])
        try expectSameScan(updated, expected)
    }

    @Test(arguments: [
        (FileSystemEventFlags.userDropped, IncrementalRescanFallbackReason.userDroppedEvents),
        (.kernelDropped, .kernelDroppedEvents), (.rootChanged, .watchedRootChanged),
        (.volumeMounted, .nestedVolumeChanged)
    ])
    func testIncompleteHistoryNeedsFullScan(
        flags: FileSystemEventFlags, reason: IncrementalRescanFallbackReason
    ) async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        disk.log("a", flags)

        let (_, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental, .fullFallback(reason)])
    }

    @Test
    func testOldScanAndOtherFileSystemsNeedFullScan() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/file", bytes: 1_000)
        let baseline = try await disk.fullScan()
        let old = ScanSnapshot(
            target: baseline.target, treeStore: baseline.treeStore, startedAt: baseline.startedAt,
            treeReadStartedAt: Date(timeIntervalSinceNow: -25 * 60 * 60), finishedAt: baseline.finishedAt,
            scanWarnings: [], isComplete: true, scanOptions: baseline.scanOptions,
            incrementalCheckpoint: baseline.incrementalCheckpoint
        )

        #expect(try await disk.rescan(from: old).modes == [.fullFallback(.outdatedBaseline)])
        let engine = ScanEngine(volumeFileSystemTypeProvider: { _ in "hfs" })
        #expect(try await disk.rescan(from: baseline, engine: engine).modes == [.fullFallback(.volumeTarget)])
    }

    @Test
    func testStartupDiskHistoryUsesPathsOfTheScan() throws {
        let volume = DarwinFileSystemEventHistoryProvider.VolumeContext(
            deviceID: 1, uuid: "data", rootPath: "/System/Volumes/Data", relativeTargetPath: "",
            scanTargetPath: "/", showsDataVolumeThroughFirmlinks: true
        )
        #expect(volume.scanPath(for: "private/var/log/x") == "/private/var/log/x")
        #expect(volume.scanPath(for: "Users") == "/Users")
        #expect(volume.scanPath(for: "Users/\u{301}name") == "/Users/\u{301}name")
        #expect(volume.scanPath(for: "Users2/x") == nil)
        // Paths in the log arrive as strings that don't store UTF-8.
        for name in ["日本語", "é", "e\u{301}", "\u{301}x"] {
            let path = CFStringCreateWithFileSystemRepresentation(nil, "Users/" + name) as String
            #expect(volume.scanPath(for: path).map { Array($0.utf8) } == Array(("/Users/" + name).utf8))
        }
        #expect(volume.scanPath(for: ".Spotlight-V100/x") == nil)

        // These events cover folders the scan shows, or a file that can have a path in it.
        for folder in ["", "usr", "System/Library"] {
            #expect(volume.eventPath(for: folder, flags: .mustScanSubdirectories) == "/")
        }
        #expect(volume.eventPath(for: ".Spotlight-V100", flags: .mustScanSubdirectories) == nil)
        #expect(volume.eventPath(for: ".cache/x", flags: .itemIsHardLink) == "/System/Volumes/Data/.cache/x")
        #expect(volume.eventPath(for: ".cache/x", flags: .itemModified) == nil)
    }

    /// Uses the change log of macOS instead of a simulated one.
    @Test(.timeLimit(.minutes(1)), arguments: [ScanTargetKind.volume, .folder])
    func testRescanWithSystemHistory(kind: ScanTargetKind) async throws {
        let disk = try TestDisk(kind: kind)
        defer { disk.remove() }
        // Old files, so that only the log can lead to them.
        for folder in 0..<4 {
            try disk.write("d\(folder)/file", bytes: 20_000)
            let times = [timeval](repeating: timeval(tv_sec: 1_600_000_000, tv_usec: 0), count: 2)
            try #require(utimes(disk.path("d\(folder)/file"), times) == 0)
        }
        try disk.link("d0/file", "d1/link")
        try disk.clone("d2/file", "d3/clone")
        try disk.write("日本語 é/file", bytes: 1_000)
        try await Task.sleep(for: .seconds(1))
        let service = IncrementalScanService(filesOpenForWriting: { _ in [] })
        let baseline = try await finished(service.scan(target: disk.target, options: disk.options)).snapshot

        try disk.delete("d2/file")
        try disk.write("d1/link", bytes: 60_000)
        try disk.move("d3", "moved")
        try disk.write("日本語 é/neu ü", bytes: 1_000)
        try await Task.sleep(for: .seconds(2))
        let (updated, modes) = try await finished(
            service.rescan(target: disk.target, options: disk.options, from: baseline)
        )

        #expect(modes == [.incremental])
        try expectSameScan(updated, try await disk.fullScan())
    }

    private func sizes(in snapshot: ScanSnapshot) -> [String: [Int64]] {
        let nodes = snapshot.treeStore.indexedNodeIndices().compactMap { snapshot.treeStore.node(at: $0) }
        return Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, [$0.allocatedSize, $0.logicalSize]) })
    }

    private func describe(_ warning: ScanWarning) -> String {
        "\(warning.path) \(warning.category) \(warning.affectsCoverage) \(warning.message)"
    }

    private func expectSameScan(
        _ actual: ScanSnapshot, _ expected: ScanSnapshot, _ comment: Comment? = nil,
        ignoresSharingLabel: Bool = false,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let actualIDs = actual.treeStore.indexedNodeIndices().compactMap { actual.treeStore.node(at: $0)?.id }
        let expectedIDs = expected.treeStore.indexedNodeIndices().compactMap { expected.treeStore.node(at: $0)?.id }
        #expect(Set(actualIDs) == Set(expectedIDs), comment, sourceLocation: sourceLocation)
        #expect(actualIDs.count == expectedIDs.count, comment, sourceLocation: sourceLocation)
        for id in expectedIDs {
            guard let node = actual.treeStore.node(id: id) else { continue }
            func description(_ node: FileNodeRecord?) -> String {
                String(describing: node).replacing("mayShareDataBlocks: true", with: "mayShareDataBlocks: false")
            }
            if !ignoresSharingLabel || description(node) != description(expected.treeStore.node(id: id)) {
                #expect(node == expected.treeStore.node(id: id), comment, sourceLocation: sourceLocation)
            }
            #expect(
                node.unduplicatedAllocatedSize == expected.treeStore.node(id: id)?.unduplicatedAllocatedSize,
                comment, sourceLocation: sourceLocation)
            #expect(
                actual.treeStore.childIDs(of: id) == expected.treeStore.childIDs(of: id),
                comment, sourceLocation: sourceLocation)
        }
        for stat: KeyPath<ScanAggregateStats, Int> in [
            \.fileCount, \.directoryCount, \.accessibleItemCount, \.inaccessibleItemCount
        ] {
            #expect(
                actual.aggregateStats[keyPath: stat] == expected.aggregateStats[keyPath: stat],
                comment, sourceLocation: sourceLocation)
        }
        #expect(
            actual.aggregateStats.totalAllocatedSize == expected.aggregateStats.totalAllocatedSize,
            comment, sourceLocation: sourceLocation)
        // A package may still remember a clone whose last counterpart is gone.
        #expect(
            Set(actual.treeStore.summarizedAllocations.keys)
                .isSuperset(of: expected.treeStore.summarizedAllocations.keys),
            comment, sourceLocation: sourceLocation)
        #expect(
            actual.scanWarnings.map(describe).sorted() == expected.scanWarnings.map(describe).sorted(),
            comment, sourceLocation: sourceLocation)
    }
}

private func finished(
    _ stream: AsyncThrowingStream<ScanProgressEvent, Error>
) async throws -> (snapshot: ScanSnapshot, modes: [ScanExecutionMode]) {
    var modes: [ScanExecutionMode] = []
    for try await event in stream {
        switch event {
        case .executionMode(let mode): modes.append(mode)
        case .finished(let snapshot): return (snapshot, modes)
        case .progress, .warning: break
        }
    }
    throw CancellationError()
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// A folder, also scanned as if it were a disk, with a log of changes like the one macOS keeps.
private final class TestDisk {
    let target: ScanTarget
    var options = ScanOptions(includeHiddenFiles: true, autoSummarizeDirectories: false)
    private let root: URL
    private let supportsClones: Bool
    private let supportsHardLinks: Bool
    private var events: [FileSystemEventRecord] = []
    private var lastEventID: UInt64 = 10
    private var nameCount = 0

    /// A folder is scanned under another path than the one macOS looks up for its files.
    convenience init(kind: ScanTargetKind = .volume) throws {
        let parent = kind == .volume ? "/private/tmp" : "/tmp"
        let root = URL(filePath: "\(parent)/radix-disk-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        self.init(root: root, kind: kind)
    }

    init(
        root: URL, kind: ScanTargetKind = .volume, supportsClones: Bool = true, supportsHardLinks: Bool = true
    ) {
        self.supportsClones = supportsClones
        self.supportsHardLinks = supportsHardLinks
        self.root = root
        target = ScanTarget(id: root.path, url: root, displayName: "disk", kind: kind)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func path(_ relativePath: String) -> String {
        relativePath.isEmpty ? root.path : root.path + "/" + relativePath
    }

    func log(_ relativePath: String, _ flags: FileSystemEventFlags, fileID: UInt64? = nil) {
        lastEventID += 1
        var status = stat()
        let isLinked = lstat(path(relativePath), &status) == 0
            && status.st_mode & S_IFMT == S_IFREG && status.st_nlink > 1 && fileID != 0
        let flags = isLinked ? flags.union(.itemIsHardLink) : flags
        events.append(FileSystemEventRecord(
            path: path(relativePath), eventID: lastEventID, flags: flags, fileID: fileID ?? self.fileID(relativePath)
        ))
    }

    private func fileID(_ relativePath: String) -> UInt64? {
        var status = stat()
        return lstat(path(relativePath), &status) == 0 ? UInt64(status.st_ino) : nil
    }

    /// Changes a file through another path that is gone afterwards.
    func withTemporaryLink(to file: String, _ body: (String) throws -> Void) throws {
        nameCount += 1
        let link = "temporary\(nameCount)"
        try self.link(file, link)
        try body(link)
        let id = fileID(link)
        try #require(unlink(path(link)) == 0)
        log(link, [.itemRemoved, .itemIsHardLink, .itemIsFile], fileID: id)
    }

    func write(_ relativePath: String, bytes: Int, logs: Bool = true) throws {
        try makeParent(of: relativePath)
        let isNew = access(path(relativePath), F_OK) != 0
        let descriptor = open(path(relativePath), O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let data = Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ nameCount) })
        try #require(data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, bytes) } == bytes)
        if logs { log(relativePath, isNew ? [.itemCreated, .itemModified, .itemIsFile] : [.itemModified, .itemIsFile]) }
    }

    func clone(_ source: String, _ destination: String) throws {
        try makeParent(of: destination)
        try #require(clonefile(path(source), path(destination), 0) == 0)
        log(source, [.itemCloned, .itemIsFile])
        log(destination, [.itemCreated, .itemCloned, .itemIsFile])
    }

    /// macOS reports the new path only.
    func link(_ source: String, _ destination: String) throws {
        try makeParent(of: destination)
        try #require(Darwin.link(path(source), path(destination)) == 0)
        log(destination, [.itemCreated, .itemIsHardLink, .itemIsFile])
    }

    func delete(_ relativePath: String) throws {
        let isFolder = isFolder(relativePath)
        let id = fileID(relativePath)
        for child in isFolder ? contents(of: relativePath) : [] { log(child, [.itemRemoved]) }
        try FileManager.default.removeItem(atPath: path(relativePath))
        log(relativePath, [.itemRemoved, isFolder ? .itemIsDirectory : .itemIsFile], fileID: id)
    }

    func move(_ source: String, _ destination: String) throws {
        let kind: FileSystemEventFlags = isFolder(source) ? .itemIsDirectory : .itemIsFile
        try makeParent(of: destination)
        try #require(rename(path(source), path(destination)) == 0)
        log(source, [.itemRenamed, kind], fileID: fileID(destination))
        log(destination, [.itemRenamed, kind])
    }

    func hideForAMoment(_ folder: String, using random: inout SplitMix) throws {
        guard isFolder(folder) else { return }
        try move(folder, "hidden")
        usleep(UInt32(random.next() % 1_000))
        try move("hidden", folder)
    }

    func changeSomething(using random: inout SplitMix) throws {
        let everything = contents(of: "").filter { !$0.hasPrefix("still") }.sorted()
        let files = everything.filter { !isFolder($0) }
        let folders = everything.filter { isFolder($0) }
        guard let file = files.randomElement(using: &random), let folder = folders.randomElement(using: &random) else {
            return try write("refill/file", bytes: 10_000)
        }
        nameCount += 1
        let new = "\(folder)/n\(nameCount)"
        switch random.next() % 12 {
        case 3 where !supportsClones, 4 where !supportsClones, 11 where !supportsClones,
             5 where !supportsHardLinks, 10 where !supportsHardLinks:
            try write(new, bytes: Int(random.next() % 60_000))
        // The log names only the temporary path of these files.
        case 10: try withTemporaryLink(to: file) { try write($0, bytes: Int(random.next() % 60_000)) }
        case 11: try withTemporaryLink(to: file) { try clone($0, new) }
        case 0, 1: try write(new, bytes: Int(random.next() % 60_000))
        case 2: try write(file, bytes: Int(random.next() % 60_000))
        case 3, 4: try clone(file, new)
        case 5: try link(file, new)
        case 6: try delete(file)
        case 7: try move(file, new)
        case 8: try write("\(folder)/sub\(nameCount)/deeper/file", bytes: 7_000)
        default:
            if random.next() % 4 == 0 {
                try delete(folder)
            } else {
                try move(folder, "moved\(nameCount)")
            }
        }
    }

    /// Reads one folder and puts it in the tree, as when rescanning it in the app.
    func rescanFolder(_ relativePath: String, from baseline: ScanSnapshot) async throws -> ScanSnapshot {
        let folder = ScanTarget(scannedFolder: URL(filePath: path(relativePath), directoryHint: .isDirectory))
        let contents = try await finished(ScanEngine().scan(
            target: folder, options: options, preservingBehaviorOf: target
        )).snapshot
        return try #require(try await ScanSnapshotTransformService().replacingNodeForSubtreeRescan(
            in: baseline, id: folder.id, with: contents.treeStore, additionalWarnings: contents.scanWarnings,
            volumeCapacity: nil, reconcilesVolumeCapacity: false
        ))
    }

    /// Changes only what one folder contains, though it can share files with the others.
    func changeSomething(in folder: String, using random: inout SplitMix) throws {
        let everything = contents(of: "").filter { !$0.hasPrefix("still") }.sorted()
        let inside = everything.filter { $0.hasPrefix(folder + "/") }
        guard let source = everything.filter({ !isFolder($0) }).randomElement(using: &random),
              let destination = ([folder] + inside.filter { isFolder($0) }).randomElement(using: &random),
              let file = inside.filter({ !isFolder($0) }).randomElement(using: &random) else {
            return try write(folder + "/refill", bytes: 10_000)
        }
        nameCount += 1
        let new = "\(destination)/n\(nameCount)"
        switch random.next() % 7 {
        case 0: try write(new, bytes: Int(random.next() % 60_000))
        case 1: try write(file, bytes: Int(random.next() % 60_000))
        case 2, 3: try clone(source, new)
        case 4, 5: try link(source, new)
        default: try delete(inside.randomElement(using: &random) ?? file)
        }
    }

    func fullScan(engine: ScanEngine = ScanEngine()) async throws -> ScanSnapshot {
        let snapshot = try await finished(engine.scan(target: target, options: options)).snapshot
        return snapshot.with(id: snapshot.id, incrementalCheckpoint: checkpoint(lastEventID))
    }

    func rescan(
        from baseline: ScanSnapshot,
        openFiles: [String] = [],
        checksRecentFiles: Bool = false,
        relisting: [String] = [],
        engine: ScanEngine = ScanEngine(),
        whileRunning change: ((TestDisk) throws -> Void)? = nil
    ) async throws -> (snapshot: ScanSnapshot, modes: [ScanExecutionMode]) {
        let through = lastEventID
        // Every file here was written moments ago. A later date keeps the check of recent
        // files from hiding a change that the log should have led to.
        let capturedAt = checksRecentFiles ? Date() : Date(timeIntervalSinceNow: 48 * 60 * 60)
        let since = ScanIncrementalCheckpoint(
            volumeUUID: "disk", eventID: try #require(baseline.incrementalCheckpoint).eventID, capturedAt: openFiles.isEmpty ? capturedAt : baseline.startedAt
        )
        // macOS reports where a file really is.
        let openPaths = Set(openFiles.map { target.kind == .folder ? "/private" + path($0) : path($0) })
        let service = IncrementalScanService(
            engine: engine,
            eventHistoryProvider: LoggedChanges(events: events, checkpoint: checkpoint(through)),
            filesOpenForWriting: { _ in openPaths }
        )
        let events = service.rescan(
            target: target, options: options, from: baseline.with(id: baseline.id, incrementalCheckpoint: since),
            relistingDirectoryPaths: relisting
        )
        nonisolated(unsafe) let work = { [self] in try change?(self) }
        let changes = Task.detached { try work() }
        let result = try await finished(events)
        try await changes.value
        #expect(result.snapshot.incrementalCheckpoint?.eventID == through)
        return result
    }

    private func checkpoint(_ eventID: UInt64) -> ScanIncrementalCheckpoint {
        ScanIncrementalCheckpoint(volumeUUID: "disk", eventID: eventID)
    }

    private func isFolder(_ relativePath: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path(relativePath), isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private func contents(of relativePath: String) -> [String] {
        let prefix = relativePath.isEmpty ? "" : relativePath + "/"
        return (FileManager.default.enumerator(atPath: path(relativePath))?.allObjects as? [String] ?? [])
            .map { prefix + $0 }
    }

    private func makeParent(of relativePath: String) throws {
        let components = relativePath.split(separator: "/").dropLast()
        var parent = ""
        for component in components {
            parent += parent.isEmpty ? String(component) : "/" + component
            guard !isFolder(parent) else { continue }
            try FileManager.default.createDirectory(atPath: path(parent), withIntermediateDirectories: false)
            log(parent, [.itemCreated, .itemIsDirectory])
        }
    }
}

private extension ScanSnapshot {
    /// As if these could not be read.
    func adding(warningsAbout paths: [String]) -> ScanSnapshot {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        return ScanSnapshot(
            target: target, treeStore: treeStore, startedAt: startedAt, treeReadStartedAt: treeReadStartedAt,
            finishedAt: finishedAt,
            scanWarnings: scanWarnings + paths.map {
                ScanWarningFactory.makeWarning(for: URL(filePath: $0), error: error)
            },
            isComplete: isComplete, scanOptions: scanOptions, volumeCapacity: volumeCapacity, source: source,
            incrementalCheckpoint: incrementalCheckpoint, preservingExpansionsFrom: self
        )
    }
}

private struct LoggedChanges: FileSystemEventHistoryProviding {
    let events: [FileSystemEventRecord]
    let checkpoint: ScanIncrementalCheckpoint

    func currentCheckpoint(for targetURL: URL) throws -> ScanIncrementalCheckpoint { checkpoint }

    func history(
        for targetURL: URL, since: ScanIncrementalCheckpoint, through: ScanIncrementalCheckpoint
    ) async throws -> FileSystemEventHistory {
        FileSystemEventHistory(since: since, through: through, events: events.filter {
            $0.eventID > since.eventID && $0.eventID <= through.eventID
        })
    }
}
