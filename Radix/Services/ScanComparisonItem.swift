import Foundation

/// What the list can sort by, for a single change and for a folder with changes inside.
nonisolated protocol ScanComparisonSortable {
    var id: String { get }
    var name: String { get }
    var relativePath: String { get }
    var changeSortRank: Int { get }
    var itemKind: String { get }
    var beforeAllocatedSize: Int64? { get }
    var afterAllocatedSize: Int64? { get }
    var increasedAllocatedSize: Int64 { get }
    var reclaimedAllocatedSize: Int64 { get }
    var allocatedDelta: Int64 { get }
}

nonisolated extension ScanComparisonSortable {
    var grossChangedAllocatedSize: Int64 {
        ScanIntegerMath.saturatingAdd(increasedAllocatedSize, reclaimedAllocatedSize)
    }
}

nonisolated extension ScanComparisonRow: ScanComparisonSortable {
    var changeSortRank: Int { kind.sortRank }
    var increasedAllocatedSize: Int64 { max(allocatedDelta, 0) }
    var reclaimedAllocatedSize: Int64 { max(-allocatedDelta, 0) }
}

/// One line of the comparison: something that changed, or a folder with changes inside.
nonisolated struct ScanComparisonItem: Identifiable, Equatable, Sendable, ScanComparisonSortable {
    /// Relative to the scanned folder. A comparison has only one change for each path.
    let relativePath: String
    let name: String
    /// Nil for a folder that both scans have, which only its contents changed.
    let kind: ScanComparisonChangeKind?
    let beforeNode: FileNodeRecord?
    let afterNode: FileNodeRecord?
    let beforeAllocatedSize: Int64?
    let afterAllocatedSize: Int64?
    let increasedAllocatedSize: Int64
    let reclaimedAllocatedSize: Int64
    let changeCount: Int
    let movedFromRelativePath: String?
    /// Whether there are changes to look at inside.
    let isOpenable: Bool
    let itemKind: String

    var id: String { relativePath }

    init(row: ScanComparisonRow) {
        relativePath = row.relativePath
        name = row.name
        kind = row.kind
        beforeNode = row.beforeNode
        afterNode = row.afterNode
        beforeAllocatedSize = row.beforeAllocatedSize
        afterAllocatedSize = row.afterAllocatedSize
        increasedAllocatedSize = row.increasedAllocatedSize
        reclaimedAllocatedSize = row.reclaimedAllocatedSize
        changeCount = 1
        movedFromRelativePath = row.movedFromRelativePath
        isOpenable = false
        itemKind = row.itemKind
    }

    init(
        aggregate: ScanComparisonAggregateChange,
        in rows: [ScanComparisonRow],
        changeKinds: Set<ScanComparisonChangeKind>
    ) {
        // The change of the item itself, if that is what changed.
        let row = aggregate.rowIndex.map { rows[$0] }
        relativePath = aggregate.relativePath
        name = aggregate.name
        kind = aggregate.directChangeKind
        beforeNode = row?.beforeNode ?? aggregate.beforeNode
        afterNode = row?.afterNode ?? aggregate.afterNode
        beforeAllocatedSize = row?.beforeAllocatedSize ?? aggregate.beforeNode?.allocatedSize
        afterAllocatedSize = row?.afterAllocatedSize ?? aggregate.afterNode?.allocatedSize
        if changeKinds.count == ScanComparisonChangeKind.allCases.count {
            increasedAllocatedSize = aggregate.increasedAllocatedSize
            reclaimedAllocatedSize = aggregate.reclaimedAllocatedSize
            changeCount = aggregate.affectedCount
        } else {
            increasedAllocatedSize = aggregate.increasedAllocatedSize(for: changeKinds)
            reclaimedAllocatedSize = aggregate.reclaimedAllocatedSize(for: changeKinds)
            changeCount = changeKinds.reduce(0) { $0 + aggregate.changeCount(for: $1) }
        }
        movedFromRelativePath = row?.movedFromRelativePath
        isOpenable = !aggregate.childPaths.isEmpty
        itemKind = row?.itemKind ?? (aggregate.afterNode ?? aggregate.beforeNode)?.itemKind ?? ""
    }

    var allocatedDelta: Int64 { increasedAllocatedSize - reclaimedAllocatedSize }

    var changeSortRank: Int { kind?.sortRank ?? ScanComparisonChangeKind.allCases.count }

    var displayNode: FileNodeRecord? { afterNode ?? beforeNode }

    var isDirectory: Bool { displayNode?.isDirectory ?? isOpenable }

    /// The folder this is in, or an empty path for the scanned folder.
    var parentPath: String {
        guard let slash = relativePath.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
        return String(relativePath[..<slash])
    }
}

/// The lines of the list, in order. The changes of a large comparison stay where they are, and
/// become items only when the list asks for them.
nonisolated struct ScanComparisonListing: RandomAccessCollection, Sendable {
    private enum Storage: Sendable {
        case items([ScanComparisonItem])
        case rows([ScanComparisonRow], order: [Int])
    }

    private let storage: Storage
    /// The largest amount that one item added or freed, for the bars.
    let largestAmount: Int64

    static let empty = ScanComparisonListing(items: [])

    init(items: [ScanComparisonItem]) {
        storage = .items(items)
        largestAmount = items.reduce(0) { Swift.max($0, $1.increasedAllocatedSize, $1.reclaimedAllocatedSize) }
    }

    init(rows: [ScanComparisonRow], order: [Int]) {
        storage = .rows(rows, order: order)
        largestAmount = order.reduce(0) { Swift.max($0, abs(rows[$1].allocatedDelta)) }
    }

    var startIndex: Int { 0 }

    var endIndex: Int {
        switch storage {
        case .items(let items): items.count
        case .rows(_, let order): order.count
        }
    }

    subscript(position: Int) -> ScanComparisonItem {
        switch storage {
        case .items(let items): items[position]
        case .rows(let rows, let order): ScanComparisonItem(row: rows[order[position]])
        }
    }

    /// The same lines in another order.
    func sorted(
        using sortOrder: [ScanComparisonRowComparator],
        cancellationCheck: CancellationCheck
    ) throws -> ScanComparisonListing {
        switch storage {
        case .items(let items):
            return ScanComparisonListing(items: try ScanComparisonRowComparator.sorted(
                items, using: sortOrder, cancellationCheck: cancellationCheck
            ))
        case .rows(let rows, var order):
            return ScanComparisonListing(rows: rows, order: try ScanComparisonRowComparator.sort(
                &order, of: rows, using: sortOrder, cancellationCheck: cancellationCheck
            ))
        }
    }
}
