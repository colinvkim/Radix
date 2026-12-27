import Foundation
import Testing

@testable import RadixCore

struct ScanWarningIndexTests {
    private static let components = [
        "a", "A", "ab", "a b", "a-b", "Données", "Donne\u{301}es", "K", "\u{212A}", "文件", "..", ".", "", "private", "tmp",
        "\u{1}", "b", "c",
    ]

    /// Every warning compared with every node, by whole path components.
    private static func warnings(in warnings: [ScanWarning], inside nodes: [FileNodeRecord]) -> [ScanWarning] {
        let folders = nodes.filter { !$0.isSynthetic }.map { $0.url.standardizedFileURL.path }
        return warnings.filter { warning in
            let path = URL(filePath: warning.path).standardizedFileURL.path
            return folders.contains { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        }
    }

    @Test
    func testFindsTheSameWarningsAsComparingEveryPath() {
        var generator = SplitMix(state: 11)
        func path(upTo depth: Int) -> String {
            (0..<Int.random(in: 1...depth, using: &generator)).map { _ in
                "/" + Self.components.randomElement(using: &generator)!
            }.joined()
        }
        let warnings = (0..<2_000).map { _ in
            ScanWarning(path: path(upTo: 4), message: "", category: .permissionDenied)
        } + [ScanWarning(path: "/", message: "", category: .permissionDenied)]
        let index = ScanWarningIndex(warnings)
        var foundCount = 0
        for round in 0..<600 {
            let nodes = (0..<Int.random(in: 1...4, using: &generator)).map { offset in
                let path = round == 0 ? "/" : path(upTo: 3)
                let parent = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
                let name = String(path[path.index(after: path.lastIndex(of: "/")!)...])
                let node = FileNodeRecord(
                    id: path, url: offset % 3 == 0 ? URL(filePath: path) : nil, name: name, isDirectory: true,
                    isSymbolicLink: false, allocatedSize: 1, logicalSize: 1, descendantFileCount: 0,
                    lastModified: nil, isPackage: false, isAccessible: true, isSelfAccessible: true,
                    isSynthetic: round % 50 == 1, isAutoSummarized: false
                )
                return offset.isMultiple(of: 2) ? node.sharingPath(ofParent: parent) : node
            }
            let expected = Self.warnings(in: warnings, inside: nodes)
            #expect(index.warnings(inside: nodes) == expected, "\(nodes.map(\.id))")
            foundCount += expected.count
        }
        #expect(foundCount > 2_000)
        #expect(index.warnings(inside: []).isEmpty)
        #expect(ScanWarningIndex([]).warnings(inside: [makeTestFileNode(id: "/a", name: "a")]).isEmpty)
    }
}
