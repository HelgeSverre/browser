import DOM
import Foundation
import HTML
import Testing

@testable import Layout

@Suite("Rendered text selection")
struct TextSelectionTests {
    @Test func fixedTextSelectionFollowsAScrollingInsetClip() throws {
        let engine = makeLayout(
            "<section><div>abcdefgh</div></section>",
            css: """
                body { margin:0; font:12px/16px monospace }
                section { position:absolute; top:16px; width:50px; height:28px;
                          clip-path:inset(4px 0 4px 12px) }
                section div { position:fixed; top:22px; left:4px; width:80px }
                """,
            width: 100
        )
        let shown = CGPoint(x: 16, y: 27)
        #expect(engine.textSelection(at: shown, scroll: 0) != nil)
        #expect(engine.textSelection(at: CGPoint(x: 8, y: 27), scroll: 0) == nil)
        #expect(engine.textSelection(at: shown, scroll: 20) == nil)

        let selection = try #require(engine.selectAllText())
        let partial = engine.selectionRects(for: selection, scroll: 8)
        #expect(!partial.isEmpty)
        #expect(partial.allSatisfy { $0.minX >= 12 && $0.maxY <= 32 })
        #expect(engine.selectionRects(for: selection, scroll: 20).isEmpty)
    }

    @Test(arguments: ["👩🏽‍🔬", "e\u{301}"])
    func reverseSelectionUsesComposedCharactersAcrossAVisualWrap(grapheme: String) throws {
        let layout = makeLayout("<p><span>a\(grapheme)</span><span>b</span> tail</p><p>last</p>", width: 70)
        let cluster = try #require(layout.matches(for: grapheme).first)
        let clusterRect = try #require(cluster.rects.first)
        let tail = try #require(layout.matches(for: "tail").first)
        let tailRect = try #require(tail.rects.first)
        #expect(tailRect.minY > clusterRect.maxY)
        let start = try #require(
            layout.textPosition(at: CGPoint(x: tailRect.maxX - 0.1, y: tailRect.midY), scroll: 0)
        )
        let end = try #require(
            layout.textPosition(at: CGPoint(x: clusterRect.minX + 0.1, y: clusterRect.midY), scroll: 0)
        )
        #expect(start == NSMaxRange(tail.range))
        #expect(end == cluster.range.location)
        let range = TextSelection(anchor: start, focus: end)
        #expect(layout.selectedText(in: range) == "\(grapheme)b tail")
        #expect(layout.selectedText(in: TextSelection(anchor: start, focus: start)) == "")
        let wrapSpace = TextSelection(anchor: tail.range.location - 1, focus: tail.range.location)
        #expect(layout.selectedText(in: wrapSpace) == " ")
        let rects = layout.selectionRects(for: range, scroll: 0)
        #expect(rects.contains(clusterRect))
        #expect(rects.contains(tailRect))
        #expect(layout.selectedText(in: TextSelection(anchor: end + 1, focus: start)) == "\(grapheme)b tail")
        let all = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: all) == "a\(grapheme)b tail\nlast")
        #expect(layout.matches(for: "b tail").first?.range.location == NSMaxRange(cluster.range))
    }

    @Test func userSelectOverridesAndAtomicGroupsFollowTheCascade() throws {
        let layout = makeLayout(
            """
            <span>one </span><span class=blocked>omit <span class=override>keep</span> drop</span>
            <span class=atom><span>two</span> <span><span class=override>three</span></span></span>
            """,
            css: """
                .blocked { user-select: none }
                .override { user-select: none; -webkit-user-select: text }
                .atom { user-select: all }
                """,
            width: 350
        )
        let excluded = try #require(layout.matches(for: "omit").first)
        let omit = try #require(excluded.rects.first)
        let point = CGPoint(x: omit.midX, y: omit.midY)
        #expect(layout.preventsTextSelection(at: point, scroll: 0))
        #expect(layout.textPosition(at: point, scroll: 0) == nil)
        #expect(layout.textPosition(at: point, scroll: 0, extendingFrom: 0) == excluded.range.location)
        let keep = try #require(layout.matches(for: "keep").first?.rects.first)
        #expect(layout.textPosition(at: CGPoint(x: keep.midX, y: keep.midY), scroll: 0) != nil)
        let two = try #require(layout.matches(for: "two").first?.rects.first)
        let atomic = try #require(layout.textSelection(at: CGPoint(x: two.midX, y: two.midY), scroll: 0))
        #expect(layout.selectedText(in: atomic) == "two three")
        let three = try #require(layout.matches(for: "three").first?.rects.first)
        let editable = try #require(
            layout.textSelection(at: CGPoint(x: three.midX, y: three.midY), scroll: 0)
        )
        #expect(editable.isCollapsed)
        let all = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: all) == "one keep two three")
    }

    @Test func partialSelectionFollowsVisualOrderWithinBidirectionalText() throws {
        let layout = makeLayout("abאבcd", width: 150)
        let full = try #require(layout.matches(for: "abאבcd").first?.rects.first)
        let selection = TextSelection(anchor: 1, focus: 3)
        #expect(layout.selectedText(in: selection) == "bא")
        let fragments = layout.selectionRects(for: selection, scroll: 0)
        let left = try #require(fragments.first)
        let right = try #require(fragments.last)
        #expect(left.minX > full.minX)
        #expect(right.minX > left.maxX)
        #expect(right.maxX < full.maxX)
    }

    @Test func scrollKeepsFixedGeometryAndExcludesInvisibleContent() throws {
        let layout = makeLayout(
            """
            <div class=gap></div><p class=normal>page</p><span class=fixed>fixed</span>
            <p class=hidden>hidden</p><p class=clear>clear</p><p class=none>none</p>
            """,
            css: """
                .gap { height: 80px }
                .normal::before { content: 'generated' }
                .fixed { position: fixed; top: 2px; left: 100px }
                .hidden { visibility: hidden }
                .clear { opacity: 0 }
                .none { display: none }
                """,
            width: 200
        )
        let page = try #require(layout.matches(for: "page").first)
        let fixed = try #require(layout.matches(for: "fixed").first)
        let all = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: all) == "page\nfixed")
        let scrolled = layout.selectionRects(for: all, scroll: 60)
        let pageRect = try #require(page.rects.first).offsetBy(dx: 0, dy: -60)
        let fixedRect = try #require(fixed.rects.first)
        #expect(scrolled == [pageRect, fixedRect])
        #expect(layout.textPosition(at: CGPoint(x: pageRect.midX, y: pageRect.midY), scroll: 60) != nil)
        #expect(layout.textPosition(at: CGPoint(x: fixedRect.midX, y: fixedRect.midY), scroll: 60) != nil)
    }

    private func makeLayout(_ html: String, css: String = "", width: Int) -> LayoutEngine {
        LayoutEngine(
            HTMLParser.parse("<!doctype html><body>\(html)</body>"),
            css: "body { margin: 0; font: 20px/32px Menlo; } p { margin: 0 } \(css)",
            viewport: CGSize(width: width, height: 145),
            images: [:],
            fonts: [:]
        )
    }
}
