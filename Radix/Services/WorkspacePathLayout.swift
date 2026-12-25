/// Which folders of the title bar's path move into its "…" menu when space runs out.
nonisolated enum WorkspacePathLayout {
    /// The ranges to collapse, widest path first. `count` leaves out the open folder, which
    /// always shows. The scanned folder and the folders closest to the open one stay longest.
    static func collapsedAncestors(count: Int) -> [Range<Int>] {
        var ranges = [0..<0]
        if count > 1 { ranges += (2...count).map { 1..<$0 } }
        if count > 0 { ranges.append(0..<count) }
        return ranges
    }
}
