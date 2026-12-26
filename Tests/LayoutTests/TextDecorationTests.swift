import CSS
import CoreText
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Text decoration")
struct TextDecorationTests {
    private typealias Run = (text: String, font: CTFont, origin: CGPoint)
    private typealias Fill = (rect: CGRect, color: Color)

    /// Decorated text, where an underlined character has a blue line just below its baseline.
    @Test(arguments: [
        ("<a>ab <b style='color:red'>cd</b> ef</a> gh", "ab cd ef"),
        ("<a>ab<p style='color:red; font-size:10px'>cd</p></a>", "abcd"),
        ("<a>ab<i style='display:inline-block'>cd</i>ef</a>", "abef"),
        ("<a>ab<i style='float:right'>cd</i>ef</a>", "abef"),
        ("<a>ab<i style='position:absolute; left:200px'>cd</i>ef</a>", "abef"),
        ("<a>ab<i style='position:relative'>cd</i>ef</a>", "abcdef"),
        ("<a style='display:flex'><i>ab</i></a>", "ab"),
        // The items of a container are blocks, whatever their specified display.
        ("<a style='display:flex'><i style='display:inline-block'>ab</i></a>", "ab"),
        (
            "<a style='display:grid'><b style='display:contents'><i style='display:inline-flex'>ab</i></b></a>",
            "ab"
        ),
        ("<a style='display:-webkit-box'><i style='display:inline-block'>ab</i></a>", ""),
        ("<a style='display:table'><i>ab</i></a>", "ab"),
        ("<a style='display:contents'>ab <b>cd</b></a>", ""),
        ("<a style='visibility:hidden'><b style='visibility:visible'>cd</b>ab</a>", "cd"),
        ("<a style='text-decoration-line:none'>ab</a>", ""),
    ])
    func decorationsCrossTheInFlowDescendantsOfTheirBox(content: String, expected: String) {
        let (runs, fills) = render(content, css: "a { color:blue; text-decoration:underline }")
        let decorated = runs.filter { run in
            fills.contains { fill in
                fill.color == Color(0, 0, 1, 1) && fill.rect.minX < run.origin.x + 0.05
                    && fill.rect.maxX > run.origin.x + 1 && fill.rect.minY > run.origin.y
                    && fill.rect.minY < run.origin.y + 8
            }
        }
        #expect(decorated.map(\.text).joined() == expected.replacing(" ", with: ""))
        let gaps = fills.contains { fill in
            fill.rect.minX > 0 && !fills.contains { abs($0.rect.maxX - fill.rect.minX) < 0.05 }
        }
        // Only an atomic inline interrupts the line.
        #expect(gaps == content.contains("ab<i style='display:inline-block"))
    }

    /// A tenth of an em is four pixels here, and half of it separates the underline from the
    /// baseline. A second line follows after the thickness and one more pixel.
    @Test(arguments: [1.0, 2.0])
    func linesUseTheMetricsOfTheDecoratingBox(scale: Double) throws {
        let markup = "<a>x<sub style='font-size:10px; vertical-align:sub'>x</sub></a>"
        for (line, style) in [
            ("underline", "solid"), ("overline", "solid"), ("line-through", "solid"),
            ("underline", "double"), ("overline", "double"), ("line-through", "double"),
        ] {
            let css = "a { font:40px/60px Menlo; text-decoration:\(line) \(style) }"
            let (runs, fills) = render(markup, css: css, scale: scale)
            let run = try #require(runs.first)
            let ascent = (CTFontGetAscent(run.font) * scale).rounded() / scale
            let thickness = 4.0
            let top =
                switch line {
                case "underline": thickness / 2
                case "overline": -ascent - thickness
                default: ((-ascent / 3 - thickness / 2) * scale + 0.5).rounded(.down) / scale
                }
            var expected: Set = [top]
            if style == "double" {
                let second = line == "overline" ? -thickness - 1 / scale : thickness + 1 / scale
                let position = line == "line-through" ? -ascent / 3 - thickness / 2 : top
                expected.insert(((position + second) * scale + 0.5).rounded(.down) / scale)
            }
            let tops = Set<Double>(fills.map { (Double($0.rect.minY - run.origin.y) * 64).rounded() / 64 })
            #expect(tops == Set(expected.map { ($0 * 64).rounded() / 64 }), "\(line) \(style)")
            #expect(fills.allSatisfy { abs($0.rect.height - thickness) < 0.01 })
        }
    }

    /// Separate parts would show where their antialiased edges meet. Nested boxes add their own line.
    @Test(arguments: ["underline", "line-through", "underline double", "overline line-through"])
    func solidLinesCrossTheTextsOfOneLineInOnePart(decoration: String) throws {
        let css =
            "a { text-decoration:\(decoration) 6px red; text-decoration-skip-ink:none } u { text-decoration:underline blue }"
        let (runs, fills) = render("<a>ab cd <b style='font-weight:400'>ef</b> <u>gh</u></a>", css: css)
        let last = try #require(runs.last)
        let end = last.origin.x + last.font.advance(of: last.text)
        let red = fills.filter { $0.color == Color(1, 0, 0, 1) }
        #expect(red.count == (decoration.contains(" ") ? 2 : 1))
        // Glyphs start at whole pixels, and lines do not.
        #expect(red.allSatisfy { $0.rect.minX == 0 && abs($0.rect.maxX - end) <= 0.5 })
        let blue = fills.filter { $0.color == Color(0, 0, 1, 1) }
        #expect(blue.count == 1 && abs((blue.first?.rect.minX ?? 0) - last.origin.x) <= 0.5)
    }

    @Test func dashesKeepTheirRhythmAcrossTheTextsOfOneLine() throws {
        let css = "a { text-decoration:underline dashed 2px; text-decoration-skip-ink:none }"
        let (runs, fills) = render("<a>abc<b style='font-weight:400'>def</b> ghi</a>", css: css)
        let last = try #require(runs.last)
        let end = last.origin.x + last.font.advance(of: last.text)
        let starts = fills.map(\.rect.minX).sorted()
        let step = (end - 6) / Double(starts.count - 1)
        // Dashes of three times the thickness fill the line from end to end.
        #expect(abs(step - 10) < 2)
        #expect(fills.allSatisfy { abs($0.rect.width - 6) < 0.01 })
        for (index, start) in starts.enumerated() {
            #expect(abs(start - Double(index) * step) < 0.05)
        }
    }

    @Test func linesBelowTheTextPrecedeItAndLinesThroughItFollow() throws {
        let css = "a { color:blue; text-decoration:underline overline line-through 6px red }"
        let commands = commands("<a>x</a>", css: css)
        let text = try #require(commands.firstIndex { if case .text = $0 { true } else { false } })
        #expect(commands[..<text].count { if case .fill = $0 { true } else { false } } == 2)
        #expect(commands[text...].count { if case .fill = $0 { true } else { false } } == 1)
    }

    @Test func selectionHighlightsStayBelowUnderlines() throws {
        let engine = LayoutEngine(
            HTMLParser.parse("<a>ab cd</a>"),
            css: "a { text-decoration:underline red }",
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fonts: [:]
        )
        let selection = try #require(engine.selectAllText())
        let palette = SelectionPalette(foreground: Color(0, 0, 0, 1), background: Color(0, 1, 0, 1))
        let fills = engine.paint(scroll: 0, selection: selection, palette: palette).displayList.commands
            .compactMap { command -> Color? in
                if case .fill(_, let color, _) = command { color } else { nil }
            }
        let colors = fills.filter { $0 == palette.background || $0 == Color(1, 0, 0, 1) }
        // Two words and a space, then the line below all of them.
        #expect(colors == [palette.background, palette.background, palette.background, Color(1, 0, 0, 1)])
    }

    @Test(arguments: ["ltr", "rtl"])
    func ellipsisEndsTheUnderline(direction: String) throws {
        let css = """
            p { width:60px; overflow:hidden; white-space:nowrap; text-overflow:ellipsis; direction:\(direction) }
            """
        let (runs, fills) = render(
            "<p><a style='text-decoration:underline'>abc def ghi</a></p>",
            css: css
        )
        let marker = try #require(runs.last)
        #expect(marker.text == "…")
        let line = fills.reduce(CGRect.null) { $0.union($1.rect) }
        if direction == "ltr" {
            #expect(line.minX == 0 && abs(line.maxX - marker.origin.x) < 0.01)
        } else {
            let end = marker.origin.x + marker.font.advance(of: "…")
            #expect(abs(line.minX - end) < 0.01 && abs(line.maxX - 60) < 0.01)
        }
    }

    @Test(
        "text-decoration-skip-ink validates, inherits, skips descenders for auto, and preserves line-through"
    )
    func skipInkBehavior() throws {
        for valid in ["auto", "none", "all", "AUTO"] {
            #expect(StyleSheet.supports("text-decoration-skip-ink: \(valid)"))
        }
        for invalid in ["always", "auto none", "0"] {
            #expect(!StyleSheet.supports("text-decoration-skip-ink: \(invalid)"))
        }
        let sheet = StyleSheet("p { text-decoration-skip-ink: none; }", viewportWidth: 400)
        let p = Node(tag: "p")
        let span = Node(tag: "span")
        p.append(span)
        let parentStyle = sheet.style(for: p)
        #expect(parentStyle["text-decoration-skip-ink"] == "none")
        #expect(sheet.style(for: span, inheriting: parentStyle)["text-decoration-skip-ink"] == "none")

        let (_, autoFills) = render(
            "<a>pgy</a>",
            css: "a { text-decoration:underline red; text-decoration-skip-ink:auto }"
        )
        let (_, defaultFills) = render(
            "<a>pgy</a>",
            css: "a { text-decoration:underline red }"
        )
        let (_, noneFills) = render(
            "<a>pgy</a>",
            css: "a { text-decoration:underline red; text-decoration-skip-ink:none }"
        )
        let (_, allFills) = render(
            "<a>pgy</a>",
            css: "a { text-decoration:underline red; text-decoration-skip-ink:all }"
        )
        let (_, strikeAuto) = render(
            "<a>pgy</a>",
            css: "a { text-decoration:line-through red; text-decoration-skip-ink:auto }"
        )
        let (_, strikeAll) = render(
            "<a>pgy</a>",
            css: "a { text-decoration:line-through red; text-decoration-skip-ink:all }"
        )
        #expect(autoFills.count > 1)
        #expect(defaultFills.count == autoFills.count)
        #expect(noneFills.count == 1)
        #expect(allFills.isEmpty)
        #expect(strikeAuto.count == 1)
        #expect(strikeAll.count == 1)
    }

    private func commands(_ content: String, css: String, scale: Double = 1) -> [DrawCommand] {
        LayoutEngine.render(
            HTMLParser.parse("<!doctype html><body>\(content)</body>"),
            css: "body, p { margin:0 } body { font:20px/40px Menlo } \(css)",
            viewport: CGSize(width: 400, height: 240),
            scale: scale
        ).displayList.commands.filter {
            // The canvas is white.
            if case .fill(_, Color(1, 1, 1, 1), _) = $0 { false } else { true }
        }
    }

    private func render(_ content: String, css: String, scale: Double = 1) -> (runs: [Run], fills: [Fill]) {
        var runs: [Run] = []
        var fills: [Fill] = []
        for command in commands(content, css: css, scale: scale) {
            switch command {
            case .text(let text, let font, _, let origin, _): runs.append((text, font, origin))
            case .fill(let rect, let color, _): fills.append((rect, color))
            default: break
            }
        }
        return (runs, fills)
    }

    @Test func textEmphasisMarksRenderOverAndUnderGlyphs() throws {
        func textCommands(_ content: String, css: String) -> [(
            text: String, font: CTFont, color: Color, origin: CGPoint
        )] {
            commands(content, css: css).compactMap { command in
                guard case .text(let text, let font, let color, let origin, _) = command else {
                    return nil
                }
                return (text, font, color, origin)
            }
        }

        let over = textCommands("<p>a, b!</p>", css: "p { text-emphasis: filled dot red }")
        let baseOver = try #require(over.first { $0.text == "a," })
        let overMarks = over.filter { $0.text == "\u{2022}" }
        #expect(overMarks.count == 2)
        for mark in overMarks {
            #expect(mark.color == Color(1, 0, 0, 1))
            #expect(mark.origin.y < baseOver.origin.y)
            #expect(CTFontGetSize(mark.font) == 10)
        }

        // Under position places marks below the base glyph baseline; shorthand preserves position.
        let under = textCommands(
            "<p><span>ab</span></p>",
            css: "p { text-emphasis-position: under left; text-emphasis: open circle blue }"
        )
        let baseUnder = try #require(under.first { $0.text == "ab" })
        let underMarks = under.filter { $0.text == "\u{25CB}" }
        #expect(underMarks.count == 2)
        for mark in underMarks {
            #expect(mark.color == Color(0, 0, 1, 1))
            #expect(mark.origin.y > baseUnder.origin.y)
        }

        // String style uses only the first grapheme cluster and skips whitespace/punctuation.
        let custom = textCommands(
            "<p>x y!</p>",
            css: "p { text-emphasis-style: '*z'; color: rgb(0, 128, 0) }"
        )
        let customMarks = custom.filter { $0.text == "*" }
        #expect(customMarks.count == 2)
        #expect(customMarks.allSatisfy { $0.color == Color(0, 128.0 / 255.0, 0, 1) })

        // text-emphasis: none emits no marks.
        let none = textCommands("<p>ab</p>", css: "p { text-emphasis: none }")
        #expect(none.count == 1)
        #expect(none[0].text == "ab")

        // Emphasis marks live outside box.lines so textBaseline(last:) and textSources stay intact.
        let doc = HTMLParser.parse(
            "<!doctype html><body><p class='emph'><span>ab</span><b>cd</b></p><p class='plain'><span>ab</span><b>cd</b></p></body>"
        )
        let engine = LayoutEngine(
            doc,
            css:
                "body, p { margin:0 } body { font:20px/40px Menlo } .emph span { text-emphasis: filled dot red }",
            viewport: CGSize(width: 400, height: 240),
            images: [:],
            fonts: [:]
        )
        var boxes: [String: Box] = [:]
        var stack = [engine.root]
        while let box = stack.popLast() {
            if let cls = box.node["class"] { boxes[cls] = box }
            stack.append(contentsOf: box.children)
        }
        let emph = try #require(boxes["emph"])
        let plain = try #require(boxes["plain"])
        let emphTexts = emph.lines.filter {
            if case .text = $0 { return true }
            return false
        }
        #expect(emph.textBaseline(last: true) == plain.textBaseline(last: true))
        #expect(emphTexts.count == emph.textSources.count)
        #expect(emph.emphasisMarks.count == 2)
    }

    @Test("text-emphasis-skip controls which characters receive emphasis marks")
    func textEmphasisSkipBehavior() {
        func textCommands(_ content: String, css: String) -> [(
            text: String, font: CTFont, color: Color, origin: CGPoint
        )] {
            commands(content, css: css).compactMap { command in
                guard case .text(let text, let font, let color, let origin, _) = command else {
                    return nil
                }
                return (text, font, color, origin)
            }
        }
        // Default skips spaces and punctuation, keeps letters and symbols: "a,+ !" -> "a", "+" (2 marks).
        let defaultMarks = textCommands("<p>a,+ !</p>", css: "p { text-emphasis: filled dot red }")
            .filter { $0.text == "\u{2022}" }
        #expect(defaultMarks.count == 2)

        // none marks every character including internal space and punctuation: "a, !" -> 4 marks.
        let noneMarks = textCommands(
            "<p>a, !</p>",
            css: "p { text-emphasis: filled dot red; text-emphasis-skip: none }"
        ).filter { $0.text == "\u{2022}" }
        #expect(noneMarks.count == 4)

        // symbols skips "+" and "$", keeping "a" and "b": "a+$b" -> 2 marks.
        let symbolMarks = textCommands(
            "<p>a+$b</p>",
            css: "p { text-emphasis: filled dot red; text-emphasis-skip: symbols }"
        ).filter { $0.text == "\u{2022}" }
        #expect(symbolMarks.count == 2)

        // narrow skips ASCII/narrow letters while keeping wide CJK characters: "a漢bあ" -> 2 marks.
        let narrowMarks = textCommands(
            "<p>a漢bあ</p>",
            css: "p { text-emphasis: filled dot red; text-emphasis-skip: narrow }"
        ).filter { $0.text == "\u{2022}" }
        #expect(narrowMarks.count == 2)

        // Inherits into child spans.
        let inheritedMarks = textCommands(
            "<p><span>a,!</span></p>",
            css: "p { text-emphasis-skip: none } span { text-emphasis: filled dot red }"
        ).filter { $0.text == "\u{2022}" }
        #expect(inheritedMarks.count == 3)
    }
}

extension CTFont {
    fileprivate func advance(of text: String) -> Double {
        CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(attributedText(text, font: self, spacing: TextSpacing())),
            nil,
            nil,
            nil
        )
    }
}
