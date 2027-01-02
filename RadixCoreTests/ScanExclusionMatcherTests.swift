import Foundation
import Testing

@testable import RadixCore

struct ScanExclusionMatcherTests {
    @Test
    func testPatternNormalizationPreservesPathAndDirectorySemantics() {
        let cases: [(raw: String, normalized: String, relativePath: String, directoryOnly: Bool)] = [
            (" \n ./cache///\t", "cache/", "cache", true),
            (#".\.\Sources\\generated.swift"#, "Sources/generated.swift", "Sources/generated.swift", false),
            ("///Sources//generated.swift", "Sources/generated.swift", "Sources/generated.swift", false),
            ("././*.log", "*.log", "nested/debug.log", false),
        ]
        for entry in cases {
            #expect(ScanExclusionMatcher.normalizedPatterns([entry.raw]) == [entry.normalized])
            let matcher = ScanExclusionMatcher(
                patterns: [entry.raw], rootPath: "/project", volumeSupportsCaseSensitiveNames: true
            )
            let path = "/project/\(entry.relativePath)"
            #expect(matcher.excludesKnownNormalizedPath(path, isDirectory: true))
            #expect(matcher.excludesKnownNormalizedPath(path, isDirectory: false) == !entry.directoryOnly)
            #expect(!matcher.excludesKnownNormalizedPath("/project/unrelated.txt", isDirectory: false))
        }
    }

    /// A dot followed by a combining mark forms one `Character`.
    @Test(arguments: [".git", ".\u{301}a", ".\u{200D}a"])
    func testNameAfterDotDoesNotRevealHiddenFiles(name: String) {
        let matcher = ScanExclusionMatcher(patterns: [], rootPath: "/project", volumeSupportsCaseSensitiveNames: true)
        for path in ["/project/\(name)", "/project/\(name)/file"] {
            for includeHiddenFiles in [true, false] {
                #expect(
                    matcher.excludesKnownNormalizedPathOrAncestor(
                        path, below: "/project", isDirectory: nil, includeHiddenFiles: includeHiddenFiles
                    ) == !includeHiddenFiles)
            }
        }
    }

    @Test
    func testPatternNormalizationDropsEmptyAndDuplicatePatternsInFirstSeenOrder() {
        let emptyPatterns = ["", " \t\n ", "./", "/", "///"]
        let patterns = emptyPatterns + [
            " cache// ", "./cache/", "/Sources\\generated.swift", "Sources/generated.swift", "second",
        ]
        #expect(ScanExclusionMatcher.normalizedPatterns(patterns) == ["cache/", "Sources/generated.swift", "second"])
        #expect(ScanExclusionMatcher.normalizedPatterns(emptyPatterns).isEmpty)
        let matcher = ScanExclusionMatcher(patterns: emptyPatterns, rootPath: "/project")
        #expect(!matcher.excludesKnownNormalizedPath("/project/cache", isDirectory: true))
    }

    @Test(arguments: [true, false])
    func testWildcardOnlyPatternsMatchOriginalNames(isCaseSensitive: Bool) {
        for pattern in ["*", "**", "*/", "**/"] {
            let matcher = ScanExclusionMatcher(
                patterns: [pattern], rootPath: "/RadixProject",
                volumeSupportsCaseSensitiveNames: isCaseSensitive
            )
            for parentPath in ["/RadixProject", "/RadixProject/Nested"] {
                for isDirectory in [false, true] {
                    let expected = isDirectory || !pattern.hasSuffix("/")
                    #expect(matcher.excludesKnownNormalizedPath(
                        parentPath + "/Äß.txt", isDirectory: isDirectory
                    ) == expected, Comment(rawValue: "\(pattern), directory=\(isDirectory)"))
                    #expect(matcher.excludesKnownNormalizedChild(
                        named: "Äß.txt", under: parentPath, isDirectory: isDirectory
                    ) == expected, Comment(rawValue: "\(pattern), child directory=\(isDirectory)"))
                }
            }
        }
    }

    @Test(arguments: [true, false])
    func testEveryMatcherStrategyUsesVolumeCasePolicy(isCaseSensitive: Bool) {
        let rootPath = "/RadixProject"
        let cases: [(String, String, Bool, Bool)] = [
            ("node_modules/", "Node_Modules", true, true),
            ("node_modules/", "Node_Modules", false, false),
            (".DS_Store", ".ds_store", false, true),
            ("debug-*", "DEBUG-output", false, true),
            ("*-cache", "image-CACHE", false, true),
            ("*temporary*", "my-TEMPORARY-file", false, true),
            ("file?.txt", "FILEß.TXT", false, true),
            ("file?.txt", "FILESS.TXT", false, false),
            ("foo*bar*baz", "FOO-middle-BAR-end-BAZ", false, true),
            ("Sources/generated.swift", "SOURCES/Generated.Swift", false, true),
            ("Library/*", "LIBRARY/Caches", true, true),
            ("Library/*", "LIBRARY/Caches/file.bin", false, false),
            ("Library/?", "LIBRARY/ß", false, true),
            ("Library/?", "LIBRARY/a/b", false, false),
            ("**/cache/**/file?.txt", "SOURCES/CACHE/nested/FILEß.TXT", false, true),
            ("Sources/**", "SOURCES", true, true),
            ("Sources/**", "SOURCES", false, false),
            ("foo/**/bar", "FOO/BAR", false, true),
        ]
        for (pattern, relativePath, isDirectory, matchesInsensitive) in cases {
            let matcher = ScanExclusionMatcher(
                patterns: [pattern],
                rootPath: rootPath,
                volumeSupportsCaseSensitiveNames: isCaseSensitive
            )
            let path = "\(rootPath)/\(relativePath)"
            let url = URL(filePath: path)
            let expected = !isCaseSensitive && matchesInsensitive
            #expect(
                matcher.excludesKnownNormalizedPath(path, isDirectory: isDirectory) == expected,
                Comment(rawValue: "\(pattern) matching \(relativePath)"))
            #expect(
                matcher.excludesKnownNormalizedChild(
                    named: url.lastPathComponent,
                    under: url.deletingLastPathComponent().path,
                    isDirectory: isDirectory
                ) == expected,
                Comment(rawValue: "\(pattern) matching child \(relativePath)"))
        }
    }

    @Test(arguments: [true, false])
    func testUnicodeMatchingPreservesOriginalWildcardCharacters(isCaseSensitive: Bool) {
        let cases: [(String, String, Bool, Bool)] = [
            ("Ä.txt", "ä.txt", false, true),
            ("É.txt", "e\u{301}.txt", false, true),
            ("?.txt", "e\u{301}.txt", true, true),
            ("a?b.txt", "a\r\nb.txt", true, true),
            ("SS.txt", "ß.txt", false, true),
            ("SS*", "ßeta", false, true),
            ("*SS", "prefixß", false, true),
            ("*SS*", "prefixßsuffix", false, true),
            ("?.txt", "ß.txt", true, true),
            ("?.txt", "SS.txt", false, false),
            ("SS?.txt", "ßx.txt", false, true),
            ("ß?.txt", "SSx.txt", false, true),
            ("SS?.txt", "ß.txt", false, false),
            ("S?.txt", "ßx.txt", false, false),
            ("Σ.txt", "ς.txt", false, true),
            ("É.txt", "E.txt", false, false),
            ("İ.txt", "i.txt", false, false),
            ("É?.txt", "Ex.txt", false, false),
            ("İ?.txt", "ix.txt", false, false),
        ]
        for (pattern, basename, matchesSensitive, matchesInsensitive) in cases {
            let matcher = ScanExclusionMatcher(
                patterns: [pattern],
                rootPath: "/RadixProject",
                volumeSupportsCaseSensitiveNames: isCaseSensitive
            )
            let expected = isCaseSensitive ? matchesSensitive : matchesInsensitive
            #expect(
                matcher.excludesKnownNormalizedPath("/RadixProject/\(basename)", isDirectory: false) == expected,
                Comment(rawValue: "\(pattern) matching \(basename)"))
            #expect(
                matcher.excludesKnownNormalizedChild(
                    named: basename,
                    under: "/RadixProject",
                    isDirectory: false
                ) == expected,
                Comment(rawValue: "\(pattern) matching child \(basename)"))
        }
    }

    @Test(arguments: [true, false])
    func testRootPrefixUsesVolumePolicyAndOriginalMatchedRange(isCaseSensitive: Bool) {
        let matcher = ScanExclusionMatcher(
            patterns: ["Sources/generated.swift"],
            rootPath: "/RadixSS",
            volumeSupportsCaseSensitiveNames: isCaseSensitive
        )
        #expect(
            matcher.excludesKnownNormalizedPath("/radixß/Sources/generated.swift", isDirectory: false)
                == !isCaseSensitive)
        #expect(
            matcher.excludesKnownNormalizedChild(
                named: "generated.swift", under: "/radixß/Sources", isDirectory: false
            ) == !isCaseSensitive)
        #expect(!matcher.excludesKnownNormalizedPath("/RadixSS-other/Sources/generated.swift", isDirectory: false))
        #expect(!matcher.excludesKnownNormalizedPath("/RadixSS", isDirectory: true))
    }

    @Test
    func testUnavailableVolumeCapabilityKeepsCaseSensitiveMatching() {
        let rootURL = URL(filePath: "/RadixMissingVolume-\(UUID().uuidString)", directoryHint: .isDirectory)
        let values = try? rootURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        #expect(values?.volumeSupportsCaseSensitiveNames == nil)
        let matcher = ScanExclusionMatcher(patterns: ["node_modules/"], rootURL: rootURL)
        #expect(!matcher.excludesKnownNormalizedChild(
            named: "Node_Modules", under: rootURL.path, isDirectory: true
        ))
        #expect(matcher.excludesKnownNormalizedChild(
            named: "node_modules", under: rootURL.path, isDirectory: true
        ))
    }

    @Test
    func testCommonBasenamePatternsPreserveExactAndSimpleGlobSemantics() {
        let rootPath = "/tmp/RadixProject"
        let matcher = ScanExclusionMatcher(
            patterns: ScanExclusionMatcher.commonPresetPatterns,
            rootPath: rootPath
        )

        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/Packages/node_modules", isDirectory: true))
        #expect(!(matcher.excludesKnownNormalizedPath("\(rootPath)/Packages/node_modules", isDirectory: false)))
        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/Logs/debug.log", isDirectory: false))
        #expect(!(matcher.excludesKnownNormalizedPath("\(rootPath)/Logs/debug.log.1", isDirectory: false)))
        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/.DS_Store", isDirectory: false))
        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/Project/build", isDirectory: true))
        #expect(!(matcher.excludesKnownNormalizedPath("\(rootPath)/Project/build", isDirectory: false)))
        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/Project/DerivedData", isDirectory: true))
        #expect(!(matcher.excludesKnownNormalizedPath("\(rootPath)/Sources/App.swift", isDirectory: false)))
    }

    @Test
    func testKnownChildMatchingPreservesBasenameAndPathRules() {
        let rootPath = "/Users/alex"
        let matcher = ScanExclusionMatcher(
            patterns: ["*.log", "Sources/**/generated.swift"],
            rootPath: rootPath
        )
        let cases = [
            ("debug.log", "/Users/alex/Logs", false, true),
            ("generated.swift", "/Users/alex/Sources/Module", false, true),
            ("App.swift", "/Users/alex/Sources", false, false),
        ]

        for (name, parentPath, isDirectory, expected) in cases {
            #expect(
                matcher.excludesKnownNormalizedChild(
                    named: name,
                    under: parentPath,
                    isDirectory: isDirectory
                ) == expected, Comment(rawValue: parentPath == "/" ? "/\(name)" : "\(parentPath)/\(name)"))
        }

        let filesystemRootMatcher = ScanExclusionMatcher(
            patterns: ["System/**"],
            rootPath: "/"
        )
        #expect(
            filesystemRootMatcher.excludesKnownNormalizedChild(
                named: "System",
                under: "/",
                isDirectory: true
            ))
    }

    @Test
    func testSimpleBasenameGlobStrategiesPreserveWildcardSemantics() {
        let rootPath = "/tmp/RadixProject"
        let matcher = ScanExclusionMatcher(
            patterns: ["debug-*", "*-cache", "*temporary*", "file?.txt"],
            rootPath: rootPath
        )

        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/debug-output", isDirectory: false))
        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/image-cache", isDirectory: false))
        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/my-temporary-file", isDirectory: false))
        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/file1.txt", isDirectory: false))
        #expect(!(matcher.excludesKnownNormalizedPath("\(rootPath)/file10.txt", isDirectory: false)))
    }

    @Test
    func testPathGlobSingleStarStillDoesNotCrossDirectorySeparators() {
        let rootPath = "/tmp/RadixProject"
        let matcher = ScanExclusionMatcher(
            patterns: ["Library/*"],
            rootPath: rootPath
        )

        #expect(matcher.excludesKnownNormalizedPath("\(rootPath)/Library/Caches", isDirectory: true))
        #expect(!(matcher.excludesKnownNormalizedPath("\(rootPath)/Library/Caches/file.bin", isDirectory: false)))
    }

    @Test
    func testComplexGlobUsesBoundedMatchingAndPreservesGlobstarSemantics() {
        let rootPath = "/tmp/RadixProject"
        let matcher = ScanExclusionMatcher(
            patterns: ["**/cache/**/file?.txt", "*a*a*a*a*a*a*a*a*b"],
            rootPath: rootPath
        )

        #expect(
            matcher.excludesKnownNormalizedPath(
                "\(rootPath)/Sources/cache/nested/file1.txt",
                isDirectory: false
            ))
        #expect(
            !(matcher.excludesKnownNormalizedPath(
                "\(rootPath)/Sources/cache/nested/file10.txt",
                isDirectory: false
            )))
        #expect(
            !(matcher.excludesKnownNormalizedPath(
                "\(rootPath)/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                isDirectory: false
            )))
    }

    @Test(arguments: ["", "/System/Volumes/Data"])
    func testCloudStorageLocationRecognizesManagedRootsWithoutNearPrefixMatches(prefix: String) {
        func impact(_ path: String) -> CloudStorageLocation.Impact? {
            CloudStorageLocation.impact(of: URL(filePath: prefix + path), cloudRootExists: { _ in true })
        }
        #expect(impact("/Users/alex/Library/CloudStorage/Dropbox/file.bin") == .storedInCloud)
        #expect(impact("/Users/blair/Library/Mobile Documents/com~apple~CloudDocs/file.bin") == .storedInCloud)
        #expect(impact("/Users/alex/Library/CloudStorage/\u{301}file.bin") == .storedInCloud)
        #expect(impact("/Users/alex/Library/CloudStorageBackup/file.bin") == nil)
        #expect(impact("/Users/alex/Library/Mobile Documents Backup/file.bin") == nil)
        #expect(impact("/Library/CloudStorage/file.bin") == nil)
    }

    @Test
    func testCloudStorageLocationClassifiesDirectItemsWithoutRootLookup() {
        let impact = CloudStorageLocation.impact(
            of: URL(filePath: "/Users/alex/Library/CloudStorage/Dropbox/file.bin"),
            cloudRootExists: { _ in
                Issue.record("Direct cloud items should not require a root existence check.")
                return false
            }
        )

        #expect(impact == .storedInCloud)
    }

    @Test
    func testCloudStorageLocationOnlyClassifiesAncestorsWhenManagedRootExists() {
        let libraryURL = URL(filePath: "/Users/alex/Library", directoryHint: .isDirectory)

        #expect(CloudStorageLocation.impact(of: libraryURL, cloudRootExists: { _ in false }) == nil)
        #expect(
            CloudStorageLocation.impact(
                of: libraryURL,
                cloudRootExists: { $0.path == "/Users/alex/Library/CloudStorage" }
            ) == .containsCloudStorage)
        #expect(
            CloudStorageLocation.impact(
                of: URL(filePath: "/Users/alex/Documents"),
                cloudRootExists: { _ in true }
            ) == nil)
    }

    @Test(arguments: [true, false])
    func testCloudStorageLocationOfManyItemsMatchesEachItem(rootsExist: Bool) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let names = ["", "/file.bin", "/CloudStorage", "/Mobile Documents", "/CloudStorageBackup", "/Library", "/a/b"]
        let folders = [
            "", "/Users", "/Users/alex", "/Users/alex/Library", "/Users/alex/Library/CloudStorage",
            "/Users/alex/Library/CloudStorage/Dropbox", "/Users/alex/Library/Mobile Documents",
            "/Users/alex/Library/Caches", "/Users/alex/Documents", "/Library", "/Library/CloudStorage",
            "/System", "/System/Volumes", "/System/Volumes/Data", "/private", "/private/var", "/private/tmp",
            "/Volumes", "/Volumes/Backup", "/Volumes/Backup/Users/alex/Library", "/Users/älex/Library",
            home, home + "/Library", home + "/Library/CloudStorage"
        ]
        let paths = ["/", "/Users", "/System/Volumes/Data"] + ["", "/System/Volumes/Data"].flatMap { prefix in
            folders.flatMap { folder in names.map { prefix + folder + $0 } }.filter { !$0.isEmpty }
        }
        func impact(_ paths: [String]) -> CloudStorageLocation.Impact? {
            CloudStorageLocation.impact(ofPaths: paths, cloudRootExists: { _ in rootsExist })
        }
        func impactOfEach(_ path: String) -> CloudStorageLocation.Impact? {
            CloudStorageLocation.impact(of: URL(filePath: path), cloudRootExists: { _ in rootsExist })
        }

        for path in paths {
            #expect(impact([path]) == impactOfEach(path), "\(path)")
            // What a sibling showed about the folder must not change the answer.
            let sibling = String(path[..<path.lastIndex(of: "/")!]) + "/unrelated.bin"
            #expect(impact([sibling, path]) == impactOfEach(path), "\(path)")
        }
        #expect(impact(paths) == .storedInCloud)
        let notStored = paths.filter { impactOfEach($0) != .storedInCloud }
        #expect(impact(notStored) == (rootsExist ? .containsCloudStorage : nil))
        #expect(impact(paths.filter { impactOfEach($0) == nil }) == nil)
        #expect(impact([]) == nil)
    }

    @Test
    func testCloudStorageLocationOfManyItemsLooksUpEachRootOnce() {
        var lookups: [String] = []
        let impact = CloudStorageLocation.impact(
            ofPaths: ["/Users/alex", "/Users/alex/Library", "/Users/alex/Documents/file.bin"],
            cloudRootExists: { root in
                lookups.append(root.path)
                return false
            }
        )

        #expect(impact == nil)
        #expect(lookups.count == Set(lookups).count)
        #expect(Set(lookups).isSuperset(of: ["/Users/alex/Library/CloudStorage", "/Users/alex/Library/Mobile Documents"]))
    }
}

extension ScanExclusionMatcher {
    init(patterns: [String], rootURL: URL) {
        self.init(patterns: patterns, rootPath: rootURL.standardizedFileURL.path)
    }
}
