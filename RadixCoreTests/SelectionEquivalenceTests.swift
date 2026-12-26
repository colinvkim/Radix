import Foundation
import Testing

@testable import RadixCore

/// Selections and the Discard Pile avoid per-node work, but must decide as if they did it all.
@MainActor
struct SelectionEquivalenceTests {
    private static func makeTree(using generator: inout SplitMix) -> FileTreeStore {
        var childrenByID: [String: [FileNodeRecord]] = [:]
        var inode: UInt64 = 0
        func folder(_ id: String, name: String, depth: Int) -> FileNodeRecord {
            let children = (0..<Int.random(in: 0...6, using: &generator)).map { offset -> FileNodeRecord in
                let name = ["file", "Données", "a b", "x"].randomElement(using: &generator)! + "\(offset)"
                let id = id + "/" + name
                if depth > 0, Bool.random(using: &generator) { return folder(id, name: name, depth: depth - 1) }
                inode += 1
                return makeTestFileNode(
                    id: id, name: name, size: Int64.random(in: 0...3, using: &generator),
                    fileIdentity: offset == 0 ? nil : FileIdentity(device: 1, inode: inode),
                    isSymbolicLink: offset == 5
                )
            }
            if !children.isEmpty { childrenByID[id] = children }
            inode += 1
            return makeTestDirectoryNode(
                id: id, name: name, children: children,
                fileIdentity: inode.isMultiple(of: 4) ? nil : FileIdentity(device: 1, inode: inode)
            )
        }
        let root = folder("/scan", name: "scan", depth: 4)
        return FileTreeStore(root: root, childrenByID: childrenByID)
    }

    private static func nodes(of tree: FileTreeStore) -> [FileNodeRecord] {
        var nodes = [tree.root]
        var offset = 0
        while offset < nodes.count {
            nodes += tree.children(of: nodes[offset].id)
            offset += 1
        }
        return nodes
    }

    @Test
    func testSelectionsListAndSummarizeTheSameNodes() {
        var generator = SplitMix(state: 3)
        for _ in 0..<150 {
            let tree = Self.makeTree(using: &generator)
            let other = Self.makeTree(using: &generator)
            let all = Self.nodes(of: tree)
            let selectedIDs = Set(all.shuffled(using: &generator).prefix(Int.random(in: 0...12, using: &generator)).map(\.id))
            let directory = all.filter(\.isDirectory).randomElement(using: &generator)!
            let listed = tree.children(of: directory.id)
            let listedIDs = Set(listed.map(\.id))

            let selection = tree.selection(of: selectedIDs.union(["/missing"]), listing: directory.id)
            let expected = listed.filter { selectedIDs.contains($0.id) }.map(\.id)
                + selectedIDs.subtracting(listedIDs).sorted()
            #expect(selection.nodes.map(\.id) == expected)

            for store in [tree, other] {
                let present = selection.nodes.filter { store.node(id: $0.id) != nil }
                let topLevelIDs = store.topLevelNodeIDs(from: present.map(\.id))
                for selection in [selection, FileTreeNodeSelection(nodes: selection.nodes)] {
                    let summary = InspectorSelectionSummary(selection: selection, fileTreeStore: store)
                    #expect(summary.topLevelSelectedNodes.map(\.id) == topLevelIDs)
                    #expect(summary.missingSelectedNodeCount == selection.nodes.count - present.count)
                    #expect(summary.containsOverlappingSelections == (topLevelIDs.count != present.count))
                    let largest = summary.selectedNodesByAllocatedSize.prefix(5).map(\.id)
                    #expect(summary.largestSelectedNodes(limit: 5).map(\.id) == largest)
                }
            }
        }
    }

    @Test
    func testOneNodeIsSelectedWithOrWithoutItsFolderListed() {
        let files = (0..<3).map { makeTestFileNode(id: "/root/\($0)", name: "\($0)", size: 1) }
        let root = makeTestDirectoryNode(id: "/root", name: "root", children: files)
        let tree = FileTreeStore(root: root, childrenByID: [root.id: files])

        for listing in ["/root", nil] {
            #expect(tree.selection(of: ["/root/1"], listing: listing).nodes.map(\.id) == ["/root/1"])
            #expect(tree.selection(of: ["/missing"], listing: listing).nodes.isEmpty)
            #expect(tree.selection(of: [], listing: listing).nodes.isEmpty)
        }
    }

    @Test
    func testOverlapAndContainersMatchTheirDefinitions() {
        var generator = SplitMix(state: 5)
        for _ in 0..<300 {
            let tree = Self.makeTree(using: &generator)
            let all = Self.nodes(of: tree)
            func sample(_ count: ClosedRange<Int>) -> [FileNodeRecord] {
                Array(all.shuffled(using: &generator).prefix(Int.random(in: count, using: &generator)))
            }
            let nodes = sample(0...3)
            let others = Set(sample(0...4).map(\.id) + ["/missing"])
            let nodeSet = tree.preparedNodeSet(for: Set(nodes.map(\.id)))
            let otherSet = tree.preparedNodeSet(for: others)
            #expect(
                tree.overlap(nodes, otherSet) == (
                    nodes.contains { tree.isNodeOrDescendant($0.id, of: otherSet) }
                        || others.contains { tree.isNodeOrDescendant($0, of: nodeSet) }
                )
            )
            let excluded = Set(sample(0...20).map(\.id))
            let containers = Set(sample(0...10).map(\.id))
            let expected = others.subtracting(excluded).compactMap { id in
                tree.path(to: id).dropLast().last { containers.contains($0.id) }?.id
            }
            #expect(tree.nearestContainerIDs(of: others, excluding: excluded, in: containers) == Set(expected))
        }
    }

    /// Adding by comparing every mark with the tree and with every ancestor.
    private static func adding(
        _ nodes: [FileNodeRecord], to pile: DiscardPileState, in snapshot: ScanSnapshot
    ) -> (marks: [DiscardPileState.Mark], addedNodeIDs: Set<String>) {
        let tree = snapshot.treeStore
        var updated = pile.marks
        var addedNodeIDs: Set<String> = []
        for node in nodes {
            let mark = DiscardPileState.Mark(node: node, treeID: tree.contentID, scannedAt: snapshot.treeReadStartedAt)
            if let offset = updated.firstIndex(where: { $0.node.id == node.id }) {
                guard !updated[offset].matches(node, treeID: tree.contentID) else { continue }
                updated[offset] = mark
            } else {
                updated.append(mark)
            }
            addedNodeIDs.insert(node.id)
        }
        let incomingIDs = Set(nodes.map(\.id))
        let matchingIDs = DiscardPileState(marks: updated).matchingNodeIDs(in: snapshot)
        let retained = updated.filter { mark in
            guard matchingIDs.contains(mark.node.id) else { return true }
            var parent = tree.parent(of: mark.node.id)
            while let ancestor = parent {
                if matchingIDs.contains(ancestor.id), ancestor.isDirectory, !ancestor.isSymbolicLink,
                   incomingIDs.contains(ancestor.id) || incomingIDs.contains(mark.node.id),
                   let other = updated.first(where: { $0.node.id == ancestor.id }),
                   other.node.fileIdentity != nil || mark.node.fileIdentity == nil {
                    addedNodeIDs.remove(mark.node.id)
                    return false
                }
                parent = tree.parent(of: ancestor.id)
            }
            return true
        }
        return (retained, addedNodeIDs)
    }

    @Test
    func testDiscardPileChangesMatchComparingEveryMark() {
        var generator = SplitMix(state: 9)
        for round in 0..<60 {
            let trees = (0..<2).map { _ in Self.makeTree(using: &generator) }
            let snapshots = trees.enumerated().map { offset, tree in
                ScanSnapshot(
                    target: ScanTarget(url: tree.root.url), treeStore: tree, startedAt: Date(), finishedAt: Date(),
                    scanWarnings: [], isComplete: offset == 0 || !round.isMultiple(of: 10)
                )
            }
            let controller = TrashFlowController()
            for _ in 0..<30 {
                let snapshot = snapshots.randomElement(using: &generator)!
                let previous = controller.discardPile
                if Int.random(in: 0..<4, using: &generator) == 0 {
                    let count = Int.random(in: 0...3, using: &generator)
                    let ids = Set(previous.nodeIDs.shuffled(using: &generator).prefix(count) + ["/missing"])
                    controller.removeDiscardPileNodes(ids: count == 1 ? ids.subtracting(["/missing"]) : ids)
                    #expect(controller.discardPile.marks == previous.marks.filter { !ids.contains($0.node.id) })
                } else {
                    let nodes = Array(
                        Self.nodes(of: snapshot.treeStore).shuffled(using: &generator)
                            .prefix(Int.random(in: 1...4, using: &generator))
                    )
                    let expected = Self.adding(nodes, to: previous, in: snapshot)
                    let result = controller.discardPileAdding(nodes, in: snapshot)
                    #expect(result.pile.marks == expected.marks)
                    #expect(result.addedNodeIDs == expected.addedNodeIDs)
                    #expect(result.newNodeIDs == Set(expected.marks.map(\.node.id)).subtracting(previous.nodeIDs))
                    controller.changeDiscardPile(result.pile, actionName: "Add")
                }
                for snapshot in snapshots {
                    #expect(
                        controller.discardPile.matchingNodeIDs(in: snapshot)
                            == DiscardPileState(marks: controller.discardPile.marks).matchingNodeIDs(in: snapshot)
                    )
                }
            }
        }
    }
}
