import SwiftUI

/// Draws the open folder as the tile around its contents. Its header says what the middle
/// of the sunburst says, and names the item under the pointer at its far end.
struct TreemapFolderTile: View, Equatable {
    let folder: DiskMapReadout
    let item: DiskMapReadout?
    let layout: TreemapFolderTileLayout
    /// Pointing at the header offers the way up in place of the words.
    let showsUpArrow: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: TreemapFolderTileLayout.cornerRadius, style: .continuous)
                .fill(.quinary)
                .frame(width: layout.tile.width, height: layout.tile.height)
                .position(x: layout.tile.midX, y: layout.tile.midY)

            Group {
                if showsUpArrow {
                    upArrow
                } else {
                    words
                }
            }
            .frame(width: layout.header.width, height: layout.header.height)
            .position(x: layout.header.midX, y: layout.header.midY)
        }
        .transaction { $0.animation = nil }
    }

    private var upArrow: some View {
        Image(systemName: "chevron.up")
            .font(.system(size: 15, weight: .semibold))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                .quaternary.opacity(0.7),
                in: RoundedRectangle(cornerRadius: TreemapFolderTileLayout.cornerRadius - 4, style: .continuous)
            )
            .padding(TreemapFolderTileLayout.contentInset)
    }

    /// Each side keeps to its share, so pointing at an item never moves the folder's name.
    private var words: some View {
        let width = max(layout.header.width - 24, 0)
        return HStack(spacing: 0) {
            line(folder, font: .title3, nameWeight: .semibold, detail: folder.detail)
                .frame(width: width * 0.42, alignment: .leading)

            Spacer(minLength: 0)

            if let item {
                line(item, font: .body, nameWeight: .medium, detail: item.status ?? item.detail)
                    .frame(width: width * 0.55, alignment: .trailing)
            }
        }
        .frame(width: width)
    }

    /// Leaves out the detail when it doesn't fit as a whole, and only then shortens the name.
    private func line(_ readout: DiskMapReadout, font: Font, nameWeight: Font.Weight, detail: String?) -> some View {
        let name = Text(readout.title).font(font.weight(nameWeight))
        let size = Text(readout.size).font(font).monospacedDigit()
        return ViewThatFits(in: .horizontal) {
            if let detail {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    name
                    size
                    Text(detail).foregroundStyle(.secondary)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                name.truncationMode(.middle)
                size.fixedSize()
            }
        }
        .lineLimit(1)
    }
}
