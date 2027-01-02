import Foundation
import Testing

@testable import RadixCore

@MainActor
struct DiscardPileModelTests {
    @Test
    func testDiscardPileRemovalAndClearRestoreExactOrderedBatches() {
        let original = makePile(["first", "second", "third"])
        let model = DiscardPileModel(original)
        model.remove(ids: ["/first", "/third"])
        #expect(model.state == makePile(["second"]))
        model.undoManager.undo()
        #expect(model.state == original)
        model.undoManager.redo()
        #expect(model.state == makePile(["second"]))
        model.clear()
        #expect(model.isEmpty)
        model.undoManager.undo()
        #expect(model.state == makePile(["second"]))
        model.undoManager.redo()
        #expect(model.isEmpty)
    }

    @Test
    func testCompletedDirectTrashMovePrunesOnlyMovedItems() {
        let child = makeTestFileNode(id: "/selection/folder/child", name: "child")
        let folder = makeTestDirectoryNode(id: "/selection/folder", name: "folder", children: [child])
        let kept = makeTestFileNode(id: "/selection/kept", name: "kept")
        let root = makeTestDirectoryNode(id: "/selection", name: "selection", children: [folder, kept])
        let store = FileTreeStore(root: root, childrenByID: [root.id: [folder, kept], folder.id: [child]])
        let snapshot = makeTestSnapshot(root: root, store: store)
        let model = DiscardPileModel()
        model.change(model.adding([child, kept], in: snapshot).pile, actionName: "Add")

        model.removeMoved([folder], from: snapshot, includeSnapshotDescendants: true)

        #expect(model.state.nodeIDs == [kept.id])
    }

    @Test
    func testNoOpEditsKeepRedoAndNewEditReplacesIt() {
        let model = DiscardPileModel()
        let first = makePile(["first"])
        model.change(first, actionName: "Add")
        model.change(first, actionName: "Duplicate")
        model.remove(ids: ["/unknown"])
        model.undoManager.undo()
        #expect(model.isEmpty)
        #expect(!(model.undoManager.canUndo))
        #expect(model.undoManager.canRedo)
        model.clear()
        model.remove(ids: [])
        #expect(model.undoManager.canRedo)
        model.change(makePile(["second"]), actionName: "Add")
        #expect(!(model.undoManager.canRedo))
        model.undoManager.undo()
        #expect(model.isEmpty)
    }

    @Test
    func testDiscardPileHistoryIsBoundedToFiftyUserEdits() {
        let model = DiscardPileModel()
        for count in 1...60 {
            model.change(makePile((1...count).map(String.init)), actionName: "Add")
        }
        var undoCount = 0
        while model.undoManager.canUndo {
            model.undoManager.undo()
            undoCount += 1
        }
        #expect(undoCount == 50)
        #expect(model.state.nodeIDs.count == 10)
        for _ in 0..<50 { model.undoManager.redo() }
        #expect(model.state.nodeIDs.count == 60)
    }

    @Test
    func testProgrammaticPileReplacementInvalidatesHistory() {
        let model = DiscardPileModel()
        model.change(makePile(["first"]), actionName: "Add")
        model.undoManager.undo()
        #expect(model.undoManager.canRedo)
        model.replace(DiscardPileState())
        #expect(!(model.undoManager.canRedo))
    }

    @Test
    func testFollowsWhichMarksAreInTheScanOnScreen() {
        func scan(_ names: [String]) -> ScanSnapshot {
            let files = names.map { makeTestFileNode(id: "/scan/" + $0, name: $0) }
            let root = makeTestDirectoryNode(id: "/scan", name: "scan", children: files)
            return makeTestSnapshot(root: root, store: FileTreeStore(root: root, childrenByID: [root.id: files]))
        }
        let model = DiscardPileModel()
        var changes = 0
        model.onChange = { changes += 1 }
        let first = scan(["a", "b"])
        model.showScan(first)
        #expect(changes == 0)

        // Files without an identity only match in the tree they were marked in.
        model.change(model.adding([first.treeStore.node(id: "/scan/a")!], in: first).pile, actionName: "Add")
        #expect(model.nodeIDsInScan == ["/scan/a"])
        #expect(changes == 1)
        model.showScan(first)
        #expect(changes == 1)

        model.showScan(scan(["a", "b"]))
        #expect(model.nodeIDsInScan.isEmpty)
        #expect(model.state.nodeIDs == ["/scan/a"])
        #expect(changes == 2)
        model.showScan(first)
        #expect(model.nodeIDsInScan == ["/scan/a"])
        model.showScan(nil)
        #expect(model.nodeIDsInScan.isEmpty)
    }

    /// Marks items in real scans of `archive/photos/beach.jpg` and some files around it.
    @Test
    func testTotalCountsNestedMarksFromDifferentScansOnce() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, kilobytes) in [
            ("archive/photos/beach.jpg", 64), ("archive/photos/.secret/key.bin", 128), ("archive/photos/debug.log", 32),
            ("archive 2/other.bin", 16),
        ] {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: kilobytes * 1_024).write(to: url)
        }
        func scan(_ path: String, _ options: ScanOptions = ScanOptions(includeHiddenFiles: true)) async throws -> ScanSnapshot {
            try await finishedSnapshot(target: ScanTarget(url: root.appending(path: path)), options: options)
        }
        func mark(_ path: String, in snapshot: ScanSnapshot) throws -> DiscardPileState.Mark {
            let node = try #require(snapshot.treeStore.node(id: snapshot.treeStore.root.id + path))
            return try #require(DiscardPileModel().adding([node], in: snapshot).pile.marks.first)
        }
        func total(_ marks: [DiscardPileState.Mark]) -> Int64 {
            let summary = DiscardPileState(marks: marks).contents.summary
            #expect(summary.itemCount == marks.count)
            return summary.totalAllocatedSize
        }
        func sum(_ marks: [DiscardPileState.Mark]) -> Int64 { marks.reduce(0) { $0 + $1.node.allocatedSize } }

        let whole = try await scan("")
        let photos = try await scan("archive/photos")
        let folder = try mark("/archive", in: whole)
        let neighbor = try mark("/archive 2", in: whole)
        let inside = [try mark("/beach.jpg", in: photos), try mark("/.secret", in: photos)]
        #expect(sum(inside) > 0)

        // A folder's size already has the files in it, whichever was marked first.
        #expect(total([folder] + inside + [neighbor]) == sum([folder, neighbor]))
        #expect(total(inside + [neighbor, folder]) == sum([folder, neighbor]))
        #expect(total(inside + [neighbor]) == sum(inside + [neighbor]))

        // What the folder's scan skipped isn't in its size.
        let partialFolder = try mark("/archive", in: try await scan("", ScanOptions(exclusionPatterns: ["*.log"])))
        let skipped = [try mark("/.secret/key.bin", in: photos), try mark("/debug.log", in: photos)]
        #expect(partialFolder.node.allocatedSize + sum(skipped) == folder.node.allocatedSize)
        #expect(total([partialFolder, inside[0]] + skipped) == folder.node.allocatedSize)
    }

    @Test
    func testFolderPathIndexMatchesWholeNames() {
        var index = FolderPathIndex<Int>()
        #expect(!index.contains("/a/b"))
        index.insert(1, at: "/a/é")
        index.insert(2, at: "/a")
        #expect(index.contains("/a/é/c"))
        #expect(index.contains("/a/é/c", where: { $0 == 1 }))
        #expect(!index.contains("/a/b/c", where: { $0 == 1 }))
        #expect(!index.contains("/a"))
        #expect(!index.contains("/a b/c"))
        // A combining mark right after the slash forms a single character with it.
        #expect(index.contains("/a/\u{301}file"))
    }

    private func makePile(_ names: [String]) -> DiscardPileState {
        DiscardPileState(marks: names.map {
            .init(node: makeTestFileNode(id: "/" + $0, name: $0), scannedAt: .distantPast)
        })
    }
}
