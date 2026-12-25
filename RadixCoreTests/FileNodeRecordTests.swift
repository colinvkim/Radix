import Foundation
import Testing

@testable import RadixCore

struct FileNodeRecordTests {
    @Test
    func testDirectoryAggregatesMixedChildrenRegardlessOfOrder() {
        let file = makeTestFileNode(id: "/root/file", name: "file", size: 3)
            .replacingAllocatedSize(2)
        let directory = makeTestSummarizedDirectoryNode(
            id: "/root/directory", name: "directory", size: 7, descendantFileCount: 5
        )
        let symbolicLink = makeTestFileNode(
            id: "/root/link", name: "link", size: 11,
            isSymbolicLink: true, isAccessible: false
        )
        let synthetic = makeTestFileNode(
            id: "/root/synthetic", name: "synthetic", size: 13, isSynthetic: true
        )
        let children = [file, symbolicLink, directory, synthetic]

        for orderedChildren in [children, Array(children.reversed())] {
            let root = makeTestDirectoryNode(id: "/root", name: "root", children: orderedChildren)

            #expect(root.allocatedSize == 33)
            #expect(root.logicalSize == 34)
            #expect(root.descendantFileCount == 6)
            #expect(!(root.isAccessible))
            #expect(root.isSelfAccessible)
            #expect(!root.isAutoSummarized)
        }
    }

    @Test
    func testDirectoryClampsSignedSizesAndNonnegativeFileCount() {
        let positiveOverflow = makeTestDirectoryNode(
            id: "/positive",
            name: "positive",
            children: [
                makeTestFileNode(id: "/positive/a", name: "a", size: .max),
                makeTestFileNode(id: "/positive/b", name: "b", size: 1),
            ]
        )
        let negativeOverflow = makeTestDirectoryNode(
            id: "/negative",
            name: "negative",
            children: [
                makeTestFileNode(id: "/negative/a", name: "a", size: .min),
                makeTestFileNode(id: "/negative/b", name: "b", size: -1),
            ]
        )
        let countOverflow = makeTestDirectoryNode(
            id: "/count",
            name: "count",
            children: [
                makeTestSummarizedDirectoryNode(
                    id: "/count/summary", name: "summary", size: 0, descendantFileCount: .max
                ),
                makeTestFileNode(id: "/count/file", name: "file"),
            ]
        )

        #expect(positiveOverflow.allocatedSize == Int64.max)
        #expect(positiveOverflow.logicalSize == Int64.max)
        #expect(negativeOverflow.allocatedSize == Int64.min)
        #expect(negativeOverflow.logicalSize == Int64.min)
        #expect(countOverflow.descendantFileCount == Int.max)
    }

    @Test
    func testVolumeRootUsesVolumeKindWhileOrdinaryDirectoriesRemainFolders() {
        let volumeRoot = makeTestDirectoryNode(id: "/", name: "Macintosh HD", children: [])
        let volumeTarget = ScanTarget(url: volumeRoot.url, kind: .volume)
        let ordinaryFolder = makeTestDirectoryNode(id: "/Users", name: "Users", children: [])

        #expect(volumeRoot.itemKind(activeTarget: volumeTarget) == String(localized: "Volume"))
        #expect(ordinaryFolder.itemKind(activeTarget: volumeTarget) == String(localized: "Folder"))
        #expect(volumeRoot.itemKind(activeTarget: ScanTarget(url: volumeRoot.url, kind: .folder)) == String(localized: "Folder"))
    }

    @Test
    func testSyntheticVolumeVisualizationRootUsesVolumeKind() {
        let target = ScanTarget(url: URL(filePath: "/", directoryHint: .isDirectory), kind: .volume)
        let visualizationRoot = FileNodeRecord.directory(
            id: "/\u{0}radix-volume-capacity",
            url: target.url,
            name: "Macintosh HD",
            children: [],
            lastModified: nil,
            isPackage: false,
            isAccessible: true
        )

        #expect(visualizationRoot.itemKind(activeTarget: target) == String(localized: "Volume"))
    }

    @Test(arguments: ["Excluded & Unattributed", "System & Unattributed", "Unrecognized synthetic name"])
    func testSyntheticDisplayNamesKeepStableStoredNames(name: String) {
        let synthetic = makeTestFileNode(id: "/synthetic", name: name, isSynthetic: true)
        let regular = makeTestFileNode(id: "/regular", name: name)
        let expected: String
        switch name {
        case "Excluded & Unattributed": expected = String(localized: "Excluded & Unattributed")
        case "System & Unattributed": expected = String(localized: "System & Unattributed")
        default: expected = name
        }

        #expect(synthetic.name == name)
        #expect(synthetic.displayName == expected)
        #expect(regular.displayName == name)
    }

    @Test(arguments: [
        IconCase(synthetic: true, symbolicLink: true, package: true, directory: true, expected: "internaldrive.fill"),
        IconCase(synthetic: false, symbolicLink: true, package: true, directory: true, expected: "arrowshape.turn.up.right.circle.fill"),
        IconCase(synthetic: false, symbolicLink: false, package: true, directory: true, expected: "shippingbox.fill"),
        IconCase(synthetic: false, symbolicLink: false, package: false, directory: true, expected: "folder.fill"),
        IconCase(synthetic: false, symbolicLink: false, package: false, directory: false, expected: "doc.fill"),
    ])
    func testSystemImagesRespectSyntheticLinkPackageAndDirectoryPrecedence(icon: IconCase) {
        let node = FileNodeRecord(
            id: "/node", url: URL(filePath: "/node"), name: "node",
            isDirectory: icon.directory, isSymbolicLink: icon.symbolicLink,
            allocatedSize: 0, logicalSize: 0, descendantFileCount: 0, lastModified: nil,
            isPackage: icon.package, isAccessible: true, isSelfAccessible: true,
            isSynthetic: icon.synthetic, isAutoSummarized: false
        )

        #expect(node.systemImageName == icon.expected)
    }

    struct IconCase: Sendable {
        let synthetic: Bool
        let symbolicLink: Bool
        let package: Bool
        let directory: Bool
        let expected: String
    }

    @Test
    func testSharedAPFSStorageStatusDistinguishesFullAndPartialClones() throws {
        let fullClone = makeTestFileNode(
            id: "/full.bin",
            name: "full.bin",
            cloneIdentity: CloneIdentity(device: 1, cloneID: 2),
            mayShareDataBlocks: true
        )
        let partialClone = makeTestFileNode(
            id: "/partial.bin",
            name: "partial.bin",
            mayShareDataBlocks: true
        )
        let regularFile = makeTestFileNode(id: "/regular.bin", name: "regular.bin")

        let fullStatus = try #require(fullClone.sharedStorageStatusText)
        let partialStatus = try #require(partialClone.sharedStorageStatusText)
        let fullDescription = try #require(fullClone.sharedStorageDescription)
        let partialDescription = try #require(partialClone.sharedStorageDescription)
        #expect(!fullStatus.isEmpty && !partialStatus.isEmpty)
        #expect(fullStatus != partialStatus)
        #expect(fullClone.secondaryStatusText == fullStatus)
        #expect(partialClone.secondaryStatusText == partialStatus)
        #expect(!fullDescription.isEmpty && !partialDescription.isEmpty)
        #expect(fullDescription != partialDescription)
        #expect(regularFile.sharedStorageStatusText == nil)
        #expect(regularFile.sharedStorageDescription == nil)
    }

    @Test
    func testSharedStorageStatusRemainsAvailableWhenAccessStatusTakesPrecedence() {
        let inaccessibleClone = makeTestFileNode(
            id: "/inaccessible-clone.bin",
            name: "inaccessible-clone.bin",
            cloneIdentity: CloneIdentity(device: 1, cloneID: 2),
            mayShareDataBlocks: true,
            isAccessible: false
        )

        #expect(inaccessibleClone.secondaryStatusText != nil)
        #expect(inaccessibleClone.sharedStorageStatusText != nil)
        #expect(inaccessibleClone.secondaryStatusText != inaccessibleClone.sharedStorageStatusText)
        #expect(inaccessibleClone.sharedStorageDescription != nil)
    }

    @Test
    func testOnlyURLsThatDifferFromTheDerivedOneAreStored() {
        let names = ["file.txt", "a b", "50% #1?;x", "%41", ".hidden", "...", "a:b", "caf\u{E9}", "cafe\u{301}", "\u{212B}", "\u{1F389}\n"]
        for parent in ["/", "/tmp/folder", "/tmp/caf\u{E9}"] {
            let parentURL = URL(filePath: parent, directoryHint: .isDirectory)
            for name in names {
                for isDirectory in [true, false] {
                    let hint: URL.DirectoryHint = isDirectory ? .isDirectory : .notDirectory
                    let url = parentURL.appending(path: name, directoryHint: hint)
                    let explicit = FileNodeRecord.explicitURL(url, id: url.path, isDirectory: isDirectory)
                    let node = makeNode(id: url.path, url: explicit, isDirectory: isDirectory)
                    #expect(node.url == url)
                    #expect(node.url.absoluteString == url.absoluteString)
                    #expect(node.url.path.utf8.elementsEqual(url.path.utf8))
                }
            }
        }

        let file = URL(filePath: "/tmp/folder/file.txt", directoryHint: .notDirectory)
        #expect(FileNodeRecord.explicitURL(file, id: file.path, isDirectory: false) == nil)
        let root = URL(filePath: "/", directoryHint: .isDirectory)
        #expect(FileNodeRecord.explicitURL(root, id: root.path, isDirectory: true) == nil)

        // A link to a folder can come from Foundation with a trailing slash.
        let link = URL(filePath: "/tmp/link", directoryHint: .isDirectory)
        #expect(FileNodeRecord.explicitURL(link, id: link.path, isDirectory: false) == link)
        let withoutHint = URL(filePath: "/tmp/caf\u{E9}", directoryHint: .notDirectory)
        #expect(FileNodeRecord.explicitURL(withoutHint, id: withoutHint.path, isDirectory: true) == withoutHint)
    }

    @Test
    func testScannedNodesHaveNoStoredURLAndTheURLOfTheirParentPlusName() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "100% caf\u{E9}", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["plain.txt", "a#b?.txt", "e\u{301}.txt"] {
            try Data([1]).write(to: folder.appending(path: name, directoryHint: .notDirectory))
        }
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "link", directoryHint: .notDirectory), withDestinationURL: folder
        )

        for usesFoundation in [false, true] {
            let engine = usesFoundation
                ? ScanEngine(directoryContents: { url, keys, options, _ in
                    try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: options)
                })
                : ScanEngine()
            var snapshot: ScanSnapshot?
            for try await event in engine.scan(target: ScanTarget(url: root), options: ScanOptions()) {
                if case .finished(let finished) = event { snapshot = finished }
            }
            let store = try #require(snapshot).treeStore
            #expect(store.nodeCount == 6)
            for index in store.indexedNodeIndices() {
                let node = try #require(store.node(at: index))
                #expect(node.url.path == node.id)
                #expect(node.url.hasDirectoryPath == node.isDirectory || node.isSymbolicLink)
                if !usesFoundation { #expect(node.explicitURL == nil) }
                if let parent = store.parent(of: node.id) {
                    #expect(node.url.path == parent.url.appending(path: node.name).path)
                }
            }
        }
    }

    @Test
    func testRecordStaysSmall() {
        // Scans of millions of files keep one of these for each.
        #expect(MemoryLayout<FileNodeRecord>.stride <= 96)
    }

    @Test
    func testPackedFieldsKeepTheirValues() {
        let date = Date(timeIntervalSinceReferenceDate: 12.5)
        let identities: [FileIdentity?] = [
            nil,
            FileIdentity(device: 16_777_234, inode: .max, birthTime: date),
            FileIdentity(device: 0, inode: 0),
            FileIdentity(device: UInt64(bitPattern: -5), inode: 7),
            FileIdentity(device: 1 << 40, inode: 7, birthTime: date),
            FileIdentity(device: 1, inode: 7, volumeToken: 9, birthTime: date),
            FileIdentity(resourceIdentifier: Data([1, 2, 3]), birthTime: date),
        ]
        for identity in identities {
            for lastModified in [nil, date, Date(timeIntervalSinceReferenceDate: 0)] {
                for clone in [nil, CloneIdentity(device: 0, cloneID: 0), CloneIdentity(device: 3, cloneID: 4)] {
                    for (linkCount, unduplicated, data) in [(1, 10, 10), (3, 10, 10), (1, 12, 5), (0, 10, 0)] {
                        let node = FileNodeRecord(
                            id: "/a", url: nil, name: "a", isDirectory: false, isSymbolicLink: false,
                            allocatedSize: 10, unduplicatedAllocatedSize: Int64(unduplicated), dataAllocatedSize: Int64(data),
                            logicalSize: 8, descendantFileCount: 1, lastModified: lastModified,
                            fileIdentity: identity, linkCount: UInt64(linkCount), cloneIdentity: clone,
                            isPackage: false, isAccessible: true, isSelfAccessible: false,
                            isSynthetic: false, isAutoSummarized: false
                        )
                        #expect(node.lastModified == lastModified)
                        #expect(node.fileIdentity == identity)
                        #expect(node.fileIdentity?.birthTime == identity?.birthTime)
                        #expect(node.fileIdentity?.darwinIdentity == identity?.darwinIdentity)
                        #expect(node.cloneIdentity == clone)
                        #expect(node.linkCount == UInt64(linkCount))

                        let resized = node.replacingAllocatedSize(0)
                        #expect(resized.allocatedSize == 0)
                        #expect(resized.unduplicatedAllocatedSize == Int64(unduplicated))
                        #expect(resized.dataAllocatedSize == Int64(data))
                        #expect(resized.fileIdentity == identity && resized.cloneIdentity == clone)
                        #expect(resized != node)
                        #expect(resized.replacingAllocatedSize(10) == node)
                    }
                }
            }
        }
    }

    @Test
    func testIdentityEvidenceDoesNotAffectEquality() {
        let identities = [
            FileIdentity(device: 1, inode: 7),
            FileIdentity(device: 1, inode: 7, birthTime: Date(timeIntervalSinceReferenceDate: 3)),
            FileIdentity(device: 1, inode: 7, volumeToken: 9),
        ]
        let nodes = identities.map { makeNode(id: "/a", url: nil, isDirectory: false, fileIdentity: $0) }
        #expect(nodes.allSatisfy { $0 == nodes[0] })
        #expect(nodes[0] != makeNode(
            id: "/a", url: nil, isDirectory: false, fileIdentity: FileIdentity(device: 1, inode: 8)
        ))
    }

    @Test
    func testDirectoryTotalsReplaceEveryAllocatedSize() {
        let directory = makeNode(id: "/a", url: nil, isDirectory: true)
        let updated = directory.replacingTotals(
            allocatedSize: 5, logicalSize: 4, descendantFileCount: 3, childrenAreAccessible: false
        )
        #expect(updated.allocatedSize == 5 && updated.unduplicatedAllocatedSize == 5 && updated.dataAllocatedSize == 5)
        #expect(updated.logicalSize == 4 && updated.descendantFileCount == 3)
        #expect(!updated.isAccessible && updated.isSelfAccessible)
        let accessible = updated.replacingTotals(
            allocatedSize: 0, logicalSize: 0, descendantFileCount: 0, childrenAreAccessible: true
        )
        #expect(accessible == directory)
    }

    @Test(arguments: [
        ("/root", "file.txt"), ("/", "file.txt"), ("/caf\u{E9}", "e\u{301}.txt"), ("/root", "a much longer name than fits inline"),
    ])
    func testSharedParentPathKeepsTheID(parent: String, name: String) throws {
        let id = (parent == "/" ? "/" : parent + "/") + name
        let node = makeNode(id: id, url: nil, isDirectory: false, name: name)
        let sharing = node.sharingPath(ofParent: parent)
        #expect(sharing.id.utf8.elementsEqual(id.utf8))
        #expect(sharing == node)
        #expect(sharing.url == node.url)
        #expect(sharing.hasID(id) && sharing.hasID(id.decomposedStringWithCanonicalMapping))
        #expect(!sharing.hasID(id + "x") && !sharing.hasID(parent) && !sharing.hasID(""))
        #expect(sharing != makeNode(id: id + "x", url: nil, isDirectory: false, name: name))

        let nodes = [makeNode(id: parent, url: nil, isDirectory: true), sharing]
        let table = try FileTreeNodeIDTable(nodes: nodes, cancellation: ParallelCancellation())
        #expect(table.index(of: id.precomposedStringWithCanonicalMapping, in: nodes)?.rawValue == 1)
    }

    /// Equal IDs need equal hashes, however they are spelled and stored.
    @Test
    func testHashesOfEqualIDsAreEqual() {
        let pieces = [
            "a", "folder", "12345678", "a longer name of a file", "\u{E9}", "e\u{301}", "\u{301}", "한", "\u{1112}\u{1161}\u{11AB}",
            "\u{212A}", "K", ";", "\u{37E}", "`", "\u{1FEF}", "\u{212B}", "\u{C5}", "\0", " ", "\u{2000}", "\u{2002}", "👩‍💻",
        ]
        var random = SplitMix(state: 5)
        var nodes: [FileNodeRecord] = []
        var sharingNodes: [FileNodeRecord] = []
        for _ in 0..<2_000 {
            func text(_ count: ClosedRange<Int>) -> String {
                (0..<Int.random(in: count, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            }
            let parent = "/" + (0..<Int.random(in: 0...3, using: &random)).map { _ in text(1...2) }.joined(separator: "/")
            for _ in 0..<3 {
                let name = text(1...4)
                let id = (parent == "/" ? "/" : parent + "/") + name
                let hash = FileTreeNodeIDTable.hash(id)
                for spelling in [
                    id.precomposedStringWithCanonicalMapping, id.decomposedStringWithCanonicalMapping,
                    id.replacingOccurrences(of: "\u{212A}", with: "K"), id.replacingOccurrences(of: "\u{37E}", with: ";"),
                ] where spelling == id {
                    #expect(FileTreeNodeIDTable.hash(spelling) == hash, "\(id.debugDescription)")
                }
                nodes.append(makeNode(id: id, url: nil, isDirectory: false, name: name))
                sharingNodes.append(nodes.last!.sharingPath(ofParent: parent))
            }
        }
        for nodes in [nodes, sharingNodes] {
            nodes.withUnsafeBufferPointer { nodes in
                var hasher = FileTreeNodeIDHash.Sequential()
                for offset in nodes.indices {
                    let hash = hasher.hash(of: nodes.baseAddress! + offset)
                    #expect(hash == FileTreeNodeIDTable.hash(nodes[offset].id), "\(nodes[offset].id.debugDescription)")
                }
            }
        }
        #expect(FileTreeNodeIDTable.hash("/a/b") != FileTreeNodeIDTable.hash("/ab"))
        #expect(FileTreeNodeIDTable.hash("/a") != FileTreeNodeIDTable.hash("/a/"))
        #expect(FileTreeNodeIDTable.hash("/a") != FileTreeNodeIDTable.hash("/a\0"))
    }

    @Test
    func testEveryScalarEqualToAnASCIICharacterIsKnown() {
        for value in UInt32(0x80)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let normalized = Array(String(scalar).precomposedStringWithCanonicalMapping.utf8)
            let isASCII = normalized.count == 1 && normalized[0] < 0x80
            let equivalent = FileTreeNodeIDHash.equivalentASCII(scalar)
            if isASCII || equivalent != nil { #expect(equivalent == normalized[0], "\(value)") }
        }
    }

    @Test
    func testOtherIDsAreNotSplit() {
        for (id, name) in [("/root/file", "other"), ("/root2/file", "file"), ("/root\0free-space", "free-space"), ("/root/", "")] {
            let node = makeNode(id: id, url: nil, isDirectory: false, name: name)
            #expect(node.sharingPath(ofParent: "/root").id == id)
        }
    }

    private func makeNode(
        id: String, url: URL?, isDirectory: Bool, name: String = "node", fileIdentity: FileIdentity? = nil
    ) -> FileNodeRecord {
        FileNodeRecord(
            id: id, url: url, name: name, isDirectory: isDirectory, isSymbolicLink: false,
            allocatedSize: 0, logicalSize: 0, descendantFileCount: 0, lastModified: nil, fileIdentity: fileIdentity,
            isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: false, isAutoSummarized: false
        )
    }
}
