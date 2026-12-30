import CSS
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

        init(_ body: String, css: String = PositioningTests.css, images: [String: CGImage] = [:]) {
            document = HTMLParser.parse("<body>\(body)</body>")
            engine = LayoutEngine(
                document,
                css: css,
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

    @Test("Relative percentages use the content area through resize", arguments: [0.0, 8.0])
    func relativePercentagesUseContentArea(padding: Double) throws {
        let page = Page(
            "<section><div></div></section>",
            css: """
                body { margin: 0 }
                section { width: 50vw; height: 50vh; padding: \(padding)px; border: \(padding / 2)px solid }
                div { position: relative; top: 50%; left: calc(25% - 2px); width: 10px; height: 10px; background: red }
                """
        )
        let id = try page.id("div")
        for size in [CGSize(width: 300, height: 200), CGSize(width: 240, height: 160)] {
            page.engine.resize(to: size)
            let edge = 1.5 * padding
            let expected = CGPoint(x: edge + size.width / 8 - 2, y: edge + size.height / 4)
            #expect(try page.rect("div").origin == expected)
            let result = page.engine.paint(scroll: 0)
            #expect(result.frames[id]?.origin == expected)
            let point = CGPoint(x: expected.x + 1, y: expected.y + 1)
            #expect(result.hitRegions.last { $0.contains(point) }?.nodeID == id)
        }
    }

    @Test(
        "Relative offsets move an inline box with its text, atomic boxes and hit area",
        arguments: ["Menlo", "Arial"]
    )
    func relativeInlineOffset(family: String) throws {
        func page(_ offset: String) -> Page {
            Page(
                "<div>x<u style='position:relative;\(offset)'>word<b></b></u><s>after</s></div>",
                css: Self.css + " u { font-family:\(family) }"
            )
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

        let word = try moved.rect("u")
        let regions = moved.engine.paint(scroll: 0).hitRegions
        let owner = try moved.id("u")
        func hitsWord(at y: CGFloat) -> Bool {
            regions.last { $0.contains(CGPoint(x: word.minX + 1, y: y)) }?.nodeID == owner
        }
        #expect(!hitsWord(at: word.minY - 1))
        #expect(hitsWord(at: word.minY))
        #expect(hitsWord(at: word.maxY - 1))
        #expect(!hitsWord(at: word.maxY))
        #expect(!hitsWord(at: 24))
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

    @Test(
        "A sticky box keeps its inset from the viewport until its container ends",
        arguments: [
            // In the flow the box is at 430, in a container from 190 to 490.
            ("top:10px", [(0, 430), (420, 10), (460, 10), (480, 2)]),
            ("top:10%", [(400, 30), (420, 20)]),
            ("top:10px;margin-bottom:5px", [(460, 10), (480, -3)]),
            ("bottom:10px", [(0, 190), (50, 182), (238, 182), (300, 130)]),
            ("bottom:10px;margin-top:5px", [(0, 195), (300, 135)]),
            ("", [(0, 430), (480, -50)]),
        ]
    )
    func stickyInViewport(style: String, positions: [(scroll: Double, top: Double)]) throws {
        let page = Page(
            """
            <p style='height:190px'></p><div style='height:300px'><p style='height:240px'></p>
            <i style='display:block;position:sticky;\(style)'></i></div><p style='height:600px'></p>
            """
        )
        for (scroll, top) in positions {
            let expected = CGRect(x: 0, y: top, width: 8, height: 8)
            #expect(try page.rect("i", scroll: scroll) == expected)
            let result = page.engine.paint(scroll: scroll)
            #expect(try result.frames[page.id("i")] == expected)
            guard (0..<196).contains(top) else { continue }
            let hit = result.hitRegions.last { $0.contains(CGPoint(x: 4, y: top + 4)) }
            #expect(try hit?.nodeID == page.id("i"))
        }
        // Boxes that never move with the page keep the fast scrolling path.
        #expect((page.engine.scrollSnapshot(near: 0, palette: .fallback) == nil) == !style.isEmpty)
    }

    @Test(
        "A sticky box stays inside the padding of its scroll container on every side",
        arguments: [
            // The port runs from (5, 5) to (105, 55), and the box starts at (155, 85).
            ("right:5px;bottom:5px", CGVector.zero, CGPoint(x: 92, y: 42)),
            ("left:5px;top:5px", CGVector(dx: 200, dy: 150), CGPoint(x: 10, y: 10)),
            ("left:5px;top:5px", CGVector(dx: 100, dy: 50), CGPoint(x: 55, y: 35)),
            ("inset:5px", CGVector(dx: 30, dy: 150), CGPoint(x: 92, y: 10)),
        ]
    )
    func stickyInScroller(style: String, wheel: CGVector, origin: CGPoint) throws {
        let page = Page(
            """
            <section style='overflow:auto;width:100px;height:50px;padding:4px;border:1px solid'>
            <div style='width:300px;height:200px;display:grid;
            grid-template-rows:80px 120px;grid-template-columns:150px 150px'>
            <i style='grid-area:2/2;position:sticky;place-self:start;\(style)'></i></div></section>
            """
        )
        _ = page.engine.paint(scroll: 0)
        #expect(try page.engine.scroll(at: page.id("section"), by: wheel) == .zero)
        #expect(try page.rect("i").origin == origin)
        let result = page.engine.paint(scroll: 0)
        #expect(try result.frames[page.id("i")]?.origin == origin)
        let hit = result.hitRegions.last { $0.contains(CGPoint(x: origin.x + 4, y: origin.y + 4)) }
        #expect(try hit?.nodeID == page.id("i"))
    }

    @Test("A sticky box moves its sticky descendants")
    func nestedSticky() throws {
        let page = Page(
            """
            <div style='height:300px'><a style='display:block;position:sticky;top:0;height:60px'>
            <p></p><i style='display:block;position:sticky;top:30px'></i></a></div>
            <p style='height:600px'></p>
            """
        )
        // The link stops at 240 in its container, and the box 52 below the start of the link.
        for (scroll, link, box) in [(0.0, 0.0, 30.0), (100, 0, 30), (250, -10, 30), (280, -40, 12)] {
            #expect(try page.rect("a", scroll: scroll).minY == link)
            #expect(try page.rect("i", scroll: scroll).minY == box)
        }
    }

    @Test("A sticky inline box moves its text and its hit area")
    func stickyInline() throws {
        let page = Page(
            "<p style='height:auto'><a>x</a> <u style='position:sticky;top:0'>y</u><br><br><br></p>"
                + "<p style='height:600px'></p>"
        )
        let text = try page.rect("u")
        let link = try page.rect("a")
        // The line box of the link is 20 high, in a paragraph of 60.
        #expect(try abs(page.rect("u", scroll: 30).minY) < 0.01)
        let result = page.engine.paint(scroll: 30)
        let point = CGPoint(x: text.midX, y: text.height / 2)
        let region = result.hitRegions.last { $0.contains(point) }
        #expect(try region?.nodeID == page.id("u"))
        let selection = try #require(page.engine.selectAllText())
        let fragments = page.engine.selectionFragments(for: selection, scroll: 30)
        #expect(fragments.contains { $0.rect.contains(point) })
        #expect(try page.rect("a", scroll: 30).minY == link.minY - 30)
    }

    @Test(
        "Sticky table cells, rows and sections hold their edge in the table",
        arguments: ["th", "thead", "tr"]
    )
    func stickyTableParts(tag: String) throws {
        func start(_ name: String) -> String {
            name == tag ? "<\(name) style='position:sticky;top:0'>" : "<\(name)>"
        }
        let page = Page(
            """
            <section style='overflow:auto;width:100px;height:50px'><table cellspacing=0 cellpadding=0>
            \(start("thead"))\(start("tr"))\(start("th"))<p>a</p></th></tr></thead>
            <tbody><tr><td><p style='height:200px'>b</p></td></tr></tbody></table>
            <p style='height:300px'></p></section>
            """
        )
        _ = page.engine.paint(scroll: 0)
        #expect(try page.engine.scroll(at: page.id("section"), by: CGVector(dx: 0, dy: 90)) == .zero)
        #expect(try page.rect("th").minY == 0)
        let result = page.engine.paint(scroll: 0)
        #expect(try result.frames[page.id("th")]?.minY == 0)
        let hit = result.hitRegions.last { $0.contains(CGPoint(x: 3, y: 10)) }
        #expect(try [page.id("th"), page.id("p")].contains(hit?.nodeID))
        // The table is 220 high.
        #expect(try page.engine.scroll(at: page.id("section"), by: CGVector(dx: 0, dy: 120)) == .zero)
        #expect(try page.rect("th").minY == -10)
    }

    @Test("A sticky column holds its edge in a table that is wider than its scroll container")
    func stickyColumn() throws {
        let page = Page(
            """
            <section style='overflow:auto;width:100px'><table cellspacing=0 cellpadding=0><tr>
            <th style='position:sticky;left:0'><p style='width:30px'></p></th>
            <td><p style='width:200px'></p></td></tr></table></section>
            """
        )
        _ = page.engine.paint(scroll: 0)
        #expect(try page.engine.scroll(at: page.id("section"), by: CGVector(dx: 130, dy: 0)) == .zero)
        #expect(try page.rect("td").minX == -100)
        #expect(try page.rect("th").minX == 0)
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

    @Test("Absolutely positioned boxes align within their inset-modified containing block")
    func absoluteSelfAlignment() throws {
        let page = Page(
            """
            <section style="position:relative;width:200px;height:120px">
              <div id="center" style="position:absolute;inset:10px 20px;width:40px;height:20px;justify-self:center;align-self:center"></div>
              <div id="end" style="position:absolute;inset:10px 20px;width:40px;height:20px;justify-self:end;align-self:end"></div>
              <div id="auto-size" style="position:absolute;inset:0;justify-self:center;align-self:end"><b style="display:block;width:30px;height:16px"></b></div>
              <div id="margin-wins" style="position:absolute;inset:0;width:40px;height:20px;margin:auto;justify-self:end;align-self:end"></div>
            </section>
            <section style="position:relative;direction:rtl;width:200px;height:60px">
              <div id="rtl-start" style="position:absolute;left:10px;right:20px;top:0;bottom:0;width:40px;height:20px;justify-self:start"></div>
              <div id="rtl-left" style="position:absolute;left:10px;right:20px;top:0;bottom:0;width:40px;height:20px;justify-self:left"></div>
            </section>
            """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        // IMCB is x=[20, 180] (width 160), y=[10, 110] (height 100).
        #expect(try rect("center") == CGRect(x: 80, y: 50, width: 40, height: 20))
        #expect(try rect("end") == CGRect(x: 140, y: 90, width: 40, height: 20))
        // Non-normal/stretch self-alignment prevents implicit inset stretching of auto size.
        #expect(try rect("auto-size") == CGRect(x: 85, y: 104, width: 30, height: 16))
        // Auto margins absorb free space before self-alignment.
        #expect(try rect("margin-wins") == CGRect(x: 80, y: 50, width: 40, height: 20))
        // Second section starts at y = 120; RTL inline-start aligns to x = 200 - 20 - 40 = 140; left stays at x = 10.
        #expect(try rect("rtl-start") == CGRect(x: 140, y: 120, width: 40, height: 20))
        #expect(try rect("rtl-left") == CGRect(x: 10, y: 120, width: 40, height: 20))
    }

    @Test("Anchor positioning resolves default, explicit, keyword, percentage, and fallback insets")
    func anchorPositioningInsets() throws {
        let page = Page(
            """
            <section id="s" style="position:relative;width:400px;height:300px">
              <div id="a" style="anchor-name:--a;margin-left:40px;margin-top:20px;width:80px;height:30px"></div>
              <div id="b" style="anchor-name:--b;margin-left:200px;margin-top:30px;width:60px;height:40px"></div>
              <div id="below-a" style="position:absolute;position-anchor:--a;top:anchor(bottom);left:anchor(left);width:50px;height:20px"></div>
              <div id="explicit-b" style="position:absolute;position-anchor:--a;top:anchor(--b bottom);right:anchor(--b left);width:30px;height:20px"></div>
              <div id="center-pct" style="position:absolute;position-anchor:--a;top:anchor(center);left:anchor(50%);width:10px;height:10px"></div>
              <div id="in-out" style="position:absolute;position-anchor:--a;top:anchor(inside);left:anchor(outside);width:15px;height:12px"></div>
              <div id="fallback-missing" style="position:absolute;top:anchor(--missing bottom, 24px);left:anchor(--missing right, 16px);width:10px;height:10px"></div>
              <div id="fallback-axis" style="position:absolute;position-anchor:--a;top:anchor(left, 33px);left:anchor(top, 44px);width:10px;height:10px"></div>
              <div id="no-fallback" style="position:absolute;top:anchor(--missing bottom);left:anchor(--missing left);width:10px;height:10px"></div>
            </section>
            """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        let s = try rect("s")
        let a = try rect("a")
        let b = try rect("b")
        // Default position-anchor places popover directly below --a, left-aligned.
        let belowA = try rect("below-a")
        #expect(belowA.minY == a.maxY)
        #expect(belowA.minX == a.minX)

        // Explicit anchor name overrides position-anchor.
        let explicitB = try rect("explicit-b")
        #expect(explicitB.minY == b.maxY)
        #expect(explicitB.maxX == b.minX)

        // center / 50% resolve to midpoint of anchor border box.
        let centerPct = try rect("center-pct")
        #expect(centerPct.minY == a.midY)
        #expect(centerPct.minX == a.midX)

        // inside matches the same edge; outside matches the opposite edge.
        let inOut = try rect("in-out")
        #expect(inOut.minY == a.minY)
        #expect(inOut.minX == a.maxX)

        // Missing anchor falls back to provided length (relative to containing block origin).
        let fallbackMissing = try rect("fallback-missing")
        #expect(fallbackMissing.minY - s.minY == 24)
        #expect(fallbackMissing.minX - s.minX == 16)

        // Axis mismatch falls back to provided length (relative to containing block origin).
        let fallbackAxis = try rect("fallback-axis")
        #expect(fallbackAxis.minY - s.minY == 33)
        #expect(fallbackAxis.minX - s.minX == 44)

        // Missing anchor without fallback behaves like auto (static position, does not crash).
        let noFallback = try rect("no-fallback")
        #expect(noFallback.width == 10)
        #expect(noFallback.height == 10)
    }

    @Test("Anchor positioning uses last matching name in tree order and ignores self-anchoring")
    func anchorPrecedenceAndSelfExclusion() throws {
        let page = Page(
            """
            <section style="position:relative;width:300px;height:200px">
              <div id="first" style="anchor-name:--dup;width:40px;height:20px"></div>
              <div id="second" style="anchor-name:--dup;margin-left:90px;margin-top:10px;width:50px;height:25px"></div>
              <div id="target" style="position:absolute;top:anchor(--dup bottom);left:anchor(--dup left);width:20px;height:10px"></div>
              <div id="self" style="position:absolute;anchor-name:--self;top:anchor(--self bottom, 55px);left:anchor(--self left, 66px);width:20px;height:10px"></div>
              <div id="parent-self" style="position:absolute;top:anchor(--desc bottom, 77px);left:anchor(--desc left, 88px);width:20px;height:10px">
                <div style="anchor-name:--desc;width:10px;height:10px"></div>
              </div>
            </section>
            """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        let second = try rect("second")
        let target = try rect("target")
        #expect(target.minY == second.maxY)
        #expect(target.minX == second.minX)

        // Self-anchoring falls back cleanly.
        let selfBox = try rect("self")
        #expect(selfBox.minY == 55)
        #expect(selfBox.minX == 66)

        // Anchoring to a descendant falls back cleanly.
        let parentSelf = try rect("parent-self")
        #expect(parentSelf.minY == 77)
        #expect(parentSelf.minX == 88)
    }

    @Test("Anchor positioning resolves anchor-size() dimensions, defaults, cross-axis, and fallbacks")
    func anchorSizeSizingAndFallbacks() throws {
        let page = Page(
            """
            <section style="position:relative;width:400px;height:300px">
              <div id="a" style="anchor-name:--a;margin-left:40px;margin-top:20px;width:80px;height:30px"></div>
              <div id="b" style="anchor-name:--b;margin-left:200px;margin-top:20px;width:120px;height:50px"></div>
              <div id="sized" style="position:absolute;position-anchor:--a;top:0;left:0;width:anchor-size(width);height:anchor-size(--b height, 40px)"></div>
              <div id="implicit" style="position:absolute;position-anchor:--a;top:0;left:0;width:anchor-size();height:anchor-size()"></div>
              <div id="swapped" style="position:absolute;position-anchor:--a;top:0;left:0;width:anchor-size(block);height:anchor-size(inline)"></div>
              <div id="clamped" style="position:absolute;position-anchor:--a;top:0;left:0;width:10px;min-width:anchor-size(width);height:200px;max-height:anchor-size(--b height)"></div>
              <div id="missing" style="position:absolute;top:0;left:0;width:anchor-size(--missing width, 64px);height:anchor-size(--missing height, 40px)"></div>
              <div id="self" style="position:absolute;anchor-name:--self;top:0;left:0;width:anchor-size(--self width, 52px);height:anchor-size(--self height, 28px)"></div>
              <div id="desc-host" style="position:absolute;top:0;left:0;width:anchor-size(--desc width, 71px);height:anchor-size(--desc height, 33px)">
                <div style="anchor-name:--desc;width:100px;height:90px"></div>
              </div>
            </section>
            """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        #expect(try rect("sized").size == CGSize(width: 80, height: 50))
        #expect(try rect("implicit").size == CGSize(width: 80, height: 30))
        #expect(try rect("swapped").size == CGSize(width: 30, height: 80))
        #expect(try rect("clamped").size == CGSize(width: 80, height: 50))
        #expect(try rect("missing").size == CGSize(width: 64, height: 40))
        #expect(try rect("self").size == CGSize(width: 52, height: 28))
        #expect(try rect("desc-host").size == CGSize(width: 71, height: 33))

        // Relayout keeps original specified expressions intact so updated anchor geometry re-resolves.
        func findBox(in box: Box, for node: Node) -> Box? {
            if box.node === node { return box }
            for child in box.children {
                if let match = findBox(in: child, for: node) { return match }
            }
            return nil
        }
        let anchorNode = try #require(page.document.descendants.first { $0["id"] == "a" })
        let anchorBox = try #require(findBox(in: page.engine.root, for: anchorNode))
        let sizedNode = try #require(page.document.descendants.first { $0["id"] == "sized" })
        let sizedBox = try #require(findBox(in: page.engine.root, for: sizedNode))
        #expect(sizedBox.style["width"] == "anchor-size(width)")
        #expect(sizedBox.style["height"] == "anchor-size(--b height, 40px)")
        anchorBox.style["width"] = "110px"
        page.engine.engine.layoutDocument(page.engine.root)
        let relaid = page.engine.clientBoxes(scroll: 0)
        #expect(relaid[ObjectIdentifier(sizedNode)]?.rects.first?.size == CGSize(width: 110, height: 50))
    }

    @Test("position-area places boxes in the 3x3 anchor grid with anchor-facing alignment and RTL support")
    func positionAreaPlacement() throws {
        let page = Page(
            """
            <section id="ltr" style="position:relative;width:400px;height:300px">
              <div id="a" style="anchor-name:--a;margin-left:100px;margin-top:80px;width:80px;height:40px"></div>
              <div id="top" style="position:absolute;position-anchor:--a;position-area:top;width:60px;height:20px"></div>
              <div id="right-span-all" style="position:absolute;position-anchor:--a;position-area:right span-all;width:30px;height:16px"></div>
              <div id="inset-left" style="position:absolute;position-anchor:--a;position-area:bottom;left:5px;width:50px;height:20px"></div>
              <div id="bottom-span-right" style="position:absolute;position-anchor:--a;position-area:bottom span-right;width:60px;height:20px"></div>
              <div id="left-center" style="position:absolute;position-anchor:--a;position-area:left center;width:50px;height:20px"></div>
              <div id="logical-ltr" style="position:absolute;position-anchor:--a;position-area:block-end inline-start;width:40px;height:20px"></div>
              <div id="override-align" style="position:absolute;position-anchor:--a;position-area:top;justify-self:start;align-self:start;width:60px;height:20px"></div>
              <div id="missing-area" style="position:absolute;position-anchor:--missing;position-area:top;width:30px;height:15px"></div>
            </section>
            <section id="rtl" dir="rtl" style="position:relative;direction:rtl;width:400px;height:300px">
              <div id="b" style="anchor-name:--b;position:absolute;left:120px;top:80px;width:80px;height:40px"></div>
              <div id="logical-rtl" style="position:absolute;position-anchor:--b;position-area:block-end inline-start;width:40px;height:20px"></div>
            </section>
            """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        let ltr = try rect("ltr")
        let a = try rect("a")
        // Spanning all three tracks centers on the anchor, even when span-all is implicit.
        let topBox = try rect("top")
        #expect(topBox.maxY == a.minY)
        #expect(topBox.midX == a.midX)
        let rightBox = try rect("right-span-all")
        #expect(rightBox.minX == a.maxX)
        #expect(rightBox.midY == a.midY)
        #expect(try rect("inset-left").minX == ltr.minX + 5)

        // bottom span-right: Y cell [a.maxY, cb.maxY] aligned to top; X cell [a.minX, cb.maxX] aligned to left.
        let bsr = try rect("bottom-span-right")
        #expect(bsr.minY == a.maxY)
        #expect(bsr.minX == a.minX)

        // left center: X cell [cb.minX, a.minX] aligned to right; Y cell [a.minY, a.maxY] centered.
        let lc = try rect("left-center")
        #expect(lc.maxX == a.minX)
        #expect(lc.midY == a.midY)

        // LTR block-end inline-start: below anchor, right-aligned to anchor's left edge.
        let logicalLTR = try rect("logical-ltr")
        #expect(logicalLTR.minY == a.maxY)
        #expect(logicalLTR.maxX == a.minX)

        // Explicit justify-self/align-self override default anchor-facing alignment.
        let overrideAlign = try rect("override-align")
        #expect(overrideAlign.minX == ltr.minX)
        #expect(overrideAlign.minY == ltr.minY)

        // Missing anchor leaves dimensions intact without crashing.
        #expect(try rect("missing-area").size == CGSize(width: 30, height: 15))

        // RTL block-end inline-start: below anchor, left-aligned to anchor's right edge.
        let b = try rect("b")
        let logicalRTL = try rect("logical-rtl")
        #expect(logicalRTL.minY == b.maxY)
        #expect(logicalRTL.minX == b.maxX)

        // Specified inset/alignment styles are restored after positioning.
        func findBox(in box: Box, for node: Node) -> Box? {
            if box.node === node { return box }
            for child in box.children {
                if let match = findBox(in: child, for: node) { return match }
            }
            return nil
        }
        let topNode = try #require(page.document.descendants.first { $0["id"] == "top" })
        let topLayoutBox = try #require(findBox(in: page.engine.root, for: topNode))
        #expect(topLayoutBox.style["top"] == nil)
        #expect(topLayoutBox.style["justify-self"] == nil)
        #expect(topLayoutBox.style["align-self"] == nil)
    }

    @Test("position-try-fallbacks applies flip-block, flip-inline, flip-start, and combinations on overflow")
    func positionTryFallbackFlipTactics() throws {
        let page = Page(
            """
            <section id="cb-block" style="position:relative;width:300px;height:200px">
              <div id="a-block" style="anchor-name:--ab;position:absolute;left:40px;top:150px;width:60px;height:30px"></div>
              <div id="flip-block-area" style="position:absolute;position-anchor:--ab;position-area:bottom;position-try-fallbacks:flip-block;width:60px;height:40px"></div>
              <div id="flip-block-inset" style="position:absolute;position-anchor:--ab;top:anchor(bottom);left:anchor(left);position-try-fallbacks:flip-block;width:60px;height:40px"></div>
            </section>
            <section id="cb-inline" style="position:relative;width:300px;height:200px">
              <div id="a-inline" style="anchor-name:--ai;position:absolute;left:240px;top:40px;width:40px;height:30px"></div>
              <div id="flip-inline-area" style="position:absolute;position-anchor:--ai;position-area:right center;position-try-fallbacks:flip-inline;width:50px;height:30px"></div>
              <div id="flip-inline-inset" style="position:absolute;position-anchor:--ai;left:anchor(right);top:anchor(top);position-try-fallbacks:flip-inline;width:50px;height:30px"></div>
            </section>
            <section id="cb-combo" style="position:relative;width:300px;height:200px">
              <div id="a-corner" style="anchor-name:--ac;position:absolute;left:240px;top:150px;width:40px;height:30px"></div>
              <div id="flip-both" style="position:absolute;position-anchor:--ac;position-area:bottom right;position-try-fallbacks:flip-block, flip-inline, flip-block flip-inline;width:50px;height:40px"></div>
            </section>
            <section id="cb-start" style="position:relative;width:300px;height:220px">
              <div id="a-start" style="anchor-name:--as;position:absolute;left:180px;top:10px;width:40px;height:40px"></div>
              <div id="flip-start-box" style="position:absolute;position-anchor:--as;top:anchor(bottom);left:anchor(left);width:180px;height:40px;position-try-fallbacks:flip-start"></div>
            </section>
            <section id="cb-none" style="position:relative;width:100px;height:100px">
              <div id="a-tight" style="anchor-name:--at;position:absolute;left:35px;top:35px;width:30px;height:30px"></div>
              <div id="revert-base" style="position:absolute;position-anchor:--at;position-area:bottom;position-try-fallbacks:flip-block, flip-inline;width:40px;height:80px"></div>
            </section>
            <section id="cb-fit" style="position:relative;width:300px;height:200px">
              <div id="a-fit" style="anchor-name:--af;position:absolute;left:40px;top:40px;width:40px;height:30px"></div>
              <div id="keeps-base" style="position:absolute;position-anchor:--af;position-area:bottom;position-try-fallbacks:flip-block;width:40px;height:30px"></div>
            </section>
            """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        // flip-block moves overflowing bottom placement above the anchor.
        let aBlock = try rect("a-block")
        let fbArea = try rect("flip-block-area")
        let fbInset = try rect("flip-block-inset")
        #expect(fbArea.maxY == aBlock.minY)
        #expect(fbInset.maxY == aBlock.minY)
        #expect(fbInset.minX == aBlock.minX)

        // flip-inline moves overflowing right placement to the left of the anchor.
        let aInline = try rect("a-inline")
        let fiArea = try rect("flip-inline-area")
        let fiInset = try rect("flip-inline-inset")
        #expect(fiArea.maxX == aInline.minX)
        #expect(fiInset.maxX == aInline.minX)
        #expect(fiInset.minY == aInline.minY)

        // Skips single-axis flips that still overflow and picks combined `flip-block flip-inline`.
        let aCorner = try rect("a-corner")
        let both = try rect("flip-both")
        #expect(both.maxY == aCorner.minY)
        #expect(both.maxX == aCorner.minX)

        // flip-start swaps axes and dimensions (180x40 -> 40x180) so the box fits beside the anchor.
        let aStart = try rect("a-start")
        let flippedStart = try rect("flip-start-box")
        #expect(flippedStart.size == CGSize(width: 40, height: 180))
        #expect(flippedStart.minX == aStart.maxX)
        #expect(flippedStart.minY == aStart.minY)

        // Reverts to base placement when no fallback fits within the containing block.
        let aTight = try rect("a-tight")
        let reverted = try rect("revert-base")
        #expect(reverted.minY == aTight.maxY)

        // Keeps base placement when it already fits.
        let aFit = try rect("a-fit")
        let keepsBase = try rect("keeps-base")
        #expect(keepsBase.minY == aFit.maxY)

        // Original specified style properties are restored after fallback evaluation.
        func findBox(in box: Box, for node: Node) -> Box? {
            if box.node === node { return box }
            for child in box.children {
                if let match = findBox(in: child, for: node) { return match }
            }
            return nil
        }
        let startNode = try #require(page.document.descendants.first { $0["id"] == "flip-start-box" })
        let startBox = try #require(findBox(in: page.engine.root, for: startNode))
        #expect(startBox.style["width"] == "180px")
        #expect(startBox.style["height"] == "40px")
        #expect(startBox.style["top"] == "anchor(bottom)")
        #expect(startBox.style["left"] == "anchor(left)")
    }

    @Test("position-try-fallbacks resolves @position-try names, combined tactics, and position-try-order")
    func positionTryNamedFallbacks() throws {
        let page = Page(
            """
            <section style="position:relative;width:300px;height:200px">
              <div id="a1" style="anchor-name:--a1;position:absolute;left:40px;top:150px;width:60px;height:30px"></div>
              <div id="named" style="position:absolute;position-anchor:--a1;position-area:bottom;position-try-fallbacks:--above;width:60px;height:40px"></div>
              <div id="combined" style="position:absolute;position-anchor:--a1;position-area:bottom;position-try-fallbacks:--missing, --below flip-block;width:60px;height:40px"></div>
            </section>
            <section style="position:relative;width:300px;height:200px">
              <div id="a2" style="anchor-name:--a2;position:absolute;left:40px;top:150px;width:60px;height:30px"></div>
              <div id="inset" style="position:absolute;position-anchor:--a2;position-area:bottom;position-try-fallbacks:--pinned;width:60px;height:40px"></div>
              <div id="unknown" style="position:absolute;position-anchor:--a2;position-area:bottom;position-try-fallbacks:--missing;width:60px;height:40px"></div>
            </section>
            <section style="position:relative;width:300px;height:200px">
              <div id="a3" style="anchor-name:--a3;position:absolute;left:200px;top:150px;width:40px;height:30px"></div>
              <div id="authored" style="position:absolute;position-anchor:--a3;position-area:bottom;position-try-fallbacks:--right, --left;width:30px;height:40px"></div>
              <div id="ordered" style="position:absolute;position-anchor:--a3;position-area:bottom;position-try-fallbacks:--right, --left;position-try-order:most-width;width:30px;height:40px"></div>
            </section>
            """,
            css: PositioningTests.css + """
                @position-try --above { position-area: top; width: 20px; }
                @position-try --below { position-area: bottom; width: 25px; }
                @position-try --left { position-area: left; }
                @position-try --right { position-area: right; }
                @position-try --pinned { position-area: none; top: 5px; left: 7px; margin-left: 3px; }
                """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        // The rule's position-area and width replace the box's own when the base overflows.
        let a1 = try rect("a1")
        let named = try rect("named")
        #expect(named.maxY == a1.minY)
        #expect(named.width == 20)

        // `--below flip-block` applies the tactic to the rule's values: bottom flips to top.
        let combined = try rect("combined")
        #expect(combined.maxY == a1.minY)
        #expect(combined.width == 25)

        // Plain inset descriptors position the box without any anchor function.
        let inset = try rect("inset")
        let section2 = try rect("a2").minX - 40
        #expect(inset.minX == section2 + 7 + 3)
        #expect(inset.minY == (try rect("a2").minY - 150) + 5)

        // A name without a rule is ignored, so the base placement remains.
        let a2 = try rect("a2")
        #expect(try rect("unknown").minY == a2.maxY)

        // position-try-order sorts named candidates by their position-area size.
        let a3 = try rect("a3")
        #expect(try rect("authored").minX == a3.maxX)
        #expect(try rect("ordered").maxX == a3.minX)
    }

    @Test(
        "position-try-order and position-visibility parse, order fallback candidates, and evaluate visibility"
    )
    func positionTryOrderAndVisibility() throws {
        // Parsing & validation for position-try-order.
        #expect(CSSPositionTryOrder.normalized("NORMAL") == "normal")
        #expect(CSSPositionTryOrder.normalized(" most-width ") == "most-width")
        #expect(CSSPositionTryOrder.normalized("most-height") == "most-height")
        #expect(CSSPositionTryOrder.normalized("most-block-size") == "most-block-size")
        #expect(CSSPositionTryOrder.normalized("most-inline-size") == "most-inline-size")
        #expect(CSSPositionTryOrder.normalized("most-area") == nil)
        #expect(CSSPositionTryOrder.normalized("") == nil)
        #expect(CSSPositionTryOrder.mostInlineSize.axis(isVerticalWritingMode: false) == .width)
        #expect(CSSPositionTryOrder.mostInlineSize.axis(isVerticalWritingMode: true) == .height)
        #expect(CSSPositionTryOrder.mostBlockSize.axis(isVerticalWritingMode: false) == .height)
        #expect(CSSPositionTryOrder.mostBlockSize.axis(isVerticalWritingMode: true) == .width)

        // Parsing & validation for position-visibility.
        #expect(CSSPositionVisibility.normalized("ALWAYS") == "always")
        #expect(CSSPositionVisibility.normalized("anchors-valid") == "anchors-valid")
        #expect(
            CSSPositionVisibility.normalized("no-overflow anchors-valid anchors-visible")
                == "anchors-valid anchors-visible no-overflow"
        )
        #expect(CSSPositionVisibility.normalized("always anchors-valid") == nil)
        #expect(CSSPositionVisibility.normalized("no-overflow no-overflow") == nil)
        #expect(CSSPositionVisibility.normalized("hidden") == nil)
        #expect(CSSPositionVisibility.normalized("") == nil)

        // Build a synthetic anchor scene with roomier area above and to the right.
        let page = Page(
            """
            <div style="position:relative;width:400px;height:300px">
              <div id="anchor" style="anchor-name:--a;position:relative;margin-left:100px;margin-top:180px;width:40px;height:40px"></div>
              <div id="order-height" style="position:absolute;position-anchor:--a;position-area:bottom;position-try-fallbacks:flip-inline, flip-block;position-try-order:most-height;width:40px;height:30px"></div>
              <div id="order-width" style="position:absolute;position-anchor:--a;position-area:left;position-try-fallbacks:flip-block, flip-inline;position-try-order:most-width;width:40px;height:30px"></div>
              <div id="order-normal" style="position:absolute;position-anchor:--a;position-area:bottom;position-try-fallbacks:flip-inline, flip-block;position-try-order:normal;width:40px;height:30px"></div>
              <div id="order-vertical" style="position:absolute;position-anchor:--a;position-area:bottom;position-try-fallbacks:flip-inline, flip-block;position-try-order:most-inline-size;writing-mode:vertical-rl;width:40px;height:30px"></div>
              <div id="vis-always" style="position:absolute;position-anchor:--missing;position-visibility:always"></div>
              <div id="vis-invalid" style="position:absolute;position-anchor:--missing;position-visibility:anchors-valid"></div>
              <div id="vis-visible" style="position:absolute;position-anchor:--a;position-visibility:anchors-visible"></div>
              <div id="vis-no-overflow" style="position:absolute;position-anchor:--a;position-visibility:no-overflow"></div>
              <div id="vis-combo" style="position:absolute;position-anchor:--a;position-visibility:anchors-valid anchors-visible no-overflow"></div>
            </div>
            """
        )
        let registry = try #require(AnchorRegistry.collect(from: page.engine.root))
        func findBox(_ id: String) throws -> Box {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            func visit(_ box: Box) -> Box? {
                if box.node === node { return box }
                for child in box.children {
                    if let hit = visit(child) { return hit }
                }
                return nil
            }
            return try #require(visit(page.engine.root))
        }
        let containing = CGRect(x: 0, y: 0, width: 400, height: 300)

        // With anchor at (100, 180, 40x40), top area has height 180 > bottom area height 80,
        // and right area has width 260 > left area width 100.
        #expect(
            registry.orderedTryFallbacks(
                for: try findBox("order-height"),
                in: containing,
                containerDirection: .ltr
            ).map(\.tactics) == [[.flipBlock], [.flipInline]]
        )
        #expect(
            registry.orderedTryFallbacks(
                for: try findBox("order-width"),
                in: containing,
                containerDirection: .ltr
            ).map(\.tactics) == [[.flipInline], [.flipBlock]]
        )
        #expect(
            registry.orderedTryFallbacks(
                for: try findBox("order-normal"),
                in: containing,
                containerDirection: .ltr
            ).map(\.tactics) == [[.flipInline], [.flipBlock]]
        )
        #expect(
            registry.orderedTryFallbacks(
                for: try findBox("order-vertical"),
                in: containing,
                containerDirection: .ltr
            ).map(\.tactics) == [[.flipBlock], [.flipInline]]
        )

        // Tie-breaking preserves authored order.
        let tied = AnchorRegistry.sortCandidates(
            [
                (value: "first", rect: CGRect(x: 0, y: 0, width: 100, height: 50)),
                (value: "second", rect: CGRect(x: 0, y: 0, width: 100, height: 80)),
                (value: "third", rect: CGRect(x: 0, y: 0, width: 100, height: 50)),
            ],
            order: .mostWidth
        )
        #expect(tied == ["first", "second", "third"])

        // Near-equal widths stay strictly totally ordered without comparison cycles.
        let nearTied = AnchorRegistry.sortCandidates(
            [
                (value: "small", rect: CGRect(x: 0, y: 0, width: 100.000, height: 50)),
                (value: "mid", rect: CGRect(x: 0, y: 0, width: 100.008, height: 50)),
                (value: "large", rect: CGRect(x: 0, y: 0, width: 100.016, height: 50)),
            ],
            order: .mostWidth
        )
        #expect(nearTied == ["large", "mid", "small"])

        // Visibility evaluation.
        let inside = CGRect(x: 10, y: 10, width: 50, height: 40)
        let overflowing = CGRect(x: 380, y: 10, width: 50, height: 40)
        let clippedAway = CGRect(x: 0, y: 0, width: 80, height: 80)

        #expect(
            registry.isVisible(try findBox("vis-always"), placed: overflowing, containingBlock: containing)
        )
        #expect(!registry.isVisible(try findBox("vis-invalid"), placed: inside, containingBlock: containing))
        #expect(registry.isVisible(try findBox("vis-visible"), placed: inside, containingBlock: containing))
        #expect(
            !registry.isVisible(
                try findBox("vis-visible"),
                placed: inside,
                containingBlock: containing,
                anchorClipRects: [clippedAway]
            )
        )
        #expect(
            registry.isVisible(try findBox("vis-no-overflow"), placed: inside, containingBlock: containing)
        )
        #expect(
            !registry.isVisible(
                try findBox("vis-no-overflow"),
                placed: overflowing,
                containingBlock: containing
            )
        )
        #expect(registry.isVisible(try findBox("vis-combo"), placed: inside, containingBlock: containing))
        #expect(
            !registry.isVisible(
                try findBox("vis-combo"),
                placed: overflowing,
                containingBlock: containing
            )
        )
    }

    @Test("position-try-fallbacks and position-try shorthand evaluate <position-area> fallback options")
    func positionTryAreaFallbacksAndShorthand() throws {
        let page = Page(
            """
            <section style="position:relative;width:300px;height:200px">
              <div id="a1" style="anchor-name:--a1;position:absolute;left:240px;top:150px;width:40px;height:30px"></div>
              <div id="area-corner" style="position:absolute;position-anchor:--a1;position-area:bottom right;position-try-fallbacks:top right, bottom left, top left;width:50px;height:40px"></div>
              <div id="area-mixed" style="position:absolute;position-anchor:--a1;position-area:bottom right;position-try-fallbacks:--missing, top right, --wide-left;width:50px;height:40px"></div>
              <div id="area-revert" style="position:absolute;position-anchor:--a1;position-area:bottom right;position-try-fallbacks:top right, bottom right;width:50px;height:40px"></div>
            </section>
            <section style="position:relative;width:300px;height:200px">
              <div id="a2" style="anchor-name:--a2;position:absolute;left:200px;top:150px;width:40px;height:30px"></div>
              <div id="shorthand-authored" style="position:absolute;position-anchor:--a2;position-area:bottom;position-try:right, left;width:30px;height:40px"></div>
              <div id="shorthand-ordered" style="position:absolute;position-anchor:--a2;position-area:bottom;position-try:most-width right, left;width:30px;height:40px"></div>
              <div id="narrow-center" style="position:absolute;position-anchor:--a2;position-area:top center;position-try-fallbacks:top;width:80px;height:30px"></div>
            </section>
            <section style="position:relative;direction:rtl;width:300px;height:200px">
              <div id="a3" style="anchor-name:--a3;position:absolute;left:20px;top:80px;width:40px;height:30px"></div>
              <div id="rtl-area" style="position:absolute;position-anchor:--a3;position-area:inline-end;position-try:inline-start;width:50px;height:30px"></div>
            </section>
            """,
            css: PositioningTests.css + """
                @position-try --wide-left { position-area: left; width: 35px; }
                """
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        // Skips overflowing `top right` and `bottom left` and picks `top left`.
        let a1 = try rect("a1")
        let corner = try rect("area-corner")
        #expect(corner.maxX == a1.minX)
        #expect(corner.maxY == a1.minY)

        // Mixes missing `@position-try`, overflowing `<position-area>`, and valid `@position-try`.
        let mixed = try rect("area-mixed")
        #expect(mixed.maxX == a1.minX)
        #expect(mixed.width == 35)

        // Reverts to base placement when no `<position-area>` fallback fits.
        let reverted = try rect("area-revert")
        #expect(reverted.minX == a1.maxX)
        #expect(reverted.minY == a1.maxY)

        // `position-try` shorthand expands `position-try-order` + `<position-area>` fallbacks.
        let a2 = try rect("a2")
        #expect(try rect("shorthand-authored").minX == a2.maxX)
        #expect(try rect("shorthand-ordered").maxX == a2.minX)

        // Overflowing a narrow `top center` area falls back to full-width `top`.
        let narrow = try rect("narrow-center")
        #expect(narrow.maxY == a2.minY)
        #expect(narrow.width == 80)

        // RTL: `inline-end` (left of anchor, 20px wide) overflows, falling back to `inline-start` (right).
        let a3 = try rect("a3")
        let rtl = try rect("rtl-area")
        #expect(rtl.minX == a3.maxX)
    }

    @Test("CSS anchor-scope isolates anchor names to their scoping subtree")
    func anchorScopeIsolation() throws {
        let page = Page(
            """
            <section style="position:relative;width:400px;height:400px">
              <div id="outer-a" style="anchor-name:--a;margin-left:10px;width:40px;height:20px"></div>
              <div id="outer-b" style="anchor-name:--b;margin-left:10px;width:40px;height:20px"></div>

              <div id="scope-1" style="anchor-scope:--a">
                <div id="a1" style="anchor-name:--a;margin-left:80px;width:50px;height:25px"></div>
                <div id="b1" style="anchor-name:--b;margin-left:80px;width:50px;height:25px"></div>
                <div id="p1-a" style="position:absolute;top:anchor(--a bottom, 99px);left:anchor(--a left, 99px);width:10px;height:10px"></div>
                <div id="p1-b" style="position:absolute;top:anchor(--b bottom, 99px);left:anchor(--b left, 99px);width:10px;height:10px"></div>
              </div>

              <div id="scope-2" style="anchor-scope:--a">
                <div id="a2" style="anchor-name:--a;margin-left:160px;width:60px;height:20px"></div>
                <div id="p2-a" style="position:absolute;top:anchor(--a bottom, 99px);left:anchor(--a left, 99px);width:10px;height:10px"></div>
              </div>

              <div id="scope-empty" style="anchor-scope:--a">
                <div id="p-empty" style="position:absolute;top:anchor(--a bottom, 77px);left:anchor(--a left, 88px);width:10px;height:10px"></div>
                <div id="p-empty-size" style="position:absolute;top:0;left:0;width:anchor-size(--a width, 33px);height:10px"></div>
              </div>

              <div id="scope-all" style="anchor-scope:all">
                <div id="all-a" style="anchor-name:--a;margin-left:240px;width:30px;height:20px"></div>
                <div id="p-all-a" style="position:absolute;top:anchor(--a bottom, 99px);left:anchor(--a left, 99px);width:10px;height:10px"></div>
                <div id="p-all-b" style="position:absolute;top:anchor(--b bottom, 61px);left:anchor(--b left, 62px);width:10px;height:10px"></div>
              </div>

              <div id="p-outer-a" style="position:absolute;top:anchor(--a bottom, 99px);left:anchor(--a left, 99px);width:10px;height:10px"></div>
              <div id="p-outer-b" style="position:absolute;top:anchor(--b bottom, 99px);left:anchor(--b left, 99px);width:10px;height:10px"></div>
            </section>
            """,
            css: PositioningTests.css
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        let outerA = try rect("outer-a")
        let a1 = try rect("a1")
        let b1 = try rect("b1")
        let a2 = try rect("a2")
        let allA = try rect("all-a")

        // Each scoped subtree resolves --a to its own anchor, not the last --a in tree order.
        let p1a = try rect("p1-a")
        #expect(p1a.minX == a1.minX)
        #expect(p1a.minY == a1.maxY)

        let p2a = try rect("p2-a")
        #expect(p2a.minX == a2.minX)
        #expect(p2a.minY == a2.maxY)

        // --b is not listed in scope-1's anchor-scope, so it remains globally visible (b1 is last unscoped).
        let p1b = try rect("p1-b")
        #expect(p1b.minX == b1.minX)
        #expect(p1b.minY == b1.maxY)

        // Outward isolation: outside the scopes, --a sees outer-a rather than a1/a2/all-a.
        let pOuterA = try rect("p-outer-a")
        #expect(pOuterA.minX == outerA.minX)
        #expect(pOuterA.minY == outerA.maxY)

        let pOuterB = try rect("p-outer-b")
        #expect(pOuterB.minX == b1.minX)
        #expect(pOuterB.minY == b1.maxY)

        // Inward isolation: empty scope blocks lookup of outer-a for both anchor() and anchor-size().
        let pEmpty = try rect("p-empty")
        #expect(pEmpty.minX == 88)
        #expect(pEmpty.minY == 77)
        #expect(try rect("p-empty-size").width == 33)

        // anchor-scope: all scopes both --a (found inside) and --b (blocked from leaking in).
        let pAllA = try rect("p-all-a")
        #expect(pAllA.minX == allA.minX)
        #expect(pAllA.minY == allA.maxY)

        let pAllB = try rect("p-all-b")
        #expect(pAllB.minX == 62)
        #expect(pAllB.minY == 61)
    }

    @Test(
        "CSS anchor-scope handles nested scopes, self-scoping anchors, multi-name lists, and display:contents"
    )
    func anchorScopeEdgeCases() throws {
        let page = Page(
            """
            <section style="position:relative;width:400px;height:400px">
              <div id="nested-outer" style="anchor-scope:--x, --y">
                <div id="ox" style="anchor-name:--x;position:absolute;left:20px;top:20px;width:30px;height:20px"></div>
                <div id="oy" style="anchor-name:--y;position:absolute;left:20px;top:60px;width:30px;height:20px"></div>
                <div id="nested-inner" style="anchor-scope:--x">
                  <div id="ix" style="anchor-name:--x;position:absolute;left:120px;top:20px;width:40px;height:20px"></div>
                  <div id="inner-none" style="anchor-scope:none">
                    <div id="p-inner-x" style="position:absolute;top:anchor(--x bottom, 99px);left:anchor(--x left, 99px);width:10px;height:10px"></div>
                    <div id="p-inner-y" style="position:absolute;top:anchor(--y bottom, 99px);left:anchor(--y left, 99px);width:10px;height:10px"></div>
                  </div>
                </div>
                <div id="p-outer-x" style="position:absolute;top:anchor(--x bottom, 99px);left:anchor(--x left, 99px);width:10px;height:10px"></div>
              </div>

              <div id="self-scope-anchor" style="anchor-name:--self-scoped;anchor-scope:--self-scoped;position:absolute;left:200px;top:50px;width:50px;height:30px">
                <div id="p-child-of-anchor" style="position:absolute;top:anchor(--self-scoped bottom, 99px);left:anchor(--self-scoped left, 99px);width:10px;height:10px"></div>
              </div>
              <div id="p-sibling-of-anchor" style="position:absolute;top:anchor(--self-scoped bottom, 41px);left:anchor(--self-scoped left, 42px);width:10px;height:10px"></div>

              <div id="global-z" style="anchor-name:--z;position:absolute;left:280px;top:10px;width:35px;height:20px"></div>
              <div id="p-self-scope" style="anchor-scope:--z;position:absolute;top:anchor(--z bottom, 99px);left:anchor(--z left, 99px);width:10px;height:10px"></div>

              <div style="display:contents;anchor-scope:--dc">
                <div id="dc-a" style="anchor-name:--dc;position:absolute;left:50px;top:150px;width:45px;height:20px"></div>
                <div id="p-dc-in" style="position:absolute;top:anchor(--dc bottom, 99px);left:anchor(--dc left, 99px);width:10px;height:10px"></div>
              </div>
              <div id="p-dc-out" style="position:absolute;top:anchor(--dc bottom, 51px);left:anchor(--dc left, 52px);width:10px;height:10px"></div>
            </section>
            """,
            css: PositioningTests.css
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        let ox = try rect("ox")
        let oy = try rect("oy")
        let ix = try rect("ix")
        let selfScoped = try rect("self-scope-anchor")
        let globalZ = try rect("global-z")
        let dcA = try rect("dc-a")

        // Inner scope captures --x (and anchor-scope:none does not unscope it), while --y passes through to outer scope.
        let pInnerX = try rect("p-inner-x")
        #expect(pInnerX.minX == ix.minX)
        #expect(pInnerX.minY == ix.maxY)

        let pInnerY = try rect("p-inner-y")
        #expect(pInnerY.minX == oy.minX)
        #expect(pInnerY.minY == oy.maxY)

        // Outer scope does not see ix inside nested-inner; sees ox.
        let pOuterX = try rect("p-outer-x")
        #expect(pOuterX.minX == ox.minX)
        #expect(pOuterX.minY == ox.maxY)

        // Element with both anchor-name and anchor-scope exposes the anchor to its descendants, not siblings.
        let pChild = try rect("p-child-of-anchor")
        #expect(pChild.minX == selfScoped.minX)
        #expect(pChild.minY == selfScoped.maxY)

        let pSibling = try rect("p-sibling-of-anchor")
        #expect(pSibling.minX == 42)
        #expect(pSibling.minY == 41)

        // anchor-scope on the positioned element itself only scopes its descendants, so it still sees global --z.
        let pSelfScope = try rect("p-self-scope")
        #expect(pSelfScope.minX == globalZ.minX)
        #expect(pSelfScope.minY == globalZ.maxY)

        // display:contents element still establishes an anchor scope.
        let pDcIn = try rect("p-dc-in")
        #expect(pDcIn.minX == dcA.minX)
        #expect(pDcIn.minY == dcA.maxY)

        let pDcOut = try rect("p-dc-out")
        #expect(pDcOut.minX == 52)
        #expect(pDcOut.minY == 51)
    }

    @Test("anchor() and anchor-size() resolve inside math functions and on inset/margin properties")
    func anchorFunctionsInMathAndInsetMarginLayout() throws {
        let page = Page(
            """
            <section id="cb" style="position:relative;width:400px;height:300px">
              <div id="a" style="anchor-name:--a;position:absolute;left:100px;top:60px;width:80px;height:40px"></div>
              <div id="calc-inset" style="position:absolute;position-anchor:--a;top:calc(anchor(bottom) + 12px);left:calc(anchor(left) + anchor-size(width) / 2 - 10px);width:20px;height:20px"></div>
              <div id="clamp-inset" style="position:absolute;position-anchor:--a;top:min(anchor(bottom) + 50px, 120px);left:max(anchor(left) - 40px, 80px);width:20px;height:20px"></div>
              <div id="size-math" style="position:absolute;position-anchor:--a;top:0;left:0;width:calc(anchor-size(width) * 1.5 + 10px);height:clamp(50px, anchor-size(height) + 5px, 100px)"></div>
              <div id="size-inset-margin" style="position:absolute;position-anchor:--a;top:anchor-size();left:anchor-size();margin-top:calc(anchor-size(height) / 2);margin-left:anchor-size(width);width:24px;height:16px"></div>
              <div id="fallback-math" style="position:absolute;top:calc(anchor(--missing bottom, 25px) + 5px);left:calc(anchor-size(--missing width, 15px) * 2);margin-left:anchor-size(--missing width);width:20px;height:20px"></div>
              <div id="iacvt-math" style="position:absolute;top:calc(anchor(--missing bottom) + 10px);left:42px;width:20px;height:20px"></div>
            </section>
            """,
            css: PositioningTests.css
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        let cb = try rect("cb")
        let a = try rect("a")

        // calc(anchor(bottom) + 12px) = 100 + 12 = 112; calc(100 + 80 / 2 - 10) = 130.
        let calcInset = try rect("calc-inset")
        #expect(calcInset.minY == a.maxY + 12)
        #expect(calcInset.minX == a.minX + a.width / 2 - 10)

        // min(100 + 50, 120) = 120; max(100 - 40, 80) = 80.
        let clampInset = try rect("clamp-inset")
        #expect(clampInset.minY == cb.minY + 120)
        #expect(clampInset.minX == cb.minX + 80)

        // width: 80 * 1.5 + 10 = 130; height: clamp(50, 45, 100) = 50.
        let sizeMath = try rect("size-math")
        #expect(sizeMath.size == CGSize(width: 130, height: 50))

        // top: anchor-size() -> height (40) + margin-top (20) = 60; left: anchor-size() -> width (80) + margin-left (80) = 160.
        let sizeInsetMargin = try rect("size-inset-margin")
        #expect(sizeInsetMargin.minY == cb.minY + 60)
        #expect(sizeInsetMargin.minX == cb.minX + 160)

        // Fallbacks inside math resolve; missing anchor-size() on margin without fallback defaults to 0px.
        let fallbackMath = try rect("fallback-math")
        #expect(fallbackMath.minY == cb.minY + 30)
        #expect(fallbackMath.minX == cb.minX + 30)

        // Missing anchor without fallback inside math makes the inset IACVT (auto -> static y = cb.minY).
        let iacvtMath = try rect("iacvt-math")
        #expect(iacvtMath.minY == cb.minY)
        #expect(iacvtMath.minX == cb.minX + 42)
    }

    @Test("position-try-fallbacks flip tactics rewrite embedded anchor() and anchor-size() math expressions")
    func positionTryFallbacksRewriteMathAnchorExpressions() throws {
        let page = Page(
            """
            <section id="cb-block" style="position:relative;width:300px;height:200px">
              <div id="a-block" style="anchor-name:--ab;position:absolute;left:40px;top:150px;width:60px;height:30px"></div>
              <div id="flip-block-math" style="position:absolute;position-anchor:--ab;top:calc(anchor(bottom) + 8px);left:calc(anchor(left) + 4px);position-try-fallbacks:flip-block;width:60px;height:40px"></div>
            </section>
            <section id="cb-inline" style="position:relative;width:300px;height:200px">
              <div id="a-inline" style="anchor-name:--ai;position:absolute;left:240px;top:40px;width:40px;height:30px"></div>
              <div id="flip-inline-math" style="position:absolute;position-anchor:--ai;left:calc(anchor(right) + 6px);top:calc(anchor(top) + 2px);position-try-fallbacks:flip-inline;width:50px;height:30px"></div>
            </section>
            <section id="cb-start" style="position:relative;width:300px;height:220px">
              <div id="a-start" style="anchor-name:--as;position:absolute;left:80px;top:10px;width:120px;height:40px"></div>
              <div id="flip-start-math" style="position:absolute;position-anchor:--as;top:calc(anchor(bottom) + 6px);left:anchor(left);width:calc(anchor-size(width) + 110px);height:40px;margin-top:calc(anchor-size(height) / 4);position-try-fallbacks:flip-start"></div>
            </section>
            <section id="cb-vis" style="position:relative;width:300px;height:200px">
              <div id="vis-missing" style="position:absolute;top:calc(anchor(--absent bottom, 10px) + 4px);left:10px;width:30px;height:30px;position-visibility:anchors-valid"></div>
            </section>
            """,
            css: PositioningTests.css
        )
        let boxes = page.engine.clientBoxes(scroll: 0)
        func rect(_ id: String) throws -> CGRect {
            let node = try #require(page.document.descendants.first { $0["id"] == id })
            return try #require(boxes[ObjectIdentifier(node)]?.rects.first)
        }

        // flip-block rewrites top: calc(anchor(bottom) + 8px) -> bottom: calc(anchor(top) + 8px), placing maxY 8px above anchor top.
        let aBlock = try rect("a-block")
        let fbMath = try rect("flip-block-math")
        #expect(fbMath.maxY == aBlock.minY - 8)
        #expect(fbMath.minX == aBlock.minX + 4)

        // flip-inline rewrites left: calc(anchor(right) + 6px) -> right: calc(anchor(left) + 6px), placing maxX 6px left of anchor left.
        let aInline = try rect("a-inline")
        let fiMath = try rect("flip-inline-math")
        #expect(fiMath.maxX == aInline.minX - 6)
        #expect(fiMath.minY == aInline.minY + 2)

        // flip-start swaps axes and rewrites embedded anchor() + anchor-size():
        // width: calc(anchor-size(width) + 110px) -> height: calc(anchor-size(height) + 110px) = 150px;
        // height: 40px -> width: 40px;
        // top: calc(anchor(bottom) + 6px) -> left: calc(anchor(right) + 6px);
        // margin-top: calc(anchor-size(height) / 4) -> margin-left: calc(anchor-size(width) / 4) = 30px;
        // left: anchor(left) -> top: anchor(top).
        let aStart = try rect("a-start")
        let fsMath = try rect("flip-start-math")
        #expect(fsMath.size == CGSize(width: 40, height: 150))
        #expect(fsMath.minX == aStart.maxX + 6 + 30)
        #expect(fsMath.minY == aStart.minY)

        // position-visibility: anchors-valid detects missing anchor inside calc().
        let visNode = try #require(page.document.descendants.first { $0["id"] == "vis-missing" })
        func findBox(in box: Box, for node: Node) -> Box? {
            if box.node === node { return box }
            for child in box.children {
                if let match = findBox(in: child, for: node) { return match }
            }
            return nil
        }
        let visBox = try #require(findBox(in: page.engine.root, for: visNode))
        let registry = AnchorRegistry.collect(from: page.engine.root)
        #expect(
            registry?.isVisible(
                visBox,
                placed: visBox.frame,
                containingBlock: CGRect(x: 0, y: 0, width: 300, height: 200)
            ) == false
        )
    }
}
