import Foundation
import Graphics
import HTML
import Testing

@testable import DOM
@testable import Layout

@Suite("Multi-column layout")
struct MultiColumnTests {
    private func render(_ html: String, css: String, width: Double = 600, height: Double = 600) -> (
        document: Node, result: LayoutResult, layout: LayoutEngine
    ) {
        let document = HTMLParser.parse("<!doctype html>" + html)
        let layout = LayoutEngine(
            document,
            css: "body { margin: 0; } " + css,
            viewport: CGSize(width: width, height: height),
            images: [:],
            fonts: [:]
        )
        let result = layout.paint(scroll: 0)
        return (document, result, layout)
    }

    private func frame(of id: String, in document: Node, result: LayoutResult) throws -> CGRect {
        let node = try #require(document.descendants.first { $0["id"] == id })
        return try #require(result.frames[ObjectIdentifier(node)])
    }

    private func box(of id: String, in layout: LayoutEngine) throws -> Box {
        var found: Box?
        func visit(_ box: Box) {
            if box.node["id"] == id { found = box }
            for child in box.children { visit(child) }
        }
        visit(layout.root)
        return try #require(found)
    }

    @Test("two paragraphs in a two-column container sit side by side")
    func twoParagraphsTwoColumns() throws {
        let (doc, result, _) = render(
            """
            <div id="m"><p id="a"></p><p id="b"></p></div>
            """,
            css: """
                #m { width: 200px; column-count: 2; column-gap: 0; }
                p { margin: 0; height: 20px; }
                """
        )
        #expect(try frame(of: "a", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 20))
        #expect(try frame(of: "b", in: doc, result: result) == CGRect(x: 100, y: 0, width: 100, height: 20))
        #expect(try frame(of: "m", in: doc, result: result).height == 20)
    }

    @Test("balanced three-column layout respects break-inside avoid-column")
    func balancedThreeColumnsAvoidBreak() throws {
        let (doc, result, _) = render(
            """
            <div id="m">
              <div id="s1" class="s"></div>
              <div id="s2" class="s"></div>
              <div id="s3" class="s"></div>
              <div id="s4" class="s"></div>
              <div id="s5" class="s"></div>
            </div>
            """,
            css: """
                #m { width: 690px; columns: 3; column-gap: 30px; }
                .s { break-inside: avoid-column; }
                #s1 { height: 280px; }
                #s2 { height: 182px; }
                #s3 { height: 99px; }
                #s4 { height: 99px; }
                #s5 { height: 68px; }
                """,
            width: 800,
            height: 800
        )
        // Each column is (690 - 2*30) / 3 = 210px wide; column origins are 0, 240, 480.
        #expect(try frame(of: "m", in: doc, result: result).height == 280)
        #expect(try frame(of: "s1", in: doc, result: result) == CGRect(x: 0, y: 0, width: 210, height: 280))
        #expect(try frame(of: "s2", in: doc, result: result) == CGRect(x: 240, y: 0, width: 210, height: 182))
        #expect(try frame(of: "s3", in: doc, result: result) == CGRect(x: 480, y: 0, width: 210, height: 99))
        #expect(try frame(of: "s4", in: doc, result: result) == CGRect(x: 480, y: 99, width: 210, height: 99))
        #expect(
            try frame(of: "s5", in: doc, result: result) == CGRect(x: 480, y: 198, width: 210, height: 68)
        )
    }

    @Test("column-width computes column count and normal gap defaults to 1em")
    func columnWidthAndNormalGap() throws {
        let (doc, result, _) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div><div id="c"></div></div>
            """,
            css: """
                #m { width: 340px; font-size: 20px; column-width: 100px; }
                #m > div { height: 20px; }
                """
        )
        // floor((340 + 20) / (100 + 20)) = 3 columns; each column is (340 - 40) / 3 = 100px.
        #expect(try frame(of: "a", in: doc, result: result).minX == 0)
        #expect(try frame(of: "b", in: doc, result: result).minX == 120)
        #expect(try frame(of: "c", in: doc, result: result).minX == 240)
    }

    @Test("column-span all splits columns above and below")
    func columnSpanAll() throws {
        let (doc, result, _) = render(
            """
            <div id="m">
              <div id="a"></div><div id="b"></div>
              <div id="span"></div>
              <div id="c"></div><div id="d"></div>
            </div>
            """,
            css: """
                #m { width: 200px; column-count: 2; column-gap: 0; }
                #a, #b, #c, #d { height: 20px; }
                #span { column-span: all; height: 30px; }
                """
        )
        #expect(try frame(of: "a", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 20))
        #expect(try frame(of: "b", in: doc, result: result) == CGRect(x: 100, y: 0, width: 100, height: 20))
        #expect(try frame(of: "span", in: doc, result: result) == CGRect(x: 0, y: 20, width: 200, height: 30))
        #expect(try frame(of: "c", in: doc, result: result) == CGRect(x: 0, y: 50, width: 100, height: 20))
        #expect(try frame(of: "d", in: doc, result: result) == CGRect(x: 100, y: 50, width: 100, height: 20))
    }

    @Test("break-before and break-after force column breaks")
    func forcedColumnBreaks() throws {
        let (doc, result, _) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div><div id="c"></div></div>
            """,
            css: """
                #m { width: 300px; column-count: 3; column-gap: 0; }
                #a, #b, #c { height: 20px; }
                #a { break-after: column; }
                #c { break-before: column; }
                """
        )
        #expect(try frame(of: "a", in: doc, result: result).minX == 0)
        #expect(try frame(of: "b", in: doc, result: result).minX == 100)
        #expect(try frame(of: "c", in: doc, result: result).minX == 200)
    }

    @Test("column-fill auto spills into overflow columns at definite height")
    func columnFillAutoOverflow() throws {
        let (doc, result, layout) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div><div id="c"></div></div>
            """,
            css: """
                #m { width: 200px; height: 40px; column-count: 2; column-gap: 0; column-fill: auto; }
                #a, #b, #c { height: 40px; }
                """
        )
        #expect(try frame(of: "a", in: doc, result: result).minX == 0)
        #expect(try frame(of: "b", in: doc, result: result).minX == 100)
        #expect(try frame(of: "c", in: doc, result: result).minX == 200)
        #expect(try box(of: "m", in: layout).overflowExtent.width == 100)
    }

    @Test("multi-line paragraph fragments cleanly across columns")
    func multiLineParagraphFragmentation() throws {
        let (_, _, layout) = render(
            """
            <div id="m">
              <p id="p">alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu</p>
            </div>
            """,
            css: """
                #m { width: 220px; column-count: 2; column-gap: 20px; }
                p { margin: 0; font-size: 16px; line-height: 20px; }
                """
        )
        let p = try box(of: "p", in: layout)
        let fragments = try #require(p.columnFragments)
        #expect(fragments.count == 2)
        #expect(fragments[0].destination.x == 0)
        #expect(fragments[1].destination.x == 120)
        #expect(fragments[0].sourceRect.maxY == fragments[1].sourceRect.minY)
    }

    @Test("column-rule paints between populated columns only")
    func columnRulePainting() throws {
        let (_, withRule, _) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div><div id="c"></div></div>
            """,
            css: """
                #m { width: 320px; column-count: 3; column-gap: 10px; column-rule: 2px solid rgb(255, 0, 0); }
                #m > div { height: 40px; }
                """
        )
        let redRules = withRule.displayList.commands.filter { command in
            if case .fill(let rect, let color, _) = command {
                return rect.width == 2 && rect.height == 40 && color.x > 0.9 && color.y < 0.1
            }
            return false
        }
        #expect(redRules.count == 2)

        let (_, singleCol, _) = render(
            """
            <div id="m"><div id="a"></div></div>
            """,
            css: """
                #m { width: 320px; column-count: 3; column-gap: 10px; column-rule: 2px solid rgb(255, 0, 0); }
                #a { height: 40px; }
                """
        )
        let singleRules = singleCol.displayList.commands.filter { command in
            if case .fill(let rect, let color, _) = command {
                return rect.width == 2 && rect.height == 40 && color.x > 0.9 && color.y < 0.1
            }
            return false
        }
        #expect(singleRules.isEmpty)

        let (_, noneStyle, _) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div></div>
            """,
            css: """
                #m { width: 220px; column-count: 2; column-gap: 10px; column-rule: 2px none rgb(255, 0, 0); }
                #m > div { height: 40px; }
                """
        )
        let noneRules = noneStyle.displayList.commands.filter { command in
            if case .fill(let rect, let color, _) = command {
                return rect.width == 2 && rect.height == 40 && color.x > 0.9 && color.y < 0.1
            }
            return false
        }
        #expect(noneRules.isEmpty)
    }

    @Test("orphans and widows control break points and keep short blocks indivisible")
    func orphansAndWidows() throws {
        // Default orphans: 2; widows: 2 keeps a 3-line block indivisible even when height fits 1 line.
        let (_, _, shortDefault) = render(
            """
            <div id="m"><p id="p">one<br>two<br>three</p></div>
            """,
            css: """
                #m { width: 200px; height: 22px; column-count: 2; column-gap: 0; column-fill: auto; }
                p { margin: 0; font-size: 16px; line-height: 20px; }
                """
        )
        #expect(try box(of: "p", in: shortDefault).columnFragments == nil)

        // orphans: 1; widows: 1 allows single-line splits across columns.
        let (_, _, singleAllowed) = render(
            """
            <div id="m"><p id="p">one<br>two<br>three</p></div>
            """,
            css: """
                #m { width: 200px; height: 22px; column-count: 2; column-gap: 0; column-fill: auto; }
                p { margin: 0; font-size: 16px; line-height: 20px; orphans: 1; widows: 1; }
                """
        )
        let allowedFragments = try #require(try box(of: "p", in: singleAllowed).columnFragments)
        #expect(allowedFragments.count == 3)
        #expect(abs(allowedFragments[0].sourceRect.height - 20) <= 2)
        #expect(abs(allowedFragments[1].sourceRect.height - 20) <= 2)
        #expect(abs(allowedFragments[2].sourceRect.height - 20) <= 2)

        // Custom orphans: 3; widows: 1 vs orphans: 1; widows: 3 shift breaks on a 4-line block.
        let (_, _, orphans3) = render(
            """
            <div id="m"><p id="p">one<br>two<br>three<br>four</p></div>
            """,
            css: """
                #m { width: 200px; height: 62px; column-count: 2; column-gap: 0; column-fill: auto; }
                p { margin: 0; font-size: 16px; line-height: 20px; orphans: 3; widows: 1; }
                """
        )
        let o3Fragments = try #require(try box(of: "p", in: orphans3).columnFragments)
        #expect(o3Fragments.count == 2)
        #expect(abs(o3Fragments[0].sourceRect.height - 60) <= 2)
        #expect(abs(o3Fragments[1].sourceRect.height - 20) <= 2)

        let (_, _, widows3) = render(
            """
            <div id="m"><p id="p">one<br>two<br>three<br>four</p></div>
            """,
            css: """
                #m { width: 200px; height: 62px; column-count: 2; column-gap: 0; column-fill: auto; }
                p { margin: 0; font-size: 16px; line-height: 20px; orphans: 1; widows: 3; }
                """
        )
        let w3Fragments = try #require(try box(of: "p", in: widows3).columnFragments)
        #expect(w3Fragments.count == 2)
        #expect(abs(w3Fragments[0].sourceRect.height - 20) <= 2)
        #expect(abs(w3Fragments[1].sourceRect.height - 60) <= 2)

        // Default orphans: 2; widows: 2 prevents a 1-line orphan when column 1 fits 3 of 4 lines.
        let (_, _, defaultFour) = render(
            """
            <div id="m"><p id="p">one<br>two<br>three<br>four</p></div>
            """,
            css: """
                #m { width: 200px; height: 62px; column-count: 2; column-gap: 0; column-fill: auto; }
                p { margin: 0; font-size: 16px; line-height: 20px; }
                """
        )
        let d4Fragments = try #require(try box(of: "p", in: defaultFour).columnFragments)
        #expect(d4Fragments.count == 2)
        #expect(abs(d4Fragments[0].sourceRect.height - 40) <= 2)
        #expect(abs(d4Fragments[1].sourceRect.height - 40) <= 2)

        // Balanced column-fill converges cleanly with orphan/widow groups on a 5-line block
        // (2 lines + 3 lines, minimizing max column height).
        let (balDoc, balResult, balLayout) = render(
            """
            <div id="m"><p id="p">one<br>two<br>three<br>four<br>five</p></div>
            """,
            css: """
                #m { width: 200px; column-count: 2; column-gap: 0; column-fill: balance; }
                p { margin: 0; font-size: 16px; line-height: 20px; orphans: 2; widows: 2; }
                """
        )
        let balFragments = try #require(try box(of: "p", in: balLayout).columnFragments)
        #expect(balFragments.count == 2)
        #expect(abs(balFragments[0].sourceRect.height - 40) <= 2)
        #expect(abs(balFragments[1].sourceRect.height - 60) <= 2)
        #expect(abs(try frame(of: "m", in: balDoc, result: balResult).height - 60) <= 2)
    }

    @Test("RTL multi-column places columns right-to-left, overflows leftward, and aligns column rules")
    func rtlColumnOrderingAndRules() throws {
        // 1. 3-column block layout with 10px gap: col 0 at 220, col 1 at 110, col 2 at 0;
        // rules sit at midpoints 215 and 105.
        let (doc, result, layout) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div><div id="c"></div></div>
            """,
            css: """
                #m { direction: rtl; width: 320px; column-count: 3; column-gap: 10px; column-rule: 2px solid rgb(255, 0, 0); }
                #m > div { height: 40px; }
                """
        )
        #expect(try frame(of: "a", in: doc, result: result) == CGRect(x: 220, y: 0, width: 100, height: 40))
        #expect(try frame(of: "b", in: doc, result: result) == CGRect(x: 110, y: 0, width: 100, height: 40))
        #expect(try frame(of: "c", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 40))
        let rules = try box(of: "m", in: layout).columnRules
        #expect(rules.map(\.x) == [215, 105])
        let paintedRuleXs = result.displayList.commands.compactMap { command -> Double? in
            if case .fill(let rect, let color, _) = command,
                rect.width == 2, rect.height == 40, color.x > 0.9, color.y < 0.1
            {
                return Double(rect.midX)
            }
            return nil
        }
        #expect(paintedRuleXs == [215, 105])

        // 2. Partial population in RTL: 2 items in 3 columns populate rightmost two columns only,
        // with a single rule between them (at x = 215).
        let (partialDoc, partialResult, partialLayout) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div></div>
            """,
            css: """
                #m { direction: rtl; width: 320px; column-count: 3; column-gap: 10px; column-rule: 2px solid rgb(255, 0, 0); }
                #m > div { height: 40px; }
                """
        )
        #expect(try frame(of: "a", in: partialDoc, result: partialResult).minX == 220)
        #expect(try frame(of: "b", in: partialDoc, result: partialResult).minX == 110)
        #expect(try box(of: "m", in: partialLayout).columnRules.map(\.x) == [215])

        // 3. Overflow columns advance leftward into negative x and place overflow rules between them.
        let (ovDoc, ovResult, ovLayout) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div><div id="c"></div></div>
            """,
            css: """
                #m { direction: rtl; width: 210px; height: 40px; column-count: 2; column-gap: 10px; column-fill: auto; column-rule: 2px solid rgb(255, 0, 0); }
                #m > div { height: 40px; }
                """
        )
        #expect(try frame(of: "a", in: ovDoc, result: ovResult).minX == 110)
        #expect(try frame(of: "b", in: ovDoc, result: ovResult).minX == 0)
        #expect(try frame(of: "c", in: ovDoc, result: ovResult).minX == -110)
        let ovBox = try box(of: "m", in: ovLayout)
        #expect(ovBox.columnRules.map(\.x) == [105, -5])
        #expect(ovBox.startOverflow == 110)

        // 4. Multi-line fragmented paragraph and pure inline content place column 0 on the right.
        let (_, _, fragLayout) = render(
            """
            <div id="m">
              <p id="p">one<br>two<br>three<br>four</p>
            </div>
            """,
            css: """
                #m { direction: rtl; width: 220px; column-count: 2; column-gap: 20px; }
                p { margin: 0; font-size: 16px; line-height: 20px; }
                """
        )
        let fragP = try box(of: "p", in: fragLayout)
        let fragments = try #require(fragP.columnFragments)
        #expect(fragments.count == 2)
        #expect(fragments[0].destination.x == 120)
        #expect(fragments[1].destination.x == 0)
        #expect(try box(of: "m", in: fragLayout).columnRules.map(\.x) == [110])

        let (_, _, inlineLayout) = render(
            """
            <div id="m">one<br>two<br>three<br>four</div>
            """,
            css: """
                #m { direction: rtl; width: 220px; column-count: 2; column-gap: 20px; font-size: 16px; line-height: 20px; }
                """
        )
        let inlineBox = try box(of: "m", in: inlineLayout)
        let inlineFrags = try #require(inlineBox.columnFragments)
        #expect(inlineFrags.count == 2)
        #expect(inlineFrags[0].destination.x == 120)
        #expect(inlineFrags[1].destination.x == 0)
        #expect(inlineBox.columnRules.map(\.x) == [110])
    }

    @Test("nested column-span: all inside in-flow block descendants splits columns and resumes siblings")
    func nestedColumnSpanAllAndDeepWrappers() throws {
        // 1. Nested spanner inside an in-flow block wrapper balances columns above & below and splits rules.
        let (doc, result, layout) = render(
            """
            <div id="m">
              <div id="wrap">
                <div id="a"></div><div id="b"></div>
                <div id="span"></div>
                <div id="c"></div><div id="d"></div>
              </div>
            </div>
            """,
            css: """
                #m { width: 220px; column-count: 2; column-gap: 20px; column-rule: 2px solid rgb(255, 0, 0); }
                #a, #b, #c, #d { height: 20px; }
                #span { column-span: all; height: 30px; }
                """
        )
        #expect(try frame(of: "a", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 20))
        #expect(try frame(of: "b", in: doc, result: result) == CGRect(x: 120, y: 0, width: 100, height: 20))
        #expect(try frame(of: "span", in: doc, result: result) == CGRect(x: 0, y: 20, width: 220, height: 30))
        #expect(try frame(of: "c", in: doc, result: result) == CGRect(x: 0, y: 50, width: 100, height: 20))
        #expect(try frame(of: "d", in: doc, result: result) == CGRect(x: 120, y: 50, width: 100, height: 20))
        #expect(try frame(of: "m", in: doc, result: result).height == 70)
        let rules = try box(of: "m", in: layout).columnRules
        #expect(
            rules == [
                ColumnRuleSegment(x: 110, y: 0, height: 20), ColumnRuleSegment(x: 110, y: 50, height: 20),
            ]
        )

        // 2. Deeply nested spanners (2 levels) + multiple spanners + resuming outer siblings below.
        let (deepDoc, deepResult, _) = render(
            """
            <div id="m">
              <div id="pre"></div>
              <div id="outer">
                <div id="inner">
                  <div id="x1"></div>
                  <div id="s1"></div>
                  <div id="x2"></div>
                  <div id="s2"></div>
                  <div id="x3"></div>
                </div>
                <div id="after-inner"></div>
              </div>
              <div id="post"></div>
            </div>
            """,
            css: """
                #m { width: 200px; column-count: 2; column-gap: 0; }
                #pre, #x1, #x2, #x3, #after-inner, #post { height: 20px; }
                #s1, #s2 { column-span: all; height: 25px; }
                """
        )
        #expect(
            try frame(of: "pre", in: deepDoc, result: deepResult)
                == CGRect(x: 0, y: 0, width: 100, height: 20)
        )
        #expect(
            try frame(of: "x1", in: deepDoc, result: deepResult)
                == CGRect(x: 100, y: 0, width: 100, height: 20)
        )
        #expect(
            try frame(of: "s1", in: deepDoc, result: deepResult)
                == CGRect(x: 0, y: 20, width: 200, height: 25)
        )
        #expect(
            try frame(of: "x2", in: deepDoc, result: deepResult)
                == CGRect(x: 0, y: 45, width: 100, height: 20)
        )
        #expect(
            try frame(of: "s2", in: deepDoc, result: deepResult)
                == CGRect(x: 0, y: 65, width: 200, height: 25)
        )
        // After s2: x3 (20), after-inner (20), post (20) balance into 2 columns (height 40).
        #expect(
            try frame(of: "x3", in: deepDoc, result: deepResult)
                == CGRect(x: 0, y: 90, width: 100, height: 20)
        )
        #expect(
            try frame(of: "after-inner", in: deepDoc, result: deepResult)
                == CGRect(x: 0, y: 110, width: 100, height: 20)
        )
        #expect(
            try frame(of: "post", in: deepDoc, result: deepResult)
                == CGRect(x: 100, y: 90, width: 100, height: 20)
        )
        #expect(try frame(of: "m", in: deepDoc, result: deepResult).height == 130)
    }

    @Test("nested column-span: all honors RTL, margin collapsing, and wrapper padding")
    func nestedColumnSpanRTLMarginsAndPadding() throws {
        // 1. RTL ordering and explicit-width right-aligned nested spanner + margin collapsing.
        let (rtlDoc, rtlResult, rtlLayout) = render(
            """
            <div id="m">
              <div id="wrap">
                <div id="a"></div><div id="b"></div>
                <div id="s1"></div>
                <div id="s2"></div>
                <div id="c"></div><div id="d"></div>
              </div>
            </div>
            """,
            css: """
                #m { direction: rtl; width: 220px; column-count: 2; column-gap: 20px; column-rule: 2px solid rgb(255, 0, 0); }
                #a, #b, #c, #d { height: 20px; }
                #s1 { column-span: all; height: 20px; margin-top: 10px; margin-bottom: 24px; }
                #s2 { column-span: all; width: 150px; height: 20px; margin-top: 16px; margin-bottom: 12px; margin-right: 10px; }
                """
        )
        #expect(
            try frame(of: "a", in: rtlDoc, result: rtlResult) == CGRect(x: 120, y: 0, width: 100, height: 20)
        )
        #expect(
            try frame(of: "b", in: rtlDoc, result: rtlResult) == CGRect(x: 0, y: 0, width: 100, height: 20)
        )
        // s1 starts at 20 + 10 = 30, ends at 50; max(24, 16) = 24 collapses with s2 -> s2 starts at 74, ends at 94.
        #expect(
            try frame(of: "s1", in: rtlDoc, result: rtlResult) == CGRect(x: 0, y: 30, width: 220, height: 20)
        )
        #expect(
            try frame(of: "s2", in: rtlDoc, result: rtlResult)
                == CGRect(x: 60, y: 74, width: 150, height: 20)
        )
        // s2 margin-bottom 12 -> c and d start at 94 + 12 = 106.
        #expect(
            try frame(of: "c", in: rtlDoc, result: rtlResult)
                == CGRect(x: 120, y: 106, width: 100, height: 20)
        )
        #expect(
            try frame(of: "d", in: rtlDoc, result: rtlResult) == CGRect(x: 0, y: 106, width: 100, height: 20)
        )
        #expect(try box(of: "m", in: rtlLayout).columnRules.map(\.x) == [110, 110])

        // 2. Wrapper margins collapse with leading/trailing spanner, and horizontal padding insets column items
        // while keeping the spanner full-width across the multicol content box.
        let (padDoc, padResult, _) = render(
            """
            <div id="m">
              <div id="wrap">
                <div id="a"></div>
                <div id="span"></div>
                <div id="b"></div>
              </div>
            </div>
            """,
            css: """
                #m { width: 200px; column-count: 2; column-gap: 0; }
                #wrap { padding: 0 10px; }
                #a, #b { height: 20px; }
                #span { column-span: all; height: 30px; }
                """
        )
        #expect(
            try frame(of: "a", in: padDoc, result: padResult) == CGRect(x: 10, y: 0, width: 80, height: 20)
        )
        #expect(
            try frame(of: "span", in: padDoc, result: padResult)
                == CGRect(x: 0, y: 20, width: 200, height: 30)
        )
        #expect(
            try frame(of: "b", in: padDoc, result: padResult) == CGRect(x: 10, y: 50, width: 80, height: 20)
        )
    }

    @Test("column-span: all does not cross nested BFC boundaries")
    func columnSpanStopsAtBFCBoundaries() throws {
        for (label, bfcStyle) in [
            ("overflow-hidden", "overflow: hidden;"),
            ("flow-root", "display: flow-root;"),
            ("flex", "display: flex; flex-direction: column;"),
            ("grid", "display: grid;"),
            ("table", "display: table; width: 100%;"),
            ("nested-multicol", "column-count: 2; column-gap: 0;"),
        ] {
            let (doc, result, _) = render(
                """
                <div id="m">
                  <div id="bfc"><div id="inner-span"></div></div>
                  <div id="sib"></div>
                </div>
                """,
                css: """
                    #m { width: 200px; column-count: 2; column-gap: 0; }
                    #bfc { \(bfcStyle) }
                    #inner-span { column-span: all; height: 30px; }
                    #sib { height: 30px; }
                    """
            )
            // BFC boundary keeps inner-span confined to column 0 (width 100), with sib beside it in column 1.
            #expect(
                try frame(of: "inner-span", in: doc, result: result).width == 100,
                "\(label) should keep spanner confined to column width"
            )
            #expect(
                try frame(of: "sib", in: doc, result: result) == CGRect(x: 100, y: 0, width: 100, height: 30),
                "\(label) should keep sibling in second column"
            )
        }

        // Out-of-flow and floating boxes also stop nested spanners.
        let (oofDoc, oofResult, _) = render(
            """
            <div id="m">
              <div id="abs"><div id="abs-span"></div></div>
              <div id="a"></div><div id="b"></div>
            </div>
            """,
            css: """
                #m { position: relative; width: 200px; column-count: 2; column-gap: 0; }
                #abs { position: absolute; top: 0; left: 0; width: 80px; }
                #abs-span { column-span: all; height: 25px; }
                #a, #b { height: 20px; }
                """
        )
        #expect(try frame(of: "abs-span", in: oofDoc, result: oofResult).width == 80)
        #expect(
            try frame(of: "a", in: oofDoc, result: oofResult) == CGRect(x: 0, y: 0, width: 100, height: 20)
        )
        #expect(
            try frame(of: "b", in: oofDoc, result: oofResult) == CGRect(x: 100, y: 0, width: 100, height: 20)
        )
    }
}
