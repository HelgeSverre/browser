import CoreGraphics
import DOM
import HTML
import Layout
import Testing

@Suite("Sequential keyboard navigation")
struct FocusTargetTests {
    @Test func positiveIndicesPrecedeTreeOrderWithoutSortingByPaintOrder() throws {
        let document = parse(
            """
            <a href="/natural" style="position:relative;z-index:9">Natural</a>
            <a tabindex="2" href="/second">Second</a>
            <a tabindex="0" href="/zero">Zero</a>
            <a tabindex=" +1 " href="/first">First</a>
            <a tabindex="2" href="/tie">Tie</a>
            <a tabindex="-1" href="/click">Pointer</a>
            <a tabindex="invalid" href="/invalid">Invalid</a>
            """)
        let result = render(document)
        #expect(
            result.focusTargets.map(\.href) == ["/first", "/second", "/tie", "/natural", "/zero", "/invalid"])
        #expect(result.focusTargets.map(\.tabIndex) == [1, 2, 2, nil, 0, nil])
        #expect(result.links.contains { $0.href == "/click" })
    }

    @Test func separateElementsWithOneDestinationStayDistinct() throws {
        let document = parse(
            """
            <a href="/same">The <b>first</b> link spans a few lines</a>
            <br><a href="/same">Two</a>
            """)
        let elements = document.descendants.filter { $0.tag == "a" }
        let engine = LayoutEngine(
            document, css: "body { margin:0; font:16px/20px monospace; }",
            viewport: CGSize(width: 94, height: 45), images: [:], fonts: [:])
        let initial = engine.paint(scroll: 0)
        let narrow = initial.focusTargets
        #expect(initial.links.map(\.rect) == narrow.flatMap(\.rects))
        #expect(initial.links.allSatisfy { $0.href == "/same" })
        #expect(narrow.map(\.id) == elements.map(ObjectIdentifier.init))
        let first = try #require(narrow.first)
        #expect(first.rects.count > 1)
        #expect(Set(first.rects.map(\.minY)).count == first.rects.count)
        #expect(first.rects.allSatisfy { !$0.isEmpty })
        let scrolled = engine.paint(scroll: 25).focusTargets
        #expect(scrolled.map(\.id) == narrow.map(\.id))
        #expect(scrolled.first?.rects == first.rects.map { $0.offsetBy(dx: 0, dy: -25) })
        engine.resize(to: CGSize(width: 580, height: 90))
        let wide = engine.paint(scroll: 0).focusTargets
        #expect(wide.map(\.id) == narrow.map(\.id))
        #expect(wide.first?.rects.count == 1)
    }

    @Test func nestedTranslationsMoveLocalPaintAndUnsnappedFocusTogether() {
        let document = parse("<div><a href='/go'></a></div>")
        let result = LayoutEngine.render(document, css: """
            body { margin: 0 }
            div { position: relative; left: 2.25px; top: 4.25px; overflow: hidden;
                  width: 11px; height: 8px; translate: 10% }
            a { display: block; height: 6px; translate: 0 .375px; background: red }
            """, viewport: CGSize(width: 30, height: 20), scroll: 1)

        let target = CGRect(x: 3.35, y: 3.625, width: 11, height: 6)
        #expect(result.focusTargets.first?.rects == [target])
        #expect(result.links.first?.rect == target)
        // Local box edges snap to pixels before ancestor and child translations.
        let commands = result.displayList.commands
        #expect(commands.contains {
            if case .clip(let rect, _) = $0 { return rect == CGRect(x: 3.1, y: 3, width: 11, height: 8) }
            return false
        })
        #expect(commands.contains {
            if case .fill(let rect, _, _) = $0 { return rect == CGRect(x: 3.1, y: 3.375, width: 11, height: 6) }
            return false
        })
    }

    @Test func omitsUnavailableTargetsButRetainsFocusableTransparentContent() {
        let result = render(
            parse(
                """
                <a>Plain</a><a hidden href="/hidden">Hidden</a>
                <a style="display:none" href="/absent">Absent</a>
                <a style="visibility:hidden" href="/invisible">Invisible</a>
                <div inert><a href="/inert">Inert</a><button>Unusable</button></div>
                <button disabled tabindex="3">Disabled</button>
                <input type=hidden tabindex=0>
                <details><a href="/closed">Closed</a></details>
                <a style="opacity:0" href="/transparent">Transparent</a>
                <a href="">Same page</a>
                """))
        #expect(result.focusTargets.map(\.href) == ["/transparent", ""])
        #expect(result.links.map(\.href) == ["/transparent", ""])
    }

    @Test func includesExplicitStopsAndEnabledControls() {
        let document = parse(
            """
            <span id=x tabindex=0>Focusable text</span>
            <button id=y>Submit</button>
            <div id=z tabindex="2" style="height:40px">Section</div>
            <fieldset disabled><legend><button id=w>Legend</button></legend>
            <button>Blocked</button></fieldset>
            """)
        let expected = ["z", "x", "y", "w"].compactMap { id in
            document.descendants.first { $0["id"] == id }.map(ObjectIdentifier.init)
        }
        #expect(render(document).focusTargets.map(\.id) == expected)
    }

    @Test func offscreenAndFixedRectsShareTheViewportCoordinateSystem() throws {
        let document = parse(
            """
            <a href="/fixed" style="position:fixed;display:block;top:7px;left:5px;width:80px;height:20px">Fixed</a>
            <div style="height:410px"></div><a href="/below">Offscreen</a>
            """)
        let engine = LayoutEngine(
            document, css: "body { margin:0 }", viewport: CGSize(width: 240, height: 90),
            images: [:], fonts: [:])
        let first = engine.paint(scroll: 0).focusTargets
        let second = engine.paint(scroll: 300).focusTargets
        #expect(first.first?.rects == second.first?.rects)
        #expect(first.first?.rects.first?.minY == 7)
        let below = try #require(first.last?.rects.first)
        #expect(below.minY > 400)
        #expect(second.last?.rects.first?.minY == below.minY - 300)
    }

    private func parse(_ body: String) -> Node {
        HTMLParser.parse("<!doctype html><body>" + body + "</body>")
    }

    private func render(_ document: Node) -> LayoutResult {
        LayoutEngine.render(document, css: "", viewport: CGSize(width: 480, height: 250))
    }
}
