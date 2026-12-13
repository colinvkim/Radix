import Darwin
import Foundation

nonisolated final class ScanDirectoryDescriptorPool: @unchecked Sendable {
    struct SystemCalls: @unchecked Sendable {
        let openRoot: @Sendable (URL) -> (descriptor: Int32, errorCode: Int32)
        let openChild: @Sendable (
            Int32,
            BulkDirectoryEnumerator.NativeName
        ) -> (descriptor: Int32, errorCode: Int32)
        let fileIdentity: @Sendable (Int32) -> (identity: FileIdentity?, errorCode: Int32)
        let close: @Sendable (Int32) -> Void

        static let live = SystemCalls(
            openRoot: { url in
                let descriptor = url.withUnsafeFileSystemRepresentation { path in
                    path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) } ?? -1
                }
                return (descriptor, descriptor >= 0 ? 0 : errno)
            },
            openChild: { parentDescriptor, name in
                name.withUnsafeFileSystemRepresentation { pointer in
                    let descriptor = Darwin.openat(
                        parentDescriptor,
                        pointer,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH
                    )
                    return (descriptor, descriptor >= 0 ? 0 : errno)
                }
            },
            fileIdentity: { descriptor in
                var status = stat()
                guard fstat(descriptor, &status) == 0 else {
                    return (nil, errno)
                }
                return (
                    FileIdentity(fileSystemStatus: status),
                    0
                )
            },
            close: { descriptor in
                _ = Darwin.close(descriptor)
            }
        )
    }

    enum OpenOutcome: Sendable {
        case lease(Lease)
        case fallback
    }

    final class Lease: @unchecked Sendable {
        private let lock = UnsafeMutablePointer<pthread_rwlock_t>.allocate(capacity: 1)
        private var pool: ScanDirectoryDescriptorPool?
        private var descriptor: Int32

        fileprivate init(pool: ScanDirectoryDescriptorPool, descriptor: Int32) {
            lock.initialize(to: pthread_rwlock_t())
            Self.checkLock(pthread_rwlock_init(lock, nil))
            self.pool = pool
            self.descriptor = descriptor
        }

        deinit {
            close()
            Self.checkLock(pthread_rwlock_destroy(lock))
            lock.deinitialize(count: 1)
            lock.deallocate()
        }

        private static func checkLock(_ result: Int32) {
            precondition(result == 0, "Directory lease lock failed with error \(result)")
        }

        var isOpen: Bool {
            Self.checkLock(pthread_rwlock_wrlock(lock))
            defer { Self.checkLock(pthread_rwlock_unlock(lock)) }
            return descriptor >= 0
        }

        fileprivate func openChild(
            named name: BulkDirectoryEnumerator.NativeName,
            using systemCalls: SystemCalls
        ) -> (descriptor: Int32, errorCode: Int32)? {
            Self.checkLock(pthread_rwlock_rdlock(lock))
            defer { Self.checkLock(pthread_rwlock_unlock(lock)) }
            guard descriptor >= 0 else { return nil }
            return systemCalls.openChild(descriptor, name)
        }

        func withDescriptor<Result>(_ body: (Int32) throws -> Result) rethrows -> Result? {
            Self.checkLock(pthread_rwlock_wrlock(lock))
            defer { Self.checkLock(pthread_rwlock_unlock(lock)) }
            guard descriptor >= 0 else { return nil }
            return try body(descriptor)
        }

        func close() {
            Self.checkLock(pthread_rwlock_wrlock(lock))
            guard descriptor >= 0 else {
                Self.checkLock(pthread_rwlock_unlock(lock))
                return
            }
            let descriptorToClose = descriptor
            descriptor = -1
            let pool = pool
            self.pool = nil
            Self.checkLock(pthread_rwlock_unlock(lock))
            pool?.release(descriptorToClose, lease: self)
        }
    }

    private final class WeakLease {
        weak var value: Lease?

        init(_ value: Lease) {
            self.value = value
        }
    }

    private let lock = NSLock()
    private let maxOpenDescriptorCount: Int
    private let systemCalls: SystemCalls
    private var currentOpenDescriptorCount = 0
    private var isInvalidated = false
    private var activeLeases: [ObjectIdentifier: WeakLease] = [:]

    init(maxOpenDescriptorCount: Int = 128, systemCalls: SystemCalls = .live) {
        self.maxOpenDescriptorCount = max(1, maxOpenDescriptorCount)
        self.systemCalls = systemCalls
    }

    deinit {
        invalidate()
    }

    func openRoot(
        at url: URL,
        expectedIdentity: FileIdentity? = nil,
        cancellationCheck: CancellationCheck = {}
    ) throws -> OpenOutcome {
        try cancellationCheck()
        guard reserveDescriptor() else { return .fallback }
        var result = systemCalls.openRoot(url)
        if result.descriptor < 0,
           Self.isFallbackError(result.errorCode),
           evictOneLease(excluding: nil) {
            result = systemCalls.openRoot(url)
        }
        guard result.descriptor >= 0 else {
            releaseReservation()
            if Self.isFallbackError(result.errorCode) {
                return .fallback
            }
            throw Self.posixError(result.errorCode, url: url)
        }
        try verifyIdentity(expectedIdentity, descriptor: result.descriptor, url: url)
        do {
            try cancellationCheck()
        } catch {
            systemCalls.close(result.descriptor)
            releaseReservation()
            throw error
        }
        guard let lease = register(descriptor: result.descriptor) else {
            systemCalls.close(result.descriptor)
            releaseReservation()
            throw CancellationError()
        }
        return .lease(lease)
    }

    func openChild(
        named name: BulkDirectoryEnumerator.NativeName,
        at childURL: URL,
        relativeTo parent: Lease,
        expectedIdentity: FileIdentity? = nil,
        cancellationCheck: CancellationCheck = {}
    ) throws -> OpenOutcome {
        try cancellationCheck()
        guard reserveDescriptor() else { return .fallback }
        guard var result = parent.openChild(named: name, using: systemCalls) else {
            releaseReservation()
            return .fallback
        }
        if result.descriptor < 0,
           Self.isFallbackError(result.errorCode),
           evictOneLease(excluding: parent),
           let retriedResult = parent.openChild(named: name, using: systemCalls) {
            result = retriedResult
        }
        guard result.descriptor >= 0 else {
            releaseReservation()
            if Self.isFallbackError(result.errorCode) {
                return .fallback
            }
            throw Self.posixError(result.errorCode, url: childURL)
        }
        try verifyIdentity(expectedIdentity, descriptor: result.descriptor, url: childURL)
        do {
            try cancellationCheck()
        } catch {
            systemCalls.close(result.descriptor)
            releaseReservation()
            throw error
        }
        guard let lease = register(descriptor: result.descriptor) else {
            systemCalls.close(result.descriptor)
            releaseReservation()
            throw CancellationError()
        }
        return .lease(lease)
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        let leases = activeLeases.values.compactMap(\.value)
        lock.unlock()
        leases.forEach { $0.close() }
    }

    private func reserveDescriptor() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isInvalidated, currentOpenDescriptorCount < maxOpenDescriptorCount else {
            return false
        }
        currentOpenDescriptorCount += 1
        return true
    }

    private func register(descriptor: Int32) -> Lease? {
        lock.lock()
        defer { lock.unlock() }
        guard !isInvalidated else { return nil }
        let lease = Lease(pool: self, descriptor: descriptor)
        activeLeases[ObjectIdentifier(lease)] = WeakLease(lease)
        return lease
    }

    private func release(_ descriptor: Int32, lease: Lease) {
        systemCalls.close(descriptor)
        lock.lock()
        activeLeases.removeValue(forKey: ObjectIdentifier(lease))
        currentOpenDescriptorCount = max(currentOpenDescriptorCount - 1, 0)
        lock.unlock()
    }

    private func releaseReservation() {
        lock.lock()
        currentOpenDescriptorCount = max(currentOpenDescriptorCount - 1, 0)
        lock.unlock()
    }

    private func evictOneLease(excluding excludedLease: Lease?) -> Bool {
        lock.lock()
        let leases = activeLeases.values.compactMap(\.value)
        lock.unlock()
        guard let candidate = leases.first(where: { $0 !== excludedLease }) else { return false }
        candidate.close()
        return true
    }

    private func verifyIdentity(
        _ expectedIdentity: FileIdentity?,
        descriptor: Int32,
        url: URL
    ) throws {
        guard let expectedIdentity, expectedIdentity.isFileSystemIdentity else { return }
        let actual = systemCalls.fileIdentity(descriptor)
        guard actual.errorCode == 0, actual.identity == expectedIdentity else {
            systemCalls.close(descriptor)
            releaseReservation()
            let errorCode = actual.errorCode == 0 ? ESTALE : actual.errorCode
            throw Self.posixError(errorCode, url: url)
        }
    }

    private static func isFallbackError(_ errorCode: Int32) -> Bool {
        errorCode == EMFILE || errorCode == ENFILE
    }

    private static func posixError(_ code: Int32, url: URL) -> Error {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSURLErrorKey: url]
        )
    }
}
