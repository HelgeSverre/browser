import Foundation
import Graphics
import HTML
import Testing

@testable import DOM
@testable import Layout

@Suite("Multi-column break-before/break-after avoidance")
struct MultiColumnAvoidBreakTests {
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

    @Test(
        "break-after avoid, avoid-column, and avoid-page pull trailing heading to next column in fixed-height auto fill"
    )
    func breakAfterAvoidFixedHeight() throws {
        for value in ["avoid", "avoid-column", "avoid-page"] {
            let (doc, result, _) = render(
                """
                <div id="m">
                  <div id="p1"></div>
                  <div id="h"></div>
                  <div id="p2"></div>
                </div>
                """,
                css: """
                    #m { width: 200px; height: 90px; column-count: 2; column-gap: 0; column-fill: auto; }
                    #p1 { height: 60px; }
                    #h { height: 20px; break-after: \(value); }
                    #p2 { height: 30px; }
                    """
            )
            // Without avoid, h would sit at bottom of col 0 (y=60..80) and p2 in col 1 (y=0..30).
            // With break-after: avoid*, h is pulled to col 1 alongside p2 (total 50px <= 90px).
            #expect(
                try frame(of: "p1", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 60),
                "\(value)"
            )
            #expect(
                try frame(of: "h", in: doc, result: result) == CGRect(x: 100, y: 0, width: 100, height: 20),
                "\(value)"
            )
            #expect(
                try frame(of: "p2", in: doc, result: result) == CGRect(x: 100, y: 20, width: 100, height: 30),
                "\(value)"
            )
        }
    }

    @Test("break-before avoid, avoid-column, and avoid-page keep block attached to preceding block")
    func breakBeforeAvoidFixedHeight() throws {
        for value in ["avoid", "avoid-column", "avoid-page"] {
            let (doc, result, _) = render(
                """
                <div id="m">
                  <div id="a"></div>
                  <div id="b"></div>
                  <div id="c"></div>
                </div>
                """,
                css: """
                    #m { width: 200px; height: 90px; column-count: 2; column-gap: 0; column-fill: auto; }
                    #a { height: 60px; }
                    #b { height: 20px; }
                    #c { height: 30px; break-before: \(value); }
                    """
            )
            #expect(
                try frame(of: "a", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 60),
                "\(value)"
            )
            #expect(
                try frame(of: "b", in: doc, result: result) == CGRect(x: 100, y: 0, width: 100, height: 20),
                "\(value)"
            )
            #expect(
                try frame(of: "c", in: doc, result: result) == CGRect(x: 100, y: 20, width: 100, height: 30),
                "\(value)"
            )
        }
    }

    @Test("contiguous avoid chain pulls all chained blocks together to the next column")
    func contiguousAvoidChain() throws {
        let (doc, result, _) = render(
            """
            <div id="m">
              <div id="lead"></div>
              <div id="h1"></div>
              <div id="h2"></div>
              <div id="body"></div>
            </div>
            """,
            css: """
                #m { width: 200px; height: 100px; column-count: 2; column-gap: 0; column-fill: auto; }
                #lead { height: 50px; }
                #h1 { height: 20px; break-after: avoid; }
                #h2 { height: 20px; break-after: avoid-column; }
                #body { height: 30px; }
                """
        )
        #expect(try frame(of: "lead", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 50))
        #expect(try frame(of: "h1", in: doc, result: result) == CGRect(x: 100, y: 0, width: 100, height: 20))
        #expect(try frame(of: "h2", in: doc, result: result) == CGRect(x: 100, y: 20, width: 100, height: 20))
        #expect(
            try frame(of: "body", in: doc, result: result) == CGRect(x: 100, y: 40, width: 100, height: 30)
        )
    }

    @Test("forced break takes precedence over avoid-break (CSS Fragmentation 3 §3.1)")
    func forcedBreakOverridesAvoid() throws {
        // break-after: column beats break-before: avoid.
        let (doc1, result1, _) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div></div>
            """,
            css: """
                #m { width: 200px; height: 100px; column-count: 2; column-gap: 0; column-fill: auto; }
                #a { height: 20px; break-after: column; }
                #b { height: 20px; break-before: avoid; }
                """
        )
        #expect(try frame(of: "a", in: doc1, result: result1).minX == 0)
        #expect(try frame(of: "b", in: doc1, result: result1).minX == 100)

        // break-before: column beats break-after: avoid.
        let (doc2, result2, _) = render(
            """
            <div id="m"><div id="a"></div><div id="b"></div></div>
            """,
            css: """
                #m { width: 200px; height: 100px; column-count: 2; column-gap: 0; column-fill: auto; }
                #a { height: 20px; break-after: avoid; }
                #b { height: 20px; break-before: column; }
                """
        )
        #expect(try frame(of: "a", in: doc2, result: result2).minX == 0)
        #expect(try frame(of: "b", in: doc2, result: result2).minX == 100)
    }

    @Test("oversized avoid chain falls back gracefully without emptying columns")
    func oversizedAvoidChainFallback() throws {
        // Chain starts at column top and exceeds column height (40 + 40 + 40 > 90):
        // h1+h2 stay in col 0 (must not empty col 0), p moves to col 1.
        let (doc1, result1, _) = render(
            """
            <div id="m"><div id="h1"></div><div id="h2"></div><div id="p"></div></div>
            """,
            css: """
                #m { width: 200px; height: 90px; column-count: 2; column-gap: 0; column-fill: auto; }
                #h1 { height: 40px; break-after: avoid; }
                #h2 { height: 40px; break-after: avoid; }
                #p { height: 40px; }
                """
        )
        #expect(try frame(of: "h1", in: doc1, result: result1) == CGRect(x: 0, y: 0, width: 100, height: 40))
        #expect(try frame(of: "h2", in: doc1, result: result1) == CGRect(x: 0, y: 40, width: 100, height: 40))
        #expect(try frame(of: "p", in: doc1, result: result1) == CGRect(x: 100, y: 0, width: 100, height: 40))

        // Chain does not fit together in a fresh column (30 + 70 = 100 > 90):
        // fall back cleanly instead of pulling h into col 1 and overflowing p into col 2.
        let (doc2, result2, _) = render(
            """
            <div id="m"><div id="a"></div><div id="h"></div><div id="p"></div></div>
            """,
            css: """
                #m { width: 200px; height: 90px; column-count: 2; column-gap: 0; column-fill: auto; }
                #a { height: 50px; }
                #h { height: 30px; break-after: avoid; }
                #p { height: 70px; }
                """
        )
        #expect(try frame(of: "a", in: doc2, result: result2) == CGRect(x: 0, y: 0, width: 100, height: 50))
        #expect(try frame(of: "h", in: doc2, result: result2) == CGRect(x: 0, y: 50, width: 100, height: 30))
        #expect(try frame(of: "p", in: doc2, result: result2) == CGRect(x: 100, y: 0, width: 100, height: 70))
    }

    @Test("balanced columns (column-fill: balance) honor break-after: avoid when choosing column height")
    func balancedColumnsHonorAvoidBreak() throws {
        let (doc, result, _) = render(
            """
            <div id="m">
              <div id="p1"></div>
              <div id="h"></div>
              <div id="p2"></div>
            </div>
            """,
            css: """
                #m { width: 200px; column-count: 2; column-gap: 0; column-fill: balance; }
                #p1 { height: 30px; }
                #h { height: 30px; break-after: avoid; }
                #p2 { height: 40px; }
                """
        )
        // Without avoid, balanced height would be 60px (col 0: p1+h, col 1: p2).
        // With break-after: avoid on h, balanced height rises to 70px so h+p2 stay together in col 1.
        #expect(try frame(of: "p1", in: doc, result: result) == CGRect(x: 0, y: 0, width: 100, height: 30))
        #expect(try frame(of: "h", in: doc, result: result) == CGRect(x: 100, y: 0, width: 100, height: 30))
        #expect(try frame(of: "p2", in: doc, result: result) == CGRect(x: 100, y: 30, width: 100, height: 40))
        #expect(abs(try frame(of: "m", in: doc, result: result).height - 70) <= 0.5)
    }

    @Test("avoid-break works in RTL layout, across spanner segments, and with multi-line blocks")
    func rtlSpannersAndMultiLineBlocks() throws {
        // 1. RTL: column 0 is at x=120, column 1 is at x=0 (with 20px gap).
        let (rtlDoc, rtlResult, _) = render(
            """
            <div id="m">
              <div id="p1"></div>
              <div id="h"></div>
              <div id="p2"></div>
            </div>
            """,
            css: """
                #m { direction: rtl; width: 220px; height: 90px; column-count: 2; column-gap: 20px; column-fill: auto; }
                #p1 { height: 60px; }
                #h { height: 20px; break-after: avoid-column; }
                #p2 { height: 30px; }
                """
        )
        #expect(
            try frame(of: "p1", in: rtlDoc, result: rtlResult) == CGRect(x: 120, y: 0, width: 100, height: 60)
        )
        #expect(
            try frame(of: "h", in: rtlDoc, result: rtlResult) == CGRect(x: 0, y: 0, width: 100, height: 20)
        )
        #expect(
            try frame(of: "p2", in: rtlDoc, result: rtlResult) == CGRect(x: 0, y: 20, width: 100, height: 30)
        )

        // 2. Spanner segments: avoid-break works cleanly in segments above and below column-span: all.
        let (spanDoc, spanResult, _) = render(
            """
            <div id="m">
              <div id="a1"></div><div id="ah"></div><div id="a2"></div>
              <div id="sp"></div>
              <div id="b1"></div><div id="bh"></div><div id="b2"></div>
            </div>
            """,
            css: """
                #m { width: 200px; column-count: 2; column-gap: 0; }
                #a1, #b1 { height: 30px; }
                #ah, #bh { height: 30px; break-after: avoid; }
                #a2, #b2 { height: 40px; }
                #sp { column-span: all; height: 20px; }
                """
        )
        #expect(try frame(of: "ah", in: spanDoc, result: spanResult).minX == 100)
        #expect(try frame(of: "a2", in: spanDoc, result: spanResult).minX == 100)
        #expect(
            try frame(of: "sp", in: spanDoc, result: spanResult)
                == CGRect(x: 0, y: 70, width: 200, height: 20)
        )
        #expect(try frame(of: "bh", in: spanDoc, result: spanResult).minX == 100)
        #expect(try frame(of: "b2", in: spanDoc, result: spanResult).minX == 100)

        // 3. Multi-line block with break-before: avoid pulls trailing heading so heading stays with first lines.
        let (mlDoc, mlResult, mlLayout) = render(
            """
            <div id="m">
              <div id="lead"></div>
              <div id="h"></div>
              <p id="p">one<br>two<br>three<br>four</p>
            </div>
            """,
            css: """
                #m { width: 200px; height: 95px; column-count: 2; column-gap: 0; column-fill: auto; }
                #lead { height: 50px; }
                #h { height: 20px; }
                #p { margin: 0; font-size: 16px; line-height: 20px; break-before: avoid; orphans: 2; widows: 2; }
                """
        )
        // lead (50) + h (20) = 70; first slice of p (2 lines = 40) overflows 95 -> h is pulled to col 1
        // with the first slice of p (20 + 40 = 60 <= 95), and the rest of p fits in col 1 (20 + 80 = 100 > 95 -> splits to col 2).
        #expect(
            try frame(of: "lead", in: mlDoc, result: mlResult) == CGRect(x: 0, y: 0, width: 100, height: 50)
        )
        #expect(
            try frame(of: "h", in: mlDoc, result: mlResult) == CGRect(x: 100, y: 0, width: 100, height: 20)
        )
        let pBox = try box(of: "p", in: mlLayout)
        let fragments = try #require(pBox.columnFragments)
        #expect(fragments.count == 2)
        #expect(fragments[0].destination.x == 100)
        #expect(fragments[0].destination.y == 20)
        #expect(fragments[1].destination.x == 200)
    }
}
