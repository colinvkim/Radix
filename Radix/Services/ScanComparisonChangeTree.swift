import Foundation

/// The folders that contain changes, with everything that changed inside each of them.
nonisolated struct ScanComparisonChangeTree: Equatable, Sendable {
    let rootPaths: [String]
    let nodesByPath: [String: ScanComparisonAggregateChange]

    static let empty = ScanComparisonChangeTree(rootPaths: [], nodesByPath: [:])

    /// Largest change first. The scanned folder itself has an empty path.
    func childPaths(of path: String) -> [String] {
        path.isEmpty ? rootPaths : nodesByPath[path]?.childPaths ?? []
    }

    /// From the outermost folder down to `path`, without the scanned folder.
    func nodes(to path: String) -> [ScanComparisonAggregateChange] {
        var nodes: [ScanComparisonAggregateChange] = []
        var next = nodesByPath[path]
        while let node = next {
            nodes.append(node)
            next = node.parentPath.flatMap { nodesByPath[$0] }
        }
        return nodes.reversed()
    }
}
