import CoreGraphics
import DOM
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Positioned layout")
struct PositioningTests {
    /// An inline block of 30 by 20 on lines of 20, and an out-of-flow box of 8 by 8.
    private static let css = """
        body { margin:0; position:relative; width:200px; font:10px/20px Menlo }
        p { margin:0; height:20px }
        b { display:inline-block; width:30px; height:20px; vertical-align:top }
        i { position:absolute; width:8px; height:8px }
        i > u { position:fixed; left:50px; top:4px; width:8px; height:8px }
        section > s, section > svg { position:absolute }
        """

    private struct Page {
        let document: Node
        let engine: LayoutEngine

        init(_ body: String, images: [String: CGImage] = [:]) {
            document = HTMLParser.parse("<body>\(body)</body>")
            engine = LayoutEngine(
                document,
                css: PositioningTests.css,
                viewport: CGSize(width: 300, height: 200),
                images: images,
                fonts: [:]
            )
        }

        func id(_ tag: String) throws -> ObjectIdentifier {
            ObjectIdentifier(try #require(document.descendants.first { $0.tag == tag }))
        }

        func rects(_ tag: String, scroll: Double = 0) throws -> [CGRect] {
            try #require(engine.clientBoxes(scroll: scroll)[id(tag)]).rects
        }

        func rect(_ tag: String, scroll: Double = 0) throws -> CGRect {
            try #require(rects(tag, scroll: scroll).first)
        }
    }

    @Test(
        "An out-of-flow box without insets stays at its place in the source",
        arguments: [
            ("<p style='margin-bottom:16px'></p><i></i>", 0, 36),
            ("<b></b><i></i>", 30, 0),
            ("<b></b><i></i><b></b>", 30, 0),
            ("<b></b><i style='display:block'></i><b></b>", 0, 20),
            ("<b></b><br><i></i>", 0, 20),
            ("<b></b><br><i></i><b></b>", 0, 20),
            ("<b></b><u style='padding:0 6px'><i></i></u>", 36, 0),
            ("<u style='padding:0 6px'><i></i><b></b></u>", 6, 0),
            ("<div style='text-align:center'><b></b><i></i></div>", 115, 0),
            ("<div style='text-align:center'><i></i><b></b></div>", 85, 0),
            ("<div style='text-align:center'><i></i></div>", 100, 0),
            ("<div style='direction:rtl'><i></i></div>", 192, 0),
            ("<div style='float:left;width:40px;height:9px'></div><i></i>", 40, 0),
            ("<i></i><div style='float:left;width:40px;height:9px'></div>", 0, 0),
            (
                "<table style='border-spacing:0'><td style='padding:0;vertical-align:middle'><b></b><i></i>"
                    + "<td style='padding:0;height:60px'></table>",
                30, 20
            ),
            ("<p></p><i style='left:5px'></i>", 5, 20),
            ("<p></p><i style='right:5px'></i>", 187, 20),
            ("<b></b><i style='top:3px'></i>", 30, 3),
            ("<p></p><i style='margin:3px 0 0 4px'></i>", 4, 23),
            ("<p></p><i style='position:fixed'></i>", 0, 20),
        ]
    )
    func staticPosition(markup: String, x: Int, y: Int) throws {
        let expected = CGRect(x: x, y: y, width: 8, height: 8)
        let page = Page(markup)
        #expect(try page.rect("i") == expected)
        #expect(try page.engine.paint(scroll: 0).frames[page.id("i")] == expected)
    }

    @Test("Text ends without its collapsed space before an out-of-flow box", arguments: ["", "<br>"])
    func staticPositionAfterText(following: String) throws {
        let page = Page("<u>before </u><a style='position:relative'><i></i></a>\(following)")
        let text = try page.rect("u")
        #expect(try page.rect("i").minX == text.maxX)
        #expect(try page.rect("i").minY == 0)
    }

    @Test("The space left of a static position limits an automatic width")
    func staticPositionLimitsShrinkToFit() throws {
        let page = Page("<div style='padding-left:160px'><i style='width:auto'><b></b><b></b></i></div>")
        #expect(try page.rect("i").minX == 160)
        #expect(try page.rect("i").width == 40)
    }

    @Test("An inline box contains its positioned descendants")
    func inlineContainingBlock() throws {
        let link = "position:relative;padding:0 5px;border:1px solid"
        let page = Page("<b></b><a style='\(link)'>text<i style='inset:0;width:auto;height:auto'></i></a>")
        #expect(try page.rect("i") == page.rect("a").insetBy(dx: 1, dy: 1))

        let badge = Page("<b></b><a style='position:relative'>text<i style='top:-2px;right:-3px'></i></a>")
        let bounds = try badge.rect("a")
        #expect(try badge.rect("i").maxX == bounds.maxX + 3)
        #expect(try badge.rect("i").minY == bounds.minY - 2)

        // Without a line box the containing block has no size, but it keeps its place.
        let empty = Page("<p></p><a style='position:relative'><i style='bottom:0;left:0'></i></a>")
        #expect(try empty.rect("i") == CGRect(x: 0, y: 12, width: 8, height: 8))
        #expect(try empty.rect("a") == CGRect(x: 0, y: 20, width: 0, height: 0))
    }

    @Test("A wrapped inline containing block runs from its first to its last fragment")
    func wrappedInlineContainingBlock() throws {
        let page = Page(
            "<a style='position:relative'><b></b><br><b></b><b></b><i style='right:0;bottom:0'></i></a>"
        )
        let last = try #require(page.rects("a").last)
        #expect(try page.rect("i").maxX == 60)
        #expect(try page.rect("i").maxY == last.maxY)
    }

    @Test("Relative offsets move an inline box with its text, atomic boxes and hit area")
    func relativeInlineOffset() throws {
        func page(_ offset: String) -> Page {
            Page("<div>x<u style='position:relative;\(offset)'>word<b></b></u><s>after</s></div>")
        }
        func text(_ page: Page) -> [String: CGPoint] {
            var origins: [String: CGPoint] = [:]
            for case .text(let string, _, _, let origin, _) in page.engine.paint(scroll: 0).displayList
                .commands
            {
                origins[string] = origin
            }
            return origins
        }
        let still = page("")
        let moved = page("top:5px;left:25%")
        let shift = CGPoint(x: 50, y: 5)
        for tag in ["u", "b"] {
            #expect(try moved.rects(tag) == still.rects(tag).map { $0.offsetBy(dx: shift.x, dy: shift.y) })
        }
        #expect(try moved.rects("s") == still.rects("s"))
        #expect(try moved.rect("div") == still.rect("div"))
        let origin = try #require(text(still)["word"])
        #expect(text(moved)["word"] == CGPoint(x: origin.x + shift.x, y: origin.y + shift.y))
        #expect(text(moved)["after"] == text(still)["after"])

        let word = try #require(moved.rects("u").first)
        let hit = moved.engine.paint(scroll: 0).hitRegions.last {
            $0.contains(CGPoint(x: word.minX + 1, y: 24))
        }
        #expect(try hit?.nodeID == moved.id("u"))
    }

    @Test(
        "An inline element that is a flex or grid item is positioned as a block",
        arguments: ["flex", "inline-flex", "grid", "inline-grid"]
    )
    func relativeItemOffset(display: String) throws {
        let page = Page(
            """
            <section style="display:\(display)">
              <a style="position:relative;left:5px;top:3px;font-size:5vw">ab</a>
              <u style="will-change:transform"><i style="position:fixed;left:6px;top:4px"></i></u>
            </section>
            """
        )
        for width in [300.0, 200] {
            page.engine.resize(to: CGSize(width: width, height: 200))
            let container = try page.rect("section")
            #expect(try page.rect("a").minX == container.minX + 5)
            #expect(try page.rect("a").minY == container.minY + 3)
            let block = try page.rect("u")
            #expect(try page.rect("i").origin == CGPoint(x: block.minX + 6, y: block.minY + 4))
        }
    }

    @Test(
        "A static position in a grid container follows the alignment of the box",
        arguments: [
            ("", 10, 0), ("place-items:center", 56, 26), ("justify-items:end", 102, 0),
            ("align-items:end", 10, 52), ("align-items:safe center", 10, 26),
            ("direction:rtl", 102, 0), ("direction:rtl;justify-items:end", 10, 0),
            ("direction:rtl;justify-items:left", 10, 0),
        ]
    )
    func staticPositionInGrid(style: String, x: Int, y: Int) throws {
        let page = Page(
            "<section style='display:grid;width:100px;height:60px;padding:0 10px;\(style)'><i></i></section>"
        )
        #expect(try page.rect("i") == CGRect(x: x, y: y, width: 8, height: 8))
    }

    @Test("A relative offset does not move the baseline of the surrounding inline block")
    func relativeInlineOffsetKeepsBaseline() throws {
        func height(_ offset: String) throws -> CGRect {
            let inner = "<u style='position:relative;top:\(offset)'>a</u>"
            return try Page("<div>x<s style='display:inline-block'>\(inner)</s></div>").rect("s")
        }
        #expect(try height("9px") == height("0"))
    }

    @Test(
        "Transforms, filters, containment and hints contain fixed descendants",
        arguments: [
            ("transform:translate(0)", true), ("translate:0px", true), ("filter:brightness(1)", true),
            ("backdrop-filter:blur(1px)", true), ("perspective:100px", true),
            ("will-change:transform", true), ("will-change:top, filter", true),
            ("will-change:opacity", false), ("contain:layout", true), ("contain:paint", true),
            ("contain:content", true), ("contain:size", false), ("container-type:size", false),
            ("transform-style:preserve-3d", true), ("opacity:.5", false), ("", false),
        ]
    )
    func fixedContainingBlock(style: String, isCaptured: Bool) throws {
        let page = Page(
            """
            <section style="position:absolute;left:20px;top:100px;width:100px;height:60px;\(style)">
              <i style="position:fixed;left:5px;top:6px"></i>
            </section><p style="height:900px"></p>
            """
        )
        for scroll in [0.0, 30] {
            let expected =
                isCaptured
                ? CGRect(x: 25, y: 106 - scroll, width: 8, height: 8)
                : CGRect(x: 5, y: 6, width: 8, height: 8)
            let result = page.engine.paint(scroll: scroll)
            #expect(try page.rect("i", scroll: scroll) == expected)
            #expect(try result.frames[page.id("i")] == expected)
            let point = CGPoint(x: expected.midX, y: expected.midY)
            #expect(try result.hitRegions.last { $0.contains(point) }?.nodeID == page.id("i"))
        }
    }

    @Test(
        "A scroll container does not move, clip or measure descendants that it does not contain",
        arguments: ["absolute", "fixed"]
    )
    func bypassedScrollContainer(position: String) throws {
        let page = Page(
            """
            <section style="transform:translate(10px);width:100px;height:60px">
              <div style="overflow:auto;height:30px"><p style="height:50px"></p>
                <i style="position:\(position);left:5px;top:40px"><u></u></i>
              </div>
            </section>
            """
        )
        let expected = CGRect(x: 15, y: 40, width: 8, height: 8)
        #expect(try page.rect("i") == expected)
        _ = page.engine.paint(scroll: 0)
        _ = try page.engine.scroll(at: page.id("div"), by: CGVector(dx: 0, dy: 90))
        // Only the content of 50 pixels scrolls, in a port of 30.
        #expect(try page.rect("p").minY == -20)
        let nested = CGRect(x: 60, y: 4, width: 8, height: 8)
        #expect(try page.rect("u") == nested)
        #expect(try page.engine.paint(scroll: 0).frames[page.id("u")] == nested)
        #expect(try page.rect("i") == expected)
        let result = page.engine.paint(scroll: 0)
        #expect(try result.frames[page.id("i")] == expected)
        #expect(try result.hitRegions.last { $0.contains(CGPoint(x: 18, y: 44)) }?.nodeID == page.id("i"))
    }

    @Test(
        "Insets, limits and ratios size an absolutely positioned box",
        arguments: [
            ("<svg width=30 height=40 style='inset:0'></svg>", 0, 0, 30, 40),
            ("<svg style='left:10px'></svg>", 10, 0, 300, 150),
            // A ratio without a size fills the space that the insets and margins leave.
            ("<svg viewBox='0 0 2 1' style='inset:0'></svg>", 0, 0, 100, 50),
            ("<svg viewBox='0 0 2 1' style='left:10px;margin:0 5px'></svg>", 15, 0, 80, 40),
            ("<svg viewBox='0 0 2 1' style='inset:0;max-height:50%'></svg>", 0, 0, 60, 30),
            ("<svg width=30 height=40 style='inset:0;margin:auto'></svg>", 35, 10, 30, 40),
            ("<svg width=30 height=40 style='inset:0 0 0 auto'></svg>", 70, 0, 30, 40),
            ("<s style='inset:0'></s>", 0, 0, 100, 60),
            ("<s style='inset:0;max-height:20px'></s>", 0, 0, 100, 20),
            ("<s style='inset:0;max-height:20px;margin:auto'></s>", 0, 20, 100, 20),
            ("<s style='inset:0;min-height:80px'></s>", 0, 0, 100, 80),
            ("<s style='inset:0;max-height:50%'></s>", 0, 0, 100, 30),
            ("<s style='top:0;bottom:0;aspect-ratio:1'></s>", 0, 0, 60, 60),
            ("<s style='top:0;bottom:0;right:0;aspect-ratio:1'></s>", 40, 0, 60, 60),
            ("<s style='top:0;bottom:0;max-height:30px;aspect-ratio:1'></s>", 0, 0, 30, 30),
            ("<s style='top:0;bottom:0;max-width:30px;aspect-ratio:1'></s>", 0, 0, 30, 30),
            ("<s style='inset:0;aspect-ratio:2'></s>", 0, 0, 100, 50),
            ("<s style='inset:0;height:40px;aspect-ratio:1'></s>", 0, 0, 40, 40),
            ("<s style='top:0;bottom:0;aspect-ratio:1/2'><b style='width:44px'></b></s>", 0, 0, 44, 88),
        ]
    )
    func absoluteSize(markup: String, x: Int, y: Int, width: Int, height: Int) throws {
        let page = Page(
            "<section style='position:relative;width:100px;height:60px'>\(markup)</section>"
        )
        let rect = try page.rect(markup.hasPrefix("<svg") ? "svg" : "s")
        #expect(rect.integral == CGRect(x: x, y: y, width: width, height: height))
    }

    @Test(
        "The available space does not shrink an absolutely positioned image",
        arguments: [
            ("left:80px", 80, 0, 40, 20), ("left:100%", 100, 0, 40, 20), ("right:80px", -20, 0, 40, 20),
            ("left:80px;max-width:30%", 80, 0, 30, 15), ("left:80px;height:10px", 80, 0, 20, 10),
            // The height limits apply to the width through the ratio.
            ("left:0;max-height:10px", 0, 0, 20, 10), ("left:0;min-height:40px", 0, 0, 80, 40),
            ("left:0;min-height:40px;max-width:50px", 0, 0, 50, 40),
        ]
    )
    func absoluteImage(style: String, x: Int, y: Int, width: Int, height: Int) throws {
        let context = CGContext(
            data: nil,
            width: 40,
            height: 20,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        let image = try #require(context?.makeImage())
        let page = Page(
            """
            <section style="position:relative;width:100px;height:60px">
              <img src="image" style="position:absolute;top:0;\(style)"></section>
            """,
            images: ["image": image]
        )
        #expect(try page.rect("img") == CGRect(x: x, y: y, width: width, height: height))
    }

    @Test("Insets stretch an image element that shows no image")
    func absoluteMissingImage() throws {
        let page = Page(
            """
            <section style="position:relative;width:100px;height:60px">
              <img alt="text" style="position:absolute;inset:0"></section>
            """
        )
        #expect(try page.rect("img") == CGRect(x: 0, y: 0, width: 100, height: 60))
    }

    @Test("A box extends the scrollable area of its containing block, outside other scroll containers")
    func bypassedOverflow() throws {
        let content =
            "<div style='overflow:auto;height:20px'><u><i style='left:100px;top:60px'></i></u></div>"
        let nested = Page(
            "<section style='position:relative;overflow:auto;width:50px;height:30px'>\(content)</section>"
        )
        let boxes = nested.engine.clientBoxes(scroll: 0)
        #expect(try boxes[nested.id("section")]?.scrollSize == CGSize(width: 108, height: 68))
        #expect(try boxes[nested.id("div")]?.scrollSize == CGSize(width: 50, height: 20))

        let page = Page("<div style='overflow:hidden;height:20px'><i style='top:0;height:900px'></i></div>")
        #expect(page.engine.contentHeight == 900)
        let text = Page("<div style='overflow:hidden;height:20px'><i style='top:40px'>x</i></div>").engine
        let regions = text.contentRegions(in: text.paint(scroll: 0), scroll: 0)
        #expect(regions.map(\.node.tag) == ["i"])
    }
}
