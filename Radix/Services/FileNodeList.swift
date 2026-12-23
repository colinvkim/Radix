import Foundation

/// Rows of the file browser. A search can match millions of nodes, so its rows
/// refer to the tree and turn into records only when something reads them.
nonisolated struct FileNodeList: RandomAccessCollection, Sendable {
    private enum Rows: Sendable {
        case records([FileNodeRecord])
        case nodes([FileTreeNodeIndex], in: FileTreeStore)
    }

    private let rows: Rows
    let count: Int

    init(_ records: [FileNodeRecord]) {
        rows = .records(records)
        count = records.count
    }

    /// The indices must belong to the store and be unique.
    init(_ nodeIndices: [FileTreeNodeIndex], in treeStore: FileTreeStore) {
        // A few rows should not keep a whole scan in memory after another one opens.
        rows = nodeIndices.count > 512
            ? .nodes(nodeIndices, in: treeStore)
            : .records(nodeIndices.map { treeStore.node(at: $0)! })
        count = nodeIndices.count
    }

    var startIndex: Int { 0 }
    var endIndex: Int { count }

    subscript(row: Int) -> FileNodeRecord {
        switch rows {
        case .records(let records): records[row]
        case .nodes(let nodeIndices, let treeStore): treeStore.node(at: nodeIndices[row])!
        }
    }

    /// Whether the last reference to the list should go away in the background.
    var isLargeToRelease: Bool {
        switch rows {
        case .records: count > 512
        case .nodes(_, let treeStore): treeStore.backingNodeCapacity > 512
        }
    }

    /// Finds the row of a node by its ID.
    struct RowLookup: Sendable {
        private enum Table: Sendable {
            case ids([FileNodeRecord.ID: Int])
            case nodes([FileTreeNodeIndex: Int], in: FileTreeStore)
            /// By raw node index. Smaller and faster to fill when most nodes have a row.
            case allNodes([UInt32], in: FileTreeStore)
        }

        private static let noRow = UInt32.max
        private let table: Table

        init(_ list: FileNodeList, cancellationCheck: () throws -> Void) rethrows {
            switch list.rows {
            case .records(let records):
                var rows: [FileNodeRecord.ID: Int] = [:]
                rows.reserveCapacity(records.count)
                try Self.forEachRow(of: records, cancellationCheck) { row, record in
                    let previousRow = rows.updateValue(row, forKey: record.id)
                    assert(previousRow == nil, "File Browser results contain duplicate node IDs")
                }
                table = .ids(rows)
            case .nodes(let nodeIndices, let treeStore) where nodeIndices.count < treeStore.backingNodeCapacity / 16:
                var rows: [FileTreeNodeIndex: Int] = [:]
                rows.reserveCapacity(nodeIndices.count)
                try Self.forEachRow(of: nodeIndices, cancellationCheck) { row, index in rows[index] = row }
                table = .nodes(rows, in: treeStore)
            case .nodes(let nodeIndices, let treeStore):
                var rows = [UInt32](repeating: Self.noRow, count: treeStore.backingNodeCapacity)
                try Self.forEachRow(of: nodeIndices, cancellationCheck) { row, index in rows[Int(index.rawValue)] = UInt32(row) }
                table = .allNodes(rows, in: treeStore)
            }
        }

        private static func forEachRow<Element>(
            of elements: [Element],
            _ cancellationCheck: () throws -> Void,
            _ body: (Int, Element) -> Void
        ) rethrows {
            for (row, element) in elements.enumerated() {
                if row.isMultiple(of: 256) { try cancellationCheck() }
                body(row, element)
            }
            try cancellationCheck()
        }

        subscript(id: FileNodeRecord.ID) -> Int? {
            switch table {
            case .ids(let rows):
                return rows[id]
            case .nodes(let rows, let treeStore):
                return treeStore.nodeIndex(id: id).flatMap { rows[$0] }
            case .allNodes(let rows, let treeStore):
                guard let index = treeStore.nodeIndex(id: id) else { return nil }
                let row = rows[Int(index.rawValue)]
                return row == Self.noRow ? nil : Int(row)
            }
        }
    }
}
