import CoreText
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

    @Test(arguments: [
        ("value='gyp'", "padding:16px 9px; border:2px solid black", 2.0, 9.0),
        ("placeholder='descender gy'", "padding:15px 11px; border:3px solid black", 3.0, 11.0),
    ])
    func singleLineControlsUseTheInnerBorderForVerticalTextClipping(
        attributes: String,
        style: String,
        border: Double,
        inset: Double
    ) throws {
        let document = HTMLParser.parse("<input \(attributes)>")
        let input = try #require(document.descendants.first { $0.tag == "input" })
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                input {
                    box-sizing: border-box;
                    width: 100px;
                    height: 42px;
                    font: 16px/18px Menlo;
                    \(style);
                }
                """,
            viewport: CGSize(width: 150, height: 80)
        )
        let frame = try #require(result.frames[ObjectIdentifier(input)])
        let text = attributes.hasPrefix("value") ? "gyp" : "descender gy"
        let textIndex = try #require(
            result.displayList.commands.lastIndex {
                if case .text(let painted, _, _, _, _) = $0 { return painted == text }
                return false
            }
        )
        let clip = try #require(
            result.displayList.commands[..<textIndex].reversed().compactMap { command -> CGRect? in
                if case .clip(let rect, _) = command { return rect }
                return nil
            }.first
        )

        // Horizontal overflow remains inside the content inset, while a line
        // taller than the content box can occupy the control's inner border box.
        #expect(abs(clip.minX - (frame.minX + border + inset)) < 0.01)
        #expect(abs(clip.width - (frame.width - 2 * (border + inset))) < 0.01)
        #expect(abs(clip.minY - (frame.minY + border)) < 0.01)
        #expect(abs(clip.height - (frame.height - 2 * border)) < 0.01)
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

    @Test func placeholderFullStylingLeavesRealValuesAndBoxSizeUnaffected() throws {
        let html = """
            <input id=hint placeholder="type here">
            <input id=real value="plain text" placeholder="type here">
            <textarea id=area placeholder="first&#10;second"></textarea>
            <textarea id=filled placeholder="first&#10;second">one&#10;two</textarea>
            """
        let baseCSS = """
            body { margin: 0 }
            input, textarea {
                font: 14px/18px Arial;
                color: #000000;
                background: #ffffff;
                border: 3px solid #112233;
                padding: 4px;
            }
            """
        let styledCSS =
            baseCSS + """
                ::placeholder {
                    color: #008000;
                    font-family: Menlo;
                    font-size: 24px;
                    font-weight: 700;
                    font-style: italic;
                    letter-spacing: 3px;
                    word-spacing: 4px;
                    text-transform: uppercase;
                    text-decoration: underline solid #0000ff;
                    text-shadow: 2px 3px #ff0000;
                    background-color: #ffff00;
                    line-height: 30px;
                }
                """
        let viewport = CGSize(width: 500, height: 300)
        let plainDoc = HTMLParser.parse(html)
        let plainEngine = LayoutEngine(plainDoc, css: baseCSS, viewport: viewport, images: [:], fonts: [:])
        let styledDoc = HTMLParser.parse(html)
        let styledEngine = LayoutEngine(
            styledDoc,
            css: styledCSS,
            viewport: viewport,
            images: [:],
            fonts: [:]
        )

        let plainBoxes = plainEngine.clientBoxes(scroll: 0)
        let styledBoxes = styledEngine.clientBoxes(scroll: 0)
        for (plainNode, styledNode) in zip(
            plainDoc.descendants.filter(\.isTextEntryControl),
            styledDoc.descendants.filter(\.isTextEntryControl)
        ) {
            let plainRect = try #require(plainBoxes[ObjectIdentifier(plainNode)]?.rects.first)
            let styledRect = try #require(styledBoxes[ObjectIdentifier(styledNode)]?.rects.first)
            #expect(styledRect == plainRect)
        }

        let commands = styledEngine.paint(scroll: 0).displayList.commands
        func collectText(in list: [DrawCommand]) -> [(
            text: String, font: CTFont, color: Color, origin: CGPoint, spacing: TextSpacing
        )] {
            var out: [(String, CTFont, Color, CGPoint, TextSpacing)] = []
            for command in list {
                switch command {
                case .text(let text, let font, let color, let origin, let spacing):
                    out.append((text, font, color, origin, spacing))
                case .group(_, _, let children):
                    out.append(contentsOf: collectText(in: children))
                default:
                    continue
                }
            }
            return out
        }
        func collectFills(in list: [DrawCommand]) -> [(rect: CGRect, color: Color)] {
            var out: [(CGRect, Color)] = []
            for command in list {
                switch command {
                case .fill(let rect, let color, _):
                    out.append((rect, color))
                case .group(_, _, let children):
                    out.append(contentsOf: collectFills(in: children))
                default:
                    continue
                }
            }
            return out
        }
        func collectShadowGroups(in list: [DrawCommand]) -> [[CastShadow]] {
            var out: [[CastShadow]] = []
            for command in list {
                if case .group(_, let effects, let children) = command {
                    for filter in effects.filters {
                        if case .shadows(let shadows) = filter { out.append(shadows) }
                    }
                    out.append(contentsOf: collectShadowGroups(in: children))
                }
            }
            return out
        }

        let texts = collectText(in: commands)
        let green = Color(0, 128.0 / 255.0, 0, 1)
        let yellow = Color(1, 1, 0, 1)
        let blue = Color(0, 0, 1, 1)
        let red = Color(1, 0, 0, 1)

        // Placeholder text on <input> and <textarea> receives all typography & visual styles.
        // Non-zero word-spacing gives the space separator its own tracking attribute, splitting CTRuns.
        let typeRun = try #require(texts.first { $0.text == "TYPE" })
        let spaceRun = try #require(texts.first { $0.text == " " })
        let hereRun = try #require(texts.first { $0.text == "HERE" })
        #expect(typeRun.color == green && spaceRun.color == green && hereRun.color == green)
        #expect(CTFontGetSize(typeRun.font) == 24)
        #expect((CTFontCopyFamilyName(typeRun.font) as String) == "Menlo")
        let traits = CTFontGetSymbolicTraits(typeRun.font)
        #expect(traits.contains(.boldTrait))
        #expect(traits.contains(.italicTrait))
        #expect(typeRun.spacing == TextSpacing(letter: 3, word: 4))
        #expect(hereRun.origin.x > spaceRun.origin.x && spaceRun.origin.x > typeRun.origin.x)

        let firstLine = try #require(texts.first { $0.text == "FIRST" })
        let secondLine = try #require(texts.first { $0.text == "SECOND" })
        #expect(secondLine.origin.y - firstLine.origin.y == 30)

        let fills = collectFills(in: commands)
        let hintNode = try #require(styledDoc.descendants.first { $0["id"] == "hint" })
        let hintBorderBox = try #require(styledBoxes[ObjectIdentifier(hintNode)]?.rects.first)
        let hintContentBox = hintBorderBox.insetBy(dx: 7, dy: 7)
        #expect(
            fills.contains {
                $0.color == yellow && $0.rect.insetBy(dx: 0.5, dy: 0.5).minX >= hintContentBox.minX
                    && $0.rect.maxX <= hintContentBox.maxX + 0.5
                    && $0.rect.minY >= hintContentBox.minY - 0.5
                    && $0.rect.maxY <= hintContentBox.maxY + 0.5
            }
        )
        #expect(fills.contains { $0.color == blue })

        let shadowGroups = collectShadowGroups(in: commands)
        #expect(
            shadowGroups.contains {
                $0.contains { $0.offset == CGSize(width: 2, height: 3) && $0.color == red }
            }
        )

        // Real values on <input> and <textarea> remain unaffected.
        let realRun = try #require(texts.first { $0.text == "plain text" })
        #expect(realRun.color == Color(0, 0, 0, 1))
        #expect(CTFontGetSize(realRun.font) == 14)
        #expect(realRun.spacing == TextSpacing())
        let realOne = try #require(texts.first { $0.text == "one" })
        let realTwo = try #require(texts.first { $0.text == "two" })
        #expect(realTwo.origin.y - realOne.origin.y == 18)

        // Verify a real-value-only document emits no placeholder decorations, background, or shadow.
        let realOnlyDoc = HTMLParser.parse(
            "<input value='plain text' placeholder='type here'><textarea placeholder='first'>one&#10;two</textarea>"
        )
        let realOnlyCommands = LayoutEngine(
            realOnlyDoc,
            css: styledCSS,
            viewport: viewport,
            images: [:],
            fonts: [:]
        ).paint(scroll: 0).displayList.commands
        #expect(collectFills(in: realOnlyCommands).allSatisfy { $0.color != yellow && $0.color != blue })
        #expect(collectShadowGroups(in: realOnlyCommands).isEmpty)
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

    @Test func customHighlightsPaintByPriorityBelowSelection() throws {
        let layout = makeLayout(
            "<p>abcdef</p>",
            css: """
                p::highlight(base) { background-color: rgb(255, 0, 0); color: rgb(0, 128, 0) }
                p::highlight(tie) { background-color: rgb(255, 165, 0) }
                p::highlight(top) { background-color: rgb(0, 255, 255); color: rgb(255, 0, 255) }
                p::highlight(ink) { color: rgb(128, 0, 128) }
                p::selection { background-color: rgb(0, 0, 255); color: rgb(255, 255, 255) }
                """,
            width: 240
        )
        let full = try #require(layout.selectAllText())
        let partial = TextSelection(anchor: 2, focus: 5)
        let sel = TextSelection(anchor: 4, focus: 6)
        let palette = SelectionPalette(foreground: Color(1, 1, 1, 1), background: Color(0, 0, 1, 1))

        let commands = layout.paint(
            scroll: 0,
            selection: sel,
            customHighlights: [
                HighlightLayer(name: "top", priority: 5, ranges: [partial]),
                HighlightLayer(name: "base", priority: 1, ranges: [full]),
                HighlightLayer(name: "tie", priority: 1, ranges: [full]),
            ],
            palette: palette
        ).displayList.commands

        let red = Color(1, 0, 0, 1)
        let orange = Color(1, 165.0 / 255.0, 0, 1)
        let cyan = Color(0, 1, 1, 1)
        let blue = Color(0, 0, 1, 1)
        let fills = commands.compactMap { command -> Color? in
            if case .fill(_, let color, _) = command { return color }
            return nil
        }
        let redIdx = try #require(fills.firstIndex(of: red))
        let orangeIdx = try #require(fills.firstIndex(of: orange))
        let cyanIdx = try #require(fills.firstIndex(of: cyan))
        let blueIdx = try #require(fills.firstIndex(of: blue))
        // Paint order: base (prio 1, first) < tie (prio 1, later) < top (prio 5) < ::selection.
        #expect(redIdx < orangeIdx)
        #expect(orangeIdx < cyanIdx)
        #expect(cyanIdx < blueIdx)

        // Foreground-only ::highlight(ink) leaves background transparent (no fill emitted).
        let inkCommands = layout.paint(
            scroll: 0,
            selection: nil,
            customHighlights: [HighlightLayer(name: "ink", priority: 0, ranges: [full])],
            palette: palette
        ).displayList.commands
        #expect(
            inkCommands.allSatisfy {
                if case .fill(_, let color, _) = $0 { return color == Color(1, 1, 1, 1) }
                return true
            }
        )
        #expect(
            inkCommands.contains {
                if case .text("abcdef", _, let color, _, _) = $0 {
                    return color == Color(128.0 / 255.0, 0, 128.0 / 255.0, 1)
                }
                return false
            }
        )

        // A higher-priority highlight explicitly setting color equal to the originating
        // text color must still clip out a differently colored lower highlight beneath it.
        let resetLayout = makeLayout(
            "<p>abcdef</p>",
            css: """
                p { color: rgb(0, 0, 0) }
                p::highlight(base) { color: rgb(0, 128, 0) }
                p::highlight(reset) { color: rgb(0, 0, 0) }
                """,
            width: 240
        )
        let resetCommands = resetLayout.paint(
            scroll: 0,
            selection: nil,
            customHighlights: [
                HighlightLayer(name: "base", priority: 1, ranges: [full]),
                HighlightLayer(name: "reset", priority: 2, ranges: [partial]),
            ],
            palette: palette
        ).displayList.commands
        let green = Color(0, 128.0 / 255.0, 0, 1)
        let black = Color(0, 0, 0, 1)
        let greenIdx = try #require(
            resetCommands.firstIndex {
                if case .text("abcdef", _, let color, _, _) = $0 { return color == green }
                return false
            }
        )
        #expect(greenIdx > 0)
        // Lower green layer must be preceded by a clipOut for the higher reset layer.
        #expect(
            resetCommands[..<greenIdx].contains {
                if case .clipOut = $0 { return true }
                return false
            }
        )
        // Higher reset layer still paints originating black inside its clipped region.
        #expect(
            resetCommands[(greenIdx + 1)...].contains {
                if case .text("abcdef", _, let color, _, _) = $0 { return color == black }
                return false
            }
        )
    }

    @Test("dir=\"auto\" resolves dynamically for input and textarea text controls")
    func textControlDirAutoDirectionality() throws {
        let html = """
            <!doctype html>
            <body>
              <input id="dynamic" type="text" dir="auto" value="שלום">
              <input id="empty-ph" type="text" dir="auto" placeholder="שלום">
              <input id="neutral" type="text" dir="auto" value="123 !!">
              <input id="tel" type="tel" dir="auto" value="שלום">
              <input id="override" type="text" dir="auto" value="שלום" style="direction: ltr">
              <input id="explicit-rtl" type="text" dir="rtl" value="hello">
              <input id="explicit-ltr" type="text" dir="ltr" value="שלום">
              <textarea id="ta" dir="auto">hello
            שלום</textarea>
              <textarea id="empty-ta" dir="auto" placeholder="שלום"></textarea>
            </body>
            """
        let css = """
            body { margin: 0; font: 16px/20px Helvetica; }
            input, textarea { width: 200px; padding: 0; border: 0; margin: 0; display: block; }
            """
        let document = HTMLParser.parse(html)
        let viewport = CGSize(width: 300, height: 400)
        let engine = LayoutEngine(document, css: css, viewport: viewport, images: [:], fonts: [:])

        func node(_ id: String) throws -> Node {
            try #require(document.descendants.first { $0["id"] == id })
        }
        func caretX(_ id: String, offset: Int = 0) throws -> Double {
            let target = try node(id)
            return try #require(
                engine.textControlPosition(in: target, from: offset, movingByLines: 0, scroll: 0)
            ).rect.minX
        }

        // 1. RTL value aligns caret to right edge (200px), flipping to left edge (0px) after live edit.
        let dynamicNode = try node("dynamic")
        #expect(try caretX("dynamic") > 180)
        // Right-edge hit test resolves near start (offset 0) for RTL text.
        let rtlCaret = try #require(
            engine.textControlPosition(in: dynamicNode, from: 0, movingByLines: 0, scroll: 0)
        )
        #expect(
            engine.textControlPosition(
                in: dynamicNode,
                at: CGPoint(x: 199, y: rtlCaret.rect.midY),
                scroll: 0
            ) == 0
        )
        #expect(dynamicNode.setControlValue("hello"))
        engine.reflowTextControls([ObjectIdentifier(dynamicNode)])
        #expect(try caretX("dynamic") < 5)

        // 2. Empty control falls back to placeholder's strong RTL direction (both caret and painted text).
        let emptyPhNode = try node("empty-ph")
        let emptyPhCaret = try #require(
            engine.textControlPosition(in: emptyPhNode, from: 0, movingByLines: 0, scroll: 0)
        )
        #expect(emptyPhCaret.rect.minX > 180)
        let painted = engine.paint(scroll: 0).displayList.commands
        func findText(_ needle: String, yRange: ClosedRange<Double>, in list: [DrawCommand]) -> CGPoint? {
            for command in list {
                switch command {
                case .text(let text, _, _, let origin, _)
                where text.contains(needle) && yRange.contains(origin.y):
                    return origin
                case .group(_, _, let children):
                    if let hit = findText(needle, yRange: yRange, in: children) { return hit }
                default:
                    continue
                }
            }
            return nil
        }
        let phOrigin = try #require(
            findText("שלום", yRange: emptyPhCaret.rect.minY...emptyPhCaret.rect.maxY, in: painted)
        )
        #expect(phOrigin.x > 100)

        // 3. Neutral-only value and input[type=tel] both stay LTR.
        // In LTR base direction, logical offset 0 of RTL text sits at the right edge of the
        // text run (matching explicit dir="ltr"), not the right edge of the 200px control.
        let explicitLTRX = try caretX("explicit-ltr")
        #expect(explicitLTRX < 100)
        #expect(try caretX("neutral") < 5)
        #expect(try caretX("tel") == explicitLTRX)

        // 4. Explicit author style="direction: ltr" and explicit dir="ltr"/"rtl" are preserved.
        #expect(try caretX("override") == explicitLTRX)
        #expect(try caretX("explicit-rtl") > 100)

        // 5. <textarea dir="auto"> uses per-paragraph direction: line 1 LTR (left), line 2 RTL (right).
        let taNode = try node("ta")
        #expect(try caretX("ta", offset: 0) < 5)
        let secondLineStart = ("hello\n" as NSString).length
        #expect(try caretX("ta", offset: secondLineStart) > 180)

        // Live edit on textarea updates directionality.
        #expect(taNode.setControlValue("שלום"))
        engine.reflowTextControls([ObjectIdentifier(taNode)])
        #expect(try caretX("ta", offset: 0) > 180)

        // Empty textarea with RTL placeholder aligns caret and placeholder to right edge.
        #expect(try caretX("empty-ta", offset: 0) > 180)
    }
}
