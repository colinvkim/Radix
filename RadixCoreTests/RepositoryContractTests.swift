import Foundation
import Testing

struct RepositoryContractTests {
    private static let allowedDestructiveFilesystemOwners: Set<String> = [
        "Radix/Services/PermanentDeletion.swift",
        "Radix/Services/ScanArchiveService.swift",
        "Radix/Services/SystemIntegration.swift",
        "Radix/Services/TourPracticeDirectory.swift",
    ]

    private static let vendoredSparkleNames: Set<String> = [
        "Sparkle",
        "Sparkle.framework",
        "Sparkle.xcframework",
        "Sparkle.xcodeproj",
    ]

    private static let ignoredRepositoryTopLevelDirectories: Set<String> = [
        ".build",
        ".git",
        ".swiftpm",
        ".worktrees",
        "releases",
    ]

    @Test
    func testRadixCoreHasNoExternalDependencies() throws {
        let manifestURL = repositoryRoot.appendingPathComponent("Package.swift")
        let manifest = try String(contentsOf: manifestURL, encoding: .utf8)
        let codeOnly = strippingSwiftComments(from: manifest)

        #expect(
            manifest.hasPrefix("// swift-tools-version: 6.2"),
            "Package.swift must declare swift-tools-version: 6.2."
        )
        #expect(
            codeOnly.range(of: #"\.package\s*\("#, options: .regularExpression) == nil,
            "RadixCore must remain free of external Swift package dependencies in Package.swift."
        )
        #expect(
            codeOnly.range(of: #"\bdependencies\s*:\s*\["#, options: .regularExpression) != nil,
            "Expected RadixCoreTests target dependencies in Package.swift."
        )

        // Ensure RadixCore target itself has no external dependencies array.
        let packageDependenciesPattern = #"\bPackage\s*\([\s\S]*?\bdependencies\s*:\s*\[[^\]]*\.package"#
        #expect(
            codeOnly.range(of: packageDependenciesPattern, options: .regularExpression) == nil,
            "Package.swift must not declare external package dependencies."
        )
    }

    @Test
    func testXcodeProjectManagesSparkleViaRemoteSPMOnly() throws {
        let projectURL = repositoryRoot.appendingPathComponent("Radix.xcodeproj/project.xcproj")
        let json = try JSONSerialization.jsonObject(
            with: Data(contentsOf: projectURL),
            options: .json5Allowed
        )
        let project = try #require(json as? [String: Any])
        let packages = try #require(project["packages"] as? [[String: Any]])

        #expect(
            packages.count == 2,
            "Unexpected Xcode package dependencies. Radix.xcodeproj should declare only the local package and remote Sparkle."
        )

        let localPackage = packages.first { ($0["kind"] as? String) == "local" }
        #expect(localPackage?["path"] as? String == ".")

        let remotePackages = packages.filter { ($0["kind"] as? String) == "remote" }
        #expect(remotePackages.count == 1)
        #expect(
            remotePackages.first?["repository"] as? String == "https://github.com/sparkle-project/Sparkle",
            "Sparkle must be managed as a remote Xcode Swift Package dependency."
        )

        let targets = try #require(project["targets"] as? [[String: Any]])
        let appTarget = try #require(targets.first { ($0["name"] as? String) == "Radix" })
        let appPackages = try #require(appTarget["package-product-members"] as? [[String: Any]])
        #expect(
            appPackages.contains { ($0["product-name"] as? String) == "Sparkle" },
            "The Radix app target must link Sparkle through Xcode Swift Package Manager."
        )

        let testTarget = try #require(targets.first { ($0["name"] as? String) == "RadixCoreTests" })
        let testPackages = try #require(testTarget["package-product-members"] as? [[String: Any]])
        #expect(
            !testPackages.contains { ($0["product-name"] as? String) == "Sparkle" },
            "RadixCoreTests must not link Sparkle."
        )

        // Verify Sparkle is never vendored inside the repository.
        var vendoredPaths: [String] = []
        let fileManager = FileManager.default
        let topLevel = try fileManager.contentsOfDirectory(
            at: repositoryRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        )
        for entry in topLevel {
            let name = entry.lastPathComponent
            if Self.ignoredRepositoryTopLevelDirectories.contains(name) {
                continue
            }
            if Self.vendoredSparkleNames.contains(name) {
                vendoredPaths.append(name)
                continue
            }
            guard let enumerator = fileManager.enumerator(
                at: entry,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                if Self.vendoredSparkleNames.contains(url.lastPathComponent) {
                    vendoredPaths.append(relativePath(for: url))
                    enumerator.skipDescendants()
                }
            }
        }
        #expect(
            vendoredPaths.isEmpty,
            "Sparkle must never be vendored in the repository: \(vendoredPaths.sorted())"
        )
    }

    @Test
    func testDestructiveFilesystemAPIsAreRestrictedToMutationOwners() throws {
        let radixRoot = repositoryRoot.appendingPathComponent("Radix")
        let sourceFiles = try swiftSourceFiles(in: radixRoot)
        #expect(!sourceFiles.isEmpty)

        // Apple SDK / POSIX file-deletion APIs must only be called from explicit mutation owners,
        // keeping scanning and read-only subsystems unable to modify or remove scanned files.
        let destructivePattern = #"\b(?:removeItem|trashItem|unlink|unlinkat|rmdir|removefile)\s*\("#
        let regex = try NSRegularExpression(pattern: destructivePattern)

        var violations: [String] = []
        for fileURL in sourceFiles {
            let relPath = relativePath(for: fileURL)
            if Self.allowedDestructiveFilesystemOwners.contains(relPath) {
                continue
            }
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let codeOnly = strippingSwiftComments(from: source)
            let matches = regex.matches(
                in: codeOnly,
                range: NSRange(codeOnly.startIndex..., in: codeOnly)
            )
            if !matches.isEmpty {
                let symbols = Set(matches.compactMap { match -> String? in
                    guard let range = Range(match.range, in: codeOnly) else { return nil }
                    return String(codeOnly[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                }).sorted()
                violations.append("\(relPath): \(symbols.joined(separator: ", "))")
            }
        }

        #expect(
            violations.isEmpty,
            Comment(
                rawValue: "Destructive filesystem APIs are restricted to approved mutation owners (\(Self.allowedDestructiveFilesystemOwners.sorted().joined(separator: ", "))). Violations:\n"
                    + violations.joined(separator: "\n")
            )
        )
    }

    @Test
    func testTrackedMarkdownDocsHaveValidLinksAndNoMachineLocalPaths() throws {
        let claudeURL = repositoryRoot.appendingPathComponent("CLAUDE.md")
        let claudeTarget = try FileManager.default.destinationOfSymbolicLink(atPath: claudeURL.path)
        #expect(claudeTarget == "AGENTS.md", "CLAUDE.md must remain a symlink to AGENTS.md.")

        let markdownFiles = try markdownFilesInRepository()
        #expect(!markdownFiles.isEmpty)

        let linkRegex = try NSRegularExpression(pattern: #"!?\[[^\]]*\]\(([^)]+)\)"#)
        let localPathRegex = try NSRegularExpression(pattern: #"(?:/Users/|/private/tmp/|/tmp/radix-)"#)

        var brokenLinks: [String] = []
        var localPathLeaks: [String] = []

        for fileURL in markdownFiles {
            let relPath = relativePath(for: fileURL)
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let fullRange = NSRange(content.startIndex..., in: content)

            if localPathRegex.firstMatch(in: content, range: fullRange) != nil {
                localPathLeaks.append(relPath)
            }

            let baseDir = fileURL.deletingLastPathComponent()
            for match in linkRegex.matches(in: content, range: fullRange) {
                guard let targetRange = Range(match.range(at: 1), in: content) else { continue }
                let rawTarget = String(content[targetRange])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: " ").first ?? ""
                if rawTarget.isEmpty
                    || rawTarget.hasPrefix("#")
                    || rawTarget.hasPrefix("http://")
                    || rawTarget.hasPrefix("https://")
                    || rawTarget.hasPrefix("mailto:")
                {
                    continue
                }
                let pathOnly = rawTarget.components(separatedBy: "#").first ?? rawTarget
                guard !pathOnly.isEmpty else { continue }
                let resolved = baseDir.appendingPathComponent(pathOnly).standardizedFileURL
                if !FileManager.default.fileExists(atPath: resolved.path) {
                    brokenLinks.append("\(relPath) -> \(rawTarget)")
                }
            }
        }

        #expect(
            brokenLinks.isEmpty,
            "Broken relative markdown links:\n\(brokenLinks.joined(separator: "\n"))"
        )
        #expect(
            localPathLeaks.isEmpty,
            "Tracked markdown docs must not reference machine-local paths: \(localPathLeaks)"
        )
    }

    private func markdownFilesInRepository() throws -> [URL] {
        var result: [URL] = []
        let fileManager = FileManager.default
        let topLevel = try fileManager.contentsOfDirectory(
            at: repositoryRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsSubdirectoryDescendants]
        )
        for entry in topLevel {
            let name = entry.lastPathComponent
            if Self.ignoredRepositoryTopLevelDirectories.contains(name) {
                continue
            }
            let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                continue
            }
            if values.isRegularFile == true {
                if entry.pathExtension == "md" {
                    result.append(entry)
                }
                continue
            }
            guard let enumerator = fileManager.enumerator(
                at: entry,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                let childValues = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if childValues.isSymbolicLink != true,
                   childValues.isRegularFile == true,
                   url.pathExtension == "md"
                {
                    result.append(url)
                }
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func relativePath(for url: URL) -> String {
        let prefix = repositoryRoot.standardizedFileURL.path + "/"
        return url.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "")
    }

    private func swiftSourceFiles(in directory: URL) throws -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let enumerator = try #require(
            FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
        )
        return try enumerator.compactMap { item -> URL? in
            guard let url = item as? URL,
                  url.pathExtension == "swift",
                  try url.resourceValues(forKeys: Set(keys)).isRegularFile == true
            else {
                return nil
            }
            return url
        }
        .sorted { $0.path < $1.path }
    }

    private func strippingSwiftComments(from source: String) -> String {
        var result = ""
        result.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        var inString = false
        var blockCommentDepth = 0

        while i < chars.count {
            if blockCommentDepth > 0 {
                if i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "*" {
                    blockCommentDepth += 1
                    i += 2
                } else if i + 1 < chars.count, chars[i] == "*", chars[i + 1] == "/" {
                    blockCommentDepth -= 1
                    i += 2
                } else {
                    if chars[i] == "\n" { result.append("\n") }
                    i += 1
                }
                continue
            }

            if inString {
                result.append(chars[i])
                if chars[i] == "\\", i + 1 < chars.count {
                    result.append(chars[i + 1])
                    i += 2
                    continue
                }
                if chars[i] == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if chars[i] == "\"" {
                inString = true
                result.append(chars[i])
                i += 1
            } else if i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "/" {
                i += 2
                while i < chars.count, chars[i] != "\n" {
                    i += 1
                }
            } else if i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "*" {
                blockCommentDepth = 1
                i += 2
            } else {
                result.append(chars[i])
                i += 1
            }
        }
        return result
    }
}
