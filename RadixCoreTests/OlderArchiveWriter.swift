import CryptoKit
import Foundation

@testable import RadixCore

/// Writes snapshots in the formats that preceded version 6. Radix still opens
/// these but no longer writes them. `ScanArchiveTreeFormatTests` checks the
/// result against archives written by real releases.
enum OlderArchiveWriter {
    struct Topology: Codable {
        enum CodingKeys: String, CodingKey {
            case rootOrdinal = "r"
            case childOrdinalsByOrdinal = "c"
        }

        let rootOrdinal: Int
        let childOrdinalsByOrdinal: [String: [Int]]
    }

    static func write(
        _ snapshot: ScanSnapshot,
        to archiveURL: URL,
        formatVersion: Int,
        appVersion: String = "Tests"
    ) throws {
        guard (3...5).contains(formatVersion) else {
            throw TestFixtureError("Version \(formatVersion) is not an older snapshot format.")
        }
        let isCompressed = formatVersion == 5
        let suffix = isCompressed ? ".lzfse" : ""
        let sections = ScanArchiveSections(
            nodes: "nodes.jsonl" + suffix, topology: "topology.json" + suffix,
            warnings: "warnings.json", stats: "stats.json"
        )
        let encoder = ScanArchiveService.makeSectionJSONEncoder()
        let tree = snapshot.treeStore
        let nodeIDs = tree.indexedNodeIDs()

        var nodes = Data()
        for id in nodeIDs {
            guard let node = tree.node(id: id) else { throw TestFixtureError("Missing node \(id).") }
            if formatVersion == 3 {
                nodes.append(try encoder.encode(Node(node, id: node.id, path: explicitPath(of: node), name: node.name)))
            } else {
                nodes.append(try encoder.encode(CompactNode(node, parent: tree.parentID(of: id).flatMap(tree.node))))
            }
            nodes.append(0x0A)
        }

        let ordinals = Dictionary(uniqueKeysWithValues: nodeIDs.enumerated().map { ($1, $0) })
        var childOrdinals: [String: [Int]] = [:]
        for (ordinal, id) in nodeIDs.enumerated() {
            let children = tree.childIDs(of: id)
            if !children.isEmpty { childOrdinals[String(ordinal)] = children.map { ordinals[$0]! } }
        }
        let topology = try encoder.encode(
            Topology(rootOrdinal: ordinals[tree.rootID]!, childOrdinalsByOrdinal: childOrdinals)
        )
        let warnings = try encoder.encode(snapshot.scanWarnings.map(ScanArchiveWarningV1.init))
        let stats = try encoder.encode(ScanArchiveStatsV1(snapshot.aggregateStats))

        let storedNodes = isCompressed ? try compressed(nodes) : nodes
        let storedTopology = isCompressed ? try compressed(topology) : topology
        // Version 5 checksums cover the bytes before compression.
        let manifest = try ScanArchiveDocument(
            exportedAt: Date(),
            appVersion: appVersion,
            snapshot: snapshot,
            pathMode: .absolute,
            sections: sections,
            nodeChecksum: checksum(nodes),
            topologyChecksum: isCompressed ? checksum(topology) : nil,
            warningsChecksum: isCompressed ? checksum(warnings) : nil,
            statsChecksum: isCompressed ? checksum(stats) : nil,
            formatVersion: formatVersion,
            sectionEncodings: isCompressed ? .versionFive : nil,
            sectionByteCounts: isCompressed
                ? ScanArchiveSectionByteCounts(
                    nodes: Int64(storedNodes.count), topology: Int64(storedTopology.count),
                    warnings: Int64(warnings.count), stats: Int64(stats.count)
                ) : nil
        )

        try FileManager.default.createDirectory(at: archiveURL, withIntermediateDirectories: true)
        try storedNodes.write(to: archiveURL.appending(path: sections.nodes))
        try storedTopology.write(to: archiveURL.appending(path: "topology.json" + suffix))
        try warnings.write(to: archiveURL.appending(path: sections.warnings))
        try stats.write(to: archiveURL.appending(path: sections.stats))
        try encoder.encode(manifest).write(to: archiveURL.appending(path: "manifest.json"))
    }

    static func compressed(_ data: Data) throws -> Data {
        try (data as NSData).compressed(using: .lzfse) as Data
    }

    static func checksum(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private static func explicitPath(of node: FileNodeRecord) -> String? {
        node.isSynthetic || node.url.path != node.id ? node.url.path : nil
    }

    /// Since version 4, ordinary nodes store only their last path component.
    private struct CompactNode: Encodable {
        enum CodingKeys: String, CodingKey {
            case relativePath = "x"
            case explicitID = "i"
            case explicitPath = "p"
            case payload = "v"
        }

        var relativePath: String?
        var explicitID: String?
        var explicitPath: String?
        let payload: Node

        init(_ node: FileNodeRecord, parent: FileNodeRecord?) {
            guard let parent else {
                payload = Node(node, name: node.name)
                return
            }
            let component = node.url.lastPathComponent
            if !node.isSynthetic, node.id == node.url.path, parent.url.appending(path: component).path == node.id {
                relativePath = component
                payload = Node(node, name: node.name == component ? nil : node.name)
            } else {
                explicitID = node.id
                explicitPath = node.url.path
                payload = Node(node, name: node.name)
            }
        }
    }

    /// Values equal to their default are `nil`, which leaves them out.
    private struct Node: Encodable {
        enum CodingKeys: String, CodingKey {
            case id = "i"
            case path = "p"
            case name = "n"
            case isDirectory = "d"
            case isSymbolicLink = "s"
            case allocatedSize = "a"
            case unduplicatedAllocatedSize = "u"
            case dataAllocatedSize = "v"
            case logicalSize = "l"
            case descendantFileCount = "c"
            case lastModified = "m"
            case fileIdentity = "f"
            case linkCount = "k"
            case cloneIdentity = "o"
            case mayShareDataBlocks = "h"
            case isPackage = "g"
            case isAccessible = "r"
            case isSelfAccessible = "q"
            case isSynthetic = "y"
            case isAutoSummarized = "z"
        }

        let id: String?
        let path: String?
        let name: String?
        let isDirectory: Bool?
        let isSymbolicLink: Bool?
        let allocatedSize: Int64
        let unduplicatedAllocatedSize: Int64?
        let dataAllocatedSize: Int64?
        let logicalSize: Int64?
        let descendantFileCount: Int?
        let lastModified: Double?
        let fileIdentity: Identity?
        let linkCount: UInt64?
        let cloneIdentity: Clone?
        let mayShareDataBlocks: Bool?
        let isPackage: Bool?
        let isAccessible: Bool?
        let isSelfAccessible: Bool?
        let isSynthetic: Bool?
        let isAutoSummarized: Bool?

        init(_ node: FileNodeRecord, id: String? = nil, path: String? = nil, name: String?) {
            func value<T: Equatable>(_ value: T, unless defaultValue: T) -> T? { value == defaultValue ? nil : value }

            self.id = id
            self.path = path
            self.name = name.flatMap { value($0, unless: "") }
            isDirectory = value(node.isDirectory, unless: false)
            isSymbolicLink = value(node.isSymbolicLink, unless: false)
            allocatedSize = node.allocatedSize
            unduplicatedAllocatedSize = value(node.unduplicatedAllocatedSize, unless: node.allocatedSize)
            dataAllocatedSize = value(node.dataAllocatedSize, unless: node.unduplicatedAllocatedSize)
            logicalSize = value(node.logicalSize, unless: node.allocatedSize)
            descendantFileCount = value(node.descendantFileCount, unless: node.isDirectory ? 0 : 1)
            lastModified = node.lastModified?.timeIntervalSince1970
            fileIdentity = node.fileIdentity.map(Identity.init)
            linkCount = value(node.linkCount, unless: 1)
            cloneIdentity = node.cloneIdentity.map { Clone(d: $0.device, c: $0.cloneID) }
            mayShareDataBlocks = value(node.mayShareDataBlocks, unless: false)
            isPackage = value(node.isPackage, unless: false)
            isAccessible = value(node.isAccessible, unless: true)
            isSelfAccessible = value(node.isSelfAccessible, unless: node.isAccessible)
            isSynthetic = value(node.isSynthetic, unless: false)
            isAutoSummarized = value(node.isAutoSummarized, unless: false)
        }
    }

    private struct Clone: Encodable {
        let d: UInt64
        let c: UInt64
    }

    private struct Identity: Encodable {
        enum CodingKeys: String, CodingKey {
            case kind = "k"
            case resourceIdentifier = "r"
            case device = "d"
            case inode = "i"
            case volumeToken = "v"
        }

        let kind: Int
        var resourceIdentifier: String?
        var device: UInt64?
        var inode: UInt64?
        var volumeToken: UInt64?

        init(_ identity: FileIdentity) {
            switch identity {
            case .resourceIdentifier(let data, _, _):
                kind = 0
                resourceIdentifier = data.base64EncodedString()
            case .fileSystem(let device, let inode, _, _):
                kind = 1
                self.device = device
                self.inode = inode
                volumeToken = identity.darwinIdentity?.volumeToken
            }
        }
    }
}
