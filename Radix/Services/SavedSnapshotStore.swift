import Foundation

protocol SavedSnapshotPersisting: AnyObject {
    func loadSavedSnapshotPaths() -> [String]
    func saveSavedSnapshotPaths(_ paths: [String])
}

final class UserDefaultsSavedSnapshotPersistence: SavedSnapshotPersisting {
    private static let key = "savedSnapshots"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadSavedSnapshotPaths() -> [String] {
        defaults.stringArray(forKey: Self.key) ?? []
    }

    func saveSavedSnapshotPaths(_ paths: [String]) {
        if paths.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else {
            defaults.set(paths, forKey: Self.key)
        }
    }
}

/// Remembers where snapshots were exported to or opened from, so a comparison can offer them
/// without asking for the files again.
struct SavedSnapshotStore {
    private let persistence: any SavedSnapshotPersisting
    private let limit: Int

    init(persistence: any SavedSnapshotPersisting, limit: Int = 100) {
        self.persistence = persistence
        self.limit = limit
    }

    /// Latest first. The files may be gone or on a disk that isn't connected.
    func load() -> [URL] {
        persistence.loadSavedSnapshotPaths().map { URL(filePath: $0) }
    }

    func record(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var seen = Set<String>()
        let paths = (urls.map(\.standardizedFileURL.path) + persistence.loadSavedSnapshotPaths())
            .filter { seen.insert($0).inserted }
        persistence.saveSavedSnapshotPaths(Array(paths.prefix(limit)))
    }

    func remove(_ url: URL) {
        let path = url.standardizedFileURL.path
        persistence.saveSavedSnapshotPaths(persistence.loadSavedSnapshotPaths().filter { $0 != path })
    }

    func clear() {
        persistence.saveSavedSnapshotPaths([])
    }

    /// The snapshots Radix saved by itself after each scan.
    nonisolated static func snapshots(inFolder folder: URL) -> [URL] {
        let contents = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )
        return (contents ?? []).filter { $0.pathExtension.lowercased() == ScanArchiveService.fileExtension }
    }
}
