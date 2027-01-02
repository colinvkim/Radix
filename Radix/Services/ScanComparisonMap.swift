import CoreGraphics
import Foundation
import SwiftUI

/// The map of a comparison has two sides: the space that became free, and the space that was added.
nonisolated enum ScanComparisonSide: String, CaseIterable, Sendable {
    case freed = "-"
    case added = "+"

    func amount(of change: ScanComparisonAggregateChange, for kinds: Set<ScanComparisonChangeKind>) -> Int64 {
        let includesAll = kinds.count == ScanComparisonChangeKind.allCases.count
        return switch self {
        case .freed: includesAll ? change.reclaimedAllocatedSize : change.reclaimedAllocatedSize(for: kinds)
        case .added: includesAll ? change.increasedAllocatedSize : change.increasedAllocatedSize(for: kinds)
        }
    }

    /// A folder can be on both sides, so its tiles need different IDs.
    func nodeID(for path: String) -> String { rawValue + path }

    // A path can start with an accent, which would become one character with the sign.
    static func path(ofNodeID nodeID: String) -> String { String(nodeID.unicodeScalars.dropFirst()) }

    init?(nodeID: String) {
        self.init(rawValue: String(nodeID.unicodeScalars.prefix(1)))
    }
}

/// How much each kind of change freed and added in a folder.
nonisolated struct ScanComparisonTotals: Equatable, Sendable {
    struct Amounts: Equatable, Sendable {
        var count = 0
        var freed: Int64 = 0
        var added: Int64 = 0
    }

    private(set) var byKind: [ScanComparisonChangeKind: Amounts] = [:]

    /// The totals of a whole comparison. Looks at every change, so keep the result.
    init(rows: [ScanComparisonRow]) {
        for row in rows {
            let delta = row.allocatedDelta
            byKind[row.kind, default: Amounts()].count += 1
            if delta > 0 {
                byKind[row.kind]!.added = ScanIntegerMath.saturatingAdd(byKind[row.kind]!.added, delta)
            } else if delta < 0 {
                byKind[row.kind]!.freed = ScanIntegerMath.saturatingAdd(byKind[row.kind]!.freed, abs(delta))
            }
        }
    }

    init(folder: ScanComparisonAggregateChange) {
        for kind in ScanComparisonChangeKind.allCases where folder.changeCount(for: kind) > 0 {
            byKind[kind] = Amounts(
                count: folder.changeCount(for: kind),
                freed: folder.reclaimedAllocatedSize(for: [kind]),
                added: folder.increasedAllocatedSize(for: [kind])
            )
        }
    }

    func amount(on side: ScanComparisonSide, for kinds: Set<ScanComparisonChangeKind>) -> Int64 {
        byKind.reduce(0) { sum, entry in
            guard kinds.contains(entry.key) else { return sum }
            return ScanIntegerMath.saturatingAdd(sum, side == .freed ? entry.value.freed : entry.value.added)
        }
    }

    enum EmptyMapReason: Equatable, Sendable {
        case hiddenByFilter
        case onlyMoved
        case noSpaceChanged
    }

    /// Why nothing was freed or added by changes of these kinds.
    func emptyMapReason(for kinds: Set<ScanComparisonChangeKind>) -> EmptyMapReason {
        let matching = kinds.filter { byKind[$0, default: Amounts()].count > 0 }
        if matching.isEmpty { return .hiddenByFilter }
        return matching == [.moved] ? .onlyMoved : .noSpaceChanged
    }
}

/// One side of a comparison as a tree in which every size is an amount of change.
nonisolated struct ScanComparisonSideTree: TreemapTreeReading {
    let tree: ScanComparisonChangeTree
    let side: ScanComparisonSide
    let changeKinds: Set<ScanComparisonChangeKind>

    func node(id: String?) -> FileNodeRecord? {
        guard let id else { return nil }
        let path = ScanComparisonSide.path(ofNodeID: id)
        guard let change = tree.nodesByPath[path] else {
            return path.isEmpty ? record(path: path, name: "", amount: 0, isFolder: true) : nil
        }
        return record(for: change)
    }

    func children(of id: String?, cancellationCheck: () throws -> Void) throws -> [FileNodeRecord] {
        guard let id else { return [] }
        var children: [FileNodeRecord] = []
        for path in tree.childPaths(of: ScanComparisonSide.path(ofNodeID: id)) {
            try cancellationCheck()
            guard let change = tree.nodesByPath[path], let record = record(for: change) else { continue }
            children.append(record)
        }
        return children
    }

    private func record(for change: ScanComparisonAggregateChange) -> FileNodeRecord? {
        let amount = side.amount(of: change, for: changeKinds)
        guard amount > 0 else { return nil }
        return record(path: change.relativePath, name: change.name, amount: amount, isFolder: !change.childPaths.isEmpty)
    }

    private func record(path: String, name: String, amount: Int64, isFolder: Bool) -> FileNodeRecord {
        FileNodeRecord(
            id: side.nodeID(for: path), url: nil, name: name,
            isDirectory: isFolder, isSymbolicLink: false,
            allocatedSize: amount, logicalSize: amount, descendantFileCount: 0, lastModified: nil,
            isPackage: false, isAccessible: true, isSelfAccessible: true, isSynthetic: false, isAutoSummarized: false
        )
    }
}

/// Divides the map between its two sides. Their widths show how much was freed and added.
nonisolated struct ScanComparisonMapGeometry: Equatable, Sendable {
    struct Side: Equatable, Sendable {
        let side: ScanComparisonSide
        let amount: Int64
        let heading: CGRect
        let chart: CGRect
    }

    static let headingHeight: CGFloat = 24
    static let gap: CGFloat = 10
    /// Enough for the heading.
    static let minimumSideWidth: CGFloat = 132

    let sides: [Side]

    init(content: CGRect, freed: Int64, added: Int64) {
        let amounts = [(ScanComparisonSide.freed, freed), (.added, added)].filter { $0.1 > 0 }
        let width = max(content.width - Self.gap * CGFloat(max(amounts.count - 1, 0)), 1)
        let total = amounts.reduce(0.0) { $0 + Double($1.1) }
        let minimum = min(Self.minimumSideWidth, width / 2)
        var x = content.minX
        sides = amounts.map { side, amount in
            let share = width * CGFloat(Double(amount) / total)
            let sideWidth = amounts.count == 1 ? width : min(max(share, minimum), width - minimum)
            defer { x += sideWidth + Self.gap }
            let headingHeight = min(Self.headingHeight, content.height)
            return Side(
                side: side,
                amount: amount,
                heading: CGRect(x: x, y: content.minY, width: sideWidth, height: headingHeight),
                chart: CGRect(
                    x: x, y: content.minY + headingHeight,
                    width: sideWidth, height: max(content.height - headingHeight, 1)
                )
            )
        }
    }
}

nonisolated struct ScanComparisonMapRequest: Equatable, Sendable {
    let comparison: ScanComparison
    let folderPath: String
    let changeKinds: Set<ScanComparisonChangeKind>
    let depthLimit: Int
    /// All changes in the folder, of every kind.
    let totals: ScanComparisonTotals

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    /// Everything but the size.
    var id: String {
        let kinds = ScanComparisonChangeKind.allCases.filter(changeKinds.contains).map(\.rawValue).joined(separator: ",")
        return "\(comparison.id)|\(kinds)|\(depthLimit)|\(folderPath)"
    }

    func amount(on side: ScanComparisonSide) -> Int64 {
        totals.amount(on: side, for: changeKinds)
    }
}

nonisolated enum ScanComparisonMapLayout {
    @concurrent
    static func layoutInBackground(
        for request: ScanComparisonMapRequest,
        size: CGSize
    ) async throws -> TreemapChartLayout {
        try layout(for: request, size: size, cancellationCheck: Task.checkCancellation)
    }

    static func layout(
        for request: ScanComparisonMapRequest,
        size: CGSize,
        cancellationCheck: () throws -> Void
    ) throws -> TreemapChartLayout {
        guard size.width > 0, size.height > 0 else { return .empty }
        let geometry = ScanComparisonMapGeometry(
            content: CGRect(origin: .zero, size: size),
            freed: request.amount(on: .freed),
            added: request.amount(on: .added)
        )
        var segments: [TreemapSegment] = []
        for side in geometry.sides {
            let tree = ScanComparisonSideTree(
                tree: request.comparison.changeTree, side: side.side, changeKinds: request.changeKinds
            )
            segments += try TreemapLayout.segments(
                in: tree,
                rootID: side.side.nodeID(for: request.folderPath),
                depthLimit: request.depthLimit,
                size: side.chart.size,
                cancellationCheck: cancellationCheck
            ).map { $0.placed(in: side.chart, of: size) }
        }
        return try TreemapChartLayout(
            segments: segments,
            color: ScanComparisonColorResolver.color,
            sizePrefix: { ScanComparisonSide(nodeID: $0.containerNodeID) == .freed ? "\u{2212}" : "+" },
            cancellationCheck: cancellationCheck
        )
    }
}

private nonisolated extension TreemapSegment {
    /// Moves a tile from its side to the whole map.
    func placed(in frame: CGRect, of size: CGSize) -> TreemapSegment {
        TreemapSegment(
            id: id, nodeID: nodeID, containerNodeID: containerNodeID, label: label,
            rect: CGRect(
                x: (frame.minX + rect.minX * frame.width) / size.width,
                y: (frame.minY + rect.minY * frame.height) / size.height,
                width: rect.width * frame.width / size.width,
                height: rect.height * frame.height / size.height
            ),
            depth: depth, colorToken: colorToken, totalSize: totalSize, isAggregate: isAggregate,
            groupedItemCount: groupedItemCount, showsContainerHeader: showsContainerHeader
        )
    }
}

/// Blue for freed and orange for added, which also stay apart with a color vision deficiency.
/// They leave out red and green, because more space in use isn't an error.
nonisolated enum ScanComparisonColorResolver {
    static func color(for segment: TreemapSegment, appearance: TreemapColorAppearance) -> Color {
        guard let side = ScanComparisonSide(nodeID: segment.containerNodeID) else {
            return TreemapColorResolver.color(for: segment.colorToken, appearance: appearance)
        }
        return components(for: segment.colorToken, side: side, appearance: appearance).color
    }

    /// The color of a side in the heading, the list and the inspector.
    static func color(of side: ScanComparisonSide, appearance: TreemapColorAppearance) -> Color {
        let color: DiskMapColorComponents = switch (side, appearance) {
        case (.freed, .dark): DiskMapColorComponents(hue: 0.565, saturation: 0.69, brightness: 0.78)
        case (.freed, .light): DiskMapColorComponents(hue: 0.57, saturation: 0.70, brightness: 0.78)
        case (.added, .dark): DiskMapColorComponents(hue: 0.07, saturation: 0.73, brightness: 0.86)
        case (.added, .light): DiskMapColorComponents(hue: 0.07, saturation: 0.77, brightness: 0.86)
        }
        return color.color
    }

    static func components(
        for token: SunburstColorToken,
        side: ScanComparisonSide,
        appearance: TreemapColorAppearance
    ) -> DiskMapColorComponents {
        guard token.role == .normal else {
            // Several items, which have no color of their own, but still a side.
            let hue = side == .freed ? 0.57 : 0.068
            return appearance == .dark
                ? DiskMapColorComponents(hue: hue, saturation: 0.24, brightness: 0.4)
                : DiskMapColorComponents(hue: hue, saturation: 0.16, brightness: 0.87)
        }
        let variant = DiskMapColorMath.centered(DiskMapColorMath.stableUnitInterval(for: token.localID))
        let depth = min(Double(token.depth), 7)
        let hue = switch side {
        case .freed: 0.57 + variant * 0.035
        case .added: 0.068 + variant * 0.03
        }
        switch appearance {
        case .dark:
            return DiskMapColorComponents(
                hue: hue,
                saturation: DiskMapColorMath.clamped(0.62 + variant * 0.08 - depth * 0.012, lower: 0.46, upper: 0.7),
                brightness: DiskMapColorMath.clamped(0.66 - depth * 0.024 + variant * 0.05, lower: 0.46, upper: 0.7)
            )
        case .light:
            return DiskMapColorComponents(
                hue: hue,
                saturation: DiskMapColorMath.clamped(0.46 + variant * 0.07 - depth * 0.01, lower: 0.34, upper: 0.54),
                brightness: DiskMapColorMath.clamped(0.93 - depth * 0.022 + variant * 0.03, lower: 0.75, upper: 0.96)
            )
        }
    }
}
