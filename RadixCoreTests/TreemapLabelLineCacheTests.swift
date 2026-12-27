import CoreText
import Testing

@testable import RadixCore

@MainActor
struct TreemapLabelLineCacheTests {
    @Test
    func testKeepsLinesUsedByTheLastDrawAndDropsTheRest() {
        let cache = TreemapLabelLineCache()
        cache.beginDraw()
        let kept = cache.line(for: "Library", style: .name).ctLine
        let dropped = cache.line(for: "Caches", style: .name).ctLine

        cache.beginDraw()
        #expect(cache.line(for: "Library", style: .name).ctLine === kept)

        cache.beginDraw()
        #expect(cache.line(for: "Library", style: .name).ctLine === kept)
        #expect(cache.line(for: "Caches", style: .name).ctLine !== dropped)
    }

    @Test
    func testStylesDoNotShareLines() {
        let cache = TreemapLabelLineCache()
        cache.beginDraw()
        #expect(cache.line(for: "Library", style: .name).ctLine !== cache.line(for: "Library", style: .containerName).ctLine)
    }

    @Test
    func testLineBreaksBecomeSpaces() {
        let cache = TreemapLabelLineCache()
        let withBreak = cache.line(for: "two\nlines", style: .name)
        let withSpace = cache.line(for: "two lines", style: .name)
        #expect(CTLineGetGlyphCount(withBreak.ctLine) == CTLineGetGlyphCount(withSpace.ctLine))
    }
}
