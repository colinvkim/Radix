import Foundation

/// Avoids Foundation package-property lookups where the native Finder bundle bit
/// or the filename settles the answer. Without the bundle bit, only a filename
/// extension can make a directory a package, so extensionless names never need
/// Foundation. Foundation's answer for an extension still depends on each
/// directory, such as `Contents/PkgInfo` or a sandbox container, so it must not
/// be cached per extension.
nonisolated struct PackageClassifier: Sendable {
    enum Source: Sendable, Equatable {
        case fastNegative
        case finderInfo
        case foundation
    }

    struct Classification: Sendable {
        let isPackage: Bool
        let source: Source
    }

    typealias FoundationPackageProvider = @Sendable (URL) -> Bool?

    /// Stable extensions that cannot imply a package on their own, along with
    /// all-digit extensions such as `Versions/3.11`. A native Finder bundle bit
    /// always takes precedence, and unknown extensions go to Foundation so
    /// dynamically registered package types stay compatible. `Contents/PkgInfo`
    /// makes a directory with any extension a generic bundle.
    private static let knownNonPackageExtensions: Set<String> = [
        "asset", "c", "cat", "cc", "cpp", "css", "csv", "dist-info", "framework",
        "h", "hpp", "htm", "html", "js", "json", "log", "lproj", "m", "md", "mm",
        "plist", "py", "sh", "strings", "swift", "swiftmodule", "text", "ts", "txt",
        "xml", "yaml", "yml"
    ]

    private let foundationPackageProvider: FoundationPackageProvider

    init(
        foundationPackageProvider: @escaping FoundationPackageProvider = PackageClassifier.defaultFoundationPackageValue
    ) {
        self.foundationPackageProvider = foundationPackageProvider
    }

    /// Settles the answer from the name of a directory where possible, without its URL.
    static func isKnownNonPackage(named name: String, hasFinderPackageFlag: Bool?) -> Bool {
        hasFinderPackageFlag == false && !name.utf8.contains(UInt8(ascii: "."))
    }

    func classification(
        for url: URL,
        hasFinderPackageFlag: Bool? = nil
    ) -> Classification {
        if hasFinderPackageFlag == true {
            return Classification(isPackage: true, source: .finderInfo)
        }
        if hasFinderPackageFlag == false {
            let pathExtension = url.pathExtension.lowercased()
            if pathExtension.isEmpty ||
                (Self.isKnownNonPackageExtension(pathExtension) && !Self.hasPackageInfo(url)) {
                return Classification(isPackage: false, source: .fastNegative)
            }
        }
        return Classification(
            isPackage: foundationPackageProvider(url) ?? false,
            source: .foundation
        )
    }

    private static func isKnownNonPackageExtension(_ pathExtension: String) -> Bool {
        knownNonPackageExtensions.contains(pathExtension)
            || pathExtension.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }

    private static func hasPackageInfo(_ url: URL) -> Bool {
        var status = stat()
        return url.appending(path: "Contents/PkgInfo").withUnsafeFileSystemRepresentation { path in
            guard let path else { return true }
            return lstat(path, &status) == 0
        }
    }

    private static func defaultFoundationPackageValue(for url: URL) -> Bool? {
        try? url.resourceValues(forKeys: [.isPackageKey]).isPackage
    }
}
