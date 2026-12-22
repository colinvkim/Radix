import Foundation
import Testing

@testable import RadixCore

struct ScanVolumeBoundaryPolicyTests {
    private let systemVolumeDevice: UInt64 = 0x0100_0001
    private let dataVolumeDevice: UInt64 = 0x0100_0005
    private let externalVolumeDevice: UInt64 = 0x0200_0002
    private let diskImageDevice: UInt64 = 0x0300_0004
    private let virtualMemoryVolumeDevice: UInt64 = 0x0100_0004

    private func makeDefaultMounts() -> [ScanEngine.ScanMountedFileSystem] {
        [
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/",
                deviceName: "/dev/disk1s1s1",
                fileSystemType: "apfs",
                deviceID: systemVolumeDevice
            ),
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/System/Volumes/Data",
                deviceName: "/dev/disk1s5",
                fileSystemType: "apfs",
                deviceID: dataVolumeDevice
            ),
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/System/Volumes/VM",
                deviceName: "/dev/disk1s4",
                fileSystemType: "apfs",
                deviceID: virtualMemoryVolumeDevice
            ),
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/Volumes/External",
                deviceName: "/dev/disk2s2",
                fileSystemType: "apfs",
                deviceID: externalVolumeDevice
            ),
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/home",
                deviceName: "map auto_home",
                fileSystemType: "autofs"
            ),
        ]
    }

    @Test
    func testFirmlinkedSameContainerMountsRemainTraversable() {
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/",
            rootDeviceID: systemVolumeDevice,
            mountedFileSystems: makeDefaultMounts()
        )

        #expect(!(policy.shouldStopDescent(childDeviceID: dataVolumeDevice, isMountPoint: false)))
        #expect(!(policy.shouldStopDescent(childDeviceID: virtualMemoryVolumeDevice, isMountPoint: false)))
    }

    @Test
    func testReportedMountPointStopsDescentWithinTheContainer() {
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/System",
            rootDeviceID: systemVolumeDevice,
            mountedFileSystems: makeDefaultMounts()
        )

        #expect(policy.shouldStopDescent(childDeviceID: systemVolumeDevice, isMountPoint: true))
        #expect(policy.shouldStopDescent(childDeviceID: virtualMemoryVolumeDevice, isMountPoint: true))
        #expect(
            !(ScanEngine.ScanVolumeBoundaryPolicy.unrestricted.shouldStopDescent(
                childDeviceID: systemVolumeDevice,
                isMountPoint: true
            )))
    }

    @Test
    func testStartupVolumeBulkEntriesRemainTraversable() throws {
        let mounts = ScanEngine.defaultMountedFileSystems()
        guard mounts.contains(where: { $0.mountPath == "/" && $0.fileSystemType == "apfs" }) else {
            throw TestFixtureError("This integration test requires an APFS startup volume.")
        }
        let rootURL = URL(filePath: "/", directoryHint: .isDirectory)
        let metadataLoader = ScanMetadataLoader()
        let rootMetadata = try metadataLoader.metadata(for: rootURL)
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: rootURL.path,
            rootDeviceID: try #require(rootMetadata.fileIdentity?.fileSystemDeviceID),
            mountedFileSystems: mounts
        )
        let resultValue = try
            (BulkDirectoryEnumerator.directoryEntries(
                at: rootURL,
                includeHiddenFiles: true,
                metadataLoader: metadataLoader,
                cancellationCheck: {}
            ))
        let result = try #require(resultValue)

        for name in ["System", "Users", "Library"] {
            let entry = try #require(result.entries.first { $0.url.lastPathComponent == name })
            let deviceID = try #require(entry.metadata?.fileIdentity?.fileSystemDeviceID)
            #expect(
                policy.descentBoundaryError(for: entry.url, childDeviceID: deviceID, isMountPoint: false) == nil,
                "The startup volume must allow traversal into \(entry.url.path).")
            if name == "System" {
                // This is an ordinary directory on the sealed volume, so its
                // bulk identity must also pass descriptor replacement checks.
                let pool = ScanDirectoryDescriptorPool()
                let outcome = try pool.openRoot(
                    at: entry.url,
                    expectedIdentity: entry.metadata?.fileIdentity,
                    cancellationCheck: {}
                )
                guard case .lease(let lease) = outcome else {
                    Issue.record("The System directory should open without a fallback.")
                    return
                }
                lease.close()
            }
        }
    }

    @Test
    func testBulkListedMountPointOpensWithItsListedIdentity() throws {
        let volumesURL = URL(filePath: "/System/Volumes", directoryHint: .isDirectory)
        let result = try #require(
            try BulkDirectoryEnumerator.directoryEntries(
                at: volumesURL,
                includeHiddenFiles: true,
                metadataLoader: ScanMetadataLoader(),
                cancellationCheck: {}
            ))
        let dataEntry = try #require(result.entries.first { $0.url.lastPathComponent == "Data" })

        let outcome = try ScanDirectoryDescriptorPool().openRoot(
            at: dataEntry.url,
            expectedIdentity: try #require(dataEntry.metadata?.fileIdentity)
        )
        guard case .lease(let lease) = outcome else {
            Issue.record("The Data volume mount point should open without a fallback.")
            return
        }
        lease.close()
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["RADIX_MOUNT_TESTS"] == "1",
            "Set RADIX_MOUNT_TESTS=1 to mount a RAM disk. macOS asks for access to each new volume."),
        .timeLimit(.minutes(5)))
    func testMountedVolumeInsideScannedFolderBecomesLeaf() async throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let mountURL = rootURL.appending(path: "Mounted", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mountURL, withIntermediateDirectories: false)
        let volume: RAMDiskVolume
        do {
            volume = try await RAMDiskVolume(mountedAt: mountURL)
        } catch {
            try Test.cancel("This test needs to mount a RAM disk: \(error)")
        }
        defer { volume.detach() }
        try Data(repeating: 0x5A, count: 64 * 1_024).write(to: mountURL.appending(path: "foreign.bin"))

        var finalSnapshot: ScanSnapshot?
        for try await event in ScanEngine().scan(target: ScanTarget(url: rootURL), options: ScanOptions()) {
            if case .finished(let snapshot) = event {
                finalSnapshot = snapshot
            }
        }

        let snapshot = try #require(finalSnapshot)
        let mountNode = try #require(snapshot.treeStore.children(of: snapshot.root.id).first { $0.name == "Mounted" })
        #expect(!snapshot.treeStore.containsChildren(id: mountNode.id))
        #expect(snapshot.root.allocatedSize == 0)
        let boundaryMessage = ScanWarningFactory.makeWarning(
            for: mountURL,
            error: NSError(domain: NSPOSIXErrorDomain, code: Int(EXDEV))
        ).message
        #expect(snapshot.scanWarnings.map(\.message) == [boundaryMessage])
        #expect(snapshot.scanWarnings.map { URL(filePath: $0.path).lastPathComponent } == ["Mounted"])
    }

    @Test
    func testSystemVolumesMountPointsStopFolderScanOfSystem() throws {
        let systemURL = URL(filePath: "/System", directoryHint: .isDirectory)
        let volumesURL = URL(filePath: "/System/Volumes", directoryHint: .isDirectory)
        let metadataLoader = ScanMetadataLoader()
        let deviceID = try #require(metadataLoader.fileSystemIdentity(at: systemURL).fileSystemDeviceID)
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: systemURL.path,
            rootDeviceID: deviceID,
            mountedFileSystems: ScanEngine.defaultMountedFileSystems()
        )
        let result = try #require(
            try BulkDirectoryEnumerator.directoryEntries(
                at: volumesURL,
                includeHiddenFiles: true,
                metadataLoader: metadataLoader,
                cancellationCheck: {}
            ))
        let dataEntry = try #require(result.entries.first { $0.url.lastPathComponent == "Data" })
        let dataMetadata = try #require(dataEntry.metadata)

        #expect(
            policy.descentBoundaryError(
                for: dataEntry.url,
                childDeviceID: dataMetadata.fileIdentity?.fileSystemDeviceID,
                isMountPoint: dataMetadata.isMountPoint
            ) != nil,
            "A folder scan of /System must not count the Data volume mounted at \(dataEntry.url.path).")
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["RADIX_MOUNT_TESTS"] == "1",
            "Set RADIX_MOUNT_TESTS=1 to mount a RAM disk. macOS asks for access to each new volume."),
        .timeLimit(.minutes(5)))
    func testSameContainerMountInsideScannedFolderBecomesLeaf() async throws {
        let volumes: NestedAPFSVolumes
        do {
            volumes = try await NestedAPFSVolumes()
        } catch {
            try Test.cancel("This test needs to create an APFS container on a RAM disk: \(error)")
        }
        defer { volumes.detach() }
        try Data(repeating: 0x5A, count: 64 * 1_024).write(to: volumes.innerURL.appending(path: "inner.bin"))

        var finalSnapshot: ScanSnapshot?
        for try await event in ScanEngine().scan(target: ScanTarget(url: volumes.scannedURL), options: ScanOptions()) {
            if case .finished(let snapshot) = event {
                finalSnapshot = snapshot
            }
        }

        let snapshot = try #require(finalSnapshot)
        let mountNode = try #require(
            snapshot.treeStore.children(of: snapshot.root.id).first { $0.name == volumes.innerURL.lastPathComponent })
        #expect(!snapshot.treeStore.containsChildren(id: mountNode.id))
        #expect(snapshot.root.allocatedSize == 0)
        let boundaryMessage = ScanWarningFactory.makeWarning(
            for: volumes.innerURL,
            error: NSError(domain: NSPOSIXErrorDomain, code: Int(EXDEV))
        ).message
        #expect(snapshot.scanWarnings.map(\.message) == [boundaryMessage])
    }

    @Test
    func testForeignContainerMountsBecomeLeaves() {
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/",
            rootDeviceID: systemVolumeDevice,
            mountedFileSystems: makeDefaultMounts()
        )

        #expect(policy.shouldStopDescent(childDeviceID: externalVolumeDevice, isMountPoint: false))
        #expect(policy.shouldStopDescent(childDeviceID: diskImageDevice, isMountPoint: false))
    }

    @Test
    func testDiskImageMountInsideScannedTreeBecomesLeaf() {
        var mounts = makeDefaultMounts()
        mounts.append(
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/System/Volumes/Data/Users/tester/MountedImage",
                deviceName: "/dev/disk3s4",
                fileSystemType: "apfs",
                deviceID: diskImageDevice
            ))
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/System/Volumes/Data/Users/tester",
            rootDeviceID: dataVolumeDevice,
            mountedFileSystems: mounts
        )

        #expect(policy.shouldStopDescent(childDeviceID: diskImageDevice, isMountPoint: false))
        #expect(!(policy.shouldStopDescent(childDeviceID: dataVolumeDevice, isMountPoint: false)))
    }

    @Test
    func testFolderScanOnExternalVolumeUsesItsOwnContainer() {
        var mounts = makeDefaultMounts()
        mounts.append(
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/Volumes/External/SecondSlice",
                deviceName: "/dev/disk2s3",
                fileSystemType: "apfs",
                deviceID: 0x0200_0003
            ))
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/Volumes/External/scan-me",
            rootDeviceID: externalVolumeDevice,
            mountedFileSystems: mounts
        )

        #expect(!(policy.shouldStopDescent(childDeviceID: 0x0200_0003, isMountPoint: false)))
        #expect(policy.shouldStopDescent(childDeviceID: dataVolumeDevice, isMountPoint: false))
    }

    @Test
    func testMissingChildDeviceStopsWhenRootDeviceIsKnown() throws {
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/",
            rootDeviceID: systemVolumeDevice,
            mountedFileSystems: makeDefaultMounts()
        )
        #expect(policy.shouldStopDescent(childDeviceID: nil, isMountPoint: false))
        let url = URL(filePath: "/unverified", directoryHint: .isDirectory)
        let error = try #require(policy.descentBoundaryError(for: url, childDeviceID: nil, isMountPoint: false))
        #expect(ScanWarningFactory.makeWarning(for: url, error: error).category == .fileSystem)
    }

    @Test
    func testMissingRootDeviceLeavesBoundaryPolicyUnrestricted() {
        let unresolvedPolicy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/",
            rootDeviceID: nil,
            mountedFileSystems: makeDefaultMounts()
        )
        #expect(!(unresolvedPolicy.shouldStopDescent(childDeviceID: externalVolumeDevice, isMountPoint: false)))
        #expect(!(unresolvedPolicy.shouldStopDescent(childDeviceID: nil, isMountPoint: false)))
    }

    @Test
    func testNonAPFSMountsWithMatchingDiskPrefixStayBlocked() {
        var mounts = makeDefaultMounts()
        mounts.append(
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/LegacySlice",
                deviceName: "/dev/disk1s7",
                fileSystemType: "hfs",
                deviceID: 0x0100_0007
            ))
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/",
            rootDeviceID: systemVolumeDevice,
            mountedFileSystems: mounts
        )

        #expect(policy.shouldStopDescent(childDeviceID: 0x0100_0007, isMountPoint: false))
    }

    @Test
    func testRootMountMatchesFolderScansBelowSlash() {
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/Users/tester",
            rootDeviceID: dataVolumeDevice,
            mountedFileSystems: makeDefaultMounts()
        )

        #expect(!(policy.shouldStopDescent(childDeviceID: virtualMemoryVolumeDevice, isMountPoint: false)))
        #expect(policy.shouldStopDescent(childDeviceID: externalVolumeDevice, isMountPoint: false))
    }

    @Test
    func testSameContainerMountWithoutDeviceIdentityStaysBlocked() {
        var mounts = makeDefaultMounts()
        mounts.append(
            ScanEngine.ScanMountedFileSystem(
                mountPath: "/System/Volumes/Unresolved",
                deviceName: "/dev/disk1s7",
                fileSystemType: "apfs"
            ))
        let policy = ScanEngine.ScanVolumeBoundaryPolicy.resolve(
            rootPath: "/",
            rootDeviceID: systemVolumeDevice,
            mountedFileSystems: mounts
        )

        #expect(policy.shouldStopDescent(childDeviceID: 0x0100_0007, isMountPoint: false))
    }
}

struct RAMDiskVolume {
    private let device: String

    init(mountedAt mountURL: URL, fileSystem: String = "hfs", megabytes: Int = 2) async throws {
        let attachOutput = try await Self.run(
            "/usr/bin/hdiutil", "attach", "-nomount", "ram://\(megabytes * 2_048)")
        guard let device = attachOutput.split(whereSeparator: \.isWhitespace).first else {
            throw TestFixtureError("hdiutil attach printed no device: \(attachOutput)")
        }
        self.device = String(device)
        do {
            try await Self.run("/sbin/newfs_\(fileSystem)", self.device)
            try await Self.run("/usr/sbin/diskutil", "mount", "-mountPoint", mountURL.path, self.device)
        } catch {
            detach()
            throw error
        }
    }

    func detach() {
        _ = try? Self.runBlocking("/usr/bin/hdiutil", ["detach", device, "-force"])
    }

    /// Waits for the command on a dispatch queue, so a slow mount does not hold
    /// a Swift concurrency thread that other tests need.
    @discardableResult
    static func run(_ executablePath: String, _ arguments: String...) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try runBlocking(executablePath, arguments) })
            }
        }
    }

    static func runBlocking(_ executablePath: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: executablePath)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        guard exited.wait(timeout: .now() + 60) == .success else {
            process.terminate()
            throw TestFixtureError("\(executablePath) \(arguments.joined(separator: " ")) did not exit within 60 s")
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            throw TestFixtureError(
                "\(executablePath) \(arguments.joined(separator: " ")) exited with \(process.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Two APFS volumes of one RAM disk container: the inner volume is mounted on
/// a directory inside a folder of the outer volume.
private struct NestedAPFSVolumes {
    let scannedURL: URL
    let innerURL: URL
    private let device: String

    init() async throws {
        let attachOutput = try await RAMDiskVolume.run("/usr/bin/hdiutil", "attach", "-nomount", "ram://1056768")
        guard let device = attachOutput.split(whereSeparator: \.isWhitespace).first else {
            throw TestFixtureError("hdiutil attach printed no device: \(attachOutput)")
        }
        self.device = String(device)
        do {
            let container = try await Self.operationDisk(
                RAMDiskVolume.run("/usr/sbin/diskutil", "apfs", "createContainer", self.device))
            let name = "RadixBoundary-\(UUID().uuidString.prefix(8))"
            let outer = try await Self.operationDisk(
                RAMDiskVolume.run("/usr/sbin/diskutil", "apfs", "addVolume", container, "APFS", name, "-nomount"))
            let inner = try await Self.operationDisk(
                RAMDiskVolume.run("/usr/sbin/diskutil", "apfs", "addVolume", container, "APFS", name + "-Inner", "-nomount"))
            try await RAMDiskVolume.run("/usr/sbin/diskutil", "mount", "nobrowse", outer)
            let scannedURL = URL(filePath: "/Volumes/\(name)/Scanned", directoryHint: .isDirectory)
            let innerURL = scannedURL.appending(path: "Mounted", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: innerURL, withIntermediateDirectories: true)
            try await RAMDiskVolume.run("/usr/sbin/diskutil", "mount", "nobrowse", "-mountPoint", innerURL.path, inner)
            self.scannedURL = scannedURL
            self.innerURL = innerURL
        } catch {
            Self.detach(self.device)
            throw error
        }
    }

    func detach() {
        Self.detach(device)
    }

    private static func detach(_ device: String) {
        _ = try? RAMDiskVolume.runBlocking("/usr/bin/hdiutil", ["detach", device, "-force"])
    }

    private static func operationDisk(_ output: String) throws -> String {
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("Disk from APFS operation: ") }),
              let disk = line.split(separator: " ").last else {
            throw TestFixtureError("diskutil apfs printed no disk: \(output)")
        }
        return String(disk)
    }
}
