import Foundation
import Testing

@testable import RadixCore

struct ScanTreeAssemblerTests {
    private static let namePieces = [
        "a", "A", "b", "B", "z", "file", "File", "IMG_", "10", "2", "002", "1", ".", "-", "_", " ", "(", ")",
        "é", "e\u{301}", "ä", "ß", "ss", "ø", "２", "０", "ı", "文件", "か", "が", "😀", "🇨🇦", "\u{200D}", "\u{0600}", ".txt",
    ]

    /// 1,000 items are sorted without `ApproximateTextOrder`, 6,000 with it.
    @Test(arguments: [(1, 1_000), (2, 6_000), (3, 6_000), (4, 6_000)])
    func testMatchesTreeBuiltOneDirectoryAtATime(seed: UInt64, itemCount: Int) throws {
        var random = SplitMix(state: seed)
        var assembler = ScanTreeAssembler()
        var records: [FileNodeRecord] = []
        var childKeys: [Int: [Int]] = [:]
        var expandedKeys: [Int] = []
        var corrections: [String: Int64] = [:]

        for key in 0..<itemCount {
            let isExpanded = key == 0 || random.next() % 8 == 0
            let parentKey = key == 0 ? -1 : expandedKeys.randomElement(using: &random)!
            let name = (0..<Int.random(in: 1...4, using: &random))
                .map { _ in Self.namePieces.randomElement(using: &random)! }.joined()
            // Few sizes, so that many names have to be compared.
            let sizes: [Int64] = [0, 4_096, 4_096, 8_192, .max / 2]
            let size = sizes.randomElement(using: &random)!
            let isAccessible = random.next() % 200 != 0
            let id = "/root/\(key)"
            childKeys[parentKey, default: []].append(key)
            if isExpanded {
                expandedKeys.append(key)
                records.append(makeTestDirectoryNode(id: id, name: name, children: [], isAccessible: isAccessible))
                #expect(assembler.addItem(parentKey: parentKey) == key)
            } else {
                let node = makeTestFileNode(
                    id: id, name: name, size: size,
                    isSymbolicLink: random.next() % 10 == 0, isAccessible: isAccessible
                )
                records.append(node)
                if random.next() % 2 == 0 {
                    assembler.addLeaf(node, parentKey: parentKey)
                } else {
                    assembler.recordLeaf(node, forKey: assembler.addItem(parentKey: parentKey))
                }
                if size == 8_192, random.next() % 2 == 0 { corrections[id] = 4_096 }
            }
        }
        #expect(!assembler.isComplete)
        for key in expandedKeys.shuffled(using: &random) {
            assembler.recordExpandedDirectory(records[key], forKey: key)
        }
        #expect(assembler.isComplete)

        var childrenByID: [String: [FileNodeRecord]] = [:]
        for (id, correction) in corrections {
            let key = Int(id.dropFirst("/root/".count))!
            records[key] = SharedAllocationDeduplicator.deduplicatedNode(
                records[key], duplicateAllocatedSize: correction, minimumAllocatedSize: 0
            )
        }
        for key in expandedKeys.reversed() {
            let children = FileTreeStore.sortedChildren((childKeys[key] ?? []).map { records[$0] })
            childrenByID[records[key].id] = children
            records[key] = makeTestDirectoryNode(
                id: records[key].id, name: records[key].name, children: children,
                isAccessible: records[key].isSelfAccessible
            )
        }
        let expected = FileTreeStore(root: records[0], childrenByID: childrenByID)

        let store = try assembler.makeStore(
            duplicateAllocatedSizeByOwner: corrections, summarizedAllocations: [:],
            cancellation: ParallelCancellation(), didFinishStep: { _ in }
        )

        #expect(assembler.count == 0)
        #expect(store.nodeCount == itemCount)
        #expect(store.rootID == expected.rootID)
        #expect(String(describing: store.aggregateStats) == String(describing: expected.aggregateStats))
        for (key, record) in records.enumerated() {
            #expect(store.node(id: record.id) == expected.node(id: record.id))
            #expect(store.parentID(of: record.id) == expected.parentID(of: record.id))
            guard let children = childrenByID[record.id] else { continue }
            let hasSameChildren = store.children(of: record.id).map(\.id) == children.map(\.id)
            #expect(hasSameChildren, "Children of item \(key)")
        }
    }

    @Test
    func testStopsWhenCancelled() {
        var assembler = ScanTreeAssembler()
        let root = assembler.addItem(parentKey: -1)
        assembler.recordExpandedDirectory(makeTestDirectoryNode(id: "/", name: "/", children: []), forKey: root)
        for index in 0..<10 {
            assembler.addLeaf(makeTestFileNode(id: "/\(index)", name: "\(index)"), parentKey: root)
        }
        let cancellation = ParallelCancellation()

        #expect(throws: CancellationError.self) {
            _ = try assembler.makeStore(
                duplicateAllocatedSizeByOwner: [:], summarizedAllocations: [:], cancellation: cancellation
            ) { fraction in
                if fraction == 0.5 { cancellation.cancel() }
            }
        }
    }
}
