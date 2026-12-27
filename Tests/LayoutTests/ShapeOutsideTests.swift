import CSS
import CoreGraphics
import DOM
import HTML
import Layout
import Testing

@Suite("CSS Shapes 1 shape-outside and shape-margin")
struct ShapeOutsideTests {
    private func render(_ html: String, width: Double = 300, height: Double = 300) -> (
        doc: Node, result: LayoutResult
    ) {
        let document = HTMLParser.parse(html)
        let styleText = document.descendants.filter { $0.tag == "style" }.map(\.textContent).joined(
            separator: "\n"
        )
        let result = LayoutEngine.render(
            document,
            css: styleText,
            viewport: CGSize(width: width, height: height)
        )
        return (document, result)
    }

    private func frame(of id: String, in rendered: (doc: Node, result: LayoutResult)) throws -> CGRect {
        let node = try #require(rendered.doc.descendants.first { $0["id"] == id })
        return try #require(rendered.result.frames[ObjectIdentifier(node)])
    }

    @Test func validatesAndSerializesShapeOutsideAndShapeMargin() {
        #expect(StyleSheet.propertyValue("none", for: "shape-outside") == "none")
        #expect(StyleSheet.propertyValue("margin-box", for: "shape-outside") == "margin-box")
        #expect(StyleSheet.propertyValue("border-box", for: "shape-outside") == "border-box")
        #expect(StyleSheet.propertyValue("padding-box", for: "shape-outside") == "padding-box")
        #expect(StyleSheet.propertyValue("content-box", for: "shape-outside") == "content-box")
        #expect(StyleSheet.propertyValue("circle(50%)", for: "shape-outside") == "circle(50%)")
        #expect(StyleSheet.propertyValue("circle(50%) margin-box", for: "shape-outside") == "circle(50%)")
        #expect(StyleSheet.propertyValue("margin-box circle(50%)", for: "shape-outside") == "circle(50%)")
        #expect(
            StyleSheet.propertyValue("border-box circle(40px at 20px 30px)", for: "shape-outside")
                == "circle(40px at 20px 30px) border-box"
        )
        #expect(
            StyleSheet.propertyValue("inset(10px 20px round 5px) content-box", for: "shape-outside")
                == "inset(10px 20px round 5px) content-box"
        )
        #expect(
            StyleSheet.propertyValue("ellipse(30px 40px at 50% 50%)", for: "shape-outside")
                == "ellipse(30px 40px at 50% 50%)"
        )
        #expect(
            StyleSheet.propertyValue("polygon(0 0, 100% 0, 0 100%) padding-box", for: "shape-outside")
                == "polygon(0px 0px, 100% 0px, 0px 100%) padding-box"
        )

        // Rejected values on shape-outside
        #expect(!StyleSheet.supports("shape-outside: fill-box"))
        #expect(!StyleSheet.supports("shape-outside: stroke-box"))
        #expect(!StyleSheet.supports("shape-outside: view-box"))
        #expect(!StyleSheet.supports("shape-outside: half-border-box"))
        #expect(!StyleSheet.supports("shape-outside: circle(50%) fill-box"))
        #expect(!StyleSheet.supports("shape-outside: path(\"M 0 0 L 10 10 Z\")"))
        #expect(!StyleSheet.supports("shape-outside: url(#clip) margin-box"))
        #expect(!StyleSheet.supports("shape-outside: border-box content-box"))
        #expect(!StyleSheet.supports("shape-outside: circle(-5px)"))

        // shape-margin validation
        #expect(StyleSheet.propertyValue("0", for: "shape-margin") == "0px")
        #expect(StyleSheet.propertyValue("12px", for: "shape-margin") == "12px")
        #expect(StyleSheet.propertyValue("10%", for: "shape-margin") == "10%")
        #expect(StyleSheet.propertyValue("calc(4px + 6px)", for: "shape-margin") == "calc(10px)")
        #expect(!StyleSheet.supports("shape-margin: -5px"))
        #expect(!StyleSheet.supports("shape-margin: auto"))
        #expect(!StyleSheet.supports("shape-margin: 10"))

        // Initial values in CSSResolvedStyle
        let resolved = CSSResolvedStyle(
            style: [:],
            viewport: CGSize(width: 400, height: 300),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(resolved.value(for: "shape-outside") == "none")
        #expect(resolved.value(for: "shape-margin") == "0px")
    }

    @Test func wrapsLinesAroundLeftAndRightCircleFloats() throws {
        // 100x100 circle centered at (50, 50) with radius 50:
        // Line 1 [0, 20]: closest y to 50 is 20 -> dy = 30 -> dx = sqrt(50^2 - 30^2) = 40 -> xMax = 90
        // Line 2 [20, 40]: closest y to 50 is 40 -> dy = 10 -> dx = sqrt(50^2 - 10^2) = sqrt(2400) ~= 48.99 -> xMax ~= 98.99
        // Line 3 [40, 60]: contains cy=50 -> dx = 50 -> xMax = 100
        let result = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl { float: left; width: 100px; height: 100px; shape-outside: circle(50%); }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="l1" class="m"></span><br>
              <span id="l2" class="m"></span><br>
              <span id="l3" class="m"></span><br>
              <span id="l4" class="m"></span><br>
              <span id="l5" class="m"></span>
            </div>
            """
        )
        let l1 = try frame(of: "l1", in: result)
        let l2 = try frame(of: "l2", in: result)
        let l3 = try frame(of: "l3", in: result)
        let l5 = try frame(of: "l5", in: result)
        #expect(abs(l1.minX - 90) < 0.5)
        #expect(abs(l2.minX - (50 + sqrt(2400))) < 0.5)
        #expect(abs(l3.minX - 100) < 0.5)
        #expect(abs(l5.minX - 90) < 0.5)

        // Right float circle at x in [200, 300], center (250, 50), radius 50:
        // Line 1 [0, 20]: xMin = 250 - 40 = 210 -> text-align: right places 10px item at 200
        // Line 3 [40, 60]: xMin = 200 -> 10px item at 190
        let rightResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; text-align: right; }
            .fr { float: right; width: 100px; height: 100px; shape-outside: circle(50%); }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fr"></div>
              <span id="r1" class="m"></span><br>
              <span id="r2" class="m"></span><br>
              <span id="r3" class="m"></span>
            </div>
            """
        )
        let r1 = try frame(of: "r1", in: rightResult)
        let r3 = try frame(of: "r3", in: rightResult)
        #expect(abs(r1.maxX - 210) < 0.5)
        #expect(abs(r3.maxX - 200) < 0.5)
    }

    @Test func wrapsLinesAroundPolygonAndEllipse() throws {
        // Right triangle (0,0)-(100,0)-(0,100) on 100x100 left float:
        // Line 1 [0, 20]: maxX = 100
        // Line 2 [20, 40]: maxX = 80
        // Line 3 [40, 60]: maxX = 60
        // Line 4 [60, 80]: maxX = 40
        // Line 5 [80, 100]: maxX = 20
        let polyResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl { float: left; width: 100px; height: 100px; shape-outside: polygon(0 0, 100% 0, 0 100%); }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="p1" class="m"></span><br>
              <span id="p2" class="m"></span><br>
              <span id="p3" class="m"></span><br>
              <span id="p4" class="m"></span><br>
              <span id="p5" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "p1", in: polyResult).minX - 100) < 0.5)
        #expect(abs(try frame(of: "p2", in: polyResult).minX - 80) < 0.5)
        #expect(abs(try frame(of: "p3", in: polyResult).minX - 60) < 0.5)
        #expect(abs(try frame(of: "p4", in: polyResult).minX - 40) < 0.5)
        #expect(abs(try frame(of: "p5", in: polyResult).minX - 20) < 0.5)

        // Ellipse(30px 50px at 30px 50px) on 100x100 left float:
        // Line 1 [0, 20]: dy = 30 -> dx = 30 * sqrt(1 - 0.36) = 24 -> maxX = 54
        // Line 3 [40, 60]: dy = 0 -> dx = 30 -> maxX = 60
        let ellipseResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl { float: left; width: 100px; height: 100px; shape-outside: ellipse(30px 50px at 30px 50px); }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="e1" class="m"></span><br>
              <span id="e2" class="m"></span><br>
              <span id="e3" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "e1", in: ellipseResult).minX - 54) < 0.5)
        #expect(abs(try frame(of: "e3", in: ellipseResult).minX - 60) < 0.5)
    }

    @Test func appliesShapeMarginAndClipsToMarginBox() throws {
        // Float 100x100 with margin-right: 20px -> marginBox width = 120px, height = 100px.
        // shape-outside: inset(0 40px 40px 0) content-box -> base rect x=[0, 60], y=[0, 60].
        // shape-margin: 15px -> expanded x=[-15, 75], y=[-15, 75], clipped to marginBox [0, 120] x [0, 100].
        // Line 1 [0, 20]: xMax = 75
        // Line 4 [60, 80]: overlaps y=[60, 75] -> at y=60 straight/corner starts, maxX = 75
        // Line 5 [80, 100]: outside expanded y=[0, 75] -> xMax = 0!
        let expandedResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl {
                float: left; width: 100px; height: 100px; margin-right: 20px;
                shape-outside: inset(0 40px 40px 0) content-box;
                shape-margin: 15px;
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="s1" class="m"></span><br>
              <span id="s2" class="m"></span><br>
              <span id="s3" class="m"></span><br>
              <span id="s4" class="m"></span><br>
              <span id="s5" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "s1", in: expandedResult).minX - 75) < 0.5)
        #expect(abs(try frame(of: "s4", in: expandedResult).minX - 75) < 0.5)
        #expect(abs(try frame(of: "s5", in: expandedResult).minX - 0) < 0.5)

        // Large shape-margin must be clipped to the float's margin box (width 100 + margin-right 10 = 110).
        // Also test percentage shape-margin (20% of 300px containing block = 60px).
        let clippedResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl {
                float: left; width: 100px; height: 60px; margin-right: 10px;
                shape-outside: inset(0 30px 0 0) border-box;
                shape-margin: 20%;
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="c1" class="m"></span>
            </div>
            """
        )
        // Base xMax = 70 + 60 = 130, clipped to marginBox maxX = 110.
        #expect(abs(try frame(of: "c1", in: clippedResult).minX - 110) < 0.5)
    }

    @Test func honorsReferenceBoxesAndEmptyShapes() throws {
        // Float with border 10px, padding 10px, content 60x60 (border-box 100x100):
        // shape-outside: content-box -> x in [20, 80], y in [20, 80].
        // Line 1 [0, 20]: does not overlap y in [20, 80] -> x = 0
        // Line 2 [20, 40]: overlaps -> x = 80
        // Line 5 [80, 100]: does not overlap -> x = 0
        let boxResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl {
                float: left; width: 60px; height: 60px;
                padding: 10px; border: 10px solid black;
                shape-outside: content-box;
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="b1" class="m"></span><br>
              <span id="b2" class="m"></span><br>
              <span id="b3" class="m"></span><br>
              <span id="b4" class="m"></span><br>
              <span id="b5" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "b1", in: boxResult).minX - 0) < 0.5)
        #expect(abs(try frame(of: "b2", in: boxResult).minX - 80) < 0.5)
        #expect(abs(try frame(of: "b5", in: boxResult).minX - 0) < 0.5)

        // Empty shape (inset(50%) or circle(0px)) excludes nothing from lines.
        let emptyResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl { float: left; width: 100px; height: 60px; shape-outside: inset(50%); }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="z1" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "z1", in: emptyResult).minX - 0) < 0.5)
    }

    @Test func preservesRectangularPlacementForFloatVsFloatAndBFC() throws {
        // Float 1 has empty/narrow shape-outside: inset(0 80px 0 0), margin-box width = 100.
        // Float 2 (left) must STILL sit at x = 100 (rectangular margin-box), NOT x = 20!
        // BFC sibling (overflow: hidden) must STILL avoid Float 1's rectangular margin-box (x = 100)!
        let result = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; }
            .f1 { float: left; width: 100px; height: 80px; shape-outside: inset(0 80px 0 0); }
            .f2 { float: left; width: 40px; height: 40px; }
            .bfc { overflow: hidden; height: 40px; }
            </style>
            <div class="wrap">
              <div id="f1" class="f1"></div>
              <div id="f2" class="f2"></div>
              <div id="bfc" class="bfc"></div>
            </div>
            """
        )
        let f1 = try frame(of: "f1", in: result)
        let f2 = try frame(of: "f2", in: result)
        let bfc = try frame(of: "bfc", in: result)
        #expect(f1.minX == 0 && f1.maxX == 100)
        #expect(f2.minX == 100)
        #expect(bfc.minX == 140)
    }
}
