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
        #expect(try box(id: "overlay-scroll", in: overlay).scrollbarGutters == Edges(right: 15))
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
        #expect(classicGeom.verticalReservesSpace)
        #expect(classicGeom.verticalTrack == CGRect(x: 185, y: 0, width: 15, height: 100))
        #expect(classicGeom.verticalThumb != nil)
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
            <div id="rtl-stable"><div class="wide-tall"></div></div>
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
        // Child (320px) overflows inner port (200 - 15 = 185px) by 135px; RTL scroll origin starts at 135.
        #expect(rtlStable.scrolledContent(in: rtlStable.frame).minX == rtlStable.frame.minX + 15 - 135)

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
        rtlStable.setScrollOffset(CGPoint(x: -135, y: 0))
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
}
