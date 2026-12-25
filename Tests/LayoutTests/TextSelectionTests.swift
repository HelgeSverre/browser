import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Rendered text selection")
struct TextSelectionTests {
    @Test(arguments: ["live", "new value"])
    func controlPaintUsesLiveValueWithoutAddingItToDocumentSelection(value: String) throws {
        let document = HTMLParser.parse(
            """
            <p>outside</p><input value='old'><textarea>default</textarea>
            <input placeholder=hint><input type=password value=secret>
            """
        )
        let input = try #require(document.descendants.first { $0.tag == "input" })
        let textarea = try #require(document.descendants.first { $0.tag == "textarea" })
        #expect(input.setControlValue(value))
        #expect(textarea.setControlValue("first\nsecond"))
        let engine = LayoutEngine(
            document,
            css: "body { margin: 0 } input, textarea { width: 105px }",
            viewport: CGSize(width: 400, height: 200),
            images: [:],
            fonts: [:]
        )
        let painted = engine.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
            if case .text(let text, _, _, _, _) = command { return text }
            return nil
        }
        #expect(painted.contains(value))
        #expect(painted.contains("first") && painted.contains("second"))
        #expect(painted.contains("hint"))
        #expect(painted.contains("••••••"))
        #expect(!painted.contains("secret") && !painted.contains("default"))
        #expect(textarea.textContent == "default")
        let selection = try #require(engine.selectAllText())
        #expect(
            engine.selectedText(in: selection).trimmingCharacters(in: .whitespacesAndNewlines) == "outside"
        )
    }

    @Test func textareaPointsAndVerticalMovesShareShapedLineGeometry() throws {
        let document = HTMLParser.parse("<textarea>abcdef\nx\nabcdef\n</textarea>")
        let textarea = try #require(document.descendants.first { $0.tag == "textarea" })
        let engine = LayoutEngine(
            document,
            css: "body { margin: 0 } textarea { font: 16px/20px Menlo; width: 100px; height: 40px }",
            viewport: CGSize(width: 200, height: 150),
            images: [:],
            fonts: [:]
        )
        let first = try #require(
            engine.textControlPosition(in: textarea, from: 4, movingByLines: 0, scroll: 0)
        )
        let second = try #require(
            engine.textControlPosition(in: textarea, from: 4, movingByLines: 1, scroll: 0)
        )
        let third = try #require(
            engine.textControlPosition(
                in: textarea,
                from: second.offset,
                movingByLines: 1,
                preferredX: second.preferredX,
                scroll: 0
            )
        )
        #expect(second.offset == 8)
        #expect(third.offset == 13)
        #expect(third.rect.minX == first.rect.minX)
        #expect(third.rect.minY - first.rect.minY == 40)
        #expect(engine.textControlPosition(in: textarea, at: third.rect.origin, scroll: 0) == 13)
        let end = try #require(
            engine.textControlPosition(in: textarea, from: 16, movingByLines: 0, scroll: 4)
        )
        #expect(end.rect.minY - first.rect.minY == 56)
        #expect(engine.textControlPosition(in: textarea, at: end.rect.origin, scroll: 4) == 16)
        _ = engine.paint(scroll: 0)
        #expect(engine.scroll(at: ObjectIdentifier(textarea), by: CGVector(dx: 0, dy: 100)) == .zero)
        #expect(engine.textControlPosition(in: textarea, at: first.rect.origin, scroll: 0) == third.offset)
        let painted = engine.paint(scroll: 0).displayList.commands
        #expect(!painted.contains { if case .text("x", _, _, _, _) = $0 { true } else { false } })
    }

    @Test func passwordMaskCaretsRespectUTF16ClusterOffsetsAndFocus() throws {
        let secret = "é👩🏽‍🔬z"
        let document = HTMLParser.parse("<input type=password value='\(secret)' placeholder=hint>")
        let input = try #require(document.descendants.first { $0.tag == "input" })
        let engine = LayoutEngine(
            document,
            css: "body { margin: 0 } input { font: 16px Menlo; width: 14px; caret-color: red }",
            viewport: CGSize(width: 150, height: 80),
            images: [:],
            fonts: [:]
        )
        let throughCluster = "é👩🏽‍🔬".utf16.count
        let client = try #require(engine.clientBoxes(scroll: 0)[ObjectIdentifier(input)])
        #expect(engine.scroll(client, to: CGPoint(x: 100, y: 0)))
        input.setTextSelection(start: throughCluster, end: throughCluster)
        let caret = try #require(
            engine.textControlPosition(in: input, from: throughCluster, movingByLines: 0, scroll: 0)
        )
        #expect(engine.textControlPosition(in: input, at: caret.rect.origin, scroll: 0) == throughCluster)
        func redCaret() -> CGRect? {
            engine.paint(scroll: 0).displayList.commands.compactMap { command -> CGRect? in
                if case .fill(let rect, let color, _) = command, color == Color(1, 0, 0, 1) { return rect }
                return nil
            }.first
        }
        #expect(redCaret() == nil)
        input.userActionState = .focus
        #expect(engine.updateUserActions(.focus))
        let painted = try #require(redCaret())
        #expect(client.rects.first?.contains(painted) == true)
        #expect(abs(painted.minX - caret.rect.minX) <= 0.5)
        let palette = SelectionPalette(foreground: Color(1, 0, 1, 1), background: Color(0, 1, 0, 1))
        input.setTextSelection(start: 1, end: throughCluster)
        let fills = engine.paint(scroll: 0, selection: nil, palette: palette).displayList.commands
        #expect(redCaret() == nil)
        #expect(
            fills.contains { command in
                if case .fill(let rect, let color, _) = command {
                    return color == palette.background && rect.width > 1 && rect.maxX == painted.minX
                }
                return false
            }
        )
    }

    @Test(arguments: [false, true])
    func textareaRowsAndColumnsSizeTheControlAndWrapTheValue(off: Bool) throws {
        let document = HTMLParser.parse(
            "<textarea cols=4 rows=3 \(off ? "wrap=off" : "")>one two three</textarea>"
        )
        let textarea = try #require(document.descendants.first { $0.tag == "textarea" })
        let engine = LayoutEngine(
            document,
            css: "body { margin: 0 } textarea { font: 16px/20px Menlo; padding: 0; border: 0 }",
            viewport: CGSize(width: 150, height: 90),
            images: [:],
            fonts: [:]
        )
        let frame = try #require(engine.paint(scroll: 0).frames[ObjectIdentifier(textarea)])
        #expect(frame.height == 60)
        #expect(frame.width >= 4 * 9 && frame.width < 5 * 9)
        let first = try #require(
            engine.textControlPosition(in: textarea, from: 0, movingByLines: 0, scroll: 0)
        )
        let second = try #require(
            engine.textControlPosition(in: textarea, from: 4, movingByLines: 0, scroll: 0)
        )
        #expect(second.rect.minY - first.rect.minY == (off ? 0 : 20))
    }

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

    @Test func aVisibleHyphenWrapPreservesContiguousTextOffsets() throws {
        let text = "cafe\u{301}-noir"
        let layout = makeLayout(text, width: 65)
        let prefix = try #require(layout.matches(for: "cafe\u{301}-").first)
        let suffix = try #require(layout.matches(for: "noir").first)
        #expect(try #require(suffix.rects.first).minY > #require(prefix.rects.first).minY)
        #expect(suffix.range.location == NSMaxRange(prefix.range))
        let all = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: all) == text)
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
        #expect(layout.textSelection(at: point, scroll: 0, granularity: .word) == nil)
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
        let paragraph = try #require(
            layout.textSelection(at: CGPoint(x: keep.midX, y: keep.midY), scroll: 0, granularity: .paragraph)
        )
        #expect(layout.selectedText(in: paragraph) == "keep")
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

    @Test func hiddenTextLeavesItsVisibleDescendantsSelectable() throws {
        let layout = makeLayout(
            "<p>hidden <b>shown</b></p>",
            css: "p { visibility:hidden } b { visibility:visible }",
            width: 200
        )
        let all = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: all) == "shown")
        #expect(layout.matches(for: "hidden").isEmpty)
    }

    @Test(arguments: [("absolute", true), ("fixed", true), ("relative", false)])
    func overflowOnlyClipsTextItContains(position: String, isReachable: Bool) {
        let layout = makeLayout(
            "<section><div><span style='position:\(position)'>word</span></div></section>",
            css:
                "section { transform:translate(5px) } div { overflow:hidden; height:20px } span { top:40px }",
            width: 200
        )
        let rect = layout.matches(for: "word").first?.rects.first
        #expect((rect?.isEmpty == false) == isReachable)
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
