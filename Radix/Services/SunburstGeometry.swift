import SwiftUI

nonisolated struct SunburstSegment: Identifiable, Hashable, Sendable {
    let id: String
    let nodeID: String?
    let containerNodeID: String
    let label: String
    let startAngle: Angle
    let endAngle: Angle
    var innerRadius: CGFloat
    var outerRadius: CGFloat
    let depth: Int
    let colorToken: SunburstColorToken
    let totalSize: Int64
    let isAggregate: Bool
    /// How many items an aggregate stands for.
    var groupedItemCount: Int?
}

/// Splits the disc between the readout in the middle and the rings around it.
///
/// The outer edge never moves, so opening a shallow folder doesn't shrink the
/// map. Fewer levels leave a larger middle instead of a few very thick rings.
/// Inner rings are thicker because they hold the largest items.
nonisolated struct SunburstRings: Equatable, Sendable {
    nonisolated static let outerRadius: CGFloat = 0.99
    private nonisolated static let innermostRingEmphasis: CGFloat = 0.36

    let centerRadius: CGFloat
    private let edges: [CGFloat]

    nonisolated init(levelCount: Int) {
        let levelCount = max(levelCount, 1)
        centerRadius = switch levelCount {
        case 1: 0.52
        case 2: 0.42
        case 3: 0.38
        default: 0.35
        }

        let available = Self.outerRadius - centerRadius
        let lastIndex = CGFloat(max(levelCount - 1, 1))
        let weights = (0..<levelCount).map { index in
            1 + (Self.innermostRingEmphasis * (1 - (2 * CGFloat(index) / lastIndex)))
        }
        let totalWeight = weights.reduce(0, +)
        var edges = [centerRadius]
        edges.reserveCapacity(levelCount + 1)
        for weight in weights {
            edges.append(edges[edges.count - 1] + (available * weight / totalWeight))
        }
        self.edges = edges
    }

    nonisolated func innerRadius(ofLevel level: Int) -> CGFloat {
        edges[min(level, edges.count - 2)]
    }

    nonisolated func outerRadius(ofLevel level: Int) -> CGFloat {
        edges[min(level + 1, edges.count - 1)]
    }
}

nonisolated enum SunburstLayout {
    typealias CancellationCheck = () throws -> Void

    nonisolated static func segments(
        in treeStore: some DiskMapTreeReading,
        rootID: String,
        depthLimit: Int,
        minimumAngle: Double = .pi / 90
    ) -> [SunburstSegment] {
        (try? segments(
            in: treeStore,
            rootID: rootID,
            depthLimit: depthLimit,
            minimumAngle: minimumAngle,
            cancellationCheck: {}
        )) ?? []
    }

    nonisolated static func segments(
        in treeStore: some DiskMapTreeReading,
        rootID: String,
        depthLimit: Int,
        minimumAngle: Double = .pi / 90,
        cancellationCheck: CancellationCheck
    ) throws -> [SunburstSegment] {
        guard depthLimit > 0 else { return [] }
        try cancellationCheck()
        guard let root = treeStore.node(id: rootID) else { return [] }

        let rootChildren = try treeStore.children(of: root.id, cancellationCheck: cancellationCheck)
        let visibleChildren = rootChildren.isEmpty ? [root] : rootChildren
        let denominator = max(Double(root.allocatedSize), Double(visibleChildren.count))

        var result: [SunburstSegment] = []
        try appendSegments(
            in: treeStore,
            children: visibleChildren,
            parentID: root.id,
            parentDenominator: denominator,
            startAngle: 0,
            endAngle: .pi * 2,
            depth: 0,
            depthLimit: depthLimit,
            branchContext: nil,
            colorBranchContext: nil,
            minimumAngle: minimumAngle,
            cancellationCheck: cancellationCheck,
            into: &result
        )

        // Ring sizes depend on how many levels were actually found.
        let rings = SunburstRings(levelCount: (result.lazy.map(\.depth).max() ?? 0) + 1)
        for index in result.indices {
            let level = result[index].depth
            result[index].innerRadius = rings.innerRadius(ofLevel: level)
            result[index].outerRadius = rings.outerRadius(ofLevel: level)
        }
        return result
    }

    private nonisolated static func appendSegments(
        in treeStore: some DiskMapTreeReading,
        children: [FileNodeRecord],
        parentID: FileNodeRecord.ID,
        parentDenominator: Double,
        startAngle: Double,
        endAngle: Double,
        depth: Int,
        depthLimit: Int,
        branchContext: DiskMapColorBranch?,
        colorBranchContext: DiskMapColorBranchContext?,
        minimumAngle: Double,
        cancellationCheck: CancellationCheck,
        into segments: inout [SunburstSegment]
    ) throws {
        guard depth < depthLimit else { return }

        try cancellationCheck()
        var effectiveChildTotal = 0.0
        for start in stride(from: 0, to: children.count, by: 256) {
            try cancellationCheck()
            let end = min(start + 256, children.count)
            effectiveChildTotal = children[start..<end].reduce(effectiveChildTotal) { total, child in
                total + Double(max(child.allocatedSize, 1))
            }
        }
        let safeDenominator = max(parentDenominator, effectiveChildTotal)
        let totalAngle = endAngle - startAngle
        let grouped = try groupedChildren(
            children,
            denominator: safeDenominator,
            totalAngle: totalAngle,
            minimumAngle: minimumAngle,
            cancellationCheck: cancellationCheck
        )

        let colorBranchContext = try colorBranchContext ?? DiskMapColorBranchContext(
            visibleNodeIDs: grouped.lazy.compactMap(\.nodeID),
            children: children,
            cancellationCheck: cancellationCheck
        )
        var cursor = startAngle
        for entry in grouped {
            try cancellationCheck()
            let proportion = Double(entry.layoutWeight) / safeDenominator
            let segmentEnd = cursor + (totalAngle * proportion)
            let branch = branchContext ?? colorBranchContext.branch(forNodeID: entry.nodeID)
                ?? DiskMapColorBranch(id: entry.colorID, index: 0)
            let colorToken = SunburstColorToken(
                branchID: branch.id,
                localID: entry.colorID,
                branchIndex: branch.index,
                siblingIndex: 0,
                siblingCount: 1,
                depth: depth,
                role: SunburstColorRole(nodeID: entry.nodeID, isAggregate: entry.isAggregate)
            )
            let segment = SunburstSegment(
                id: entry.id,
                nodeID: entry.nodeID,
                containerNodeID: parentID,
                label: entry.label,
                startAngle: .radians(cursor),
                endAngle: .radians(segmentEnd),
                innerRadius: 0,
                outerRadius: 0,
                depth: depth,
                colorToken: colorToken,
                totalSize: entry.totalSize,
                isAggregate: entry.isAggregate,
                groupedItemCount: entry.groupedItemCount
            )
            segments.append(segment)

            if let node = entry.node,
               depth + 1 < depthLimit,
               node.isDirectory,
               node.allocatedSize > 0 {
                let childNodes = try treeStore.children(of: node.id, cancellationCheck: cancellationCheck)
                guard !childNodes.isEmpty else {
                    cursor = segmentEnd
                    continue
                }

                try appendSegments(
                    in: treeStore,
                    children: childNodes,
                    parentID: node.id,
                    parentDenominator: Double(node.allocatedSize),
                    startAngle: cursor,
                    endAngle: segmentEnd,
                    depth: depth + 1,
                    depthLimit: depthLimit,
                    branchContext: branch,
                    colorBranchContext: colorBranchContext,
                    minimumAngle: minimumAngle,
                    cancellationCheck: cancellationCheck,
                    into: &segments
                )
            }

            cursor = segmentEnd
        }
    }

    private nonisolated static func groupedChildren(
        _ children: [FileNodeRecord],
        denominator: Double,
        totalAngle: Double,
        minimumAngle: Double,
        cancellationCheck: CancellationCheck
    ) throws -> [GroupEntry] {
        let (visible, grouped) = try DiskMapChildGrouping.group(
            children,
            cancellationCheck: cancellationCheck
        ) { child in
            totalAngle * (Double(max(child.allocatedSize, 1)) / max(denominator, 1)) < minimumAngle
                && !DiskMapFreeSpaceVisualization.isCapacity(child)
        }
        var entries = visible.map(entry(for:))
        if let grouped {
            let aggregateID = "aggregate-\(children[0].id)"
            entries.append(GroupEntry(
                id: aggregateID,
                nodeID: nil,
                label: String(localized: "Smaller Items", comment: "Disk map group for items too small to display individually."),
                totalSize: grouped.size,
                layoutWeight: grouped.layoutWeight,
                isAggregate: true,
                groupedItemCount: grouped.count,
                colorID: aggregateID,
                node: nil
            ))
        }
        // Free space closes the circle, so the items run clockwise from the top in the
        // same order as the list.
        if let index = entries.firstIndex(where: { $0.node.map(DiskMapFreeSpaceVisualization.isFreeSpace) == true }) {
            entries.append(entries.remove(at: index))
        }
        return entries
    }

    private nonisolated static func entry(for node: FileNodeRecord) -> GroupEntry {
        GroupEntry(
            id: node.id,
            nodeID: node.id,
            label: node.displayName,
            totalSize: max(node.allocatedSize, 0),
            layoutWeight: max(node.allocatedSize, 1),
            isAggregate: false,
            groupedItemCount: nil,
            colorID: node.id,
            node: node
        )
    }

    private nonisolated struct GroupEntry {
        let id: String
        let nodeID: String?
        let label: String
        let totalSize: Int64
        let layoutWeight: Int64
        let isAggregate: Bool
        let groupedItemCount: Int?
        let colorID: String
        let node: FileNodeRecord?
    }
}

enum SunburstRenderer {
    nonisolated static func path(for segment: SunburstSegment, in size: CGSize) -> Path {
        path(for: segment, outerRadius: segment.outerRadius, in: size)
    }

    /// A segment together with everything it contains.
    nonisolated static func branchPath(for segment: SunburstSegment, in size: CGSize) -> Path {
        path(for: segment, outerRadius: 1, in: size)
    }

    nonisolated static func discPath(in size: CGSize) -> Path {
        let side = min(size.width, size.height)
        return Path(ellipseIn: CGRect(
            x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side
        ))
    }

    private nonisolated static func path(
        for segment: SunburstSegment,
        outerRadius: CGFloat,
        in size: CGSize
    ) -> Path {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let maxRadius = min(size.width, size.height) / 2
        let innerRadius = maxRadius * segment.innerRadius
        let outerRadius = maxRadius * outerRadius

        let start = segment.startAngle.radians - (.pi / 2)
        let end = segment.endAngle.radians - (.pi / 2)

        var path = Path()
        path.addArc(
            center: center,
            radius: outerRadius,
            startAngle: .radians(start),
            endAngle: .radians(end),
            clockwise: false
        )
        path.addArc(
            center: center,
            radius: innerRadius,
            startAngle: .radians(end),
            endAngle: .radians(start),
            clockwise: true
        )
        path.closeSubpath()
        return path
    }
}

nonisolated enum SunburstCenterHitTester {
    nonisolated static func contains(
        point: CGPoint,
        in size: CGSize,
        radius: CGFloat
    ) -> Bool {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let maxRadius = min(size.width, size.height) / 2
        guard maxRadius > 0, radius > 0 else { return false }

        let dx = point.x - center.x
        let dy = point.y - center.y
        let distance = sqrt((dx * dx) + (dy * dy))
        return (distance / maxRadius) < radius
    }
}

nonisolated final class SunburstSegmentIndex: Sendable {
    private struct NodeEntry: Sendable {
        let segment: SunburstSegment
        let layoutIndex: Int
    }

    let depths: [Int]
    let segmentCount: Int

    private let segmentsByDepth: [Int: [SunburstSegment]]
    private let segmentByID: [SunburstSegment.ID: SunburstSegment]
    private let nodeEntryByID: [String: NodeEntry]
    private let groupByFolderID: [String: SunburstSegment]

    nonisolated init(segments: [SunburstSegment]) {
        var segmentsByDepth: [Int: [SunburstSegment]] = [:]
        var segmentByID: [SunburstSegment.ID: SunburstSegment] = [:]
        segmentByID.reserveCapacity(segments.count)
        var nodeEntryByID: [String: NodeEntry] = [:]
        nodeEntryByID.reserveCapacity(segments.count)
        var groupByFolderID: [String: SunburstSegment] = [:]
        for (index, segment) in segments.enumerated() {
            segmentsByDepth[segment.depth, default: []].append(segment)
            segmentByID[segment.id] = segment
            if segment.isAggregate { groupByFolderID[segment.containerNodeID] = segment }
            if let nodeID = segment.nodeID {
                nodeEntryByID[nodeID] = NodeEntry(
                    segment: segment,
                    layoutIndex: index
                )
            }
        }

        depths = segmentsByDepth.keys.sorted()
        segmentCount = segments.count
        self.segmentsByDepth = segmentsByDepth
        self.segmentByID = segmentByID
        self.nodeEntryByID = nodeEntryByID
        self.groupByFolderID = groupByFolderID
    }

    /// The folder's items that are too small to draw on their own.
    nonisolated func group(inFolder folderID: String) -> SunburstSegment? {
        groupByFolderID[folderID]
    }

    nonisolated func segments(atDepth depth: Int) -> [SunburstSegment] {
        segmentsByDepth[depth] ?? []
    }

    nonisolated func segment(id: SunburstSegment.ID) -> SunburstSegment? {
        segmentByID[id]
    }

    nonisolated func segment(nodeID: String) -> SunburstSegment? {
        nodeEntryByID[nodeID]?.segment
    }

    nonisolated func indexedSegment(
        nodeID: String
    ) -> (layoutIndex: Int, segment: SunburstSegment)? {
        guard let entry = nodeEntryByID[nodeID] else { return nil }
        return (entry.layoutIndex, entry.segment)
    }
}

nonisolated struct SunburstHitTestIndex: Sendable {
    private let rings: [Ring]

    nonisolated init(segmentIndex: SunburstSegmentIndex) {
        rings = segmentIndex.depths.map { depth in
            Ring(segments: segmentIndex.segments(atDepth: depth))
        }
    }

    nonisolated func segment(at point: CGPoint, in size: CGSize) -> SunburstSegment? {
        guard !rings.isEmpty else { return nil }

        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let dx = point.x - center.x
        let dy = point.y - center.y
        let maxRadius = min(size.width, size.height) / 2
        guard maxRadius > 0 else { return nil }

        let distance = sqrt((dx * dx) + (dy * dy))
        let normalizedDistance = distance / maxRadius
        guard let ring = rings.first(where: { $0.contains(normalizedDistance) }) else {
            return nil
        }

        var radians = atan2(dy, dx) + (.pi / 2)
        if radians < 0 {
            radians += (.pi * 2)
        }

        return ring.segment(containing: radians)
    }

    private struct Ring: Sendable {
        let minInnerRadius: CGFloat
        let maxOuterRadius: CGFloat
        let segments: [SunburstSegment]

        nonisolated init(segments: [SunburstSegment]) {
            self.segments = segments.sorted { lhs, rhs in
                lhs.startAngle.radians < rhs.startAngle.radians
            }

            var minInnerRadius = CGFloat.greatestFiniteMagnitude
            var maxOuterRadius: CGFloat = 0
            for segment in segments {
                minInnerRadius = min(minInnerRadius, segment.innerRadius)
                maxOuterRadius = max(maxOuterRadius, segment.outerRadius)
            }

            self.minInnerRadius = minInnerRadius == .greatestFiniteMagnitude ? 0 : minInnerRadius
            self.maxOuterRadius = maxOuterRadius
        }

        nonisolated func contains(_ normalizedDistance: CGFloat) -> Bool {
            normalizedDistance >= minInnerRadius && normalizedDistance <= maxOuterRadius
        }

        nonisolated func segment(containing radians: Double) -> SunburstSegment? {
            guard !segments.isEmpty else { return nil }

            var lowerBound = 0
            var upperBound = segments.count
            while lowerBound < upperBound {
                let midpoint = lowerBound + ((upperBound - lowerBound) / 2)
                if segments[midpoint].startAngle.radians <= radians {
                    lowerBound = midpoint + 1
                } else {
                    upperBound = midpoint
                }
            }

            let candidate = segments[max(lowerBound - 1, 0)]
            guard radians >= candidate.startAngle.radians,
                  radians <= candidate.endAngle.radians else {
                return nil
            }
            return candidate
        }
    }
}
