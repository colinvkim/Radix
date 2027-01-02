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

    private func makePile(_ names: [String]) -> DiscardPileState {
        DiscardPileState(marks: names.map {
            .init(node: makeTestFileNode(id: "/" + $0, name: $0), scannedAt: .distantPast)
        })
    }
}
