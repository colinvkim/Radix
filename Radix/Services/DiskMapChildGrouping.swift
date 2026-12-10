nonisolated struct DiskMapGroupedChildren {
    var count = 0
    var size: Int64 = 0
    var layoutWeight: Int64 = 0
}

nonisolated enum DiskMapChildGrouping {
    /// Splits children into those drawn on their own and those folded into one
    /// Smaller Items entry. A lone too-small child is drawn on its own, after
    /// the others.
    static func group(
        _ children: [FileNodeRecord],
        cancellationCheck: () throws -> Void,
        isTooSmall: (FileNodeRecord) -> Bool
    ) rethrows -> (visible: [FileNodeRecord], grouped: DiskMapGroupedChildren?) {
        guard children.count > 1 else { return (children, nil) }

        var visible: [FileNodeRecord] = []
        var grouped = DiskMapGroupedChildren()
        var onlyGroupedChild: FileNodeRecord?
        for child in children {
            try cancellationCheck()
            guard isTooSmall(child) else {
                visible.append(child)
                continue
            }
            grouped.count += 1
            onlyGroupedChild = grouped.count == 1 ? child : nil
            let size = max(child.allocatedSize, 0)
            grouped.size = ScanIntegerMath.addingClamped(grouped.size, size)
            grouped.layoutWeight = ScanIntegerMath.addingClamped(grouped.layoutWeight, max(size, 1))
        }

        if grouped.count > 1 { return (visible, grouped) }
        if let onlyGroupedChild { visible.append(onlyGroupedChild) }
        return (visible, nil)
    }
}
