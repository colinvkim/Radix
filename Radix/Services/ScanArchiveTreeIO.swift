import CryptoKit
import Foundation
import os

nonisolated extension ScanArchiveService {
    /// Writes the version 6 tree section and returns the checksum of its bytes.
    func writeTree(
        _ treeStore: FileTreeStore,
        to url: URL,
        progressReporter: ScanArchiveProgressReporter?
    ) async throws -> String {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ScanArchiveError.nodes(localized: "could not create nodes section")
        }
        let fileHandle = try FileHandle(forWritingTo: url)
        defer { try? fileHandle.close() }

        let cancellation = ParallelCancellation()
        return try await withTaskCancellationHandler {
            try writeTree(treeStore, to: fileHandle, cancellation: cancellation, progressReporter: progressReporter)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func writeTree(
        _ treeStore: FileTreeStore,
        to fileHandle: FileHandle,
        cancellation: ParallelCancellation,
        progressReporter: ScanArchiveProgressReporter?
    ) throws -> String {
        let tree = try Preorder(of: treeStore, cancellation: cancellation)
        let order = tree.nodeIndices
        let nodeCountPerFrame = ScanArchiveTreeLayout.nodeCountPerFrame
        let frameCount = (order.count + nodeCountPerFrame - 1) / nodeCountPerFrame
        // Write in batches so a large export never holds every frame in memory.
        let batchSize = max(ProcessInfo.processInfo.activeProcessorCount, 1) * 4

        var expansion = ScanArchiveTreeLayout.Expansion()
        var hasher = SHA256()
        func write(_ data: Data) throws {
            hasher.update(data: data)
            try fileHandle.write(contentsOf: data)
        }

        func reportProgress(_ completedNodeCount: Int) {
            progressReporter?.report(ScanArchiveProgress(
                phase: .writingNodes,
                completedUnitCount: completedNodeCount,
                totalUnitCount: order.count,
                message: String(localized: "Writing node records", comment: "Progress message during scan archive processing.")
            ))
        }

        reportProgress(0)
        try write(ScanArchiveTreeLayout.magic)
        try treeStore.withRecords(at: order) { records in
            for batchStart in stride(from: 0, to: frameCount, by: batchSize) {
                let batchCount = min(batchSize, frameCount - batchStart)
                let frames = try ParallelWork.map(count: batchCount, cancellation: cancellation) { offset in
                    let start = (batchStart + offset) * nodeCountPerFrame
                    let nodes = start..<min(start + nodeCountPerFrame, order.count)
                    return (nodeCount: nodes.count, encoded: try Self.encodedFrame(tree, nodes: nodes, records: records))
                }
                for (nodeCount, frame) in frames {
                    try expansion.addFrame(
                        nodeCount: nodeCount, columnByteCount: frame.columnByteCount, pathByteCount: frame.pathByteCount
                    )
                    try write(frame.data)
                }
                reportProgress(min((batchStart + batchCount) * nodeCountPerFrame, order.count))
            }
        }
        try cancellation.check()
        return Data(hasher.finalize()).base64EncodedString()
    }

    /// The format relies on this exact order, so it is derived from the child
    /// lists instead of trusting the store's cached traversal.
    ///
    /// Threads that asked the store for the children and parent of every node would mostly
    /// wait for each other, since each answer changes reference counts that all of them share.
    private struct Preorder: Sendable {
        private(set) var nodeIndices: [FileTreeNodeIndex] = []
        private(set) var childCounts: [UInt32] = []
        /// Positions in `nodeIndices`. The root is its own parent.
        private(set) var parents: [UInt32] = []

        init(of treeStore: FileTreeStore, cancellation: ParallelCancellation) throws {
            guard let rootIndex = treeStore.nodeIndex(id: treeStore.rootID) else {
                throw ScanArchiveError.topology(localized: "root node is missing from node order")
            }
            nodeIndices.reserveCapacity(treeStore.nodeCount)
            childCounts.reserveCapacity(treeStore.nodeCount)
            parents.reserveCapacity(treeStore.nodeCount)
            var stack: [(node: FileTreeNodeIndex, parent: UInt32)] = [(rootIndex, 0)]
            while let (nodeIndex, parent) = stack.popLast() {
                if nodeIndices.count.isMultiple(of: 4_096) {
                    try cancellation.check()
                }
                let children = treeStore.childIndices(of: nodeIndex)
                let position = UInt32(nodeIndices.count)
                nodeIndices.append(nodeIndex)
                childCounts.append(UInt32(children.count))
                parents.append(parent)
                for child in children.reversed() { stack.append((child, position)) }
            }
            guard nodeIndices.count == treeStore.nodeCount else {
                throw ScanArchiveError.topology(localized:
                    "\(treeStore.nodeCount - nodeIndices.count) node(s) are not reachable from root"
                )
            }
        }
    }

    private static func encodedFrame(
        _ tree: Preorder,
        nodes: Range<Int>,
        records: FileNodeRecords
    ) throws -> (data: Data, columnByteCount: Int, pathByteCount: Int) {
        var encoder = ScanArchiveFrameEncoder()
        var pathByteCount = 0
        var prefixParent: Int?
        var parentPrefix: [UInt8]?
        for offset in nodes {
            let node = records[offset]
            let isRoot = offset == 0
            let parent = Int(tree.parents[offset])
            if !isRoot, parent != prefixParent {
                // Synthetic IDs are not paths, so nothing can be located below them.
                parentPrefix = records[parent].pointee.isSynthetic ? nil : pathPrefix(forParentID: records[parent].id)
                prefixParent = parent
            }
            pathByteCount += node.withPathParts { parent, name in parent.map { $0.count + 1 + name.count } ?? name.count }
            encoder.append(
                node,
                childCount: Int(tree.childCounts[offset]),
                isRoot: isRoot,
                parentPrefix: parentPrefix
            )
        }
        var scratch: [UInt8] = []
        let columnByteCount = encoder.columnByteCount
        return (try encoder.finish(scratch: &scratch), columnByteCount, pathByteCount)
    }

    fileprivate static func pathPrefix(forParentID id: String) -> [UInt8] {
        var prefix = Array(id.utf8)
        if prefix.last != UInt8(ascii: "/") {
            prefix.append(UInt8(ascii: "/"))
        }
        return prefix
    }

    /// Reads and validates a version 6 tree section.
    func readTree(
        from url: URL,
        manifest: ScanArchiveDocument,
        progressReporter: ScanArchiveProgressReporter?
    ) async throws -> FileTreeStore {
        let cancellation = ParallelCancellation()
        return try await withTaskCancellationHandler {
            do {
                return try readTree(
                    section: Self.loadTreeSection(
                        at: url, expectedNodeCount: manifest.snapshot.nodeCount, cancellation: cancellation
                    ),
                    manifest: manifest,
                    cancellation: cancellation,
                    progressReporter: progressReporter
                )
            } catch let error as CancellationError {
                throw error
            } catch let error as ScanArchiveError {
                throw error
            } catch {
                throw ScanArchiveError.nodes(error.localizedDescription)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Loads the section once its headers account for the whole file. Both steps
    /// use one handle and the length found first, whatever happens to the file.
    static func loadTreeSection(
        at url: URL,
        expectedNodeCount: Int,
        cancellation: ParallelCancellation
    ) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let byteCount = Int(try handle.seekToEnd())
        _ = try ScanArchiveStoredFrame.frames(sectionByteCount: byteCount, expectedNodeCount: expectedNodeCount) { range in
            try cancellation.check()
            try handle.seek(toOffset: UInt64(range.lowerBound))
            return try handle.read(upToCount: range.count) ?? Data()
        }

        try handle.seek(toOffset: 0)
        var section = Data(capacity: byteCount)
        while section.count < byteCount {
            try cancellation.check()
            let chunk = try handle.read(upToCount: min(byteCount - section.count, 8 * 1_024 * 1_024))
            guard let chunk, !chunk.isEmpty else { throw ScanArchiveSectionStreamError.truncated }
            section.append(chunk)
        }
        return section
    }

    private func readTree(
        section: Data,
        manifest: ScanArchiveDocument,
        cancellation: ParallelCancellation,
        progressReporter: ScanArchiveProgressReporter?
    ) throws -> FileTreeStore {
        let rootID = manifest.snapshot.rootID
        guard URL(filePath: rootID, directoryHint: .isDirectory).path == rootID else {
            throw ScanArchiveError.topology(localized: "root path does not match target path")
        }

        let decodingStartedAt = importProfileStart()
        let columns = try section.withUnsafeBytes { bytes in
            try ScanArchiveTreeColumns(
                section: bytes.bindMemory(to: UInt8.self),
                expectedNodeCount: manifest.snapshot.nodeCount,
                expectedChecksum: manifest.integrity.nodes,
                cancellation: cancellation
            )
        }
        finishImportProfile(.nodeDecodeWork, startedAt: decodingStartedAt)

        progressReporter?.report(ScanArchiveProgress(
            phase: .validatingTopology,
            message: String(localized: "Validating topology", comment: "Progress message during scan archive processing.")
        ))
        let topologyStartedAt = importProfileStart()
        let topology = try columns.makeTopology(cancellation: cancellation)
        let stats = try columns.resolveTotals(topology: topology, cancellation: cancellation)
        finishImportProfile(.prepareTopology, startedAt: topologyStartedAt)

        let materializationStartedAt = importProfileStart()
        let nodes = try columns.makeRecords(
            rootID: rootID,
            topology: topology,
            cancellation: cancellation,
            progressReporter: progressReporter
        )
        finishImportProfile(.nodeMaterializationWork, startedAt: materializationStartedAt)

        let finalizationStartedAt = importProfileStart()
        let table: FileTreeNodeIDTable
        do {
            table = try FileTreeNodeIDTable(nodes: nodes, hashes: columns.idHashes, cancellation: cancellation)
        } catch let duplicate as FileTreeNodeIDTable.DuplicateID {
            throw ScanArchiveError.nodes(localized: "duplicate node ID \(nodes[duplicate.offset].id)")
        }
        let store = FileTreeStore(
            verifiedRootIndex: FileTreeNodeIndex(rawValue: 0),
            nodes: nodes,
            nodeIDIndex: table,
            parentRawIndices: topology.parentRawIndices,
            childSpans: topology.childSpans,
            childIndices: topology.childIndices,
            orderedNodeIndices: nodes.indices.map { FileTreeNodeIndex(rawValue: UInt32($0)) },
            aggregateStats: stats
        )
        finishImportProfile(.finalizeTreeStore, startedAt: finalizationStartedAt)
        return store
    }
}

nonisolated private struct ScanArchivePreorderTopology: Sendable {
    let parentRawIndices: [UInt32]
    let childSpans: [FileTreeChildSpan]
    let childIndices: [FileTreeNodeIndex]
}

/// The decoded tree section, with the values needed across frames laid out by
/// node offset. Parallel phases only write the offsets of their own frame.
nonisolated private final class ScanArchiveTreeColumns: @unchecked Sendable {
    private struct ExplicitLocation {
        /// `nil` when only the display name is explicit.
        var idAndPath: (id: String, path: String)?
        var name: String?
    }

    private struct Frame {
        let nodes: Range<Int>
        let columns: ScanArchiveDecodedFrame
        let explicitLocations: [Int: ExplicitLocation]
    }

    /// Counts the bytes of reconstructed paths across all frames.
    private final class PathBudget: Sendable {
        static let reservationByteCount = 16 * 1_024 * 1_024
        private let remaining: OSAllocatedUnfairLock<Int>

        init(nodeCount: Int) {
            remaining = OSAllocatedUnfairLock(
                initialState: ScanArchiveTreeLayout.maximumExpandedByteCount(nodeCount: nodeCount)
            )
        }

        func reserve(_ byteCount: Int, upTo offset: Int) throws {
            let isWithinBudget = remaining.withLock { remaining in
                remaining -= byteCount
                return remaining >= 0
            }
            guard isWithinBudget else {
                throw ScanArchiveError.nodes(localized: "node ordinal \(offset) has an invalid relative path")
            }
        }
    }

    private let frames: [Frame]
    private let nodeCount: Int
    private let storage: Storage

    /// Filled by `makeRecords`.
    var idHashes: UnsafeBufferPointer<UInt64> { UnsafeBufferPointer(storage.idHashes) }

    private final class Storage: @unchecked Sendable {
        let flags: UnsafeMutableBufferPointer<ScanArchiveNodeFlags>
        let childCounts: UnsafeMutableBufferPointer<UInt32>
        let logicalSizes: UnsafeMutableBufferPointer<Int64>
        let allocatedSizes: UnsafeMutableBufferPointer<Int64>
        let descendantFileCounts: UnsafeMutableBufferPointer<Int>
        /// Where each name ends in its frame's name column.
        let nameEnds: UnsafeMutableBufferPointer<UInt32>
        let idHashes: UnsafeMutableBufferPointer<UInt64>

        init(nodeCount: Int) {
            flags = .allocate(capacity: nodeCount)
            childCounts = .allocate(capacity: nodeCount)
            logicalSizes = .allocate(capacity: nodeCount)
            allocatedSizes = .allocate(capacity: nodeCount)
            descendantFileCounts = .allocate(capacity: nodeCount)
            nameEnds = .allocate(capacity: nodeCount)
            idHashes = .allocate(capacity: nodeCount)
        }

        deinit {
            flags.deallocate()
            childCounts.deallocate()
            logicalSizes.deallocate()
            allocatedSizes.deallocate()
            descendantFileCounts.deallocate()
            nameEnds.deallocate()
            idHashes.deallocate()
        }
    }

    init(
        section: UnsafeBufferPointer<UInt8>,
        expectedNodeCount: Int,
        expectedChecksum: String,
        cancellation: ParallelCancellation
    ) throws {
        let storedFrames = try ScanArchiveStoredFrame.frames(
            sectionByteCount: section.count,
            expectedNodeCount: expectedNodeCount
        ) { range in
            Data(UnsafeBufferPointer(rebasing: section[range]))
        }
        var frameStarts: [Int] = []
        var nodeCount = 0
        for frame in storedFrames {
            frameStarts.append(nodeCount)
            nodeCount += frame.nodeCount
        }
        nonisolated(unsafe) let section = section
        // The checksum goes first so that damage is reported as such, whatever
        // decoding the damaged frames happens to find.
        let decodedFrames = try ParallelWork.map(
            count: storedFrames.count + 1,
            cancellation: cancellation
        ) { index -> ScanArchiveDecodedFrame? in
            guard index > 0 else {
                let checksum = Data(SHA256.hash(data: UnsafeRawBufferPointer(section))).base64EncodedString()
                guard checksum == expectedChecksum else {
                    throw ScanArchiveError.integrity(localized: "nodes checksum mismatch")
                }
                return nil
            }
            return try ScanArchiveDecodedFrame(storedFrames[index - 1], in: section)
        }

        let storage = Storage(nodeCount: nodeCount)
        frames = try ParallelWork.map(count: storedFrames.count, cancellation: cancellation) { [frameStarts] index in
            let start = frameStarts[index]
            return try Self.readFrame(
                decodedFrames[index + 1]!,
                nodes: start..<start + storedFrames[index].nodeCount,
                into: storage
            )
        }
        self.nodeCount = nodeCount
        self.storage = storage
    }

    private static func readFrame(
        _ columns: ScanArchiveDecodedFrame,
        nodes: Range<Int>,
        into storage: Storage
    ) throws -> Frame {
        let flagBytes = columns.bytes(.flags)
        var childCounts = columns.reader(.childCounts)
        var logicalSizes = columns.reader(.logicalSizes)
        var allocatedSizes = columns.reader(.allocatedSizes)
        var descendantFileCounts = columns.reader(.descendantFileCounts)
        var nameLengths = columns.reader(.nameLengths)
        var locations = columns.reader(.explicitLocations)
        let names = columns.bytes(.names)
        let nameByteCount = names.count
        var nameEnd = 0
        var explicitLocations: [Int: ExplicitLocation] = [:]

        for (position, node) in nodes.enumerated() {
            var flags = ScanArchiveNodeFlags(
                rawValue: UInt32(flagBytes[position])
                    | UInt32(flagBytes[position + nodes.count]) << 8
                    | UInt32(flagBytes[position + nodes.count * 2]) << 16
            )
            if flags.contains(.hasChildren) {
                // `resolveTotals` derives the rest of these values from the children.
                if flags.contains(.isSelfAccessible) {
                    flags.insert(.isAccessible)
                } else {
                    flags.remove(.isAccessible)
                }
                let childCount: UInt32 = try childCounts.readInteger()
                guard childCount > 0 else { throw ScanArchiveSectionStreamError.corrupted }
                storage.childCounts[node] = childCount
                storage.logicalSizes[node] = 0
                storage.allocatedSizes[node] = 0
                storage.descendantFileCounts[node] = 0
            } else {
                storage.childCounts[node] = 0
                let logicalSize: Int64 = try logicalSizes.readInteger()
                storage.logicalSizes[node] = logicalSize
                let allocatedSize = flags.contains(.hasAllocatedSize)
                    ? try allocatedSizes.readInteger()
                    : ScanArchiveFrameEncoder.blockAlignedSize(logicalSize)
                guard allocatedSize >= 0 else { throw ScanArchiveSectionStreamError.corrupted }
                storage.allocatedSizes[node] = allocatedSize
                storage.descendantFileCounts[node] = flags.contains(.hasDescendantFileCount)
                    ? try descendantFileCounts.readInteger()
                    : (flags.contains(.isDirectory) ? 0 : 1)
            }

            storage.flags[node] = flags

            let nameLength: Int = try nameLengths.readInteger()
            // A name may not start inside a character of the previous one.
            guard nameLength <= nameByteCount - nameEnd,
                  nameLength == 0 || !UTF8.isContinuation(names[nameEnd]) else {
                throw ScanArchiveSectionStreamError.corrupted
            }
            nameEnd += nameLength
            storage.nameEnds[node] = UInt32(nameEnd)

            if flags.contains(.hasExplicitLocation) {
                explicitLocations[node] = ExplicitLocation(
                    idAndPath: (id: try locations.readString(), path: try locations.readString())
                )
            } else if flags.contains(.hasExplicitName) {
                explicitLocations[node] = ExplicitLocation(name: try locations.readString())
            }
        }
        guard ScanArchiveColumnReader.isValidUTF8(names) else { throw ScanArchiveSectionStreamError.corrupted }
        guard childCounts.isAtEnd, logicalSizes.isAtEnd, allocatedSizes.isAtEnd,
              descendantFileCounts.isAtEnd, nameLengths.isAtEnd, locations.isAtEnd,
              nameEnd == nameByteCount else {
            throw ScanArchiveSectionStreamError.corrupted
        }
        return Frame(nodes: nodes, columns: columns, explicitLocations: explicitLocations)
    }

    /// Rebuilds parent links and child lists from the child counts.
    func makeTopology(cancellation: ParallelCancellation) throws -> ScanArchivePreorderTopology {
        let edgeCount = nodeCount - 1
        var parentRawIndices = Array(repeating: UInt32.max, count: nodeCount)
        var childSpans = Array(repeating: FileTreeChildSpan(), count: nodeCount)
        var childIndices = Array(repeating: FileTreeNodeIndex(rawValue: 0), count: edgeCount)
        var openParents: [(offset: UInt32, nextSlot: Int, endSlot: Int)] = []
        var assignedSlotCount = 0

        for offset in 0..<nodeCount {
            if offset.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            if offset > 0 {
                while let parent = openParents.last, parent.nextSlot == parent.endSlot {
                    openParents.removeLast()
                }
                guard let parent = openParents.last else {
                    throw ScanArchiveError.topology(localized:
                        "\(nodeCount - offset) node(s) are not reachable from root"
                    )
                }
                parentRawIndices[offset] = parent.offset
                childIndices[parent.nextSlot] = FileTreeNodeIndex(rawValue: UInt32(offset))
                openParents[openParents.count - 1].nextSlot += 1
            }

            let childCount = Int(storage.childCounts[offset])
            guard childCount > 0 else { continue }
            guard storage.flags[offset].contains(.isDirectory) else {
                throw ScanArchiveError.topology(localized: "non-directory node ordinal \(offset) has children")
            }
            guard childCount <= edgeCount - assignedSlotCount else {
                throw ScanArchiveError.topology(localized: "topology contains too many child references")
            }
            childSpans[offset] = FileTreeChildSpan(start: UInt32(assignedSlotCount), count: UInt32(childCount))
            openParents.append((UInt32(offset), assignedSlotCount, assignedSlotCount + childCount))
            assignedSlotCount += childCount
        }
        return ScanArchivePreorderTopology(
            parentRawIndices: parentRawIndices,
            childSpans: childSpans,
            childIndices: childIndices
        )
    }

    /// Derives every parent directory's totals and accessibility from its children.
    func resolveTotals(
        topology: ScanArchivePreorderTopology,
        cancellation: ParallelCancellation
    ) throws -> ScanAggregateStats {
        var stats = ScanAggregateStats.Accumulator()
        // Children follow their parent in preorder, so each node is complete when reached.
        for offset in (0..<nodeCount).reversed() {
            if offset.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let flags = storage.flags[offset]
            let isDirectory = flags.contains(.isDirectory)
            let isAccessible = flags.contains(.isAccessible)
            let descendantFileCount = storage.descendantFileCounts[offset]
            stats.include(
                isDirectory: isDirectory,
                isOpaqueDirectory: !flags.contains(.hasChildren) && !flags.isDisjoint(with: [.isPackage, .isAutoSummarized]),
                isRegularFile: flags.isDisjoint(with: [.isSymbolicLink, .isSynthetic]),
                descendantFileCount: descendantFileCount,
                isAccessible: isAccessible
            )

            let parentRawIndex = topology.parentRawIndices[offset]
            guard parentRawIndex != UInt32.max else { continue }
            let parent = Int(parentRawIndex)
            storage.allocatedSizes[parent] = ScanIntegerMath.saturatingAdd(
                storage.allocatedSizes[parent], storage.allocatedSizes[offset]
            )
            storage.logicalSizes[parent] = ScanIntegerMath.saturatingAdd(
                storage.logicalSizes[parent], storage.logicalSizes[offset]
            )
            storage.descendantFileCounts[parent] = ScanIntegerMath.saturatingAdd(
                storage.descendantFileCounts[parent],
                FileNodeChildTotals.fileCount(
                    isDirectory: isDirectory,
                    isSymbolicLink: flags.contains(.isSymbolicLink),
                    isSynthetic: flags.contains(.isSynthetic),
                    descendantFileCount: descendantFileCount
                )
            )
            if !isAccessible {
                storage.flags[parent].remove(.isAccessible)
            }
        }
        return stats.stats(
            totalAllocatedSize: storage.allocatedSizes[0],
            totalLogicalSize: storage.logicalSizes[0]
        )
    }

    /// Builds the node records and fills `idHashes`.
    func makeRecords(
        rootID: String,
        topology: ScanArchivePreorderTopology,
        cancellation: ParallelCancellation,
        progressReporter: ScanArchiveProgressReporter?
    ) throws -> [FileNodeRecord] {
        try Array(unsafeUninitializedCapacity: nodeCount) { buffer, initializedCount in
            nonisolated(unsafe) let records = buffer.baseAddress!
            let finished = OSAllocatedUnfairLock<(frames: [Int], nodeCount: Int)>(initialState: ([], 0))
            let pathBudget = PathBudget(nodeCount: nodeCount)
            do {
                try ParallelWork.run(count: frames.count, cancellation: cancellation) { index in
                    let frame = frames[index]
                    var frameRecordCount = 0
                    do {
                        try readRecords(
                            of: frame, rootID: rootID, topology: topology, pathBudget: pathBudget,
                            into: records, initializedCount: &frameRecordCount
                        )
                    } catch {
                        (records + frame.nodes.lowerBound).deinitialize(count: frameRecordCount)
                        throw error
                    }
                    finished.withLock { finished in
                        finished.frames.append(index)
                        finished.nodeCount += frame.nodes.count
                        // Reporting outside the lock could publish counts out of order.
                        progressReporter?.report(ScanArchiveProgress(
                            phase: .readingNodes,
                            completedUnitCount: finished.nodeCount,
                            totalUnitCount: nodeCount,
                            message: String(localized: "Reading node records", comment: "Progress message during scan archive processing.")
                        ))
                    }
                }
            } catch {
                for index in finished.withLock({ $0.frames }) {
                    let nodes = frames[index].nodes
                    (records + nodes.lowerBound).deinitialize(count: nodes.count)
                }
                throw error
            }
            initializedCount = nodeCount
        }
    }

    private func readRecords(
        of frame: Frame,
        rootID: String,
        topology: ScanArchivePreorderTopology,
        pathBudget: PathBudget,
        into records: UnsafeMutablePointer<FileNodeRecord>,
        initializedCount: inout Int
    ) throws {
        var pathByteCount = 0
        var sharedSizes = frame.columns.reader(.sharedSizes)
        var dates = frame.columns.reader(.dates)
        var inodes = frame.columns.reader(.inodes)
        var identities = frame.columns.reader(.identities)
        var previousDate: UInt64 = 0
        var previousInode: UInt64 = 0
        var volume: ScanArchiveVolume?
        var openParents: [OpenParent] = []

        for offset in frame.nodes {
            let flags = storage.flags[offset]

            let allocatedSize = storage.allocatedSizes[offset]
            let unduplicatedSize: Int64 = flags.contains(.hasUnduplicatedSize)
                ? try sharedSizes.readInteger()
                : allocatedSize
            let dataSize: Int64 = flags.contains(.hasDataSize) ? try sharedSizes.readInteger() : unduplicatedSize
            guard dataSize <= unduplicatedSize else { throw ScanArchiveSectionStreamError.corrupted }

            if flags.contains(.hasDate) {
                previousDate = try dates.readDelta(from: previousDate)
            }

            var resourceIdentifier: Data?
            if flags.contains(.hasFileSystemIdentity) {
                if flags.contains(.changesVolume) {
                    let device = try identities.readUnsigned()
                    let hasToken = try identities.readByte() != 0
                    volume = ScanArchiveVolume(device: device, token: hasToken ? try identities.readUnsigned() : nil)
                }
                guard volume != nil else { throw ScanArchiveSectionStreamError.corrupted }
                previousInode = try inodes.readDelta(from: previousInode)
            } else if flags.contains(.hasResourceIdentity) {
                resourceIdentifier = Data(try identities.readBytes(count: identities.readInteger()))
            }
            let linkCount = flags.contains(.hasLinkCount) ? max(try identities.readUnsigned(), 1) : 1
            var cloneIdentity: CloneIdentity?
            if flags.contains(.hasCloneIdentity) {
                let device = flags.contains(.hasCloneDevice) ? try identities.readUnsigned() : volume?.device
                guard let device else { throw ScanArchiveSectionStreamError.corrupted }
                cloneIdentity = CloneIdentity(device: device, cloneID: try identities.readDelta(from: previousInode))
            }

            let isLocatedByName = offset > 0 && !flags.contains(.hasExplicitLocation)
            if isLocatedByName {
                try openParent(of: offset, in: frame, rootID: rootID, topology: topology, records: records, &openParents)
            }
            let hasChildren = storage.childCounts[offset] > 0
            let nameBytes = nameBytes(of: offset, in: frame)
            let hasFileSystemIdentity = flags.contains(.hasFileSystemIdentity)
            if isLocatedByName, resourceIdentifier == nil, !flags.contains(.hasExplicitName),
               let device = hasFileSystemIdentity ? volume?.recordedDevice : 0 {
                let parent = openParents[openParents.count - 1]
                pathByteCount += parent.pathByteCount(ofChild: nameBytes)
                storage.idHashes[offset] = parent.hash.appending(path: nameBytes).value
                (records + offset).initialize(to: FileNodeRecord(
                    // A folder with children keeps its own path, for them to share.
                    archivedID: hasChildren ? parent.path(ofChild: nameBytes) : parent.id,
                    sharesParentID: !hasChildren,
                    name: String(decoding: nameBytes, as: UTF8.self),
                    flags: flags,
                    allocatedSize: allocatedSize,
                    logicalSize: storage.logicalSizes[offset],
                    descendantFileCount: storage.descendantFileCounts[offset],
                    modificationTime: flags.contains(.hasDate) ? Double(bitPattern: previousDate) : 0,
                    device: device,
                    inode: hasFileSystemIdentity ? previousInode : 0,
                    sharedStorage: flags.isDisjoint(with: .sharedStorage) ? nil : FileNodeRecord.SharedStorage(
                        unduplicatedAllocatedSize: unduplicatedSize,
                        dataAllocatedSize: dataSize,
                        linkCount: linkCount,
                        cloneIdentity: cloneIdentity
                    )
                ))
            } else {
                var url: URL?
                let location = isLocatedByName
                    ? (
                        id: openParents[openParents.count - 1].path(ofChild: nameBytes),
                        name: flags.contains(.hasExplicitName)
                            ? frame.explicitLocations[offset]?.name ?? ""
                            : String(decoding: nameBytes, as: UTF8.self)
                    )
                    : try explicitLocation(of: offset, in: frame, flags: flags, rootID: rootID, explicitURL: &url)
                pathByteCount += location.id.utf8.count
                storage.idHashes[offset] = FileTreeNodeIDTable.hash(location.id)
                let node = FileNodeRecord(
                    id: location.id,
                    url: url,
                    name: location.name,
                    isDirectory: flags.contains(.isDirectory),
                    isSymbolicLink: flags.contains(.isSymbolicLink),
                    allocatedSize: allocatedSize,
                    unduplicatedAllocatedSize: unduplicatedSize,
                    dataAllocatedSize: dataSize,
                    logicalSize: storage.logicalSizes[offset],
                    descendantFileCount: storage.descendantFileCounts[offset],
                    lastModified: flags.contains(.hasDate)
                        ? Date(timeIntervalSinceReferenceDate: Double(bitPattern: previousDate))
                        : nil,
                    fileIdentity: hasFileSystemIdentity
                        ? volume.map { FileIdentity(device: $0.device, inode: previousInode, volumeToken: $0.token) }
                        : resourceIdentifier.map { FileIdentity(resourceIdentifier: $0) },
                    linkCount: linkCount,
                    cloneIdentity: cloneIdentity,
                    mayShareDataBlocks: flags.contains(.mayShareDataBlocks),
                    isPackage: flags.contains(.isPackage),
                    isAccessible: flags.contains(.isAccessible),
                    isSelfAccessible: flags.contains(.isSelfAccessible),
                    isSynthetic: flags.contains(.isSynthetic),
                    isAutoSummarized: flags.contains(.isAutoSummarized)
                )
                let sharedParent = hasChildren ? nil : openParents.last
                (records + offset).initialize(to: sharedParent.map { node.sharingPath(ofParent: $0.id) } ?? node)
            }
            initializedCount += 1
            if pathByteCount >= PathBudget.reservationByteCount {
                try pathBudget.reserve(pathByteCount, upTo: offset)
                pathByteCount = 0
            }
        }
        try pathBudget.reserve(pathByteCount, upTo: frame.nodes.upperBound - 1)
        guard sharedSizes.isAtEnd, dates.isAtEnd, inodes.isAtEnd, identities.isAtEnd else {
            throw ScanArchiveSectionStreamError.corrupted
        }
    }

    /// A folder whose children are being read.
    private struct OpenParent {
        let offset: Int
        let id: String
        let hash: FileTreeNodeIDHash
        private let hasFinalSlash: Bool

        init(offset: Int, id: String) {
            var path = id
            self.offset = offset
            self.id = id
            hasFinalSlash = id.utf8.last == UInt8(ascii: "/")
            hash = path.withUTF8 { [hasFinalSlash] path in
                FileTreeNodeIDHash().appending(path: hasFinalSlash ? UnsafeBufferPointer(rebasing: path.dropLast()) : path)
            }
        }

        func pathByteCount(ofChild name: UnsafeBufferPointer<UInt8>) -> Int {
            id.utf8.count + (hasFinalSlash ? 0 : 1) + name.count
        }

        func path(ofChild name: UnsafeBufferPointer<UInt8>) -> String {
            var id = id
            return id.withUTF8 { id in
                let byteCount = pathByteCount(ofChild: name)
                return String(unsafeUninitializedCapacity: byteCount) { path in
                    _ = path.initialize(from: id)
                    path[byteCount - name.count - 1] = UInt8(ascii: "/")
                    _ = UnsafeMutableBufferPointer(rebasing: path[(byteCount - name.count)...]).initialize(from: name)
                    return byteCount
                }
            }
        }
    }

    /// The location of the root, or of a node with an explicit one.
    private func explicitLocation(
        of offset: Int,
        in frame: Frame,
        flags: ScanArchiveNodeFlags,
        rootID: String,
        explicitURL: inout URL?
    ) throws -> (id: String, name: String) {
        let name = String(decoding: nameBytes(of: offset, in: frame), as: UTF8.self)
        guard offset > 0 else { return (rootID, name) }
        guard let (id, path) = frame.explicitLocations[offset]?.idAndPath, !id.isEmpty, !path.isEmpty else {
            throw ScanArchiveError.nodes(localized: "node has empty ID")
        }
        let isDirectoryURL = flags.contains(.isDirectory) != flags.contains(.invertsURLDirectoryHint)
        let url = URL(filePath: path, directoryHint: isDirectoryURL ? .isDirectory : .notDirectory)
        if !flags.contains(.isSynthetic) {
            guard id == url.path else {
                throw ScanArchiveError.nodes(localized: "node \(id) path does not match ID")
            }
            guard FilePathContainment.isSafeSubpath(id, of: rootID) else {
                throw ScanArchiveError.topology(localized: "node \(id) path is outside target")
            }
        }
        explicitURL = url
        return (id, name)
    }

    /// Makes the parent of a node that is located by its name the last of `openParents`.
    private func openParent(
        of offset: Int,
        in frame: Frame,
        rootID: String,
        topology: ScanArchivePreorderTopology,
        records: UnsafeMutablePointer<FileNodeRecord>,
        _ openParents: inout [OpenParent]
    ) throws {
        // The parent is a path inside the target, so a safe component below it is too.
        let parent = Int(topology.parentRawIndices[offset])
        guard !storage.flags[parent].contains(.isSynthetic),
              ScanArchiveFrameEncoder.isSafeComponent(nameBytes(of: offset, in: frame)) else {
            throw ScanArchiveError.nodes(localized: "node ordinal \(offset) has an invalid relative path")
        }
        while let last = openParents.last, last.offset > parent {
            openParents.removeLast()
        }
        guard openParents.last?.offset != parent else { return }
        if parent >= frame.nodes.lowerBound {
            openParents.append(OpenParent(offset: parent, id: records[parent].id))
        } else {
            let prefix = pathPrefix(forEarlierParent: parent, rootID: rootID, topology: topology)
            let id = String(decoding: prefix.count > 1 ? prefix.dropLast() : prefix[...], as: UTF8.self)
            openParents.append(OpenParent(offset: parent, id: id))
        }
    }

    /// Records in other frames may not exist yet, so this walks the name columns.
    private func pathPrefix(
        forEarlierParent offset: Int,
        rootID: String,
        topology: ScanArchivePreorderTopology
    ) -> [UInt8] {
        var components: [UnsafeBufferPointer<UInt8>] = []
        var cursor = offset
        var prefix: [UInt8]
        while true {
            guard cursor > 0 else {
                prefix = ScanArchiveService.pathPrefix(forParentID: rootID)
                break
            }
            let frame = frames[frameIndex(containing: cursor)]
            if let id = frame.explicitLocations[cursor]?.idAndPath?.id {
                prefix = ScanArchiveService.pathPrefix(forParentID: id)
                break
            }
            components.append(nameBytes(of: cursor, in: frame))
            cursor = Int(topology.parentRawIndices[cursor])
        }
        for component in components.reversed() {
            prefix.append(contentsOf: component)
            prefix.append(UInt8(ascii: "/"))
        }
        return prefix
    }

    private func nameBytes(of offset: Int, in frame: Frame) -> UnsafeBufferPointer<UInt8> {
        let start = offset == frame.nodes.lowerBound ? 0 : Int(storage.nameEnds[offset - 1])
        return UnsafeBufferPointer(rebasing: frame.columns.bytes(.names)[start..<Int(storage.nameEnds[offset])])
    }

    private func frameIndex(containing offset: Int) -> Int {
        var lowerBound = 0
        var upperBound = frames.count
        while upperBound - lowerBound > 1 {
            let middle = (lowerBound + upperBound) / 2
            if frames[middle].nodes.lowerBound <= offset {
                lowerBound = middle
            } else {
                upperBound = middle
            }
        }
        return lowerBound
    }
}
