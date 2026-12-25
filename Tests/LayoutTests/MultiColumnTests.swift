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
}
