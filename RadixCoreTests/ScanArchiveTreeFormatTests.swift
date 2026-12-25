import CryptoKit
import Foundation
import Testing
import os

@testable import RadixCore

struct ScanArchiveTreeFormatTests {
    private let temporaryFiles = TemporaryTestFiles()
    private let service = ScanArchiveService()

    // MARK: Archives written by released versions

    @Test(arguments: [3, 4, 5])
    func testImportsArchiveWrittenByOlderRelease(formatVersion: Int) async throws {
        let archiveURL = try makeGoldenArchive(formatVersion: formatVersion)

        let preview = try await service.previewSnapshot(from: archiveURL)
        #expect(preview.appVersion == (formatVersion == 3 ? "1.4.1" : "1.8.0"))
        #expect(preview.nodeCount == 8)

        let result = try await service.importSnapshot(from: archiveURL)
        #expect(result.manifest.formatVersion == formatVersion)
        let snapshot = result.snapshot
        let tree = snapshot.treeStore
        #expect(snapshot.target.displayName == "Golden")
        #expect(snapshot.scanWarnings.map(\.path) == ["/golden/sub/locked"])
        #expect(tree.childIDs(of: "/golden") == [
            "/golden/sub", "/golden/cache", "/golden#system-unattributed", "/golden/alias",
        ])
        #expect(tree.root.allocatedSize == 270)
        #expect(tree.root.logicalSize == 300)
        #expect(tree.root.descendantFileCount == 403)
        #expect(!tree.root.isAccessible)
        #expect(tree.root.isSelfAccessible)

        let hardLink = try #require(tree.node(id: "/golden/sub/hard.bin"))
        #expect(hardLink.url == URL(filePath: "/golden/sub/hard.bin", directoryHint: .notDirectory))
        #expect(hardLink.allocatedSize == 100)
        #expect(hardLink.unduplicatedAllocatedSize == 40)
        #expect(hardLink.logicalSize == 120)
        #expect(hardLink.linkCount == 2)
        #expect(hardLink.lastModified == Date(timeIntervalSince1970: 1_700_000_123.5))
        #expect(hardLink.fileIdentity == FileIdentity(device: 10, inode: 20))
        #expect(hardLink.fileIdentity?.darwinIdentity?.volumeToken == (formatVersion == 3 ? nil : 77))
        let clone = try #require(tree.node(id: "/golden/sub/résumé-文件-🙂.txt"))
        #expect(clone.fileIdentity == FileIdentity(resourceIdentifier: Data([1, 2, 3, 4])))
        if formatVersion == 3 {
            // Release 1.4.1 did not record clones or volume tokens yet.
            #expect(clone.cloneIdentity == nil)
            #expect(clone.dataAllocatedSize == 80)
            #expect(!clone.mayShareDataBlocks)
        } else {
            #expect(clone.cloneIdentity == CloneIdentity(device: 10, cloneID: 30))
            #expect(clone.dataAllocatedSize == 64)
            #expect(clone.mayShareDataBlocks)
        }
        #expect(tree.node(id: "/golden/alias")?.name == "Alias Name")
        #expect(tree.node(id: "/golden/alias")?.isSymbolicLink == true)
        #expect(tree.node(id: "/golden/cache")?.isAutoSummarized == true)
        let synthetic = try #require(tree.node(id: "/golden#system-unattributed"))
        #expect(synthetic.isSynthetic)
        #expect(synthetic.url.path == "/golden")

        // Re-exporting an old archive must not change anything in it.
        let reexported = try await roundTrip(snapshot)
        try expectIdentical(reexported.treeStore, tree)
    }

    /// Other tests rely on this writer to stand in for the older releases.
    @Test(arguments: [3, 4, 5])
    func testOlderArchiveWriterMatchesRealReleases(formatVersion: Int) async throws {
        let goldenURL = try makeGoldenArchive(formatVersion: formatVersion)
        let writtenURL = try makeArchiveURL()
        let golden = try await service.importSnapshot(from: goldenURL)
        try OlderArchiveWriter.write(golden.snapshot, to: writtenURL, formatVersion: formatVersion)

        let written = try readManifest(from: writtenURL)
        #expect(written.createdBy.swiftSchema == golden.manifest.createdBy.swiftSchema)
        #expect(written.sectionEncodings == golden.manifest.sectionEncodings)
        #expect(written.integrity.domain == golden.manifest.integrity.domain)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: writtenURL.path).sorted()
                == FileManager.default.contentsOfDirectory(atPath: goldenURL.path).sorted()
        )
        for section in [golden.manifest.sections.nodes, try #require(golden.manifest.sections.topology)] {
            #expect(
                try jsonLines(at: writtenURL.appending(path: section)) == jsonLines(at: goldenURL.appending(path: section))
            )
        }
    }

    private func makeGoldenArchive(formatVersion: Int) throws -> URL {
        let archiveURL = try makeArchiveURL()
        try FileManager.default.createDirectory(at: archiveURL, withIntermediateDirectories: false)
        for (name, contents) in try #require(GoldenArchives.files[formatVersion]) {
            let data = try #require(Data(base64Encoded: contents))
            try data.write(to: archiveURL.appending(path: name))
        }
        return archiveURL
    }

    private func jsonLines(at url: URL) throws -> [NSDictionary] {
        var data = try Data(contentsOf: url)
        if url.pathExtension == "lzfse" { data = try (data as NSData).decompressed(using: .lzfse) as Data }
        return try data.split(separator: 0x0A).map {
            try #require(JSONSerialization.jsonObject(with: Data($0)) as? NSDictionary)
        }
    }

    // MARK: Round trips

    @Test
    func testVersionSixStoresOneTreeSectionBesideReadableMetadata() async throws {
        let archiveURL = try makeArchiveURL()
        let snapshot = makeWideSnapshot(fileCount: 1_000)
        _ = try await service.export(snapshot: snapshot, to: archiveURL, options: .init(appVersion: "Tests"))

        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: archiveURL.path)) == [
            "manifest.json", "stats.json", "tree.bin", "warnings.json",
        ])
        let manifest = try readManifest(from: archiveURL)
        let tree = try Data(contentsOf: archiveURL.appending(path: "tree.bin"))
        #expect(manifest.formatVersion == 6)
        #expect(manifest.createdBy.swiftSchema == "ScanArchiveV6")
        #expect(manifest.sections.nodes == "tree.bin")
        #expect(manifest.sections.topology == nil)
        #expect(manifest.sectionEncodings == .versionSix)
        #expect(manifest.sectionByteCounts?.nodes == Int64(tree.count))
        #expect(manifest.integrity.domain == .storedSectionBytes)
        #expect(manifest.integrity.nodes == checksum(tree))

        // A preview must stay cheap, so it cannot depend on the tree.
        try FileManager.default.removeItem(at: archiveURL.appending(path: "tree.bin"))
        #expect(try await service.previewSnapshot(from: archiveURL).nodeCount == 1_001)
        await #expect(throws: ScanArchiveError.self) { try await service.importSnapshot(from: archiveURL) }
    }

    @Test
    func testRoundTripPreservesExtremeAndUnusualValuesExactly() async throws {
        func file(
            _ name: String,
            path: String? = nil,
            displayName: String? = nil,
            allocated: Int64 = 0,
            unduplicated: Int64? = nil,
            data: Int64? = nil,
            logical: Int64 = 0,
            date: Date? = nil,
            identity: FileIdentity? = nil,
            links: UInt64 = 1,
            clone: CloneIdentity? = nil
        ) -> FileNodeRecord {
            let id = path ?? "/scan/\(name)"
            return FileNodeRecord(
                id: id, url: URL(filePath: id, directoryHint: .notDirectory), name: displayName ?? name,
                isDirectory: false, isSymbolicLink: false, allocatedSize: allocated,
                unduplicatedAllocatedSize: unduplicated, dataAllocatedSize: data, logicalSize: logical,
                descendantFileCount: 1, lastModified: date, fileIdentity: identity, linkCount: links,
                cloneIdentity: clone, isPackage: false, isAccessible: true, isSelfAccessible: true,
                isSynthetic: false, isAutoSummarized: false
            )
        }
        let children = [
            file("huge", allocated: .max / 4, logical: .max / 4),
            file("block", allocated: 4_096, logical: 1),
            file("unaligned", allocated: 4_097, logical: 4_096),
            file("compressed", allocated: 0, logical: 9_999_999),
            file("shared", allocated: 10, unduplicated: 5, data: 3, logical: 10),
            file("date-fraction", date: Date(timeIntervalSinceReferenceDate: 788_123_456.123_456_7)),
            file("date-next", date: Date(timeIntervalSinceReferenceDate: (788_123_456.123_456_7).nextUp)),
            file("date-ancient", date: Date(timeIntervalSinceReferenceDate: -1e12)),
            file("date-distant", date: .distantFuture),
            file("inode-max", identity: FileIdentity(device: .max, inode: .max)),
            file("inode-zero", identity: FileIdentity(device: .max, inode: 0)),
            file("token", identity: FileIdentity(device: .max, inode: 7, volumeToken: .max)),
            file("token-gone", identity: FileIdentity(device: .max, inode: 8)),
            file("other-volume", identity: FileIdentity(device: 3, inode: 9), clone: CloneIdentity(device: 3, cloneID: 0)),
            file("foreign-clone", identity: FileIdentity(device: 3, inode: 10), clone: CloneIdentity(device: 4, cloneID: .max)),
            file("clone-only", clone: CloneIdentity(device: 9, cloneID: 1)),
            file("resource", identity: FileIdentity(resourceIdentifier: Data((0..<255).map { UInt8($0) }))),
            file("resource-empty", identity: FileIdentity(resourceIdentifier: Data())),
            file("links", links: .max),
            file("e\u{301}-decomposed"),
            file("\u{E9}-precomposed"),
            file("line\nbreak\t\u{1F642}"),
            file("..."),
            file(" "),
            file("renamed", displayName: "Finder: name"),
            file("unnamed", displayName: ""),
            file("same-looking \u{E9}", displayName: "same-looking e\u{301}"),
            file(String(repeating: "n", count: 255)),
            // Not directly below its parent, so it needs an explicit location.
            file("skipped-level", path: "/scan/missing/skipped-level"),
        ]
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: children)
        let snapshot = makeTestSnapshot(
            root: root, store: FileTreeStore(root: root, childrenByID: [root.id: children])
        )

        let imported = try await roundTrip(snapshot)

        #expect(imported.treeStore.nodeCount == children.count + 1)
        try expectIdentical(imported.treeStore, snapshot.treeStore)
    }

    /// Volume scans add a synthetic file whose URL is the scanned directory.
    @Test
    func testRoundTripPreservesDirectoryURLOfFiles() async throws {
        let rootURL = URL(filePath: "/scan", directoryHint: .isDirectory)
        let synthetic = FileNodeRecord(
            id: "/scan#unattributed", url: rootURL, name: "System", isDirectory: false, isSymbolicLink: false,
            allocatedSize: 1, logicalSize: 1, descendantFileCount: 0, lastModified: nil, isPackage: false,
            isAccessible: true, isSelfAccessible: true, isSynthetic: true, isAutoSummarized: false
        )
        let mismatched = FileNodeRecord(
            id: "/scan/link", url: URL(filePath: "/scan/link", directoryHint: .isDirectory), name: "link",
            isDirectory: false, isSymbolicLink: true, allocatedSize: 0, logicalSize: 1, descendantFileCount: 0,
            lastModified: nil, isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: false,
            isAutoSummarized: false
        )
        // Containment must recognize the slash before a combining mark.
        let markName = "\u{301}link"
        let mismatchedMark = FileNodeRecord(
            id: "/scan/\(markName)", url: URL(filePath: "/scan/\(markName)", directoryHint: .isDirectory),
            name: markName, isDirectory: false, isSymbolicLink: true, allocatedSize: 0, logicalSize: 1,
            descendantFileCount: 0, lastModified: nil, isPackage: false, isAccessible: true, isSelfAccessible: true,
            isSynthetic: false, isAutoSummarized: false
        )
        let children = [synthetic, mismatched, mismatchedMark]
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: children)
        let store = FileTreeStore(root: root, childrenByID: [root.id: children])

        let imported = try await roundTrip(makeTestSnapshot(root: root, store: store))

        #expect(imported.treeStore.node(id: synthetic.id)?.url.hasDirectoryPath == true)
        try expectIdentical(imported.treeStore, store)
    }

    @Test
    func testImportProgressNeverMovesBackwards() async throws {
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(snapshot: makeWideSnapshot(fileCount: 50_000), to: archiveURL, options: .init())
        let counts = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let reporter = ScanArchiveProgressReporter { progress in
            guard progress.phase == .readingNodes else { return }
            counts.withLock { $0.append(progress.completedUnitCount) }
        }
        defer { reporter.finish() }

        _ = try await service.importSnapshot(from: archiveURL, progressReporter: reporter)

        let reported = counts.withLock { $0 }
        #expect(reported == reported.sorted())
        #expect(reported.last == 50_001)
    }

    /// Every frame but the first starts below directories stored in earlier frames.
    @Test
    func testRoundTripResolvesParentsAcrossFrames() async throws {
        var childrenByID: [String: [FileNodeRecord]] = [:]
        func directory(_ id: String, depth: Int) -> FileNodeRecord {
            var children = (0..<120).map { index in
                makeTestFileNode(id: "\(id)/file-\(index)", name: "file-\(index)", size: Int64(10_000 - index))
            }
            if depth > 0 {
                children += (0..<6).map { directory("\(id)/dir é \($0)", depth: depth - 1) }
            }
            childrenByID[id] = children
            return makeTestDirectoryNode(id: id, name: URL(filePath: id).lastPathComponent, children: children)
        }
        let root = directory("/scan", depth: 3)
        let store = FileTreeStore(root: root, childrenByID: childrenByID)
        #expect(store.nodeCount > ScanArchiveTreeLayout.nodeCountPerFrame + 10_000)

        let imported = try await roundTrip(makeTestSnapshot(root: root, store: store))

        try expectIdentical(imported.treeStore, store)
    }

    @Test
    func testImportedTreeSupportsLaterEdits() async throws {
        let imported = try await roundTrip(makeWideSnapshot(fileCount: 20_000))
        let removedID = "/scan/file-19999"
        let updated = try #require(imported.removingNode(id: removedID))

        #expect(updated.treeStore.node(id: removedID) == nil)
        #expect(updated.treeStore.nodeCount == 20_000)
        let reimported = try await roundTrip(updated)
        try expectIdentical(reimported.treeStore, updated.treeStore)
    }

    // MARK: Damaged and hostile sections

    @Test(arguments: [10, 40_000])
    func testRejectsDamagedTreeSection(fileCount: Int) async throws {
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(snapshot: makeWideSnapshot(fileCount: fileCount), to: archiveURL, options: .init())
        let original = try Data(contentsOf: archiveURL.appending(path: "tree.bin"))

        for offset in [0, 9, original.count / 2, original.count - 1] {
            var damaged = original
            damaged[offset] ^= 0x01
            try replaceTree(damaged, in: archiveURL, updatesChecksum: false)
            await #expect(throws: ScanArchiveError.self) { try await service.importSnapshot(from: archiveURL) }
        }

        try replaceTree(original.dropLast(), in: archiveURL)
        await expectNodesError(archiveURL, contains: "truncated")
        try replaceTree(original + [0], in: archiveURL)
        await expectNodesError(archiveURL, contains: "trailing")
        try replaceTree(Data(), in: archiveURL)
        await expectNodesError(archiveURL, contains: "truncated")
    }

    @Test
    func testPayloadDamageIsReportedAsChecksumMismatch() async throws {
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(snapshot: makeWideSnapshot(fileCount: 40_000), to: archiveURL, options: .init())
        var tree = try Data(contentsOf: archiveURL.appending(path: "tree.bin"))
        tree[tree.count - 1] ^= 0xFF
        try replaceTree(tree, in: archiveURL, updatesChecksum: false)

        await #expect(throws: ScanArchiveError.integrity(String(localized: "nodes checksum mismatch"))) {
            try await service.importSnapshot(from: archiveURL)
        }
    }

    @Test
    func testRejectsColumnsWithIncompleteStreams() async throws {
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(snapshot: makeWideSnapshot(fileCount: 5_000), to: archiveURL, options: .init())
        let original = try Data(contentsOf: archiveURL.appending(path: "tree.bin"))
        let headerOffset = ScanArchiveTreeLayout.magic.count
        func integer(at offset: Int) -> Int {
            (0..<4).reduce(0) { $0 | Int(original[offset + $1]) << ($1 * 8) }
        }
        func replacing(_ data: inout Data, at offset: Int, with value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { data.replaceSubrange(offset..<offset + 4, with: $0) }
        }
        let column = ScanArchiveTreeLayout.Column.names.rawValue
        let decodedCountOffset = headerOffset + 4 + column * 8
        let storedCount = integer(at: decodedCountOffset + 4)
        let decodedCount = integer(at: decodedCountOffset)
        try #require(storedCount < decodedCount)
        let payloadEnd = headerOffset + ScanArchiveTreeLayout.frameHeaderByteCount
            + (0...column).reduce(0) { $0 + integer(at: headerOffset + 8 + $1 * 8) }

        // The stream holds one byte more than the header says.
        var shortened = original
        replacing(&shortened, at: decodedCountOffset, with: decodedCount - 1)
        // Bytes follow the end marker, one or enough for a whole other stream.
        let extended = [1, 64].map { extraByteCount in
            var extended = original
            extended.insert(contentsOf: Data(count: extraByteCount), at: payloadEnd)
            replacing(&extended, at: decodedCountOffset + 4, with: storedCount + extraByteCount)
            return extended
        }
        // The stream lacks its end marker, although all of its output is there.
        var unfinished = original
        unfinished.remove(at: payloadEnd - 1)
        replacing(&unfinished, at: decodedCountOffset + 4, with: storedCount - 1)

        for tree in [shortened, unfinished] + extended {
            try replaceTree(tree, in: archiveURL)
            await #expect(throws: ScanArchiveError.self) { try await service.importSnapshot(from: archiveURL) }
        }
    }

    /// Repairing these bytes would silently rename the files.
    @Test
    func testRejectsNamesThatAreNotUTF8() async throws {
        let names = ["ab\u{E9}", "\u{E9}cd", "ef"]
        let files = names.map { makeTestFileNode(id: "/scan/\($0)", name: $0, size: 1) }
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: files)
        let archiveURL = try makeArchiveURL()
        let store = FileTreeStore(root: root, childrenByID: [root.id: files])
        _ = try await service.export(snapshot: makeTestSnapshot(root: root, store: store), to: archiveURL, options: .init())
        let original = try Data(contentsOf: archiveURL.appending(path: "tree.bin"))
        let stored = Data(("scan" + names.joined()).utf8)
        let nameRange = try #require(original.range(of: stored))

        var invalid = original
        invalid[nameRange.upperBound - 1] = 0xFF
        // Lengths 4, 3, 5, 2 cut the first name inside its last character.
        var split = original
        let lengths = try #require(original.range(of: Data([4, 4, 4, 2])))
        split.replaceSubrange(lengths, with: [4, 3, 5, 2])

        for tree in [invalid, split] {
            try replaceTree(tree, in: archiveURL)
            await #expect(throws: ScanArchiveError.self) { try await service.importSnapshot(from: archiveURL) }
        }
        try replaceTree(original, in: archiveURL)
        _ = try await service.importSnapshot(from: archiveURL)
    }

    @Test
    func testExportStopsAtTheLimitsOfImport() throws {
        let limit = ScanArchiveTreeLayout.maximumExpandedByteCount(nodeCount: 30)
        for isPath in [true, false] {
            var expansion = ScanArchiveTreeLayout.Expansion()
            func add(_ byteCount: Int) throws {
                try expansion.addFrame(
                    nodeCount: 10, columnByteCount: isPath ? 0 : byteCount, pathByteCount: isPath ? byteCount : 0
                )
            }
            try add(limit / 2)
            try add(limit / 4)
            try add(limit - limit / 2 - limit / 4)
            #expect(throws: ScanArchiveError.self) { try add(4_096 * 10 + 1) }
        }
    }

    @Test
    func testLoadingTreeSectionStopsWhenCancelled() async throws {
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(snapshot: makeWideSnapshot(fileCount: 100), to: archiveURL, options: .init())
        let treeURL = archiveURL.appending(path: "tree.bin")
        let cancellation = ParallelCancellation()
        let section = try ScanArchiveService.loadTreeSection(
            at: treeURL, expectedNodeCount: 101, cancellation: cancellation
        )
        #expect(try section == Data(contentsOf: treeURL))

        cancellation.cancel()
        #expect(throws: CancellationError.self) {
            try ScanArchiveService.loadTreeSection(at: treeURL, expectedNodeCount: 101, cancellation: cancellation)
        }
    }

    /// Children repeat their parent's path in memory, so a tiny file could
    /// otherwise claim tens of gigabytes.
    @Test(arguments: [2_000, 2])
    func testRejectsPathsThatExpandWithoutBound(nodeCountPerFrame: Int) async throws {
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [])
        let name = String(repeating: "n", count: 4 * 1_024 * 1_024)
        let directory = makeTestDirectoryNode(id: "/scan/\(name)", name: name, children: [])
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(
            snapshot: makeTestSnapshot(root: root, store: FileTreeStore(root: root)), to: archiveURL, options: .init()
        )
        let childCount = 2_000
        var scratch: [UInt8] = []
        var tree = ScanArchiveTreeLayout.magic
        var encoder = ScanArchiveFrameEncoder()
        encoder.append(root, childCount: 1, isRoot: true, parentPrefix: nil)
        encoder.append(directory, childCount: childCount, isRoot: false, parentPrefix: Array("/scan/".utf8))
        for index in 0..<childCount {
            encoder.append(
                makeTestFileNode(id: "/p/\(index)", name: "\(index)", size: 1),
                childCount: 0, isRoot: false, parentPrefix: Array("/p/".utf8)
            )
            if (index + 1).isMultiple(of: nodeCountPerFrame) {
                tree += try encoder.finish(scratch: &scratch)
            }
        }
        try #require(tree.count < 1_024 * 1_024)
        try replaceTree(tree, in: archiveURL, nodeCount: childCount + 2)

        await expectNodesError(archiveURL, contains: "invalid relative path")
    }

    /// Repetitive columns compress so well that their claimed sizes need a limit.
    @Test
    func testRejectsColumnsThatExpandWithoutBound() throws {
        let columnCount = ScanArchiveTreeLayout.Column.allCases.count
        let namesColumn = ScanArchiveTreeLayout.Column.names.rawValue
        var frame = Data()
        func append(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { frame.append(contentsOf: $0) } }
        append(1)
        for column in 0..<columnCount {
            let decodedCount = switch column {
            case ScanArchiveTreeLayout.Column.flags.rawValue: 3
            case ScanArchiveTreeLayout.Column.nameLengths.rawValue: 1
            case namesColumn: ScanArchiveTreeLayout.maximumColumnByteCount
            default: 0
            }
            append(decodedCount)
            append(min(decodedCount, 3))
        }
        frame.append(contentsOf: [UInt8](repeating: 0, count: 7))
        let section = ScanArchiveTreeLayout.magic + (0..<128).flatMap { _ in frame }

        #expect(throws: ScanArchiveSectionStreamError.corrupted) {
            try ScanArchiveStoredFrame.frames(sectionByteCount: section.count, expectedNodeCount: 128) {
                section.subdata(in: $0)
            }
        }
    }

    /// Only the headers may be read before the file turns out to be implausible.
    @Test
    func testRejectsImplausibleSectionWithoutLoadingIt() async throws {
        let archiveURL = try makeArchiveURL()
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [])
        let snapshot = makeTestSnapshot(root: root, store: FileTreeStore(root: root))
        _ = try await service.export(snapshot: snapshot, to: archiveURL, options: .init())
        let treeURL = archiveURL.appending(path: "tree.bin")
        let original = try Data(contentsOf: treeURL)
        var readByteCount = 0

        // The valid frame is followed by a terabyte that belongs to no frame.
        #expect(throws: ScanArchiveSectionStreamError.trailingData) {
            try ScanArchiveStoredFrame.frames(sectionByteCount: 1 << 40, expectedNodeCount: 1) { range in
                readByteCount += range.count
                return original.subdata(in: range)
            }
        }
        #expect(readByteCount == ScanArchiveTreeLayout.magic.count + ScanArchiveTreeLayout.frameHeaderByteCount)

        // The same through an import, with a sparse file that takes no disk space.
        try replaceTree(original, in: archiveURL, declaredByteCount: 1 << 36)
        let handle = try FileHandle(forWritingTo: treeURL)
        try handle.truncate(atOffset: 1 << 36)
        try handle.close()
        await expectNodesError(archiveURL, contains: "trailing")
    }

    /// With a matching checksum only the decoder's own bounds checks remain, so
    /// arbitrary bytes must produce an error or a well-formed tree, never a crash.
    @Test
    func testMutatedSectionsWithValidChecksumsNeverCrash() async throws {
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(snapshot: makeWideSnapshot(fileCount: 60), to: archiveURL, options: .init())
        let original = try Data(contentsOf: archiveURL.appending(path: "tree.bin"))
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }

        for _ in 0..<1_000 {
            var mutated = original
            for _ in 0...random(3) {
                mutated[random(mutated.count)] = UInt8(truncatingIfNeeded: random(256))
            }
            try replaceTree(mutated, in: archiveURL)
            do {
                let tree = try await service.importSnapshot(from: archiveURL).snapshot.treeStore
                #expect(tree.nodeCount == 61)
                #expect(tree.indexedNodeIDs().count == 61)
            } catch is ScanArchiveError {
            }
        }
    }

    @Test
    func testRejectsMalformedHierarchies() async throws {
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [])
        let file = makeTestFileNode(id: "/scan/file", name: "file", size: 1)
        let other = makeTestFileNode(id: "/scan/other", name: "other", size: 1)
        let cases: [(name: String, nodes: [(FileNodeRecord, Int)], detail: String)] = [
            ("too many children", [(root, 3), (file, 0), (other, 0)], "too many child references"),
            ("orphans", [(root, 1), (file, 0), (other, 0)], "not reachable"),
            ("no children", [(root, 0), (file, 0)], "not reachable"),
            ("file with children", [(root, 1), (file, 1), (other, 0)], "has children"),
        ]
        for testCase in cases {
            let archiveURL = try await makeArchive(nodes: testCase.nodes)
            do {
                _ = try await service.importSnapshot(from: archiveURL)
                Issue.record("Import should reject \(testCase.name).")
            } catch ScanArchiveError.topology(let detail) {
                #expect(detail.contains(testCase.detail), "\(testCase.name): \(detail)")
            }
        }
    }

    @Test
    func testRejectsDuplicateNodes() async throws {
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [])
        // Equal as Strings although their bytes differ.
        let names = [("file", "file"), ("e\u{301}", "\u{E9}")]
        for (first, second) in names {
            let archiveURL = try await makeArchive(nodes: [
                (root, 2),
                (makeTestFileNode(id: "/scan/\(first)", name: first, size: 1), 0),
                (makeTestFileNode(id: "/scan/\(second)", name: second, size: 1), 0),
            ])
            await expectNodesError(archiveURL, contains: "duplicate node ID")
        }
    }

    @Test(arguments: ["../evil.bin", "a/bcdefghi", "a\0bcdefghi"])
    func testRejectsUnsafePathComponents(component: String) async throws {
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [])
        let file = makeTestFileNode(id: "/scan/placeholder", name: "placeholder", size: 1)
        let archiveURL = try await makeArchive(nodes: [(root, 1), (file, 0)])
        var tree = try Data(contentsOf: archiveURL.appending(path: "tree.bin"))
        // Columns this small are stored uncompressed.
        let range = try #require(tree.range(of: Data("placeholder".utf8)))
        let padded = component.utf8 + Array(repeating: UInt8(ascii: "x"), count: 11 - component.utf8.count)
        tree.replaceSubrange(range, with: padded)
        try replaceTree(tree, in: archiveURL)

        await expectNodesError(archiveURL, contains: "invalid relative path")
    }

    @Test
    func testRejectsExplicitLocationOutsideTarget() async throws {
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [])
        for path in ["/other/file", "/scan/../other", "/scan//file"] {
            let file = makeTestFileNode(id: path, name: "file", size: 1)
            let archiveURL = try await makeArchive(nodes: [(root, 1), (file, 0)])
            await #expect(throws: ScanArchiveError.self, "\(path)") {
                try await service.importSnapshot(from: archiveURL)
            }
        }
    }

    // MARK: Building blocks

    @Test(arguments: [0, 1, 7, 5_000, 40_000])
    func testNodeIDTableMatchesDictionarySemantics(count: Int) throws {
        let ids = (0..<count).map { "/scan/\($0)-\u{E9}" }
        let nodes = ids.map { makeTestFileNode(id: $0, name: "file", size: 1) }
        let table = try makeTable(nodes)

        #expect(table.count == count)
        for (offset, id) in ids.enumerated() {
            #expect(table.index(of: id, in: nodes)?.rawValue == UInt32(offset))
        }
        if count > 0 {
            // Strings compare by canonical equivalence, and so must lookups.
            #expect(table.index(of: "/scan/0-e\u{301}", in: nodes)?.rawValue == 0)
            #expect(throws: FileTreeNodeIDTable.DuplicateID.self) { try makeTable(nodes + [nodes[0]]) }
        }
        #expect(table.index(of: "/scan/missing", in: nodes) == nil)
        #expect(table.index(of: "", in: nodes) == nil)
    }

    /// Hashes this uneven overflow a partition, which must not lose the table.
    @Test
    func testNodeIDTableHandlesSkewedHashes() throws {
        var nodes: [FileNodeRecord] = []
        var candidate = 0
        while nodes.count < 16_384 {
            candidate += 1
            let id = "/scan/\(candidate)"
            guard FileTreeNodeIDTable.hash(id) >> 63 == 1 else { continue }
            nodes.append(makeTestFileNode(id: id, name: "file", size: 1))
        }
        let table = try makeTable(nodes)

        for (offset, node) in nodes.enumerated() {
            #expect(table.index(of: node.id, in: nodes)?.rawValue == UInt32(offset))
        }
    }

    // MARK: Fast path for older formats

    @Test
    func testScannerAgreesWithJSONDecoder() throws {
        let accepted = [
            #"{"v":{"a":0}}"#,
            #"{"x":"file","v":{"a":4096,"l":12,"m":1700000123.5,"f":{"k":1,"d":10,"i":20,"v":77},"k":2}}"#,
            #"{"v":{"f":{"r":"AQIDBA==","k":0},"o":{"c":30,"d":10},"h":true,"a":80,"v":64,"u":90},"x":"résumé-文件-🙂"}"#,
            #"{"i":"/a#b","p":"/a","v":{"n":"System & Data","y":true,"a":9223372036854775807,"c":0,"r":false,"q":true}}"#,
            #"{"x":"d","v":{"d":true,"s":false,"g":true,"z":true,"c":400,"a":1,"m":-12.25}}"#,
        ]
        for line in accepted {
            #expect(try scanned(line) == decoded(line), "\(line)")
        }
        // Valid or not, these must be left to the decoder.
        let deferred = [
            #"{"x":"a\u0301","v":{"a":1}}"#, #"{"x":"a\/b","v":{"a":1}}"#, #"{ "v":{"a":1}}"#, #"{"v":{"a":1}} "#,
            #"{"v":{"a":1,"a":2}}"#, #"{"v":{"a":1,"l":null}}"#, #"{"v":{"a":1,"new":3}}"#, #"{"v":{"a":1.0}}"#,
            #"{"v":{"a":1e3}}"#, #"{"v":{"a":01}}"#, #"{"v":{"a":-1}}"#, #"{"v":{"a":9223372036854775808}}"#,
            #"{"v":{"a":1,"m":1.}}"#, #"{"v":{"a":1,"m":1.2.3}}"#, #"{"v":{"l":1}}"#, #"{"x":"file"}"#, #"{"v":{"a":1}"#,
            #"{"v":{"a":1,}}"#, #"{"v":{"a":1,"m":"# + String(repeating: "9", count: 309) + "}}", #"{"v":{"a":1,"f":{"k":7}}}"#, "", "{}", "[]",
        ]
        for line in deferred {
            #expect(try scanned(line) == nil, "\(line)")
        }
        let invalidUTF8 = Data(#"{"x":""#.utf8) + [0xFF] + Data(#"","v":{"a":1}}"#.utf8)
        #expect(invalidUTF8.withUnsafeBytes { ScanArchiveCompactNode(exportedJSON: $0.bindMemory(to: UInt8.self)) } == nil)
    }

    private func scanned(_ line: String) throws -> String? {
        Data(line.utf8).withUnsafeBytes { ScanArchiveCompactNode(exportedJSON: $0.bindMemory(to: UInt8.self)) }
            .map(contents)
    }

    private func decoded(_ line: String) throws -> String? {
        try contents(JSONDecoder().decode(ScanArchiveCompactNode.self, from: Data(line.utf8)))
    }

    private func contents(_ node: ScanArchiveCompactNode) -> String {
        var text = ""
        dump(node, to: &text)
        return text
    }

    @Test
    func testColumnValuesRoundTripAtTheirLimits() throws {
        let values: [UInt64] = [0, 1, 127, 128, 16_383, 16_384, UInt64(Int64.max), UInt64(Int64.max) + 1, .max - 1, .max]
        var writer = ScanArchiveColumnWriter()
        var previous: UInt64 = 0
        for value in values {
            writer.appendUnsigned(value)
            writer.appendDelta(value, from: previous)
            previous = value
        }
        try writer.bytes.withUnsafeBufferPointer { bytes in
            var reader = ScanArchiveColumnReader(bytes)
            var previous: UInt64 = 0
            for value in values {
                #expect(try reader.readUnsigned() == value)
                previous = try reader.readDelta(from: previous)
                #expect(previous == value)
            }
            #expect(reader.isAtEnd)
            #expect(throws: ScanArchiveSectionStreamError.self) { try reader.readUnsigned() }
        }
        // An eleventh byte, or a tenth above one, would not fit 64 bits.
        let overflow = Array(repeating: UInt8(0xFF), count: 9) + [0x02]
        overflow.withUnsafeBufferPointer { bytes in
            var reader = ScanArchiveColumnReader(bytes)
            #expect(throws: ScanArchiveSectionStreamError.self) { try reader.readUnsigned() }
        }
    }

    @Test
    func testRecordWithDerivedURLEqualsRecordWithExplicitURL() {
        func record(id: String, url: URL?, isDirectory: Bool = false) -> FileNodeRecord {
            FileNodeRecord(
                id: id, url: url, name: "name", isDirectory: isDirectory, isSymbolicLink: false, allocatedSize: 1,
                logicalSize: 1, descendantFileCount: 1, lastModified: nil, isPackage: false, isAccessible: true,
                isSelfAccessible: true, isSynthetic: false, isAutoSummarized: false
            )
        }
        for isDirectory in [false, true] {
            let url = URL(filePath: "/scan/a b", directoryHint: isDirectory ? .isDirectory : .notDirectory)
            let derived = record(id: "/scan/a b", url: nil, isDirectory: isDirectory)
            #expect(derived.url == url)
            #expect(derived == record(id: "/scan/a b", url: url, isDirectory: isDirectory))
            #expect(derived != record(id: "/scan/a b", url: URL(filePath: "/elsewhere"), isDirectory: isDirectory))
            #expect(derived.replacingAllocatedSize(2).explicitURL == nil)
        }
    }

    // MARK: Helpers

    private func makeTable(_ nodes: [FileNodeRecord]) throws -> FileTreeNodeIDTable {
        try nodes.map { FileTreeNodeIDTable.hash($0.id) }.withUnsafeBufferPointer {
            try FileTreeNodeIDTable(nodes: nodes, hashes: $0, cancellation: ParallelCancellation())
        }
    }

    private func makeArchiveURL() throws -> URL {
        let directoryURL = try makeTemporaryDirectory()
        temporaryFiles.track(directoryURL)
        return directoryURL.appending(path: "Export.radixscan", directoryHint: .isDirectory)
    }

    private func roundTrip(_ snapshot: ScanSnapshot) async throws -> ScanSnapshot {
        let archiveURL = try makeArchiveURL()
        _ = try await service.export(snapshot: snapshot, to: archiveURL, options: .init(appVersion: "Tests"))
        return try await service.importSnapshot(from: archiveURL).snapshot
    }

    private func makeWideSnapshot(fileCount: Int) -> ScanSnapshot {
        let children = (0..<fileCount).map { index in
            makeTestFileNode(id: "/scan/file-\(index)", name: "file-\(index)", size: Int64(fileCount - index))
        }
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: children)
        return makeTestSnapshot(root: root, store: FileTreeStore(root: root, childrenByID: [root.id: children]))
    }

    /// Exports a placeholder scan of `/scan`, then swaps in a tree section with
    /// exactly these nodes and child counts, all located below the root.
    private func makeArchive(nodes: [(node: FileNodeRecord, childCount: Int)]) async throws -> URL {
        let archiveURL = try makeArchiveURL()
        let root = nodes[0].node
        _ = try await service.export(
            snapshot: makeTestSnapshot(root: root, store: FileTreeStore(root: root)), to: archiveURL, options: .init()
        )
        var encoder = ScanArchiveFrameEncoder()
        for (offset, entry) in nodes.enumerated() {
            encoder.append(
                entry.node, childCount: entry.childCount, isRoot: offset == 0, parentPrefix: Array("/scan/".utf8)
            )
        }
        var scratch: [UInt8] = []
        try replaceTree(
            ScanArchiveTreeLayout.magic + encoder.finish(scratch: &scratch), in: archiveURL, nodeCount: nodes.count
        )
        return archiveURL
    }

    private func replaceTree(
        _ tree: Data,
        in archiveURL: URL,
        nodeCount: Int? = nil,
        declaredByteCount: Int? = nil,
        updatesChecksum: Bool = true
    ) throws {
        try tree.write(to: archiveURL.appending(path: "tree.bin"))
        let manifestURL = archiveURL.appending(path: "manifest.json")
        var manifest = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
        )
        func update(_ key: String, _ change: (inout [String: Any]) -> Void) {
            var object = manifest[key] as? [String: Any] ?? [:]
            change(&object)
            manifest[key] = object
        }
        update("sectionByteCounts") { $0["nodes"] = declaredByteCount ?? tree.count }
        if updatesChecksum { update("integrity") { $0["nodes"] = checksum(tree) } }
        if let nodeCount { update("snapshot") { $0["nodeCount"] = nodeCount } }
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
    }

    private func checksum(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private func readManifest(from archiveURL: URL) throws -> ScanArchiveDocument {
        try ScanArchiveService.makeJSONDecoder().decode(
            ScanArchiveDocument.self, from: Data(contentsOf: archiveURL.appending(path: "manifest.json"))
        )
    }

    private func expectNodesError(
        _ archiveURL: URL,
        contains expected: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await service.importSnapshot(from: archiveURL)
            Issue.record("Import should fail with \(expected).", sourceLocation: sourceLocation)
        } catch ScanArchiveError.nodes(let detail) {
            #expect(detail.contains(expected), "Unexpected detail: \(detail)", sourceLocation: sourceLocation)
        } catch {
            Issue.record("Unexpected error: \(error)", sourceLocation: sourceLocation)
        }
    }

    /// Compares bytes and bit patterns where `==` would accept near matches.
    private func expectIdentical(
        _ actual: FileTreeStore,
        _ expected: FileTreeStore,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let expectedIDs = expected.indexedNodeIDs()
        try #require(actual.indexedNodeIDs() == expectedIDs, sourceLocation: sourceLocation)
        var mismatches: [String] = []
        for id in expectedIDs {
            guard let lhs = actual.node(id: id), let rhs = expected.node(id: id),
                  lhs == rhs,
                  lhs.id.utf8.elementsEqual(rhs.id.utf8),
                  lhs.name.utf8.elementsEqual(rhs.name.utf8),
                  lhs.url == rhs.url,
                  lhs.lastModified?.timeIntervalSinceReferenceDate.bitPattern
                      == rhs.lastModified?.timeIntervalSinceReferenceDate.bitPattern,
                  lhs.fileIdentity?.darwinIdentity == rhs.fileIdentity?.darwinIdentity,
                  actual.parentID(of: id) == expected.parentID(of: id),
                  actual.childIDs(of: id) == expected.childIDs(of: id) else {
                mismatches.append(id)
                continue
            }
        }
        #expect(mismatches.isEmpty, "Mismatched nodes: \(mismatches.prefix(5))", sourceLocation: sourceLocation)
        let (lhs, rhs) = (actual.aggregateStats, expected.aggregateStats)
        #expect(lhs.totalAllocatedSize == rhs.totalAllocatedSize, sourceLocation: sourceLocation)
        #expect(lhs.totalLogicalSize == rhs.totalLogicalSize, sourceLocation: sourceLocation)
        #expect(lhs.fileCount == rhs.fileCount, sourceLocation: sourceLocation)
        #expect(lhs.directoryCount == rhs.directoryCount, sourceLocation: sourceLocation)
        #expect(lhs.accessibleItemCount == rhs.accessibleItemCount, sourceLocation: sourceLocation)
        #expect(lhs.inaccessibleItemCount == rhs.inaccessibleItemCount, sourceLocation: sourceLocation)
    }
}

/// One small scan exported in each older format: version 3 by release 1.4.1, the
/// others by the code that preceded version 6. Do not regenerate these with
/// current code.
private enum GoldenArchives {
    static let files: [Int: [String: String]] = [
        3: [
            "manifest.json": """
                eyJmb3JtYXRWZXJzaW9uIjozLCJleHBvcnRlZEF0IjoiMjAyNi0xMi0yM1QwNTozMjoyOFoiLCJmb3JtYXQiOiJkZXYuY29saW5raW0ucmFk\
                aXguc2NhbiIsInNuYXBzaG90Ijp7InNjYW5PcHRpb25zRmluZ2VycHJpbnQiOiJYRWtldnZTVjJKWllWNG5aOWlwZi9QYkFob2ZXaVBrbGd1\
                NENqelE2TnhVPSIsInRhcmdldCI6eyJkaXNwbGF5TmFtZSI6IkdvbGRlbiIsImtpbmQiOiJmb2xkZXIiLCJwYXRoIjoiL2dvbGRlbiJ9LCJz\
                Y2FuT3B0aW9ucyI6eyJpQ2xvdWREcml2ZVJvb3RQYXRoIjoiL1VzZXJzL2NvbGluL0xpYnJhcnkvTW9iaWxlIERvY3VtZW50cyIsInRyZWF0\
                UGFja2FnZXNBc0RpcmVjdG9yaWVzIjpmYWxzZSwiaW5jbHVkZUNsb3VkU3RvcmFnZSI6ZmFsc2UsImluY2x1ZGVIaWRkZW5GaWxlcyI6ZmFs\
                c2UsImNsb3VkU3RvcmFnZVJvb3RQYXRoIjoiL1VzZXJzL2NvbGluL0xpYnJhcnkvQ2xvdWRTdG9yYWdlIiwiYXV0b1N1bW1hcml6ZURpcmVj\
                dG9yaWVzIjp0cnVlLCJleGNsdXNpb25QYXR0ZXJucyI6W119LCJyb290SUQiOiIvZ29sZGVuIiwicGF0aE1vZGUiOiJhYnNvbHV0ZSIsImlz\
                Q29tcGxldGUiOnRydWUsInN0YXJ0ZWRBdCI6IjE5NzAtMDEtMDFUMDA6MDA6MTBaIiwiaWQiOiIxMTExMTExMS0yMjIyLTMzMzMtNDQ0NC01\
                NTU1NTU1NTU1NTUiLCJ3YXJuaW5nQ291bnQiOjEsImZpbmlzaGVkQXQiOiIxOTcwLTAxLTAxVDAwOjAwOjIwWiIsIm5vZGVDb3VudCI6OH0s\
                ImNyZWF0ZWRCeSI6eyJhcHBWZXJzaW9uIjoiMS40LjEiLCJzd2lmdFNjaGVtYSI6IlNjYW5BcmNoaXZlVjMiLCJhcHAiOiJSYWRpeCJ9LCJp\
                bnRlZ3JpdHkiOnsiYWxnb3JpdGhtIjoic2hhMjU2Iiwibm9kZXMiOiJlMWhzVGxwUlllU1FUamxBK2gvRGpOQi9oUElIaGxyZmpkblZtck5r\
                N3RrPSJ9LCJzZWN0aW9ucyI6eyJ3YXJuaW5ncyI6Indhcm5pbmdzLmpzb24iLCJzdGF0cyI6InN0YXRzLmpzb24iLCJ0b3BvbG9neSI6InRv\
                cG9sb2d5Lmpzb24iLCJub2RlcyI6Im5vZGVzLmpzb25sIn19
                """,
            "nodes.jsonl": """
                eyJyIjpmYWxzZSwiYSI6MjcwLCJsIjozMDAsIm4iOiJnb2xkZW4iLCJjIjo0MDMsIm0iOjE3MDAwMDAwMDAsImQiOnRydWUsImkiOiIvZ29s\
                ZGVuIiwicSI6dHJ1ZX0KeyJhIjoyMzAsImkiOiIvZ29sZGVuL3N1YiIsImMiOjMsIm0iOjE3MDAwMDAwMDAsImQiOnRydWUsInEiOnRydWUs\
                InIiOmZhbHNlLCJuIjoic3ViIiwibCI6MjUwfQp7ImYiOnsiayI6MSwiaSI6MjAsImQiOjEwfSwibiI6ImhhcmQuYmluIiwiYSI6MTAwLCJs\
                IjoxMjAsIm0iOjE3MDAwMDAxMjMuNSwiayI6MiwiaSI6Ii9nb2xkZW4vc3ViL2hhcmQuYmluIiwidSI6NDB9CnsiZiI6eyJrIjowLCJyIjoi\
                QVFJREJBPT0ifSwiaSI6Ii9nb2xkZW4vc3ViL3LDqXN1bcOpLeaWh+S7ti3wn5mCLnR4dCIsImEiOjgwLCJuIjoicmXMgXN1bWXMgS3mlofk\
                u7Yt8J+Zgi50eHQiLCJtIjoxNzAwMDAwMTIzLjV9CnsiaSI6Ii9nb2xkZW4vc3ViL2xvY2tlZCIsInIiOmZhbHNlLCJtIjoxNzAwMDAwMTIz\
                LjUsImEiOjUwLCJuIjoibG9ja2VkIn0KeyJhIjozMCwiaSI6Ii9nb2xkZW4vY2FjaGUiLCJjIjo0MDAsImQiOnRydWUsInoiOnRydWUsIm4i\
                OiJjYWNoZSIsImwiOjM1fQp7InAiOiIvZ29sZGVuIiwibiI6IlN5c3RlbSAmIFVuYXR0cmlidXRlZCIsImkiOiIvZ29sZGVuI3N5c3RlbS11\
                bmF0dHJpYnV0ZWQiLCJhIjoxMCwiYyI6MCwieSI6dHJ1ZX0KeyJhIjowLCJsIjo1LCJzIjp0cnVlLCJjIjowLCJuIjoiQWxpYXMgTmFtZSIs\
                Im0iOjE3MDAwMDAxMjMuNSwiaSI6Ii9nb2xkZW4vYWxpYXMifQo=
                """,
            "stats.json": """
                eyJmaWxlQ291bnQiOjQwMywiaW5hY2Nlc3NpYmxlSXRlbUNvdW50IjozLCJkaXJlY3RvcnlDb3VudCI6MywiYWNjZXNzaWJsZUl0ZW1Db3Vu\
                dCI6NSwidG90YWxBbGxvY2F0ZWRTaXplIjoyNzAsInRvdGFsTG9naWNhbFNpemUiOjMwMH0=
                """,
            "topology.json": """
                eyJjIjp7IjAiOlsxLDUsNiw3XSwiMSI6WzIsMyw0XX0sInIiOjB9
                """,
            "warnings.json": """
                W3sibWVzc2FnZSI6IlBlcm1pc3Npb24gZGVuaWVkIiwiY2F0ZWdvcnkiOiJwZXJtaXNzaW9uRGVuaWVkIiwicGF0aCI6Ii9nb2xkZW4vc3Vi\
                L2xvY2tlZCJ9XQ==
                """,
        ],
        4: [
            "manifest.json": """
                eyJzZWN0aW9ucyI6eyJub2RlcyI6Im5vZGVzLmpzb25sIiwidG9wb2xvZ3kiOiJ0b3BvbG9neS5qc29uIiwic3RhdHMiOiJzdGF0cy5qc29u\
                Iiwid2FybmluZ3MiOiJ3YXJuaW5ncy5qc29uIn0sImV4cG9ydGVkQXQiOiIyMDI2LTEyLTIxVDIwOjE5OjI0WiIsImNyZWF0ZWRCeSI6eyJh\
                cHAiOiJSYWRpeCIsImFwcFZlcnNpb24iOiIxLjguMCIsInN3aWZ0U2NoZW1hIjoiU2NhbkFyY2hpdmVWNCJ9LCJmb3JtYXRWZXJzaW9uIjo0\
                LCJzbmFwc2hvdCI6eyJzY2FuT3B0aW9ucyI6eyJpbmNsdWRlSGlkZGVuRmlsZXMiOmZhbHNlLCJleGNsdXNpb25QYXR0ZXJucyI6W10sInRy\
                ZWF0UGFja2FnZXNBc0RpcmVjdG9yaWVzIjpmYWxzZSwiYXV0b1N1bW1hcml6ZURpcmVjdG9yaWVzIjp0cnVlfSwiaXNDb21wbGV0ZSI6dHJ1\
                ZSwibm9kZUNvdW50Ijo4LCJwYXRoTW9kZSI6ImFic29sdXRlIiwiZmluaXNoZWRBdCI6IjE5NzAtMDEtMDFUMDA6MDA6MjBaIiwicm9vdElE\
                IjoiL2dvbGRlbiIsIndhcm5pbmdDb3VudCI6MSwidGFyZ2V0Ijp7InBhdGgiOiIvZ29sZGVuIiwia2luZCI6ImZvbGRlciIsImRpc3BsYXlO\
                YW1lIjoiR29sZGVuIn0sInN0YXJ0ZWRBdCI6IjE5NzAtMDEtMDFUMDA6MDA6MTBaIiwic2Nhbk9wdGlvbnNGaW5nZXJwcmludCI6IlJzRXBL\
                R29lM0xORnFIVjJDckt6aDV4ZFU3NmVLc2RNTzJpMk4vNzNyVDg9IiwiaWQiOiIxMTExMTExMS0yMjIyLTMzMzMtNDQ0NC01NTU1NTU1NTU1\
                NTUifSwiZm9ybWF0IjoiZGV2LmNvbGlua2ltLnJhZGl4LnNjYW4iLCJpbnRlZ3JpdHkiOnsiYWxnb3JpdGhtIjoic2hhMjU2Iiwibm9kZXMi\
                OiJ0WVp3ZXFLNWEzV011NktudW1MMHg4VnlmLzVjUnNXSEt1YzhBSHlBditNPSJ9fQ==
                """,
            "nodes.jsonl": """
                eyJ2Ijp7Im4iOiJnb2xkZW4iLCJxIjp0cnVlLCJsIjozMDAsImMiOjQwMywiYSI6MjcwLCJyIjpmYWxzZSwiZCI6dHJ1ZSwibSI6MTcwMDAw\
                MDAwMH19CnsidiI6eyJxIjp0cnVlLCJsIjoyNTAsImMiOjMsInIiOmZhbHNlLCJhIjoyMzAsImQiOnRydWUsIm0iOjE3MDAwMDAwMDB9LCJ4\
                Ijoic3ViIn0KeyJ2Ijp7ImwiOjEyMCwiZiI6eyJrIjoxLCJkIjoxMCwidiI6NzcsImkiOjIwfSwiYSI6MTAwLCJtIjoxNzAwMDAwMTIzLjUs\
                ImsiOjIsInUiOjQwfSwieCI6ImhhcmQuYmluIn0KeyJ4IjoicmXMgXN1bWXMgS3mlofku7Yt8J+Zgi50eHQiLCJ2Ijp7Im8iOnsiZCI6MTAs\
                ImMiOjMwfSwidiI6NjQsImgiOnRydWUsImEiOjgwLCJtIjoxNzAwMDAwMTIzLjUsImYiOnsiciI6IkFRSURCQT09IiwiayI6MH19fQp7InYi\
                OnsiYSI6NTAsInIiOmZhbHNlLCJtIjoxNzAwMDAwMTIzLjV9LCJ4IjoibG9ja2VkIn0KeyJ2Ijp7ImQiOnRydWUsImMiOjQwMCwieiI6dHJ1\
                ZSwiYSI6MzAsImwiOjM1fSwieCI6ImNhY2hlIn0KeyJwIjoiL2dvbGRlbiIsImkiOiIvZ29sZGVuI3N5c3RlbS11bmF0dHJpYnV0ZWQiLCJ2\
                Ijp7InkiOnRydWUsImEiOjEwLCJjIjowLCJuIjoiU3lzdGVtICYgVW5hdHRyaWJ1dGVkIn19CnsidiI6eyJtIjoxNzAwMDAwMTIzLjUsImEi\
                OjAsImwiOjUsInMiOnRydWUsIm4iOiJBbGlhcyBOYW1lIiwiYyI6MH0sIngiOiJhbGlhcyJ9Cg==
                """,
            "stats.json": """
                eyJhY2Nlc3NpYmxlSXRlbUNvdW50Ijo1LCJpbmFjY2Vzc2libGVJdGVtQ291bnQiOjMsInRvdGFsTG9naWNhbFNpemUiOjMwMCwidG90YWxB\
                bGxvY2F0ZWRTaXplIjoyNzAsImZpbGVDb3VudCI6NDAzLCJkaXJlY3RvcnlDb3VudCI6M30=
                """,
            "topology.json": """
                eyJyIjowLCJjIjp7IjAiOlsxLDUsNiw3XSwiMSI6WzIsMyw0XX19
                """,
            "warnings.json": """
                W3siYWZmZWN0c0NvdmVyYWdlIjp0cnVlLCJjYXRlZ29yeSI6InBlcm1pc3Npb25EZW5pZWQiLCJtZXNzYWdlIjoiUGVybWlzc2lvbiBkZW5p\
                ZWQiLCJwYXRoIjoiL2dvbGRlbi9zdWIvbG9ja2VkIn1d
                """,
        ],
        5: [
            "manifest.json": """
                eyJmb3JtYXRWZXJzaW9uIjo1LCJzZWN0aW9uQnl0ZUNvdW50cyI6eyJub2RlcyI6NDA4LCJzdGF0cyI6MTM0LCJ0b3BvbG9neSI6NTEsIndh\
                cm5pbmdzIjoxMTR9LCJzZWN0aW9ucyI6eyJub2RlcyI6Im5vZGVzLmpzb25sLmx6ZnNlIiwidG9wb2xvZ3kiOiJ0b3BvbG9neS5qc29uLmx6\
                ZnNlIiwic3RhdHMiOiJzdGF0cy5qc29uIiwid2FybmluZ3MiOiJ3YXJuaW5ncy5qc29uIn0sImV4cG9ydGVkQXQiOiIyMDI2LTEyLTIxVDIw\
                OjE5OjI0WiIsInNlY3Rpb25FbmNvZGluZ3MiOnsibm9kZXMiOiJsemZzZSIsInRvcG9sb2d5IjoibHpmc2UiLCJzdGF0cyI6ImlkZW50aXR5\
                Iiwid2FybmluZ3MiOiJpZGVudGl0eSJ9LCJpbnRlZ3JpdHkiOnsibm9kZXMiOiJmQzNSeEVSdW85ajJ3V1RDM2c1SlMvTWl4SVNrajR3ek42\
                dVZkQzFocmxZPSIsInN0YXRzIjoiUWpxdU9WUTFjaW1TTkJ6ZE1tRktMcCsxbCs1akl0NFI1akpCTzB6dmxHbz0iLCJ0b3BvbG9neSI6IkRV\
                eEtSTW1VdDMraDI5d255UmRxcVluK2JBUCtRNFZEc0hSdjRnQkFlYkE9IiwiYWxnb3JpdGhtIjoic2hhMjU2Iiwid2FybmluZ3MiOiJadTlU\
                aWtZRjNncm84UVNXMkwwRG5QdnlYelpyN1JuTWlEcnI3OXBpdUM0PSIsImRvbWFpbiI6ImRlY29kZWQtc2VjdGlvbi1ieXRlcyJ9LCJmb3Jt\
                YXQiOiJkZXYuY29saW5raW0ucmFkaXguc2NhbiIsInNuYXBzaG90Ijp7InRhcmdldCI6eyJkaXNwbGF5TmFtZSI6IkdvbGRlbiIsInBhdGgi\
                OiIvZ29sZGVuIiwia2luZCI6ImZvbGRlciJ9LCJzY2FuT3B0aW9uc0ZpbmdlcnByaW50IjoiUnNFcEtHb2UzTE5GcUhWMkNyS3poNXhkVTc2\
                ZUtzZE1PMmkyTi83M3JUOD0iLCJpc0NvbXBsZXRlIjp0cnVlLCJ3YXJuaW5nQ291bnQiOjEsInN0YXJ0ZWRBdCI6IjE5NzAtMDEtMDFUMDA6\
                MDA6MTBaIiwicm9vdElEIjoiL2dvbGRlbiIsIm5vZGVDb3VudCI6OCwic2Nhbk9wdGlvbnMiOnsiaW5jbHVkZUhpZGRlbkZpbGVzIjpmYWxz\
                ZSwiZXhjbHVzaW9uUGF0dGVybnMiOltdLCJ0cmVhdFBhY2thZ2VzQXNEaXJlY3RvcmllcyI6ZmFsc2UsImF1dG9TdW1tYXJpemVEaXJlY3Rv\
                cmllcyI6dHJ1ZX0sImlkIjoiMTExMTExMTEtMjIyMi0zMzMzLTQ0NDQtNTU1NTU1NTU1NTU1IiwiZmluaXNoZWRBdCI6IjE5NzAtMDEtMDFU\
                MDA6MDA6MjBaIiwicGF0aE1vZGUiOiJhYnNvbHV0ZSJ9LCJjcmVhdGVkQnkiOnsic3dpZnRTY2hlbWEiOiJTY2FuQXJjaGl2ZVY1IiwiYXBw\
                IjoiUmFkaXgiLCJhcHBWZXJzaW9uIjoiMS44LjAifX0=
                """,
            "nodes.jsonl.lzfse": """
                YnZ4br8CAACIAQAA4B57InYiOnsibCI6MzAwLCJuIjoiZ29sZGVuIiwiZCI6dHJ1ZSwiYyI6NDAzLCJxKBHlYSI6MjcAL+ZtIjoxNzAgAe0s\
                InIiOmZhbHNlfX0KOFjISzI1MPo4SfZoOjPzOFP15H0sIngAkuRzdWIiMFNGaxA5SHMxAGGGMTJIo3XIIiwiZvOILTEs5zc3LCJpIjoIIEgw\
                ZGhfffTlMTIzLjUgYehoYXJkLmJpbjhmaKJoAA6QcDY0QEc4SBxvCMQ4U/EodBjH6iJBUUlEQkE9PSI4bv/ncmXMgXN1bQAG4AAt5paH5Lu2\
                LfCfmYIudHh0OIA4OvU5IvIAi2kaNeZsb2NrZWQ4N2lZZPMIpGgQegnhYco1KD3lY2FjaGUQPEAOcGn4L/FoDmny4AIjc3lzdGVtLXVuYXR0\
                cmlidXQAblhsLG5585BcMTAiQlA1U+QgJiBVODfyaN198AJQO2EApAAMaFdzCErrQWxpYXMgTmFtZSIYYSC76GFsaWFzIn0KBgAAAAAAAABi\
                dngk
                """,
            "stats.json": """
                eyJhY2Nlc3NpYmxlSXRlbUNvdW50Ijo1LCJpbmFjY2Vzc2libGVJdGVtQ291bnQiOjMsInRvdGFsTG9naWNhbFNpemUiOjMwMCwidG90YWxB\
                bGxvY2F0ZWRTaXplIjoyNzAsImZpbGVDb3VudCI6NDAzLCJkaXJlY3RvcnlDb3VudCI6M30=
                """,
            "topology.json.lzfse": """
                YnZ4LScAAAB7InIiOjAsImMiOnsiMCI6WzEsNSw2LDddLCIxIjpbMiwzLDRdfX1idngk
                """,
            "warnings.json": """
                W3siYWZmZWN0c0NvdmVyYWdlIjp0cnVlLCJjYXRlZ29yeSI6InBlcm1pc3Npb25EZW5pZWQiLCJtZXNzYWdlIjoiUGVybWlzc2lvbiBkZW5p\
                ZWQiLCJwYXRoIjoiL2dvbGRlbi9zdWIvbG9ja2VkIn1d
                """,
        ],
    ]
}

private extension ScanArchiveFrameEncoder {
    mutating func append(_ node: FileNodeRecord, childCount: Int, isRoot: Bool, parentPrefix: [UInt8]?) {
        withUnsafePointer(to: node) {
            append($0, childCount: childCount, isRoot: isRoot, parentPrefix: parentPrefix)
        }
    }
}
