import Foundation
import Testing

@testable import RadixCore

/// Compares the comparison with a short one that looks up every path in a dictionary.
struct ScanComparisonReferenceTests {
    private static let names = [
        "a", "b", "file.txt", "Folder", "é", "e\u{301}", "\u{301}x", "한", "\u{1112}\u{1161}\u{11AB}", "K", "\u{212A}",
        "👩‍💻", "a name that is too long to fit into a string",
    ]

    @Test(arguments: 0..<60)
    func testRandomTreesMatchReference(seed: UInt64) async throws {
        var random = SplitMix(state: seed)
        let roots = ["/", "/root", "/é", "/e\u{301}"]
        let before = Self.randomItems(using: &random)
        let after = Self.changed(before, using: &random)
        for (before, after) in [(before, after), (after, before), (before, before)] {
            let (beforeRoot, afterRoot) = (roots.randomElement(using: &random)!, roots.randomElement(using: &random)!)
            let comparison = try await ScanComparisonService().compare(
                before: Self.snapshot(before, rootID: beforeRoot, using: &random),
                after: Self.snapshot(after, rootID: afterRoot, using: &random)
            )
            let rows = Set(comparison.rows.map {
                "\($0.kind.rawValue) \($0.relativePath.precomposedStringWithCanonicalMapping) \($0.allocatedDelta)"
            })
            #expect(rows == Self.expectedRows(before, after), "seed \(seed)")
            #expect(rows.count == comparison.rows.count, "seed \(seed)")
        }
    }

    /// By path. Folders have no size.
    private typealias Items = [String: Int64?]

    private static func randomItems(using random: inout SplitMix) -> Items {
        var items: Items = [:]
        var folders = [""]
        for _ in 0..<Int.random(in: 0...60, using: &random) {
            let path = folders.randomElement(using: &random)! + names.randomElement(using: &random)!
            guard !items.keys.contains(path) else { continue }
            if Bool.random(using: &random) {
                items[path] = .some(nil)
                folders.append(path + "/")
            } else {
                items[path] = Int64.random(in: 0..<4, using: &random) * 4_096
            }
        }
        return items
    }

    private static func changed(_ items: Items, using random: inout SplitMix) -> Items {
        var items = items
        for path in items.keys.sorted() where items.keys.contains(path) {
            switch Int.random(in: 0..<12, using: &random) {
            case 0: items = items.filter { $0.key != path && !$0.key.hasPrefixPath(path) }
            case 1 where items[path]! != nil: items[path] = Int64.random(in: 0..<4, using: &random) * 4_096
            case 2 where items[path]! == nil: items[path + "/new"] = 4_096
            case 3 where items[path]! == nil:
                items[path + "/new folder"] = .some(nil)
                items[path + "/new folder/é"] = 8_192
            default: break
            }
        }
        return items
    }

    private static func expectedRows(_ before: Items, _ after: Items) -> Set<String> {
        func size(of path: String, in items: Items) -> Int64 {
            items.reduce(0) { $0 + ($1.key == path || $1.key.hasPrefixPath(path) ? $1.value ?? 0 : 0) }
        }
        func onlyIn(_ items: Items, notIn others: Items) -> [String] {
            items.keys.filter { path in
                !others.keys.contains(path)
                    && !items.keys.contains { path.hasPrefixPath($0) && !others.keys.contains($0) }
            }
        }
        var rows = Set<String>()
        func add(_ kind: ScanComparisonChangeKind, _ path: String, _ delta: Int64) {
            rows.insert("\(kind.rawValue) \(path.precomposedStringWithCanonicalMapping) \(delta)")
        }
        for path in onlyIn(after, notIn: before) { add(.added, path, size(of: path, in: after)) }
        for path in onlyIn(before, notIn: after) { add(.removed, path, -size(of: path, in: before)) }
        for (path, beforeSize) in before {
            guard let beforeSize, case .some(.some(let afterSize)) = after[path], beforeSize != afterSize else { continue }
            add(afterSize > beforeSize ? .grew : .shrank, path, afterSize - beforeSize)
        }
        return rows
    }

    /// Spells and orders the items in any way.
    private static func snapshot(_ items: Items, rootID: String, using random: inout SplitMix) throws -> ScanSnapshot {
        let prefix = rootID == "/" ? "/" : rootID + "/"
        var childrenByID: [String: [FileNodeRecord]] = [:]
        var ids = ["": rootID]
        for path in items.keys.sorted(by: { ($0.utf8.count(where: { $0 == 0x2F }), $0) < ($1.utf8.count(where: { $0 == 0x2F }), $1) }) {
            let slash = path.utf8.lastIndex(of: 0x2F)
            let parentID = ids[slash.map { String(path[..<$0]) } ?? ""]!
            var name = slash.map { String(path[path.utf8.index(after: $0)...]) } ?? path
            if Bool.random(using: &random) { name = name.decomposedStringWithCanonicalMapping }
            let id = (parentID == rootID ? prefix : parentID + "/") + name
            ids[path] = id
            childrenByID[parentID, default: []].append(FileNodeRecord(
                id: id, url: nil, name: name, isDirectory: items[path]! == nil, isSymbolicLink: false,
                allocatedSize: (items[path]! ?? 0), logicalSize: 0, descendantFileCount: 0, lastModified: nil,
                isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: false, isAutoSummarized: false
            ))
        }
        let isShuffled = Bool.random(using: &random)
        if isShuffled { for id in childrenByID.keys.sorted() { childrenByID[id]!.shuffle(using: &random) } }
        let root = makeTestDirectoryNode(id: rootID, name: "root", children: [])
        let store = try FileTreeStore(root: root, childrenByID: childrenByID).rebuilt(with: [:], cancellationCheck: {})
        return makeTestSnapshot(root: store.root, store: store)
    }
}

private extension String {
    func hasPrefixPath(_ path: String) -> Bool {
        FilePathContainment.remainder(of: self, below: path) != nil
    }
}
