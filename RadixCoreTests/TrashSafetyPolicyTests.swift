import Foundation
import Testing

@testable import RadixCore

struct TrashSafetyPolicyTests {
    @Test
    func testPermanentDeletionProtectsRootsInsideMarkedFolders() {
        let parent = URL(filePath: "/Volumes/External/Homes")
        let home = parent.appending(path: "alex")
        let policy = TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [], firmlinkEntries: [])

        #expect(policy.blocksPermanentDeletion(at: parent, isDirectory: true))
        #expect(!policy.blocksPermanentDeletion(at: parent, isDirectory: false))
        #expect(policy.blocksPermanentDeletion(at: home, isDirectory: true))
        #expect(!policy.blocksPermanentDeletion(at: home.appending(path: "Downloads"), isDirectory: true))
        #expect(policy.blockReason(for: parent) == nil)
    }

    @Test(arguments: ["/etc", "/tmp", "/var", "/private/etc", "/private/tmp", "/private/var"])
    func testSystemFoldersAreProtectedUnderBothSpellings(path: String) {
        let home = URL(filePath: "/Users/alex")
        let policy = TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [], firmlinkEntries: [])

        #expect(policy.blockReason(for: URL(filePath: path, directoryHint: .isDirectory)) != nil)
        #expect(policy.blocksPermanentDeletion(at: URL(filePath: path, directoryHint: .isDirectory), isDirectory: true))
    }

    @Test
    func testFirmlinkParserHandlesCommentsWhitespaceAndDefaultDataPaths() {
        let entries = TrashSafetyPolicy.parseFirmlinkEntries("""
            # startup-volume boundaries

              /Visible\tCustom/Data
            /Default
            \t# ignored comment
            /WithSpaces    Other/Data\r
            /
            """)

        #expect(entries == [
            .init(visiblePath: "/Visible", dataRelativePath: "Custom/Data"),
            .init(visiblePath: "/Default", dataRelativePath: "Default"),
            .init(visiblePath: "/WithSpaces", dataRelativePath: "Other/Data"),
        ])
    }

    @Test
    func testFirmlinkFileProtectsBothNamespacesWithoutProtectingDescendants() throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let fileURL = fixture.appending(path: "firmlinks")
        try Data("/Visible Custom/Data\n/Default\n".utf8).write(to: fileURL)

        let policy = TrashSafetyPolicy(
            homeDirectory: URL(filePath: "/Users/example"),
            mountedVolumeURLs: [],
            firmlinkFileURL: fileURL
        )

        for path in ["/Visible", "/System/Volumes/Data/Custom/Data", "/Default", "/System/Volumes/Data/Default"] {
            #expect(policy.blockReason(for: URL(filePath: path)) == TrashSafetyBlockReason(path: path))
        }
        #expect(policy.blockReason(for: URL(filePath: "/Visible/child")) == nil)
        #expect(policy.blockReason(for: URL(filePath: "/opt")) == nil)
    }

    @Test(arguments: FirmlinkFileFailure.allCases)
    func testUnreadableOrEmptyFirmlinkFilesRetainFallbackProtection(failure: FirmlinkFileFailure) throws {
        let fixture = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let fileURL = fixture.appending(path: "firmlinks")
        switch failure {
        case .missing:
            break
        case .empty:
            try Data().write(to: fileURL)
        case .comments:
            try Data("# no mappings\n \t\n/\n".utf8).write(to: fileURL)
        case .invalidUTF8:
            try Data([0xff, 0xfe]).write(to: fileURL)
        case .directory:
            try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
        }

        let policy = TrashSafetyPolicy(
            homeDirectory: URL(filePath: "/Users/example"),
            mountedVolumeURLs: [],
            firmlinkFileURL: fileURL
        )

        #expect(policy.blockReason(for: URL(filePath: "/opt")) == TrashSafetyBlockReason(path: "/opt"))
        #expect(
            policy.blockReason(for: URL(filePath: "/System/Volumes/Data/opt"))
                == TrashSafetyBlockReason(path: "/System/Volumes/Data/opt"))
    }

    @Test
    func testDefaultFirmlinkFileProtectsSystemRootsInBothNamespaces() {
        let contents = try? String(contentsOf: URL(filePath: "/usr/share/firmlinks"), encoding: .utf8)
        let firmlinkRoots = TrashSafetyPolicy.parseFirmlinkEntries(contents ?? "").flatMap {
            [$0.visiblePath, "/System/Volumes/Data/" + $0.dataRelativePath]
        }
        let policy = TrashSafetyPolicy(
            homeDirectory: URL(filePath: "/Users/example"),
            mountedVolumeURLs: [URL(filePath: "/Volumes/External")]
        )

        let protectedPaths = [
            "/", "/Users", "/Applications", "/Library", "/System/Volumes/Data",
            "/System/Volumes/Data/Users", "/System/Volumes/Data/Applications", "/System/Volumes/Data/Library",
            "/Users/example", "/System/Volumes/Data/Users/example", "/Volumes/External",
        ]
        for path in protectedPaths + firmlinkRoots {
            #expect(policy.blockReason(for: URL(filePath: path)) != nil, "\(path)")
        }
        for path in ["/Users/example/Downloads", "/Applications/Example.app", "/System/Volumes/Data/Users/example/Downloads"] {
            #expect(policy.blockReason(for: URL(filePath: path)) == nil, "\(path)")
        }

        let otherPolicy = TrashSafetyPolicy(homeDirectory: URL(filePath: "/Users/other"), mountedVolumeURLs: [])
        #expect(otherPolicy.blockReason(for: URL(filePath: "/System/Volumes/Data/Users")) != nil)
        #expect(otherPolicy.blockReason(for: URL(filePath: "/Users/example")) == nil)
        #expect(otherPolicy.blockReason(for: URL(filePath: "/Volumes/External")) == nil)
    }
}

enum FirmlinkFileFailure: CaseIterable, Sendable {
    case missing, empty, comments, invalidUTF8, directory
}
