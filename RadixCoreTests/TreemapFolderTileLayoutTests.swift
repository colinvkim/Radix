import CoreGraphics
import Testing

@testable import RadixCore

struct TreemapFolderTileLayoutTests {
    @Test(arguments: [CGSize(width: 900, height: 600), CGSize(width: 380, height: 260)])
    func testHeaderAndContentShareTheTileWithoutOverlapping(size: CGSize) {
        let layout = TreemapFolderTileLayout(size: size)

        #expect(CGRect(origin: .zero, size: size).contains(layout.tile))
        #expect(layout.tile.contains(layout.header))
        #expect(layout.tile.contains(layout.content))
        #expect(!layout.header.intersects(layout.content))
        #expect(layout.content.height > size.height * 0.6)
    }

    @Test(arguments: [CGSize.zero, CGSize(width: 10, height: 10), CGSize(width: 40, height: 44)])
    func testTinySizesStayValid(size: CGSize) {
        let layout = TreemapFolderTileLayout(size: size)

        for frame in [layout.tile, layout.header, layout.content] {
            #expect(frame.width >= 1 && frame.height >= 1)
        }
    }
}
