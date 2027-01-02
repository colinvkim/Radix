import Foundation

nonisolated enum ScanTargetKind: String, Hashable, Codable, Sendable {
    case folder
    case volume
}

nonisolated struct ScanTarget: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let displayName: String
    let kind: ScanTargetKind

    nonisolated init(
        url: URL,
        kind: ScanTargetKind? = nil
    ) {
        let normalizedURL = ScanTarget.normalizedURL(from: url)
        self.id = normalizedURL.path
        self.url = normalizedURL
        self.displayName = ScanTarget.displayName(for: normalizedURL)
        self.kind = kind ?? ScanTarget.inferredKind(for: normalizedURL)
    }

    nonisolated init(
        id: String,
        url: URL,
        displayName: String,
        kind: ScanTargetKind
    ) {
        self.id = id
        self.url = url
        self.displayName = displayName
        self.kind = kind
    }

    /// Targets a folder already in a scanned tree. Its path is its node ID there, so it
    /// must stay as it is: normalizing would turn `/private/var` into `/var`.
    nonisolated init(scannedFolder url: URL, kind: ScanTargetKind? = nil) {
        self.init(
            id: url.path,
            url: url,
            displayName: ScanTarget.displayName(for: url),
            kind: kind ?? ScanTarget.inferredKind(for: url)
        )
    }

    private nonisolated static func normalizedURL(from url: URL) -> URL {
        let standardizedURL = url.standardizedFileURL
        let path = standardizedURL.path

        for syntheticPrefix in ["/.nofollow", "/.resolve"] {
            guard path == syntheticPrefix || path.hasPrefix(syntheticPrefix + "/") else { continue }

            let trimmedPath = String(path.dropFirst(syntheticPrefix.count))
            let normalizedPath = trimmedPath.isEmpty ? "/" : trimmedPath
            let syntheticResolvedURL = URL(
                fileURLWithPath: normalizedPath,
                isDirectory: standardizedURL.hasDirectoryPath
            )
            return normalizedRootURL(from: syntheticResolvedURL)
        }

        return normalizedRootURL(from: standardizedURL)
    }

    private nonisolated static func normalizedRootURL(from url: URL) -> URL {
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
        return URL(fileURLWithPath: resolvedURL.path, isDirectory: url.hasDirectoryPath).standardizedFileURL
    }

    nonisolated static func inferredKind(
        for url: URL,
        mountedVolumeURLs: [URL]? = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        )
    ) -> ScanTargetKind {
        let path = url.standardizedFileURL.path
        if path == "/" {
            return .volume
        }

        guard let mountedVolumeURLs else {
            return .folder
        }

        let mountedVolumePaths = Set(mountedVolumeURLs.map { $0.standardizedFileURL.path })
        return mountedVolumePaths.contains(path) ? .volume : .folder
    }

    nonisolated static func displayName(for url: URL, knownPath: String? = nil) -> String {
        let path = knownPath ?? url.path
        if path == "/" {
            do {
                let volumeName = try url.resourceValues(forKeys: [.volumeNameKey]).volumeName
                return volumeName ?? String(localized: "Startup Disk", comment: "Fallback name when the startup volume name cannot be read.")
            } catch {
                return String(localized: "Startup Disk", comment: "Fallback name when the startup volume name cannot be read.")
            }
        }

        let lastPathComponent = url.lastPathComponent
        return lastPathComponent.isEmpty ? path : lastPathComponent
    }
}

nonisolated struct ScanOptions: Hashable, Codable, Sendable {
    var includeHiddenFiles = false
    var treatPackagesAsDirectories = false
    var autoSummarizeDirectories = true
    var exclusionPatterns: [String] = []
    var exclusionRootPath: String?
    /// Override for the minimum file count to trigger auto-summarization.
    /// When nil, the ScanEngine default (5,000) is used.
    var autoSummarizeMinFileCount: Int?
    /// Override for the maximum average file size to trigger auto-summarization.
    /// When nil, the ScanEngine default (4 KB) is used.
    var autoSummarizeMaxAverageFileSize: Int64?
    /// Override for the minimum depth at which auto-summarization applies.
    /// When nil, the ScanEngine default (2) is used.
    var autoSummarizeMinDepthForSummarization: Int?
    /// Override for bounded package/atomic summary parallelism.
    /// When nil, the ScanEngine chooses a hardware-aware default.
    var atomicSummaryWorkerLimit: Int?
    /// Override for bounded immediate-child metadata classification.
    /// When nil, the ScanEngine chooses a hardware-aware default.
    var directoryClassificationWorkerLimit: Int?
    /// Override for bounded ordinary directory traversal parallelism.
    /// When nil, the ScanEngine chooses a hardware-aware default.
    var directoryTraversalWorkerLimit: Int?

    /// Archive-only compatibility values. New scans leave these nil, so the
    /// synthesized encoder omits the retired keys. Legacy archives preserve
    /// their exact values and fingerprints, and remain unequal to scans with
    /// different cloud-storage coverage.
    private var includeCloudStorage: Bool?
    private var cloudStorageRootPath: String?
    private var iCloudDriveRootPath: String?

    init(
        includeHiddenFiles: Bool = false,
        treatPackagesAsDirectories: Bool = false,
        autoSummarizeDirectories: Bool = true,
        exclusionPatterns: [String] = [],
        exclusionRootPath: String? = nil,
        autoSummarizeMinFileCount: Int? = nil,
        autoSummarizeMaxAverageFileSize: Int64? = nil,
        autoSummarizeMinDepthForSummarization: Int? = nil,
        atomicSummaryWorkerLimit: Int? = nil,
        directoryClassificationWorkerLimit: Int? = nil,
        directoryTraversalWorkerLimit: Int? = nil
    ) {
        self.includeHiddenFiles = includeHiddenFiles
        self.treatPackagesAsDirectories = treatPackagesAsDirectories
        self.autoSummarizeDirectories = autoSummarizeDirectories
        self.exclusionPatterns = exclusionPatterns
        self.exclusionRootPath = exclusionRootPath
        self.autoSummarizeMinFileCount = autoSummarizeMinFileCount
        self.autoSummarizeMaxAverageFileSize = autoSummarizeMaxAverageFileSize
        self.autoSummarizeMinDepthForSummarization = autoSummarizeMinDepthForSummarization
        self.atomicSummaryWorkerLimit = atomicSummaryWorkerLimit
        self.directoryClassificationWorkerLimit = directoryClassificationWorkerLimit
        self.directoryTraversalWorkerLimit = directoryTraversalWorkerLimit
        self.includeCloudStorage = nil
        self.cloudStorageRootPath = nil
        self.iCloudDriveRootPath = nil
    }
}

nonisolated enum CloudStorageLocation {
    enum Impact: Equatable, Sendable {
        case storedInCloud
        case containsCloudStorage
    }

    private static let userRelativeRoots = [
        "Library/CloudStorage",
        "Library/Mobile Documents"
    ]

    /// The impact of all items together. Items in one folder share most of the work.
    static func impact(
        ofPaths paths: some Sequence<String>,
        cloudRootExists: (URL) -> Bool
    ) -> Impact? {
        var containsCloudStorage = false
        var existenceByRoot: [URL: Bool] = [:]
        var contentsByFolder: [Substring: FolderContents] = [:]
        for path in paths {
            let folder = path[..<(path.utf8.lastIndex(of: UInt8(ascii: "/")) ?? path.startIndex)]
            let contents = contentsByFolder[folder] ?? {
                let contents = folderContents(of: String(folder))
                contentsByFolder[folder] = contents
                return contents
            }()
            switch contents {
            case .storedInCloud: return .storedInCloud
            case .unrelated: continue
            case .mixed: break
            }
            let impact = impact(of: URL(filePath: path)) { root in
                if let exists = existenceByRoot[root] { return exists }
                let exists = cloudRootExists(root)
                existenceByRoot[root] = exists
                return exists
            }
            switch impact {
            case .storedInCloud: return .storedInCloud
            case .containsCloudStorage: containsCloudStorage = true
            case nil: break
            }
        }
        return containsCloudStorage ? .containsCloudStorage : nil
    }

    private enum FolderContents {
        case storedInCloud
        case unrelated
        /// Each item needs its own check.
        case mixed
    }

    private static func folderContents(of folder: String) -> FolderContents {
        guard !folder.isEmpty else { return .mixed }
        let path = normalizedPath(for: URL(filePath: folder, directoryHint: .isDirectory))
        // The home folders of other users, and other paths for the same ones, are only
        // known further down.
        guard path.utf8.count(where: { $0 == UInt8(ascii: "/") }) > 1, path != "/System/Volumes/Data" else {
            return .mixed
        }
        let roots = managedRootsForCurrentUser + genericUserRoots(for: path)
        if roots.contains(where: { isEqualOrDescendant(path, of: $0) }) { return .storedInCloud }
        return roots.contains { isEqualOrDescendant($0, of: path) } ? .mixed : .unrelated
    }

    static func impact(
        of url: URL,
        cloudRootExists: (URL) -> Bool
    ) -> Impact? {
        let path = normalizedPath(for: url)
        let roots = Set(managedRootsForCurrentUser + genericUserRoots(for: path))
        if roots.contains(where: { isEqualOrDescendant(path, of: $0) }) {
            return .storedInCloud
        }
        let containsExistingRoot = roots.contains { root in
            isEqualOrDescendant(root, of: path)
                && cloudRootExists(URL(filePath: root, directoryHint: .isDirectory))
        }
        return containsExistingRoot ? .containsCloudStorage : nil
    }

    private static let managedRootsForCurrentUser = userRelativeRoots.map { relativePath in
        normalizedPath(for: FileManager.default.homeDirectoryForCurrentUser
            .appending(path: relativePath, directoryHint: .isDirectory))
    }

    private static func genericUserRoots(for path: String) -> [String] {
        let components = path
            .split(separator: "/", omittingEmptySubsequences: true)
        guard components.count >= 2, components[0] == "Users" else { return [] }
        let homePath = "/Users/\(components[1])"
        return userRelativeRoots.map { "\(homePath)/\($0)" }
    }

    private static func isEqualOrDescendant(_ path: String, of root: String) -> Bool {
        path == root || FilePathContainment.remainder(of: path, below: root) != nil
    }

    private static func normalizedPath(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix("/System/Volumes/Data/") else { return path }
        return TrashSafetyPolicy.alternateStartupVolumePath(for: path) ?? path
    }
}
