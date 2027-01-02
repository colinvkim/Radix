import SwiftUI

/// The two inner rings of a scan's map, small enough to save with every snapshot. It lets Radix
/// draw a snapshot without reading the whole file.
nonisolated struct ScanMapOverview: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        let name: String
        let size: Int64
        /// Only for an item that isn't a file, like System Data, which has no path to get a color from.
        var id: String?
        /// The largest items inside. Empty for a file.
        var items: [Item] = []
    }

    static let maximumItemCount = 12
    /// Anything smaller is too thin to see in a small map.
    private static let minimumShare = 0.01

    let size: Int64
    /// Largest first.
    let items: [Item]

    init(size: Int64, items: [Item]) {
        self.size = size
        self.items = items
    }

    init(_ tree: FileTreeStore) {
        let size = tree.root.allocatedSize
        let minimumSize = max(Int64(Double(size) * Self.minimumShare), 1)

        func largestItems(in id: FileNodeRecord.ID, keeping count: Int = 0) -> [FileNodeRecord] {
            tree.childrenPrefix(of: id, maxCount: Self.maximumItemCount).enumerated()
                .filter { $0.offset < count || $0.element.allocatedSize >= minimumSize }.map(\.element)
        }

        // The colors of the inner ring depend on its largest items, also on those too small to see.
        self.init(size: size, items: largestItems(in: tree.rootID, keeping: DiskMapPalette.hues.count).map { child in
            Item(
                name: child.name, size: child.allocatedSize, id: child.isSynthetic ? child.id : nil,
                items: largestItems(in: child.id).map { Item(name: $0.name, size: $0.allocatedSize) }
            )
        })
    }
}

/// The sizes in an overview by name, so that one map can turn smoothly into another.
nonisolated struct ScanMapOverviewSizes: VectorArithmetic, Sendable {
    struct Key: Hashable, Sendable {
        /// Nil for the whole scan.
        var item: String?
        var child: String?
    }

    private(set) var values: [Key: Double] = [:]

    init(_ overview: ScanMapOverview) {
        values[Key()] = Double(overview.size)
        for item in overview.items {
            values[Key(item: item.name), default: 0] += Double(item.size)
            for child in item.items {
                values[Key(item: item.name, child: child.name), default: 0] += Double(child.size)
            }
        }
    }

    private init(values: [Key: Double]) {
        self.values = values
    }

    static var zero: Self { Self(values: [:]) }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(values: lhs.values.merging(rhs.values, uniquingKeysWith: +))
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        Self(values: lhs.values.merging(rhs.values.mapValues(-), uniquingKeysWith: +))
    }

    mutating func scale(by factor: Double) {
        values = values.mapValues { $0 * factor }
    }

    var magnitudeSquared: Double {
        values.values.reduce(0) { $0 + $1 * $1 }
    }
}

/// Where items go in the maps of two scans, and their colors. Both follow the later scan, so an
/// item looks the same in both maps, and has the color that it has in the workspace.
nonisolated struct ScanMapOverviewStyle: Equatable, Sendable {
    struct Arc: Equatable, Sendable {
        /// 0 is the inner ring.
        let ring: Int
        /// As parts of the circle, clockwise from the top.
        let start: Double
        let end: Double
        let color: DiskMapColorComponents
    }

    private let rootPath: String
    private let ranks: [ScanMapOverviewSizes.Key: Int]
    private let ids: [String: String]
    private let colorIndexes: [String: Int]

    init(later: ScanMapOverview?, rootPath: String) {
        self.rootPath = rootPath
        let items = later?.items ?? []
        var ranks: [ScanMapOverviewSizes.Key: Int] = [:]
        for item in items {
            ranks[.init(item: item.name)] = ranks.count
            for child in item.items { ranks[.init(item: item.name, child: child.name)] = ranks.count }
        }
        self.ranks = ranks
        let ids = Dictionary(
            items.map { ($0.name, $0.id ?? Self.path(of: $0.name, in: rootPath)) }, uniquingKeysWith: { first, _ in first }
        )
        let colors = DiskMapColorBranchContext(
            visibleNodeIDs: items.compactMap { ids[$0.name] }, cancellationCheck: {}
        )
        self.ids = ids
        colorIndexes = ids.compactMapValues { colors.branch(forNodeID: $0)?.index }
    }

    func arcs(for sizes: ScanMapOverviewSizes) -> [Arc] {
        var children: [String: [ScanMapOverviewSizes.Key]] = [:]
        var items: [ScanMapOverviewSizes.Key] = []
        for (key, size) in sizes.values where size > 0 {
            guard let item = key.item else { continue }
            if key.child == nil { items.append(key) } else { children[item, default: []].append(key) }
        }
        let listed = items.reduce(0) { $0 + (sizes.values[$1] ?? 0) }
        let total = max(sizes.values[.init()] ?? 0, listed)

        var arcs: [Arc] = []
        var start = 0.0
        for item in items.sorted(by: isBefore) {
            let name = item.item ?? ""
            let end = start + (sizes.values[item] ?? 0) / total
            arcs.append(Arc(ring: 0, start: start, end: end, color: color(of: item)))
            var childStart = start
            for child in (children[name] ?? []).sorted(by: isBefore) {
                let childEnd = min(childStart + (sizes.values[child] ?? 0) / total, end)
                arcs.append(Arc(ring: 1, start: childStart, end: childEnd, color: color(of: child)))
                childStart = childEnd
            }
            start = end
        }
        if start < 1 {
            // Everything that is too small for a part of its own. In an empty folder that is the whole map.
            arcs.append(Arc(
                ring: 0, start: start, end: 1,
                color: SunburstColorResolver.components(for: .single(id: "", role: .aggregate))
            ))
        }
        return arcs
    }

    /// What is only in the earlier scan comes last.
    private func isBefore(_ lhs: ScanMapOverviewSizes.Key, _ rhs: ScanMapOverviewSizes.Key) -> Bool {
        let ranks = (ranks[lhs] ?? .max, ranks[rhs] ?? .max)
        if ranks.0 != ranks.1 { return ranks.0 < ranks.1 }
        return (lhs.item ?? "", lhs.child ?? "") < (rhs.item ?? "", rhs.child ?? "")
    }

    private func color(of key: ScanMapOverviewSizes.Key) -> DiskMapColorComponents {
        let name = key.item ?? ""
        let path = ids[name] ?? Self.path(of: name, in: rootPath)
        return SunburstColorResolver.components(for: SunburstColorToken(
            branchID: path,
            localID: key.child.map { Self.path(of: $0, in: path) } ?? path,
            branchIndex: colorIndexes[name] ?? DiskMapPalette.preferredIndex(for: path),
            siblingIndex: 0, siblingCount: 1,
            depth: key.child == nil ? 0 : 1,
            role: .normal
        ))
    }

    private static func path(of name: String, in parent: String) -> String {
        parent.hasSuffix("/") ? parent + name : "\(parent)/\(name)"
    }
}
