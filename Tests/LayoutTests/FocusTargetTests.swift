import CoreGraphics
import DOM
import Graphics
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
            """
        )
        let result = render(document)
        #expect(
            result.focusTargets.map(\.href) == ["/first", "/second", "/tie", "/natural", "/zero", "/invalid"]
        )
        #expect(result.focusTargets.map(\.tabIndex) == [1, 2, 2, nil, 0, nil])
        #expect(result.links.contains { $0.href == "/click" })
    }

    @Test func separateElementsWithOneDestinationStayDistinct() throws {
        let document = parse(
            """
            <a href="/same">The <b>first</b> link spans a few lines</a>
            <br><a href="/same">Two</a>
            """
        )
        let elements = document.descendants.filter { $0.tag == "a" }
        let engine = LayoutEngine(
            document,
            css: "body { margin:0; font:16px/20px monospace; }",
            viewport: CGSize(width: 94, height: 45),
            images: [:],
            fonts: [:]
        )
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

    @Test(arguments: ["static", "relative"])
    func nestedOverflowRemainsInteractiveWhenBothParentsScrollOutOfView(_ position: String) throws {
        let document = parse("<section><article><a href='/a'>link</a></article></section>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0; height:300px }
                section, article { height:10px; position:\(position) }
                a { display:block; height:200px; background:red }
                """,
            viewport: CGSize(width: 40, height: 40),
            images: [:],
            fonts: [:]
        )
        let link = try #require(engine.paint(scroll: 0).links.first)
        let scrolled = engine.paint(scroll: 100)
        #expect(scrolled.hitRegions.last?.nodeID == link.nodeID)
        #expect(scrolled.hitRegions.last?.rect.height == 40)
    }

    @Test func viewportReceivesWheelAndFocusWhenBodyOverflowPropagates() throws {
        let document = parse("<a href='/go'>go</a>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0; height:0; overflow:auto }
                a { display:block; height:20px; position:absolute; top:140px }
                """,
            viewport: CGSize(width: 100, height: 100),
            images: [:],
            fonts: [:]
        )
        let initial = engine.paint(scroll: 0)
        let link = try #require(initial.focusTargets.first)
        #expect(initial.contentHeight == 160)
        #expect(engine.scroll(at: link.id, by: CGVector(dx: 0, dy: 12)).dy == 12)
        #expect(engine.reveal(link.id, rect: link.bounds) == link.bounds)
        #expect(engine.paint(scroll: 60).focusTargets.first?.bounds.minY == 80)
    }

    @Test func wheelClipsAndMovesOnlyScrollableContents() throws {
        let document = parse("<div><a href='/a'>one</a><a href='/b'>two</a><i></i></div>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                div { height:20vh; overflow:visible; overflow-y:auto; border:2px solid }
                a { display:block; height:25px }
                i { position:fixed; top:4px; width:5px; height:5px }
                """,
            viewport: CGSize(width: 100, height: 100),
            images: [:],
            fonts: [:]
        )
        let initial = engine.paint(scroll: 0)
        let first = try #require(initial.focusTargets.first)
        let last = try #require(initial.focusTargets.last)
        let fixed = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "i" }))
        #expect(initial.hitRegions.first { $0.nodeID == first.id }?.rect.height == 20)
        #expect(!initial.hitRegions.contains { $0.nodeID == last.id })
        #expect(last.rects.first?.minY == 27)
        #expect(initial.frames[fixed]?.minY == 4)
        let point = CGPoint(x: 12, y: 10)
        let top = try #require(engine.textPosition(at: point, scroll: 0))
        #expect(engine.scroll(at: first.id, by: CGVector(dx: 0, dy: 40)) == .zero)
        let after = engine.paint(scroll: 0)
        #expect(after.frames[fixed] == initial.frames[fixed])
        #expect(after.focusTargets.last?.rects.first?.minY == -3)
        #expect(after.hitRegions.first { $0.nodeID == last.id }?.rect.height == 20)
        #expect(!after.hitRegions.contains { $0.nodeID == first.id })
        let bottom = try #require(engine.textPosition(at: point, scroll: 0))
        #expect(bottom > top)
        #expect(engine.scroll(at: last.id, by: CGVector(dx: 0, dy: 1)).dy == 1)
        #expect(engine.clientBoxes(scroll: 0)[last.id]?.rects == after.focusTargets.last?.rects)
        engine.resize(to: CGSize(width: 100, height: 200))
        #expect(engine.paint(scroll: 0).focusTargets.last?.bounds.minY == 17)
        engine.resize(to: CGSize(width: 100, height: 100))
        #expect(engine.paint(scroll: 0).focusTargets.last?.bounds.minY == 17)
    }

    @Test(arguments: ["overflow-x:auto", "overflow:auto hidden"])
    func paddedLineScrollsToBothEdges(_ overflow: String) throws {
        let document = parse("<pre>abcdefghi<a href='/end'>j</a></pre>")
        let engine = LayoutEngine(
            document,
            css: """
                body, pre { margin:0 }
                pre { width:50vw; padding:8px; font:20px/24px Courier; text-overflow:ellipsis; \(overflow) }
                """,
            viewport: CGSize(width: 192, height: 60),
            images: [:],
            fonts: [:]
        )
        let initial = engine.paint(scroll: 0)
        func paintedText(_ result: LayoutResult) -> String {
            func text(_ command: DrawCommand) -> String {
                switch command {
                case .text(let value, _, _, _, _): value
                case .group(_, _, let children): children.map(text).joined()
                default: ""
                }
            }
            return result.displayList.commands.map(text).joined()
        }
        #expect(paintedText(initial) == "abcdef…")
        let all = try #require(engine.selectAllText())
        #expect(engine.selectedText(in: all) == "abcdefghij")
        let link = try #require(initial.focusTargets.first)
        let pre = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "pre" }))
        #expect(engine.clientBoxes(scroll: 0)[pre]?.size.width == 112)
        #expect(!initial.hitRegions.contains { $0.nodeID == link.id })
        let point = CGPoint(x: 16, y: 18)
        let start = try #require(engine.textPosition(at: point, scroll: 0))
        let revealed = engine.reveal(link.id, rect: link.bounds)
        let fraction = link.bounds.maxX - link.bounds.maxX.rounded()
        #expect(revealed.maxX == 112 + fraction)
        #expect(engine.paint(scroll: 0).focusTargets.first?.bounds == revealed)
        #expect(engine.clientBoxes(scroll: 0)[link.id]?.rects == [revealed])
        #expect(try #require(engine.textPosition(at: point, scroll: 0)) > start)
        let right = CGVector(dx: 100, dy: 0)
        let left = CGVector(dx: -100, dy: 0)
        for width in [96, 72] {
            engine.resize(to: CGSize(width: width * 2, height: 60))
            _ = engine.paint(scroll: 0)
            #expect(engine.scroll(at: pre, by: right) == .zero)
            let end = engine.paint(scroll: 0)
            #expect(paintedText(end) == "abcdefghij")
            let target = try #require(end.focusTargets.first)
            #expect(target.bounds.maxX == CGFloat(width + 8) + fraction)
            #expect(end.hitRegions.contains { $0.nodeID == link.id && $0.rect.maxX == target.bounds.maxX })
            #expect(engine.scroll(at: pre, by: right) == right)
        }
        engine.resize(to: CGSize(width: 192, height: 60))
        #expect(engine.paint(scroll: 0).focusTargets.first?.bounds.maxX == 104 + fraction)
        #expect(engine.scroll(at: pre, by: left) == .zero)
        #expect(engine.scroll(at: pre, by: left) == left)
        #expect(paintedText(engine.paint(scroll: 0)) == paintedText(initial))
        #expect(engine.paint(scroll: 0).focusTargets.first?.bounds == link.bounds)
    }

    @Test(arguments: [1.0, 2.0])
    func fractionalWheelMotionAccumulatesBeforeMovingClippedTargets(scale: Double) throws {
        let document = parse("<section><a href='/next'></a></section>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                section { width:60px; overflow:auto }
                a { display:block; margin-left:50.375px; width:20px; height:12px; background:red }
                """,
            viewport: CGSize(width: 100, height: 50),
            images: [:],
            fonts: [:],
            scale: scale
        )
        let target = try #require(engine.paint(scroll: 0).focusTargets.first)
        let small = CGVector(dx: 0.25 / scale, dy: 0)
        #expect(engine.scroll(at: target.id, by: small) == .zero)
        #expect(engine.paint(scroll: 0).frames[target.id] == target.bounds)
        #expect(engine.scroll(at: target.id, by: small) == .zero)
        #expect(engine.paint(scroll: 0).frames[target.id] == target.bounds.offsetBy(dx: -1 / scale, dy: 0))
        let large = CGVector(dx: 80, dy: 0)
        #expect(engine.scroll(at: target.id, by: large) == .zero)
        let end = engine.paint(scroll: 0)
        let moved = target.bounds.offsetBy(dx: scale == 1 ? -10 : -10.5, dy: 0)
        #expect(end.frames[target.id] == moved)
        #expect(engine.clientBoxes(scroll: 0)[target.id]?.rects == [moved])
        let clip = CGRect(x: 0, y: 0, width: 60, height: 12)
        #expect(end.hitRegions.last { $0.nodeID == target.id }?.rect == moved.intersection(clip))
        #expect(
            end.displayList.commands.contains {
                if case .clip(let rect, _) = $0 { return rect == clip }
                return false
            }
        )
        #expect(
            end.displayList.commands.contains {
                if case .fill(let rect, _, _) = $0 {
                    return rect == CGRect(x: 40, y: 0, width: 20, height: 12)
                }
                return false
            }
        )
        #expect(engine.scroll(at: target.id, by: large) == large)
    }

    @Test func diagonalWheelChainsEachAxisSeparately() throws {
        let document = parse("<section><div><a href='/go'></a></div></section>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                section { overflow:auto; width:60px; padding:4px }
                div { overflow:hidden auto; width:80px; height:20px }
                a { display:block; margin-left:110px; width:10px; height:40px }
                """,
            viewport: CGSize(width: 160, height: 80),
            images: [:],
            fonts: [:]
        )
        let initial = engine.paint(scroll: 0)
        let link = try #require(initial.focusTargets.first)
        let inner = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "div" }))
        let wheel = CGVector(dx: 30, dy: 8)
        #expect(engine.scroll(at: inner, by: wheel) == .zero)
        let moved = engine.paint(scroll: 0)
        #expect(moved.frames[inner]?.minX == -16)
        let target = try #require(moved.focusTargets.first)
        #expect(target.bounds == link.bounds.offsetBy(dx: -20, dy: -8))
        #expect(engine.scroll(at: inner, by: CGVector(dx: 1, dy: 0)).dx == 1)
        #expect(engine.reveal(link.id, rect: target.bounds).maxX == 64)
    }

    @Test(
        "Overscroll behavior keeps the rest of a wheel movement from the outer scroll containers",
        arguments: [
            ("auto", CGVector(dx: 30, dy: 30)), ("contain", .zero), ("none", .zero),
            ("none auto", CGVector(dx: 0, dy: 30)), ("auto contain", CGVector(dx: 30, dy: 0)),
        ]
    )
    func overscroll(value: String, rest: CGVector) throws {
        let document = parse("<section><div><i></i></div></section>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 } div { width:60px; height:60px } i { display:block; width:40px; height:40px }
                section { overflow:auto; width:40px; height:40px; overscroll-behavior:\(value) }
                """,
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fonts: [:]
        )
        let target = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "i" }))
        let wheel = CGVector(dx: 30, dy: 30)
        _ = engine.paint(scroll: 0)
        // The first movement stops at the end of the contents.
        #expect(engine.scroll(at: target, by: CGVector(dx: 60, dy: 60)) == .zero)
        _ = engine.paint(scroll: 0)
        #expect(engine.scroll(at: target, by: wheel) == rest)
    }

    @Test("Overscroll behavior applies to a scroll container without overflow")
    func overscrollWithoutOverflow() throws {
        let document = parse("<section><i></i></section>")
        let engine = LayoutEngine(
            document,
            css: "section { overflow:auto; overscroll-behavior:contain } i { display:block; height:40px }",
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fonts: [:]
        )
        let result = engine.paint(scroll: 0)
        let target = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "i" }))
        #expect(engine.scroll(at: target, by: CGVector(dx: 0, dy: 30)) == .zero)
        #expect(result.hitRegions.last { $0.contains(CGPoint(x: 20, y: 20)) }?.hasWheelTarget == true)
    }

    @Test(arguments: [("hidden", 20.0), ("clip", 0.0), ("scroll", 20.0)])
    func wheelChainingAndFocusRespectOverflow(_ overflow: String, _ movement: Double) throws {
        let document = parse("<section><div><i></i><a href='/go'></a></div><b></b></section>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                section { overflow:auto; height:40px }
                div { overflow:\(overflow); height:20px }
                i, b { display:block; height:30px }
                a { display:block; height:10px }
                """,
            viewport: CGSize(width: 100, height: 100),
            images: [:],
            fonts: [:]
        )
        let initial = engine.paint(scroll: 0)
        let link = try #require(initial.focusTargets.first)
        let child = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "i" }))
        let outer = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "div" }))
        let revealed = engine.reveal(link.id, rect: link.bounds)
        #expect(Double(revealed.minY) == 30 - movement)
        #expect(engine.scroll(at: child, by: CGVector(dx: 0, dy: 12)) == .zero)
        let shifted = engine.paint(scroll: 0)
        #expect(shifted.frames[outer]?.minY == -10)
        #expect(engine.scroll(at: child, by: CGVector(dx: 0, dy: 2)).dy == 2)
        #expect(engine.scroll(at: child, by: CGVector(dx: 0, dy: -8)) == .zero)
        let reversed = engine.paint(scroll: 0)
        #expect(reversed.frames[outer]?.minY == (overflow == "scroll" ? -10 : -2))
    }

    @Test(arguments: [
        ("translate:10%", "translate:0 .375px"),
        ("transform:translateX(10%)", "transform:translate(0,6.25%)"),
        (
            "transform:translate3d(10%,0,0)",
            "translate:0 1px; transform:scale(1) translateY(-.625px) rotate(0)"
        ),
    ])
    func nestedTranslationsMoveLocalPaintAndUnsnappedFocusTogether(outer: String, inner: String) {
        let document = parse("<div><a href='/go'></a></div>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin: 0 }
                div { position: relative; left: 2.25px; top: 4.25px; overflow: hidden;
                      width: 11px; height: 8px; \(outer) }
                a { display: block; height: 6px; \(inner); background: red }
                """,
            viewport: CGSize(width: 30, height: 20),
            images: [:],
            fonts: [:]
        )

        let offscreen = engine.paint(scroll: 30)
        #expect(offscreen.hitRegions.allSatisfy { $0.linkHref == nil })
        let result = engine.paint(scroll: 1)
        let target = CGRect(x: 3.35, y: 3.625, width: 11, height: 6)
        #expect(result.focusTargets.first?.rects == [target])
        #expect(result.links.first?.rect == target)
        #expect(result.hitRegions.last { $0.contains(CGPoint(x: 6, y: 6)) }?.linkHref == "/go")
        #expect(engine.paint(scroll: 30).focusTargets == offscreen.focusTargets)
        // Local box edges snap to pixels before ancestor and child translations.
        let commands = result.displayList.commands
        #expect(
            commands.contains {
                if case .clip(let rect, _) = $0 { return rect == CGRect(x: 3.1, y: 3, width: 11, height: 8) }
                return false
            }
        )
        #expect(
            commands.contains {
                if case .fill(let rect, _, _) = $0 {
                    return rect == CGRect(x: 3.1, y: 3.375, width: 11, height: 6)
                }
                return false
            }
        )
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
                <dialog><a href="/prompt">Prompt</a></dialog>
                <dialog open><a href="/answer">Answer</a></dialog>
                <a style="opacity:0" href="/transparent">Transparent</a>
                <a href="">Same page</a>
                """
            )
        )
        #expect(result.focusTargets.map(\.href) == ["/answer", "/transparent", ""])
        // Open dialogs are positioned by UA styles and paint after in-flow siblings.
        #expect(result.links.map(\.href) == ["/transparent", "", "/answer"])
    }

    @Test func includesExplicitStopsAndEnabledControls() {
        let document = parse(
            """
            <span id=x tabindex=0>Focusable text</span>
            <button id=y>Submit</button>
            <iframe id=f></iframe>
            <div id=z tabindex="2" style="height:40px">Section</div>
            <fieldset disabled><legend><button id=w>Legend</button></legend>
            <button>Blocked</button></fieldset>
            """
        )
        let expected = ["z", "x", "y", "f", "w"].compactMap { id in
            document.descendants.first { $0["id"] == id }.map(ObjectIdentifier.init)
        }
        #expect(render(document).focusTargets.map(\.id) == expected)
    }

    @Test(arguments: [(20, "auto", 32), (64, "auto", 76), (20, "5px", 5)])
    func offscreenAndFixedRectsShareTheViewportCoordinateSystem(offset: Int, left: String, x: Int) throws {
        let document = parse(
            """
            <section style="margin-left:\(offset)px;height:410px"><div style="padding-left:12px">
                <a href="/fixed" style="position:fixed;display:block;top:7px;left:\(left);width:80px;height:20px">Fixed</a>
            </div></section>
            <a href="/below">Offscreen</a>
            """
        )
        let engine = LayoutEngine(
            document,
            css: "body { margin:0 }",
            viewport: CGSize(width: 240, height: 90),
            images: [:],
            fonts: [:]
        )
        let first = engine.paint(scroll: 0)
        let second = engine.paint(scroll: 300)
        let fixed = try #require(first.focusTargets.first?.id)
        let rect = CGRect(x: x, y: 7, width: 80, height: 20)
        for (scroll, result) in [(0.0, first), (300.0, second)] {
            #expect(result.focusTargets.first?.rects == [rect])
            #expect(result.frames[fixed] == rect)
            #expect(engine.clientBoxes(scroll: scroll)[fixed]?.rects == [rect])
            let point = CGPoint(x: rect.maxX - 1, y: rect.midY)
            #expect(result.hitRegions.last { $0.contains(point) }?.linkHref == "/fixed")
        }
        let below = try #require(first.focusTargets.last?.rects.first)
        #expect(below.minY > 400)
        #expect(second.focusTargets.last?.rects.first?.minY == below.minY - 300)
    }

    @Test func hitRegionsUseTheDeepestVisibleElementAndActionableAncestors() throws {
        let document = parse(
            """
            <a id=link href="/next"><span id=descendant>Several words that wrap onto later lines</span></a>
            <span id=programmatic tabindex=-1>Programmatic target</span>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0; font:16px/20px monospace }",
            viewport: CGSize(width: 80, height: 120)
        )
        let link = try #require(document.descendants.first { $0["id"] == "link" })
        let descendant = try #require(document.descendants.first { $0["id"] == "descendant" })
        let programmatic = try #require(document.descendants.first { $0["id"] == "programmatic" })
        let wrapped = result.hitRegions.filter { $0.nodeID == ObjectIdentifier(descendant) }

        #expect(wrapped.count > 1)
        #expect(wrapped.allSatisfy { $0.linkHref == "/next" })
        #expect(wrapped.allSatisfy { $0.cursor == "pointer" })
        #expect(result.focusTargets.map(\.id) == [ObjectIdentifier(link)])
        #expect(
            result.programmaticFocusTargets.map(\.id) == [
                ObjectIdentifier(link), ObjectIdentifier(programmatic),
            ]
        )
        let point = CGPoint(x: wrapped[0].rect.midX, y: wrapped[0].rect.midY)
        #expect(
            result.hitRegions.last(where: { $0.rect.contains(point) })?.nodeID == ObjectIdentifier(descendant)
        )
    }

    @Test(
        "Paint and pointer order agree for overlapping siblings",
        arguments: [
            ("absolute", "relative", true),
            ("absolute; z-index:0", "relative", true),
            ("absolute; z-index:2", "relative; z-index:1", false),
            ("absolute", "static; z-index:5", false),
            ("absolute; z-index:-1", "static", true),
        ]
    )
    func positionedSiblings(back: String, front: String, laterOnTop: Bool) throws {
        let document = parse(
            """
            <div style="position:\(back);background:red"></div>
            <div style="position:\(front);background:blue"></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } div { width:30px; height:30px }",
            viewport: CGSize(width: 60, height: 50)
        )
        let point = CGPoint(x: 10, y: 10)
        let layers = document.descendants.filter { $0.tag == "div" }
        let top = result.hitRegions.last { $0.rect.contains(point) }
        #expect(top?.nodeID == ObjectIdentifier(layers[laterOnTop ? 1 : 0]))
        let fills = result.displayList.commands.compactMap { command -> Bool? in
            guard case .fill(let rect, let color, _) = command, rect.contains(point) else { return nil }
            return color.z > color.x
        }
        #expect(fills.last == laterOnTop)
    }

    @Test(
        "A negative level paints right above the background of its stacking context",
        arguments: [
            // The background of the parent covers the child unless the parent is the stacking context.
            ("position:relative", false), ("position:relative; z-index:0", true), ("opacity:0.9", true),
            ("isolation:isolate", true), ("will-change:transform", true), ("contain:paint", true),
        ]
    )
    func negativeLevels(parent: String, childOnTop: Bool) throws {
        let document = parse("<section><div></div><p></p></section>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 } section { height:40px; background:red; \(parent) }
                div { position:absolute; z-index:-1; top:0; width:40px; height:40px; background:blue }
                p { margin:0; height:10px; background:lime }
                """,
            viewport: CGSize(width: 60, height: 50)
        )
        func top(_ y: Double) -> String? {
            let id = result.hitRegions.last { $0.contains(CGPoint(x: 10, y: y)) }?.nodeID
            return document.descendants.first { ObjectIdentifier($0) == id }?.tag
        }
        func paint(_ commands: [DrawCommand]) -> [Color] {
            commands.flatMap { command -> [Color] in
                switch command {
                case .fill(let rect, let color, _) where rect.contains(CGPoint(x: 10, y: 20)): [color]
                case .group(_, _, let children): paint(children)
                default: []
                }
            }
        }
        #expect(top(20) == (childOnTop ? "div" : "section"))
        #expect(top(5) == "p")
        let color = try #require(paint(result.displayList.commands).last)
        #expect(color == (childOnTop ? Color(0, 0, 1, 1) : Color(1, 0, 0, 1)))
    }

    @Test(
        "An inline stacking context paints and receives hits at its own level",
        arguments: [
            // The child covers the text after its stacking context, but not the text in it.
            ("z-index:0", "z-index:-1", "b", "i"), ("z-index:0", "z-index:1", "i", "i"),
            // Without a stacking context the child is behind all text and the background of the block.
            ("", "z-index:-1", "b", "p"), ("z-index:-1", "display:none", "p", "p"),
        ]
    )
    func inlineLevels(span: String, child: String, onSpan: String, onTail: String) {
        let document = parse("<p><b>mmmm<i></i></b>mmmmmmmm</p>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 } p { margin:0; font:10px/20px serif; background:red }
                b { position:relative; \(span) }
                i { position:absolute; left:0; top:0; width:200px; height:20px; background:blue; \(child) }
                """,
            viewport: CGSize(width: 200, height: 40)
        )
        func top(_ x: Double) -> String? {
            let id = result.hitRegions.last { $0.contains(CGPoint(x: x, y: 10)) }?.nodeID
            return document.descendants.first { ObjectIdentifier($0) == id }?.tag
        }
        #expect(top(5) == onSpan)
        #expect(top(60) == onTail)
        let text = result.displayList.commands.compactMap { command -> String? in
            switch command {
            case .text(let text, _, _, _, _): text
            case .fill(_, let color, _) where color == Color(0, 0, 1, 1): "child"
            case .fill(_, let color, _) where color == Color(1, 0, 0, 1): "block"
            default: nil
            }
        }
        #expect(text.last == (onSpan == "i" ? "child" : onTail == "i" ? "mmmm" : "mmmmmmmm"), "\(text)")
    }

    @Test(
        "Properties that create a stacking context hold the levels of their descendants",
        arguments: [
            ("", false), ("will-change:top", false), ("contain:size; width:20px; height:20px", false),
            ("will-change:transform", true), ("will-change:opacity", true), ("contain:paint", true),
            ("mask-image:none, none", false), ("clip-path:circle(50%)", true),
            ("mask-image:linear-gradient(black, black)", true),
            ("mix-blend-mode:multiply", true), ("view-transition-name:a", true),
        ]
    )
    func stackingContexts(style: String, holdsLevels: Bool) {
        let document = parse("<section><div></div></section><p></p>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 } section { height:20px; \(style) }
                div { position:relative; z-index:5; height:20px }
                p { position:relative; z-index:1; margin:-20px 0 0; height:20px }
                """,
            viewport: CGSize(width: 40, height: 40)
        )
        let id = result.hitRegions.last { $0.contains(CGPoint(x: 10, y: 10)) }?.nodeID
        let top = document.descendants.first { ObjectIdentifier($0) == id }
        #expect(top?.tag == (holdsLevels ? "p" : "div"))
    }

    @Test("Inline content paints above a float, which covers in-flow block backgrounds")
    func floatStacking() throws {
        let document = parse("<div><span></span></div><section></section><aside></aside>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                div, span, section, aside { height:8px }
                span { display:inline-block; vertical-align:top; width:8px; background:red }
                section { float:left; width:16px; margin-top:-8px; background:lime }
                aside { margin-top:-8px; background:blue }
                """,
            viewport: CGSize(width: 24, height: 20)
        )
        for (x, tag, channel) in [(4, "span", 0), (12, "section", 1), (20, "aside", 2)] {
            let point = CGPoint(x: x, y: 4)
            let top = result.hitRegions.last { $0.rect.contains(point) }
            let target = try #require(document.descendants.first { $0.tag == tag })
            #expect(top?.nodeID == ObjectIdentifier(target))
            let fills = result.displayList.commands.compactMap { command -> Float? in
                guard case .fill(let rect, let color, _) = command, rect.contains(point) else { return nil }
                return color[channel]
            }
            #expect(fills.last == 1)
        }
    }

    @Test func generatedBoxesTakeHitsForTheirElementWithTheirOwnStyle() throws {
        let document = parse("<section><p id=text>Text</p><a id=link href='/next'></a></section>")
        let result = LayoutEngine.render(
            document,
            css: """
                body, p { margin:0 } section { position:relative; width:80px; height:60px }
                #text { width:80px; height:60px }
                #link::before, #link::after { content:""; position:absolute; left:0; width:80px; height:20px }
                #link::before { top:0; cursor:help }
                #link::after { top:20px; pointer-events:none }
                """,
            viewport: CGSize(width: 120, height: 100)
        )
        let text = try #require(document.descendants.first { $0["id"] == "text" })
        let link = try #require(document.descendants.first { $0["id"] == "link" })
        func hit(y: Double) -> HitRegion? {
            result.hitRegions.last { $0.contains(CGPoint(x: 70, y: y)) }
        }
        #expect(hit(y: 10)?.nodeID == ObjectIdentifier(link))
        #expect(hit(y: 10)?.linkHref == "/next" && hit(y: 10)?.cursor == "help")
        #expect(hit(y: 30)?.nodeID == ObjectIdentifier(text))
    }

    @Test func hitRegionsRespectPointerEventsInertnessVisibilityAndClipping() throws {
        let document = parse(
            """
            <div style="pointer-events:none"><span id=skipped>Skipped</span><span id=restored style="pointer-events:auto; cursor:crosshair">Restored</span></div>
            <button id=disabled disabled>Disabled</button>
            <div inert><span id=inert>Inert</span></div>
            <span id=hidden style="visibility:hidden">Hidden</span>
            <div style="position:relative; overflow:hidden; width:20px; height:10px"><span id=clipped style="position:absolute; top:20px">Clipped</span></div>
            <div style="overflow:hidden;width:15px;height:10px;border-top-left-radius:8px"><span id=fragment>Overflow</span></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0; font:16px/20px monospace }",
            viewport: CGSize(width: 180, height: 120)
        )
        func id(_ value: String) throws -> ObjectIdentifier {
            ObjectIdentifier(try #require(document.descendants.first { $0["id"] == value }))
        }
        let restored = try id("restored")
        let disabled = try id("disabled")
        let skipped = try id("skipped")
        let inert = try id("inert")
        let hidden = try id("hidden")
        let clipped = try id("clipped")
        let fragment = try id("fragment")

        #expect(result.hitRegions.contains { $0.nodeID == restored && $0.cursor == "crosshair" })
        #expect(result.hitRegions.contains { $0.nodeID == disabled && $0.focusID == nil })
        #expect(!result.hitRegions.contains { $0.nodeID == skipped })
        #expect(!result.hitRegions.contains { $0.nodeID == inert })
        #expect(!result.hitRegions.contains { $0.nodeID == hidden })
        #expect(!result.hitRegions.contains { $0.nodeID == clipped })
        let region = try #require(result.hitRegions.first { $0.nodeID == fragment })
        let bounds = region.rect
        #expect(bounds.width <= 15 && bounds.height <= 10)
        #expect(!region.contains(CGPoint(x: bounds.minX + 1, y: bounds.minY + 1)))
        #expect(region.contains(CGPoint(x: bounds.maxX - 1, y: bounds.minY + 1)))
        #expect(!result.programmaticFocusTargets.map(\.id).contains(disabled))
    }

    @Test func insetClippingMatchesHitsWithoutChangingPositionedGeometry() throws {
        let document = parse("<section><div></div></section><aside><span></span></aside>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                section { position:relative; left:10px; top:4px; translate:2px 1px;
                          width:40px; height:24px; clip-path:inset(0 25% 0 10%) }
                section div { position:absolute; left:-8px; top:3px; width:60px; height:14px }
                aside { position:absolute; left:60px; top:0; width:20px; height:20px;
                        clip-path:inset(25% 80% 25% 75%) }
                aside span { position:fixed; left:62px; top:4px; width:30px; height:12px }
                """,
            viewport: CGSize(width: 100, height: 40)
        )
        let child = try #require(document.descendants.first { $0.tag == "div" })
        let fixed = try #require(document.descendants.first { $0.tag == "span" })
        let childID = ObjectIdentifier(child)
        let fixedID = ObjectIdentifier(fixed)
        #expect(result.frames[childID] == CGRect(x: 4, y: 8, width: 60, height: 14))
        #expect(result.frames[fixedID] == CGRect(x: 62, y: 4, width: 30, height: 12))

        let hit = try #require(result.hitRegions.last { $0.nodeID == childID })
        #expect(hit.rect == CGRect(x: 16, y: 8, width: 26, height: 14))
        for (x, inside) in [(15.5, false), (16.5, true), (41.5, true), (42.5, false)] {
            #expect(hit.contains(CGPoint(x: x, y: 12)) == inside)
        }
        #expect(!result.hitRegions.contains { $0.nodeID == fixedID })
    }

    @Test func scrollReuseMatchesFreshPaintAcrossIndexedBandsAndLiveTextInput() throws {
        var rows = ""
        for i in 0..<40 {
            let extra =
                i == 2
                ? " class=outlined"
                : i == 10
                    ? " class=lifted"
                    : ""
            rows += "<div\(extra)><a href=\"/item-\(i)\" tabindex=\"\(i == 25 ? 1 : 0)\">Item \(i)</a></div>"
        }
        let html = "<input id=field type=text value=hello>\(rows)"
        let css = """
            body { margin:0; font:16px/20px monospace }
            input { display:block; height:24px; width:120px }
            div { height:60px }
            .outlined { outline:2px solid blue }
            .lifted { margin-top:-20px }
            a { display:block; height:24px; width:80px }
            """
        let viewport = CGSize(width: 240, height: 200)
        let document = parse(html)
        let engine = LayoutEngine(document, css: css, viewport: viewport, images: [:], fonts: [:])

        // First paint collects ScrollGeometry (including child band tables and cached interactions).
        _ = engine.paint(scroll: 0)

        // Mutate live focus and text selection without changing selectorRevision.
        let field = try #require(document.descendants.first { $0["id"] == "field" })
        field.userActionState.insert(.focus)
        field.setTextSelection(start: 1, end: 4)

        for offset in [0.0, 480.0, 1200.0, 1800.0] {
            let reused = engine.paint(scroll: offset)
            let fresh = LayoutEngine(document, css: css, viewport: viewport, images: [:], fonts: [:])
                .paint(scroll: offset)
            #expect(reused.links == fresh.links)
            #expect(reused.focusTargets == fresh.focusTargets)
            #expect(reused.programmaticFocusTargets == fresh.programmaticFocusTargets)
            #expect(reused.hitRegions.map(\.nodeID) == fresh.hitRegions.map(\.nodeID))
            let reusedField = try #require(
                reused.programmaticFocusTargets.first { $0.id == ObjectIdentifier(field) }
            )
            #expect(reusedField.textInput?.selection == 1..<4)
            #expect(reusedField.textInput?.value == "hello")
        }
    }

    @Test func scrollSnapshotPreservesNestedClipsAndInterleavedFixedLayersAcrossStrips() throws {
        var sections = ""
        for i in 0..<6 {
            sections += """
                <section class=outer>
                  <div class=inner>
                    <p id=row-\(i)>Row \(i)</p>
                  </div>
                </section>
                """
        }
        let html = """
            <div class=backdrop></div>
            <header id=fixed-back></header>
            \(sections)
            <footer id=fixed-front></footer>
            """
        let css = """
            body { margin:0; position:relative }
            .backdrop { position:absolute; top:0; left:0; width:200px; height:3200px; background:#eee }
            #fixed-back { position:fixed; top:0; left:0; width:200px; height:20px; z-index:1; background:red }
            #fixed-front { position:fixed; top:160px; left:0; width:200px; height:20px; z-index:2; background:blue }
            .outer { overflow:hidden; height:480px; margin-bottom:40px }
            .inner { overflow:hidden; height:420px; background:#ddd }
            p { margin:0; height:40px; background:#333 }
            """
        let viewport = CGSize(width: 200, height: 180)
        let document = parse(html)
        let engine = LayoutEngine(document, css: css, viewport: viewport, images: [:], fonts: [:])
        let (snapshot, _) = try #require(engine.scrollSnapshot(near: 0, palette: .fallback))

        for offset in [0.0, 512.0, 1024.0, 1560.0, 2600.0] {
            let list = try #require(snapshot.displayList(at: offset))
            // Verify clip/restore balance across strip boundaries.
            var depth = 0
            for command in list.commands {
                switch command {
                case .clip, .clipOut: depth += 1
                case .restore:
                    depth -= 1
                    #expect(depth >= 0)
                default: break
                }
            }
            #expect(depth == 0)
            // Verify both interleaved fixed layers remain present at their viewport positions.
            let hasRedHeader = list.commands.contains {
                if case .fill(let rect, let color, _) = $0 {
                    return rect == CGRect(x: 0, y: 0, width: 200, height: 20) && color.x > 0.9
                        && color.z < 0.1
                }
                return false
            }
            let hasBlueFooter = list.commands.contains {
                if case .fill(let rect, let color, _) = $0 {
                    return rect == CGRect(x: 0, y: 160, width: 200, height: 20) && color.z > 0.9
                        && color.x < 0.1
                }
                return false
            }
            #expect(hasRedHeader)
            #expect(hasBlueFooter)
        }
    }

    @Test func hitRegionsProjectThrough2DAnd3DTransformsAndClipToAncestors() throws {
        // 2D scale + translate moves the hit target away from its untransformed layout box.
        let movedDoc = parse(
            "<div id=wrap><button id=btn>Go</button></div><div id=under></div>"
        )
        let movedCSS = """
            body { margin:0 }
            #wrap { position:relative; width:300px; height:200px }
            #btn { position:absolute; left:0; top:0; width:60px; height:40px; transform:translate(100px, 50px) scale(2); transform-origin:0 0 }
            #under { position:absolute; left:0; top:0; width:60px; height:40px }
            """
        let moved = LayoutEngine.render(
            movedDoc,
            css: movedCSS,
            viewport: CGSize(width: 300, height: 200)
        )
        let btnID = ObjectIdentifier(try #require(movedDoc.descendants.first { $0["id"] == "btn" }))
        let underID = ObjectIdentifier(try #require(movedDoc.descendants.first { $0["id"] == "under" }))
        // Original box (30, 20) misses the transformed button and hits #under.
        #expect(moved.hitRegions.last { $0.contains(CGPoint(x: 30, y: 20)) }?.nodeID == underID)
        // Scaled/translated box spans [100..220] x [50..130].
        #expect(moved.hitRegions.last { $0.contains(CGPoint(x: 200, y: 110)) }?.nodeID == btnID)

        // 3D perspective + translateZ expands the projected hit box around perspective-origin.
        let perspDoc = parse("<div id=stage><div id=card></div></div>")
        let perspCSS = """
            body { margin:0 }
            #stage { position:relative; width:200px; height:200px; perspective:200px; perspective-origin:100px 100px }
            #card { position:absolute; left:80px; top:80px; width:40px; height:40px; transform:translateZ(100px) }
            """
        let persp = LayoutEngine.render(
            perspDoc,
            css: perspCSS,
            viewport: CGSize(width: 200, height: 200)
        )
        let cardID = ObjectIdentifier(try #require(perspDoc.descendants.first { $0["id"] == "card" }))
        // With perspective 200 and translateZ(100), scale factor is 200 / (200 - 100) = 2x -> [60..140] x [60..140].
        #expect(persp.hitRegions.last { $0.contains(CGPoint(x: 68, y: 100)) }?.nodeID == cardID)
        #expect(persp.hitRegions.last { $0.contains(CGPoint(x: 132, y: 100)) }?.nodeID == cardID)
        #expect(persp.hitRegions.last { $0.contains(CGPoint(x: 50, y: 100)) }?.nodeID != cardID)

        // Ancestor overflow: hidden clips a transformed descendant's hit region.
        let clipDoc = parse("<div id=clip><div id=inner></div></div>")
        let clipCSS = """
            body { margin:0 }
            #clip { position:relative; width:100px; height:100px; overflow:hidden }
            #inner { position:absolute; left:0; top:0; width:80px; height:80px; transform:translateX(60px) }
            """
        let clipped = LayoutEngine.render(
            clipDoc,
            css: clipCSS,
            viewport: CGSize(width: 200, height: 200)
        )
        let innerID = ObjectIdentifier(try #require(clipDoc.descendants.first { $0["id"] == "inner" }))
        #expect(clipped.hitRegions.last { $0.contains(CGPoint(x: 90, y: 40)) }?.nodeID == innerID)
        #expect(clipped.hitRegions.last { $0.contains(CGPoint(x: 120, y: 40)) }?.nodeID != innerID)

        // Singular / edge-on transforms produce no hits.
        let singularDoc = parse("<div id=zero></div><div id=edge></div>")
        let singularCSS = """
            body { margin:0 }
            #zero { position:absolute; left:0; top:0; width:80px; height:80px; transform:scale(0) }
            #edge { position:absolute; left:100px; top:0; width:80px; height:80px; transform:rotateY(90deg) }
            """
        let singular = LayoutEngine.render(
            singularDoc,
            css: singularCSS,
            viewport: CGSize(width: 200, height: 200)
        )
        let zeroID = ObjectIdentifier(try #require(singularDoc.descendants.first { $0["id"] == "zero" }))
        let edgeID = ObjectIdentifier(try #require(singularDoc.descendants.first { $0["id"] == "edge" }))
        #expect(!singular.hitRegions.contains { $0.nodeID == zeroID })
        #expect(!singular.hitRegions.contains { $0.nodeID == edgeID })
    }

    @Test func hitRegionsSortPreserve3DDepthAndHonorBackfaceVisibility() throws {
        // Check both orderings so the rule generalizes beyond DOM order.
        for (firstZ, secondZ, expectedWinner) in [(40, 10, "first"), (10, 40, "second")] {
            let doc = parse(
                "<div id=scene><div id=first></div><div id=second></div></div>"
            )
            let css = """
                body { margin:0 }
                #scene { position:relative; width:200px; height:200px; perspective:500px; transform-style:preserve-3d }
                #first, #second { position:absolute; left:50px; top:50px; width:100px; height:100px }
                #first { transform:translateZ(\(firstZ)px) }
                #second { transform:translateZ(\(secondZ)px) }
                """
            let result = LayoutEngine.render(
                doc,
                css: css,
                viewport: CGSize(width: 200, height: 200)
            )
            let expectedID = ObjectIdentifier(
                try #require(doc.descendants.first { $0["id"] == expectedWinner })
            )
            #expect(result.hitRegions.last { $0.contains(CGPoint(x: 100, y: 100)) }?.nodeID == expectedID)
        }

        // Flip card: rotated preserve-3d parent hides front face and shows rotated back face.
        let flipDoc = parse(
            "<div id=stage><div id=card><div id=front></div><div id=back></div></div></div>"
        )
        let flipCSS = """
            body { margin:0 }
            #stage { position:relative; width:200px; height:200px; perspective:600px }
            #card { position:relative; width:100px; height:100px; transform-style:preserve-3d; transform:rotateY(180deg) }
            #front, #back { position:absolute; left:0; top:0; width:100px; height:100px; backface-visibility:hidden }
            #back { transform:rotateY(180deg) }
            """
        let flip = LayoutEngine.render(
            flipDoc,
            css: flipCSS,
            viewport: CGSize(width: 200, height: 200)
        )
        let frontID = ObjectIdentifier(try #require(flipDoc.descendants.first { $0["id"] == "front" }))
        let backID = ObjectIdentifier(try #require(flipDoc.descendants.first { $0["id"] == "back" }))
        #expect(!flip.hitRegions.contains { $0.nodeID == frontID })
        #expect(flip.hitRegions.last { $0.contains(CGPoint(x: 50, y: 50)) }?.nodeID == backID)
    }

    @Test func nestedControlsShadowHostsFieldsetsDetailsAndModalDialogs() throws {
        let document = parse(
            """
            <a id="outer-link" href="/outer">
              <span id="outer-span">Outer</span>
              <a id="bare-inner">Bare</a>
              <a id="inner-link" href="/inner"><span id="inner-span">Inner</span></a>
              <button id="nested-btn"><span id="nested-btn-span">Btn</span></button>
            </a>
            <div id="tab-wrap" tabindex="0">
              <a id="tab-link" href="/tab"><span>TabLink</span></a>
            </div>
            <fieldset id="fs-outer" disabled>
              <legend id="fs-leg1"><button id="leg1-btn">Leg1</button></legend>
              <legend id="fs-leg2"><button id="leg2-btn">Leg2</button></legend>
              <div id="fs-body"><button id="fs-btn">Blocked</button></div>
              <fieldset id="fs-inner">
                <legend><button id="fs-inner-leg-btn">NestedLeg</button></legend>
              </fieldset>
            </fieldset>
            <details id="closed-details">
              <summary id="summary-ok"><span>Open</span></summary>
              <div id="details-body"><button id="details-btn">Hidden</button><a id="details-link" href="/d">Link</a></div>
            </details>
            <details id="open-details" open>
              <div id="open-details-body"><button id="open-details-btn">Shown</button></div>
            </details>
            <div id="inert-wrap" inert>
              <a id="inert-link" href="/inert"><button id="inert-btn">Inert</button></a>
            </div>
            <label id="for-label" for="labeled-input">Name</label>
            <input id="labeled-input" type="text">
            <label id="wrap-label"><input id="wrapped-check" type="checkbox"><span id="wrap-span">Agree</span></label>
            <div id="shadow-host">
              <a id="slotted-link" href="/slot"><span>Slotted</span></a>
              <button id="slotted-btn">SlottedBtn</button>
            </div>
            <div id="inert-shadow-host" inert>
              <a id="inert-slotted-link" href="/inert-slot">InertSlotted</a>
            </div>
            <div id="edit-box" contenteditable="TRUE"><span id="edit-span">Edit</span></div>
            <div id="cursor-list" style="cursor:url(missing.cur), POINTER">Cursor</div>
            <a id="outside-modal-link" href="/outside"><span id="outside-modal-span">Outside</span></a>
            <div id="modal-container">
              <dialog id="modal-dlg"><a id="modal-link" href="/modal"><span id="modal-span">Modal</span></a></dialog>
            </div>
            <div id="inert-modal-host" inert>
              <dialog id="inert-modal-dlg"><span id="inert-modal-span">InertModal</span></dialog>
            </div>
            """
        )

        func node(_ id: String) throws -> Node {
            try #require(document.descendants.first { $0["id"] == id })
        }
        func nodeID(_ id: String) throws -> ObjectIdentifier {
            ObjectIdentifier(try node(id))
        }

        // Attach open shadow roots with default slots.
        for hostName in ["shadow-host", "inert-shadow-host"] {
            let host = try node(hostName)
            let shadow = try #require(host.attachShadow(.init(mode: .open)))
            let slot = Node(tag: "slot")
            shadow.append(slot)
        }

        let css = """
            body { margin:0; font:12px/16px monospace }
            a, button, span, div, fieldset, legend, details, summary, label, input, dialog { display:block; height:16px }
            """
        let result = LayoutEngine.render(
            document,
            css: css,
            viewport: CGSize(width: 400, height: 1200)
        )

        func region(_ id: String) throws -> HitRegion? {
            let target = try nodeID(id)
            return result.hitRegions.last { $0.nodeID == target }
        }

        // Nested links and buttons.
        #expect(try region("outer-span")?.linkHref == "/outer")
        #expect(try region("outer-span")?.focusID == nodeID("outer-link"))
        #expect(try region("bare-inner")?.linkHref == "/outer")
        #expect(try region("bare-inner")?.focusID == nodeID("outer-link"))
        #expect(try region("inner-span")?.linkHref == "/inner")
        #expect(try region("inner-span")?.focusID == nodeID("inner-link"))
        #expect(try region("nested-btn-span")?.linkHref == "/outer")
        #expect(try region("nested-btn-span")?.focusID == nodeID("nested-btn"))
        #expect(try region("tab-link")?.linkHref == "/tab")
        #expect(try region("tab-link")?.focusID == nodeID("tab-link"))

        // Disabled fieldset: first legend exempt, second legend and descendants blocked,
        // nested fieldset's legend still blocked by outer disabled fieldset.
        #expect(try region("leg1-btn")?.focusID == nodeID("leg1-btn"))
        #expect(try region("leg2-btn")?.focusID == nil)
        #expect(try region("fs-btn")?.focusID == nil)
        #expect(try region("fs-inner-leg-btn")?.focusID == nil)

        // Closed vs open details: first summary stays focusable; body controls are omitted
        // from hit regions and excluded from interaction.
        #expect(try region("summary-ok")?.focusID == nodeID("summary-ok"))
        #expect(try region("details-btn") == nil)
        #expect(try region("details-link") == nil)
        #expect(try node("details-btn").excludedFromInteraction)
        #expect(try node("details-link").excludedFromInteraction)
        #expect(try region("open-details-btn")?.focusID == nodeID("open-details-btn"))

        // Inert subtree produces no hit regions.
        #expect(try region("inert-link") == nil)
        #expect(try region("inert-btn") == nil)

        // Labels preserve their own nodeID / focusID.
        #expect(try region("for-label")?.nodeID == nodeID("for-label"))
        #expect(try region("for-label")?.focusID == nil)
        #expect(try region("labeled-input")?.focusID == nodeID("labeled-input"))
        #expect(try region("wrap-span")?.nodeID == nodeID("wrap-span"))
        #expect(try region("wrap-span")?.focusID == nil)
        #expect(try region("wrapped-check")?.focusID == nodeID("wrapped-check"))

        // Shadow DOM slots preserve link/focus propagation and host inertness.
        #expect(try region("slotted-link")?.linkHref == "/slot")
        #expect(try region("slotted-link")?.focusID == nodeID("slotted-link"))
        #expect(try region("slotted-btn")?.focusID == nodeID("slotted-btn"))
        #expect(try region("inert-slotted-link") == nil)

        // Case-insensitive contenteditable and cursor fallback list.
        #expect(try region("edit-span")?.focusID == nodeID("edit-box"))
        #expect(try region("cursor-list")?.cursor == "pointer")

        // Modal dialog inside an outer ancestor: outside link/focus blocked,
        // inside modal link/focus active, and inert ancestor outside modal still blocks.
        let outsideLink = try node("outside-modal-link")
        let modalDlg = try node("modal-dlg")
        outsideLink.append(modalDlg)
        modalDlg.setAttribute("open", value: "")
        modalDlg.setModalDialog(true)
        let modalResult = LayoutEngine.render(
            document,
            css: css,
            viewport: CGSize(width: 400, height: 1200)
        )
        let outsideID = try nodeID("outside-modal-span")
        let modalSpanID = try nodeID("modal-span")
        let modalLinkID = try nodeID("modal-link")
        #expect(!modalResult.hitRegions.contains { $0.nodeID == outsideID })
        let modalHit = try #require(modalResult.hitRegions.last { $0.nodeID == modalSpanID })
        #expect(modalHit.linkHref == "/modal")
        #expect(modalHit.focusID == modalLinkID)

        modalDlg.clearModalState()
        modalDlg.removeAttribute("open")
        let inertModal = try node("inert-modal-dlg")
        inertModal.setAttribute("open", value: "")
        inertModal.setModalDialog(true)
        let inertModalResult = LayoutEngine.render(
            document,
            css: css,
            viewport: CGSize(width: 400, height: 1200)
        )
        let inertModalSpanID = try nodeID("inert-modal-span")
        #expect(!inertModalResult.hitRegions.contains { $0.nodeID == inertModalSpanID })
    }

    @Test func denseTableHitRegionsStayConsistentAndMeasure() throws {
        let rowCount = 2_000
        var rows = String()
        rows.reserveCapacity(rowCount * 160)
        for i in 0..<rowCount {
            rows +=
                "<tr><td><span>Row \(i)</span></td><td><a href=\"/r/\(i)\"><span>Link \(i)</span></a></td><td><button><span>Act</span></button></td><td><label>Tag \(i)</label></td></tr>"
        }
        let html = "<table><tbody>\(rows)</tbody></table>"
        let css = """
            body { margin:0; font:12px/16px monospace }
            table { border-collapse:collapse }
            td { padding:2px 4px }
            """
        let document = parse(html)
        let engine = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 800, height: 40_000),
            images: [:],
            fonts: [:]
        )

        let clock = ContinuousClock()
        let firstStart = clock.now
        let first = engine.paint(scroll: 0)
        let firstElapsed = firstStart.duration(to: clock.now)

        let cachedStart = clock.now
        let second = engine.paint(scroll: 200)
        let cachedElapsed = cachedStart.duration(to: clock.now)

        let firstMS =
            Double(firstElapsed.components.seconds) * 1000
            + Double(firstElapsed.components.attoseconds) / 1e15
        let cachedMS =
            Double(cachedElapsed.components.seconds) * 1000
            + Double(cachedElapsed.components.attoseconds) / 1e15
        print(
            "DENSE_TABLE_BENCH rows=\(rowCount) hits=\(first.hitRegions.count) focusTargets=\(first.focusTargets.count) first_ms=\(String(format: "%.2f", firstMS)) cached_scroll_ms=\(String(format: "%.2f", cachedMS))"
        )

        #expect(first.focusTargets.count == rowCount * 2)
        #expect(first.links.count == rowCount)
        #expect(first.hitRegions.count == second.hitRegions.count)
        let linked = first.hitRegions.filter { $0.linkHref != nil }
        #expect(linked.count >= rowCount)
        #expect(linked.allSatisfy { $0.cursor == "pointer" && $0.focusID != nil })
        let sampleLink = try #require(first.hitRegions.first { $0.linkHref == "/r/1234" })
        #expect(sampleLink.cursor == "pointer")
        #expect(sampleLink.focusID != nil)
    }

    private func parse(_ body: String) -> Node {
        HTMLParser.parse("<!doctype html><body>" + body + "</body>")
    }

    private func render(_ document: Node) -> LayoutResult {
        LayoutEngine.render(document, css: "", viewport: CGSize(width: 480, height: 250))
    }
}
