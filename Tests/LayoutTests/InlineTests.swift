import CSS
import CoreText
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Inline layout")
struct InlineTests {
    @Test func textMeasurementsRespectFontAndSpacing() {
        let engine = Engine(
            viewport: CGSize(width: 200, height: 80),
            sheet: StyleSheet(author: "", userAgent: userAgentCSS, viewportWidth: 200),
            images: [:],
            fonts: FontBook(fonts: [:])
        )
        func sample(_ style: ComputedStyle) -> Box {
            Box(node: Node(tag: "span"), style: style, parent: nil, engine: engine)
        }
        let plain = sample([:])
        let first = engine.textWidth("measure", box: plain)
        #expect(engine.textWidth("measure", box: sample([:])) == first)
        #expect(engine.textWidth("measure", box: sample(["letter-spacing": "2px"])) > first)
        #expect(engine.textWidth("measure", box: sample(["font-size": "32px"])) > first)
    }

    @Test func runWidthMatchesCoreTextAcrossSingleCharASCIIAndShaping() {
        let engine = Engine(
            viewport: CGSize(width: 200, height: 80),
            sheet: StyleSheet(author: "", userAgent: userAgentCSS, viewportWidth: 200),
            images: [:],
            fonts: FontBook(fonts: [:])
        )
        let samples = [" ", "a", "A", "W", "AV", "To", "Wa", "office", "fi", "hello", "123.45", "café"]
        for name in ["Helvetica", "Menlo", "Times New Roman", "Georgia"] {
            let font = CTFontCreateWithName(name as CFString, 16, nil)
            for text in samples {
                let expected = CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(
                        attributedText(text, font: font, spacing: TextSpacing())
                    ),
                    nil,
                    nil,
                    nil
                )
                // Call twice to cover both miss and cache-hit paths.
                let first = engine.runWidth(text, font: font, spacing: TextSpacing())
                let second = engine.runWidth(text, font: font, spacing: TextSpacing())
                #expect(first == expected)
                #expect(second == expected)

                let tracked = TextSpacing(letter: 1.5)
                let expectedTracked = CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(attributedText(text, font: font, spacing: tracked)),
                    nil,
                    nil,
                    nil
                )
                #expect(engine.runWidth(text, font: font, spacing: tracked) == expectedTracked)

                let wordSpaced = TextSpacing(letter: 1.5, word: 2.25)
                let expectedWordSpaced = CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(attributedText(text, font: font, spacing: wordSpaced)),
                    nil,
                    nil,
                    nil
                )
                #expect(
                    abs(engine.runWidth(text, font: font, spacing: wordSpaced) - expectedWordSpaced) < 1e-12
                )
            }
        }
        // Synthetic small-caps font must keep its capitalized shaping width.
        let caps = attach(
            {
                var value = FontSynthesis()
                value.capitalScale = 0.7
                return value
            }(),
            to: CTFontCreateWithName("Helvetica" as CFString, 11.2, nil)
        )
        for text in ["a", "abc"] {
            let expected = CTLineGetTypographicBounds(
                CTLineCreateWithAttributedString(attributedText(text, font: caps, spacing: TextSpacing())),
                nil,
                nil,
                nil
            )
            #expect(engine.runWidth(text, font: caps, spacing: TextSpacing()) == expected)
        }
    }

    @Test func fontTextMetricsReuseAcrossEnginesAndEnforceBounds() throws {
        func makeEngine(fonts: FontBook = FontBook(fonts: [:])) -> Engine {
            Engine(
                viewport: CGSize(width: 240, height: 80),
                sheet: StyleSheet(author: "", userAgent: userAgentCSS, viewportWidth: 240),
                images: [:],
                fonts: fonts
            )
        }

        // System fonts reuse cached metrics across distinct Engine instances.
        let systemBook = FontBook(fonts: [:])
        let sysFont = systemBook.font(family: "Helvetica", size: 17, weight: 400, italic: false)
        let firstEngine = makeEngine(fonts: systemBook)
        let expected = CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(
                attributedText("measurement", font: sysFont, spacing: TextSpacing())
            ),
            nil,
            nil,
            nil
        )
        let firstWidth = firstEngine.runWidth("measurement", font: sysFont, spacing: TextSpacing())
        #expect(firstWidth == expected)
        firstEngine.flushTextMetrics()

        let secondEngine = makeEngine(fonts: systemBook)
        let seeded = secondEngine.metrics(for: sysFont)
        #expect(seeded.plainWidths["measurement"] == expected)
        #expect(secondEngine.runWidth("measurement", font: sysFont, spacing: TextSpacing()) == expected)

        // Local FontFile caches metrics across fresh FontBook/Engine instances
        // keyed by variant properties rather than CTFont pointer identity.
        let file = try #require(FontFile(localName: "Helvetica"))
        let rule = FontFaceRule(family: "TestFace", descriptors: [])
        let source = FontSource(rule: rule, file: file)
        let pageBook1 = FontBook(sources: [source], viewportWidth: 240)
        let pageFont1 = pageBook1.font(family: "TestFace", size: 18, weight: 400, italic: false)
        let pageExpected = CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(
                attributedText("variant", font: pageFont1, spacing: TextSpacing())
            ),
            nil,
            nil,
            nil
        )
        let pageEngine1 = makeEngine(fonts: pageBook1)
        #expect(pageEngine1.runWidth("variant", font: pageFont1, spacing: TextSpacing()) == pageExpected)
        pageEngine1.flushTextMetrics()

        let pageBook2 = FontBook(sources: [source], viewportWidth: 240)
        let pageFont2 = pageBook2.font(family: "TestFace", size: 18, weight: 400, italic: false)
        let pageEngine2 = makeEngine(fonts: pageBook2)
        let pageSeeded = pageEngine2.metrics(for: pageFont2)
        #expect(pageSeeded.plainWidths["variant"] == pageExpected)
        #expect(pageEngine2.runWidth("variant", font: pageFont2, spacing: TextSpacing()) == pageExpected)

        // LRU capacity evicts the oldest entry while keeping recent entries intact.
        let lru = FontTextMetricsLRU<Int>(capacity: 2)
        var s1 = FontTextMetricsSnapshot()
        s1.plainWidths["a"] = 1
        var s2 = FontTextMetricsSnapshot()
        s2.plainWidths["b"] = 2
        var s3 = FontTextMetricsSnapshot()
        s3.plainWidths["c"] = 3
        lru.merge(s1, for: 1, font: nil)
        lru.merge(s2, for: 2, font: nil)
        _ = lru.snapshot(for: 1)  // touch key 1 so key 2 becomes oldest
        lru.merge(s3, for: 3, font: nil)
        #expect(lru.count == 2)
        #expect(lru.snapshot(for: 1)?.plainWidths["a"] == 1)
        #expect(lru.snapshot(for: 2) == nil)
        #expect(lru.snapshot(for: 3)?.plainWidths["c"] == 3)

        // Per-font snapshot merge honors resident-memory caps.
        var target = FontTextMetricsSnapshot()
        var overflow = FontTextMetricsSnapshot()
        for index in 0..<(FontTextMetricsSnapshot.maxPlainWidths + 50) {
            overflow.plainWidths["w\(index)"] = Double(index)
        }
        target.merge(from: overflow)
        #expect(target.plainWidths.count == FontTextMetricsSnapshot.maxPlainWidths)
    }

    @Test(arguments: [61, 100])
    func inlinePaddingAndBackgroundAreSlicedAcrossLines(width: Int) throws {
        let wrapped = width == 61
        let style = "font:16px/26px Menlo"
        let plain = render("<span>ab\(wrapped ? "<br>" : " ")cd</span>!", style: style, width: width)
        let decorated = render(
            "<span style='padding:3px 5px; background:red'>ab cd</span>!",
            style: style,
            width: width
        )
        let first = try #require(decorated.runs.first)
        let last = try #require(decorated.runs.first { $0.text == "cd" })
        let reference = try #require(plain.runs.first { $0.text == "cd" })
        let following = try #require(decorated.runs.last)
        #expect(first.origin.x == 5)
        #expect(last.origin.x == reference.origin.x + (wrapped ? 0 : 5))
        #expect(last.origin.y == reference.origin.y)
        #expect(following.origin.x == (try #require(plain.runs.last)).origin.x + (wrapped ? 5 : 10))
        let backgrounds = decorated.fills.filter { !plain.fills.contains($0) }
        #expect(backgrounds.count == (wrapped ? 2 : 1))
        let metrics = FontMetrics(first.font, scale: 1)
        for fill in backgrounds {
            #expect(fill.minX == 0)
            #expect(abs(fill.height - (metrics.ascent + metrics.descent + 6)) < 0.001)
        }
    }

    /// The box fits its first line, which leaves no room for the space before the break.
    @Test(arguments: [
        ("first <br> next", 1), ("first<br>next", 1), ("<b>first </b><br>next", 1),
        ("first <b></b><br>next", 1), ("first <b><br></b>next", 1), ("first <b><br>next</b>", 1),
        ("first <br><br>next", 2), ("first <br> <br> next", 2),
    ])
    func collapsedSpaceBeforeABreakDoesNotAddALine(html: String, lines: CGFloat) throws {
        for wrap in ["auto", "balance", "pretty"] {
            let result = render(
                "<div style='display:inline-block; text-wrap:\(wrap)'>\(html)</div>",
                style: "font:16px/20px Menlo",
                width: 300
            )
            let first = try #require(result.runs.first { $0.text.hasPrefix("first") })
            let next = try #require(result.runs.first { $0.text.hasSuffix("next") })
            #expect(next.origin.y - first.origin.y == lines * 20, "text-wrap: \(wrap)")
            #expect(next.origin.x == first.origin.x)
        }
    }

    /// Items are 20px wide and each side of a box adds 10px. A rect lists its x, y and width.
    @Test(arguments: [
        // The end edge takes the room of a fourth item, which fits in the sliced box.
        ("<b>.....</b>", 90, [[0, 0, 80], [0, 20, 60]], 40),
        ("<b class=slice>.....</b>", 90, [[0, 0, 90], [0, 20, 30]], 40),
        ("<b>..<br>.</b>", 90, [[0, 0, 60], [0, 20, 40]], 40),
        ("<b class=slice>..<br>.</b>", 90, [[0, 0, 50], [0, 20, 30]], 40),
        // An empty line between breaks has a fragment, unlike one after the last break.
        ("<b>.<br><br>.</b>", 90, [[0, 0, 40], [0, 20, 20], [0, 40, 40]], 60),
        ("<b>.<br></b>", 90, [[0, 0, 40]], 20),
        ("<b>.<br></b>.", 90, [[0, 0, 40]], 40),
        ("<b>.<div></div>.</b>", 90, [[0, 0, 40], [0, 30, 40]], 50),
        // Nested boxes, outermost first.
        ("<b class=slice><b>....</b></b>", 90, [[0, 0, 90], [0, 20, 50], [10, 0, 80], [0, 20, 40]], 40),
        ("<b><b class=slice>....</b></b>", 90, [[0, 0, 90], [0, 20, 50], [10, 0, 70], [10, 20, 30]], 40),
        ("<b><b>.<br>.</b></b>", 90, [[0, 0, 60], [0, 20, 60], [10, 0, 40], [10, 20, 40]], 40),
        // Margins repeat outside the border box.
        ("<b style='margin:0 7px'>....</b>", 90, [[7, 0, 60], [7, 20, 60]], 40),
        // Decoration wider than the line leaves one item on each.
        ("<b>...</b>", 15, [[0, 0, 40], [0, 20, 40], [0, 40, 40]], 60),
        // A float fits beside the content and its closing edge, or waits for the next line.
        ("<b>..<i style='float:left;width:30px'></i>.</b>", 90, [[30, 0, 60], [0, 20, 40]], 40),
        ("<b>..<i style='float:left;width:31px'></i>.</b>", 90, [[0, 0, 80]], 20),
        ("<b>.<br><i style='float:left;width:60px'></i>.</b>", 90, [[0, 0, 40], [0, 30, 40]], 50),
        ("<b style='box-decoration-break:clones'>.<br>.</b>", 90, [[0, 0, 40], [0, 20, 40]], 40),
    ])
    func clonedDecorationSurroundsEveryInlineFragment(
        content: String,
        width: Double,
        expected: [[Double]],
        height: Double
    ) throws {
        let result = try inlineFragments(content, style: "width:\(width)px")
        #expect(result.rects.map { [$0.minX, $0.minY, $0.width].map(Double.init) } == expected)
        #expect(Double(result.container.height) == height)
    }

    @Test(arguments: [
        ("<b>..<br>.</b>", 60), ("<b class=slice>..<br>.</b>", 50), ("<b>.<br>...</b>", 80),
        ("<b>.<br></b>", 40), ("<b><b>.<br>.</b></b>", 60), ("<b>.<div></div>..</b>", 60),
    ])
    func shrinkToFitWidthIncludesClonedDecoration(content: String, width: Double) throws {
        for sizing in ["max-content", "fit-content"] {
            let result = try inlineFragments(content, style: "width:\(sizing)")
            #expect(Double(result.container.width) == width)
        }
    }

    /// Lines have room for `columns` characters and one pair of edges.
    @Test(arguments: [
        ("<b>xx xx xx</b>", "", 5, [5, 2]),
        ("<b>xx xx </b>xx xx", "", 5, [5]),
        ("<b>xxxxxxx</b>", "overflow-wrap:anywhere", 3, [3, 3, 1]),
        ("<b>xx-xx-xx</b>", "", 3, [3, 3, 2]),
        ("<b>xx xx xx xx xx xx</b>", "", 14, [14, 2]),
        ("<b>xx xx xx xx xx xx</b>", "text-wrap:balance", 14, [8, 8]),
        ("xx <b>xx xx xx xx</b> xx xx", "text-wrap:balance", 14, [8, 2]),
        ("xx <b>xx xx </b>xx xx xx xx", "text-wrap:balance", 14, [5]),
        ("<b>xx xx </b>xx", "text-wrap:balance", 5, [2, 3]),
        // A float that leaves no room moves the word down with its opening edges.
        ("<b>x<br><i style='float:left;width:100%'></i>xx</b>", "overflow-wrap:anywhere", 3, [1, 2]),
        ("<b>x<br><i style='float:left;width:100%'></i>xx xx</b>", "overflow-wrap:anywhere", 3, [1, 2, 2]),
    ])
    func clonedEdgesReserveSpaceWhenBreakingText(
        content: String,
        style: String,
        columns: Double,
        expected: [Double]
    ) throws {
        let font = "font:16px/20px Menlo"
        let character = try #require(try inlineFragments("<b>x</b>", style: font).rects.first).width - 20
        let width = columns * character + 20.5
        let result = try inlineFragments(content, style: "\(font); \(style); width:\(width)px")
        try #require(result.rects.count == expected.count)
        for (rect, count) in zip(result.rects, expected) {
            #expect(abs(rect.width - (count * character + 20)) < 0.1)
            #expect(rect.maxX <= width)
        }
    }

    /// The space before the break has no room but collapses, so it holds no fragment.
    @Test(arguments: [("auto", [8, 2, 8, 2]), ("pretty", [8, 2, 8, 2]), ("balance", [5, 5, 8, 2])])
    func collapsedSpaceBeforeForcedBreakAddsNoClonedFragment(wrap: String, expected: [Double]) throws {
        let font = "font:16px/20px Menlo"
        func fragments(_ text: String, style: String = "") throws -> [CGRect] {
            try inlineFragments("<b style='border:0; padding:0 2px'>\(text)</b>", style: "\(font); \(style)")
                .rects
        }
        let character = Double(try #require(try fragments("x").first).width) - 4
        let rects = try fragments(
            "xx xx xx xx xxxxxxxx <br>xx",
            style: "text-wrap:\(wrap); width:\(8 * character + 4.5)px"
        )
        #expect(rects.map { ((Double($0.width) - 4) / character).rounded() } == expected)
    }

    /// Corner radii run clockwise from the top left.
    @Test(arguments: [
        ("clone", [[4, 4, 4, 4], [4, 4, 4, 4]]),
        ("slice", [[4, 0, 0, 4], [0, 4, 4, 0]]),
    ])
    func clonedBackgroundsRoundEveryFragment(mode: String, expected: [[Float]]) {
        let document = HTMLParser.parse("<b>xx<br>xx</b>")
        let result = LayoutEngine.render(
            document,
            css: "b { background:red; border-radius:4px; box-decoration-break:\(mode) }",
            viewport: CGSize(width: 200, height: 100)
        )
        let radii = result.displayList.commands.compactMap { command -> [Float]? in
            guard case .fill(_, SIMD4(1, 0, 0, 1), let radii) = command else { return nil }
            return [radii.x.x, radii.x.y, radii.x.z, radii.x.w]
        }
        #expect(radii == expected)
    }

    @Test func tabSizeAdvancesTabStopsInMeasurementLayoutAndPaint() throws {
        func glyphX(_ html: String, css: String) -> [(text: String, x: Double)] {
            let result = LayoutEngine.render(
                HTMLParser.parse("<!doctype html>" + html),
                css: "body { margin:0 } pre { margin:0; font:16px/20px Menlo }" + css,
                viewport: CGSize(width: 400, height: 100)
            )
            return result.displayList.commands.compactMap { command in
                if case .text(let text, _, _, let origin, _) = command {
                    return (text, origin.x)
                }
                return nil
            }
        }

        // Fixed length tab stop: "a" starts at 0, tab snaps to 40px, second tab snaps to 80px.
        let lengthTabs = glyphX("<pre>a\t\tb</pre>", css: "pre { tab-size: 40px }")
        #expect(!lengthTabs.contains { $0.text.contains("\t") })
        let bLength = try #require(lengthTabs.first { $0.text == "b" })
        #expect(abs(bLength.x - 80) < 0.01)

        // Exact multiple advances one full stop: width of "X" is < 40, tab1 -> 40, two tabs from 0 -> 80.
        let leadingTabs = glyphX("<pre>\t\tZ</pre>", css: "pre { tab-size: 40px }")
        let zLeading = try #require(leadingTabs.first { $0.text == "Z" })
        #expect(abs(zLeading.x - 80) < 0.01)

        // tab-size: 0 collapses tab advance to zero.
        let zeroTab = glyphX("<pre>a\tb</pre>", css: "pre { tab-size: 0 }")
        let zeroPlain = glyphX("<pre>ab</pre>", css: "pre { tab-size: 0 }")
        let zeroAb = try #require(zeroPlain.first)
        let zeroB = try #require(zeroTab.first { $0.text == "b" })
        #expect(zeroB.x < zeroAb.x + 20)

        // Number tab sizes: default 8 is strictly wider than 4, and inherits into inline span.
        let default8 = try #require(glyphX("<pre>a\tb</pre>", css: "").first { $0.text == "b" })
        let custom4 = try #require(
            glyphX("<pre>a\t<span>b</span></pre>", css: "pre { tab-size: 4 }").first { $0.text == "b" }
        )
        #expect(default8.x > custom4.x)
        #expect(abs(default8.x - custom4.x * 2) < 0.5)

        // Measured preferred width matches length-based tab stop position for pre-wrap and break-spaces.
        for mode in ["pre", "pre-wrap", "break-spaces"] {
            let doc = HTMLParser.parse("<!doctype html><pre>\t\tX</pre>")
            let engine = LayoutEngine(
                doc,
                css:
                    "body { margin:0 } pre { margin:0; display:inline-block; white-space:\(mode); tab-size:40px; font:16px/20px Menlo }",
                viewport: CGSize(width: 400, height: 100),
                images: [:],
                fonts: [:]
            )
            let pre = try #require(doc.descendants.first { $0.tag == "pre" })
            let frame = try #require(engine.paint(scroll: 0).frames[ObjectIdentifier(pre)])
            #expect(frame.width > 80 && frame.width < 100)
        }
    }

    @Test func inlineBoxShadowPaintsOuterAndInsetFragments() throws {
        // Inline box with only box-shadow (no background, border, padding, or margin).
        let bareResult = LayoutEngine.render(
            HTMLParser.parse("<div><span>hi</span></div>"),
            css:
                "body { margin:0 } div { font:16px/20px Menlo } span { box-shadow: 2px 3px 0 #ff0000, inset 0 1px 0 #0000ff }",
            viewport: CGSize(width: 200, height: 100)
        )
        let bareShadows = bareResult.displayList.commands.compactMap { command -> BoxShadow? in
            if case .shadow(let shadow) = command { return shadow }
            return nil
        }
        #expect(bareShadows.count == 2)
        #expect(bareShadows.contains { !$0.inset && $0.offset == CGSize(width: 2, height: 3) })
        #expect(bareShadows.contains { $0.inset && $0.offset == CGSize(width: 0, height: 1) })

        for mode in ["slice", "clone"] {
            let result = LayoutEngine.render(
                HTMLParser.parse("<div><span>ab<br>cd</span></div>"),
                css: """
                    body { margin: 0 }
                    div { font: 16px/20px Menlo }
                    span {
                        background: #eeeeee;
                        border: 4px solid #000000;
                        border-radius: 6px;
                        box-shadow: 2px 4px 0 #ff0000, inset 1px 2px 0 #00ff00;
                        box-decoration-break: \(mode);
                    }
                    """,
                viewport: CGSize(width: 200, height: 100)
            )
            let commands = result.displayList.commands
            let outerIndices = commands.indices.filter {
                if case .shadow(let s) = commands[$0], !s.inset { return true }
                return false
            }
            let bgIndices = commands.indices.filter {
                if case .fill(_, let color, _) = commands[$0], abs(color.x - 0.933) < 0.01 { return true }
                return false
            }
            let insetIndices = commands.indices.filter {
                if case .shadow(let s) = commands[$0], s.inset { return true }
                return false
            }
            #expect(outerIndices.count == 2)
            #expect(bgIndices.count == 2)
            #expect(insetIndices.count == 2)
            // Per fragment: outer shadow -> background -> inset shadow.
            for index in 0..<2 {
                #expect(outerIndices[index] < bgIndices[index])
                #expect(bgIndices[index] < insetIndices[index])
            }
            if case .shadow(let firstOuter) = commands[outerIndices[0]],
                case .shadow(let firstInset) = commands[insetIndices[0]],
                case .shadow(let secondOuter) = commands[outerIndices[1]],
                case .shadow(let secondInset) = commands[insetIndices[1]]
            {
                // First fragment always has left/top/bottom border; right border is omitted on slice.
                #expect(firstInset.box.minX - firstOuter.box.minX == 4)
                #expect(firstOuter.box.maxX - firstInset.box.maxX == (mode == "slice" ? 0 : 4))
                #expect(firstInset.box.minY - firstOuter.box.minY == 4)
                // Second fragment always has right/top/bottom border; left border is omitted on slice.
                #expect(secondInset.box.minX - secondOuter.box.minX == (mode == "slice" ? 0 : 4))
                #expect(secondOuter.box.maxX - secondInset.box.maxX == 4)
                #expect(secondInset.box.minY - secondOuter.box.minY == 4)
            } else {
                Issue.record("expected shadow commands for both fragments")
            }
        }
    }

    @Test(arguments: [
        ("ltr", "slice", [(0.0, 160.0), (-60.0, 160.0)], [70.0]),
        ("rtl", "slice", [(80.0, 160.0), (140.0, 160.0)], [210.0]),
        ("ltr", "clone", [(0.0, 60.0), (0.0, 100.0)], [30.0, 70.0]),
        ("rtl", "clone", [(180.0, 60.0), (140.0, 100.0)], [210.0, 210.0]),
    ])
    func wrappedInlineBackgroundSlicesAcrossCombinedWidthInBothDirections(
        direction: String,
        mode: String,
        expectedGradients: [(Double, Double)],
        expectedImageX: [Double]
    ) throws {
        // Synthetic 30x10 raster swatch for positioned no-repeat image checks.
        let context = try #require(
            CGContext(
                data: nil,
                width: 30,
                height: 10,
                bitsPerComponent: 8,
                bytesPerRow: 120,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let swatch = try #require(context.makeImage())

        let gradientDocument = HTMLParser.parse(
            "<div dir='\(direction)'><span><i class=a></i><br><i class=b></i></span></div>"
        )
        let gradientResult = LayoutEngine.render(
            gradientDocument,
            css: """
                body { margin: 0 }
                div { font: 16px/20px Menlo }
                span { background: linear-gradient(90deg, #0000ff, #ff0000); box-decoration-break: \(mode) }
                i { display: inline-block; height: 10px }
                .a { width: 60px }
                .b { width: 100px }
                """,
            viewport: CGSize(width: 240, height: 100)
        )
        let gradients = gradientResult.displayList.commands.compactMap { command -> (Double, Double)? in
            guard case .gradient(_, let rect) = command else { return nil }
            return (rect.minX, rect.width)
        }
        #expect(gradients.count == expectedGradients.count)
        for (actual, expected) in zip(gradients, expectedGradients) {
            #expect(actual.0 == expected.0)
            #expect(actual.1 == expected.1)
        }

        let imageDocument = HTMLParser.parse(
            "<div dir='\(direction)'><span><i class=a></i><br><i class=b></i></span></div>"
        )
        let imageLayout = LayoutEngine(
            imageDocument,
            css: """
                body { margin: 0 }
                div { font: 16px/20px Menlo }
                span {
                    background: url(swatch) no-repeat right top;
                    box-decoration-break: \(mode);
                }
                i { display: inline-block; height: 10px }
                .a { width: 60px }
                .b { width: 100px }
                """,
            viewport: CGSize(width: 240, height: 100),
            images: ["swatch": swatch],
            fonts: [:]
        )
        let imagePositions = imageLayout.paint(scroll: 0).displayList.commands.compactMap {
            command -> Double? in
            guard case .image(_, let rect, _) = command else { return nil }
            return rect.minX
        }
        #expect(imagePositions == expectedImageX)
    }

    @Test func slicedTextClippedBackgroundSpansWrappedFragmentsInsideGroups() throws {
        let document = HTMLParser.parse(
            "<div><b style='opacity:0.5'><span>aa<br>bbbb<br>cc</span></b></div>"
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                div { font: 16px/24px Menlo }
                span {
                    background: linear-gradient(90deg, #0000ff, #ff0000);
                    background-clip: text;
                    color: transparent;
                }
                """,
            viewport: CGSize(width: 240, height: 120)
        )
        func collectMaskedGradients(in commands: [DrawCommand]) -> [(rect: CGRect, masked: Bool)] {
            var collected: [(CGRect, Bool)] = []
            for command in commands {
                if case .group(_, let effects, let children) = command {
                    let hasMask = !(effects.mask?.commands.isEmpty ?? true)
                    for child in children {
                        if case .gradient(_, let rect) = child {
                            collected.append((rect, hasMask))
                        }
                    }
                    collected.append(contentsOf: collectMaskedGradients(in: children))
                }
            }
            return collected
        }
        let fragments = collectMaskedGradients(in: result.displayList.commands)
        #expect(fragments.count == 3)
        #expect(fragments.map(\.masked) == [true, true, true])
        let totalWidth = fragments[0].rect.width
        #expect(totalWidth > 0)
        // Each fragment samples the same combined-width gradient shifted left
        // by the accumulated width of earlier fragments.
        #expect(fragments[0].rect.minX == 0)
        #expect(fragments[1].rect.width == totalWidth)
        #expect(fragments[2].rect.width == totalWidth)
        #expect(fragments[1].rect.minX < 0)
        #expect(fragments[2].rect.minX < fragments[1].rect.minX)
    }

    @Test(arguments: [42, 160])
    func nestedInlineEdgesSurroundAtomicContentAndExcludeMarginsFromHits(width: Int) throws {
        let document = HTMLParser.parse("<a href='#target'><span><i></i></span></a>")
        let layout = LayoutEngine(
            document,
            css: """
                body { margin: 0; width: \(width)px }
                a { margin: 0 7px; border: 2px solid; padding: 0 3px }
                span { padding: 0 4px; background: red }
                i { display: inline-block; width: 20px; height: 10px }
                """,
            viewport: CGSize(width: 160, height: 60),
            images: [:],
            fonts: [:]
        )
        let result = layout.paint(scroll: 0)
        let link = try #require(result.links.first)
        let nested = try #require(document.descendants.first { $0.tag == "i" })
        let atomic = try #require(result.frames[ObjectIdentifier(nested)])
        #expect(atomic.minX == 16)
        #expect(link.rect.minX == 7 && link.rect.width == 38)
        #expect(layout.clientBoxes(scroll: 0)[link.nodeID]?.rects == [link.rect])
        #expect(
            result.hitRegions.contains { $0.nodeID == link.nodeID && $0.rect.contains(CGPoint(x: 8, y: 5)) }
        )
    }

    @Test func blockDescendantsSplitInlineAncestorsAndResumeTheLine() throws {
        let line = render(
            "<span>a<span><span style='display:block;height:37px'></span></span>b</span>",
            style: "line-height:20px"
        )
        let before = try #require(line.runs.first { $0.text == "a" })
        let after = try #require(line.runs.first { $0.text == "b" })
        #expect(after.origin.x == before.origin.x)
        #expect(after.origin.y - before.origin.y == 57)
    }

    @Test func radioButtonUsesNativeSizeOnlyForAutomaticDimensions() throws {
        let document = HTMLParser.parse(
            "<input type=RADIO><input type=radio style='appearance:none'><input type=radio style='width:22px'>"
        )
        let result = LayoutEngine.render(
            document,
            css: "body{margin:0}",
            viewport: CGSize(width: 160, height: 60)
        )
        let controls = document.descendants.filter { $0.tag == "input" }
        let frames = controls.compactMap { result.frames[ObjectIdentifier($0)] }
        #expect(frames.map(\.size) == [CGSize(width: 13, height: 13), .zero, CGSize(width: 22, height: 13)])
        #expect(frames.map(\.minX) == [5, 26, 34])
    }

    @Test func rangeControlReservesAnIndependentDefaultWidthAndHeight() {
        let document = HTMLParser.parse(
            """
            <input type=range>
            <input type=range style='display:inline; width:73px'>
            <input type=range style='height:31px'>
            <input type=range style='appearance:none; width:64px; height:11px'>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin: 0 } input { margin: 0 }",
            viewport: CGSize(width: 500, height: 100)
        )
        let sizes = document.descendants.filter { $0.tag == "input" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.size
        }
        #expect(
            sizes == [
                CGSize(width: 129, height: 16), CGSize(width: 73, height: 16), CGSize(width: 129, height: 31),
                CGSize(width: 64, height: 11),
            ]
        )
    }

    @Test func progressAndMeterReserveDefaultSizesInLightAndShadowTrees() throws {
        let document = HTMLParser.parse(
            """
            <progress value=50 max=100>fallback</progress>
            <meter value=0.6>fallback</meter>
            <progress style='font-size:20px'></progress>
            <meter style='width:120px; height:24px'></meter>
            <div id=host></div>
            """
        )
        let host = try #require(document.descendants.first { $0["id"] == "host" })
        let shadow = try #require(host.attachShadow(.init(mode: .open)))
        let shadowProgress = Node(tag: "progress", attributes: ["value": "25", "max": "100"])
        shadowProgress.append(Node(tag: "#text", data: "hidden"))
        let shadowMeter = Node(tag: "meter", attributes: ["value": "0.5"])
        shadow.append(shadowProgress)
        shadow.append(shadowMeter)

        // Outer author rules must not cross the shadow boundary, while UA
        // defaults must still size controls inside the shadow tree.
        let result = LayoutEngine.render(
            document,
            css: "body { margin: 0 } #host { font-size: 16px } progress[value='25'] { width: 300px }",
            viewport: CGSize(width: 600, height: 200)
        )
        let lightProgress = document.descendants.filter { $0.tag == "progress" }
        let lightMeter = document.descendants.filter { $0.tag == "meter" }
        #expect(result.frames[ObjectIdentifier(lightProgress[0])]?.size == CGSize(width: 160, height: 16))
        #expect(result.frames[ObjectIdentifier(lightProgress[1])]?.size == CGSize(width: 200, height: 20))
        #expect(result.frames[ObjectIdentifier(lightMeter[0])]?.size == CGSize(width: 80, height: 16))
        #expect(result.frames[ObjectIdentifier(lightMeter[1])]?.size == CGSize(width: 120, height: 24))
        #expect(result.frames[ObjectIdentifier(shadowProgress)]?.size == CGSize(width: 160, height: 16))
        #expect(result.frames[ObjectIdentifier(shadowMeter)]?.size == CGSize(width: 80, height: 16))
        // Fallback text inside <progress> and <meter> must not be painted.
        #expect(result.displayList.commands.allSatisfy { if case .text = $0 { false } else { true } })
    }

    @Test func progressAndMeterPaintBarsWithAccentColorAndRTL() throws {
        let document = HTMLParser.parse(
            """
            <progress id="det" value="25" max="100" style="width:100px;height:16px;accent-color:red"></progress>
            <progress id="indet" style="width:100px;height:16px;accent-color:blue"></progress>
            <progress id="rtl" value="40" max="100" style="width:100px;height:16px;direction:rtl;accent-color:red"></progress>
            <progress id="none" value="50" max="100" style="width:100px;height:16px;appearance:none"></progress>
            <meter id="opt" min="0" max="100" low="30" high="70" optimum="20" value="20" style="width:100px;height:16px"></meter>
            <meter id="sub" min="0" max="100" low="30" high="70" optimum="20" value="50" style="width:100px;height:16px"></meter>
            <meter id="bad" min="0" max="100" low="30" high="70" optimum="20" value="80" style="width:100px;height:16px"></meter>
            <meter id="acc" min="0" max="100" low="30" high="70" optimum="20" value="80" style="width:100px;height:16px;accent-color:blue"></meter>
            <meter id="mrtl" value="0.25" style="width:100px;height:16px;direction:rtl;accent-color:red"></meter>
            <meter id="mnone" value="0.5" style="width:100px;height:16px;-webkit-appearance:none"></meter>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin: 0 } progress, meter { display: block }",
            viewport: CGSize(width: 200, height: 300)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }
        func fills(in rect: CGRect) -> [(CGRect, SIMD4<Float>)] {
            result.displayList.commands.compactMap { command in
                guard case .fill(let r, let color, _) = command, rect.contains(CGPoint(x: r.midX, y: r.midY)),
                    color != SIMD4<Float>(repeating: 1)
                else { return nil }
                return (r, color)
            }
        }
        let red = SIMD4<Float>(1, 0, 0, 1)
        let blue = SIMD4<Float>(0, 0, 1, 1)

        let detFills = fills(in: try frame("det"))
        try #require(detFills.count == 2)
        #expect(detFills[0].0.width == 100)
        #expect(detFills[1].0.width == 25)
        #expect(detFills[1].0.minX == detFills[0].0.minX)
        #expect(detFills[1].1 == red)

        let indetFills = fills(in: try frame("indet"))
        try #require(indetFills.count == 2)
        #expect(indetFills[1].0.width == 30)
        #expect(indetFills[1].1 == blue)

        let rtlFills = fills(in: try frame("rtl"))
        try #require(rtlFills.count == 2)
        #expect(rtlFills[1].0.width == 40)
        #expect(rtlFills[1].0.maxX == rtlFills[0].0.maxX)

        #expect(fills(in: try frame("none")).isEmpty)
        #expect(fills(in: try frame("mnone")).isEmpty)

        let optBar = try #require(fills(in: try frame("opt")).last)
        let subBar = try #require(fills(in: try frame("sub")).last)
        let badBar = try #require(fills(in: try frame("bad")).last)
        #expect(optBar.0.width == 20)
        #expect(subBar.0.width == 50)
        #expect(badBar.0.width == 80)
        // Optimum is green-dominant, suboptimum is warm (red & green > blue), even-less-good is red-dominant.
        #expect(optBar.1.y > optBar.1.x && optBar.1.y > optBar.1.z)
        #expect(subBar.1.x > subBar.1.z && subBar.1.y > subBar.1.z)
        #expect(badBar.1.x > badBar.1.y && badBar.1.x > badBar.1.z)

        let accBar = try #require(fills(in: try frame("acc")).last)
        #expect(accBar.1 == blue)

        let mrtlFills = fills(in: try frame("mrtl"))
        try #require(mrtlFills.count == 2)
        #expect(mrtlFills[1].0.width == 25)
        #expect(mrtlFills[1].0.maxX == mrtlFills[0].0.maxX)
        #expect(mrtlFills[1].1 == red)
    }

    @Test func checkboxesChooseContrastingMarkAndDashColorForAccentColor() throws {
        let document = HTMLParser.parse(
            """
            <input id="light" type="checkbox" checked style="accent-color:#ffff00">
            <input id="dark" type="checkbox" checked style="accent-color:#000080">
            <input id="default" type="checkbox" checked>
            <input id="indet-light" type="checkbox" style="accent-color:#ffff00">
            <input id="indet-dark" type="checkbox" style="accent-color:#000080">
            """
        )
        let inputs = document.descendants.filter { $0.tag == "input" }
        inputs[3].inputIndeterminate = true
        inputs[4].inputIndeterminate = true
        let result = LayoutEngine.render(
            document,
            css: "body { margin: 0 } input { display: block; margin: 0 }",
            viewport: CGSize(width: 100, height: 200)
        )
        func frame(_ index: Int) throws -> CGRect {
            try #require(result.frames[ObjectIdentifier(inputs[index])])
        }
        func checkmarkPixel(_ index: Int) throws -> UInt8 {
            let rect = try frame(index)
            let image = try #require(
                result.displayList.commands.compactMap { command -> CGImage? in
                    guard case .image(let img, let dest, _) = command,
                        rect.contains(CGPoint(x: dest.midX, y: dest.midY))
                    else { return nil }
                    return img
                }.first
            )
            // Sample the lower vertex of the checkmark stroke at (27, 18) in the 64x64 bitmap (flipped y = 45).
            var pixel: [UInt8] = [0, 0, 0, 0]
            let context = try #require(
                CGContext(
                    data: &pixel,
                    width: 1,
                    height: 1,
                    bitsPerComponent: 8,
                    bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            context.draw(image, in: CGRect(x: -27, y: -18, width: 64, height: 64))
            #expect(pixel[3] > 200)
            return pixel[0]
        }
        func dashColor(_ index: Int) throws -> SIMD4<Float> {
            let rect = try frame(index)
            return try #require(
                result.displayList.commands.compactMap { command -> SIMD4<Float>? in
                    guard case .fill(let r, let color, _) = command,
                        rect.contains(CGPoint(x: r.midX, y: r.midY)),
                        r.height < rect.height / 2
                    else { return nil }
                    return color
                }.first
            )
        }
        #expect(try checkmarkPixel(0) == 0)
        #expect(try checkmarkPixel(1) == 255)
        #expect(try checkmarkPixel(2) == 255)
        #expect(try dashColor(3) == SIMD4(0, 0, 0, 1))
        #expect(try dashColor(4) == SIMD4(1, 1, 1, 1))
    }

    @Test func dateColorFileAndNumericInputsUseDefaultSizesAndYieldToAuthorOverrides() throws {
        let document = HTMLParser.parse(
            """
            <input id=date type=date>
            <input id=color type=color>
            <input id=file type=file>
            <input id=time type=time>
            <input id=month type=month>
            <input id=week type=week>
            <input id=dt type=datetime-local>
            <input id=num type=number>
            <input id=num-sized type=number style='width:90px'>
            <input id=txt-sized type=text style='width:90px'>
            <input id=num-border type=number style='width:90px;box-sizing:border-box'>
            <input id=big-date type=date style='font-size:24px'>
            <input id=sized-color type=color style='width:80px; height:40px'>
            <input id=inline-file type=file style='display:inline; width:140px'>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin: 0 }",
            viewport: CGSize(width: 800, height: 300)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        let date = try frame("date")
        let color = try frame("color")
        let file = try frame("file")
        let time = try frame("time")
        let month = try frame("month")
        let week = try frame("week")
        let dt = try frame("dt")
        let num = try frame("num")
        let bigDate = try frame("big-date")
        let sizedColor = try frame("sized-color")
        let inlineFile = try frame("inline-file")

        #expect(color.size == CGSize(width: 44, height: 23))
        #expect(sizedColor.size == CGSize(width: 80, height: 40))

        #expect(date.width > 100 && date.height >= 20)
        #expect(file.width > 200 && file.height >= 20)
        #expect(time.width > 80 && time.height >= 20)
        #expect(month.width > 120 && month.height >= 20)
        #expect(week.width > 110 && week.height >= 20)
        #expect(dt.width > 160 && dt.height >= 20)
        #expect(num.width > 100 && num.height >= 20)
        let textSize = try frame("txt-sized").size
        #expect(try frame("num-sized").size == textSize)
        #expect(try frame("num-border").width == 90)

        #expect(bigDate.width > date.width && bigDate.height > date.height)
        #expect(inlineFile.width == 140 && inlineFile.height == file.height)
    }

    @Test func horizontalRuleHasDefaultBorderHeightAndYieldsToAuthorStyles() throws {
        let document = HTMLParser.parse(
            """
            <hr id=default>
            <hr id=narrow style='width:100px'>
            <hr id=custom style='border:0; height:5px; margin:0'>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin: 0 }",
            viewport: CGSize(width: 400, height: 120)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        let defaultRule = try frame("default")
        let narrowRule = try frame("narrow")
        let customRule = try frame("custom")

        #expect(defaultRule.width == 400)
        #expect(defaultRule.height == 2)
        #expect(narrowRule.width == 102)
        #expect(narrowRule.height == 2)
        #expect(narrowRule.minX == 149)
        #expect(customRule.width == 400)
        #expect(customRule.height == 5)
    }

    @Test(arguments: [100, 131])
    func centerAlignmentYieldsToAuthorStyles(width: Int) throws {
        let line = render("<center>AA</center><center style='text-align:right'>AA</center>", width: width)
        let centered = try #require(line.runs.first?.origin.x)
        let alignedRight = try #require(line.runs.last?.origin.x)
        #expect(alignedRight > 0)
        #expect(abs(centered - alignedRight / 2) < 0.01)
    }

    @Test func alignmentTrimsOnlyCollapsibleSpacesAtLineEnds() throws {
        func positions(_ whiteSpace: String) -> [CGFloat] {
            render(
                "ab<br>ab  <br>ab  ",
                style: "text-align:right; white-space:\(whiteSpace)"
            ).runs.filter { $0.text == "ab" }.map(\.origin.x)
        }
        let collapsed = positions("normal")
        let preserved = positions("pre")
        try #require(collapsed.count == 3 && preserved.count == 3)
        #expect(collapsed[0] == collapsed[1] && collapsed[1] == collapsed[2])
        #expect(preserved[0] > preserved[1] && preserved[1] == preserved[2])
    }

    @Test func ellipsisReservesItsAdvanceWithoutSplittingClustersOrChangingTheBlockFont() throws {
        let style = "font:16px/24px Menlo; white-space:nowrap; text-overflow:ellipsis"
        let text = "ab<span style='font-size:32px'>e\u{301}fg</span>"
        let clipped = render(text, style: "\(style); overflow:hidden", width: 50).runs
        let original = render(text, style: style, width: 50).runs
        #expect(original.map(\.text).joined() == "abe\u{301}fg")
        #expect(clipped.map(\.text).joined() == "abe\u{301}…")
        let marker = try #require(clipped.last)
        let first = try #require(original.first)
        #expect(marker.font == first.font)
        #expect(marker.origin.y == first.origin.y)
        let reference = render("abcd<span>…</span>", style: style).runs
        #expect(marker.origin.x == reference.last?.origin.x)

        let narrow = render("ab", style: "\(style); overflow:clip", width: 5).runs
        #expect(narrow.first?.text == "a")
        let fits = render("abc", style: "\(style); overflow:hidden", width: 30).runs
        #expect(fits.map(\.text).joined() == "abc")

        let rtl = render("abcdefgh", style: "\(style); overflow:hidden; direction:rtl", width: 50).runs
        #expect(rtl.sorted { $0.origin.x < $1.origin.x }.map(\.text).joined() == "…efgh")
        let atomic = render(
            "a<span style='display:inline-block;width:44px'>b</span>",
            style: "\(style); overflow:hidden",
            width: 50
        )
        #expect(atomic.runs.map(\.text).joined() == "a…")
        let atStart = render(
            "<span style='display:inline-block;width:30px'>b</span>a",
            style: "\(style); overflow:hidden; direction:rtl",
            width: 35
        )
        #expect(atStart.runs.sorted { $0.origin.x < $1.origin.x }.map(\.text).joined() == "…b")
    }

    @Test func shapedTextAdvancesByItsMeasuredWidth() throws {
        // An unstyled boundary inside a word must preserve the same glyph
        // positions as a single shaped run, even after many short fragments.
        for word in ["millimeter", "subdivision"] {
            let fragments = word.map { "<span>\($0)</span>" }.joined()
            let runs = render(fragments, style: "font:19px Menlo").runs
            let font = try #require(runs.first?.font)
            let full = CTLineCreateWithAttributedString(
                attributedText(word, font: font, spacing: TextSpacing())
            )
            let last = try #require(runs.last)
            #expect(
                abs(last.origin.x - CTLineGetOffsetForStringIndex(full, word.utf16.count - 1, nil)) < 0.000001
            )
        }
        let line = render("<span>Wide</span><span>next</span>")
        let first = try #require(line.runs.first)
        let next = try #require(line.runs.last)
        let text = NSAttributedString(
            string: "Wide",
            attributes: [.init(kCTFontAttributeName as String): first.font]
        )
        let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil)
        #expect(abs(next.origin.x - first.origin.x - width) < 0.01)
        let spaced = render("<span>Wide</span><span>next</span>", style: "letter-spacing:1px")
        let tracked = try #require(spaced.runs.last)
        #expect(abs(tracked.origin.x - next.origin.x - 4) < 0.01)
    }

    @Test(arguments: ["aa,", "aa.", "aa"], [0.0, -1.0])
    func collapsedSpaceKeepsPairKerning(first: String, tracking: Double) throws {
        let style = "font:700 40px/50px system-ui; letter-spacing:\(tracking)px"
        let font = try #require(render(first, style: style).runs.first?.font)
        func advance(_ text: String) -> Double {
            let string = attributedText(text, font: font, spacing: TextSpacing(letter: tracking))
            return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil)
        }
        let width = advance("\(first) bb")
        let input = "\(first)  \n bb"
        let fitting = Int(ceil(width))
        let line = render(input, style: style, width: fitting)
        let start = try #require(line.runs.first?.origin)
        let end = try #require(line.runs.last?.origin)
        #expect(start.y == end.y)
        #expect(abs(end.x - advance("\(first) ")) <= 2.0 / 64)
        let narrow = render(input, style: style, width: fitting - 1)
        #expect(narrow.runs.last?.origin.y == start.y + 50)

        let document = HTMLParser.parse("<a href='#next'>\(input)</a>")
        let layout = LayoutEngine(
            document,
            css: "body { margin:0; \(style) } a { display:inline-block }",
            viewport: CGSize(width: 300, height: 100),
            images: [:],
            fonts: [:]
        )
        let link = try #require(layout.paint(scroll: 0).links.first)
        #expect(abs(link.rect.width - width) <= 1.0 / 64)
        let match = try #require(layout.matches(for: "bb").first?.rects.first)
        #expect(abs(match.minX - end.x) < 0.01)
    }

    @Test(arguments: [1.0, 2.0], [0.0, -0.27])
    func inlineFragmentsRoundPaintAdvanceWithoutChangingLinks(scale: Double, tracking: Double) throws {
        let document = HTMLParser.parse(
            "<div style='display:table'><a href='#next'><span>AZ</span> <span>CDEMXYZ</span></a></div>"
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0; font:18.4px/24px Menlo; letter-spacing:\(tracking)px }",
            viewport: CGSize(width: 300, height: 40),
            scale: scale
        )
        let runs = result.displayList.commands.compactMap { command -> Run? in
            guard case .text(let text, let font, _, let origin, let spacing) = command else { return nil }
            return (text, font, origin, spacing)
        }
        #expect(runs.map(\.text) == ["AZ", "CDEMXYZ"])
        guard runs.count == 2 else { return }

        func advance(_ run: Run) -> Double {
            let text = NSAttributedString(
                string: run.text,
                attributes: [
                    .init(kCTFontAttributeName as String): run.font,
                    .init(kCTTrackingAttributeName as String): run.spacing.letter,
                ]
            )
            return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil)
        }
        func roundedAdvance(_ run: Run) -> Double { (advance(run) * 64).rounded(.up) / 64 }

        let space: Run = (" ", runs[0].font, .zero, runs[0].spacing)
        if tracking != 0 {
            let adjacent = render(
                "<span>AZ</span><span>CDEMXYZ</span>",
                style: "font:18.4px/24px Menlo; letter-spacing:\(tracking)px",
                scale: scale
            )
            let next = try #require(adjacent.runs.last)
            #expect(abs(next.origin.x - roundedAdvance(runs[0])) < 0.000_001)
        }
        let container = try #require(document.descendants.first { $0.tag == "div" })
        let intrinsic = try #require(result.frames[ObjectIdentifier(container)]).width
        let units = 64 * scale
        let expected = [runs[0], space, runs[1]].reduce(0.0) { $0 + ceil(advance($1) * units) / units }
        #expect(Double(intrinsic) == expected)
        #expect(abs(runs[1].origin.x - roundedAdvance(runs[0]) - roundedAdvance(space)) < 0.000_001)
        #expect(result.links.count == 1)
        let link = result.links[0]
        #expect(link.href == "#next")
        #expect(abs(link.rect.width - advance(runs[0]) - advance(space) - advance(runs[1])) < 0.000_001)
    }

    @Test(arguments: [("A", "Violet"), ("T", "orn")])
    func inlineColorChangePreservesPairKerning(pair: (String, String)) throws {
        let (left, right) = pair
        let style = "font:49px/62px 'Times New Roman'"
        let font = try #require(render(left, style: style).runs.first?.font)
        func width(_ text: String) -> Double {
            let string = attributedText(text, font: font, spacing: TextSpacing())
            return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil)
        }
        let kern = width(left + right) - width(left) - width(right)
        try #require(kern < -1)
        let boundary = width(left) + kern / 2
        let input = "<a href='#x' style='background:yellow'>\(left)</a>\(right)"
        let layout = LayoutEngine(
            HTMLParser.parse(input),
            css: "body { margin:0; \(style) }",
            viewport: CGSize(width: 300, height: 100),
            images: [:],
            fonts: [:]
        )
        let link = try #require(layout.paint(scroll: 0).links.first)
        #expect(abs(link.rect.width - boundary) < 0.000_001)
        let match = try #require(layout.matches(for: right).first?.rects.first)
        let expectedStart = (boundary * 64).rounded(.up) / 64 + kern / 2
        #expect(abs(match.minX - expectedStart) < 0.000_001)
        let selection = try #require(layout.selectAllText())
        let selected = layout.selectionRects(for: selection, scroll: 0)
        #expect(selected.first?.maxX == link.rect.maxX)
        #expect(selected.last?.minX == link.rect.maxX)
        let raised = render("<span style='vertical-align:5px'>\(left)</span>\(right)", style: style)
        let raisedX = try #require(raised.runs.last?.origin.x)
        #expect(abs(raisedX - ceil(width(left) * 64) / 64) < 0.000_001)
        let fitting = Int(ceil(width("x " + left + right)))
        let fits = render("x " + input, style: style, width: fitting).runs
        #expect(fits.first?.origin.y == fits.last?.origin.y)
        let wraps = render("x " + input, style: style, width: fitting - 1).runs
        #expect(wraps.first?.origin.y != wraps.last?.origin.y)
    }

    @Test(arguments: [
        "A A", "A   A", "A\u{00A0}A", "A\u{1361}A", "A\u{10100}A", "A\u{10101}A", "A\u{1039F}A",
        "A\u{1091F}A",
    ])
    func wordSpacingExpandsEachSurvivingWordSeparator(text: String) throws {
        let markup = "<span>\(text)</span><span>B</span>"
        let normal = try #require(render(markup).runs.last)
        let expanded = try #require(render(markup, style: "word-spacing:6px").runs.last)
        // Text with spacing paints on the same 1/64 CSS-pixel grid as its glyphs.
        #expect(abs(expanded.origin.x - normal.origin.x - 6) <= 1.0 / 64.0)
    }

    @Test func wordSpacingInheritsAsALengthAndAffectsWrapping() throws {
        let markup = "<span style='font-size:8px'>A A</span><span>B</span>"
        let normal = try #require(render(markup).runs.last)
        let inherited = try #require(render(markup, style: "word-spacing:0.5em").runs.last)
        #expect(abs(inherited.origin.x - normal.origin.x - 8) < 0.01)

        let wrapped = render("A A", style: "line-height:20px; word-spacing:6px", width: 30).runs
        #expect(try #require(wrapped.last?.origin.y) - #require(wrapped.first?.origin.y) == 20)
    }

    @Test(arguments: ["-", "\u{2010}"])
    func visibleHyphensWrapAtTheLastFittingOpportunity(hyphen: String) {
        let word = "ab\(hyphen)cd\(hyphen)ef"
        let style = "font:16px Menlo; hyphens:none"
        let lines = render("a \(word)", style: style, width: 80).runs
        #expect(lines.first?.origin.y == lines.first { $0.text == "ab\(hyphen)cd\(hyphen)" }?.origin.y)
        #expect(lines.last?.text == "ef")
        #expect(lines.last?.origin.y != lines.first?.origin.y)
        #expect(render(word, style: style, width: 80).runs.map(\.text) == [word])
        #expect(render(word, style: style + ";white-space:nowrap", width: 40).runs.map(\.text) == [word])
    }

    @Test func intrawordBreaksPreservePrefixesAndMinusSigns() {
        for text in ["-blue", "(-red)", "-1234", "$-234", "a\u{2011}bee", "ab-\u{2060}cd"] {
            #expect(wrappedLines(text, "auto", width: 30).count == 1)
        }
        #expect(wrappedLines("24-653", "auto", width: 30) == [["24-"], ["653"]])
        #expect(wrappedLines("abcd-ef", "auto", width: 40) == [["abcd-"], ["ef"]])
    }

    @Test func emergencyWrappingPreservesWholeGraphemes() {
        let word = "e\u{301}👩‍💻z"
        let line = render(word, style: "overflow-wrap:anywhere", width: 1)
        #expect(line.runs.map(\.text) == word.map(String.init))
    }

    @Test func lineHeightControlsBaselineSpacingAndHalfLeading() throws {
        let tall = render("A<br>B", style: "line-height:40px")
        let fractional = render("A<br>B", style: "line-height:19.2px")
        let unitless = render("A<br>B", style: "line-height:1.2")
        let first = try #require(tall.runs.first?.origin.y)
        let second = try #require(fractional.runs.first?.origin.y)
        #expect(try #require(tall.runs.last?.origin.y) - first == 40)
        #expect(try #require(fractional.runs.last?.origin.y) - second == 19.203125)
        let unitlessBaseline = try #require(unitless.runs.first?.origin.y)
        #expect(try #require(unitless.runs.last?.origin.y) - unitlessBaseline == 19.1875)
        #expect(first - second == 11)
        #expect(unitlessBaseline == second)

        // A repeating ratio can land on the next layout unit after multiplication.
        for scale in [1.0, 2.0] {
            for (size, ratio, spacing) in [
                (12, "calc(16 / 12)", 16.0), (18, "1.3333333", 24.0),
                (18, "1.333333", 24.0 - 1 / (64 * scale)),
            ] {
                let lines = render("A<br>B", style: "font-size:\(size)px;line-height:\(ratio)", scale: scale)
                let baseline = try #require(lines.runs.first?.origin.y)
                #expect(try #require(lines.runs.last?.origin.y) - baseline == spacing)
            }
        }

        let retina = render("Text", style: "font:17px/20px system-ui", scale: 2)
        let run = try #require(retina.runs.first)
        let ascent = (CTFontGetAscent(run.font) * 2).rounded()
        let descent = (CTFontGetDescent(run.font) * 2).rounded()
        #expect(run.origin.y * 2 == ascent + floor((40 - ascent - descent) / 2))

        // A deficit of one layout unit leaves no whole unit above the baseline.
        // Two units leave one negative unit there, crossing a device pixel.
        for units in 1...2 {
            let height = (ascent + descent - Double(units) / 64) / 2
            let tight = render("Text", style: "font:17px/\(height)px system-ui", scale: 2)
            let y = try #require(tight.runs.first?.origin.y)
            #expect(y * 2 == ascent - Double(units - 1))
        }
    }

    @Test func fallbackFontsExpandNormalLineHeightWithoutChangingExplicitValues() throws {
        func measure(
            _ content: String,
            style: String,
            scale: Double = 1
        ) throws -> (height: Double, baseline: Double, font: CTFont) {
            let document = HTMLParser.parse("<!doctype html><body><p>\(content)</p></body>")
            let p = try #require(document.descendants.first { $0.tag == "p" })
            let result = LayoutEngine.render(
                document,
                css: "body, p { margin:0; font:16px Helvetica } p { \(style) }",
                viewport: CGSize(width: 200, height: 240),
                scale: scale
            )
            let frame = try #require(result.frames[ObjectIdentifier(p)])
            let run = try #require(
                result.displayList.commands.lazy.compactMap { command -> Run? in
                    guard case .text(let text, let font, _, let origin, let spacing) = command else {
                        return nil
                    }
                    return (text, font, origin, spacing)
                }.first
            )
            return (frame.height, run.origin.y, run.font)
        }

        let ascii = try measure("Hello", style: "line-height:normal")
        let primaryMetrics = FontMetrics(ascii.font, scale: 1)
        #expect(ascii.height == primaryMetrics.normalHeight)
        #expect(ascii.baseline == primaryMetrics.baseline(lineHeight: primaryMetrics.normalHeight))

        // Emoji and CJK fallbacks expand both the line box and baseline under line-height: normal.
        let emoji = try measure("A 😀", style: "line-height:normal")
        #expect(emoji.height > ascii.height)
        #expect(emoji.baseline > ascii.baseline)

        let cjk = try measure("A 日本", style: "line-height:normal")
        #expect(cjk.height > ascii.height)
        #expect(cjk.baseline > ascii.baseline)

        // Explicit length and unitless line-height stay unchanged even with fallback glyphs.
        let fixedAscii = try measure("Hello", style: "line-height:16px")
        let fixedEmoji = try measure("A 😀", style: "line-height:16px")
        let fixedCJK = try measure("A 日本", style: "line-height:16px")
        #expect(fixedEmoji.height == 16)
        #expect(fixedEmoji.height == fixedAscii.height)
        #expect(fixedEmoji.baseline == fixedAscii.baseline)
        #expect(fixedCJK.height == 16)
        #expect(fixedCJK.baseline == fixedAscii.baseline)

        let unitlessAscii = try measure("Hello", style: "line-height:1.2")
        let unitlessEmoji = try measure("A 😀", style: "line-height:1.2")
        #expect(unitlessEmoji.height == unitlessAscii.height)
        #expect(unitlessEmoji.baseline == unitlessAscii.baseline)

        // Normal line-height on a span inside an explicit line-height parent still expands,
        // while an explicit line-height span inside a normal parent does not.
        let innerNormal = try measure(
            "<span style='line-height:normal'>A 😀</span>",
            style: "line-height:16px"
        )
        #expect(innerNormal.height == emoji.height)
        #expect(innerNormal.baseline == emoji.baseline)

        let innerFixed = try measure("<span style='line-height:16px'>A 😀</span>", style: "line-height:normal")
        #expect(innerFixed.height == ascii.height)
        #expect(innerFixed.baseline == ascii.baseline)

        // Top-aligned spans grow to fit fallback ascenders instead of clipping.
        let topAligned = try measure(
            "<span style='vertical-align:top'>A 😀</span>",
            style: "line-height:normal"
        )
        #expect(topAligned.height == emoji.height)
        #expect(topAligned.baseline == emoji.baseline)

        // Only the line containing the fallback glyph grows; neighboring ASCII lines keep primary height.
        let multiDoc = HTMLParser.parse("<!doctype html><body><p>A<br>B 😀<br>C</p></body>")
        let multi = LayoutEngine.render(
            multiDoc,
            css: "body, p { margin:0; font:16px Helvetica }",
            viewport: CGSize(width: 200, height: 240)
        )
        let baselines = Set(
            multi.displayList.commands.compactMap { command -> Double? in
                guard case .text(_, _, _, let origin, _) = command else { return nil }
                return origin.y
            }
        ).sorted()
        #expect(
            baselines == [
                ascii.baseline, ascii.height + emoji.baseline, ascii.height + emoji.height + ascii.baseline,
            ]
        )

        // Retina scale keeps device-pixel rounding aligned with normal metrics.
        let retinaEmoji = try measure("A 😀", style: "line-height:normal", scale: 2)
        let retinaAscii = try measure("Hello", style: "line-height:normal", scale: 2)
        #expect(retinaEmoji.height > retinaAscii.height)
        #expect(retinaEmoji.baseline > retinaAscii.baseline)
    }

    @Test func fractionalFontSizeRoundsBeforeUnitlessLineHeight() throws {
        func spacing(_ size: String) throws -> Double {
            let line = render("A<br>B", style: "font:500 \(size)/1 Menlo")
            let first = try #require(line.runs.first)
            let second = try #require(line.runs.last)
            #expect(abs(CTFontGetSize(first.font) - Double(size.dropLast(2))!) < 0.000_001)
            return second.origin.y - first.origin.y
        }
        #expect(try spacing("4200px") == 4200)
        #expect(try spacing("9.28px") == 9.28125)
        #expect(try spacing("9.29px") == 9.296875)
    }

    @Test func calculatedNumberLineHeightRemainsAMultiplierWhenInherited() throws {
        let document = HTMLParser.parse("<body>A<br><span style='font-size:24px'>B<br>C</span></body>")
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0; font:16px Times; line-height:calc(5 / 4) }",
            viewport: CGSize(width: 180, height: 120)
        )
        let runs = result.displayList.commands.compactMap { command -> Run? in
            guard case .text(let text, let font, _, let origin, let spacing) = command else { return nil }
            return (text, font, origin, spacing)
        }
        let second = try #require(runs.first { $0.text == "B" })
        let third = try #require(runs.first { $0.text == "C" })
        #expect(third.origin.y - second.origin.y == 30)

        let parent = render("A<br>B", style: "line-height:calc(5 / 4)")
        #expect(try #require(parent.runs.last?.origin.y) - #require(parent.runs.first?.origin.y) == 20)

        func inheritedLength(_ lineHeight: String) throws -> Double {
            let fixedDocument = HTMLParser.parse("<body><span style='font-size:24px'>D<br>E</span></body>")
            let fixed = LayoutEngine.render(
                fixedDocument,
                css: "body { margin:0; font:16px Times; line-height:\(lineHeight) }",
                viewport: CGSize(width: 180, height: 120)
            )
            let fixedRuns = fixed.displayList.commands.compactMap { command -> Run? in
                guard case .text(let text, let font, _, let origin, let spacing) = command else { return nil }
                return (text, font, origin, spacing)
            }
            let fourth = try #require(fixedRuns.first { $0.text == "D" })
            let fifth = try #require(fixedRuns.first { $0.text == "E" })
            return fifth.origin.y - fourth.origin.y
        }
        #expect(try inheritedLength("200%") == inheritedLength("32px"))
    }

    @Test(arguments: [false, true])
    func inlineBlockAlignsItsLastLineEvenWhenItContainsOnlyAnAtomicInline(twoLines: Bool) throws {
        let prefix = twoLines ? "x<br>" : ""
        let line = render(
            """
            A<br>B<span style="display:inline-block">\(prefix)<i
            style="display:inline-flex;width:16px;height:12px;vertical-align:middle"></i></span><br>C
            """,
            style: "font:14px/32px Menlo"
        )
        func baseline(_ text: String) throws -> CGFloat {
            try #require(line.runs.first { $0.text == text }?.origin.y)
        }
        // The outer text shares the last line of the inline-block. A preceding
        // line inside the block adds one line height above that baseline.
        #expect(try baseline("B") - baseline("A") == (twoLines ? 64 : 32))
        #expect(try baseline("C") - baseline("B") == 32)
    }

    @Test func inlineFlexSharesItsFirstBaselineWithSurroundingText() throws {
        let line = render("A<span style='display:inline-flex'>B</span><br>C", style: "line-height:1")
        func baseline(_ text: String) throws -> CGFloat {
            try #require(line.runs.first { $0.text == text }?.origin.y)
        }
        let first = try baseline("A")
        #expect(try baseline("B") == first)
        #expect(try baseline("C") - first == 16)
    }

    @Test func centeredInlineFlexUsesItsFirstItemBaseline() throws {
        let document = HTMLParser.parse("<div><span><svg width=12 height=12></svg>abc</span></div>")
        let span = try #require(document.descendants.first { $0.tag == "span" })
        let row = try #require(span.parent)
        func extraLineHeight(_ alignment: String) throws -> Double {
            let css =
                "body { line-height: 1.6 } span { display:inline-flex; align-items:center; \(alignment) }"
            let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 120, height: 80))
            let line = try #require(result.frames[ObjectIdentifier(row)])
            let flex = try #require(result.frames[ObjectIdentifier(span)])
            return line.height - flex.height
        }

        #expect(try extraLineHeight("") > 0)
        #expect(try extraLineHeight("vertical-align:top") == 0)
        #expect(try extraLineHeight("align-items:baseline") == 0)
    }

    @Test(arguments: [35, 85])
    func inlineAlignmentUsesTheImmediateParentGeometry(width: Int) throws {
        let wrapped = width == 35
        let ancestor = try inlineImage(
            "abc <span style='vertical-align:middle'><span><svg width=14 height=14></svg></span></span>",
            width: width
        )
        #expect(ancestor.line.height == (wrapped ? 39.703125 : 20.203125))
        #expect(ancestor.image.minY == (wrapped ? 20.203125 : 0.703125))

        let atomic = try inlineImage(
            "abc <span><svg style='vertical-align:middle' width=14 height=14></svg></span>",
            width: width
        )
        #expect(atomic.line.height == (wrapped ? 39 : 19.5))
        #expect(atomic.image.minY == (wrapped ? 22.953125 : 3.453125))
    }

    @Test func verticalOffsetsAndLineEdgesApplyToTheAlignedSubtree() throws {
        let shifted = try inlineImage("<span><svg style='vertical-align:2px' width=8 height=6></svg></span>")
        #expect(shifted.image.maxY == 12)  // Parent baseline at 14 px, raised once.

        // Browsers move a subscript down by a fifth of the parent's font size and one pixel, and a
        // superscript up by a third and one pixel. Lengths have 64 steps in a pixel.
        for (alignment, shift) in [("sub", 13.0 / 5 + 1), ("super", -13.0 / 3 - 1)] {
            let image = try inlineImage(
                "<span style='font-size:30px;line-height:0;vertical-align:\(alignment)'>"
                    + "<svg width=8 height=6></svg></span><b style='display:inline-block;height:6px'></b>"
            )
            #expect(abs(image.image.maxY - image.baseline - shift) <= 1.0 / 64)
        }

        let edge = try inlineImage("<span style='vertical-align:top'><svg width=8 height=30></svg></span>")
        #expect(edge.image.minY == 0)
        #expect(edge.line.height == 35.5)  // The span descends 5.5 px below the image.
    }

    /// The baseline is the bottom of an empty `b` box, if there is one.
    private func inlineImage(_ body: String, width: Int = 85) throws -> (
        line: CGRect, image: CGRect, baseline: CGFloat
    ) {
        let document = HTMLParser.parse("<!doctype html><div>\(body)</div>")
        let line = try #require(document.descendants.first { $0.tag == "div" })
        let image = try #require(document.descendants.first { $0.tag == "svg" })
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0; font:13px/1.5 Verdana, sans-serif }",
            viewport: CGSize(width: width, height: 120)
        )
        return (
            try #require(result.frames[ObjectIdentifier(line)]),
            try #require(result.frames[ObjectIdentifier(image)]),
            document.descendants.first { $0.tag == "b" }.flatMap { result.frames[ObjectIdentifier($0)]?.maxY }
                ?? 0
        )
    }

    @Test(arguments: [1.0, 1.5, 2.0])
    func underlineFollowsTheTextBaseline(scale: Double) throws {
        let line = render(
            "linked",
            style: "font-size:9px; padding-top:0.375px; padding-left:0.25px; text-decoration:underline",
            scale: scale
        )
        let baseline = try #require(line.runs.first?.origin.y)
        let stroke = try #require(line.fills.first { $0.minY > baseline })
        #expect(stroke.height * scale == 1)
        #expect(stroke.minX == 0.25)
        #expect(stroke.minY * scale == (baseline * scale).rounded() + 1)

        let specified = render(
            "<span style='text-decoration:underline; text-decoration-thickness:12.5%'>mark</span>",
            style: "text-underline-offset:25%",
            scale: scale
        )
        let origin = try #require(specified.runs.first?.origin)
        let underline = try #require(specified.fills.first { $0.minY > origin.y })
        #expect(underline.minY * scale == (origin.y * scale).rounded() + 4 * scale)
        #expect(underline.height == 2)

        let native = render(
            "word",
            style: """
                font-size:35px; text-decoration:underline;
                text-underline-position:from-font; text-decoration-thickness:from-font
                """,
            scale: scale
        )
        let run = try #require(native.runs.first)
        let ink = try #require(native.fills.first { $0.minY > run.origin.y })
        let offset = (-CTFontGetUnderlinePosition(run.font) * scale).rounded()
        #expect(ink.minY * scale == (run.origin.y * scale).rounded() + offset)
        #expect(ink.height * scale == max(1, (CTFontGetUnderlineThickness(run.font) * scale).rounded()))
    }

    // HTML §15.3.4.
    @Test(arguments: [("u", true), ("ins", true), ("s", false), ("strike", false), ("del", false)])
    func editElementsAreDecoratedUntilTheAuthorRemovesTheLine(tag: String, isUnder: Bool) throws {
        func render(_ attributes: String) -> (runs: [Run], strokes: [CGRect]) {
            let line = self.render("<\(tag) \(attributes)>word</\(tag)>")
            return (line.runs, line.fills.filter { $0.height < 5 })
        }
        let line = render("")
        let baseline = try #require(line.runs.first?.origin.y)
        try #require(line.strokes.count == 1)
        #expect((line.strokes[0].minY > baseline) == isUnder)
        #expect(render("style='text-decoration:none'").strokes.isEmpty)
    }

    @Test(arguments: [36, 64])
    func atomicInlinesProvideWrappingBoundaries(width: Int) throws {
        for space in ["", " "] {
            let input =
                "<span>AA\(space)</span><span style='display:inline-block;width:24px;height:12px'></span><span>\(space)BB</span>"
            let line = render(input, style: "line-height:20px", width: width)
            let first = try #require(line.runs.first { $0.text == "AA" }?.origin.y)
            let second = try #require(line.runs.first { $0.text == "BB" }?.origin.y)
            #expect(second - first == (width == 36 ? 40 : 20))
        }
    }

    @Test func prettyWrappingReshapesTheSpaceBetweenMovedWords() throws {
        let line = render(
            "aaa, bbbb xx<br>bbbb xx",
            style: "font:700 40px/50px system-ui; text-wrap:pretty"
        )
        let ends = line.runs.filter { $0.text == "xx" }
        try #require(ends.count == 2)
        #expect(ends[0].origin.x == ends[1].origin.x)
    }

    @Test(arguments: [125, 130])
    func prettyWrappingAvoidsAnExcessivelyShortFinalLine(width: Int) throws {
        func lastWordsShareLine(_ text: String, wrapping: String) throws -> Bool {
            let runs = render(text, style: "font-family:Arial; text-wrap:\(wrapping)", width: width).runs
            let last = try #require(runs.last { $0.text == "cobalt" })
            let previous = try #require(runs.last { $0.text == "violet" })
            return previous.origin.y == last.origin.y
        }

        let prose = "yellow crimson amber violet cobalt\n    "
        #expect(try !lastWordsShareLine(prose, wrapping: "wrap"))
        #expect(try lastWordsShareLine(prose, wrapping: "pretty") == (width == 130))
        #expect(try !lastWordsShareLine("amber violet<br>cobalt", wrapping: "pretty"))
    }

    @Test func listBoxesReserveRowsAndPaintVisibleGroupAndOptionLabels() throws {
        let document = HTMLParser.parse(
            """
            <select multiple><option hidden>Omitted<optgroup label=Group disabled><option>A</optgroup>
            <option style='display:none'>Omitted<option label=B selected>C</select>
            <select size=2><option>One<option>Two<option>Three</select>
            """
        )
        let layout = LayoutEngine(
            document,
            css: "option:checked {color:red}",
            viewport: CGSize(width: 360, height: 160),
            images: [:],
            fonts: [:]
        )
        let result = layout.paint(scroll: 0)
        let selects = document.descendants.filter { $0.tag == "select" }
        let labels = result.displayList.commands.compactMap { command -> String? in
            guard case .text(let text, _, _, _, _) = command else { return nil }
            return text
        }
        #expect(labels.prefix(5) == ["Group", "A", "B", "One", "Two"])
        let row = try #require(result.frames[ObjectIdentifier(selects[0].options[1])])
        let multiple = try #require(result.frames[ObjectIdentifier(selects[0])])
        let single = try #require(result.frames[ObjectIdentifier(selects[1])])
        #expect(multiple.height - single.height == 2 * row.height)
        #expect(row.minY > multiple.minY)
        #expect(
            result.displayList.commands.contains { command in
                guard case .text("B", _, let color, _, _) = command else { return false }
                return color == SIMD4(1, 0, 0, 1)
            }
        )
        let first = ObjectIdentifier(selects[1].options[0])
        let last = ObjectIdentifier(selects[1].options[2])
        #expect(result.hitRegions.contains { $0.nodeID == first && $0.hasWheelTarget })
        #expect(!result.hitRegions.contains { $0.nodeID == last })
        let wheel = CGVector(dx: 0, dy: row.height * 2)
        #expect(layout.scroll(at: first, by: wheel) == .zero)
        let scrolled = layout.paint(scroll: 0)
        #expect(
            scrolled.hitRegions.contains { $0.nodeID == last && $0.focusID == ObjectIdentifier(selects[1]) }
        )
        #expect(!scrolled.hitRegions.contains { $0.nodeID == first })
        #expect(layout.scroll(at: last, by: wheel) == wheel)
    }

    @Test func selectPaintsLiveSelectionIncludingNoSelection() throws {
        let document = HTMLParser.parse(
            "<select><option selected>A</option><option label=B>C</option></select>"
        )
        let select = try #require(document.descendants.first { $0.tag == "select" })
        func labels() -> [String] {
            let result = LayoutEngine.render(document, css: "", viewport: CGSize(width: 200, height: 80))
            return result.displayList.commands.compactMap { command in
                guard case .text(let text, _, _, _, _) = command else { return nil }
                return text
            }
        }
        select.selectValue = "C"
        #expect(labels() == ["B"])
        select.selectedIndex = -1
        #expect(labels().isEmpty)
    }

    @Test func singleSelectUsesOptionLabelsAndReservesSpaceForTheIndicator() throws {
        // Character references keep CR and LF distinct through HTML input preprocessing.
        let multiline = render("<select><option>a&#13;&#10;b</option></select>")
        let spaced = render("<select><option>a b</option></select>")
        #expect(multiline.runs.map(\.text) == spaced.runs.map(\.text))
        #expect(multiline.runs.map(\.origin) == spaced.runs.map(\.origin))

        let result = render(
            """
            <select><option selected>X</option><optgroup><option selected label="Y">ignored</option></optgroup></select>
            <select style="padding:0 8px"><option disabled>disabled</option><option>Z</option></select>
            <select style="appearance:none"><option>Z</option></select>
            """,
            width: 480
        )
        #expect(result.runs.map(\.text) == ["Y", "Z", "Z"])
        let first = try #require(result.runs.first)
        let native = try #require(result.runs.first { $0.text == "Z" })
        let plain = try #require(result.runs.last { $0.text == "Z" })
        #expect(first.origin.x == 5)
        #expect(native.origin.y == plain.origin.y)
        // The native menu has an extra leading inset in addition to author padding.
        let padded = try #require(result.fills.last { $0.contains(native.origin) })
        let unstyled = try #require(result.fills.last { $0.contains(plain.origin) })
        #expect(native.origin.x == padded.minX + 13)
        #expect(plain.origin.x == unstyled.minX + 1)
        #expect(padded.width > unstyled.width + 16)
    }

    private func wrappedLines(_ text: String, _ wrap: String, width: Int, whiteSpace: String = "normal")
        -> [[String]]
    {
        let style = "font:16px Menlo; text-wrap:\(wrap); white-space:\(whiteSpace)"
        let runs = render(text, style: style, width: width).runs
        return Dictionary(grouping: runs, by: \.origin.y).sorted { $0.key < $1.key }
            .map { $0.value.map(\.text).filter { $0 != " " } }
    }

    @Test(arguments: ["<br>", "\n"])
    func balanceDistributesWordsSeparatelyBetweenForcedBreaks(separator: String) {
        let text = "red hot dry air\(separator)up to <span>my ox</span> we go"
        func lines(_ wrap: String, whiteSpace: String = "pre-line") -> [[String]] {
            wrappedLines(text, wrap, width: 116, whiteSpace: whiteSpace)
        }

        #expect(lines("auto") == [["red", "hot", "dry"], ["air"], ["up", "to", "my", "ox"], ["we", "go"]])
        #expect(
            lines("balance") == [["red", "hot"], ["dry", "air"], ["up", "to", "my"], ["ox", "we", "go"]]
        )
        #expect(lines("balance", whiteSpace: "pre") == lines("auto", whiteSpace: "pre"))
    }

    @Test func dottedBordersPaintTheFarEdgeOfWideViewports() {
        let result = render("", style: "border-top:1px dotted red", width: 35_001)
        #expect(result.fills.last?.maxX == 35_001)
    }

    @Test func balanceConsidersAllWordsOnWideLines() {
        let words = Array(repeating: "x", count: 140).joined(separator: " ")
        #expect(wrappedLines(words, "balance", width: 1800).map(\.count) == [70, 70])
    }

    @Test(arguments: [137, 152], ["aaaaa", "<span style='color:blue'>aaaaa</span>"])
    func prettyWrappingCanRebalanceBothBreaksBeforeAnOrphan(width: Int, first: String) {
        func lines(_ wrap: String) -> [[String]] {
            wrappedLines("\(first) bbbbb cc dddddd eeeeee fff", wrap, width: width)
        }

        #expect(lines("wrap") == [["aaaaa", "bbbbb", "cc"], ["dddddd", "eeeeee"], ["fff"]])
        #expect(lines("pretty") == [["aaaaa", "bbbbb"], ["cc", "dddddd"], ["eeeeee", "fff"]])
    }

    @Test func prettyWrappingRetainsTheSourceAndColorOfAMovedWord() throws {
        let document = HTMLParser.parse("yarrow lupine ivy orchid lilac <span>aster</span> sa<span>ge</span>")
        let source = try #require(document.descendants.first { $0.tag == "#text" && $0.data == "aster" })
        let layout = LayoutEngine(
            document,
            css: """
                body { margin:0; font:16px Menlo; text-wrap:pretty }
                span { background:yellow; color:blue }
                """,
            viewport: CGSize(width: 144, height: 120),
            images: [:],
            fonts: [:]
        )
        let result = layout.paint(scroll: 0)
        let selection = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: selection) == "yarrow lupine ivy orchid lilac aster sage")
        let moved = try #require(
            layout.selectionFragments(for: selection, scroll: 0).first {
                $0.sourceNode == ObjectIdentifier(source)
            }
        )
        let last = try #require(layout.matches(for: "sage").first?.rects.first)
        #expect(moved.rect.minY == last.minY)
        #expect(
            result.displayList.commands.contains { command in
                guard case .text("aster", _, let color, _, _) = command else { return false }
                return color == SIMD4(0, 0, 1, 1)
            }
        )
    }

    @Test(arguments: [135, 144])
    func prettyWrappingRedistributesWordsAcrossFourTrailingLines(width: Int) {
        func lines(_ wrapping: String) -> [[String]] {
            wrappedLines("yarrow lupine ivy orchid lilac aster sage", wrapping, width: width)
        }

        #expect(lines("wrap") == [["yarrow", "lupine"], ["ivy", "orchid"], ["lilac", "aster"], ["sage"]])
        #expect(
            lines("pretty") == [["yarrow"], ["lupine", "ivy"], ["orchid", "lilac"], ["aster", "sage"]]
        )
    }

    @Test func scrollbarPreferenceResizesOnlyNativeSelects() throws {
        let document = HTMLParser.parse("<select></select><select style='appearance:none'></select>")
        let viewport = CGSize(width: 200, height: 80)
        let layout = LayoutEngine(document, css: "", viewport: viewport, images: [:], fonts: [:])
        let controls = document.descendants.filter { $0.tag == "select" }
        func widths() -> [CGFloat] {
            let frames = layout.paint(scroll: 0).frames
            return controls.compactMap { frames[ObjectIdentifier($0)]?.width }
        }
        let overlay = widths()
        layout.resize(to: viewport, scrollbarStyle: .classic)
        let classic = widths()
        #expect(overlay == [18, 2])
        #expect(classic == [22, 2])
        layout.resize(to: viewport, scrollbarStyle: .overlay)
        #expect(widths() == overlay)
    }

    /// Border boxes of each `b`, from the top of the first line's border, and of their container.
    private func inlineFragments(
        _ content: String,
        style: String
    ) throws -> (rects: [CGRect], container: CGRect) {
        let content = content.replacingOccurrences(of: ".", with: "<i></i>")
        let document = HTMLParser.parse("<!doctype html><section style='\(style)'>\(content)</section>")
        let layout = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                section { font:0/20px Menlo }
                b { font-weight:400; border:5px solid; padding:0 5px; box-decoration-break:clone }
                .slice { box-decoration-break:slice }
                i { display:inline-block; width:20px; height:10px }
                div { height:10px }
                """,
            viewport: CGSize(width: 400, height: 200),
            images: [:],
            fonts: [:]
        )
        let boxes = layout.clientBoxes(scroll: 0)
        let section = try #require(document.descendants.first { $0.tag == "section" })
        let container = try #require(boxes[ObjectIdentifier(section)]?.rects.first)
        let rects = document.descendants.filter { $0.tag == "b" }
            .flatMap { boxes[ObjectIdentifier($0)]?.rects ?? [] }
        let top = rects.first?.minY ?? 0
        return (rects.map { $0.offsetBy(dx: 0, dy: -top) }, container)
    }

    private typealias Run = (text: String, font: CTFont, origin: CGPoint, spacing: TextSpacing)

    private func render(
        _ input: String,
        style: String = "",
        width: Int = 200,
        scale: Double = 1
    ) -> (runs: [Run], fills: [CGRect]) {
        let document = HTMLParser.parse("<!doctype html><body>\(input)</body>")
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0; font:16px Times; \(style) }",
            viewport: CGSize(width: width, height: 240),
            scale: scale
        )
        var runs: [Run] = []
        var fills: [CGRect] = []
        for command in result.displayList.commands {
            switch command {
            case .text(let text, let font, _, let origin, let spacing):
                runs.append((text, font, origin, spacing))
            case .fill(let rect, _, _): fills.append(rect)
            default: break
            }
        }
        return (runs, fills)
    }

    @Test func textStrokeAndPaintOrderEmitExpectedDrawCommands() {
        func commands(_ html: String, css: String) -> [DrawCommand] {
            LayoutEngine.render(
                HTMLParser.parse("<!doctype html><body>\(html)</body>"),
                css: "body { margin:0; font:24px Helvetica } \(css)",
                viewport: CGSize(width: 240, height: 120)
            ).displayList.commands
        }
        func firstStroked(_ list: [DrawCommand]) -> (fill: Color, stroke: TextStroke)? {
            for command in list {
                if case .strokedText(_, _, let fill, _, _, let stroke) = command {
                    return (fill, stroke)
                }
            }
            return nil
        }

        // Default shorthand emits fill-then-stroke (`strokeFirst == false`).
        let basic = commands("<p>Hi</p>", css: "p { color: red; -webkit-text-stroke: 2px blue; }")
        let basicRun = firstStroked(basic)
        #expect(basicRun?.fill == Color(1, 0, 0, 1))
        #expect(basicRun?.stroke == TextStroke(width: 2, color: Color(0, 0, 1, 1), strokeFirst: false))

        // Omitted stroke color defaults to currentColor.
        let inherited = commands(
            "<p>Hi</p>",
            css: "p { color: rgb(0, 128, 0); -webkit-text-stroke-width: 3px; }"
        )
        #expect(firstStroked(inherited)?.stroke.width == 3)
        #expect(firstStroked(inherited)?.stroke.color == Color(0, Float(128) / 255, 0, 1))

        // paint-order: stroke fill / stroke sets strokeFirst = true; fill stroke sets false.
        let strokeFill = commands(
            "<p>Hi</p>",
            css: "p { -webkit-text-stroke: 2px blue; paint-order: stroke fill; }"
        )
        #expect(firstStroked(strokeFill)?.stroke.strokeFirst == true)
        let strokeOnly = commands(
            "<p>Hi</p>",
            css: "p { -webkit-text-stroke: 2px blue; paint-order: stroke; }"
        )
        #expect(firstStroked(strokeOnly)?.stroke.strokeFirst == true)
        let fillStroke = commands(
            "<p>Hi</p>",
            css: "p { -webkit-text-stroke: 2px blue; paint-order: fill stroke; }"
        )
        #expect(firstStroked(fillStroke)?.stroke.strokeFirst == false)

        // Transparent fill with visible stroke still emits strokedText.
        let hollow = commands(
            "<p>Hi</p>",
            css: "p { -webkit-text-fill-color: transparent; -webkit-text-stroke: 2px red; }"
        )
        #expect(firstStroked(hollow)?.fill.w == 0)
        #expect(firstStroked(hollow)?.stroke.color == Color(1, 0, 0, 1))

        // Zero width and transparent stroke stay on the plain `.text` fast path.
        let zero = commands("<p>Hi</p>", css: "p { -webkit-text-stroke: 0px red; }")
        #expect(firstStroked(zero) == nil)
        let clear = commands("<p>Hi</p>", css: "p { -webkit-text-stroke: 2px transparent; }")
        #expect(firstStroked(clear) == nil)

        // Keyword stroke widths thin/medium/thick map to 1/3/5.
        for (keyword, expected): (String, Double) in [("thin", 1), ("medium", 3), ("thick", 5)] {
            let list = commands("<p>Hi</p>", css: "p { -webkit-text-stroke: \(keyword) blue; }")
            #expect(firstStroked(list)?.stroke.width == expected)
        }

        // Mixed stroked + plain runs preserve textSilhouettes / RenderedText alignment.
        let mixedDoc = HTMLParser.parse(
            "<!doctype html><body><p><span class='s'>Stroke</span>Plain</p></body>"
        )
        let engine = LayoutEngine(
            mixedDoc,
            css: """
                body, p { margin: 0; font: 24px Helvetica; }
                .s { -webkit-text-stroke: 2px blue; }
                """,
            viewport: CGSize(width: 240, height: 120),
            images: [:],
            fonts: [:]
        )
        let rendered = engine.paint(scroll: 0)
        #expect(rendered.displayList.commands.contains { if case .strokedText = $0 { true } else { false } })
        #expect(rendered.displayList.commands.contains { if case .text = $0 { true } else { false } })
        // Selection / RenderedText includes both stroked and plain runs in order.
        let start = engine.textSelection(at: CGPoint(x: 4, y: 12), scroll: 0)
        let end = engine.textSelection(at: CGPoint(x: 120, y: 12), scroll: 0)
        if let start, let end {
            let full = TextSelection(anchor: start.anchor, focus: end.focus)
            #expect(engine.selectedText(in: full) == "StrokePlain")
        } else {
            Issue.record("expected text selection hits on mixed stroked/plain text")
        }
    }

    @Test func textBoxTrimAdjustsFirstAndLastLinesWithoutClippingOrTrimmingInlines() throws {
        func measure(
            _ html: String,
            css: String
        ) throws -> (height: Double, runs: [(text: String, y: Double)], font: CTFont) {
            let doc = HTMLParser.parse("<!doctype html><body><div id='t'>\(html)</div></body>")
            let engine = LayoutEngine(
                doc,
                css: "body, #t { margin: 0; font: 20px/40px Menlo; }" + css,
                viewport: CGSize(width: 400, height: 200),
                images: [:],
                fonts: [:]
            )
            let target = try #require(doc.descendants.first { $0["id"] == "t" })
            let painted = engine.paint(scroll: 0)
            let frame = try #require(painted.frames[ObjectIdentifier(target)])
            let runs = painted.displayList.commands.compactMap { command -> (String, CTFont, Double)? in
                if case .text(let text, let font, _, let origin, _) = command {
                    return (text, font, origin.y)
                }
                return nil
            }
            let firstFont = try #require(runs.first?.1)
            return (frame.height, runs.map { ($0.0, $0.2) }, firstFont)
        }

        let base = try measure("Hx", css: "")
        let metrics = FontMetrics(base.font, scale: 1)
        let capHeight = Double(CTFontGetCapHeight(base.font)).layoutUnit(
            .toNearestOrAwayFromZero,
            scale: 1
        )
        let xHeight = Double(CTFontGetXHeight(base.font)).layoutUnit(
            .toNearestOrAwayFromZero,
            scale: 1
        )
        let overLeading = metrics.baseline(lineHeight: 40) - metrics.ascent
        let underLeading = 40 - metrics.baseline(lineHeight: 40) - metrics.descent

        // Normal is a no-op.
        let normal = try measure("Hx", css: "#t { text-box: normal; }")
        #expect(normal.height == 40)
        #expect(normal.runs.first?.y == base.runs.first?.y)

        // trim-both cap alphabetic shrinks single line to capHeight and shifts baseline up flush.
        let capBoth = try measure("Hx", css: "#t { text-box: trim-both cap alphabetic; }")
        #expect(abs(capBoth.height - capHeight) < 0.01)
        #expect(abs((capBoth.runs.first?.y ?? 0) - capHeight) < 0.01)

        // Shorthand `text-box: cap` defaults trim to trim-both and under-edge to alphabetic.
        let capShorthand = try measure("Hx", css: "#t { text-box: cap; }")
        #expect(abs(capShorthand.height - capBoth.height) < 0.01)

        // ex alphabetic trims to xHeight.
        let exBoth = try measure("Hx", css: "#t { text-box: trim-both ex alphabetic; }")
        #expect(abs(exBoth.height - xHeight) < 0.01)
        #expect(abs((exBoth.runs.first?.y ?? 0) - xHeight) < 0.01)

        // Half-leading trim with `text-box-trim: trim-both` (`auto` -> `text`).
        let textBoth = try measure("Hx", css: "#t { text-box-trim: trim-both; }")
        #expect(abs(textBoth.height - (metrics.ascent + metrics.descent)) < 0.01)
        #expect(abs((textBoth.runs.first?.y ?? 0) - metrics.ascent) < 0.01)

        // trim-start trims only the top; trim-end trims only the bottom.
        let trimStart = try measure("Hx", css: "#t { text-box: trim-start cap alphabetic; }")
        #expect(abs(trimStart.height - (capHeight + metrics.descent + underLeading)) < 0.01)
        let trimEnd = try measure("Hx", css: "#t { text-box: trim-end cap alphabetic; }")
        #expect(abs(trimEnd.height - (overLeading + metrics.ascent)) < 0.01)

        // Multi-line block trims ONLY first line's over-edge and last line's under-edge;
        // inter-line spacing stays equal to line-height (40px).
        let multi = try measure("First<br>Second", css: "#t { text-box: trim-both cap alphabetic; }")
        #expect(multi.runs.count == 2)
        #expect(abs(multi.runs[1].y - multi.runs[0].y - 40) < 0.01)
        #expect(abs(multi.height - (capHeight + 40)) < 0.01)

        // Inline spans are NOT trimmed by text-box-trim.
        let inlineSpan = try measure(
            "<span style='text-box: trim-both cap alphabetic'>Hx</span>",
            css: ""
        )
        #expect(inlineSpan.height == 40)
    }

    @Test(
        "::first-line styles only the first formatted line, re-breaks on metric changes, and ignores disallowed properties"
    )
    func firstLineStylingLayoutAndFiltering() throws {
        func textRuns(
            _ html: String,
            css: String,
            width: Double = 140
        ) -> (height: Double, frame: CGRect?, runs: [(text: String, size: Double, color: Color, y: Double)]) {
            let document = HTMLParser.parse(html)
            let result = LayoutEngine.render(
                document,
                css: "body { margin: 0; font: 12px/16px Menlo; color: rgb(0, 0, 0); }\n" + css,
                viewport: CGSize(width: width, height: 300)
            )
            let target = document.descendants.first { $0["id"] == "t" }
            let frame = target.flatMap { result.frames[ObjectIdentifier($0)] }
            var runs: [(String, Double, Color, Double)] = []
            for command in result.displayList.commands {
                if case .text(let text, let font, let color, let origin, _) = command {
                    runs.append((text, Double(CTFontGetSize(font)), color, Double(origin.y)))
                }
            }
            return (Double(frame?.height ?? 0), frame, runs)
        }

        // 1. Color, font-size, line-height, text-transform apply only to line 1; spilled word reverts.
        let basic = textRuns(
            "<p id='t'>alpha beta gamma delta</p>",
            css: """
                #t { margin: 0; width: 140px; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #t::first-line { color: rgb(255, 0, 0); font-size: 20px; line-height: 32px; text-transform: uppercase; }
                """
        )
        let firstY = try #require(basic.runs.first?.y)
        let line1 = basic.runs.filter { abs($0.y - firstY) < 0.5 }
        let line2 = basic.runs.filter { $0.y > firstY + 1 }
        #expect(!line1.isEmpty)
        #expect(!line2.isEmpty)
        #expect(line1.allSatisfy { $0.size == 20 && $0.color == Color(1, 0, 0, 1) })
        #expect(line1.map(\.text).joined() == line1.map(\.text).joined().uppercased())
        #expect(line2.allSatisfy { $0.size == 12 && $0.color == Color(0, 0, 0, 1) })
        #expect(line2.map(\.text).joined().contains("beta") || line2.map(\.text).joined().contains("gamma"))
        #expect(line2.map(\.text).joined() == line2.map(\.text).joined().lowercased())

        // 2. Larger font-size / letter-spacing on ::first-line breaks line 1 earlier than normal.
        let normalWrap = textRuns(
            "<p id='t'>one two three four</p>",
            css: "#t { margin: 0; width: 100px; font: 12px/16px Menlo; }"
        )
        let wideFirstLine = textRuns(
            "<p id='t'>one two three four</p>",
            css: """
                #t { margin: 0; width: 100px; font: 12px/16px Menlo; }
                #t::first-line { font-size: 20px; letter-spacing: 2px; }
                """
        )
        let normalFirstY = try #require(normalWrap.runs.first?.y)
        let wideFirstY = try #require(wideFirstLine.runs.first?.y)
        let normalLine1Text = normalWrap.runs.filter { abs($0.y - normalFirstY) < 0.5 }.map(\.text).joined()
        let wideLine1Text = wideFirstLine.runs.filter { abs($0.y - wideFirstY) < 0.5 }.map(\.text).joined()
        #expect(wideLine1Text.count < normalLine1Text.count)
        // Words on line 2+ must wrap using normal 12px metrics (both "three" and "four" fit on line 2;
        // under ::first-line's 20px + 2px letter-spacing advance widths, "four" would wrap to line 3).
        let wideLine2Runs = wideFirstLine.runs.filter { $0.y > wideFirstY + 1 }
        let wideLine2Y = try #require(wideLine2Runs.first?.y)
        let wideLine2Text = wideLine2Runs.filter { abs($0.y - wideLine2Y) < 0.5 }.map(\.text).joined()
        #expect(wideLine2Text == "threefour")
        #expect(wideLine2Runs.allSatisfy { $0.size == 12 })

        // 3. Inline descendants inherit ::first-line unless overridden by their own rule.
        let inherited = textRuns(
            "<p id='t'>lead <span class='plain'>same</span> <span class='own'>blue</span></p>",
            css: """
                #t { margin: 0; width: 300px; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #t::first-line { color: rgb(255, 0, 0); font-size: 18px; }
                .own { color: rgb(0, 0, 255); }
                """,
            width: 300
        )
        let sameRun = try #require(inherited.runs.first { $0.text.contains("same") })
        let blueRun = try #require(inherited.runs.first { $0.text.contains("blue") })
        #expect(sameRun.color == Color(1, 0, 0, 1))
        #expect(sameRun.size == 18)
        #expect(blueRun.color == Color(0, 0, 1, 1))
        #expect(blueRun.size == 18)

        // 4. Disallowed box properties (margin, padding, border, width) are ignored on ::first-line.
        let baseline = textRuns(
            "<p id='t'>sample text</p>",
            css: "#t { margin: 0; width: 200px; font: 12px/16px Menlo; }",
            width: 240
        )
        let disallowed = textRuns(
            "<p id='t'>sample text</p>",
            css: """
                #t { margin: 0; width: 200px; font: 12px/16px Menlo; }
                #t::first-line { margin: 40px; padding: 30px; border: 10px solid rgb(0, 255, 0); width: 40px; color: rgb(255, 0, 0); }
                """,
            width: 240
        )
        #expect(disallowed.frame == baseline.frame)
        #expect(disallowed.runs.first?.color == Color(1, 0, 0, 1))

        // 5. ::first-line does not apply to inline elements.
        let inlineEl = textRuns(
            "<p><span id='t'>inline text</span></p>",
            css: "#t::first-line { color: rgb(255, 0, 0); font-size: 24px; }",
            width: 240
        )
        #expect(inlineEl.runs.allSatisfy { $0.color == Color(0, 0, 0, 1) && $0.size == 12 })
    }

    @Test(
        "::first-letter styles typographic letter unit, handles punctuation and inline wrappers, supports float drop-cap, ignores inline elements, and preserves selection"
    )
    func firstLetterStylingLayoutAndSelection() throws {
        func render(
            _ html: String,
            css: String,
            width: Double = 200
        ) -> (
            engine: LayoutEngine,
            runs: [(text: String, size: Double, color: Color, x: Double, y: Double)],
            frame: CGRect?
        ) {
            let document = HTMLParser.parse(html)
            let engine = LayoutEngine(
                document,
                css: "body { margin: 0; font: 12px/16px Menlo; color: rgb(0, 0, 0); }\n" + css,
                viewport: CGSize(width: width, height: 300),
                images: [:],
                fonts: [:]
            )
            let result = engine.paint(scroll: 0)
            let target = document.descendants.first { $0["id"] == "t" }
            let frame = target.flatMap { result.frames[ObjectIdentifier($0)] }
            var runs: [(String, Double, Color, Double, Double)] = []
            for command in result.displayList.commands {
                if case .text(let text, let font, let color, let origin, _) = command {
                    runs.append(
                        (text, Double(CTFontGetSize(font)), color, Double(origin.x), Double(origin.y))
                    )
                }
            }
            return (engine, runs, frame)
        }

        // 1. Inline ::first-letter styles only the first character; rest of word stays normal.
        let basic = render(
            "<p id='t'>hello world</p>",
            css: """
                #t { margin: 0; width: 200px; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #t::first-letter { font-size: 24px; color: rgb(255, 0, 0); text-transform: uppercase; }
                """
        )
        let firstRun = try #require(basic.runs.first)
        #expect(firstRun.text == "H")
        #expect(firstRun.size == 24)
        #expect(firstRun.color == Color(1, 0, 0, 1))
        let restRuns = Array(basic.runs.dropFirst())
        #expect(!restRuns.isEmpty)
        #expect(restRuns.first?.text == "ello")
        #expect(restRuns.allSatisfy { $0.size == 12 && $0.color == Color(0, 0, 0, 1) })

        // 2. Leading opening punctuation included with the first letter, and descent through inline <span>.
        let quoted = render(
            "<p id='t'>\"Hello\" world</p>",
            css: """
                #t { margin: 0; width: 200px; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #t::first-letter { color: rgb(0, 128, 0); font-size: 20px; }
                """
        )
        let quotedFirst = try #require(quoted.runs.first)
        #expect(quotedFirst.text == "\"H")
        #expect(quotedFirst.size == 20)
        #expect(quotedFirst.color == Color(0, 128.0 / 255.0, 0, 1))
        #expect(quoted.runs.dropFirst().first?.text == "ello\"")
        #expect(quoted.runs.dropFirst().allSatisfy { $0.size == 12 && $0.color == Color(0, 0, 0, 1) })

        let wrapped = render(
            "<p id='t'>   <span><em>(a)</em> rest</span></p>",
            css: """
                #t { margin: 0; width: 200px; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #t::first-letter { color: rgb(0, 0, 255); font-size: 18px; }
                """
        )
        let wrappedFirst = try #require(wrapped.runs.first)
        #expect(wrappedFirst.text == "(a)")
        #expect(wrappedFirst.size == 18)
        #expect(wrappedFirst.color == Color(0, 0, 1, 1))
        #expect(wrapped.runs.dropFirst().allSatisfy { $0.size == 12 && $0.color == Color(0, 0, 0, 1) })

        // Outer block ::first-letter propagates to first in-flow block child.
        let propagated = render(
            "<div id='outer'><p id='t'>alpha beta</p></div>",
            css: """
                #outer, #t { margin: 0; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #outer::first-letter { color: rgb(255, 0, 0); font-size: 22px; }
                """
        )
        #expect(propagated.runs.first?.text == "a")
        #expect(propagated.runs.first?.size == 22)
        #expect(propagated.runs.first?.color == Color(1, 0, 0, 1))
        #expect(propagated.runs.dropFirst().allSatisfy { $0.size == 12 })

        // 3. Floated drop-cap pushes first lines right while later lines wrap back to x = 0.
        let dropCap = render(
            "<p id='t'>Lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod</p>",
            css: """
                #t { margin: 0; width: 120px; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #t::first-letter { float: left; font-size: 36px; line-height: 36px; margin-right: 6px; color: rgb(255, 0, 0); }
                """,
            width: 120
        )
        let capRun = try #require(dropCap.runs.first)
        #expect(capRun.text == "L")
        #expect(capRun.size == 36)
        #expect(capRun.color == Color(1, 0, 0, 1))
        #expect(capRun.x == 0)

        let bodyRuns = Array(dropCap.runs.dropFirst())
        let distinctYs = Array(Set(bodyRuns.map { ($0.y * 2).rounded() / 2 })).sorted()
        #expect(distinctYs.count >= 4)
        let minXPerLine = distinctYs.map { y in
            bodyRuns.filter { abs($0.y - y) < 0.5 }.map(\.x).min() ?? 0
        }
        // First lines beside the 36px drop cap + 6px margin-right are indented right.
        #expect(minXPerLine[0] > 20)
        #expect(minXPerLine[1] > 20)
        // Later line below the drop cap wraps back to the paragraph's left edge.
        #expect(minXPerLine.last == 0)

        // 4. ::first-letter is ignored on display: inline elements.
        let inlineEl = render(
            "<p><span id='t'>inline text</span></p>",
            css: "#t::first-letter { color: rgb(255, 0, 0); font-size: 24px; }",
            width: 240
        )
        #expect(inlineEl.runs.allSatisfy { $0.color == Color(0, 0, 0, 1) && $0.size == 12 })

        // 5. Text selection stays intact across the split first-letter and remaining text.
        let inlineSelection = try #require(basic.engine.selectAllText())
        #expect(basic.engine.selectedText(in: inlineSelection) == "Hello world")

        let dropCapSelection = try #require(dropCap.engine.selectAllText())
        #expect(
            dropCap.engine.selectedText(in: dropCapSelection)
                == "Lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod"
        )

        // 6. Ancestor ::first-letter does not leak into floated/abspos children or through flex wrappers,
        //    and own ::first-letter on a floated child still applies.
        let floatAndAbspos = render(
            """
            <div id='outer'>
              <div id='fl' style='float:left'>F</div>
              <div id='ap' style='position:absolute; top:40px'>A</div>
              <p id='t'>Hello</p>
            </div>
            """,
            css: """
                #outer, #t, #fl, #ap { margin: 0; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #outer::first-letter { color: rgb(255, 0, 0); font-size: 24px; }
                #fl::first-letter { color: rgb(0, 0, 255); }
                """
        )
        let floatRun = try #require(floatAndAbspos.runs.first { $0.text == "F" })
        let absposRun = try #require(floatAndAbspos.runs.first { $0.text == "A" })
        let paraFirstRun = try #require(floatAndAbspos.runs.first { $0.text == "H" })
        #expect(floatRun.color == Color(0, 0, 1, 1) && floatRun.size == 12)
        #expect(absposRun.color == Color(0, 0, 0, 1) && absposRun.size == 12)
        #expect(paraFirstRun.color == Color(1, 0, 0, 1) && paraFirstRun.size == 24)

        let flexBlocked = render(
            "<div id='outer'><div style='display:flex'><p id='t'>Flex</p></div></div>",
            css: """
                #outer, #t { margin: 0; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #outer::first-letter { color: rgb(255, 0, 0); font-size: 24px; }
                """
        )
        #expect(flexBlocked.runs.allSatisfy { $0.color == Color(0, 0, 0, 1) && $0.size == 12 })

        // 7. list-style-position: inside skips the ::marker box when locating ::first-letter.
        let listItem = render(
            "<ul><li id='t'>Item</li></ul>",
            css: """
                ul { margin: 0; padding: 0; }
                #t { list-style-position: inside; font: 12px/16px Menlo; color: rgb(0, 0, 0); }
                #t::first-letter { color: rgb(255, 0, 0); font-size: 20px; }
                """
        )
        let itemFirst = try #require(listItem.runs.first { $0.text == "I" })
        #expect(itemFirst.color == Color(1, 0, 0, 1) && itemFirst.size == 20)
        #expect(listItem.runs.contains { $0.text == "tem" && $0.color == Color(0, 0, 0, 1) && $0.size == 12 })
    }

    @Test("initial-letter sizes drop, sunken/raised, and raise caps and wraps lines per sink count")
    func initialLetterDropCapSizingAndFloatPlacement() throws {
        func renderDropCap(
            _ html: String,
            css: String,
            width: Double = 240
        ) -> [(text: String, size: Double, x: Double, y: Double)] {
            let document = HTMLParser.parse(html)
            let engine = LayoutEngine(
                document,
                css: "body { margin: 0; }\n" + css,
                viewport: CGSize(width: width, height: 300),
                images: [:],
                fonts: [:]
            )
            let result = engine.paint(scroll: 0)
            return result.displayList.commands.compactMap { command in
                guard case .text(let text, let font, _, let origin, _) = command else { return nil }
                return (text, Double(CTFontGetSize(font)), Double(origin.x), Double(origin.y))
            }
        }

        let baseCSS = "p { margin: 0; font: 12px/16px Menlo; color: rgb(0, 0, 0); }"
        let text = "Alpha<br>Beta<br>Gamma<br>Delta"

        // 1. initial-letter: 3 (drop cap: size=3, sink=3)
        let drop = renderDropCap(
            "<p>\(text)</p>",
            css: baseCSS + " p::first-letter { initial-letter: 3; initial-letter: 0; }"
        )
        let dropCap = try #require(drop.first { $0.text == "A" })
        #expect(dropCap.size > 40)
        let dropLpha = try #require(drop.first { $0.text == "lpha" })
        let dropBeta = try #require(drop.first { $0.text == "Beta" })
        let dropGamma = try #require(drop.first { $0.text == "Gamma" })
        let dropDelta = try #require(drop.first { $0.text == "Delta" })
        // Lines 1–3 are indented right of the drop cap; line 4 wraps back to x == 0.
        #expect(dropLpha.x > 10)
        #expect(dropBeta.x == dropLpha.x)
        #expect(dropGamma.x == dropLpha.x)
        #expect(dropDelta.x == 0)
        // Drop cap baseline aligns with line 3's baseline.
        #expect(abs(dropCap.y - dropGamma.y) < 0.5)

        // 2. initial-letter: 3 2 (raised/dropped: size=3, sink=2)
        let sunken = renderDropCap(
            "<p>\(text)</p>",
            css: baseCSS + " p::first-letter { initial-letter: 3 2; }"
        )
        let sunkCap = try #require(sunken.first { $0.text == "A" })
        #expect(abs(sunkCap.size - dropCap.size) < 0.1)
        let sunkLpha = try #require(sunken.first { $0.text == "lpha" })
        let sunkBeta = try #require(sunken.first { $0.text == "Beta" })
        let sunkGamma = try #require(sunken.first { $0.text == "Gamma" })
        // Lines 1–2 are indented; line 3 wraps back to x == 0.
        #expect(sunkLpha.x > 10)
        #expect(sunkBeta.x == sunkLpha.x)
        #expect(sunkGamma.x == 0)
        #expect(abs(sunkCap.y - sunkBeta.y) < 0.5)
        // Line 1 is shifted down by (3 - 2) * lineHeight = 16px to make room for the raised cap.
        #expect(abs((sunkLpha.y - dropLpha.y) - 16) < 0.5)

        // 3. initial-letter: 3 raise (size=3, sink=1)
        let raised = renderDropCap(
            "<p>\(text)</p>",
            css: baseCSS + " p::first-letter { initial-letter: 3 raise; }"
        )
        let raiseCap = try #require(raised.first { $0.text == "A" })
        let raiseLpha = try #require(raised.first { $0.text == "lpha" })
        let raiseBeta = try #require(raised.first { $0.text == "Beta" })
        #expect(abs(raiseCap.size - dropCap.size) < 0.1)
        #expect(raiseLpha.x > 10)
        #expect(raiseBeta.x == 0)
        #expect(abs(raiseCap.y - raiseLpha.y) < 0.5)
        #expect(abs((raiseLpha.y - dropLpha.y) - 32) < 0.5)

        // A separate valid style keeps the first letter distinct even when
        // the parser discards an invalid initial-letter declaration.
        for value in ["normal", "0", "-2", "2 invalid"] {
            let noop = renderDropCap(
                "<p>\(text)</p>",
                css: baseCSS + " p::first-letter { color: green; initial-letter: \(value); }"
            )
            #expect(noop.allSatisfy { $0.size == 12 }, "\(value)")
            let a = try #require(noop.first { $0.text == "A" })
            let lpha = try #require(noop.first { $0.text == "lpha" })
            let beta = try #require(noop.first { $0.text == "Beta" })
            #expect(a.x == 0 && lpha.y == a.y && beta.x == 0, "\(value)")
        }

        // 5. Parser checks for drop keyword and align values.
        #expect(FirstLetterStyle.InitialLetter.parse("3 drop") == .init(size: 3, sink: 3))
        #expect(FirstLetterStyle.InitialLetter.parse("2.5") == .init(size: 2.5, sink: 2))
        #expect(FirstLetterStyle.InitialLetter.parse("3 raise") == .init(size: 3, sink: 1))
        #expect(FirstLetterStyle.InitialLetter.parse("0") == nil)
        #expect(FirstLetterStyle.InitialLetter.parse("3 0") == nil)
        #expect(FirstLetterStyle.InitialLetter.parse("3 2 extra") == nil)
        #expect(FirstLetterStyle.InitialLetter.parse("1e30") == nil)
        #expect(FirstLetterStyle.InitialLetter.parse("1e30 drop") == nil)
        #expect(FirstLetterStyle.InitialLetter.parse("0x1p4") == nil)
        #expect(FirstLetterStyle.InitialLetter.parseAlign("border-box") == .borderBox)
        #expect(FirstLetterStyle.InitialLetter.parseAlign("leading ideographic") == .ideographic)
    }

    @Test(
        "initial-letter-align produces distinct vertical placement for alphabetic, hanging, ideographic, and border-box"
    )
    func initialLetterAlignBaselines() throws {
        func renderDropCap(
            _ html: String,
            css: String,
            width: Double = 240
        ) -> [(text: String, font: CTFont, x: Double, y: Double)] {
            let document = HTMLParser.parse(html)
            let engine = LayoutEngine(
                document,
                css: "body { margin: 0; }\n" + css,
                viewport: CGSize(width: width, height: 300),
                images: [:],
                fonts: [:]
            )
            let result = engine.paint(scroll: 0)
            return result.displayList.commands.compactMap { command in
                guard case .text(let text, let font, _, let origin, _) = command else { return nil }
                return (text, font, Double(origin.x), Double(origin.y))
            }
        }

        let baseCSS = "p { margin: 0; font: 12px/16px Menlo; color: rgb(0, 0, 0); }"
        let text = "Alpha<br>Beta<br>Gamma<br>Delta"

        func capAndLines(initialLetter: String, align: String) throws -> (
            cap: (text: String, font: CTFont, x: Double, y: Double),
            line1: (text: String, font: CTFont, x: Double, y: Double),
            line2: (text: String, font: CTFont, x: Double, y: Double),
            line3: (text: String, font: CTFont, x: Double, y: Double)
        ) {
            let runs = renderDropCap(
                "<p>\(text)</p>",
                css: baseCSS
                    + " p::first-letter { initial-letter: \(initialLetter); initial-letter-align: \(align); }"
            )
            return (
                try #require(runs.first { $0.text == "A" }),
                try #require(runs.first { $0.text == "lpha" }),
                try #require(runs.first { $0.text == "Beta" }),
                try #require(runs.first { $0.text == "Gamma" })
            )
        }

        // Drop cap (size=3, sink=3): all 4 alignments yield distinct baseline y coordinates.
        let alphabetic = try capAndLines(initialLetter: "3", align: "alphabetic")
        let hanging = try capAndLines(initialLetter: "3", align: "hanging")
        let ideographic = try capAndLines(initialLetter: "3", align: "ideographic")
        let borderBox = try capAndLines(initialLetter: "3", align: "border-box")

        let ys = [alphabetic.cap.y, hanging.cap.y, ideographic.cap.y, borderBox.cap.y]
        for i in ys.indices {
            for j in ys.indices where i < j {
                #expect(abs(ys[i] - ys[j]) > 0.5, "expected distinct baselines for (\(i), \(j)): \(ys)")
            }
        }

        // Alphabetic aligns with the sink line's alphabetic baseline.
        #expect(abs(alphabetic.cap.y - alphabetic.line3.y) < 0.5)

        // Hanging aligns the initial letter's hanging baseline (ascent * 0.8 above alphabetic)
        // with the first line's hanging baseline.
        let hangCapOffset = Double(CTFontGetAscent(hanging.cap.font)).rounded() * 0.8
        let hangLineOffset = Double(CTFontGetAscent(hanging.line1.font)).rounded() * 0.8
        #expect(abs((hanging.cap.y - hangCapOffset) - (hanging.line1.y - hangLineOffset)) < 0.5)

        // Ideographic aligns the initial letter's ideographic-under baseline (descent below
        // alphabetic) with the sink line's ideographic-under baseline.
        let ideoCapDescent = Double(CTFontGetDescent(ideographic.cap.font)).rounded()
        let ideoLineDescent = Double(CTFontGetDescent(ideographic.line3.font)).rounded()
        #expect(abs((ideographic.cap.y + ideoCapDescent) - (ideographic.line3.y + ideoLineDescent)) < 0.5)
        #expect(ideographic.cap.y < alphabetic.cap.y)

        // Sunken cap (size=3, sink=2): hanging shifts upward by (3 - 2) * lineHeight (16px) so
        // it stays within the 2 excluded sink lines, matching the drop cap's vertical position.
        let sunkAlpha = try capAndLines(initialLetter: "3 2", align: "alphabetic")
        let sunkHang = try capAndLines(initialLetter: "3 2", align: "hanging")
        let sunkIdeo = try capAndLines(initialLetter: "3 2", align: "ideographic")
        #expect(abs(sunkAlpha.cap.y - sunkAlpha.line2.y) < 0.5)
        let sunkHangCapOffset = Double(CTFontGetAscent(sunkHang.cap.font)).rounded() * 0.8
        let sunkHangLineOffset = Double(CTFontGetAscent(sunkHang.line1.font)).rounded() * 0.8
        #expect(
            abs((sunkHang.cap.y - sunkHangCapOffset) - (sunkHang.line1.y - sunkHangLineOffset - 16)) < 0.5
        )
        #expect(abs(sunkHang.cap.y - hanging.cap.y) < 0.5)
        let sunkIdeoCapDescent = Double(CTFontGetDescent(sunkIdeo.cap.font)).rounded()
        let sunkIdeoLineDescent = Double(CTFontGetDescent(sunkIdeo.line2.font)).rounded()
        #expect(abs((sunkIdeo.cap.y + sunkIdeoCapDescent) - (sunkIdeo.line2.y + sunkIdeoLineDescent)) < 0.5)

        // Raised cap (size=3, sink=1): hanging shifts upward by (3 - 1) * lineHeight (32px);
        // ideographic aligns with line 1.
        let raisedHang = try capAndLines(initialLetter: "3 raise", align: "leading hanging")
        let raisedIdeo = try capAndLines(initialLetter: "3 raise", align: "leading ideographic")
        let raisedHangCapOffset = Double(CTFontGetAscent(raisedHang.cap.font)).rounded() * 0.8
        let raisedHangLineOffset = Double(CTFontGetAscent(raisedHang.line1.font)).rounded() * 0.8
        #expect(
            abs((raisedHang.cap.y - raisedHangCapOffset) - (raisedHang.line1.y - raisedHangLineOffset - 32))
                < 0.5
        )
        #expect(abs(raisedHang.cap.y - hanging.cap.y) < 0.5)
        let raisedIdeoCapDescent = Double(CTFontGetDescent(raisedIdeo.cap.font)).rounded()
        let raisedIdeoLineDescent = Double(CTFontGetDescent(raisedIdeo.line1.font)).rounded()
        #expect(
            abs((raisedIdeo.cap.y + raisedIdeoCapDescent) - (raisedIdeo.line1.y + raisedIdeoLineDescent))
                < 0.5
        )
    }

    @Test(
        "HTML ruby annotations support over/under positioning, rp hiding, centering, empty rt, and wrapping between pairs"
    )
    func htmlRubyAnnotationLayout() throws {
        func runWidth(_ run: Run) -> Double {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: run.text, attributes: [.font: run.font])
            )
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        }
        let baseCSS = "font:16px/20px Menlo"

        // 1. Default ruby-position: over places <rt> above base at 50% size and aligns base baseline with siblings.
        let over = render(
            "<p style='margin:0'>Pre <ruby>Base<rt>note</rt></ruby> Post</p><p style='margin:0'>Next</p>",
            style: baseCSS,
            width: 300
        )
        let plain = render(
            "<p style='margin:0'>Pre Base Post</p><p style='margin:0'>Next</p>",
            style: baseCSS,
            width: 300
        )
        let pre = try #require(over.runs.first { $0.text.hasPrefix("Pre") })
        let base = try #require(over.runs.first { $0.text == "Base" })
        let note = try #require(over.runs.first { $0.text == "note" })
        let post = try #require(over.runs.first { $0.text.hasSuffix("Post") })
        let overNext = try #require(over.runs.first { $0.text == "Next" })
        let plainBase = try #require(plain.runs.first { $0.text.contains("Base") })
        let plainNext = try #require(plain.runs.first { $0.text == "Next" })

        #expect(CTFontGetSize(note.font) == 8)
        #expect(note.origin.y < base.origin.y)
        #expect(base.origin.y == pre.origin.y)
        #expect(post.origin.y == pre.origin.y)
        // An over annotation consumes spare leading and available space above
        // the line. A line at the top of the page must reserve the rest.
        #expect(abs(base.origin.y - plainBase.origin.y - 7) < 0.01)
        #expect(abs(overNext.origin.y - plainNext.origin.y - 7) < 0.01)
        for (gap, lineHeight) in [(12, 20), (0, 40)] {
            let style = "font:16px/\(lineHeight)px Menlo"
            let before = "<div style='margin-bottom:\(gap)px'>First</div><p style='margin:0'>"
            let after = "</p><p style='margin:0'>Last</p>"
            let pair = render(before + "<ruby>AB<rt>cd</rt></ruby>" + after, style: style)
            let control = render(before + "AB" + after, style: style)
            for text in ["AB", "Last"] {
                let actual = try #require(pair.runs.first { $0.text == text })
                let expected = try #require(control.runs.first { $0.text == text })
                #expect(actual.origin.y == expected.origin.y)
            }
        }

        // A plain spacer adds to the previous line's unused descent. A
        // separate formatting context or border stops that clearance.
        for (spacer, advance) in [
            ("", 26.0),
            ("<div style='height:5px'></div>", 26.0),
            ("<div style='height:10px'></div>", 30.0),
            ("<div style='height:5px;display:flow-root'></div>", 32.0),
            ("<div style='height:4px;border-top:1px solid'></div>", 32.0),
        ] {
            let sample = render(
                "<p style='margin:0'>A</p>\(spacer)<p style='margin:0'><ruby>B<rt>c</rt></ruby>!</p>",
                style: baseCSS
            )
            let a = try #require(sample.runs.first { $0.text == "A" })
            let b = try #require(sample.runs.first { $0.text == "B" })
            #expect(Double(b.origin.y - a.origin.y) == advance)
        }

        let nested = render(
            "<p style='margin:0'>A</p><div style='padding-top:10px'><p style='margin:0'><ruby>B<rt>c</rt></ruby>!</p></div>",
            style: baseCSS
        )
        let firstLine = try #require(nested.runs.first { $0.text == "A" })
        let nestedBase = try #require(nested.runs.first { $0.text == "B" })
        #expect(nestedBase.origin.y - firstLine.origin.y == 37)

        // CSS display roles on neutral elements produce the same base and annotation metrics.
        let explicit = render(
            """
            <p style="margin:0">Pre <span style="display:ruby">Base<span
            style="display:ruby-text;font-size:50%;line-height:1">note</span></span> Post</p>
            """,
            style: baseCSS,
            width: 300
        )
        #expect(explicit.runs.first { $0.text == "Base" }?.origin == base.origin)
        #expect(explicit.runs.first { $0.text == "note" }?.origin == note.origin)
        #expect(explicit.runs.first { $0.text.hasSuffix("Post") }?.origin == post.origin)

        let document = HTMLParser.parse(
            """
            <!doctype html><body><i>A</i><span style="display:ruby">Base<span
            style="display:ruby-text;font-size:50%;line-height:1">note</span></span><i>B</i><br><i>C</i></body>
            """
        )
        let layout = LayoutEngine(
            document,
            css: "body { \(baseCSS) } i { font-style: normal }",
            viewport: CGSize(width: 300, height: 100),
            images: [:],
            fonts: [:]
        )
        let boxes = layout.clientBoxes(scroll: 0)
        let roles = document.descendants.filter { $0.tag == "span" }
        let baseRect = try #require(boxes[ObjectIdentifier(roles[0])]?.rects.first)
        let annotation = try #require(boxes[ObjectIdentifier(roles[1])]?.rects.first)
        #expect(baseRect.width > 0 && annotation.width > 0)
        #expect(abs(baseRect.minY - annotation.minY - 7) < 0.01)
        #expect(abs(annotation.midX - baseRect.midX) < 0.1)

        // Ordinary inline boxes follow the font, even when an annotation enlarges the line.
        let letters = document.descendants.filter { $0.tag == "i" }
        let rects = try letters.map { node in
            try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }
        #expect(rects.count == 3)
        for rect in rects.prefix(2) {
            #expect(rect.minY == baseRect.minY)
            #expect(rect.height == baseRect.height)
        }
        #expect(rects.last?.height == baseRect.height)

        // A block ruby container creates the same tracks as inline ruby
        // inside its own block, leaving the surrounding text on separate lines.
        let control = render(
            "A<div><ruby>Base<rt>note</rt></ruby></div>B",
            style: baseCSS,
            width: 300
        )
        for display in ["block ruby", "ruby block"] {
            let block = render(
                """
                A<span style="display:\(display)">Base<span
                style="display:ruby-text;font-size:50%;line-height:1">note</span></span>B
                """,
                style: baseCSS,
                width: 300
            )
            for text in ["A", "Base", "note", "B"] {
                let reference = try #require(control.runs.first { $0.text == text })
                let actual = try #require(block.runs.first { $0.text == text })
                #expect(actual.origin == reference.origin)
            }
        }

        let padded = render(
            "A<ruby style='display:block ruby;padding-top:4px'>Base<rt>note</rt></ruby>B",
            style: baseCSS,
            width: 300
        )
        let paddedBase = try #require(padded.runs.first { $0.text == "Base" })
        let referenceBase = try #require(control.runs.first { $0.text == "Base" })
        #expect(paddedBase.origin == referenceBase.origin)

        for display in ["flex", "grid"] {
            let item = render(
                "<div style='display:\(display)'><ruby>Base<rt>note</rt></ruby></div>",
                style: baseCSS,
                width: 300
            )
            let base = try #require(item.runs.first { $0.text == "Base" })
            let note = try #require(item.runs.first { $0.text == "note" })
            #expect(note.origin.y < base.origin.y)
            #expect(note.origin.x > base.origin.x)
        }

        let overridden = render(
            "<ruby style='display:inline'>Base<rt style='display:inline'>note</rt></ruby>",
            style: baseCSS,
            width: 300
        )
        let ordinary = try #require(overridden.runs.first { $0.text == "Base" })
        let adjacent = try #require(overridden.runs.first { $0.text == "note" })
        #expect(adjacent.origin.y == ordinary.origin.y)
        #expect(adjacent.origin.x > ordinary.origin.x)

        // 2. <rp> fallback parentheses are hidden (never measured or painted).
        let withRP = render(
            "<p style='margin:0'><ruby>Base<rp>(</rp><rt>note</rt><rp>)</rp></ruby></p>",
            style: baseCSS,
            width: 300
        )
        #expect(!withRP.runs.contains { $0.text.contains("(") || $0.text.contains(")") })
        #expect(withRP.runs.map(\.text) == ["Base", "note"])

        // 3. ruby-position: under places <rt> below base baseline and expands descent below.
        let under = render(
            "<p style='margin:0'>Pre <ruby style='ruby-position:under'>Base<rt>note</rt></ruby> Post</p><p style='margin:0'>Next</p>",
            style: baseCSS,
            width: 300
        )
        let uPre = try #require(under.runs.first { $0.text.hasPrefix("Pre") })
        let uBase = try #require(under.runs.first { $0.text == "Base" })
        let uNote = try #require(under.runs.first { $0.text == "note" })
        let uNext = try #require(under.runs.first { $0.text == "Next" })
        #expect(uNote.origin.y > uBase.origin.y)
        #expect(uBase.origin.y == uPre.origin.y)
        #expect(uBase.origin.y == plainBase.origin.y)
        #expect(abs((uNext.origin.y - plainNext.origin.y) - 8) < 0.01)

        // A following line in the same block can share its spare leading.
        // A lower track followed by an upper one needs room for both.
        let lower = "<ruby style='ruby-position:under'>One<rt>a</rt></ruby>"
        for (after, advance) in [
            ("Two", 26.0),
            ("<ruby style='ruby-position:under'>Two<rt>b</rt></ruby>", 26.0),
            ("<ruby>Two<rt>b</rt></ruby>", 35.0),
        ] {
            let pair = render("\(lower)!<br>\(after)", style: baseCSS)
            let first = try #require(pair.runs.first { $0.text == "One" })
            let second = try #require(pair.runs.first { $0.text == "Two" })
            #expect(Double(second.origin.y - first.origin.y) == advance)
        }

        // 4. Annotation wider than base centers base horizontally and advances sibling text past annotation width.
        let wide = render(
            "<p style='margin:0'><ruby>X<rt>longannotation</rt></ruby>!</p>",
            style: baseCSS,
            width: 300
        )
        let wBase = try #require(wide.runs.first { $0.text == "X" })
        let wNote = try #require(wide.runs.first { $0.text == "longannotation" })
        let wBang = try #require(wide.runs.first { $0.text == "!" })
        let wBaseWidth = runWidth(wBase)
        let wNoteWidth = runWidth(wNote)
        #expect(wNoteWidth > wBaseWidth)
        let wBaseMidX = Double(wBase.origin.x) + wBaseWidth / 2
        let wNoteMidX = Double(wNote.origin.x) + wNoteWidth / 2
        #expect(abs(wBaseMidX - wNoteMidX) < 0.5)
        #expect(abs(Double(wBang.origin.x) - (Double(wNote.origin.x) + wNoteWidth)) < 0.5)

        // 5. Use the base text to decide where a word can wrap. An annotation
        // stays with its base even when emergency wrapping is allowed.
        let annotated = "<ruby>Base<rt>note</rt></ruby>"
        let explicitRuby =
            "<span style='display:ruby'>Base<span style='display:ruby-text;font-size:50%;line-height:1'>note</span></span>"
        for markup in [annotated, explicitRuby] {
            for width in [32, 49] {
                let word = render("A\(markup)B", style: baseCSS, width: width)
                let first = try #require(word.runs.first { $0.text == "A" })
                let middle = try #require(word.runs.first { $0.text == "Base" })
                let last = try #require(word.runs.first { $0.text == "B" })
                #expect(first.origin.y == middle.origin.y)
                #expect(last.origin.y == middle.origin.y)
            }
        }
        let spaced = render("A\(annotated) B", style: baseCSS, width: 49)
        let beforeSpace = try #require(spaced.runs.first { $0.text == "Base" })
        let afterSpace = try #require(spaced.runs.first { $0.text == "B" })
        #expect(afterSpace.origin.y > beforeSpace.origin.y)

        let pairs = "<ruby>AB<rt>ab</rt>CD<rt>cd</rt></ruby>"
        let joined = render(pairs, style: baseCSS, width: 32)
        let firstBase = try #require(joined.runs.first { $0.text == "AB" })
        let secondBase = try #require(joined.runs.first { $0.text == "CD" })
        #expect(firstBase.origin.y == secondBase.origin.y)
        let multi = render(
            "<p style='margin:0;overflow-wrap:anywhere'>\(pairs)</p>",
            style: baseCSS,
            width: 32
        )
        let abBase = try #require(multi.runs.first { $0.text == "AB" })
        let abNote = try #require(multi.runs.first { $0.text == "ab" })
        let cdBase = try #require(multi.runs.first { $0.text == "CD" })
        let cdNote = try #require(multi.runs.first { $0.text == "cd" })
        #expect(abNote.origin.y < abBase.origin.y)
        #expect(cdNote.origin.y < cdBase.origin.y)
        #expect(cdBase.origin.y > abBase.origin.y)
        #expect(cdNote.origin.y > abBase.origin.y)

        let emptyRT = render(
            "<p style='margin:0'><ruby>Plain<rt></rt></ruby></p><p style='margin:0'>Next</p>",
            style: baseCSS,
            width: 300
        )
        let eBase = try #require(emptyRT.runs.first { $0.text == "Plain" })
        let eNext = try #require(emptyRT.runs.first { $0.text == "Next" })
        #expect(eBase.origin.y == plainBase.origin.y)
        #expect(eNext.origin.y == plainNext.origin.y)

        // 6. Shrink-to-fit containers measure each ruby pair as max(base, annotation), not their sum.
        let fitDoc = HTMLParser.parse(
            "<!doctype html><body><div id='fit' style='display:inline-block'><ruby>X<rt>longannotation</rt></ruby></div><div id='multi' style='width:min-content'><ruby>AB<rt>ab</rt>CD<rt>cd</rt></ruby></div></body>"
        )
        let fitLayout = LayoutEngine(
            fitDoc,
            css: "body { margin:0; \(baseCSS) }",
            viewport: CGSize(width: 300, height: 240),
            images: [:],
            fonts: [:]
        )
        let fitFrames = fitLayout.paint(scroll: 0).frames
        let fitNode = try #require(fitDoc.descendants.first { $0["id"] == "fit" })
        let fitWidth = try #require(fitFrames[ObjectIdentifier(fitNode)]).width
        #expect(abs(fitWidth - wNoteWidth) < 0.5)

        let multiNode = try #require(fitDoc.descendants.first { $0["id"] == "multi" })
        let multiWidth = try #require(fitFrames[ObjectIdentifier(multiNode)]).width
        #expect(abs(multiWidth - runWidth(abBase)) < 0.5)

        // 7. Opacity group state neither leaks from a preceding sibling nor drops from an ancestor.
        func groupedTexts(_ html: String) -> [String] {
            let doc = HTMLParser.parse("<!doctype html><body><p style='margin:0'>\(html)</p></body>")
            let commands = LayoutEngine.render(
                doc,
                css: "body { margin:0; \(baseCSS) }",
                viewport: CGSize(width: 300, height: 120)
            ).displayList.commands
            return commands.flatMap { command -> [String] in
                guard case .group(_, _, let children) = command else { return [] }
                return children.compactMap { child in
                    if case .text(let text, _, _, _, _) = child { return text }
                    return nil
                }
            }
        }
        let siblingGroup = groupedTexts(
            "<span style='opacity:0.5'>A</span><ruby>B<rt>b</rt></ruby>"
        )
        #expect(siblingGroup == ["A"])
        let ancestorGroup = groupedTexts(
            "<span style='opacity:0.5'><ruby>B<rt>b</rt></ruby></span>"
        )
        #expect(ancestorGroup == ["B", "b"])
    }

    @Test("ruby-align positions shorter base and annotation runs per CSS Ruby 1")
    func rubyAlignModes() throws {
        struct Run {
            let text: String
            let font: CTFont
            let origin: CGPoint
            let spacing: TextSpacing
        }
        func render(_ align: String, base: String = "AB", annotation: String = "nnnnnnnnnn") -> [Run] {
            let html =
                "<!doctype html><body><p style='margin:0'><ruby style='ruby-align:\(align)'>\(base)<rt>\(annotation)</rt></ruby></p></body>"
            let doc = HTMLParser.parse(html)
            let result = LayoutEngine.render(
                doc,
                css: "body { margin:0; font:16px/20px Menlo }",
                viewport: CGSize(width: 300, height: 120)
            )
            return result.displayList.commands.compactMap { command in
                guard case .text(let text, let font, _, let origin, let spacing) = command else { return nil }
                return Run(text: text, font: font, origin: origin, spacing: spacing)
            }
        }
        func width(_ run: Run) -> Double {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: run.text, attributes: [.font: run.font])
            )
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        }
        // start: shorter base begins flush with annotation left edge.
        let startRuns = render("start")
        let sBase = try #require(startRuns.first { $0.text == "AB" })
        let sNote = try #require(startRuns.first { $0.text == "nnnnnnnnnn" })
        #expect(abs(Double(sBase.origin.x - sNote.origin.x)) < 0.5)
        #expect(sBase.spacing.letter == 0)

        // center: shorter base is centered beneath annotation.
        let centerRuns = render("center")
        let cBase = try #require(centerRuns.first { $0.text == "AB" })
        let cNote = try #require(centerRuns.first { $0.text == "nnnnnnnnnn" })
        let extra = width(cNote) - width(cBase)
        #expect(extra > 10)
        #expect(abs(Double(cBase.origin.x - cNote.origin.x) - extra / 2) < 0.5)
        #expect(cBase.spacing.letter == 0)

        // With no internal justification opportunity both distributed modes center
        // the text, including a single letter and a word split by a style change.
        for align in ["space-between", "space-around"] {
            for text in ["X", "AB"] {
                let runs = render(align, base: text)
                let base = try #require(runs.first { $0.text == text })
                let note = try #require(runs.first { $0.text == "nnnnnnnnnn" })
                #expect(abs(Double(base.origin.x - note.origin.x) - (width(note) - width(base)) / 2) < 0.5)
                #expect(base.spacing.letter == 0)
            }
            let short = render(align, base: "Extended", annotation: "note")
            let base = try #require(short.first { $0.text == "Extended" })
            let note = try #require(short.first { $0.text == "note" })
            #expect(abs(Double(note.origin.x - base.origin.x) - (width(base) - width(note)) / 2) < 0.5)
            #expect(note.spacing.letter == 0)

            let styled = render(align, base: "Extended", annotation: "no<span style='color:blue'>te</span>")
            let first = try #require(styled.first { $0.text == "no" })
            let last = try #require(styled.first { $0.text == "te" })
            #expect(abs(first.origin.x - note.origin.x) < 0.5)
            #expect(abs(Double(last.origin.x - first.origin.x) - width(first)) < 0.5)

            // Spaces and adjacent ideographs still distribute. An annotation's
            // outer half-gaps each take at most one em.
            for (text, left, right) in [("on it", "on", "it"), ("日月", "日", "月")] {
                let runs = render(align, base: "Extended", annotation: text)
                let start = try #require(runs.first { $0.text == left })
                let end = try #require(runs.first { $0.text == right })
                let inset = align == "space-around" ? CTFontGetSize(start.font) : 0
                #expect(abs(start.origin.x - base.origin.x - inset) < 0.5)
                #expect(abs(Double(end.origin.x - base.origin.x + inset) + width(end) - width(base)) < 0.5)
            }
        }

        // Shorter annotation also aligns via inherited ruby-align, and <rt> can override it.
        let shortStart = render("start", base: "BASEWORD", annotation: "rt")
        let ssBase = try #require(shortStart.first { $0.text == "BASEWORD" })
        let ssNote = try #require(shortStart.first { $0.text == "rt" })
        #expect(abs(Double(ssNote.origin.x - ssBase.origin.x)) < 0.5)
        #expect(ssNote.spacing.letter == 0)

        let overrideDoc = HTMLParser.parse(
            "<!doctype html><body><p style='margin:0'><ruby style='ruby-align:start'>BASEWORD<rt style='ruby-align:center'>rt</rt></ruby></p></body>"
        )
        let overrideRuns: [Run] = LayoutEngine.render(
            overrideDoc,
            css: "body { margin:0; font:16px/20px Menlo }",
            viewport: CGSize(width: 300, height: 120)
        ).displayList.commands.compactMap { command in
            guard case .text(let text, let font, _, let origin, let spacing) = command else { return nil }
            return Run(text: text, font: font, origin: origin, spacing: spacing)
        }
        let oBase = try #require(overrideRuns.first { $0.text == "BASEWORD" })
        let oNote = try #require(overrideRuns.first { $0.text == "rt" })
        let oExtra = width(oBase) - width(oNote)
        #expect(abs(Double(oNote.origin.x - oBase.origin.x) - oExtra / 2) < 0.5)

        // ruby-position inherits from an ancestor container.
        let inheritedDoc = HTMLParser.parse(
            "<!doctype html><body><div style='ruby-position:under'><ruby>Base<rt>note</rt></ruby></div></body>"
        )
        let inheritedRuns: [Run] = LayoutEngine.render(
            inheritedDoc,
            css: "body { margin:0; font:16px/20px Menlo }",
            viewport: CGSize(width: 300, height: 120)
        ).displayList.commands.compactMap { command in
            guard case .text(let text, let font, _, let origin, let spacing) = command else { return nil }
            return Run(text: text, font: font, origin: origin, spacing: spacing)
        }
        let iBase = try #require(inheritedRuns.first { $0.text == "Base" })
        let iNote = try #require(inheritedRuns.first { $0.text == "note" })
        #expect(iNote.origin.y > iBase.origin.y)
    }
}
