import Foundation

nonisolated struct DiskMapColorBranch {
    let id: String
    let index: Int
}

/// Gives each item of the folder on screen its own color, so the list of its contents
/// can serve as the map's legend.
///
/// An item asks for the color its ID hashes to and moves on to the next free one if
/// another item has it. The largest items choose in the order of their IDs, not of their
/// sizes, so they keep their colors when a rescan ranks them differently.
nonisolated struct DiskMapColorBranchContext {
    private let indexByID: [String: Int]

    /// - Parameters:
    ///   - visibleNodeIDs: The items drawn on their own, largest first.
    ///   - children: Everything in the folder, largest first. The largest items choose a color even
    ///     if they aren't drawn, so that the others have the same one in every map of the folder.
    init(
        visibleNodeIDs: some Sequence<String>,
        children: [FileNodeRecord] = [],
        cancellationCheck: () throws -> Void
    ) rethrows {
        let colorCount = DiskMapPalette.hues.count
        var indexByID: [String: Int] = [:]
        var uses = [Int](repeating: 0, count: colorCount)

        func assignColor(to id: String, besides neighbor: Int?) {
            let preferred = DiskMapPalette.preferredIndex(for: id)
            let candidates = (0..<colorCount)
                .map { (preferred + $0) % colorCount }
                .filter { $0 != neighbor }
            let fewestUses = candidates.map { uses[$0] }.min()
            let index = candidates.first { uses[$0] == fewestUses } ?? preferred
            indexByID[id] = index
            uses[index] += 1
        }

        var ids: [String] = []
        for id in visibleNodeIDs {
            try cancellationCheck()
            if !DiskMapFreeSpaceVisualization.isCapacityNodeID(id) { ids.append(id) }
        }
        if ids.count < colorCount {
            let visibleIDs = Set(ids)
            ids += children.lazy.map(\.id)
                .filter { !visibleIDs.contains($0) && !DiskMapFreeSpaceVisualization.isCapacityNodeID($0) }
                .prefix(colorCount - ids.count)
        }
        for id in ids.prefix(colorCount).sorted() {
            assignColor(to: id, besides: nil)
        }
        // From here on the colors repeat, but never side by side.
        for (previousID, id) in zip(ids.dropFirst(colorCount - 1), ids.dropFirst(colorCount)) {
            try cancellationCheck()
            assignColor(to: id, besides: indexByID[previousID])
        }
        self.indexByID = indexByID
    }

    func branch(forNodeID nodeID: String?) -> DiskMapColorBranch? {
        guard let nodeID, let index = indexByID[nodeID] else { return nil }
        return DiskMapColorBranch(id: nodeID, index: index)
    }
}

/// The hues both disk maps share.
nonisolated enum DiskMapPalette {
    static let hues: [Double] = [
        0.58, // blue
        0.08, // orange
        0.38, // green
        0.76, // purple
        0.49, // teal
        0.94, // pink
        0.14, // yellow
        0.66  // indigo
    ]

    /// Indigo is dark at full strength. Softening it keeps its small segments, and its
    /// mark in the list, visible on a dark window.
    static func saturationScale(at index: Int) -> Double {
        index % hues.count == hues.count - 1 ? 0.76 : 1
    }

    static func hue(at index: Int) -> Double {
        hues[index % hues.count]
    }

    static func preferredIndex(for key: String) -> Int {
        // Paths that differ only in their last letters also differ only in the hash's
        // low bits. Mix them so that siblings spread over the palette.
        var hash = DiskMapColorMath.stableHash(for: key)
        hash ^= hash >> 33
        hash &*= 0xff51_afd7_ed55_8ccd
        hash ^= hash >> 33
        return Int(hash % UInt64(hues.count))
    }
}
