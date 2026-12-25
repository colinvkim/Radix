import Foundation
import Testing

@testable import RadixCore

/// The shortcuts must decide like Foundation's normalization, which they replace.
struct StandardizedFilePathTests {
    private static let components = [
        "", ".", "..", "...", ".hidden", "private", "Private", "tmp", "etc", "var", "automount", "db", "Users", "alex",
        "Library", "Mail", "Applications", "System", "Volumes", "Data", "Ext", "Données", "Donne\u{301}es", "a:b%20?#;",
        "K", "\u{212A}", "~", " ", "\u{301}accent", "文件", "%2e%2e", "file\n", "back\\slash", "gone", "👩‍👩‍👧",
        "null\0byte", String(repeating: "long", count: 60),
    ]
    private static let policy = TrashSafetyPolicy(
        homeDirectory: URL(filePath: "/Users/alex"),
        mountedVolumeURLs: ["Ext", "Donne\u{301}es", "a:b%20?#;", "K"].map { URL(filePath: "/Volumes").appending(path: $0) }
    )

    private static let target = ScanTarget(url: URL(filePath: "/tmp/K"), kind: .volume)

    private static func withGeneratedPaths(_ body: ([String]) throws -> Void) throws {
        // Standardizing removes "/private" only from paths that exist.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.resolvingSymlinksInPath().path
        let resolved = existing.hasPrefix("/private") ? existing : "/private" + existing
        let link = existing + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/Users")
        let removed = try makeTemporaryDirectory()
        try FileManager.default.removeItem(at: removed)

        var generator = SplitMix(state: 7)
        let random = (0..<20_000).map { _ in
            (0..<Int.random(in: 1...6, using: &generator)).map { _ in
                "/" + components.randomElement(using: &generator)!
            }.joined()
        }
        let fixed = [
            "/", "/private", "/private/", "/private/private/tmp", "/var/automount", "/var/automount/Users",
            "/private/var/automount", "/private/var/automount/Users", "/private/../Users", "/Users/alex/",
            "/Volumes/a:b%20?#;", "/Volumes/Données", "/Volumes/Donne\u{301}es", "/Volumes/\u{212A}",
            "/" + String(repeating: "x/", count: 600) + "Users",
            "/System/Volumes/Data", "/System/Volumes/Data/", "/System/Volumes/Data/Users", "/System/Volumes/Data/Users/alex",
            "/System/Volumes/Data/Users/alex/Library", "/System/Volumes/Data/private/tmp", "/System/Volumes/Data/gone",
            "/Applications", "/Library", "/Users/alex/Library", "/Users/alex/Library/Mail", "/Volumes", "/Volumes/gone",
            existing, resolved, link, link + "/alex", removed.path, "/private" + removed.path,
        ]
        try body(fixed + random)
    }

    @Test
    func testNodeProtectionMatchesStandardizedURLs() throws {
        var protectedCount = 0
        try Self.withGeneratedPaths { paths in
            for path in paths {
                for isDirectory in [false, true] {
                    let hint: URL.DirectoryHint = isDirectory ? .isDirectory : .notDirectory
                    for url in [nil, URL(filePath: path, directoryHint: hint)] {
                        let slash = path.utf8.lastIndex(of: 0x2F)!
                        let node = FileNodeRecord(
                            id: path, url: url, name: String(path[path.utf8.index(after: slash)...]),
                            isDirectory: isDirectory, isSymbolicLink: false, allocatedSize: 1, logicalSize: 1,
                            descendantFileCount: 0, lastModified: nil, isPackage: false, isAccessible: true,
                            isSelfAccessible: true, isSynthetic: false, isAutoSummarized: false
                        )
                        let parent = slash == path.startIndex ? "/" : String(path[..<slash])
                        for node in [node, node.sharingPath(ofParent: parent)] {
                            let expected = Self.policy.blockReason(for: node.url) != nil
                            #expect(Self.policy.protects(node) == expected, "\(path.debugDescription)")
                            let isTarget = Self.target.id == node.id
                            #expect(
                                node.supportsMoveToTrash(activeTarget: Self.target, trashSafetyPolicy: Self.policy)
                                    == (!expected && !isTarget), "\(path.debugDescription)"
                            )
                            protectedCount += expected ? 1 : 0
                        }
                    }
                }
            }
        }
        #expect(protectedCount > 1_000)
    }

    @Test
    func testPathsMatchStandardizedURLs() throws {
        try Self.withGeneratedPaths { paths in
            for path in paths {
                #expect(
                    StandardizedFilePath.path(for: path) == URL(filePath: path).standardizedFileURL.path,
                    "\(path.debugDescription)"
                )
            }
        }
    }
}
