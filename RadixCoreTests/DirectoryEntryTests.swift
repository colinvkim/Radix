import Foundation
import Testing

@testable import RadixCore

struct DirectoryEntryTests {
    /// Entries of ordinary names make their URL from the path instead of keeping it.
    @Test
    func testBulkEntriesMatchURLsMadeFromTheirFolder() throws {
        let directoryURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let characters = (0x20..<0x7F).compactMap(UnicodeScalar.init)
            .filter { $0 != "/" && !("A"..."Z").contains($0) }.map(String.init)
        let names = characters.map { "a\($0)b" } + characters.filter { $0 != "." }
            + ["...", "..a", ".hidden", "a.", "a..b", " a ", "é", "e\u{301}f", "文件", "a\nb", "a\tb", "x.app", "3.11"]
        let folders = ["plain", "with space", "100%", "é", "a;b"].map { directoryURL.appending(path: $0) }
        for folder in folders {
            for (index, name) in names.enumerated() {
                let url = folder.appending(path: name, directoryHint: index.isMultiple(of: 2) ? .isDirectory : .notDirectory)
                if index.isMultiple(of: 2) {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                } else {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data().write(to: url)
                }
            }
            let loader = ScanMetadataLoader()
            let result = try #require(try BulkDirectoryEnumerator.directoryEntries(
                at: folder, includeHiddenFiles: true, metadataLoader: loader, cancellationCheck: {}
            ))
            #expect(result.entries.count == names.count)

            for entry in result.entries {
                let metadata = try #require(entry.metadata)
                let hint: URL.DirectoryHint = metadata.isDirectory ? .isDirectory : .notDirectory
                let url = folder.appending(path: entry.name, directoryHint: hint)
                #expect(entry.url == url)
                #expect(entry.url.absoluteString == url.absoluteString)
                #expect(entry.path == url.path)
                #expect(entry.name == url.lastPathComponent)
                #expect(entry.displayName(path: entry.path) == ScanTarget.displayName(for: url))
                #expect(entry.hasDirectoryPath == url.hasDirectoryPath)
                for isDirectory in [false, true] {
                    #expect(entry.explicitURL(path: entry.path, isDirectory: isDirectory)
                        == FileNodeRecord.explicitURL(url, id: url.path, isDirectory: isDirectory))
                }
            }
        }
    }
}
