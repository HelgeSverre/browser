import Foundation
import Layout
import Testing
import Web

extension PageTests {
    @Test func findUsesRenderedTextAcrossInlineStylesAndWrappedLines() throws {
        let page = Page(
            html: """
                <title>Green leaf</title><style>body { margin:0; font:16px monospace }</style>
                <div>Green    le<b>af</b></div><div style="display:none">Green leaf</div>
                <span style="visibility:hidden">Green leaf</span><span style="opacity:0">Green leaf</span>
                <div style="margin-top:300px;text-transform:uppercase">green leaf</div>
                """,
            url: origin
        )
        let layout = page.makeLayout(viewport: CGSize(width: 68, height: 100))
        let search = PageSearch(query: "green leaf")
        let first = search.results(in: layout)
        #expect(first.matches.count == 2)
        #expect(first.currentIndex == 0)
        let match = try #require(first.current)
        #expect(match.range == NSRange(location: 0, length: 10))
        let top = try #require(match.rects.first)
        #expect(try #require(match.rects.last).minY > top.minY)
        let last = search.moving(by: -1).results(in: layout)
        #expect(last.currentIndex == 1)
        #expect(try #require(last.current?.rects.first).minY > 300)
        #expect(search.moving(by: 2).results(in: layout).currentIndex == 0)
        layout.resize(to: CGSize(width: 350, height: 100))
        let wide = try #require(search.results(in: layout).current)
        #expect(wide.rects.first?.midY == wide.rects.last?.midY)
        #expect(PageSearch(query: "leafgreen").results(in: layout).matches.isEmpty)
        #expect(PageSearch(query: "").results(in: layout).current == nil)
    }

    @Test func findMapsUnicodeSubstringsToPartialGlyphRuns() throws {
        let page = Page(html: "<p>🍎caféCafe</p>", url: origin)
        let layout = page.makeLayout(viewport: CGSize(width: 200, height: 100))
        let hits = PageSearch(query: "cafe").results(in: layout)
        #expect(
            hits.matches.map(\.range) == [NSRange(location: 2, length: 4), NSRange(location: 6, length: 4)]
        )
        let first = try #require(hits.matches.first?.rects.last)
        let second = try #require(hits.matches.last?.rects.first)
        #expect(first.width > 0 && second.width > 0)
        #expect(abs(second.minX - first.maxX) < 0.01)
    }
}
