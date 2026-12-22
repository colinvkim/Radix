import Darwin
import Foundation
import Testing
@testable import RadixCore

struct VolumeRescanTests {
    @Test(arguments: 1...20)
    func testRandomChangesMatchFullScan(seed: UInt64) async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        var random = SplitMix(state: seed)
        for folder in 0..<8 {
            for file in 0..<6 { try disk.write("d\(folder)/f\(file)", bytes: Int(random.next() % 40_000)) }
        }
        try disk.write("d0/deep/er/f", bytes: 9_000)
        // Enough unchanged files to keep the changes a small part of the disk.
        for file in 0..<400 { try disk.write("still/f\(file)", bytes: 0) }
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

    @Test
    func testSpaceMovesToRemainingCopies() async throws {
        let disk = try TestDisk()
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
        let disk = try TestDisk()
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

    @Test
    func testUnchangedDiskReusesTree() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("a/file", bytes: 1_000)
        let baseline = try await disk.fullScan()

        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental, .incrementalNoChanges])
        #expect(updated.treeStore.contentID == baseline.treeStore.contentID)
        #expect(updated.volumeCapacity != nil)
        #expect(updated.treeReadStartedAt == baseline.treeReadStartedAt)
    }

    /// A summarized folder keeps no record of a file with a single path, so its size
    /// would count twice once another path appears elsewhere.
    @Test
    func testLinkToFileHiddenInSummaryNeedsFullScan() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        for index in 0..<20 { try disk.write("top/store/f\(index)", bytes: 5_000) }
        disk.options.autoSummarizeDirectories = true
        disk.options.autoSummarizeMinFileCount = 20
        disk.options.autoSummarizeMaxAverageFileSize = 100_000
        let baseline = try await disk.fullScan()
        #expect(baseline.treeStore.node(id: disk.path("top/store"))?.isAutoSummarized == true)

        try disk.link("top/store/f3", "used/f3")
        let (updated, modes) = try await disk.rescan(from: baseline)

        #expect(modes == [.incremental, .fullFallback(.sharedAllocationTopologyChanged)])
        try expectSameScan(updated, try await disk.fullScan())

        // Now that the summary knows of the link, a change to it can be followed.
        try disk.write("used/f3", bytes: 50_000)
        let (again, laterModes) = try await disk.rescan(from: updated)
        #expect(laterModes == [.incremental])
        try expectSameScan(again, try await disk.fullScan())
    }

    /// Neither path is visible in the tree.
    @Test
    func testLinkBetweenPackagesNeedsFullScan() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        try disk.write("A.app/binary", bytes: 50_000)
        try disk.write("B.app/binary", bytes: 1_000)
        let baseline = try await disk.fullScan()

        try disk.link("A.app/binary", "B.app/link")
        let (updated, modes) = try await disk.rescan(from: baseline)
        #expect(modes == [.incremental, .fullFallback(.sharedAllocationTopologyChanged)])
        try expectSameScan(updated, try await disk.fullScan())

        // Now both packages know of the link.
        try disk.delete("A.app/binary")
        let (again, laterModes) = try await disk.rescan(from: updated)
        #expect(laterModes == [.incremental])
        try expectSameScan(again, try await disk.fullScan())
    }

    @Test
    func testWarningsFollowUnreadableFolders() async throws {
        let disk = try TestDisk()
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
        #expect(volume.scanPath(for: ".Spotlight-V100/x") == nil)
    }

    /// Uses the change log of macOS instead of a simulated one.
    @Test(.timeLimit(.minutes(1)))
    func testRescanWithSystemHistory() async throws {
        let disk = try TestDisk()
        defer { disk.remove() }
        for folder in 0..<4 { try disk.write("d\(folder)/file", bytes: 20_000) }
        try disk.link("d0/file", "d1/link")
        try disk.clone("d2/file", "d3/clone")
        try await Task.sleep(for: .seconds(1))
        let service = IncrementalScanService(filesOpenForWriting: { [] })
        let baseline = try await finished(service.scan(target: disk.target, options: disk.options)).snapshot

        try disk.delete("d2/file")
        try disk.write("d1/link", bytes: 60_000)
        try disk.move("d3", "moved")
        try await Task.sleep(for: .seconds(2))
        let (updated, modes) = try await finished(
            service.rescan(target: disk.target, options: disk.options, from: baseline)
        )

        #expect(modes == [.incremental])
        try expectSameScan(updated, try await disk.fullScan())
    }

    private func expectSameScan(
        _ actual: ScanSnapshot, _ expected: ScanSnapshot, _ comment: Comment? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let actualIDs = actual.treeStore.indexedNodeIndices().compactMap { actual.treeStore.node(at: $0)?.id }
        let expectedIDs = expected.treeStore.indexedNodeIndices().compactMap { expected.treeStore.node(at: $0)?.id }
        #expect(Set(actualIDs) == Set(expectedIDs), comment, sourceLocation: sourceLocation)
        #expect(actualIDs.count == expectedIDs.count, comment, sourceLocation: sourceLocation)
        for id in expectedIDs {
            guard let node = actual.treeStore.node(id: id) else { continue }
            #expect(node == expected.treeStore.node(id: id), comment, sourceLocation: sourceLocation)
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
        #expect(
            Set(actual.treeStore.summarizedAllocations.keys) == Set(expected.treeStore.summarizedAllocations.keys),
            comment, sourceLocation: sourceLocation)
        #expect(
            actual.scanWarnings.map(\.path).sorted() == expected.scanWarnings.map(\.path).sorted(),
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

/// A folder scanned as if it were a disk, with a log of changes like the one macOS keeps.
private final class TestDisk {
    let target: ScanTarget
    var options = ScanOptions(includeHiddenFiles: true, autoSummarizeDirectories: false)
    private let root: URL
    private var events: [FileSystemEventRecord] = []
    private var nameCount = 0

    init() throws {
        root = URL(filePath: "/private/tmp/radix-disk-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        target = ScanTarget(id: root.path, url: root, displayName: "disk", kind: .volume)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func path(_ relativePath: String) -> String { root.path + "/" + relativePath }

    func log(_ relativePath: String, _ flags: FileSystemEventFlags) {
        events.append(FileSystemEventRecord(path: path(relativePath), eventID: 15, flags: flags))
    }

    func write(_ relativePath: String, bytes: Int, logs: Bool = true) throws {
        try makeParent(of: relativePath)
        let descriptor = open(path(relativePath), O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let data = Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ nameCount) })
        try #require(data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, bytes) } == bytes)
        try #require(bytes == 0 || fsync(descriptor) == 0)
        if logs { log(relativePath, [.itemCreated, .itemModified, .itemIsFile]) }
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
        for child in isFolder ? contents(of: relativePath) : [] { log(child, [.itemRemoved]) }
        try FileManager.default.removeItem(atPath: path(relativePath))
        log(relativePath, [.itemRemoved, isFolder ? .itemIsDirectory : .itemIsFile])
    }

    func move(_ source: String, _ destination: String) throws {
        let kind: FileSystemEventFlags = isFolder(source) ? .itemIsDirectory : .itemIsFile
        try makeParent(of: destination)
        try #require(rename(path(source), path(destination)) == 0)
        log(source, [.itemRenamed, kind])
        log(destination, [.itemRenamed, kind])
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
        switch random.next() % 10 {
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

    func fullScan() async throws -> ScanSnapshot {
        events = []
        let snapshot = try await finished(ScanEngine().scan(target: target, options: options)).snapshot
        return snapshot.with(id: snapshot.id, incrementalCheckpoint: checkpoint(10))
    }

    func rescan(
        from baseline: ScanSnapshot,
        openFiles: [String] = [],
        checksRecentFiles: Bool = false,
        engine: ScanEngine = ScanEngine()
    ) async throws -> (snapshot: ScanSnapshot, modes: [ScanExecutionMode]) {
        // Every file here was written moments ago. A later date keeps the check of recent
        // files from hiding a change that the log should have led to.
        let capturedAt = checksRecentFiles ? Date() : Date(timeIntervalSinceNow: 48 * 60 * 60)
        let since = ScanIncrementalCheckpoint(
            volumeUUID: "disk", eventID: 10, capturedAt: openFiles.isEmpty ? capturedAt : baseline.startedAt
        )
        let openPaths = Set(openFiles.map(path))
        let service = IncrementalScanService(
            engine: engine,
            eventHistoryProvider: LoggedChanges(events: events, checkpoint: checkpoint(20)),
            filesOpenForWriting: { openPaths }
        )
        events = []
        return try await finished(service.rescan(
            target: target, options: options, from: baseline.with(id: baseline.id, incrementalCheckpoint: since)
        ))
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

private struct LoggedChanges: FileSystemEventHistoryProviding {
    let events: [FileSystemEventRecord]
    let checkpoint: ScanIncrementalCheckpoint

    func currentCheckpoint(for targetURL: URL) throws -> ScanIncrementalCheckpoint { checkpoint }

    func history(
        for targetURL: URL, since: ScanIncrementalCheckpoint, through: ScanIncrementalCheckpoint
    ) async throws -> FileSystemEventHistory {
        FileSystemEventHistory(since: since, through: through, events: events)
    }
}
