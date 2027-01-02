import Foundation
import Testing
@testable import RadixCore

@MainActor
struct ScanMapOverviewTests {
    @Test
    func emptyFolderIsAPlainRing() {
        let empty = ScanMapOverview(size: 0, items: [])
        let full = ScanMapOverview(size: 10, items: [.init(name: "a", size: 10)])
        for later in [empty, full] {
            let arcs = ScanMapOverviewStyle(later: later, rootPath: "/example").arcs(for: ScanMapOverviewSizes(empty))
            #expect(arcs.map(\.ring) == [0])
            #expect(arcs.first?.start == 0)
            #expect(arcs.first?.end == 1)
        }
    }

    @Test
    func keepsTheLargestItemsOfTheTwoInnerRings() {
        let overview = ScanMapOverview(tree(["Library": ["Caches": 600, "Logs": 200, "tiny": 1], "Movies": ["a.mov": 199]]))

        #expect(overview.size == 1_000)
        #expect(overview.items.map(\.name) == ["Library", "Movies"])
        #expect(overview.items[0].size == 801)
        // Less than 1% is too thin to see.
        #expect(overview.items[0].items.map(\.name) == ["Caches", "Logs"])
    }

    @Test
    func limitsHowManyItemsItKeeps() {
        let files = Dictionary(uniqueKeysWithValues: (0..<30).map { ("f\($0)", Int64(100 + $0)) })
        let overview = ScanMapOverview(tree(["Many": files]))
        #expect(overview.items[0].items.count == ScanMapOverview.maximumItemCount)
        #expect(overview.items[0].items.first?.name == "f29")
    }

    @Test
    func arcsFillTheCircleAndStayInsideTheirFolder() {
        let overview = ScanMapOverview(size: 100, items: [
            .init(name: "Library", size: 60, items: [.init(name: "Caches", size: 50)]),
            .init(name: "Movies", size: 30),
        ])
        let arcs = ScanMapOverviewStyle(later: overview, rootPath: "/home").arcs(for: ScanMapOverviewSizes(overview))

        #expect(arcs.map(\.ring) == [0, 1, 0, 0])
        #expect(arcs.map(\.start).map { ($0 * 100).rounded() } == [0, 0, 60, 90])
        #expect(arcs.map(\.end).map { ($0 * 100).rounded() } == [60, 50, 90, 100])
        // What isn't listed is gray.
        #expect(arcs[3].color.saturation == 0)
        #expect(arcs[0].color.saturation > 0)
    }

    @Test
    func itemsKeepTheirPlaceAndColorInBothMaps() {
        let later = ScanMapOverview(size: 100, items: [.init(name: "A", size: 70), .init(name: "B", size: 30)])
        // B was the larger one, and C is gone since.
        let earlier = ScanMapOverview(size: 100, items: [
            .init(name: "B", size: 50), .init(name: "C", size: 30), .init(name: "A", size: 20),
        ])
        let style = ScanMapOverviewStyle(later: later, rootPath: "/home")
        let laterArcs = style.arcs(for: ScanMapOverviewSizes(later))
        let earlierArcs = style.arcs(for: ScanMapOverviewSizes(earlier))

        #expect(earlierArcs.map { (($0.end - $0.start) * 100).rounded() } == [20, 50, 30])
        #expect(earlierArcs.prefix(2).map(\.color) == laterArcs.map(\.color))
    }

    @Test
    func colorsAreTheOnesOfTheWorkspace() {
        let names = ["Library", "Pictures", "Movies"]
        let overview = ScanMapOverview(size: 60, items: names.map { .init(name: $0, size: 20) })
        let arcs = ScanMapOverviewStyle(later: overview, rootPath: "/Users/sam").arcs(for: ScanMapOverviewSizes(overview))

        let paths = names.map { "/Users/sam/\($0)" }
        let workspace = DiskMapColorBranchContext(visibleNodeIDs: paths, cancellationCheck: {})
        let expected = paths.map { path in
            SunburstColorResolver.components(for: SunburstColorToken(
                branchID: path, localID: path, branchIndex: workspace.branch(forNodeID: path)!.index,
                siblingIndex: 0, siblingCount: 1, depth: 0, role: .normal
            ))
        }
        #expect(arcs.map(\.color) == expected)
    }

    /// Each map draws a different part of the small items.
    @Test
    func everyMapOfAFolderHasTheSameColors() throws {
        let files: [FileNodeRecord] = [
            ("Projects", 53_700), ("Video", 26_000), ("Thesis.pages", 2_600), ("Tax", 2_200), ("Archive", 180), ("Notes", 90),
        ].map { makeTestFileNode(id: "/Documents/\($0.0)", name: $0.0, size: $0.1) }
        let systemData = FileNodeRecord(
            id: "/Documents\0#system-unattributed", url: URL(filePath: "/Documents"), name: "System Data",
            isDirectory: false, isSymbolicLink: false, allocatedSize: 9_000, logicalSize: 0, descendantFileCount: 0,
            lastModified: nil, isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: true, isAutoSummarized: false
        )
        for count in [4, 5, 6] {
            let children = (files.prefix(count) + [systemData]).sorted { $0.allocatedSize > $1.allocatedSize }
            let root = makeTestDirectoryNode(id: "/Documents", name: "Documents", children: children)
            let tree = FileTreeStore(root: root, childrenByID: [root.id: children])
            let overview = ScanMapOverview(tree)
            let small = ScanMapOverviewStyle(later: overview, rootPath: root.id).arcs(for: ScanMapOverviewSizes(overview))
                .map(\.color).prefix(5)

            let sunburst = SunburstLayout.segments(in: tree, rootID: root.id, depthLimit: 1)
            #expect(sunburst.prefix(5).map { SunburstColorResolver.components(for: $0.colorToken) } == Array(small))
            let treemap = TreemapLayout.segments(
                in: tree, rootID: root.id, depthLimit: 1, size: CGSize(width: 300, height: 200), minimumTileArea: 1_000
            )
            for tile in treemap {
                guard let id = tile.nodeID, let segment = sunburst.first(where: { $0.nodeID == id }) else { continue }
                #expect(tile.colorToken.branchIndex == segment.colorToken.branchIndex)
            }
        }
    }

    @Test
    func halfwayBetweenTwoScansIsTheirAverage() {
        let from = ScanMapOverviewSizes(ScanMapOverview(size: 100, items: [.init(name: "A", size: 100)]))
        let to = ScanMapOverviewSizes(ScanMapOverview(size: 200, items: [.init(name: "B", size: 200)]))
        var halfway = to - from
        halfway.scale(by: 0.5)
        halfway += from
        #expect(halfway.values[.init()] == 150)
        #expect(halfway.values[.init(item: "A")] == 50)
        #expect(halfway.values[.init(item: "B")] == 100)
    }

    // MARK: Snapshots

    @Test
    func snapshotsSayWhatTheirMapLooksLike() async throws {
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshot = snapshot(of: tree(["Library": ["Caches": 600, "Logs": 200]]))
        let url = folder.appending(path: "scan.radixscan")
        _ = try await ScanArchiveService().export(snapshot: snapshot, to: url)

        let preview = try await ScanArchiveService().previewSnapshot(from: url)
        #expect(preview.overview == ScanMapOverview(snapshot.treeStore))
        #expect(ScanComparisonCandidate(preview: preview).overview == preview.overview)
    }

    @Test
    func snapshotWithVeryLongNamesCanStillBeOpened() async throws {
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        // As long as APFS allows, in characters that take the most bytes.
        func name(_ index: Int) -> String { String(repeating: "\u{1}", count: 250) + "\(index)" }
        let folders = Dictionary(uniqueKeysWithValues: (0..<12).map { index in
            (name(index), Dictionary(uniqueKeysWithValues: (0..<12).map { (name($0), Int64(100)) }))
        })
        let snapshot = snapshot(of: tree(folders))
        let url = folder.appending(path: "scan.radixscan")
        _ = try await ScanArchiveService().export(snapshot: snapshot, to: url)

        #expect(try await ScanArchiveService().previewSnapshot(from: url).fileCount == 144)
        #expect(try await ScanArchiveService().importSnapshot(from: url).snapshot.treeStore.nodeCount == snapshot.treeStore.nodeCount)
    }

    private func tree(_ folders: [String: [String: Int64]]) -> FileTreeStore {
        var children: [String: [FileNodeRecord]] = [:]
        let directories = folders.map { name, files in
            let id = "/home/\(name)"
            let nodes = files.map { makeTestFileNode(id: "\(id)/\($0.key)", name: $0.key, size: $0.value) }
            children[id] = nodes
            return makeTestDirectoryNode(id: id, name: name, children: nodes)
        }
        let root = makeTestDirectoryNode(id: "/home", name: "home", children: directories)
        children[root.id] = directories
        return FileTreeStore(root: root, childrenByID: children)
    }

    private func snapshot(of tree: FileTreeStore) -> ScanSnapshot {
        ScanSnapshot(
            target: ScanTarget(id: "/home", url: tree.root.url, displayName: "home", kind: .folder),
            treeStore: tree, startedAt: Date(timeIntervalSince1970: 1), finishedAt: Date(timeIntervalSince1970: 2),
            scanWarnings: [], isComplete: true
        )
    }
}
