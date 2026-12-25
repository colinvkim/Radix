import CoreGraphics

/// The open folder is the outermost tile of the treemap: a header with its name and size,
/// and its contents below.
nonisolated struct TreemapFolderTileLayout: Equatable, Sendable {
    static let cornerRadius: CGFloat = 10
    static let contentInset: CGFloat = 5
    private static let margin: CGFloat = 14
    private static let headerHeight: CGFloat = 40

    let tile: CGRect
    let header: CGRect
    /// The part that shows the contents, and the only one that zooms.
    let content: CGRect

    init(size: CGSize) {
        tile = CGRect(
            x: Self.margin,
            y: Self.margin / 2,
            width: max(size.width - Self.margin * 2, 1),
            height: max(size.height - Self.margin * 1.5, 1)
        )
        header = CGRect(
            x: tile.minX,
            y: tile.minY,
            width: tile.width,
            height: min(Self.headerHeight, tile.height)
        )
        content = CGRect(
            x: tile.minX + Self.contentInset,
            y: header.maxY,
            width: max(tile.width - Self.contentInset * 2, 1),
            height: max(tile.height - header.height - Self.contentInset, 1)
        )
    }
}
