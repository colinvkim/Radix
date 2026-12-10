import Darwin
import Foundation
import Testing

@testable import RadixCore

struct PermanentDeletionTests {
    @Test
    func deletesFolderAndCoveredMarkWithoutFollowingNestedLink() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: root) }
        let folder = root.appending(path: "Selection", directoryHint: .isDirectory)
        let nested = folder.appending(path: "Nested", directoryHint: .isDirectory)
        let child = nested.appending(path: "child")
        let outside = root.appending(path: "outside", directoryHint: .isDirectory)
        let sentinel = outside.appending(path: "sentinel")
        let contents = Data("keep this".utf8)
        try fileManager.createDirectory(at: nested, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outside, withIntermediateDirectories: false)
        try contents.write(to: sentinel)
        try Data().write(to: child)
        try fileManager.createSymbolicLink(at: nested.appending(path: "link"), withDestinationURL: outside)
        let childNode = try scannedNode(at: child)
        let folderNode = try scannedNode(at: folder)

        let outcome = try await remove(folderNode, at: folder) { matches in
            matches(childNode, "Nested/child") ? [childNode] : []
        }

        guard case .removed(let coveredMarks) = outcome else {
            Issue.record("The confirmed folder was not removed.")
            return
        }
        #expect(coveredMarks.map(\.id) == [childNode.id])
        #expect(!fileManager.fileExists(atPath: folder.path))
        #expect(try Data(contentsOf: sentinel) == contents)
        #expect(try fileManager.contentsOfDirectory(atPath: root.path) == ["outside"])
    }

    @Test
    func deletesFinalLinkWithoutTouchingTarget() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: root) }
        let target = root.appending(path: "target")
        let link = root.appending(path: "link")
        let contents = Data("target".utf8)
        try contents.write(to: target)
        try fileManager.createSymbolicLink(atPath: link.path, withDestinationPath: target.lastPathComponent)

        let outcome = try await remove(scannedNode(at: link), at: link) { _ in [] }

        guard case .removed = outcome else {
            Issue.record("The confirmed symbolic link was not removed.")
            return
        }
        #expect(try fileManager.contentsOfDirectory(atPath: root.path) == ["target"])
        #expect(try Data(contentsOf: target) == contents)
    }

    @Test
    func leavesReplacementAtScannedPath() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: root) }
        let target = root.appending(path: "file")
        let moved = root.appending(path: "original")
        let original = Data("original".utf8)
        let replacement = Data("replacement".utf8)
        try original.write(to: target)
        let node = try scannedNode(at: target)
        try fileManager.moveItem(at: target, to: moved)
        try replacement.write(to: target)

        let outcome = try await remove(node, at: target) { _ in [] }

        guard case .unchanged(.mismatch) = outcome else {
            Issue.record("Deletion must reject the replacement and report a changed identity.")
            return
        }
        #expect(try Data(contentsOf: target) == replacement)
        #expect(try Data(contentsOf: moved) == original)
    }

    @Test
    func leavesItemWithOnlyUnboundResourceIdentity() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: root) }
        let target = root.appending(path: "selected")
        let contents = Data("original".utf8)
        try contents.write(to: target)
        let values = try target.resourceValues(forKeys: [.fileResourceIdentifierKey, .creationDateKey])
        let identifier = try #require(values.fileResourceIdentifier as? Data)
        let birthTime = try #require(values.creationDate)
        let node = makeTestFileNode(
            id: target.path,
            name: target.lastPathComponent,
            fileIdentity: FileIdentity(resourceIdentifier: identifier, birthTime: birthTime)
        )

        let outcome = try await remove(node, at: target) { _ in [] }

        guard case .unchanged(.missingScannedIdentity) = outcome else {
            Issue.record("Permanent deletion requires scan evidence tied to a native file identity.")
            return
        }
        #expect(try Data(contentsOf: target) == contents)
    }

    @Test
    func leavesOtherHardLinkToSameFile() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: root) }
        let target = root.appending(path: "selected")
        let retained = root.appending(path: "retained")
        let contents = Data("shared".utf8)
        try contents.write(to: target)
        try fileManager.linkItem(at: target, to: retained)

        let outcome = try await remove(scannedNode(at: target), at: target) { _ in [] }

        guard case .removed = outcome else {
            Issue.record("The selected hard link was not removed.")
            return
        }
        #expect(try fileManager.contentsOfDirectory(atPath: root.path) == ["retained"])
        #expect(try Data(contentsOf: retained) == contents)
    }

    @Test(.enabled(if: geteuid() != 0))
    func reportsDiskErrorAndLeavesSurvivingContentsAtOriginalPath() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let fileManager = FileManager.default
        let target = root.appending(path: "selected", directoryHint: .isDirectory)
        let locked = target.appending(path: "locked", directoryHint: .isDirectory)
        let writable = locked.appending(path: "writable", directoryHint: .isDirectory)
        let child = writable.appending(path: "child")
        defer {
            _ = chmod(locked.path, 0o700)
            try? fileManager.removeItem(at: root)
        }
        try fileManager.createDirectory(at: writable, withIntermediateDirectories: true)
        try Data().write(to: child)
        try #require(chmod(locked.path, 0o500) == 0)

        let outcome = try await remove(scannedNode(at: target), at: target) { _ in [] }

        guard case .incomplete(let error) = outcome else {
            Issue.record("The partially removed folder must be reported as incomplete.")
            return
        }
        #expect([EACCES, EPERM].contains { code in
            error.localizedDescription.contains(NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription)
        })
        #expect(fileManager.fileExists(atPath: writable.path))
        #expect(!fileManager.fileExists(atPath: child.path))
        #expect(try fileManager.contentsOfDirectory(atPath: root.path) == ["selected"])
    }

    @Test
    func cancellationBeforeDeletionLeavesItemInPlace() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "selected")
        let contents = Data("original".utf8)
        try contents.write(to: target)
        let node = try scannedNode(at: target)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await remove(node, at: target) { _ in [] }
        }

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: target) == contents)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["selected"])
    }

    @Test
    func cancellationAfterVerificationLeavesFolderIntact() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "selected", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sentinel = folder.appending(path: "sentinel")
        let contents = Data("keep".utf8)
        try contents.write(to: sentinel)
        let node = try scannedNode(at: folder)

        let task = Task {
            try await remove(node, at: folder) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return []
            }
        }

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: sentinel) == contents)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["selected"])
    }

    @Test(arguments: [false, true])
    func leavesMovedFolderIntact(moveParent: Bool) async throws {
        let manager = FileManager.default
        let root = try makeCanonicalTemporaryDirectory()
        defer { try? manager.removeItem(at: root) }
        let parent = root.appending(path: "parent", directoryHint: .isDirectory)
        let selected = parent.appending(path: "selected", directoryHint: .isDirectory)
        let child = selected.appending(path: "child")
        let moved = root.appending(path: "moved", directoryHint: .isDirectory)
        try manager.createDirectory(at: selected, withIntermediateDirectories: true)
        let contents = Data("keep".utf8)
        try contents.write(to: child)
        let node = try scannedNode(at: selected)

        let outcome = try await remove(node, at: selected) { _ in
            let original = moveParent ? parent : selected
            do {
                try FileManager.default.moveItem(at: original, to: moved)
                if moveParent { try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false) }
            } catch { Issue.record(error) }
            return []
        }
        guard case .unchanged(.mismatch) = outcome else {
            Issue.record("A folder that moved after verification should be reported as changed.")
            return
        }
        let survivingFolder = moveParent ? moved.appending(path: "selected") : moved
        #expect(try Data(contentsOf: survivingFolder.appending(path: "child")) == contents)
    }

    @Test
    func deletesDeeplyNestedFolder() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "selected", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        // Exercise paths beyond MAXPATHLEN as well as the usual descriptor limit.
        var directory = open(target.path, O_RDONLY | O_DIRECTORY)
        try #require(directory != -1)
        defer { close(directory) }
        for _ in 0..<256 {
            try #require(mkdirat(directory, "nested", 0o700) == 0)
            let child = openat(directory, "nested", O_RDONLY | O_DIRECTORY)
            try #require(child != -1)
            close(directory)
            directory = child
        }
        // One sibling fits the current path chunk; the longer name needs another.
        for name in ["short", String(repeating: "x", count: Int(NAME_MAX))] {
            let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            try #require(file != -1)
            close(file)
        }

        let outcome = try await remove(scannedNode(at: target), at: target) { _ in [] }

        guard case .removed = outcome else {
            Issue.record("The deeply nested folder was not removed.")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test
    func deletesLongOriginalPathWithCoveredChild() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var parent = root
        while parent.path.utf8.count < 900 { parent.append(path: String(repeating: "p", count: 90)) }
        let target = parent.appending(path: String(repeating: "f", count: 993 - parent.path.utf8.count))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let child = target.appending(path: "covered")
        try Data().write(to: child)
        let childNode = try scannedNode(at: child)

        let outcome = try await remove(scannedNode(at: target), at: target) { matches in
            matches(childNode, "covered") ? [childNode] : []
        }

        guard case .removed(let marks) = outcome else {
            Issue.record("The original folder could be opened but was not removed.")
            return
        }
        #expect(marks.map(\.id) == [childNode.id])
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    enum TreeChange: CaseIterable {
        case added, removed, rewritten, renamed
    }

    @Test(arguments: TreeChange.allCases)
    func inspectionSeesChangesDeepInTheTree(change: TreeChange) throws {
        let root = try makeCanonicalTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let folder = root.appending(path: "selected", directoryHint: .isDirectory)
        let deep = folder.appending(path: "a/b/c", directoryHint: .isDirectory)
        let file = deep.appending(path: "file")
        try manager.createDirectory(at: deep, withIntermediateDirectories: true)
        try manager.createDirectory(at: folder.appending(path: "sibling"), withIntermediateDirectories: false)
        try Data([1]).write(to: file)
        let scannedAt = Date.now
        let confirmed = try PermanentDeletion.inspect(at: folder)
        #expect(confirmed.usesLocalClock)
        #expect(confirmed.changed(since: scannedAt) == false)

        switch change {
        case .added: try Data().write(to: deep.appending(path: "added"))
        case .removed: try manager.removeItem(at: file)
        case .rewritten: try Data([2]).write(to: file)
        case .renamed: try manager.moveItem(at: file, to: deep.appending(path: "renamed"))
        }

        let current = try PermanentDeletion.inspect(at: folder)
        #expect(current.newestChange > confirmed.newestChange)
        #expect(current.changed(since: scannedAt) == true)
    }

    @Test
    func inspectionComparesWithTheEarliestAndLatestDates() throws {
        let root = try makeCanonicalTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let inspection = try PermanentDeletion.inspect(at: root)

        #expect(inspection.changed(since: .distantPast) == true)
        #expect(inspection.changed(since: .distantFuture) == false)
    }

    @Test
    func inspectionIgnoresChangesBehindLinksAndRejectsMissingItems() throws {
        let root = try makeCanonicalTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let folder = root.appending(path: "selected", directoryHint: .isDirectory)
        let outside = root.appending(path: "outside", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: outside)
        let confirmed = try PermanentDeletion.inspect(at: folder)

        try Data().write(to: outside.appending(path: "added"))
        #expect(try PermanentDeletion.inspect(at: folder).newestChange == confirmed.newestChange)

        try manager.removeItem(at: folder)
        #expect(throws: FileActionError.self) { try PermanentDeletion.inspect(at: folder) }
    }

    @Test
    func leavesFolderIntactWhenItChangedAfterConfirmation() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let folder = root.appending(path: "selected", directoryHint: .isDirectory)
        let scanned = folder.appending(path: "nested/scanned")
        let added = folder.appending(path: "nested/added")
        try manager.createDirectory(at: scanned.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: scanned)
        let node = try scannedNode(at: folder)
        let confirmed = try PermanentDeletion.inspect(at: folder)
        try Data([2]).write(to: added)

        let outcome = try await remove(node, at: folder, unchangedAfter: confirmed.newestChange) { _ in [] }

        guard case .changedAfterConfirmation = outcome else {
            Issue.record("A folder that changed after confirmation should be reported as changed.")
            return
        }
        #expect(manager.fileExists(atPath: scanned.path))
        #expect(manager.fileExists(atPath: added.path))
    }

    enum LateAddition: CaseIterable {
        case inSelectedFolder, inNestedFolder
    }

    @Test(arguments: LateAddition.allCases)
    func leavesEntryAddedAfterTheChangeCheckStarted(location: LateAddition) async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let folder = root.appending(path: "selected", directoryHint: .isDirectory)
        let nested = folder.appending(path: "nested", directoryHint: .isDirectory)
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1]).write(to: nested.appending(path: "scanned"))
        let added = (location == .inSelectedFolder ? folder : nested).appending(path: "added")
        let contents = Data("added during deletion".utf8)
        let node = try scannedNode(at: folder)

        // Covered marks are verified after the change check and before removal.
        let outcome = try await remove(node, at: folder) { _ in
            do { try contents.write(to: added) } catch { Issue.record(error) }
            return []
        }

        if case .removed = outcome {
            Issue.record("Deletion must stop at an entry that changed after the confirmation was prepared.")
        }
        #expect(try Data(contentsOf: added) == contents)
    }

    @Test
    func deletesFolderHoldingTwoLinksToOneFile() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let folder = root.appending(path: "selected", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appending(path: "first"))
        try manager.linkItem(at: folder.appending(path: "first"), to: folder.appending(path: "second"))
        let node = try scannedNode(at: folder)

        let outcome = try await remove(node, at: folder) { _ in [] }

        guard case .removed = outcome else {
            Issue.record("Unlinking the first link is Radix's own change, so the second link must still be deleted.")
            return
        }
        #expect(try manager.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    // `rsync -t --inplace` and `cp -p` rewrite a file in place and then restore its modification time.
    @Test(arguments: [false, true])
    func leavesHardLinkWrittenAfterTheBatchRemovedAnotherLink(restoresModificationTime: Bool) async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let first = root.appending(path: "first")
        let folder = root.appending(path: "selected", directoryHint: .isDirectory)
        let second = folder.appending(path: "second")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: first)
        try manager.linkItem(at: first, to: second)
        let firstNode = try scannedNode(at: first)
        let folderNode = try scannedNode(at: folder)
        let firstConfirmed = try PermanentDeletion.inspect(at: first)
        let folderConfirmed = try PermanentDeletion.inspect(at: folder)
        var changeCheck = PermanentDeletion.ChangeCheck()

        let firstOutcome = try await PermanentDeletion.remove(
            firstNode, at: first, unchangedAfter: firstConfirmed.newestChange, changeCheck: &changeCheck
        ) { _ in [] }
        guard case .removed = firstOutcome else {
            Issue.record("The first link was not removed.")
            return
        }
        var original = stat()
        try #require(lstat(second.path, &original) == 0)
        let written = Data("written after the first removal".utf8)
        try written.write(to: second)
        if restoresModificationTime {
            let times = [original.st_atimespec, original.st_mtimespec]
            try #require(utimensat(AT_FDCWD, second.path, times, 0) == 0)
        }
        let secondOutcome = try await PermanentDeletion.remove(
            folderNode, at: folder, unchangedAfter: folderConfirmed.newestChange, changeCheck: &changeCheck
        ) { _ in [] }

        guard case .changedAfterConfirmation = secondOutcome else {
            Issue.record("A write after Radix removed the other link is an outside change.")
            return
        }
        #expect(try Data(contentsOf: second) == written)
    }

    @Test
    func stopsAtHardLinkItCannotLookUpUntilConfirmedAgain() async throws {
        let root = try makeCanonicalTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let first = root.appending(path: "first")
        let outer = root.appending(path: "outer", directoryHint: .isDirectory)
        let folder = outer.appending(path: "selected", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: first)
        try manager.linkItem(at: first, to: folder.appending(path: "second"))
        let firstNode = try scannedNode(at: first)
        let folderNode = try scannedNode(at: folder)
        let firstConfirmed = try PermanentDeletion.inspect(at: first)
        let folderConfirmed = try PermanentDeletion.inspect(at: folder)
        var changeCheck = PermanentDeletion.ChangeCheck()

        // Without search permission on every folder above the other link, the volume can't look the file up.
        try #require(chmod(outer.path, 0) == 0)
        defer { chmod(outer.path, 0o700) }
        let firstOutcome = try await PermanentDeletion.remove(
            firstNode, at: first, unchangedAfter: firstConfirmed.newestChange, changeCheck: &changeCheck
        ) { _ in [] }
        try #require(chmod(outer.path, 0o700) == 0)
        guard case .removed = firstOutcome else {
            Issue.record("The first link was not removed.")
            return
        }
        let stopped = try await PermanentDeletion.remove(
            folderNode, at: folder, unchangedAfter: folderConfirmed.newestChange, changeCheck: &changeCheck
        ) { _ in [] }
        guard case .changedAfterConfirmation = stopped else {
            Issue.record("Without reading the file after the removal, Radix can't tell it from a write.")
            return
        }

        let retried = try await remove(folderNode, at: folder) { _ in [] }

        guard case .removed = retried else {
            Issue.record("A new confirmation covers the earlier removal.")
            return
        }
        #expect(try manager.contentsOfDirectory(atPath: outer.path).isEmpty)
    }

    private func remove(
        _ node: FileNodeRecord,
        at url: URL,
        unchangedAfter limit: PermanentDeletion.StatusTime? = nil,
        verifiedCoveredMarks: PermanentDeletion.VerifyCoveredMarks
    ) async throws -> PermanentDeletion.Outcome {
        let limit = try limit ?? PermanentDeletion.inspect(at: url).newestChange
        var changeCheck = PermanentDeletion.ChangeCheck()
        return try await PermanentDeletion.remove(
            node, at: url, unchangedAfter: limit, changeCheck: &changeCheck, verifiedCoveredMarks: verifiedCoveredMarks
        )
    }

    private func makeCanonicalTemporaryDirectory() throws -> URL {
        let url = try makeTemporaryDirectory()
        let path = try #require(url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    private func scannedNode(at url: URL) throws -> FileNodeRecord {
        var status = stat()
        try #require(lstat(url.path, &status) == 0)
        let identity = FileIdentity(fileSystemStatus: status)
        if status.st_mode & S_IFMT == S_IFDIR {
            return makeTestDirectoryNode(id: url.path, name: url.lastPathComponent, children: [], fileIdentity: identity)
        }
        return makeTestFileNode(
            id: url.path,
            name: url.lastPathComponent,
            fileIdentity: identity,
            isSymbolicLink: status.st_mode & S_IFMT == S_IFLNK
        )
    }
}
