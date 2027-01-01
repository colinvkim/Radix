import Foundation

nonisolated struct ScanComparisonSearchIndex: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let name: String
        let relativePath: String
    }

    private let entryByRowID: [ScanComparisonRow.ID: Entry]

    init(
        rows: [ScanComparisonRow],
        cancellationCheck: CancellationCheck
    ) throws {
        try cancellationCheck()
        var entryByRowID: [ScanComparisonRow.ID: Entry] = [:]
        entryByRowID.reserveCapacity(rows.count)
        let folding = SearchFolding()
        for (offset, row) in rows.enumerated() {
            if offset.isMultiple(of: 256) {
                try cancellationCheck()
            }
            entryByRowID[row.id] = Entry(
                name: folding.normalize(row.name),
                relativePath: folding.normalize(row.relativePath)
            )
        }
        self.entryByRowID = entryByRowID
    }

    func row(_ row: ScanComparisonRow, matches normalizedQuery: String) -> Bool {
        guard let entry = entryByRowID[row.id] else { return false }
        return entry.name.contains(normalizedQuery)
            || entry.relativePath.contains(normalizedQuery)
    }
}

/// Sorts comparison evidence independently from the service that constructs it.
nonisolated struct ScanComparisonRowComparator: Equatable, SortComparator, Sendable {
    enum Field: Equatable, Sendable {
        case changeKind
        case relativePath
        case beforeAllocatedSize
        case afterAllocatedSize
        case increase
        case decrease
        case allocatedDelta
        case grossChange
        case itemKind
    }

    static let defaultOrder = ScanComparisonRowComparator(field: .grossChange, order: .reverse)
    static let defaultSortOrder = [defaultOrder]

    static func sorted<Item: ScanComparisonSortable>(
        _ items: [Item],
        using comparators: [ScanComparisonRowComparator],
        cancellationCheck: () throws -> Void
    ) rethrows -> [Item] {
        guard !comparators.isEmpty else { return items }
        let textOrder = ApproximateTextOrder.current(forComparing: items.count)
        return try CancellableSort.sortedByIndex(items, cancellationCheck: cancellationCheck) {
            sortsBefore($0, $1, using: comparators, textOrder: textOrder)
        }
    }

    /// Sorts indices of `items`, which stay where they are.
    static func sort<Item: ScanComparisonSortable>(
        _ indices: inout [Int],
        of items: [Item],
        using comparators: [ScanComparisonRowComparator],
        cancellationCheck: () throws -> Void
    ) rethrows -> [Int] {
        guard !comparators.isEmpty else { return indices }
        let textOrder = ApproximateTextOrder.current(forComparing: indices.count)
        return try CancellableSort.sorted(&indices, cancellationCheck: cancellationCheck) {
            sortsBefore(items[$0], items[$1], using: comparators, textOrder: textOrder)
        }
    }

    let field: Field
    var order: SortOrder = .forward

    func compare(_ lhs: ScanComparisonItem, _ rhs: ScanComparisonItem) -> ComparisonResult {
        compare(lhs, rhs, textOrder: nil)
    }

    private func compare(
        _ lhs: some ScanComparisonSortable,
        _ rhs: some ScanComparisonSortable,
        textOrder: ApproximateTextOrder?
    ) -> ComparisonResult {
        let result: ComparisonResult = switch field {
        case .changeKind:
            FileNodeSortComparison.compare(lhs.changeSortRank, rhs.changeSortRank)
        case .relativePath:
            textOrder.localizedStandardCompare(lhs.relativePath, rhs.relativePath)
        case .beforeAllocatedSize:
            FileNodeSortComparison.compareOptional(lhs.beforeAllocatedSize, rhs.beforeAllocatedSize)
        case .afterAllocatedSize:
            FileNodeSortComparison.compareOptional(lhs.afterAllocatedSize, rhs.afterAllocatedSize)
        case .increase:
            FileNodeSortComparison.compare(lhs.increasedAllocatedSize, rhs.increasedAllocatedSize)
        case .decrease:
            FileNodeSortComparison.compare(lhs.reclaimedAllocatedSize, rhs.reclaimedAllocatedSize)
        case .allocatedDelta:
            FileNodeSortComparison.compare(lhs.allocatedDelta, rhs.allocatedDelta)
        case .grossChange:
            FileNodeSortComparison.compare(lhs.grossChangedAllocatedSize, rhs.grossChangedAllocatedSize)
        case .itemKind:
            textOrder.localizedStandardCompare(lhs.itemKind, rhs.itemKind)
        }

        return FileNodeSortComparison.applying(order, to: result)
    }

    private static func sortsBefore<Item: ScanComparisonSortable>(
        _ lhs: Item,
        _ rhs: Item,
        using comparators: [ScanComparisonRowComparator],
        textOrder: ApproximateTextOrder?
    ) -> Bool {
        for comparator in comparators {
            switch comparator.compare(lhs, rhs, textOrder: textOrder) {
            case .orderedAscending:
                return true
            case .orderedDescending:
                return false
            case .orderedSame:
                continue
            @unknown default:
                continue
            }
        }
        let fallback = FileNodeSortComparison.fallback(
            lhsName: lhs.name,
            lhsID: lhs.relativePath,
            rhsName: rhs.name,
            rhsID: rhs.relativePath,
            textOrder: textOrder
        )
        return fallback == .orderedSame ? lhs.id < rhs.id : fallback == .orderedAscending
    }
}

/// Filters and orders comparison evidence for table presentation.
nonisolated struct ScanComparisonRowQuery: Equatable, Sendable {
    let changeKinds: Set<ScanComparisonChangeKind>
    let searchText: String
    let sortOrder: [ScanComparisonRowComparator]
    /// Limits evidence to one folder, at any depth.
    let pathPrefix: String?

    init(
        changeKinds: Set<ScanComparisonChangeKind> = Set(ScanComparisonChangeKind.allCases),
        searchText: String,
        sortOrder: [ScanComparisonRowComparator],
        pathPrefix: String? = nil
    ) {
        self.changeKinds = changeKinds
        self.searchText = searchText
        self.sortOrder = sortOrder
        self.pathPrefix = pathPrefix
    }

    var hasSearchText: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func hasSameFilters(as other: Self) -> Bool {
        changeKinds == other.changeKinds && searchText == other.searchText && pathPrefix == other.pathPrefix
    }

    func applying(
        to rows: [ScanComparisonRow],
        searchIndex: ScanComparisonSearchIndex? = nil,
        cancellationCheck: CancellationCheck
    ) throws -> [ScanComparisonRow] {
        try matchingIndices(in: rows, searchIndex: searchIndex, cancellationCheck: cancellationCheck).map { rows[$0] }
    }

    /// The indices of the matching rows, in order.
    func matchingIndices(
        in rows: [ScanComparisonRow],
        searchIndex: ScanComparisonSearchIndex? = nil,
        cancellationCheck: CancellationCheck
    ) throws -> [Int] {
        try cancellationCheck()
        let query = SearchNormalizer.normalize(
            searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let prefix = pathPrefix ?? ""
        var indices: [Int] = []
        if query.isEmpty, prefix.isEmpty, changeKinds.count == ScanComparisonChangeKind.allCases.count {
            indices = Array(rows.indices)
        } else {
            for (offset, row) in rows.enumerated() {
                if offset.isMultiple(of: 256) {
                    try cancellationCheck()
                }
                guard changeKinds.contains(row.kind) else { continue }
                guard prefix.isEmpty || row.relativePath == prefix
                        || FilePathContainment.remainder(of: row.relativePath, below: prefix) != nil else {
                    continue
                }
                let matchesSearch = if query.isEmpty {
                    true
                } else if let searchIndex {
                    searchIndex.row(row, matches: query)
                } else {
                    SearchNormalizer.normalize(row.name).contains(query)
                        || SearchNormalizer.normalize(row.relativePath).contains(query)
                }
                if matchesSearch { indices.append(offset) }
            }
        }

        try cancellationCheck()
        guard !sortOrder.isEmpty else { return indices }
        let sortedIndices = try ScanComparisonRowComparator.sort(
            &indices, of: rows, using: sortOrder, cancellationCheck: cancellationCheck
        )
        try cancellationCheck()
        return sortedIndices
    }
}
