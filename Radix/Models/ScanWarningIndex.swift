import Foundation
import os

/// Finds the warnings of a scan that lie inside given nodes, without comparing every path.
nonisolated final class ScanWarningIndex: Sendable {
    /// Paths in an order where the ones below a folder directly follow the folder's own.
    private struct Paths: Sendable {
        /// The bytes of all paths, with each "/" as 0. That sorts before anything in a name.
        private var bytes: [UInt8] = []
        private var ends: [Int] = [0]
        private(set) var offsets: [Int]

        init(_ warnings: [ScanWarning]) {
            offsets = Array(warnings.indices)
            ends.reserveCapacity(warnings.count + 1)
            for warning in warnings {
                bytes.append(contentsOf: ScanWarningIndex.key(for: StandardizedFilePath.path(for: warning.path)))
                ends.append(bytes.count)
            }
            offsets = bytes.withUnsafeBufferPointer { bytes in
                offsets.sorted { lhs, rhs in
                    let order = Self.compare(bytes[ends[lhs]..<ends[lhs + 1]], bytes[ends[rhs]..<ends[rhs + 1]])
                    return order == 0 ? lhs < rhs : order < 0
                }
            }
        }

        /// The positions in `offsets` of the path itself and everything below it.
        func positions(inside key: [UInt8], within bounds: Range<Int>) -> Range<Int> {
            bytes.withUnsafeBufferPointer { bytes in
                key.withUnsafeBufferPointer { key in
                    /// The first position whose path no longer satisfies the condition.
                    func partition(from start: Int, while isBefore: (Slice<UnsafeBufferPointer<UInt8>>) -> Bool) -> Int {
                        var (low, high) = (start, bounds.upperBound)
                        while low < high {
                            let middle = (low + high) / 2
                            let offset = offsets[middle]
                            if isBefore(bytes[ends[offset]..<ends[offset + 1]]) { low = middle + 1 } else { high = middle }
                        }
                        return low
                    }
                    let start = partition(from: bounds.lowerBound) { Self.compare($0, key[...]) < 0 }
                    let end = partition(from: start) { path in
                        Self.compare(path.prefix(key.count), key[...]) == 0
                            && (path.count == key.count || path[path.startIndex + key.count] == 0)
                    }
                    return start..<end
                }
            }
        }

        private static func compare(
            _ lhs: Slice<UnsafeBufferPointer<UInt8>>, _ rhs: Slice<UnsafeBufferPointer<UInt8>>
        ) -> Int {
            let count = min(lhs.count, rhs.count)
            if count > 0 {
                let order = memcmp(
                    lhs.base.baseAddress! + lhs.startIndex, rhs.base.baseAddress! + rhs.startIndex, count
                )
                if order != 0 { return Int(order) }
            }
            return lhs.count - rhs.count
        }
    }

    private let warnings: [ScanWarning]
    private let paths = OSAllocatedUnfairLock<Paths?>(initialState: nil)

    init(_ warnings: [ScanWarning]) {
        self.warnings = warnings
    }

    /// The warnings about the nodes and about anything below them, in their original order.
    func warnings(inside nodes: [FileNodeRecord]) -> [ScanWarning] {
        guard !warnings.isEmpty else { return [] }
        let paths = paths.withLock { paths in
            if let paths { return paths }
            let new = Paths(warnings)
            paths = new
            return new
        }

        var found: [Int] = []
        // Selected nodes are mostly siblings, and mostly in folders without any warning.
        var folder: (path: String, positions: Range<Int>)?
        for node in nodes where !node.isSynthetic {
            var bounds = 0..<warnings.count
            if node.explicitURL == nil, node.name != "..",
               let parent = withUnsafePointer(to: node, { $0.sharedParentID }),
               StandardizedFilePath.isStandard(parent) {
                if folder?.path != parent {
                    folder = (parent, paths.positions(inside: Self.key(for: parent), within: bounds))
                }
                bounds = folder!.positions
            }
            guard !bounds.isEmpty else { continue }
            let path = node.explicitURL.map { $0.standardizedFileURL.path } ?? StandardizedFilePath.path(for: node.id)
            found += paths.offsets[paths.positions(inside: Self.key(for: path), within: bounds)]
        }
        guard found.count > 1 else { return found.map { warnings[$0] } }
        return Set(found).sorted().map { warnings[$0] }
    }

    /// Equal for canonically equivalent paths. The root becomes a prefix of every path.
    private static func key(for path: String) -> [UInt8] {
        guard path != "/" else { return [] }
        var path = path
        let isASCII = path.withUTF8 { $0.allSatisfy { $0 < 0x80 } }
        if !isASCII { path = path.precomposedStringWithCanonicalMapping }
        return path.utf8.map { $0 == 0x2F ? 0 : $0 }
    }
}
