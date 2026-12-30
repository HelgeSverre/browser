import CoreGraphics
import DOM
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Scrollbar Gutter and Width")
struct ScrollbarGutterTests {
    private let viewport = CGSize(width: 400, height: 300)

    private func makeLayout(
        _ html: String,
        css: String,
        scrollbarStyle: ScrollbarStyle = .overlay,
        scale: Double = 1
    ) -> (Node, LayoutEngine) {
        let document = HTMLParser.parse(html)
        let layout = LayoutEngine(
            document,
            css: css,
            viewport: viewport,
            images: [:],
            fonts: [:],
            scale: scale,
            scrollbarStyle: scrollbarStyle
        )
        return (document, layout)
    }

    private func box(id: String, in layout: LayoutEngine) throws -> Box {
        var stack = [layout.root]
        while let current = stack.popLast() {
            if !current.isGenerated, current.node["id"] == id { return current }
            stack.append(contentsOf: current.children)
        }
        throw TestError.missingBox(id)
    }

    private enum TestError: Error {
        case missingBox(String)
    }

    private func fills(in commands: [DrawCommand]) -> [(rect: CGRect, color: Color, radii: CornerRadii)] {
        commands.compactMap { command in
            guard case .fill(let rect, let color, let radii) = command else { return nil }
            return (rect, color, radii)
        }
    }

    @Test("parses scrollbar-width and scrollbar-gutter values")
    func parsesProperties() {
        #expect(ScrollbarWidth("auto") == .auto)
        #expect(ScrollbarWidth("thin") == .thin)
        #expect(ScrollbarWidth("none") == .none)
        #expect(ScrollbarWidth(" THIN ") == .thin)
        #expect(ScrollbarWidth("bogus") == .auto)

        #expect(ScrollbarGutter("auto") == .auto)
        #expect(ScrollbarGutter("stable") == ScrollbarGutter(stable: true, bothEdges: false))
        #expect(
            ScrollbarGutter("stable both-edges") == ScrollbarGutter(stable: true, bothEdges: true)
        )
        #expect(
            ScrollbarGutter("both-edges stable") == ScrollbarGutter(stable: true, bothEdges: true)
        )
        #expect(ScrollbarGutter("both-edges") == .auto)
    }

    @Test("reserves gutters according to scrollbar-gutter, scrollbar-width, and scrollbar style")
    func gutterReservationMatrix() throws {
        let html = """
            <div id="overlay-auto"><div class="short"></div></div>
            <div id="overlay-stable"><div class="short"></div></div>
            <div id="overlay-both"><div class="short"></div></div>
            <div id="overlay-thin"><div class="short"></div></div>
            <div id="overlay-none"><div class="short"></div></div>
            <div id="overlay-scroll"><div class="short"></div></div>
            <div id="overlay-hidden-stable"><div class="short"></div></div>
            <div id="visible-stable"><div class="short"></div></div>
            <div id="clip-stable"><div class="short"></div></div>
            """
        let css = """
            body { margin: 0 }
            div { box-sizing: border-box }
            #overlay-auto { width: 200px; height: 100px; overflow-y: auto; scrollbar-gutter: auto }
            #overlay-stable { width: 200px; height: 100px; overflow-y: auto; scrollbar-gutter: stable }
            #overlay-both { width: 200px; height: 100px; overflow-y: auto; scrollbar-gutter: stable both-edges }
            #overlay-thin { width: 200px; height: 100px; overflow-y: auto; scrollbar-gutter: stable both-edges; scrollbar-width: thin }
            #overlay-none { width: 200px; height: 100px; overflow-y: scroll; scrollbar-gutter: stable both-edges; scrollbar-width: none }
            #overlay-scroll { width: 200px; height: 100px; overflow-y: scroll }
            #overlay-hidden-stable { width: 200px; height: 100px; overflow-y: hidden; scrollbar-gutter: stable }
            #visible-stable { width: 200px; height: 100px; overflow: visible; scrollbar-gutter: stable }
            #clip-stable { width: 200px; height: 100px; overflow: clip; scrollbar-gutter: stable }
            .short { height: 40px }
            """
        let (_, overlay) = makeLayout(html, css: css, scrollbarStyle: .overlay)
        let (_, classic) = makeLayout(html, css: css, scrollbarStyle: .classic)

        #expect(try box(id: "overlay-auto", in: overlay).scrollbarGutters == Edges())
        #expect(try box(id: "overlay-stable", in: overlay).scrollbarGutters == Edges(right: 15))
        #expect(try box(id: "overlay-both", in: overlay).scrollbarGutters == Edges(right: 15, left: 15))
        #expect(try box(id: "overlay-thin", in: overlay).scrollbarGutters == Edges(right: 8, left: 8))
        #expect(try box(id: "overlay-none", in: overlay).scrollbarGutters == Edges())
        #expect(try box(id: "overlay-scroll", in: overlay).scrollbarGutters == Edges())
        #expect(try box(id: "overlay-hidden-stable", in: overlay).scrollbarGutters == Edges(right: 15))
        #expect(try box(id: "visible-stable", in: overlay).scrollbarGutters == Edges())
        #expect(try box(id: "clip-stable", in: overlay).scrollbarGutters == Edges())

        // Classic mode matches stable/thin/none and reserves on overflow: scroll.
        #expect(try box(id: "overlay-auto", in: classic).scrollbarGutters == Edges())
        #expect(try box(id: "overlay-stable", in: classic).scrollbarGutters == Edges(right: 15))
        #expect(try box(id: "overlay-both", in: classic).scrollbarGutters == Edges(right: 15, left: 15))
        #expect(try box(id: "overlay-thin", in: classic).scrollbarGutters == Edges(right: 8, left: 8))
        #expect(try box(id: "overlay-none", in: classic).scrollbarGutters == Edges())
        #expect(try box(id: "overlay-scroll", in: classic).scrollbarGutters == Edges(right: 15))
    }

    @Test("classic auto reserves gutter only when overflowing while overlay auto reserves none")
    func classicVsOverlayAutoOverflow() throws {
        let html = """
            <div id="scroller"><div id="tall"></div></div>
            """
        let css = """
            body { margin: 0 }
            #scroller { width: 200px; height: 100px; overflow-y: auto }
            #tall { height: 220px }
            """
        let (_, overlay) = makeLayout(html, css: css, scrollbarStyle: .overlay)
        let (_, classic) = makeLayout(html, css: css, scrollbarStyle: .classic)

        let overlayBox = try box(id: "scroller", in: overlay)
        let classicBox = try box(id: "scroller", in: classic)

        #expect(overlayBox.scrollbarGutters == Edges())
        #expect(classicBox.scrollbarGutters == Edges(right: 15))

        // width: auto block child must not trigger a phantom horizontal scrollbar.
        #expect(classicBox.overflowExtent.width == 0)
        #expect(classicBox.overflowExtent.height == 120)

        let overlayGeom = overlayBox.scrollbarGeometry(
            in: CGRect(x: 0, y: 0, width: 200, height: 100),
            style: .overlay
        )
        let classicGeom = classicBox.scrollbarGeometry(
            in: CGRect(x: 0, y: 0, width: 200, height: 100),
            style: .classic
        )
        #expect(!overlayGeom.verticalReservesSpace)
        #expect(overlayGeom.verticalThumb != nil)
        #expect(
            Scrollbar.drawCommands(
                for: overlayBox,
                in: CGRect(x: 0, y: 0, width: 200, height: 100),
                style: .overlay,
                scale: 1
            ).isEmpty
        )
        let active = Scrollbar.drawCommands(
            for: overlayBox,
            in: CGRect(x: 0, y: 0, width: 200, height: 100),
            style: .overlay,
            scale: 1,
            overlayVisible: true
        )
        let thumb = try #require(fills(in: active).first)
        #expect(thumb.radii != .zero)
        #expect(classicGeom.verticalReservesSpace)
        #expect(classicGeom.verticalTrack == CGRect(x: 185, y: 0, width: 15, height: 100))
        #expect(classicGeom.verticalThumb != nil)
    }

    @Test(
        "A styled vertical scrollbar reserves child space and paints its full track",
        arguments: [ScrollbarStyle.classic, .overlay]
    )
    func styledVerticalScrollbar(style: ScrollbarStyle) throws {
        let (_, layout) = makeLayout(
            """
            <section id="port"><div id="content"></div></section>
            <section id="hidden" style="scrollbar-width:none"><div></div></section>
            """,
            css: """
                body { margin:0; --bar:18px }
                section { overflow-y:scroll; width:130px; height:80px }
                div { height:200px }
                section::-webkit-scrollbar { width:var(--bar) }
                section::-webkit-scrollbar-track { background:blue }
                section::-webkit-scrollbar-thumb { background:red }
                """,
            scrollbarStyle: style
        )
        let port = try box(id: "port", in: layout)
        let hidden = try box(id: "hidden", in: layout)
        let clients = layout.clientBoxes(scroll: 0)
        let client = try #require(clients[ObjectIdentifier(port.node)])
        #expect(client.size.width == 112)
        #expect(client.scrollSize == CGSize(width: 112, height: 200))
        let content = try box(id: "content", in: layout)
        #expect(content.frame.width == 112)
        #expect(clients[ObjectIdentifier(hidden.node)]?.size.width == 130)
        let track = CGRect(x: 112, y: 0, width: 18, height: 80)
        for offset in [0.0, 60.0, 120.0] {
            _ = layout.scroll(client, to: CGPoint(x: 0, y: offset))
            let painted = fills(in: layout.paint(scroll: 0).displayList.commands)
            #expect(painted.filter { $0.color == Color(0, 0, 1, 1) }.map(\.rect) == [track])
            let thumb = CGRect(x: 112, y: 48 * offset / 120, width: 18, height: 32)
            #expect(painted.filter { $0.color == Color(1, 0, 0, 1) }.map(\.rect) == [thumb])
        }
    }

    @Test(
        "Custom tracks share a corner and can trigger overflow on the other axis",
        arguments: [40, 64, 120]
    )
    func styledHorizontalScrollbar(contentHeight: Int) throws {
        let (_, layout) = makeLayout(
            "<section id='port'><div></div></section>",
            css: """
                body { margin:0 }
                section { width:136px; height:70px; overflow:auto }
                div { width:240px; height:\(contentHeight)px }
                section::-webkit-scrollbar { width:16px; height:10px }
                section::-webkit-scrollbar-thumb { background:red }
                section::-webkit-scrollbar-track { background:blue }
                """
        )
        let port = try box(id: "port", in: layout)
        let id = ObjectIdentifier(port.node)
        let client = try #require(layout.clientBoxes(scroll: 0)[id])
        let width: Double = contentHeight > 60 ? 120 : 136
        #expect(client.size == CGSize(width: width, height: 60))
        #expect(client.scrollSize == CGSize(width: 240, height: max(60, contentHeight)))
        let track = CGRect(x: 0, y: 60, width: width, height: 10)
        let start = fills(in: layout.paint(scroll: 0).displayList.commands)
        #expect(start.contains { $0.color == Color(0, 0, 1, 1) && $0.rect == track })
        let thumb = try #require(start.first { $0.color == Color(1, 0, 0, 1) && $0.rect.minY == 60 })
        #expect(thumb.rect == CGRect(x: 0, y: 60, width: (width * width / 240).rounded(), height: 10))
        #expect(layout.scroll(client, to: CGPoint(x: 240, y: 120)))
        let end = fills(in: layout.paint(scroll: 0).displayList.commands)
        let moved = thumb.rect.offsetBy(dx: width - thumb.rect.width, dy: 0)
        #expect(end.contains { $0.color == thumb.color && $0.rect == moved })
    }

    @Test("A scrollbar thicker than a fixed box leaves an empty port without growing the box")
    func horizontalScrollbarFitsAvailableHeight() throws {
        let (_, layout) = makeLayout(
            "<section id='port'><div></div></section>",
            css: """
                section { width: 80px; height: 6px; overflow: auto }
                section::-webkit-scrollbar { height: 10px }
                div { width: 100px; height: 30px }
                """
        )
        let port = try box(id: "port", in: layout)
        let client = try #require(layout.clientBoxes(scroll: 0)[ObjectIdentifier(port.node)])
        #expect(port.frame.height == 6)
        #expect(client.size == CGSize(width: 65, height: 0))
        #expect(client.scrollSize == CGSize(width: 100, height: 30))
    }

    @Test("An automatic vertical gutter can leave a fixed child extending past the scrollport")
    func automaticGutterChangesReachableWidth() throws {
        let (_, layout) = makeLayout(
            "<section id='port'><div></div></section>",
            css: """
                section { width: 110px; height: 50px; overflow: hidden auto }
                section::-webkit-scrollbar { width: 14px }
                div { width: 104px; height: 100px }
                """
        )
        let port = try box(id: "port", in: layout)
        let id = ObjectIdentifier(port.node)
        let client = try #require(layout.clientBoxes(scroll: 0)[id])
        #expect(client.size.width == 96)
        #expect(client.scrollSize.width == 104)
        #expect(layout.scroll(client, to: CGPoint(x: 20, y: 20)))
        #expect(layout.clientBoxes(scroll: 0)[id]?.scrollOffset == CGPoint(x: 8, y: 20))
    }

    @Test("Overlay colors do not reveal an idle bar", arguments: [true, false])
    func overlayColorsWaitForScrolling(vertical: Bool) throws {
        let (_, layout) = makeLayout(
            "<section><div></div></section>",
            css: """
                body { margin: 0; scrollbar-color: red blue }
                section { overflow: auto; width: 120px; height: 80px; scrollbar-width: thin }
                div { width: \(vertical ? 80 : 210)px; height: \(vertical ? 170 : 50)px }
                """
        )
        let before = layout.paint(scroll: 0)
        let section = try #require(layout.root.node.descendants.first { $0.tag == "section" })
        let id = ObjectIdentifier(section)
        let client = try #require(layout.clientBoxes(scroll: 0)[id])
        let rect = try #require(before.frames[id])
        let colors = [Color(1, 0, 0, 1), Color(0, 0, 1, 1)]
        #expect(fills(in: before.displayList.commands).allSatisfy { !colors.contains($0.color) })
        #expect(rect.size == CGSize(width: 120, height: 80))
        #expect(layout.scroll(client, to: CGPoint(x: 10, y: 10)))
        let positioned = layout.paint(scroll: 0)
        #expect(fills(in: positioned.displayList.commands).allSatisfy { !colors.contains($0.color) })
        let wheel = vertical ? CGVector(dx: 0, dy: 100) : CGVector(dx: 100, dy: 0)
        #expect(layout.scroll(at: id, by: wheel) == .zero)
        let after = layout.paint(scroll: 0)
        #expect(after.frames[id] == rect)
        let moved = try #require(layout.clientBoxes(scroll: 0)[id])
        #expect(moved.scrollSize == client.scrollSize)
        #expect(moved.scrollOffset == (vertical ? CGPoint(x: 0, y: 90) : CGPoint(x: 90, y: 0)))
        let active = fills(in: after.displayList.commands)
        for color in colors { #expect(active.contains { $0.color == color }) }
    }

    @Test("scrollbar-width: none reserves zero gutter, draws no chrome, and stays scrollable")
    func scrollbarWidthNoneStaysScrollable() throws {
        let html = """
            <div id="hidden-bar"><div class="tall"></div></div>
            """
        let css = """
            body { margin: 0 }
            #hidden-bar {
              width: 200px;
              height: 100px;
              overflow: auto;
              scrollbar-gutter: stable both-edges;
              scrollbar-width: none;
              background: rgb(250, 250, 250);
            }
            .tall { height: 260px }
            """
        let (_, layout) = makeLayout(html, css: css, scrollbarStyle: .classic)
        let scroller = try box(id: "hidden-bar", in: layout)

        #expect(scroller.scrollbarGutters == Edges())
        #expect(scroller.overflowExtent.height == 160)

        scroller.setScrollOffset(CGPoint(x: 0, y: 80))
        #expect(scroller.scrollOffset.y == 80)

        let paddingBox = CGRect(x: 0, y: 0, width: 200, height: 100)
        #expect(Scrollbar.drawCommands(for: scroller, in: paddingBox, style: .classic, scale: 1).isEmpty)
        #expect(
            Scrollbar.drawCommands(
                for: scroller,
                in: paddingBox,
                style: .overlay,
                scale: 1,
                overlayVisible: true
            ).isEmpty
        )

        // Painting emits only the container background, no scrollbar track or thumb fills.
        let painted = layout.paint(scroll: 0)
        let barFills = fills(in: painted.displayList.commands).filter {
            $0.rect.width < 200 && $0.rect.height <= 100
        }
        #expect(barFills.isEmpty)
    }

    @Test("mirrors gutters and track placement for RTL and vertical writing modes")
    func rtlAndVerticalWritingModes() throws {
        let html = """
            <div id="rtl-stable"><div id="wide-child" class="wide-tall"></div></div>
            <div id="rtl-both"><div class="short"></div></div>
            <div id="vrl-stable"><div class="short"></div></div>
            <div id="vrl-both"><div class="short"></div></div>
            """
        let css = """
            body { margin: 0 }
            #rtl-stable { width: 200px; height: 100px; direction: rtl; overflow: auto; scrollbar-gutter: stable }
            #rtl-both { width: 200px; height: 100px; direction: rtl; overflow-y: auto; scrollbar-gutter: stable both-edges }
            #vrl-stable { width: 200px; height: 100px; writing-mode: vertical-rl; overflow-x: auto; scrollbar-gutter: stable }
            #vrl-both { width: 200px; height: 100px; writing-mode: vertical-rl; overflow-x: auto; scrollbar-gutter: stable both-edges }
            .wide-tall { width: 320px; height: 220px }
            .short { height: 40px }
            """
        let (_, layout) = makeLayout(html, css: css, scrollbarStyle: .classic)

        let rtlStable = try box(id: "rtl-stable", in: layout)
        #expect(rtlStable.scrollbarGutters == Edges(bottom: 15, left: 15))
        // RTL aligns the child's right edge with the port. The child frame
        // already includes the overflow past the left edge.
        let wide = try box(id: "wide-child", in: layout)
        let childID = ObjectIdentifier(wide.node)
        let initial = layout.paint(scroll: 0).frames
        let port = try #require(initial[ObjectIdentifier(rtlStable.node)])
        let child = try #require(initial[childID])
        #expect(child.maxX == port.maxX)
        #expect(child.minX == port.minX - 120)

        let rtlGeom = rtlStable.scrollbarGeometry(
            in: CGRect(x: 0, y: 0, width: 200, height: 100),
            style: .classic
        )
        #expect(rtlGeom.verticalTrack == CGRect(x: 0, y: 0, width: 15, height: 85))
        #expect(rtlGeom.horizontalTrack == CGRect(x: 15, y: 85, width: 185, height: 15))
        #expect(rtlGeom.corner == CGRect(x: 0, y: 85, width: 15, height: 15))

        // At scrollOffset.x == 0 in RTL, horizontal thumb sits at the right end of the track.
        let rtlStartThumb = try #require(rtlGeom.horizontalThumb)
        #expect(abs(rtlStartThumb.maxX - (200 - Scrollbar.visualInset)) < 0.001)
        let client = try #require(layout.clientBoxes(scroll: 0)[ObjectIdentifier(rtlStable.node)])
        #expect(layout.scroll(client, to: CGPoint(x: -135, y: 0)))
        let scrolled = try #require(layout.paint(scroll: 0).frames[childID])
        #expect(scrolled.minX == port.minX + 15)
        let rtlScrolledThumb = try #require(
            rtlStable.scrollbarGeometry(
                in: CGRect(x: 0, y: 0, width: 200, height: 100),
                style: .classic
            ).horizontalThumb
        )
        #expect(abs(rtlScrolledThumb.minX - (15 + Scrollbar.visualInset)) < 0.001)

        let rtlBoth = try box(id: "rtl-both", in: layout)
        #expect(rtlBoth.scrollbarGutters == Edges(right: 15, left: 15))
        #expect(rtlBoth.scrolledContent(in: rtlBoth.frame).minX == rtlBoth.frame.minX + 15)

        let vrlStable = try box(id: "vrl-stable", in: layout)
        #expect(vrlStable.scrollbarGutters == Edges(bottom: 15))

        let vrlBoth = try box(id: "vrl-both", in: layout)
        #expect(vrlBoth.scrollbarGutters == Edges(top: 15, bottom: 15))
    }

    @Test("reserves scrollbar gutter when computing scroll limits for overflowing content")
    func overflowingScrollLimitsAccountForGutter() throws {
        let html = """
            <div id="scroller"><div id="child"></div></div>
            """
        let css = """
            body { margin: 0 }
            #scroller { width: 200px; height: 100px; overflow: auto; scrollbar-gutter: stable }
            #child { width: 300px; height: 200px }
            """
        let (_, layout) = makeLayout(html, css: css, scrollbarStyle: .classic)
        let scroller = try box(id: "scroller", in: layout)

        #expect(scroller.scrollbarGutters == Edges(right: 15, bottom: 15))
        #expect(scroller.overflowExtent == CGSize(width: 115, height: 115))

        scroller.setScrollOffset(CGPoint(x: 999, y: 999))
        #expect(scroller.scrollOffset == CGPoint(x: 115, y: 115))
    }

    @Test("paints un-scrolled track and thumb outside clip and supports dark color scheme")
    func paintsUnscrolledChromeOutsideClip() throws {
        let html = """
            <div id="scroller"><div id="tall"></div></div>
            """
        let css = """
            body { margin: 0 }
            #scroller {
              width: 200px;
              height: 100px;
              border: 4px solid black;
              box-sizing: border-box;
              overflow-y: auto;
              scrollbar-gutter: stable;
              color-scheme: dark;
            }
            #tall { height: 284px }
            """
        let (_, layout) = makeLayout(html, css: css, scrollbarStyle: .classic)
        let scroller = try box(id: "scroller", in: layout)

        // Padding box is inset by 4px border: (4, 4, 192, 92).
        let before = layout.paint(scroll: 0).displayList.commands
        let beforeRestore = try #require(
            before.lastIndex {
                if case .restore = $0 { return true }
                return false
            }
        )
        let beforeChrome = fills(in: Array(before[(beforeRestore + 1)...]))
        #expect(beforeChrome.count == 2)
        let trackBefore = beforeChrome[0]
        let thumbBefore = beforeChrome[1]
        #expect(trackBefore.rect == CGRect(x: 181, y: 4, width: 15, height: 92))
        // Dark scheme track is darker than light scheme track.
        #expect(trackBefore.color.x < 0.3)
        #expect(thumbBefore.radii != .zero)

        scroller.setScrollOffset(CGPoint(x: 0, y: 192))
        let after = layout.paint(scroll: 0).displayList.commands
        let afterRestore = try #require(
            after.lastIndex {
                if case .restore = $0 { return true }
                return false
            }
        )
        let afterChrome = fills(in: Array(after[(afterRestore + 1)...]))
        #expect(afterChrome.count == 2)
        // Track stays fixed in padding-box coordinates while thumb moves down.
        #expect(afterChrome[0].rect == trackBefore.rect)
        #expect(afterChrome[1].rect.minY > thumbBefore.rect.minY)
        #expect(abs(afterChrome[1].rect.maxY - (96 - Scrollbar.visualInset)) < 0.001)
    }

    @Test("overflow: hidden with scrollbar-gutter: stable reserves space without painting a bar")
    func hiddenStableReservesWithoutChrome() throws {
        let html = """
            <div id="box"><div id="tall"></div></div>
            """
        let css = """
            body { margin: 0 }
            #box { width: 200px; height: 100px; overflow: hidden; scrollbar-gutter: stable }
            #tall { height: 240px }
            """
        let (_, layout) = makeLayout(html, css: css, scrollbarStyle: .classic)
        let scroller = try box(id: "box", in: layout)

        #expect(scroller.scrollbarGutters == Edges(right: 15))
        #expect(
            Scrollbar.drawCommands(
                for: scroller,
                in: CGRect(x: 0, y: 0, width: 200, height: 100),
                style: .classic,
                scale: 1
            ).isEmpty
        )
    }

    @Test(
        "applies scrollbar-color thumb and track colors including currentcolor, light-dark, and system colors"
    )
    func scrollbarColorPainting() throws {
        let html = """
            <div id="custom-classic"><div class="wide-tall"></div></div>
            <div id="custom-overlay"><div class="tall"></div></div>
            <div id="transparent-track"><div class="tall"></div></div>
            <div id="parent-current"><div id="child-current"><div class="tall"></div></div></div>
            <div id="scheme-light"><div class="tall"></div></div>
            <div id="scheme-dark"><div class="tall"></div></div>
            <div id="system-light"><div class="tall"></div></div>
            <div id="system-dark"><div class="tall"></div></div>
            <div id="auto-override"><div class="tall"></div></div>
            """
        let css = """
            body { margin: 0 }
            #custom-classic, #custom-overlay, #transparent-track, #child-current,
            #scheme-light, #scheme-dark, #system-light, #system-dark, #auto-override {
              width: 200px;
              height: 100px;
              overflow-y: auto;
            }
            #custom-classic { overflow: auto; scrollbar-color: rgb(255, 0, 0) rgb(0, 0, 255); }
            #custom-overlay { scrollbar-color: rgb(0, 128, 0) rgb(255, 255, 0); }
            #transparent-track { scrollbar-color: rgb(200, 100, 50) transparent; }
            #parent-current { color: rgb(255, 0, 0); scrollbar-color: currentcolor rgb(10, 20, 30); }
            #child-current { color: rgb(0, 200, 0); }
            #scheme-light {
              color-scheme: light;
              scrollbar-color: light-dark(rgb(10, 20, 30), rgb(210, 220, 230)) light-dark(rgb(240, 240, 240), rgb(20, 20, 20));
            }
            #scheme-dark {
              color-scheme: dark;
              scrollbar-color: light-dark(rgb(10, 20, 30), rgb(210, 220, 230)) light-dark(rgb(240, 240, 240), rgb(20, 20, 20));
            }
            #system-light { color-scheme: light; scrollbar-color: CanvasText Canvas; }
            #system-dark { color-scheme: dark; scrollbar-color: CanvasText Canvas; }
            #auto-override { scrollbar-color: auto; }
            .wide-tall { width: 320px; height: 240px }
            .tall { height: 240px }
            """
        let (_, classic) = makeLayout(html, css: css, scrollbarStyle: .classic)
        let (_, overlay) = makeLayout(html, css: css, scrollbarStyle: .overlay)
        let port = CGRect(x: 0, y: 0, width: 200, height: 100)

        func approx(_ a: Color, _ b: Color) -> Bool {
            abs(a.x - b.x) < 0.01 && abs(a.y - b.y) < 0.01 && abs(a.z - b.z) < 0.01 && abs(a.w - b.w) < 0.01
        }

        // Classic mode paints both tracks, corner, and both thumbs with custom colors.
        let classicFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "custom-classic", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        #expect(classicFills.count == 5)
        let red = Color(1, 0, 0, 1)
        let blue = Color(0, 0, 1, 1)
        #expect(approx(classicFills[0].color, blue))
        #expect(approx(classicFills[1].color, blue))
        #expect(approx(classicFills[2].color, blue))
        #expect(approx(classicFills[3].color, red))
        #expect(approx(classicFills[4].color, red))

        // Overlay mode also respects explicit scrollbar-color for both track and thumb.
        let overlayFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "custom-overlay", in: overlay),
                in: port,
                style: .overlay,
                scale: 1,
                overlayVisible: true
            )
        )
        #expect(overlayFills.count == 2)
        #expect(approx(overlayFills[0].color, Color(1, 1, 0, 1)))
        #expect(approx(overlayFills[1].color, Color(0, 128.0 / 255.0, 0, 1)))

        // Transparent track omits track fill while still painting the thumb.
        let transparentFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "transparent-track", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        #expect(transparentFills.count == 1)
        #expect(approx(transparentFills[0].color, Color(200.0 / 255.0, 100.0 / 255.0, 50.0 / 255.0, 1)))

        // Inherited currentcolor resolves against the child's own color property.
        let inheritedFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "child-current", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        #expect(inheritedFills.count == 2)
        #expect(approx(inheritedFills[0].color, Color(10.0 / 255.0, 20.0 / 255.0, 30.0 / 255.0, 1)))
        #expect(approx(inheritedFills[1].color, Color(0, 200.0 / 255.0, 0, 1)))

        // light-dark() follows the element's used color-scheme.
        let lightFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "scheme-light", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        let darkFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "scheme-dark", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        #expect(approx(lightFills[0].color, Color(240.0 / 255.0, 240.0 / 255.0, 240.0 / 255.0, 1)))
        #expect(approx(lightFills[1].color, Color(10.0 / 255.0, 20.0 / 255.0, 30.0 / 255.0, 1)))
        #expect(approx(darkFills[0].color, Color(20.0 / 255.0, 20.0 / 255.0, 20.0 / 255.0, 1)))
        #expect(approx(darkFills[1].color, Color(210.0 / 255.0, 220.0 / 255.0, 230.0 / 255.0, 1)))

        // System colors resolve differently in light and dark color schemes.
        let sysLightFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "system-light", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        let sysDarkFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "system-dark", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        #expect(sysLightFills.count == 2)
        #expect(sysDarkFills.count == 2)
        #expect(sysLightFills[0].color.x > sysDarkFills[0].color.x)
        #expect(sysLightFills[1].color.x < sysDarkFills[1].color.x)

        // Explicit auto keeps default chrome colors.
        let autoFills = fills(
            in: Scrollbar.drawCommands(
                for: try box(id: "auto-override", in: classic),
                in: port,
                style: .classic,
                scale: 1
            )
        )
        #expect(autoFills.count == 2)
        #expect(approx(autoFills[0].color, Color(0.95, 0.95, 0.95, 0.85)))
        #expect(approx(autoFills[1].color, Color(0.45, 0.45, 0.45, 0.65)))
    }
}
