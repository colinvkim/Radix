/// Which folders of the title bar's path move into its "…" menu when space runs out.
nonisolated enum WorkspacePathLayout {
    /// The ranges to collapse, widest path first. `count` leaves out the open folder, which
    /// always shows. The scanned folder and the folders closest to the open one stay longest.
    ///
    /// Every range is laid out until one fits, so a deep path never tries to show more than
    /// `maximumShown` of them.
    static func collapsedAncestors(count: Int, maximumShown: Int = 8) -> [Range<Int>] {
        var ranges = count <= maximumShown ? [0..<0] : []
        let first = max(2, count - maximumShown + 1)
        if count > 1 { ranges += (first...count).map { 1..<$0 } }
        if count > 0 { ranges.append(0..<count) }
        return ranges
    }
}
