import Foundation

nonisolated struct TrashSafetyBlockReason: Equatable, Sendable {
    let path: String
}

nonisolated struct TrashSafetyPolicy: Equatable, Sendable {
    nonisolated struct FirmlinkEntry: Equatable, Sendable {
        let visiblePath: String
        let dataRelativePath: String

        nonisolated init(visiblePath: String, dataRelativePath: String) {
            self.visiblePath = visiblePath
            self.dataRelativePath = dataRelativePath
        }
    }

    private nonisolated static let staticProtectedRootPaths = [
        "/",
        "/Applications",
        "/Library",
        "/System",
        "/System/Volumes",
        "/System/Volumes/Data",
        "/Users",
        "/Volumes",
        "/bin",
        "/dev",
        "/etc",
        "/private",
        "/private/etc",
        "/private/tmp",
        "/private/var",
        "/sbin",
        "/tmp",
        "/usr",
        "/var"
    ]

    private nonisolated static let fallbackFirmlinkEntries = [
        FirmlinkEntry(visiblePath: "/AppleInternal", dataRelativePath: "AppleInternal"),
        FirmlinkEntry(visiblePath: "/Applications", dataRelativePath: "Applications"),
        FirmlinkEntry(visiblePath: "/Library", dataRelativePath: "Library"),
        FirmlinkEntry(visiblePath: "/System/Library/Caches", dataRelativePath: "System/Library/Caches"),
        FirmlinkEntry(visiblePath: "/System/Library/Assets", dataRelativePath: "System/Library/Assets"),
        FirmlinkEntry(visiblePath: "/System/Library/PreinstalledAssets", dataRelativePath: "System/Library/PreinstalledAssets"),
        FirmlinkEntry(visiblePath: "/System/Library/AssetsV2", dataRelativePath: "System/Library/AssetsV2"),
        FirmlinkEntry(visiblePath: "/System/Library/PreinstalledAssetsV2", dataRelativePath: "System/Library/PreinstalledAssetsV2"),
        FirmlinkEntry(visiblePath: "/System/Library/CoreServices/CoreTypes.bundle/Contents/Library", dataRelativePath: "System/Library/CoreServices/CoreTypes.bundle/Contents/Library"),
        FirmlinkEntry(visiblePath: "/System/Library/Speech", dataRelativePath: "System/Library/Speech"),
        FirmlinkEntry(visiblePath: "/Users", dataRelativePath: "Users"),
        FirmlinkEntry(visiblePath: "/Volumes", dataRelativePath: "Volumes"),
        FirmlinkEntry(visiblePath: "/cores", dataRelativePath: "cores"),
        FirmlinkEntry(visiblePath: "/opt", dataRelativePath: "opt"),
        FirmlinkEntry(visiblePath: "/pkg", dataRelativePath: "pkg"),
        FirmlinkEntry(visiblePath: "/private", dataRelativePath: "private"),
        FirmlinkEntry(visiblePath: "/usr/local", dataRelativePath: "usr/local"),
        FirmlinkEntry(visiblePath: "/usr/libexec/cups", dataRelativePath: "usr/libexec/cups"),
        FirmlinkEntry(visiblePath: "/usr/share/snmp", dataRelativePath: "usr/share/snmp")
    ]

    private nonisolated static let defaultFirmlinkFileURL = URL(fileURLWithPath: "/usr/share/firmlinks")
    private nonisolated static let defaultFirmlinkEntries = entriesFromFirmlinkFile(at: defaultFirmlinkFileURL)

    private nonisolated static let defaultFirmlinkRootPaths = Set(
        defaultFirmlinkEntries.map { standardizedPath(forPath: $0.visiblePath) }
    )
    private nonisolated static let firmlinkRootNames = Set(defaultFirmlinkEntries.map {
        URL(filePath: $0.visiblePath).lastPathComponent
    })
    private nonisolated static let startupVolumePathPairs = defaultFirmlinkEntries.compactMap { entry in
        dataVolumePath(forRelativePath: entry.dataRelativePath).map { (visible: entry.visiblePath, data: $0) }
    }

    private nonisolated static let defaultFixedProtectedPaths = fixedProtectedPaths(firmlinkEntries: defaultFirmlinkEntries)

    private let protectedRootPaths: Set<String>
    private let protectedNames: Set<String>

    nonisolated init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        mountedVolumeURLs: [URL]? = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ),
        firmlinkFileURL: URL = TrashSafetyPolicy.defaultFirmlinkFileURL
    ) {
        self.init(
            homeDirectory: homeDirectory,
            mountedVolumeURLs: mountedVolumeURLs,
            fixedPaths: firmlinkFileURL == Self.defaultFirmlinkFileURL
                ? Self.defaultFixedProtectedPaths
                : Self.fixedProtectedPaths(firmlinkEntries: Self.entriesFromFirmlinkFile(at: firmlinkFileURL))
        )
    }

    nonisolated init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        mountedVolumeURLs: [URL]? = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ),
        firmlinkEntries: [FirmlinkEntry]
    ) {
        self.init(
            homeDirectory: homeDirectory,
            mountedVolumeURLs: mountedVolumeURLs,
            fixedPaths: Self.fixedProtectedPaths(firmlinkEntries: firmlinkEntries)
        )
    }

    private nonisolated init(homeDirectory: URL, mountedVolumeURLs: [URL]?, fixedPaths: Set<String>) {
        var paths = fixedPaths

        let homePath = Self.standardizedPath(for: homeDirectory)
        paths.insert(homePath)
        if let dataHomePath = Self.dataVolumePath(forAbsolutePath: homePath) {
            paths.insert(dataHomePath)
        }

        for volumeURL in mountedVolumeURLs ?? [] {
            paths.insert(Self.standardizedPath(for: volumeURL))
        }

        self.protectedRootPaths = paths
        self.protectedNames = Set(paths.map { ($0 as NSString).lastPathComponent })
    }

    private nonisolated static func fixedProtectedPaths(firmlinkEntries: [FirmlinkEntry]) -> Set<String> {
        var paths = Set(staticProtectedRootPaths.map(standardizedPath(forPath:)))
        for entry in firmlinkEntries {
            paths.insert(standardizedPath(forPath: entry.visiblePath))
            if let dataPath = dataVolumePath(forRelativePath: entry.dataRelativePath) {
                paths.insert(dataPath)
            }
        }
        return paths
    }

    nonisolated static func live() -> TrashSafetyPolicy {
        TrashSafetyPolicy()
    }

    /// Whether `url` is an OS-declared boundary from the sealed startup volume
    /// into its writable Data volume. Bulk enumeration reports the sealed-side
    /// identity for these entries while opening them resolves to the Data-side
    /// identity, so scanners cannot compare those identities directly.
    nonisolated static func isStartupVolumeFirmlinkRoot(_ url: URL) -> Bool {
        defaultFirmlinkRootPaths.contains(standardizedPath(for: url))
    }

    /// Bulk enumeration already has the name. Most directories need no path normalization.
    nonisolated static func isStartupVolumeFirmlinkRoot(_ url: @autoclosure () -> URL, named name: String) -> Bool {
        firmlinkRootNames.contains(name) && isStartupVolumeFirmlinkRoot(url())
    }

    /// Where a scan of `/` shows an item of the Data volume, or `nil` for one it
    /// never reaches. `relativePath` starts below the root of that volume.
    nonisolated static func startupVolumePath(forDataVolumePath relativePath: String) -> String? {
        for entry in defaultFirmlinkEntries {
            if relativePath == entry.dataRelativePath { return entry.visiblePath }
            if let remainder = FilePathContainment.remainder(of: relativePath, below: entry.dataRelativePath) {
                return entry.visiblePath + "/" + remainder
            }
        }
        return nil
    }

    /// Whether a folder of the Data volume contains any that a scan of `/` shows.
    nonisolated static func containsFirmlinkTarget(dataVolumePath relativePath: String) -> Bool {
        relativePath.isEmpty || defaultFirmlinkEntries.contains {
            FilePathContainment.remainder(of: $0.dataRelativePath, below: relativePath) != nil
        }
    }

    nonisolated static func isFirmlink(_ path: String) -> Bool {
        defaultFirmlinkEntries.contains { $0.visiblePath == path }
    }

    nonisolated static func alternateStartupVolumePath(for path: String) -> String? {
        for (visible, data) in startupVolumePathPairs {
            if path == visible || path.hasPrefix(visible + "/") {
                return data + path.dropFirst(visible.count)
            }
            if path == data || path.hasPrefix(data + "/") {
                return visible + path.dropFirst(data.count)
            }
        }
        return nil
    }

    nonisolated static func blockReason(for url: URL) -> TrashSafetyBlockReason? {
        live().blockReason(for: url)
    }

    nonisolated func blockReason(for url: URL) -> TrashSafetyBlockReason? {
        let path = Self.standardizedPath(for: url)
        guard protectedRootPaths.contains(path) else { return nil }
        return TrashSafetyBlockReason(path: path)
    }

    /// Whether `blockReason(for:)` returns one for the node's URL. This decides most nodes by
    /// name, because normalizing a path is slow and can even read the file system.
    nonisolated func protects(_ node: FileNodeRecord) -> Bool {
        if node.explicitURL == nil,
           withUnsafePointer(to: node, { node in
               node.withIDBytes { path in
                   StandardizedFilePath.lastComponent(of: path).map {
                       !protectedNames.contains(String(decoding: $0, as: UTF8.self))
                   } ?? false
               }
           }) {
            return false
        }
        return blockReason(for: node.url) != nil
    }

    nonisolated func blocksPermanentDeletion(at url: URL, isDirectory: Bool) -> Bool {
        let path = Self.standardizedPath(for: url)
        return protectedRootPaths.contains(path) ||
            (isDirectory && protectedRootPaths.contains { $0.hasPrefix(path + "/") })
    }

    nonisolated static func parseFirmlinkEntries(_ contents: String) -> [FirmlinkEntry] {
        contents
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> FirmlinkEntry? in
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                guard !trimmedLine.isEmpty, !trimmedLine.hasPrefix("#") else { return nil }

                let parts = trimmedLine
                    .split(whereSeparator: { $0 == " " || $0 == "\t" })
                    .map(String.init)

                guard let visiblePath = parts.first else { return nil }
                let dataRelativePath = parts.dropFirst().first ?? String(visiblePath.drop { $0 == "/" })
                guard !dataRelativePath.isEmpty else { return nil }

                return FirmlinkEntry(
                    visiblePath: visiblePath,
                    dataRelativePath: dataRelativePath
                )
            }
    }

    private nonisolated static func entriesFromFirmlinkFile(at url: URL) -> [FirmlinkEntry] {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return fallbackFirmlinkEntries
        }

        let entries = parseFirmlinkEntries(contents)
        return entries.isEmpty ? fallbackFirmlinkEntries : entries
    }

    private nonisolated static func dataVolumePath(forAbsolutePath path: String) -> String? {
        dataVolumePath(forRelativePath: String(path.drop { $0 == "/" }))
    }

    private nonisolated static func dataVolumePath(forRelativePath path: String) -> String? {
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmedPath.isEmpty else { return nil }
        return standardizedPath(forPath: "/System/Volumes/Data/" + trimmedPath)
    }

    private nonisolated static func standardizedPath(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    private nonisolated static func standardizedPath(forPath path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }
}
