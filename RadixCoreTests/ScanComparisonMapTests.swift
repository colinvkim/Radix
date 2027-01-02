import CoreGraphics
import Foundation
import Testing

@testable import RadixCore

struct ScanComparisonMapTests {
    private let size = CGSize(width: 1_000, height: 400)

    // MARK: Sides

    @Test
    func sidesAreAsWideAsTheirAmounts() throws {
        let geometry = ScanComparisonMapGeometry(content: CGRect(x: 10, y: 20, width: 1_010, height: 324), freed: 300, added: 700)

        #expect(geometry.sides.map(\.side) == [.freed, .added])
        #expect(geometry.sides.map(\.chart.width) == [300, 700])
        #expect(geometry.sides.map(\.chart.minX) == [10, 320])
        #expect(geometry.sides.allSatisfy { $0.heading.minY == 20 && $0.chart.minY == 44 && $0.chart.maxY == 344 })
    }

    @Test
    func smallSideKeepsRoomForItsHeading() {
        let wide = ScanComparisonMapGeometry(content: CGRect(x: 0, y: 0, width: 800, height: 300), freed: 1, added: .max)
        #expect(wide.sides.map(\.chart.width) == [132, 658])

        let narrow = ScanComparisonMapGeometry(content: CGRect(x: 0, y: 0, width: 110, height: 10), freed: .max, added: 1)
        #expect(narrow.sides.map(\.chart.width) == [50, 50])
        #expect(narrow.sides.allSatisfy { $0.chart.height > 0 })
    }

    @Test
    func onlySideFillsTheMap() {
        let content = CGRect(x: 0, y: 0, width: 800, height: 300)
        #expect(ScanComparisonMapGeometry(content: content, freed: 0, added: 5).sides.map(\.side) == [.added])
        #expect(ScanComparisonMapGeometry(content: content, freed: 5, added: 0).sides.first?.chart.width == 800)
        #expect(ScanComparisonMapGeometry(content: content, freed: 0, added: 0).sides.isEmpty)
    }

    // MARK: Tiles

    @Test
    func folderWithBothIsOnBothSidesWithItsOwnAmount() async throws {
        let layout = try layout(try await makeComparison())
        let geometry = ScanComparisonMapGeometry(content: CGRect(origin: .zero, size: size), freed: 300, added: 700)

        for (side, amount) in zip(geometry.sides, [Int64(300), 600]) {
            let tile = try #require(layout.segment(nodeID: side.side.nodeID(for: "mixed")))
            #expect(tile.totalSize == amount)
            let frame = CGRect(
                x: tile.rect.minX * size.width, y: tile.rect.minY * size.height,
                width: tile.rect.width * size.width, height: tile.rect.height * size.height
            )
            #expect(side.chart.insetBy(dx: -0.01, dy: -0.01).contains(frame))
        }
        #expect(layout.segment(nodeID: "-new.bin") == nil)
        #expect(layout.segment(nodeID: "+new.bin")?.totalSize == 100)
        #expect(layout.segment(nodeID: "-mixed/removed.bin")?.totalSize == 300)
        #expect(layout.segment(nodeID: "+mixed/removed.bin") == nil)
    }

    @Test
    func folderAndKindsLimitTheMap() async throws {
        let comparison = try await makeComparison()
        let folder = request(comparison, folder: "mixed")
        #expect(ScanComparisonSide.allCases.map(folder.amount) == [300, 600])

        let added = request(comparison, kinds: [.added])
        #expect(ScanComparisonSide.allCases.map(added.amount) == [0, 100])
        let layout = try layout(comparison, kinds: [.added])
        #expect(layout.segments.compactMap(\.nodeID) == ["+new.bin"])

        #expect(folder.id != request(comparison).id)
        #expect(added.id != request(comparison).id)
        #expect(try self.layout(comparison, kinds: [.moved]).segments.isEmpty)
    }

    @Test
    func totalsOfTheRowsMatchTheFolders() async throws {
        let comparison = try await makeComparison()
        let all = ScanComparisonTotals(rows: comparison.rows)
        let folders = try comparison.changeTree.rootPaths.map {
            ScanComparisonTotals(folder: try #require(comparison.changeTree.nodesByPath[$0]))
        }

        for kind in ScanComparisonChangeKind.allCases {
            for side in ScanComparisonSide.allCases {
                #expect(all.amount(on: side, for: [kind]) == folders.reduce(0) { $0 + $1.amount(on: side, for: [kind]) })
            }
            #expect(all.byKind[kind]?.count ?? 0 == comparison.summary.count(of: kind))
        }
    }

    @Test
    func sidesHaveDifferentColorsInBothAppearances() {
        func token(_ role: SunburstColorRole) -> SunburstColorToken {
            SunburstColorToken(branchID: "a", localID: "a", branchIndex: 0, siblingIndex: 0, siblingCount: 1, depth: 0, role: role)
        }
        for appearance in [TreemapColorAppearance.light, .dark] {
            for token in [token(.normal), token(.aggregate)] {
                let freed = ScanComparisonColorResolver.components(for: token, side: .freed, appearance: appearance)
                let added = ScanComparisonColorResolver.components(for: token, side: .added, appearance: appearance)
                #expect((0.5...0.65).contains(freed.hue))
                #expect((0.03...0.12).contains(added.hue))
            }
        }
    }

    // MARK: Moving the selection

    @MainActor
    @Test
    func arrowKeysCrossFromOneSideToTheOther() async throws {
        let model = ScanComparisonMapModel()
        let request = request(try await makeComparison())
        await model.load(request, size: size, layoutID: request.id)
        #expect(model.layoutReadiness.renderedLayoutID == request.id)
        #expect(model.segments(at: "mixed").count == 2)
        #expect(model.segments(at: nil).isEmpty)

        let first = try #require(model.nextPath(from: nil, moving: .right, in: size))
        #expect(!first.isEmpty)
        #expect(model.nextPath(from: "mixed/removed.bin", moving: .right, in: size) != nil)
        // Never stays on the other tile of the same folder.
        #expect(model.nextPath(from: "mixed", moving: .left, in: size) != "mixed")
    }

    // MARK: Text

    /// An accent at the start of a name becomes one character with what is before it.
    @Test(arguments: ["a", "\u{301}a", "", "folder/\u{301}a"])
    func tilesKnowTheirPath(path: String) {
        for side in ScanComparisonSide.allCases {
            let nodeID = side.nodeID(for: path)
            #expect(Array(ScanComparisonSide.path(ofNodeID: nodeID).unicodeScalars) == Array(path.unicodeScalars))
            #expect(ScanComparisonSide(nodeID: nodeID) == side)
        }
    }

    @Test
    func emptyMapSaysWhy() async throws {
        let comparison = try await ScanComparisonService().compare(
            before: makeComparisonTree([(path: "old", size: 100, inode: 1), (path: "keep", size: 5, inode: 2)]),
            after: makeComparisonTree([(path: "new", size: 100, inode: 1), (path: "keep", size: 5, inode: 2), (path: "empty", size: 0, inode: 3)]))
        let totals = ScanComparisonTotals(rows: comparison.rows)
        #expect(Set(totals.byKind.keys) == [.moved, .added])

        #expect(totals.emptyMapReason(for: [.grew]) == .hiddenByFilter)
        #expect(totals.emptyMapReason(for: [.moved]) == .onlyMoved)
        #expect(totals.emptyMapReason(for: [.added]) == .noSpaceChanged)
        #expect(totals.emptyMapReason(for: [.added, .moved]) == .noSpaceChanged)
    }

    /// The scans can differ without a single item that did.
    @Test
    func noChangesAreOnlyClaimedForEqualTotals() async throws {
        func snapshot(size: Int64, files: Int) -> ScanSnapshot {
            let folder = FileNodeRecord(
                id: "/scan/big", url: URL(filePath: "/scan/big"), name: "big", isDirectory: true, isSymbolicLink: false,
                allocatedSize: size, logicalSize: size, descendantFileCount: files, lastModified: nil,
                isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: false, isAutoSummarized: true)
            let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [folder])
            return makeTestSnapshot(root: root, store: FileTreeStore(root: root, childrenByID: [root.id: [folder]]))
        }
        let first = snapshot(size: 100, files: 10)
        let same = try await ScanComparisonService().compare(before: first, after: first)
        #expect(ScanComparisonText.noChanges(in: same.summary).title == "No Changes")

        let more = try await ScanComparisonService().compare(before: first, after: snapshot(size: 100, files: 99))
        #expect(more.rows.isEmpty)
        #expect(ScanComparisonText.noChanges(in: more.summary).title == "No Changed Items Found")
    }

    @Test
    func notesOnlyCountWarningsThatHideChanges() async throws {
        let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: [])
        let store = FileTreeStore(root: root, childrenByID: [root.id: []])
        let warnings = [ScanWarning(path: "/scan/a", message: "", category: .permissionDenied)]
        let clean = makeTestSnapshot(root: root, store: store)
        let warned = makeTestSnapshot(root: root, store: store, warnings: warnings + [
            ScanWarningFactory.makeAllocationOverlapWarning(for: URL(filePath: "/scan/b"), overlappingBytes: 1),
        ])
        let coverage = ScanComparisonCoverage(before: warned, after: clean)
        #expect(coverage.issues.contains(.beforeWarnings(1)))
        #expect(!coverage.issues.contains { if case .afterWarnings = $0 { true } else { false } })
    }

    @Test
    func amountsSayTheirDirection() {
        #expect(ScanComparisonText.signedSize(2_000_000) == "+2 MB")
        #expect(ScanComparisonText.signedSize(-2_000_000) == "\u{2212}2 MB")
        #expect(ScanComparisonText.signedSize(0) == RadixFormatters.size(0))
        #expect(ScanComparisonText.moved(0) == nil)
        #expect(ScanComparisonText.moved(2_000_000) == "2 MB moved in")
        #expect(ScanComparisonText.moved(-2_000_000) == "2 MB moved out")
    }

    // MARK: Helpers

    /// Freed 300 and added 600 in `mixed`, and 100 added next to it.
    private func makeComparison() async throws -> ScanComparison {
        try await ScanComparisonService().compare(
            before: makeComparisonTree([
                (path: "mixed/removed.bin", size: 300, inode: nil), (path: "mixed/grown.bin", size: 100, inode: nil),
            ]),
            after: makeComparisonTree([
                (path: "mixed/grown.bin", size: 700, inode: nil), (path: "mixed/kept", size: 0, inode: nil),
                (path: "new.bin", size: 100, inode: nil),
            ])
        )
    }

    private func request(
        _ comparison: ScanComparison,
        folder: String = "",
        kinds: Set<ScanComparisonChangeKind> = ScanComparisonBrowserModel.allChangeKinds
    ) -> ScanComparisonMapRequest {
        ScanComparisonMapRequest(
            comparison: comparison, folderPath: folder, changeKinds: kinds, depthLimit: 3,
            totals: comparison.changeTree.nodesByPath[folder].map(ScanComparisonTotals.init(folder:))
                ?? ScanComparisonTotals(rows: comparison.rows)
        )
    }

    private func layout(
        _ comparison: ScanComparison,
        kinds: Set<ScanComparisonChangeKind> = ScanComparisonBrowserModel.allChangeKinds
    ) throws -> TreemapChartLayout {
        try ScanComparisonMapLayout.layout(for: request(comparison, kinds: kinds), size: size, cancellationCheck: {})
    }
}
