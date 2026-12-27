import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Layout
import Testing

@Suite struct ResizeTests {
    @Test func siblingsResolveTheirOwnRulesAndInheritFromTheCurrentParent() {
        let document = HTMLParser.parse(
            """
            <section><div></div><div></div><div style="--size:7px"></div></section>
            <aside><div></div><div class="large"></div></aside>
            """
        )
        let rows = document.descendants.filter { $0.tag == "div" }.map(ObjectIdentifier.init)
        let engine = LayoutEngine(
            document,
            css: """
                section { --size: 2px }
                aside { --size: 3px }
                :where(section > div, aside > div) { height: var(--size) }
                :is(.unused, .large) { --size: 5px }
                @media (min-width: 150px) { section { --size: 4px } }
                """,
            viewport: CGSize(width: 100, height: 80),
            images: [:],
            fonts: [:]
        )
        for width: CGFloat in [100, 200] {
            engine.resize(to: CGSize(width: width, height: 80))
            let frames = engine.paint(scroll: 0).frames
            let size: CGFloat = width < 150 ? 2 : 4
            #expect(rows.compactMap { frames[$0]?.height } == [size, size, 7, 3, 5])
        }
    }

    @Test(arguments: ["flex", "grid"])
    func stretchResolvesPercentagesEvenWhenTheItemKeepsItsMeasuredHeight(display: String) throws {
        let document = HTMLParser.parse("<main><section><div></div><aside></aside></section></main>")
        let section = try #require(document.descendants.first { $0.tag == "section" })
        let aside = try #require(document.descendants.first { $0.tag == "aside" })
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                main { display:\(display) }
                section { overflow:auto; width:100px }
                div { height:50% }
                aside { height:20vw }
                """,
            viewport: CGSize(width: 300, height: 240),
            images: [:],
            fonts: [:]
        )
        for width: CGFloat in [300, 200] {
            engine.resize(to: CGSize(width: width, height: 240))
            let frames = engine.paint(scroll: 0).frames
            // The aside sets the natural height. Its preceding sibling
            // resolves against that height only once the item stretches.
            #expect(frames[ObjectIdentifier(section)]?.height == width / 5)
            #expect(frames[ObjectIdentifier(aside)]?.minY == width / 10)
        }
    }

    /// The cascade computes these numbers for one viewport.
    @Test func numbersInViewportUnitsFollowTheViewport() throws {
        let document = HTMLParser.parse("<main><div></div><p></p></main>")
        let item = try #require(document.descendants.first { $0.tag == "div" })
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                main { display:flex; width:80px }
                div, p { height:10px; flex:1 0 0; margin:0 }
                div { flex-grow:calc(100vw / 100px); opacity:calc(100vw / 400px) }
                """,
            viewport: CGSize(width: 300, height: 80),
            images: [:],
            fonts: [:]
        )
        for (width, size) in [(300, 60), (100, 40), (300, 60)] as [(CGFloat, CGFloat)] {
            engine.resize(to: CGSize(width: width, height: 80))
            #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(item)]?.width == size)
        }
    }

    @Test(
        "SVG contents in viewport units repaint",
        arguments: ["<rect width='25vw'", "<rect style='width:25vw'"]
    )
    func svgContentsFollowTheViewport(shape: String) throws {
        let engine = LayoutEngine(
            HTMLParser.parse("<svg width='100' height='10'>\(shape) height='10'/></svg>"),
            css: "",
            viewport: CGSize(width: 200, height: 80),
            images: [:],
            fonts: [:]
        )
        for width in [200, 400] {
            engine.resize(to: CGSize(width: width, height: 80))
            let images = engine.paint(scroll: 0).displayList.commands.compactMap { command -> CGImage? in
                guard case .image(let bitmap, _, _) = command else { return nil }
                return bitmap
            }
            let bytes = try #require(images.first?.dataProvider?.data) as Data
            #expect(bytes[75 * 4 + 3] == (width == 400 ? 255 : 0))
        }
    }

    @Test func pageZoomReflowsViewportUnitsAndMediaQueries() throws {
        let document = HTMLParser.parse("<div></div>")
        let block = try #require(document.descendants.first { $0.tag == "div" })
        let size = CGSize(width: 320, height: 160)
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                div { width:50vw; height:25vh }
                @media (max-width:200px) { div { width:72px } }
                """,
            viewport: size,
            images: [:],
            fonts: [:]
        )
        for (percent, expected) in [
            (200, CGSize(width: 72, height: 20)), (80, CGSize(width: 200, height: 50)),
        ] {
            let zoom = PageZoom(percent: percent)
            engine.resize(to: zoom.cssSize(for: size), scale: zoom.factor)
            let result = engine.paint(scroll: 0)
            #expect(result.frames[ObjectIdentifier(block)]?.size == expected)
        }
    }

    @Test(arguments: [
        ("position:relative", CGRect(x: 46, y: 16, width: 48, height: 28)),
        ("translate:4px 6px", CGRect(x: 50, y: 22, width: 48, height: 28)),
        ("position:static", CGRect(x: 50, y: 30, width: 100, height: 60)),
    ])
    func absoluteInsetsAndPercentagesSkipStaticAncestors(style: String, expected: CGRect) throws {
        let document = HTMLParser.parse("<main><section><aside></aside></section></main>")
        let aside = try #require(document.descendants.first { $0.tag == "aside" })
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                main { \(style); margin-left:20px; width:80px; height:40px; padding:8px; border:2px solid }
                section { width:24px; margin-left:14px; padding:4px }
                aside { position:absolute; right:25%; bottom:25%; width:50%; height:50%; background:red }
                """,
            viewport: CGSize(width: 200, height: 120)
        )
        let id = ObjectIdentifier(aside)
        #expect(result.frames[id] == expected)
        #expect(result.hitRegions.last { $0.nodeID == id }?.rect == expected)
        #expect(
            result.displayList.commands.contains {
                if case .fill(let rect, Color(1, 0, 0, 1), _) = $0 { return rect == expected }
                return false
            }
        )
    }

    @Test func environmentValuesResolveInAbsoluteInsetsAndMath() throws {
        let document = HTMLParser.parse(
            """
            <div id=container><i id=math></i><i id=fallback></i></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                #container { position:relative; width:100px; height:100px }
                #math {
                    position:absolute; width:20px; height:20px;
                    bottom:max(10%, env(safe-area-inset-bottom));
                    right:max(10%, env(safe-area-inset-right));
                }
                #fallback {
                    position:absolute; width:20px; height:20px;
                    bottom:env(unknown-inset, 10px);
                    right:env(unknown-inset, 10px);
                }
                """,
            viewport: CGSize(width: 160, height: 120)
        )
        for name in ["math", "fallback"] {
            let node = try #require(document.descendants.first { $0["id"] == name })
            #expect(result.frames[ObjectIdentifier(node)] == CGRect(x: 70, y: 70, width: 20, height: 20))
        }
    }

    @Test(arguments: [0.0, 18, 140])
    func autoWidthAbsoluteTextUsesShrinkToFitAndAnchorsTheChosenInset(width: Double) throws {
        let document = HTMLParser.parse(
            """
            <div id=container>
                <span id=right>unbroken sample</span>
                <span id=left>unbroken sample</span>
                <span id=breakable>breakable sample text</span>
                <span id=mixed>joined <b>inline</b> content</span>
                <span id=padded></span>
                <div id=nested><div>unbroken sample</div></div>
                <div id=wrap><div>breakable sample text</div></div>
            </div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0; font:16px Times }
                #container { position:relative; width:\(width)px; height:32px }
                #right { position:absolute; right:0; white-space:pre }
                #left { position:absolute; left:0; white-space:pre }
                #breakable { position:absolute; right:0 }
                #padded { position:absolute; right:0; padding-left:50% }
                #mixed { position:absolute; right:0; white-space:pre }
                #nested, #wrap { position:absolute; right:0; white-space:nowrap }
                #nested > div { padding:0 6px }
                #wrap > div { white-space:normal }
                """,
            viewport: CGSize(width: 200, height: 80)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }
        let container = try frame("container")
        let right = try frame("right")
        let left = try frame("left")
        let breakable = try frame("breakable")
        let mixed = try frame("mixed")
        let padded = try frame("padded")
        let nested = try frame("nested")
        let wrap = try frame("wrap")

        #expect(nested.width == right.width + 12)
        #expect(nested.maxX == container.maxX)
        #expect(wrap.width == breakable.width)

        #expect(Double(padded.width) == width / 2)
        #expect(right.maxX == container.maxX)
        #expect(left.minX == container.minX)
        #expect(breakable.maxX == container.maxX)
        #expect(mixed.maxX == container.maxX)
        #expect(right.width > 0)
        if width <= 18 {
            #expect(right.width > width)
            #expect(mixed.width > width)
            #expect(right.minX < container.minX)
            #expect(breakable.width < right.width)
        }
    }

    @Test func tallerCanvasPaintsBelowTheViewportWithoutChangingLayout() {
        let document = HTMLParser.parse(
            "<header></header><section></section><footer></footer><aside></aside>"
        )
        let css = """
            body { margin:0 }
            header { height:50vh; background:rgb(255, 0, 0) }
            section { height:300px }
            footer { height:20px; background:rgb(0, 0, 255) }
            aside { position:fixed; left:0; bottom:0; width:10px; height:10px; background:rgb(0, 255, 0) }
            """
        let engine = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fonts: [:]
        )
        func fills(_ result: LayoutResult, _ color: Color) -> [CGRect] {
            result.displayList.commands.compactMap { command in
                if case .fill(let rect, color, _) = command { return rect }
                return nil
            }
        }
        let red = Color(1, 0, 0, 1)
        let green = Color(0, 1, 0, 1)
        let blue = Color(0, 0, 1, 1)
        #expect(engine.contentHeight == 370)

        let visible = engine.paint(scroll: 0)
        #expect(visible.displayList.size == CGSize(width: 200, height: 100))
        #expect(fills(visible, blue).isEmpty)

        let whole = engine.paint(scroll: 0, canvasHeight: engine.contentHeight)
        #expect(whole.displayList.size == CGSize(width: 200, height: 370))
        #expect(fills(whole, red) == [CGRect(x: 0, y: 0, width: 200, height: 50)])
        #expect(fills(whole, blue) == [CGRect(x: 0, y: 350, width: 200, height: 20)])
        #expect(fills(whole, green) == [CGRect(x: 0, y: 90, width: 10, height: 10)])
    }

    @Test func resizeMatchesFreshLayout() throws {
        let document = HTMLParser.parse(
            """
            <main>
                <p>Responsive <span>text</span></p>
                <div class="grid"><b>hello there</b><i>example</i></div>
                <table style="font:17px Menlo"><tr><td>side</td><td>text</td></tr></table>
                <aside>Mobile sidebar</aside>
                <a href="end">Link to end</a>
            </main>
            """
        )
        let css = """
            main { width:90svw }
            p {font-size:clamp(12px, 3dvw, 28px); line-height:1.2; height:10dvh}
            span { font-size:1.8em; display:inline-block; width:25vw }
            .grid { display:grid; grid-template-columns:1fr 1fr; gap:1vw }
            aside { display:none }
            @media (max-width:600px) {
                .grid { display:block }
                aside { display:block; height:12vh }
            }
            """
        let engine = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 800, height: 600),
            images: [:],
            fonts: [:]
        )
        func baselines(_ result: LayoutResult) -> [CGPoint] {
            result.displayList.commands.compactMap { command in
                if case .text(_, _, _, let origin, _) = command { return origin }
                return nil
            }
        }
        for (width, scale) in [
            (720, 1.0), (640, 1), (600, 1), (480, 1), (480, 2), (360, 2), (720, 2), (720, 1),
        ] {
            let size = CGSize(width: width, height: width - 80)
            engine.resize(to: size, scale: scale)
            let resized = engine.paint(scroll: 0)
            let fresh = LayoutEngine.render(document, css: css, viewport: size, scale: scale)
            #expect(resized.frames == fresh.frames)
            #expect(resized.contentHeight == fresh.contentHeight)
            #expect(resized.links.map(\.rect) == fresh.links.map(\.rect))
            #expect(baselines(resized) == baselines(fresh))
        }
    }
}
