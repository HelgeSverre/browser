import CSS
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

/// Lines in Menlo, where every character is one column wide. Positions are in columns.
@Suite("Line alignment")
struct LineAlignmentTests {
    /// Each expected line lists the column where each word starts.
    @Test(
        arguments: [
            ("aa bb cc dd", "text-align:justify", [[0, 4, 8], [0]]),
            ("aa bb cc dd", "text-align:justify; text-align-last:center", [[0, 4, 8], [4]]),
            ("aa bb<br>cc", "text-align:justify", [[0, 3], [0]]),
            ("aa bb<br>cc", "text-align-last:justify", [[0, 8], [0]]),
            ("aa bb", "text-align-last:end", [[5]]),
            ("aa bb", "direction:rtl", [[5, 8]]),
            ("aa bb", "direction:rtl; text-align:end", [[0, 3]]),
            // A word without room keeps its start edge.
            ("aaaaaaaaaaaa", "direction:rtl", [[-2]]),
            ("aaaaaaaaaaaa", "direction:rtl; text-align:center", [[-2]]),
            ("aaaaaaaaaaaa", "text-align:right", [[0]]),
            ("<p style='direction:ltr; text-align:match-parent'>aa</p>", "direction:rtl", [[8]]),
            ("aa b cc ddd", "text-align:justify", [[0, 4.5, 8], [0]]),
            ("aa b cc ddd", "text-align:justify; text-justify:none", [[0, 3, 5], [0]]),
            ("aa&nbsp;b cc ddd", "text-align:justify", [[0, 4.5, 8], [0]]),
            // A collapsed space without room does not make another line.
            ("aa bbb cccc ", "text-align:justify; width:11.2col", [[0, 3, 7]]),
            ("<i>aa <b>b</b></i> cc ddd", "text-align:justify", [[0, 4.5, 8], [0]]),
            // Spaces that hang after the line take no part.
            ("aa b cc  ddd", "text-align:justify; white-space:pre-wrap", [[0, 4.5, 8], [0]]),
        ] as [(String, String, [[Double]])]
    )
    func justifiedWordsReachBothEdges(content: String, style: String, expected: [[Double]]) {
        let lines = lines(content, style: style, columns: 10)
        #expect(lines.count == expected.count)
        for (line, starts) in zip(lines, expected) {
            let words = line.filter { $0.text != " " && $0.text != "\u{A0}" && $0.text != "  " }
            for start in starts { #expect(words.contains { abs($0.start - start) < 0.05 }, "\(start)") }
        }
    }

    /// Four columns remain, for three gaps between characters.
    @Test func charactersSpreadOverTheLine() {
        let style = "text-align-last:justify; text-justify:inter-character"
        let line = lines("abcd", style: style, columns: 10)[0]
        #expect(abs((line.last?.end ?? 0) - 10) < 0.05)
        #expect(abs((line.last?.start ?? 0) - 9) < 0.05)
    }

    /// Ideographs allow room on both sides, so 日 and 本 and the letter after them get equal parts.
    @Test func ideographsSpreadWithoutSpaces() {
        let line = lines("日本a", style: "text-align-last:justify", columns: 10)[0]
        #expect(abs((line.last?.end ?? 0) - 10) < 0.05)
        #expect(abs((line.last?.start ?? 0) - 9) < 0.05)
        #expect(lines("ab", style: "text-align-last:justify", columns: 10)[0].last?.end ?? 0 < 2.05)
    }

    @Test func selectionAndLinksFollowJustifiedWords() throws {
        let document = HTMLParser.parse("<!doctype html><section>aa <a href=x>bb</a> cc</section>")
        let layout = layout(document, style: "text-align:justify", columns: 6)
        let link = try #require(document.descendants.first { $0.tag == "a" })
        let box = try #require(layout.clientBoxes(scroll: 0)[ObjectIdentifier(link)]?.rects.first)
        #expect(abs(box.minX / column - 4) < 0.05 && abs(box.width / column - 2) < 0.05)
        let selection = try #require(layout.selectAllText())
        let rects = layout.selectionRects(for: selection, scroll: 0).filter { $0.minY < 10 }
        #expect(abs((rects.map(\.maxX).max() ?? 0) / column - 6) < 0.05)
        #expect(layout.selectedText(in: selection) == "aa bb cc")
    }

    @Test(
        arguments: [
            ("aa bb cc dd", "text-indent:3col", [3, 0]),
            ("aa bb cc dd", "text-indent:30%", [3, 0]),
            ("aa bb cc dd", "text-indent:3col hanging", [0, 3]),
            ("aa bb<br>cc dd", "text-indent:3col", [3, 0]),
            ("aa bb<br>cc dd", "text-indent:3col each-line", [3, 3]),
            ("aa bb cc dd<br>ee", "text-indent:3col each-line hanging", [0, 3, 0]),
            ("aa bb cc dd ee", "text-indent:-2col", [-2, 0]),
            ("aa bb", "text-indent:3col; text-align:right", [5]),
            ("aa bb", "text-indent:3col; text-align:center", [4]),
            ("aa bb", "text-indent:3col; direction:rtl", [2]),
            // A block starts with its own first line, and the text after it is not first.
            ("aa<p>bb</p>cc", "text-indent:3col", [3, 3, 0]),
            ("<p>bb</p>cc", "text-indent:3col", [3, 0]),
            ("<i style='float:right'>z</i>aa", "text-indent:3col", [3]),
            // The length keeps the font size of the box that declares it.
            ("<p style='font-size:8px'>aa</p>", "text-indent:16px", [16 / 9.6]),
            ("<p style='font-size:8px'>aa</p>", "text-indent:1em", [16 / 9.6]),
            ("<p style='font-size:8px'>aa</p>", "text-indent:calc(1em + 3.2px)", [19.2 / 9.6]),
            ("<p style='font-size:8px'>aa</p>", "text-indent:calc(1em + 10%)", [16 / 9.6 + 1]),
        ] as [(String, String, [Double])]
    )
    func linesStartAfterTheirIndent(content: String, style: String, expected: [Double]) {
        let starts = lines(content, style: style, columns: 10).compactMap { line in
            line.first { $0.text != "z" }?.start
        }
        #expect(starts.count == expected.count)
        for (start, value) in zip(starts, expected) { #expect(abs(start - value) < 0.05) }
    }

    /// Two lines of eight columns each, where greedy lines have eleven and five.
    @Test func balancedLinesIncludeTheirIndent() {
        let style = "text-indent:3col; text-wrap:balance"
        let lines = lines("aa bb cc dd ee", style: style, columns: 11).map { $0.map(\.text).joined() }
        #expect(lines == ["aa bb", "cc dd ee"])
    }

    @Test func indentsCountInIntrinsicWidths() throws {
        func width(_ content: String, _ style: String) throws -> Double {
            let document = HTMLParser.parse(
                "<!doctype html><section><p style='\(pixels(style))'>\(content)</section>"
            )
            let node = try #require(document.descendants.first { $0.tag == "p" })
            let layout = layout(document, style: "", columns: 20)
            let rect = try #require(layout.clientBoxes(scroll: 0)[ObjectIdentifier(node)]?.rects.first)
            return rect.width / column
        }
        for (content, style, expected) in [
            ("aa bb", "width:max-content; text-indent:3col", 8.0),
            ("aa bb", "width:max-content; text-indent:50%", 5),
            ("aa<br>bbbb", "width:max-content; text-indent:3col hanging", 7),
            ("aaa bb", "width:min-content; text-indent:3col", 6),
            ("aa <b>bbbb</b>", "width:min-content; text-indent:3col", 5),
            ("aa <b>bbbb</b>", "width:min-content; text-indent:3col hanging", 7),
            ("aa bb", "width:min-content; text-indent:-9col", 2),
        ] as [(String, String, Double)] {
            #expect(abs(try width(content, style) - expected) < 0.1, "\(content) \(style)")
        }
    }

    @Test(arguments: ["ltr", "rtl"])
    func textMovedOutOfItsBoxAddsNoScrollOverflow(direction: String) {
        let document = HTMLParser.parse("<!doctype html><section>aa bb</section>")
        let style = "text-indent:-9999px; overflow:auto; direction:\(direction)"
        var bounds: [CGRect] = []
        layout(document, style: style, columns: 4).root.visitStyleTree { box in
            #expect(box.scrollableExtent == .zero)
            bounds += box.textSources.map(\.bounds)
        }
        #expect(!bounds.isEmpty)
        #expect(bounds.allSatisfy { direction == "rtl" ? $0.minX > 4 * column : $0.maxX < 0 })
    }

    /// The first line is two columns too long, and the second one ends at the right edge.
    @Test func linesPastTheLeftEdgeScrollIntoView() throws {
        let document = HTMLParser.parse(
            "<!doctype html><section><p style='padding-left:1px'>aaaaaaaaaaaa<br>bb</p></section>"
        )
        let style = "direction:rtl; overflow:auto; white-space:nowrap"
        let layout = layout(document, style: style, columns: 10)
        var port = layout.root
        layout.root.visitStyleTree { if $0.node.tag == "section" { port = $0 } }
        let size = try #require(layout.clientBoxes(scroll: 0)[ObjectIdentifier(port.node)]?.scrollSize)
        #expect(abs(size.width / column - 12) < 0.05)

        func starts(_ commands: [DrawCommand]) -> [Double] {
            commands.flatMap { command -> [Double] in
                switch command {
                case .text(_, _, _, let origin, _): [(origin.x / column).rounded()]
                case .group(_, _, let children): starts(children)
                default: []
                }
            }
        }
        #expect(starts(layout.paint(scroll: 0).displayList.commands) == [-2, 8])
        port.setScrollOffset(CGPoint(x: -100, y: 0))
        #expect(abs(port.scrollOffset.x / column + 2) < 0.1)
        #expect(starts(layout.paint(scroll: 0).displayList.commands) == [0, 10])
    }

    @Test func bidiReordersMixedLTRAndRTLText() {
        // Under direction: ltr, order is "abc", "שלום", "def" left-to-right.
        let ltr = lines("abc שלום def", style: "direction:ltr; white-space:nowrap", columns: 30)
        #expect(ltr.count == 1)
        let ltrTexts = ltr[0].map(\.text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        #expect(ltrTexts == ["abc", "שלום", "def"])
        let ltrStarts = ltr[0].filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.map(\.start)
        #expect(ltrStarts.count == 3 && ltrStarts[0] < ltrStarts[1] && ltrStarts[1] < ltrStarts[2])

        // Under direction: rtl, visual order left-to-right is "def", "שלום", "abc".
        let rtl = lines("abc שלום def", style: "direction:rtl; white-space:nowrap", columns: 30)
        #expect(rtl.count == 1)
        let rtlNonSpace = rtl[0].filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        #expect(rtlNonSpace.map(\.text) == ["def", "שלום", "abc"])
        let rtlStarts = rtlNonSpace.map(\.start)
        #expect(rtlStarts.count == 3 && rtlStarts[0] < rtlStarts[1] && rtlStarts[1] < rtlStarts[2])
    }

    @Test func bidiOverrideReversesVisualCharacterOrder() {
        let override = lines(
            "abc",
            style: "unicode-bidi:bidi-override; direction:rtl; white-space:nowrap",
            columns: 20
        )
        #expect(override.count == 1)
        let ordered = override[0].sorted { $0.start < $1.start }.map(\.text)
        #expect(ordered == ["c", "b", "a"])

        let ltrOverride = lines(
            "שלום",
            style: "unicode-bidi:bidi-override; direction:ltr; white-space:nowrap",
            columns: 20
        )
        #expect(ltrOverride.count == 1)
        let ltrOrdered = ltrOverride[0].sorted { $0.start < $1.start }.map(\.text)
        #expect(ltrOrdered == ["ש", "ל", "ו", "ם"])
    }

    @Test func bidiIsolatePreventsDirectionBleedIntoAdjacentNumbers() {
        let isolated = lines(
            "Item <span style='unicode-bidi:isolate;direction:rtl'>שלום</span> 1",
            style: "direction:ltr; white-space:nowrap",
            columns: 30
        )
        #expect(isolated.count == 1)
        let parts = isolated[0]
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.start < $1.start }
            .map(\.text)
        #expect(parts == ["Item", "שלום", "1"], "isolated=\(isolated[0])")

        // Deeply nested isolate controls past UAX #9 maxDepth (125) must not overflow the stack.
        let deep = String(repeating: "\u{2066}", count: 300) + "abc"
        let deepLines = lines(deep, style: "direction:ltr; white-space:nowrap", columns: 40)
        #expect(deepLines.count == 1)
        #expect(deepLines[0].contains { $0.text.contains("abc") })
    }

    @Test func bidiPlaintextAlignsEachParagraphByFirstStrongCharacter() {
        let result = lines(
            "שלום<br>hello",
            style: "unicode-bidi:plaintext; white-space:nowrap",
            columns: 20
        )
        #expect(result.count == 2)
        // RTL-leading paragraph aligns right (end near 20 col); LTR-leading aligns left (start == 0).
        #expect(abs(result[0][0].end - 20) < 0.5)
        #expect(abs(result[1][0].start) < 0.1)
    }

    @Test func bidiPairedInlineSpanBordersStayIntact() throws {
        let document = HTMLParser.parse(
            "<!doctype html><section>a <span id='s' style='border-left:2px solid red;border-right:4px solid blue;padding:0 3px'>שלום</span> b</section>"
        )
        let engine = layout(document, style: "direction:rtl; white-space:nowrap", columns: 30)
        let commands = engine.paint(scroll: 0).displayList.commands
        // Ensure no negative-width fills were emitted and the span has positive border/background geometry.
        func check(_ list: [DrawCommand]) {
            for command in list {
                switch command {
                case .fill(let rect, _, _):
                    #expect(rect.width >= 0 && rect.height >= 0)
                case .group(_, _, let children):
                    check(children)
                default:
                    continue
                }
            }
        }
        check(commands)
        let span = try #require(document.descendants.first { $0["id"] == "s" })
        let rect = try #require(engine.clientBoxes(scroll: 0)[ObjectIdentifier(span)]?.rects.first)
        #expect(rect.width > 0 && rect.height > 0)
    }

    @Test func pureLTRTextRemainsUnchanged() {
        let result = lines("alpha beta", style: "direction:ltr; white-space:nowrap", columns: 20)
        #expect(result.count == 1)
        let words = result[0].filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        #expect(words.map(\.text) == ["alpha", "beta"])
        #expect(words[0].start < words[1].start)
        #expect(abs(words[0].start) < 0.1)
    }

    private let column = 16 * 1233.0 / 2048

    /// Lengths in `col` are in columns.
    private func pixels(_ style: String) -> String {
        style.replacing(/(-?[0-9.]+)col/) { "\((Double($0.1) ?? 0) * column)px" }
    }

    private func layout(_ document: Node, style: String, columns: Int) -> LayoutEngine {
        LayoutEngine(
            document,
            css: """
                body, p { margin:0; font:16px/20px Menlo }
                b, i { font-weight:400; font-style:normal }
                section { width:\(Double(columns) * column)px; \(pixels(style)) }
                """,
            viewport: CGSize(width: 400, height: 200),
            images: [:],
            fonts: [:]
        )
    }

    /// The text on each line with its extent.
    private func lines(_ content: String, style: String, columns: Int) -> [[(
        text: String, start: Double, end: Double
    )]] {
        var runs: [(y: Double, text: String, start: Double, end: Double)] = []
        let document = HTMLParser.parse("<!doctype html><section>\(content)</section>")
        layout(document, style: style, columns: columns).root.visitStyleTree { box in
            // Boxes nest without padding here, so only their vertical position moves the text.
            for source in box.textSources {
                guard case .text(let text, _, _, let origin, let spacing) = source.command else { continue }
                runs.append(
                    (
                        box.frame.minY + origin.y, text, origin.x / column,
                        (source.bounds.maxX - spacing.letter) / column
                    )
                )
            }
        }
        return Dictionary(grouping: runs, by: \.y).sorted { $0.key < $1.key }.map { line in
            line.value.map { ($0.text, $0.start, $0.end) }
        }
    }
}
