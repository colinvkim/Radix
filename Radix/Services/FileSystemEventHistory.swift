import CoreServices
import Darwin
import Dispatch
import Foundation

nonisolated protocol FileSystemEventHistoryProviding: Sendable {
    /// Captures a boundary before scanning begins. A snapshot built after this
    /// call can safely replay changes after the returned event ID.
    func currentCheckpoint(for targetURL: URL) throws -> ScanIncrementalCheckpoint

    /// Returns events in `(since.eventID, through.eventID]` and any notifications
    /// that invalidate the history regardless of their event ID.
    func history(
        for targetURL: URL,
        since: ScanIncrementalCheckpoint,
        through: ScanIncrementalCheckpoint
    ) async throws -> FileSystemEventHistory
}

nonisolated struct DarwinFileSystemEventHistoryProvider: FileSystemEventHistoryProviding {
    private let latency: CFTimeInterval
    private let historyTimeout: TimeInterval

    init(latency: CFTimeInterval = 0.05, historyTimeout: TimeInterval = 10) {
        self.latency = max(latency, 0)
        self.historyTimeout = max(historyTimeout, 0)
    }

    func currentCheckpoint(for targetURL: URL) throws -> ScanIncrementalCheckpoint {
        let volume = try Self.volumeContext(for: targetURL)
        let eventID = FSEventsGetCurrentEventId()
        guard eventID > 0 else {
            throw FileSystemEventHistoryError.eventIDUnavailable(targetURL.path)
        }
        return ScanIncrementalCheckpoint(
            volumeUUID: volume.uuid,
            eventID: eventID
        )
    }

    func history(
        for targetURL: URL,
        since: ScanIncrementalCheckpoint,
        through: ScanIncrementalCheckpoint
    ) async throws -> FileSystemEventHistory {
        try Task.checkCancellation()
        let volume = try Self.volumeContext(for: targetURL)
        guard since.volumeUUID.caseInsensitiveCompare(volume.uuid) == .orderedSame,
              through.volumeUUID.caseInsensitiveCompare(volume.uuid) == .orderedSame else {
            throw FileSystemEventHistoryError.volumeChanged
        }
        guard through.eventID >= since.eventID else {
            throw FileSystemEventHistoryError.eventIDRolledBack
        }
        guard since.eventID > 0 else {
            throw FileSystemEventHistoryError.invalidCheckpointRange
        }
        guard through.eventID > since.eventID else {
            return FileSystemEventHistory(since: since, through: through, events: [])
        }

        let collector = FSEventHistoryCollector(
            since: since,
            through: through,
            volume: volume
        )
        let paths = [volume.relativeTargetPath] as CFArray
        let createFlags = UInt32(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagFullHistory |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagUseExtendedData
        )
        let lifetime = try FSEventStreamLifetime.start(
            info: collector,
            queue: DispatchQueue(label: "dev.colinkim.radix.fsevents.history")
        ) { context in
            FSEventStreamCreateRelativeToDevice(
                nil,
                radixFSEventHistoryCallback,
                &context,
                volume.deviceID,
                paths,
                since.eventID,
                latency,
                createFlags
            )
        }

        return try await withTaskCancellationHandler {
            defer { lifetime.stop() }
            return try await collector.value(timeout: historyTimeout)
        } onCancel: {
            collector.cancel()
            lifetime.stop()
        }
    }

    struct VolumeContext: Sendable {
        let deviceID: dev_t
        let uuid: String
        let rootPath: String
        let relativeTargetPath: String
        let scanTargetPath: String
        /// A scan of `/` shows two volumes as one. The system volume is read-only, so
        /// its history is that of the Data volume, seen through the firmlinks.
        var showsDataVolumeThroughFirmlinks = false

        /// `nil` when the scan never reaches the path.
        func scanPath(for relativePath: String) -> String? {
            if showsDataVolumeThroughFirmlinks {
                return TrashSafetyPolicy.startupVolumePath(forDataVolumePath: relativePath)
            }
            let suffix: String
            if relativePath == relativeTargetPath {
                return scanTargetPath
            } else if relativeTargetPath.isEmpty {
                suffix = relativePath
            } else if relativePath.hasPrefix(relativeTargetPath + "/") {
                suffix = String(relativePath.dropFirst(relativeTargetPath.count + 1))
            } else {
                if relativePath.isEmpty { return rootPath }
                return rootPath == "/" ? "/" + relativePath : rootPath + "/" + relativePath
            }
            return scanTargetPath == "/" ? "/" + suffix : scanTargetPath + "/" + suffix
        }

        /// The path to report a change at. An event outside the scan still matters if it
        /// covers a part of the scan, or names a file that can have another path in it.
        func eventPath(for relativePath: String, flags: FileSystemEventFlags) -> String? {
            if let path = scanPath(for: relativePath) { return path }
            if flags.invalidatesHistory || (flags.contains(.mustScanSubdirectories)
                && TrashSafetyPolicy.containsFirmlinkTarget(dataVolumePath: relativePath)) {
                return scanTargetPath
            }
            return flags.concernsLinkedFile ? rootPath + "/" + relativePath : nil
        }
    }

    static func volumeContext(for targetURL: URL) throws -> VolumeContext {
        let targetPath = targetURL.path
        if targetPath == "/",
           let data = try? volumeContext(for: URL(filePath: "/System/Volumes/Data", directoryHint: .isDirectory)),
           data.relativeTargetPath.isEmpty {
            return VolumeContext(
                deviceID: data.deviceID,
                uuid: data.uuid,
                rootPath: data.rootPath,
                relativeTargetPath: "",
                scanTargetPath: targetPath,
                showsDataVolumeThroughFirmlinks: true
            )
        }
        let descriptor = targetURL.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else {
            if errno == ENOTDIR {
                throw FileSystemEventHistoryError.targetIsNotDirectory(targetPath)
            }
            throw FileSystemEventHistoryError.targetUnavailable(targetPath)
        }
        defer { close(descriptor) }

        var targetStat = stat()
        var fileSystemStats = statfs()
        guard fstat(descriptor, &targetStat) == 0,
              fstatfs(descriptor, &fileSystemStats) == 0 else {
            throw FileSystemEventHistoryError.targetUnavailable(targetPath)
        }
        guard fileSystemStats.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw FileSystemEventHistoryError.nonLocalVolume(targetPath)
        }

        let physicalTargetPath = try physicalPath(for: descriptor, targetPath: targetPath)
        let mountPath = withUnsafeBytes(of: fileSystemStats.f_mntonname) { bytes in
            String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
        }
        let mountDescriptor = mountPath.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard mountDescriptor >= 0 else {
            throw FileSystemEventHistoryError.targetUnavailable(targetPath)
        }
        defer { close(mountDescriptor) }
        var mountStat = stat()
        guard fstat(mountDescriptor, &mountStat) == 0,
              mountStat.st_dev == targetStat.st_dev else {
            throw FileSystemEventHistoryError.targetUnavailable(targetPath)
        }
        let rootPath = try physicalPath(for: mountDescriptor, targetPath: targetPath)
        let relativeTargetPath: String
        if physicalTargetPath == rootPath {
            relativeTargetPath = ""
        } else {
            let prefix = rootPath == "/" ? "/" : rootPath + "/"
            guard physicalTargetPath.hasPrefix(prefix) else {
                throw FileSystemEventHistoryError.targetUnavailable(targetPath)
            }
            relativeTargetPath = String(physicalTargetPath.dropFirst(prefix.count))
        }

        guard let volumeUUID = FSEventsCopyUUIDForDevice(targetStat.st_dev),
              let volumeUUIDString = CFUUIDCreateString(nil, volumeUUID) as String? else {
            throw FileSystemEventHistoryError.volumeUUIDUnavailable(targetPath)
        }
        return VolumeContext(
            deviceID: targetStat.st_dev,
            uuid: volumeUUIDString,
            rootPath: rootPath,
            relativeTargetPath: relativeTargetPath,
            scanTargetPath: targetPath
        )
    }

    private static func physicalPath(for descriptor: Int32, targetPath: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH_NOFIRMLINK, &buffer) == 0 else {
            throw FileSystemEventHistoryError.targetUnavailable(targetPath)
        }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}

private nonisolated let radixFSEventHistoryCallback: FSEventStreamCallback = {
    _, callbackInfo, eventCount, eventPaths, eventFlags, eventIDs in
    guard let callbackInfo else { return }
    let collector = Unmanaged<FSEventHistoryCollector>
        .fromOpaque(callbackInfo)
        .takeUnretainedValue()
    let items = Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue()
    collector.receive(eventCount: eventCount, rawFlags: eventFlags, eventIDs: eventIDs) { index in
        let item = items[index] as? [String: Any]
        // Bridged paths with anything but ASCII don't store UTF-8, which the paths of a tree do.
        var path = item?[kFSEventStreamEventExtendedDataPathKey as String] as? String ?? ""
        path.makeContiguousUTF8()
        return (
            path,
            (item?[kFSEventStreamEventExtendedFileIDKey as String] as? NSNumber)?.uint64Value
        )
    }
}

nonisolated final class FSEventHistoryCollector: @unchecked Sendable {
    struct TimeoutError: Error {}

    private let lock = NSLock()
    private let since: ScanIncrementalCheckpoint
    private let through: ScanIncrementalCheckpoint
    private let volume: DarwinFileSystemEventHistoryProvider.VolumeContext
    private var events: [FileSystemEventRecord] = []
    private var continuation: CheckedContinuation<FileSystemEventHistory, Error>?
    private var completion: Result<FileSystemEventHistory, Error>?

    init(
        since: ScanIncrementalCheckpoint,
        through: ScanIncrementalCheckpoint,
        volume: DarwinFileSystemEventHistoryProvider.VolumeContext
    ) {
        self.since = since
        self.through = through
        self.volume = volume
    }

    func value(timeout: TimeInterval) async throws -> FileSystemEventHistory {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { [self] in
            finish(.failure(TimeoutError()))
        }
        timer.schedule(deadline: .now() + timeout)
        timer.resume()
        defer { timer.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let completion {
                lock.unlock()
                continuation.resume(with: completion)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func receive(
        eventCount: Int,
        rawFlags: UnsafePointer<FSEventStreamEventFlags>,
        eventIDs: UnsafePointer<FSEventStreamEventId>,
        item: (Int) -> (relativePath: String, fileID: UInt64?)
    ) {
        var sawHistoryDone = false
        var received: [FileSystemEventRecord] = []
        received.reserveCapacity(eventCount)

        for index in 0..<eventCount {
            let rawFlag = rawFlags[index]
            if rawFlag & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                sawHistoryDone = true
                continue
            }

            let eventID = eventIDs[index]
            let mappedFlags = FileSystemEventFlags(fseventRawValue: rawFlag)
            guard mappedFlags.invalidatesHistory ||
                    (eventID > since.eventID && eventID <= through.eventID) else {
                continue
            }

            let (relativePath, fileID) = item(index)
            guard let path = volume.eventPath(for: relativePath, flags: mappedFlags) else { continue }
            received.append(FileSystemEventRecord(
                path: path,
                eventID: eventID,
                flags: mappedFlags,
                fileID: fileID
            ))
        }

        lock.lock()
        guard completion == nil else {
            lock.unlock()
            return
        }
        events.append(contentsOf: received)
        let history = sawHistoryDone
            ? FileSystemEventHistory(since: since, through: through, events: events)
            : nil
        lock.unlock()

        if let history {
            finish(.success(history))
        }
    }

    private func finish(_ result: Result<FileSystemEventHistory, Error>) {
        lock.lock()
        guard completion == nil else {
            lock.unlock()
            return
        }
        completion = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

nonisolated extension FileSystemEventFlags {
    init(fseventRawValue rawValue: FSEventStreamEventFlags) {
        var mappedFlags: FileSystemEventFlags = []
        func copy(_ source: Int, to destination: FileSystemEventFlags) {
            if rawValue & UInt32(source) != 0 {
                mappedFlags.insert(destination)
            }
        }

        copy(kFSEventStreamEventFlagMustScanSubDirs, to: .mustScanSubdirectories)
        copy(kFSEventStreamEventFlagUserDropped, to: .userDropped)
        copy(kFSEventStreamEventFlagKernelDropped, to: .kernelDropped)
        copy(kFSEventStreamEventFlagEventIdsWrapped, to: .eventIDsWrapped)
        copy(kFSEventStreamEventFlagRootChanged, to: .rootChanged)
        copy(kFSEventStreamEventFlagMount, to: .volumeMounted)
        copy(kFSEventStreamEventFlagUnmount, to: .volumeUnmounted)
        copy(kFSEventStreamEventFlagItemCreated, to: .itemCreated)
        copy(kFSEventStreamEventFlagItemRemoved, to: .itemRemoved)
        copy(kFSEventStreamEventFlagItemRenamed, to: .itemRenamed)
        copy(kFSEventStreamEventFlagItemModified, to: .itemModified)
        copy(kFSEventStreamEventFlagItemInodeMetaMod, to: .itemMetadataModified)
        copy(kFSEventStreamEventFlagItemFinderInfoMod, to: .itemMetadataModified)
        copy(kFSEventStreamEventFlagItemChangeOwner, to: .itemMetadataModified)
        copy(kFSEventStreamEventFlagItemXattrMod, to: .itemMetadataModified)
        copy(kFSEventStreamEventFlagItemIsFile, to: .itemIsFile)
        copy(kFSEventStreamEventFlagItemIsDir, to: .itemIsDirectory)
        copy(kFSEventStreamEventFlagItemIsSymlink, to: .itemIsSymbolicLink)
        copy(kFSEventStreamEventFlagItemIsHardlink, to: .itemIsHardLink)
        copy(kFSEventStreamEventFlagItemIsLastHardlink, to: .itemIsLastHardLink)
        copy(kFSEventStreamEventFlagItemCloned, to: .itemCloned)
        self = mappedFlags
    }
}

nonisolated final class FSEventStreamLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private let queue: DispatchQueue

    private init(stream: FSEventStreamRef, queue: DispatchQueue) {
        self.stream = stream
        self.queue = queue
    }

    static func start(
        info: AnyObject,
        queue: DispatchQueue,
        create: (inout FSEventStreamContext) -> FSEventStreamRef?
    ) throws -> FSEventStreamLifetime {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(info).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<AnyObject>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<AnyObject>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        guard let stream = create(&context) else {
            throw FileSystemEventHistoryError.streamCreationFailed
        }
        let lifetime = FSEventStreamLifetime(stream: stream, queue: queue)
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            lifetime.stop()
            throw FileSystemEventHistoryError.streamStartFailed
        }
        return lifetime
    }

    deinit {
        stop()
    }

    func stop() {
        lock.lock()
        guard let stream else {
            lock.unlock()
            return
        }
        self.stream = nil
        lock.unlock()

        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
