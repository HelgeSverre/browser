import CoreGraphics
import DOM
import HTML
import Testing

@testable import Layout

struct SVGTextPathLayoutTests {
    private func layout(
        _ attributes: String,
        style: String = "",
        shape: String = ""
    ) throws -> [SVGTextLayout.Character] {
        let document = HTMLParser.parse(
            """
            <svg width="200" height="100"><defs>\(shape)</defs>
            <text id="t" style="font:12px Menlo;\(style)"><textPath \(attributes)>AB</textPath></text></svg>
            """
        )
        let engine = LayoutEngine(
            document,
            css: "",
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fonts: [:]
        )
        let text = try #require(document.elementByID(.unicode("t")))
        return try #require(engine.svgTextLayout(of: text)).characters
    }

    @Test func closedPathsRepeatInEitherDirection() throws {
        for options in ["side='left'", "side='right' method='stretch'"] {
            let path = "path='M20 20 H60 V60 H20 Z' \(options)"
            let reference = try layout("\(path) startOffset='25%'")
            for offset in ["-75%", "125%"] {
                let wrapped = try layout("\(path) startOffset='\(offset)'")
                for (glyph, expected) in zip(wrapped, reference) {
                    #expect(glyph.isRendered)
                    #expect(abs(glyph.start.x - expected.start.x) < 0.001)
                    #expect(abs(glyph.start.y - expected.start.y) < 0.001)
                    #expect(abs(glyph.rotation - expected.rotation) < 0.001)
                }
            }
        }
    }

    @Test func onlyExplicitlyClosedOutlinesContinue() throws {
        for shape in [
            "rect width='60' height='40'", "circle r='25'", "ellipse rx='40' ry='20'",
            "polygon points='0,0 40,0 20,40'",
        ] {
            let glyphs = try layout("href='#p' startOffset='100%'", shape: "<\(shape) id='p'/>")
            #expect(glyphs.allSatisfy { $0.isRendered })
        }
        let open = try layout("path='M0 0 H80 H0' startOffset='100%'")
        #expect(open.allSatisfy { !$0.isRendered })
    }

    @Test func visibilityIsLimitedToOneCircuitFromTheAnchor() throws {
        let path = "path='M0 0 H4 Z' startOffset='100%'"
        let start = try layout(path)
        let end = try layout(path, style: "text-anchor:end")
        #expect(start.map(\.isRendered) == [true, false])
        #expect(end.map(\.isRendered) == [false, true])
    }

    @Test func stretchSamplesBothSidesOfSeam() throws {
        let glyph = try #require(
            layout("path='M20 20 H60 V60 H20 Z' method='stretch' startOffset='158'").first
        )
        #expect(glyph.isRendered)
        #expect(glyph.rotation > -90 && glyph.rotation < 0)
        #expect(abs(glyph.start.x - 20) < 0.001)
        #expect(abs(glyph.start.y - 22) < 0.001)
    }

    @Test func pathOffsetsAndRepeatedRotation() throws {
        let glyphs = try layout("path='M20 30 H160' dx='6' dy='4' rotate='15'")
        #expect(abs(glyphs[0].start.x - 26) < 0.001)
        #expect(abs(glyphs[0].start.y - 34) < 0.001)
        #expect(glyphs.allSatisfy { $0.rotation == 15 })
    }

    @Test func verticalInlineAxisFollowsTangent() throws {
        for method in ["align", "stretch"] {
            let glyphs = try layout(
                "path='M20 30 H160' dx='6' dy='4' method='\(method)'",
                style: "writing-mode:vertical-rl;text-orientation:upright"
            )
            #expect(abs(glyphs[0].start.x - 24) < 0.001)
            #expect(abs(glyphs[0].start.y - 24) < 0.001)
            #expect(abs(glyphs[0].end.x - glyphs[1].start.x) < 0.001)
            #expect(glyphs[1].start.x > glyphs[0].start.x)
        }
    }
}
