import Darwin
import Foundation
import Testing

@testable import RadixCore

struct ScanDirectoryDescriptorPoolTests {
    enum ExclusiveOperation: CaseIterable, Sendable {
        case enumerate, close
    }

    @Test(arguments: ExclusiveOperation.allCases)
    func testSiblingOpensOverlapAndExcludeOtherOperations(_ operation: ExclusiveOperation) throws {
        let tracker = DescriptorTracker()
        let calls = tracker.systemCalls
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let pool = ScanDirectoryDescriptorPool(
            systemCalls: .init(
                openRoot: calls.openRoot,
                openChild: { descriptor, name in
                    entered.signal()
                    guard resume.wait(timeout: .now() + 10) == .success else { return (-1, ETIMEDOUT) }
                    return calls.openChild(descriptor, name)
                },
                fileIdentity: calls.fileIdentity,
                close: calls.close
            )
        )
        let root = URL(filePath: "/virtual/root", directoryHint: .isDirectory)
        let parent = try lease(from: pool.openRoot(at: root))
        for child in ["First", "Second"] {
            let name = try #require(BulkDirectoryEnumerator.NativeName(fileSystemBytes: Array(child.utf8)))
            Thread.detachNewThread {
                defer { finished.signal() }
                do {
                    let result = try pool.openChild(named: name, at: root.appending(path: child), relativeTo: parent)
                    if case .lease(let lease) = result { lease.close() }
                } catch {
                    Issue.record(error)
                }
            }
        }

        #expect(entered.wait(timeout: .now() + 2) == .success)
        #expect(entered.wait(timeout: .now() + 2) == .success)
        let started = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            started.signal()
            switch operation {
            case .enumerate:
                _ = parent.withDescriptor { _ in completed.signal() }
            case .close:
                parent.close()
                completed.signal()
            }
        }
        #expect(started.wait(timeout: .now() + 2) == .success)
        resume.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(completed.wait(timeout: .now() + 0.05) == .timedOut)
        resume.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        #expect(completed.wait(timeout: .now() + 2) == .success)
        #expect(parent.isOpen == (operation == .enumerate))
        parent.close()
        #expect(tracker.closeCallCount == 3)
        #expect(tracker.openDescriptorCount == 0)
    }

    @Test
    func testOpenChildRefusesDirectoryReplacedBySymlink() throws {
        let rootURL = try makeTemporaryDirectory()
        let outsideURL = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: rootURL)
            try? FileManager.default.removeItem(at: outsideURL)
        }
        let childURL = rootURL.appending(path: "Child", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: childURL, withIntermediateDirectories: true)

        let pool = ScanDirectoryDescriptorPool(maxOpenDescriptorCount: 2)
        let rootLease = try lease(from: pool.openRoot(at: rootURL))
        try FileManager.default.removeItem(at: childURL)
        try FileManager.default.createSymbolicLink(at: childURL, withDestinationURL: outsideURL)
        let name = try #require(BulkDirectoryEnumerator.NativeName(fileSystemBytes: Array("Child".utf8)))

        #expect { try pool.openChild(named: name, at: childURL, relativeTo: rootLease) } throws: { error in
            let code = (error as NSError).code
            #expect(code == Int(ELOOP) || code == Int(ENOTDIR), "Unexpected error: \(error)")
            return true
        }
        try FileManager.default.removeItem(at: childURL)
        try FileManager.default.createDirectory(at: childURL, withIntermediateDirectories: false)
        let childLease = try lease(from: pool.openChild(named: name, at: childURL, relativeTo: rootLease))
        childLease.close()
        rootLease.close()
        #expect(try fixtureDescriptorCount(at: rootURL) == 0)
    }

    @Test
    func testOpenChildRejectsIdentityChangedAfterEnumeration() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let childURL = rootURL.appending(path: "Child", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: childURL, withIntermediateDirectories: true)

        let pool = ScanDirectoryDescriptorPool(maxOpenDescriptorCount: 2)
        let rootLease = try lease(from: pool.openRoot(at: rootURL))
        let name = try #require(BulkDirectoryEnumerator.NativeName(fileSystemBytes: Array("Child".utf8)))

        #expect {
            try pool.openChild(
                named: name,
                at: childURL,
                relativeTo: rootLease,
                expectedIdentity: FileIdentity(device: 0, inode: 0)
            )
        } throws: { error in
            #expect((error as NSError).code == Int(ESTALE))
            return true
        }
        #expect(try fixtureDescriptorCount(at: childURL) == 0)
        let childLease = try lease(from: pool.openChild(named: name, at: childURL, relativeTo: rootLease))
        childLease.close()
        rootLease.close()
        #expect(try fixtureDescriptorCount(at: rootURL) == 0)
    }

    @Test
    func testEMFILEEvictsAnotherLeaseAndRetriesOnce() throws {
        let tracker = DescriptorTracker()
        let pool = ScanDirectoryDescriptorPool(
            maxOpenDescriptorCount: 4,
            systemCalls: tracker.systemCalls
        )
        let rootURL = URL(filePath: "/virtual/root", directoryHint: .isDirectory)
        let childName = try #require(BulkDirectoryEnumerator.NativeName(fileSystemBytes: Array("Child".utf8)))
        let rootLease = try lease(from: pool.openRoot(at: rootURL))
        let disposableLease = try lease(
            from: pool.openChild(
                named: childName,
                at: rootURL.appending(path: "Disposable", directoryHint: .isDirectory),
                relativeTo: rootLease
            ))
        tracker.failNextChildOpenWithEMFILE()

        let retriedLease = try lease(
            from: pool.openChild(
                named: childName,
                at: rootURL.appending(path: "Retried", directoryHint: .isDirectory),
                relativeTo: rootLease
            ))

        #expect(!(disposableLease.isOpen))
        #expect(retriedLease.isOpen)
        #expect(tracker.openDescriptorCount == 2)
        retriedLease.close()
        rootLease.close()
        #expect(tracker.openDescriptorCount == 0)
    }

    @Test
    func testEvictionSurvivesLeasesReleasedOnOtherThreads() async throws {
        let tracker = DescriptorTracker()
        let underlying = tracker.systemCalls
        let exhaustedURL = URL(filePath: "/virtual/exhausted", directoryHint: .isDirectory)
        let pool = ScanDirectoryDescriptorPool(
            maxOpenDescriptorCount: 1_024,
            systemCalls: ScanDirectoryDescriptorPool.SystemCalls(
                openRoot: { url in url == exhaustedURL ? (-1, EMFILE) : underlying.openRoot(url) },
                openChild: underlying.openChild,
                fileIdentity: underlying.fileIdentity,
                close: underlying.close
            )
        )
        let leaseURL = URL(filePath: "/virtual/lease", directoryHint: .isDirectory)
        // Dropping leases in batches lets a drop land while eviction holds a snapshot.
        // Dedicated threads keep a deadlock, or a busy shared pool, from stalling other tests.
        let leaseHolders = (0..<4).map { _ in
            Thread {
                let deadline = Date.now.addingTimeInterval(1)
                while Date.now < deadline {
                    _ = (0..<64).map { _ in try? pool.openRoot(at: leaseURL) }
                }
            }
        }
        // The evictor runs until every holder finishes, so the two overlap even when threads start late.
        let evictor = Thread {
            while !leaseHolders.allSatisfy(\.isFinished) {
                _ = try? pool.openRoot(at: exhaustedURL)
            }
        }
        let workers = [evictor] + leaseHolders
        workers.forEach { $0.start() }

        try await waitUntil("lease eviction workers to finish") {
            workers.allSatisfy(\.isFinished)
        }
        #expect(tracker.openDescriptorCount == 0)
    }

    @Test
    func testLowBudgetFallsBackWithoutExceedingPeakAndRecoversAfterClose() throws {
        let tracker = DescriptorTracker()
        let pool = ScanDirectoryDescriptorPool(
            maxOpenDescriptorCount: 2,
            systemCalls: tracker.systemCalls
        )
        let rootURL = URL(filePath: "/virtual/root", directoryHint: .isDirectory)
        let childURL = rootURL.appending(path: "Child", directoryHint: .isDirectory)
        let childName = try #require(BulkDirectoryEnumerator.NativeName(fileSystemBytes: Array("Child".utf8)))
        let rootLease = try lease(from: pool.openRoot(at: rootURL))
        let firstChildLease = try lease(
            from: pool.openChild(
                named: childName,
                at: childURL,
                relativeTo: rootLease
            ))

        guard
            case .fallback = try pool.openChild(
                named: childName,
                at: childURL,
                relativeTo: rootLease
            )
        else {
            Issue.record("Expected descriptor-budget fallback")
            return
        }
        #expect(tracker.openDescriptorCount == 2)

        firstChildLease.close()
        let replacementLease = try lease(
            from: pool.openChild(
                named: childName,
                at: childURL,
                relativeTo: rootLease
            ))
        #expect(tracker.openDescriptorCount == 2)

        replacementLease.close()
        rootLease.close()
        #expect(tracker.openDescriptorCount == 0)
    }

    @Test
    func testCancellationClosesEveryActiveLeaseAndRejectsNewOpens() throws {
        let tracker = DescriptorTracker()
        let pool = ScanDirectoryDescriptorPool(
            maxOpenDescriptorCount: 4,
            systemCalls: tracker.systemCalls
        )
        let rootURL = URL(filePath: "/virtual/root", directoryHint: .isDirectory)
        let childName = try #require(BulkDirectoryEnumerator.NativeName(fileSystemBytes: Array("Child".utf8)))
        let rootLease = try lease(from: pool.openRoot(at: rootURL))
        let childLease = try lease(
            from: pool.openChild(
                named: childName,
                at: rootURL.appending(path: "Child", directoryHint: .isDirectory),
                relativeTo: rootLease
            ))

        pool.invalidate()

        #expect(!(rootLease.isOpen))
        #expect(!(childLease.isOpen))
        #expect(tracker.openDescriptorCount == 0)
        guard case .fallback = try pool.openRoot(at: rootURL) else {
            Issue.record("An invalidated pool must reject new opens")
            return
        }
    }

    @Test
    func testCancellationDuringOpenClosesInFlightDescriptor() throws {
        let tracker = DescriptorTracker()
        let cancellation = TestTaskCancellation()
        let underlying = tracker.systemCalls
        let pool = ScanDirectoryDescriptorPool(
            maxOpenDescriptorCount: 1,
            systemCalls: ScanDirectoryDescriptorPool.SystemCalls(
                openRoot: { url in
                    let result = underlying.openRoot(url)
                    #expect(tracker.openDescriptorCount == 1)
                    // Cancel after the syscall succeeds, before the pool registers its lease.
                    cancellation.cancel()
                    return result
                },
                openChild: underlying.openChild,
                fileIdentity: underlying.fileIdentity,
                close: underlying.close
            )
        )
        cancellation.install { pool.invalidate() }

        #expect(throws: CancellationError.self) {
            try pool.openRoot(at: URL(filePath: "/virtual/root", directoryHint: .isDirectory))
        }
        #expect(tracker.openDescriptorCount == 0)
        #expect(tracker.closeCallCount == 1, "The in-flight descriptor must be closed exactly once")
    }

    private func lease(
        from outcome: ScanDirectoryDescriptorPool.OpenOutcome,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> ScanDirectoryDescriptorPool.Lease {
        guard case .lease(let lease) = outcome else {
            Issue.record("Expected descriptor lease", sourceLocation: sourceLocation)
            throw NSError(domain: "ScanDirectoryDescriptorPoolTests", code: 1)
        }
        return lease
    }

}

private final class DescriptorTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var nextDescriptor: Int32 = 200
    private var openDescriptors: Set<Int32> = []
    private var closeCalls = 0
    private var shouldFailNextChildOpen = false

    var systemCalls: ScanDirectoryDescriptorPool.SystemCalls {
        ScanDirectoryDescriptorPool.SystemCalls(
            openRoot: { [weak self] _ in
                guard let self else { return (-1, EBADF) }
                return (self.open(), 0)
            },
            openChild: { [weak self] _, _ in
                guard let self else { return (-1, EBADF) }
                return self.openChild()
            },
            fileIdentity: { _ in (nil, 0) },
            close: { [weak self] descriptor in
                self?.close(descriptor)
            }
        )
    }

    var openDescriptorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return openDescriptors.count
    }

    var closeCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return closeCalls
    }

    func failNextChildOpenWithEMFILE() {
        lock.lock()
        shouldFailNextChildOpen = true
        lock.unlock()
    }

    private func openChild() -> (descriptor: Int32, errorCode: Int32) {
        lock.lock()
        defer { lock.unlock() }
        if shouldFailNextChildOpen {
            shouldFailNextChildOpen = false
            return (-1, EMFILE)
        }
        let descriptor = nextDescriptor
        nextDescriptor += 1
        openDescriptors.insert(descriptor)
        return (descriptor, 0)
    }

    private func open() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let descriptor = nextDescriptor
        nextDescriptor += 1
        openDescriptors.insert(descriptor)
        return descriptor
    }

    private func close(_ descriptor: Int32) {
        lock.lock()
        openDescriptors.remove(descriptor)
        closeCalls += 1
        lock.unlock()
    }
}
