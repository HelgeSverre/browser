import CSS
import CoreGraphics
import DOM
import Graphics
import HTML
import Synchronization
import Testing
import simd

@testable import Layout

@Suite("DocumentTimeline multi-property pipeline")
struct DocumentTimelinePipelineTests {
    private let viewport = CGSize(width: 240, height: 160)

    private func makeEngine(
        _ document: Node,
        sheet: StyleSheet,
        timeline: DocumentTimeline,
        imageProvider: LayoutEngine.ImageProvider? = nil
    ) -> LayoutEngine {
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: viewport,
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets(),
            imageProvider: imageProvider
        )
        return LayoutEngine(prepared, timeline: timeline)
    }

    private func makeLayout(
        html: String,
        css: String,
        timeline: DocumentTimeline,
        imageProvider: LayoutEngine.ImageProvider? = nil
    ) -> (document: Node, sheet: StyleSheet, layout: LayoutEngine) {
        let document = HTMLParser.parse(html)
        let sheet = LayoutEngine.styleSheet(
            css: css,
            scriptingEnabled: false,
            viewportWidth: viewport.width
        )
        let layout = makeEngine(document, sheet: sheet, timeline: timeline, imageProvider: imageProvider)
        return (document, sheet, layout)
    }

    @Test func compositedTransformSpinnerAndIndividualTransformsAnimateWithoutMainThreadTicks() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: "<div id='spin'></div><div id='indiv'></div>",
            css: """
                body { margin: 0 }
                @keyframes spin { from { transform: rotate(0deg) } to { transform: rotate(360deg) } }
                @keyframes combo {
                  from { translate: 0px 0px; rotate: 0deg; scale: 1 }
                  to { translate: 40px 0px; rotate: 90deg; scale: 2 }
                }
                #spin { width: 60px; height: 20px; margin: 30px; background: red;
                        animation: spin 1s linear infinite }
                #indiv { width: 20px; height: 20px; background: blue;
                         animation: combo 1s linear forwards }
                """,
            timeline: timeline
        )

        // Pure composited transform animations require zero main-thread style ticks.
        #expect(timeline.nextStyleTick == nil)

        let list = layout.paint(scroll: 0).displayList
        let spinNode = try #require(document.descendants.first { $0["id"] == "spin" })
        let indivNode = try #require(document.descendants.first { $0["id"] == "indiv" })

        let quarter = start + .milliseconds(250)
        let half = start + .milliseconds(500)
        let threeQuarter = start + .milliseconds(750)

        // Check DisplayList live sampling at 25% (90° rotation) expands bounds dynamically.
        let sampledQuarter = list.sampled(at: quarter)
        #expect(sampledQuarter.needsFrame)
        let groups = sampledQuarter.list.commands.compactMap { command -> (CGRect, GroupEffects)? in
            guard case .group(let bounds, let effects, _) = command else { return nil }
            return (bounds, effects)
        }
        #expect(groups.count == 2)
        // #spin is 60x20 at (30, 30), center (60, 40). At 90° it occupies (50, 10, 20, 60).
        #expect(abs(groups[0].0.minX - 50) < 1e-4)
        #expect(abs(groups[0].0.minY - 10) < 1e-4)
        #expect(abs(groups[0].0.width - 20) < 1e-4)
        #expect(abs(groups[0].0.height - 60) < 1e-4)

        // Verify computed transform matrices at 25% (90°), 50% (180°), and 75% (270°).
        clock.withLock { $0 = quarter }
        #expect(
            timeline.computedStyle(for: spinNode, pseudo: nil, base: [:])["transform"]
                == "matrix(0, 1, -1, 0, 0, 0)"
        )
        clock.withLock { $0 = half }
        #expect(
            timeline.computedStyle(for: spinNode, pseudo: nil, base: [:])["transform"]
                == "matrix(-1, 0, 0, -1, 0, 0)"
        )
        let indivAtHalf = timeline.computedStyle(for: indivNode, pseudo: nil, base: [:])
        #expect(indivAtHalf["translate"] == "20px")
        #expect(indivAtHalf["rotate"] == "45deg")
        #expect(indivAtHalf["scale"] == "1.5")
        clock.withLock { $0 = threeQuarter }
        #expect(
            timeline.computedStyle(for: spinNode, pseudo: nil, base: [:])["transform"]
                == "matrix(0, -1, 1, 0, 0, 0)"
        )
    }

    @Test func importantSuppressesOnlyThatPropertyWithoutResettingSiblingAnimation() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, _) = makeLayout(
            html: "<div></div>",
            css: """
                body { margin: 0 }
                @keyframes bothProps {
                  from { opacity: 0; width: 100px }
                  to { opacity: 1; width: 200px }
                }
                div { opacity: 0.42 !important; width: 100px; height: 20px; background: green;
                      animation: bothProps 1s linear forwards }
                """,
            timeline: timeline
        )
        let div = try #require(document.descendants.first { $0.tag == "div" })
        clock.withLock { $0 = start + .milliseconds(500) }
        let style = timeline.computedStyle(
            for: div,
            pseudo: nil,
            base: ["opacity": "0.42", "width": "100px"]
        )
        #expect(style["opacity"] == "0.42")
        #expect(style["width"] == "150px")
    }

    @Test(arguments: [true, false])
    func placeholderAnimationsRepaintWithoutResizingTheControl(opacity: Bool) throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (_, _, layout) = makeLayout(
            html: "<input placeholder=hint>",
            css: """
                @keyframes change {
                    from { \(opacity ? "opacity:0" : "color:red") }
                    to { \(opacity ? "opacity:1" : "color:lime") }
                }
                ::placeholder { opacity:1; color:blue; animation:change 1s linear both }
                """,
            timeline: timeline
        )
        clock.withLock { $0 = start + .milliseconds(500) }
        #expect(timeline.consumeStyleTick() == .paint)
        let commands = layout.paint(scroll: 0).displayList.commands
        let ink = try #require(
            commands.compactMap { command -> Color? in
                guard case .text("hint", _, let color, _, _) = command else { return nil }
                return color
            }.first
        )
        let expected = opacity ? Color(0, 0, 1, 0.5) : Color(128.0 / 255, 128.0 / 255, 0, 1)
        #expect(ink == expected)
        clock.withLock { $0 = start + .seconds(1) }
        #expect(timeline.consumeStyleTick() == .paint)
        #expect(timeline.nextStyleTick == nil)
    }

    @Test func mainThreadPaintOnlyAndLayoutAnimationsDriveStyleTicksWithoutMutatingCascadedStyle() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })

        // 1. Paint-only animation (`background-color`) with delay -> sleeps during delay, then ticks .paint.
        let (paintDoc, _, paintLayout) = makeLayout(
            html: "<div></div>",
            css: """
                body { margin: 0 }
                @keyframes tint {
                  from { background-color: rgb(255, 0, 0) }
                  to { background-color: rgb(0, 0, 255) }
                }
                div { width: 40px; height: 20px; background-color: rgb(255, 0, 0);
                      animation: tint 1s linear 500ms forwards }
                """,
            timeline: timeline
        )
        let paintDiv = try #require(paintDoc.descendants.first { $0.tag == "div" })
        // Sleeps for exact 500ms delay!
        #expect(timeline.nextStyleTick == start + .milliseconds(500))
        #expect(timeline.consumeStyleTick() == .none)

        // Advance to midpoint of active phase (500ms delay + 500ms = 1000ms).
        clock.withLock { $0 = start + .seconds(1) }
        #expect(timeline.consumeStyleTick() == .paint)
        #expect(timeline.nextStyleTick == start + .milliseconds(1016))
        #expect(paintLayout.refreshAnimatedStyles() == .paint)

        // Verify painted fill reflects interpolated purple while cascadedStyle stays red!
        let painted = paintLayout.paint(scroll: 0).displayList
        let fillColor = painted.commands.compactMap { cmd -> Color? in
            if case .fill(let rect, let color, _) = cmd, rect.width == 40 { return color }
            return nil
        }.first
        let color = try #require(fillColor)
        #expect(abs(color.x - (128.0 / 255.0)) < 0.02)
        #expect(abs(color.z - (128.0 / 255.0)) < 0.02)

        var divBox: Box?
        paintLayout.root.visitStyleTree { if $0.node === paintDiv { divBox = $0 } }
        #expect(divBox?.cascadedStyle["background-color"] == "rgb(255, 0, 0)")

        // Finish at 1500ms -> completely idle!
        clock.withLock { $0 = start + .milliseconds(1500) }
        _ = paintLayout.refreshAnimatedStyles()
        #expect(timeline.nextStyleTick == nil)

        // 2. Layout-affecting animation (`width`) + dynamic `currentcolor`.
        let layoutClock = Mutex(start)
        let layoutTimeline = DocumentTimeline(now: { layoutClock.withLock { $0 } })
        let (doc2, _, layout2) = makeLayout(
            html: "<div></div>",
            css: """
                body { margin: 0 }
                @keyframes grow {
                  from { width: 100px; color: rgb(255, 0, 0); background-color: currentcolor }
                  to { width: 200px; color: rgb(0, 0, 255); background-color: rgb(0, 255, 0) }
                }
                div { width: 100px; height: 20px; color: rgb(255, 0, 0);
                      animation: grow 1s linear forwards }
                """,
            timeline: layoutTimeline
        )
        let div2 = try #require(doc2.descendants.first { $0.tag == "div" })
        #expect(layout2.paint(scroll: 0).frames[ObjectIdentifier(div2)]?.width == 100)

        layoutClock.withLock { $0 = start + .milliseconds(500) }
        #expect(layoutTimeline.consumeStyleTick() == .layout)
        #expect(layout2.refreshAnimatedStyles() == .rebuild)
        #expect(layout2.paint(scroll: 0).frames[ObjectIdentifier(div2)]?.width == 150)

        // Dynamic currentcolor at 50%: color = rgb(128, 0, 128), bg = rgb(64, 128, 64).
        let cs = layoutTimeline.computedStyle(for: div2, pseudo: nil, base: [:])
        #expect(cs["color"] == "rgb(128, 0, 128)")
        #expect(cs["background-color"] == "rgb(64, 128, 64)")

        // Base cascadedStyle must remain unanimated!
        var box2: Box?
        layout2.root.visitStyleTree { if $0.node === div2 { box2 = $0 } }
        #expect(box2?.cascadedStyle["width"] == "100px")
    }

    /// Flex measures a column item before it knows the item's height. Building a box asks
    /// for its image once, so the requests count how often the contents are styled.
    @Test(arguments: [false, true])
    func animationKeepsTheContentsOfAFlexedQueryContainer(nested: Bool) throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        var requests = 0
        let content = "<img><p></p><i></i>"
        let (document, _, layout) = makeLayout(
            html:
                "<main><section>\(nested ? "<section>\(content)</section>" : content)</section><b></b></main>",
            css: """
                body { margin: 0 }
                @keyframes grow { from { height: 10px } to { height: 30px } }
                main { width: 200px; height: 120px }
                main, section { display: flex; flex-direction: column }
                section { container-type: size; flex: 1 }
                b { flex: none; height: 20px }
                img { width: 5px; height: 5px }
                p { margin: 0; height: 10px; flex: none; animation: grow 1s linear forwards }
                i { flex: none; width: 50cqw; height: 25cqh }
                @container (max-height: 110px) { i { width: 30cqw } }
                """,
            timeline: timeline,
            imageProvider: { _, _ in
                requests += 1
                return (nil, nil)
            }
        )
        let growing = try #require(document.descendants.first { $0.tag == "p" })
        let sized = try #require(document.descendants.first { $0.tag == "i" })
        func check(height: CGFloat) {
            let frames = layout.paint(scroll: 0).frames
            #expect(frames[ObjectIdentifier(growing)]?.height == height)
            #expect(frames[ObjectIdentifier(sized)]?.size == CGSize(width: 60, height: 25))
        }
        check(height: 10)

        let initial = requests
        for step in 1...4 {
            clock.withLock { $0 = start + .milliseconds(250 * step) }
            #expect(layout.refreshAnimatedStyles() == .rebuild)
            check(height: 10 + 5 * CGFloat(step))
        }
        #expect(requests == initial)
    }

    @Test func queryContainerContentsFollowASizeThatAnAnimationChanges() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: "<main><section><i></i></section><b></b></main>",
            css: """
                body { margin: 0 }
                @keyframes grow { from { height: 40px } to { height: 140px } }
                main { display: flex; flex-direction: column; width: 100px; height: 240px }
                section { container-type: size; flex: 1 }
                b { flex: none; animation: grow 1s linear infinite alternate }
                i { display: block; width: 7px; height: 50cqh }
                @container (max-height: 150px) { i { width: 20px } }
                """,
            timeline: timeline
        )
        let sized = try #require(document.descendants.first { $0.tag == "i" })
        for (milliseconds, width, height) in [
            (0, 7.0, 100.0), (1000, 20, 50), (2000, 7, 100), (2500, 20, 75),
        ] {
            clock.withLock { $0 = start + .milliseconds(milliseconds) }
            _ = layout.refreshAnimatedStyles()
            let frame = layout.paint(scroll: 0).frames[ObjectIdentifier(sized)]
            #expect(frame?.size == CGSize(width: width, height: height))
        }
    }

    @Test(arguments: [false, true])
    func positionedDisplayTransitionsMatchFullUpdates(withPeer: Bool) throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        func run(retaining: Bool) throws -> [String] {
            clock.withLock { $0 = start }
            let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
            let (document, sheet, initial) = makeLayout(
                html: "<main><div></div><aside><section></section></aside></main>",
                css: """
                    body { margin: 0 }
                    main { height: 120px }
                    div { height: 25px; \(withPeer ? "animation: fade 1s linear both" : "") }
                    @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
                    aside { display: none; position: absolute; top: 8px; left: 12px; width: 64px }
                    section { height: 24px; opacity: 1; transition: opacity 100ms linear }
                    @starting-style { section { opacity: 0 } }
                    """,
                timeline: timeline
            )
            let panel = try #require(document.descendants.first { $0.tag == "aside" })
            let child = try #require(document.descendants.first { $0.tag == "section" })
            let peer = try #require(document.descendants.first { $0.tag == "div" })
            var layout = initial
            var events: [String] = []
            for (ms, visible) in [(0, true), (50, false), (100, true), (200, true), (250, false)] {
                clock.withLock { $0 = start + .milliseconds(ms) }
                if ms != 200 {
                    panel.setAttribute("style", value: visible ? "display:block" : "display:none")
                    if retaining {
                        #expect(
                            layout.updateForGeometry(inlineStyleTarget: ObjectIdentifier(panel)) == .reflow
                        )
                    } else {
                        layout = makeEngine(document, sheet: sheet, timeline: timeline)
                    }
                }
                let painted = layout.paint(scroll: 0)
                #expect((painted.frames[ObjectIdentifier(child)] != nil) == visible)
                for case .transition(let event) in timeline.pollLifecycleEvents() {
                    #expect(event.target === child)
                    events.append(event.kind.rawValue)
                }
                if !visible { #expect(timeline.activeAnimations(for: child).isEmpty) }
                if withPeer {
                    let value = timeline.computedStyle(for: peer, pseudo: nil, base: ["opacity": "1"])
                    let opacity = try #require(value["opacity"].flatMap(Double.init))
                    #expect(abs(opacity - Double(ms) / 1000) < 0.001)
                }
            }
            return events
        }
        let expected = try run(retaining: false)
        #expect(
            expected == [
                "transitionrun", "transitionstart", "transitioncancel",
                "transitionrun", "transitionstart", "transitionend",
            ]
        )
        #expect(try run(retaining: true) == expected)
    }

    @Test func multiPropertyTransitionsStartReverseAndDoNotRetriggerOnTicks() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, sheet, layout) = makeLayout(
            html: "<div></div>",
            css: """
                body { margin: 0 }
                div { width: 100px; height: 20px; background-color: rgb(255, 0, 0);
                      transition: width 1s linear, background-color 1s linear }
                """,
            timeline: timeline
        )
        let div = try #require(document.descendants.first { $0.tag == "div" })
        #expect(timeline.nextStyleTick == nil)

        // Change width & background-color -> starts transitions for both properties.
        div.attributes["style"] = "width: 200px; background-color: rgb(0, 0, 255)"
        let layout2 = makeEngine(document, sheet: sheet, timeline: timeline)
        #expect(timeline.nextStyleTick != nil)

        // Advance to 250ms: width = 125px.
        clock.withLock { $0 = start + .milliseconds(250) }
        #expect(layout2.refreshAnimatedStyles() == .rebuild)
        #expect(layout2.paint(scroll: 0).frames[ObjectIdentifier(div)]?.width == 125)
        // Reflowing again with unchanged base must NOT reset the transition!
        _ = layout2.paint(scroll: 0)
        #expect(timeline.computedStyle(for: div, pseudo: nil, base: [:])["width"] == "125px")

        // Reverse back to original values at 250ms -> reversing shortening factor = 0.25 (250ms duration).
        div.attributes["style"] = nil
        let layout3 = makeEngine(document, sheet: sheet, timeline: timeline)
        clock.withLock { $0 = start + .milliseconds(375) }
        _ = layout3.refreshAnimatedStyles()
        // Halfway through 250ms reversal from 125px -> 100px = 112.5px.
        #expect(timeline.computedStyle(for: div, pseudo: nil, base: [:])["width"] == "112.5px")
        _ = layout
    }

    @Test func lifecycleEventsMatchSpecEdgeCases() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, sheet, _) = makeLayout(
            html: """
                <div id='frac'></div>
                <div id='neg'></div>
                <div id='zero'></div>
                <div id='iter0'></div>
                <div id='cancel'></div>
                """,
            css: """
                @keyframes a { from { opacity: 0 } to { opacity: 1 } }
                #frac { animation: a 100ms linear 1.5 }
                #neg { animation: a 100ms linear -200ms }
                #zero { animation: a 0s linear 50ms 3 }
                #iter0 { animation: a 100ms linear 0 }
                #cancel { animation: a 200ms linear }
                """,
            timeline: timeline
        )

        func namesAndTimes(_ events: [DocumentTimeline.LifecycleEvent]) -> [(String, String, Double)] {
            events.map {
                switch $0 {
                case .animation(let e): (e.target["id"] ?? "", e.kind.rawValue, e.elapsedTime)
                case .transition(let e): (e.target["id"] ?? "", e.kind.rawValue, e.elapsedTime)
                }
            }
        }

        // At t = 0:
        // - frac: start(0)
        // - neg (delay -200ms, dur 100ms): start(0.1) + end(0.1)
        // - zero (dur 0s, delay 50ms): nothing yet!
        // - iter0 (iter 0): start(0) + end(0)
        // - cancel: start(0)
        let at0 = namesAndTimes(timeline.pollLifecycleEvents())
        #expect(at0.contains { $0.0 == "frac" && $0.1 == "animationstart" && $0.2 == 0 })
        #expect(at0.contains { $0.0 == "neg" && $0.1 == "animationstart" && abs($0.2 - 0.1) < 1e-9 })
        #expect(at0.contains { $0.0 == "neg" && $0.1 == "animationend" && abs($0.2 - 0.1) < 1e-9 })
        #expect(!at0.contains { $0.0 == "neg" && $0.1 == "animationiteration" })
        #expect(!at0.contains { $0.0 == "zero" })
        #expect(at0.contains { $0.0 == "iter0" && $0.1 == "animationstart" && $0.2 == 0 })
        #expect(at0.contains { $0.0 == "iter0" && $0.1 == "animationend" && $0.2 == 0 })
        #expect(at0.contains { $0.0 == "cancel" && $0.1 == "animationstart" && $0.2 == 0 })

        // At t = 50ms: zero fires start(0) + end(0); hide #cancel with display: none -> animationcancel(0.05)!
        clock.withLock { $0 = start + .milliseconds(50) }
        let cancelNode = try #require(document.descendants.first { $0["id"] == "cancel" })
        cancelNode.attributes["style"] = "display: none"
        _ = makeEngine(document, sheet: sheet, timeline: timeline)
        let at50 = namesAndTimes(timeline.pollLifecycleEvents())
        #expect(at50.contains { $0.0 == "zero" && $0.1 == "animationstart" && $0.2 == 0 })
        #expect(at50.contains { $0.0 == "zero" && $0.1 == "animationend" && $0.2 == 0 })
        #expect(!at50.contains { $0.0 == "zero" && $0.1 == "animationiteration" })
        #expect(at50.contains { $0.0 == "cancel" && $0.1 == "animationcancel" && abs($0.2 - 0.05) < 1e-9 })

        // At t = 100ms: frac fires animationiteration(0.1).
        clock.withLock { $0 = start + .milliseconds(100) }
        let at100 = namesAndTimes(timeline.pollLifecycleEvents())
        #expect(at100.contains { $0.0 == "frac" && $0.1 == "animationiteration" && abs($0.2 - 0.1) < 1e-9 })

        // At t = 150ms: frac fires animationend(0.15).
        clock.withLock { $0 = start + .milliseconds(150) }
        let at150 = namesAndTimes(timeline.pollLifecycleEvents())
        #expect(at150.contains { $0.0 == "frac" && $0.1 == "animationend" && abs($0.2 - 0.15) < 1e-9 })
        #expect(timeline.nextLifecycleEventDeadline == nil)

        // Transition events: cancel during positive delay fires run(0) + cancel(0), NO start;
        // negative delay (-50ms, 200ms) fires run(0.05), start(0.05), end(0.2).
        let tClock = Mutex(start)
        let tTimeline = DocumentTimeline(now: { tClock.withLock { $0 } })
        let (tDoc, tSheet, _) = makeLayout(
            html: "<div id='delayed'></div><div id='negtr'></div>",
            css: """
                #delayed { opacity: 1; transition: opacity 200ms linear 100ms }
                #negtr { opacity: 1; transition: opacity 200ms linear -50ms }
                """,
            timeline: tTimeline
        )
        let delayedNode = try #require(tDoc.descendants.first { $0["id"] == "delayed" })
        let negTrNode = try #require(tDoc.descendants.first { $0["id"] == "negtr" })
        delayedNode.attributes["style"] = "opacity: 0"
        negTrNode.attributes["style"] = "opacity: 0"
        _ = makeEngine(tDoc, sheet: tSheet, timeline: tTimeline)
        let trAt0 = namesAndTimes(tTimeline.pollLifecycleEvents())
        #expect(trAt0.contains { $0.0 == "delayed" && $0.1 == "transitionrun" && $0.2 == 0 })
        #expect(!trAt0.contains { $0.0 == "delayed" && $0.1 == "transitionstart" })
        #expect(trAt0.contains { $0.0 == "negtr" && $0.1 == "transitionrun" && abs($0.2 - 0.05) < 1e-9 })
        #expect(trAt0.contains { $0.0 == "negtr" && $0.1 == "transitionstart" && abs($0.2 - 0.05) < 1e-9 })

        // Cancel delayed transition at 50ms (still in 100ms delay) via display: none -> cancel(0), NO start!
        tClock.withLock { $0 = start + .milliseconds(50) }
        delayedNode.attributes["style"] = "opacity: 0; display: none"
        _ = makeEngine(tDoc, sheet: tSheet, timeline: tTimeline)
        let trAt50 = namesAndTimes(tTimeline.pollLifecycleEvents())
        #expect(!trAt50.contains { $0.0 == "delayed" && $0.1 == "transitionstart" })
        #expect(trAt50.contains { $0.0 == "delayed" && $0.1 == "transitioncancel" && $0.2 == 0 })

        // negtr ends at 150ms (-50ms + 200ms) with elapsedTime = 0.2.
        tClock.withLock { $0 = start + .milliseconds(150) }
        let trAt150 = namesAndTimes(tTimeline.pollLifecycleEvents())
        #expect(trAt150.contains { $0.0 == "negtr" && $0.1 == "transitionend" && abs($0.2 - 0.2) < 1e-9 })
    }

    @Test func activeAnimationsOrderAndPlaybackControlsWorkAcrossAllThreeKinds() throws {
        let origin = ContinuousClock.now
        let start = origin + .seconds(1)
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } }, origin: origin)
        #expect(abs(timeline.currentTime - 1000) < 1e-6)

        let (document, sheet, _) = makeLayout(
            html: "<section><div></div></section>",
            css: """
                @keyframes pulse { from { opacity: 0 } to { opacity: 1 } }
                div { width: 100px; height: 20px; opacity: 1;
                      transition: width 1s linear;
                      animation: pulse 2s linear forwards }
                """,
            timeline: timeline
        )
        let section = try #require(document.descendants.first { $0.tag == "section" })
        let div = try #require(document.descendants.first { $0.tag == "div" })

        // Trigger a CSS transition on width alongside the CSS animation on opacity.
        div.attributes["style"] = "width: 200px"
        _ = makeEngine(document, sheet: sheet, timeline: timeline)

        // Add a Web Animation on top.
        let webEffect = CSSAnimationEffect(
            name: "",
            properties: [
                "opacity": [
                    CSSKeyframeStop(offset: 0, value: "0.2"), CSSKeyframeStop(offset: 1, value: "0.8"),
                ]
            ],
            duration: 1.0,
            timing: .linear,
            fill: .forwards
        )
        let webSnap = timeline.addWebAnimation(on: div, effect: webEffect, id: "wa-1")
        #expect(webSnap.id == "wa-1")
        #expect(abs((webSnap.startTime ?? -1) - 1000) < 1e-6)

        // Composite order: cssTransition -> cssAnimation -> webAnimation.
        let all = timeline.activeAnimations()
        #expect(all.count == 3)
        #expect(all[0].kind == .cssTransition(property: "width"))
        #expect(all[1].kind == .cssAnimation(name: "pulse"))
        #expect(all[2].kind == .webAnimation)

        // Subtree filtering.
        #expect(timeline.activeAnimations(for: section, subtree: false).isEmpty)
        #expect(timeline.activeAnimations(for: section, subtree: true).count == 3)

        // Control mutations: pause, setCurrentTime, setPlaybackRate, play, setStartTime, finish, cancel.
        let handle = webSnap.handle
        timeline.setAnimationID("renamed", for: handle)
        #expect(timeline.animation(for: handle)?.id == "renamed")

        #expect(timeline.pause(handle))
        #expect(timeline.animation(for: handle)?.playState == .paused)
        #expect(timeline.animation(for: handle)?.startTime == nil)

        #expect(timeline.setCurrentTime(500, for: handle))
        #expect(timeline.computedStyle(for: div, pseudo: nil, base: [:])["opacity"] == "0.5")

        #expect(timeline.setPlaybackRate(2.0, for: handle))
        #expect(timeline.play(handle))
        clock.withLock { $0 = start + .milliseconds(250) }
        // 500ms + 250ms * 2.0 = 1000ms -> finished at 0.8!
        #expect(timeline.animation(for: handle)?.playState == .finished)
        #expect(timeline.computedStyle(for: div, pseudo: nil, base: [:])["opacity"] == "0.8")

        #expect(timeline.setStartTime(1000, for: handle))
        #expect(timeline.animation(for: handle)?.startTime.map { abs($0 - 1000) < 1e-6 } == true)

        #expect(timeline.finish(handle))
        #expect(timeline.animation(for: handle)?.playState == .finished)

        #expect(timeline.cancel(handle))
        #expect(timeline.animation(for: handle)?.playState == .idle)
        #expect(timeline.activeAnimations(for: div).count == 2)

        // Setting currentTime on an idle animation transitions it to paused (Web Animations 1 §6.4.3).
        #expect(timeline.setCurrentTime(250, for: handle))
        let resumed = try #require(timeline.animation(for: handle))
        #expect(resumed.playState == .paused)
        #expect(resumed.startTime == nil)
        #expect(resumed.currentTime.map { abs($0 - 250) < 1e-6 } == true)
    }

    @Test func tinyAnimationDurationDoesNotTrapAndEndedAnimationDoesNotEmitCancel() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, sheet, _) = makeLayout(
            html: "<div id='tiny'></div><div id='inf'></div><div id='done'></div>",
            css: """
                @keyframes a { from { opacity: 0 } to { opacity: 1 } }
                #tiny { animation: a 1e-20s linear 1 }
                #inf { animation: a 1e-20s linear infinite }
                #done { animation: a 100ms linear }
                """,
            timeline: timeline
        )

        // Advance well past 1e-20s and 100ms without having polled first.
        clock.withLock { $0 = start + .milliseconds(200) }
        let doneNode = try #require(document.descendants.first { $0["id"] == "done" })
        doneNode.attributes["style"] = "display: none"
        _ = makeEngine(document, sheet: sheet, timeline: timeline)

        let events = timeline.pollLifecycleEvents().compactMap { event -> (String, String)? in
            guard case .animation(let e) = event else { return nil }
            return (e.target["id"] ?? "", e.kind.rawValue)
        }
        #expect(events.contains { $0.0 == "tiny" && $0.1 == "animationend" })
        #expect(events.contains { $0.0 == "inf" && $0.1 == "animationiteration" })
        #expect(events.contains { $0.0 == "done" && $0.1 == "animationend" })
        #expect(!events.contains { $0.0 == "done" && $0.1 == "animationcancel" })
    }

    @Test func percentageTransformTransitionPreservesReferenceBoxAcrossLayoutRebuild() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, sheet, _) = makeLayout(
            html: "<div></div>",
            css: """
                body { margin: 0 }
                div { width: 200px; height: 40px; transform: translateX(0px);
                      transition: transform 1s linear }
                """,
            timeline: timeline
        )
        let div = try #require(document.descendants.first { $0.tag == "div" })

        // Trigger percentage transform transition via full layout rebuild (new boxes start at .zero).
        div.attributes["style"] = "transform: translateX(50%)"
        let layout2 = makeEngine(document, sheet: sheet, timeline: timeline)

        clock.withLock { $0 = start + .milliseconds(500) }
        // 50% of 200px = 100px; midpoint is 50px.
        let cs = timeline.computedStyle(for: div, pseudo: nil, base: [:])
        #expect(cs["transform"] == "matrix(1, 0, 0, 1, 50, 0)")

        // clientBoxes() reflects the live animated transformEffect as well.
        let rect = try #require(layout2.clientBoxes(scroll: 0)[ObjectIdentifier(div)]?.rects.first)
        #expect(abs(rect.minX - 50) < 1e-4)
        #expect(abs(rect.width - 200) < 1e-4)
    }

    @Test func webAnimationBeforeLayoutAndDisplayNonePreservationAndCleanup() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let document = HTMLParser.parse("<div id='target'></div>")
        let sheet = LayoutEngine.styleSheet(
            css: """
                @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
                #target { width: 100px; height: 20px; background-color: rgb(255, 0, 0);
                          transition: background-color 1s linear;
                          animation: fade 1s linear }
                """,
            scriptingEnabled: false,
            viewportWidth: viewport.width
        )
        let target = try #require(document.descendants.first { $0["id"] == "target" })

        // Add Web Animation BEFORE initial layout creates a placeholder State.
        let webEffect = CSSAnimationEffect(
            name: "",
            properties: [
                "opacity": [
                    CSSKeyframeStop(offset: 0, value: "0.2"), CSSKeyframeStop(offset: 1, value: "0.8"),
                ]
            ],
            duration: 1.0,
            timing: .linear,
            fill: .none
        )
        let webSnap = timeline.addWebAnimation(on: target, effect: webEffect, id: "wa-pre")

        // Initial layout must NOT trigger a bogus background-color CSS transition.
        _ = makeEngine(document, sheet: sheet, timeline: timeline)
        let afterInitial = timeline.activeAnimations(for: target)
        #expect(!afterInitial.contains { $0.kind == .cssTransition(property: "background-color") })
        #expect(afterInitial.contains { $0.kind == .cssAnimation(name: "fade") })
        #expect(afterInitial.contains { $0.kind == .webAnimation })

        // Hiding with display: none cancels the CSS animation but preserves the connected Web Animation.
        clock.withLock { $0 = start + .milliseconds(250) }
        target.attributes["style"] = "display: none"
        _ = makeEngine(document, sheet: sheet, timeline: timeline)
        let whileHidden = timeline.activeAnimations(for: target)
        #expect(whileHidden.count == 1)
        #expect(whileHidden.first?.kind == .webAnimation)
        #expect(timeline.animation(for: webSnap.handle)?.playState == .running)

        // Showing again restores layout without bogus transitions and keeps the Web Animation running.
        clock.withLock { $0 = start + .milliseconds(500) }
        target.attributes["style"] = nil
        _ = makeEngine(document, sheet: sheet, timeline: timeline)
        #expect(
            !timeline.activeAnimations(for: target).contains {
                $0.kind == .cssTransition(property: "background-color")
            }
        )
        #expect(timeline.computedStyle(for: target, pseudo: nil, base: [:])["opacity"] == "0.5")

        // After finishing with fill: none, removeWebAnimationIfInactive cleans up the handle.
        clock.withLock { $0 = start + .seconds(2) }
        #expect(timeline.animation(for: webSnap.handle)?.playState == .finished)
        timeline.removeWebAnimationIfInactive(webSnap.handle)
        #expect(timeline.animation(for: webSnap.handle) == nil)
    }

    @Test func inheritedAnimatedColorPropagatesIntoNestedElementsAndSurvivesPaintUpdates() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: "<div id='host'><span id='inherit'>Hello</span><span id='explicit'>World</span>"
                + "<b>!</b></div>",
            css: """
                body { margin: 0 }
                @keyframes hue {
                  from { color: rgb(255, 0, 0); cursor: default }
                  to { color: rgb(0, 0, 255); cursor: pointer }
                }
                #host { color: rgb(255, 0, 0); cursor: default; animation: hue 1s linear }
                #host[data-flag] { background-color: rgb(240, 240, 240); cursor: wait }
                #explicit { color: rgb(0, 128, 0) }
                b { color: color-mix(in srgb, currentcolor 50%, white) }
                """,
            timeline: timeline
        )
        let host = try #require(document.descendants.first { $0["id"] == "host" })
        let inheritSpan = try #require(document.descendants.first { $0["id"] == "inherit" })
        let explicitSpan = try #require(document.descendants.first { $0["id"] == "explicit" })

        clock.withLock { $0 = start + .milliseconds(500) }
        #expect(layout.refreshAnimatedStyles() == .rebuild)

        var inheritBox: Box?
        var inheritText: Box?
        var explicitBox: Box?
        var mixedBox: Box?
        layout.root.visitStyleTree { box in
            if box.node === inheritSpan {
                inheritBox = box
                inheritText = box.styleChildren.first { $0.node.tag == "#text" }
            } else if box.node === explicitSpan {
                explicitBox = box
            } else if box.node.tag == "b" {
                mixedBox = box
            }
        }
        // A color that depends on the parent follows: half of (128, 0, 128) and half white.
        let mixed = try #require(mixedBox?.styleChildren.first?.color)
        #expect(abs(mixed.x - 0.75) < 0.01 && abs(mixed.y - 0.5) < 0.01 && abs(mixed.z - 0.75) < 0.01)
        // Inheriting nested span and its #text child receive midpoint purple (128, 0, 128).
        let spanColor = try #require(inheritBox?.color)
        let textColor = try #require(inheritText?.color)
        #expect(abs(spanColor.x - (128.0 / 255.0)) < 0.02)
        #expect(abs(spanColor.z - (128.0 / 255.0)) < 0.02)
        #expect(abs(textColor.x - (128.0 / 255.0)) < 0.02)
        #expect(abs(textColor.z - (128.0 / 255.0)) < 0.02)
        // Explicit child keeps its own green color.
        let ownColor = try #require(explicitBox?.color)
        #expect(ownColor.x < 0.01 && abs(ownColor.y - (128.0 / 255.0)) < 0.02)

        // Paint-only attribute update changing host's base cursor must NOT clobber animated inherited cursor/color.
        host.attributes["data-flag"] = "1"
        #expect(layout.updateAttributeStyles() == .paint)
        #expect(inheritBox?.style["cursor"] == "pointer")
        #expect(inheritText?.style["cursor"] == "pointer")
        #expect(abs((inheritText?.color.z ?? 0) - (128.0 / 255.0)) < 0.02)
        #expect(mixedBox?.color == mixed)

        // When the non-filling animation finishes, nested span and #text restore cleanly to base values.
        clock.withLock { $0 = start + .seconds(2) }
        #expect(layout.refreshAnimatedStyles() == .rebuild)
        let restoredSpan = try #require(inheritBox?.color)
        let restoredText = try #require(inheritText?.color)
        #expect(abs(restoredSpan.x - 1.0) < 0.02 && restoredSpan.z < 0.02)
        #expect(abs(restoredText.x - 1.0) < 0.02 && restoredText.z < 0.02)
        #expect(mixedBox?.color == Color(1, 0.5, 0.5, 1))
        #expect(inheritBox?.style["cursor"] == "wait")
        #expect(inheritText?.style["cursor"] == "wait")
    }

    @Test func fontSizesWithoutALengthOfTheirOwnFollowAnAnimatedParent() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: "<div>x<code>x</code><small>x<tt>x</tt></small><i>x</i><b>x</b></div>",
            css: """
                @keyframes grow { to { font-size: 40px } }
                div { animation: grow 1s linear 1s }
                div[title] { background-color: red }
                i { font: 2em monospace }
                b { font-size: 20px }
                """,
            timeline: timeline
        )
        func expectSizes(_ expected: [String: Double], sourceLocation: SourceLocation = #_sourceLocation) {
            layout.root.visitStyleTree { box in
                guard let size = expected[box.node.tag] else { return }
                for size in [box.fontSize - size, (box.styleChildren.first?.fontSize ?? 0) - size] {
                    #expect(abs(size) < 1e-6, "\(box.node.tag)", sourceLocation: sourceLocation)
                }
            }
        }
        // A lone monospace family scales only a size that comes from the default.
        let initial = ["div": 16, "code": 13, "small": 16 / 1.2, "tt": 13 / 1.2, "i": 26, "b": 20]
        expectSizes(initial)

        // Halfway from 16px to 40px.
        clock.withLock { $0 = start + .milliseconds(1500) }
        #expect(layout.refreshAnimatedStyles() == .rebuild)
        let middle = ["div": 28, "code": 28, "small": 28 / 1.2, "tt": 28 / 1.2, "i": 56, "b": 20]
        expectSizes(middle)
        let host = try #require(document.descendants.first { $0.tag == "div" })
        host.attributes["title"] = ""
        #expect(layout.updateAttributeStyles() == .paint)
        expectSizes(middle)

        clock.withLock { $0 = start + .seconds(3) }
        #expect(layout.refreshAnimatedStyles() == .rebuild)
        expectSizes(initial)
    }

    @Test func animatedFilterContainingBlockTriggersRelayoutAndClipPathInvalidatesTextIndex() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: """
                <div id='host'><div id='fixed'></div></div>
                <div id='clipped'>Hello</div>
                """,
            css: """
                body { margin: 0 }
                @keyframes blurIn { from { filter: none } to { filter: blur(4px) } }
                @keyframes hideClip {
                  from { clip-path: inset(0px) }
                  to { clip-path: inset(0px 0px 100px 0px) }
                }
                #host { width: 120px; height: 60px; margin-top: 20px; animation: blurIn 1s linear 100ms }
                #fixed { position: fixed; top: 0; left: 0; width: 20px; height: 20px }
                #clipped { width: 100px; height: 100px; animation: hideClip 1s linear forwards }
                """,
            timeline: timeline
        )

        let beforeSelection = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: beforeSelection) == "Hello")

        // At t = 600ms: #host enters active phase (`filter: blur(2px)`), flipping
        // establishesFixedContainingBlock from false -> true on an ancestor of a position: fixed child.
        clock.withLock { $0 = start + .milliseconds(600) }
        #expect(layout.refreshAnimatedStyles() == .rebuild)
        let host = try #require(document.descendants.first { $0["id"] == "host" })
        var hostBox: Box?
        layout.root.visitStyleTree { if $0.node === host { hostBox = $0 } }
        #expect(hostBox?.establishesFixedContainingBlock == true)

        // Populate textIndex again while #clipped still shows the top 40px containing "Hello".
        let midSelection = try #require(layout.selectAllText())
        #expect(layout.selectedText(in: midSelection) == "Hello")
        #expect(!layout.selectionRects(for: midSelection, scroll: 0).isEmpty)

        // At t = 1000ms: #host remains blurred while #clipped clips its entire 100px height ->
        // paint-only refresh must clear textIndex so selection rects & text hit-testing update.
        clock.withLock { $0 = start + .milliseconds(1000) }
        #expect(layout.refreshAnimatedStyles() == .paint)
        #expect(layout.selectionRects(for: midSelection, scroll: 0).isEmpty)

        // At t = 1200ms: #host's non-filling filter animation ends and restores filter to none ->
        // establishesFixedContainingBlock flips back to false and triggers .rebuild.
        clock.withLock { $0 = start + .milliseconds(1200) }
        #expect(layout.refreshAnimatedStyles() == .rebuild)
        #expect(hostBox?.establishesFixedContainingBlock == false)
    }

    @Test func stackedAnimationsApplyCompositionAcrossCompositedAndMainThreadProperties() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: "<div id='op'></div><div id='trAdd'></div><div id='trAcc'></div><div id='ml'></div>",
            css: """
                body { margin: 0 }
                @keyframes opBase { from { opacity: 0.2 } to { opacity: 0.2 } }
                @keyframes opAdd { from { opacity: 0.3 } to { opacity: 0.3 } }
                @keyframes opAcc { from { opacity: 0.2 } to { opacity: 0.2 } }
                @keyframes scBase { from { transform: scale(2) } to { transform: scale(2) } }
                @keyframes scMore { from { transform: scale(3) } to { transform: scale(3) } }
                @keyframes mlBase { from { margin-left: 10px } to { margin-left: 10px } }
                @keyframes mlAdd { from { margin-left: 20px } to { margin-left: 20px } }
                @keyframes mlAcc { from { margin-left: 5px } to { margin-left: 5px } }
                #op {
                  animation: opBase 1s linear forwards, opAdd 1s linear forwards, opAcc 1s linear forwards;
                  animation-composition: replace, add, accumulate;
                }
                #trAdd {
                  width: 10px; height: 10px;
                  animation: scBase 1s linear forwards, scMore 1s linear forwards;
                  animation-composition: replace, add;
                }
                #trAcc {
                  width: 10px; height: 10px;
                  animation: scBase 1s linear forwards, scMore 1s linear forwards;
                  animation-composition: replace, accumulate;
                }
                #ml {
                  width: 10px; height: 10px;
                  animation: mlBase 1s linear forwards, mlAdd 1s linear forwards, mlAcc 1s linear forwards;
                  animation-composition: replace, add, accumulate;
                }
                """,
            timeline: timeline
        )

        clock.withLock { $0 = start + .milliseconds(500) }
        _ = layout.refreshAnimatedStyles()

        let opNode = try #require(document.descendants.first { $0["id"] == "op" })
        let trAddNode = try #require(document.descendants.first { $0["id"] == "trAdd" })
        let trAccNode = try #require(document.descendants.first { $0["id"] == "trAcc" })
        let mlNode = try #require(document.descendants.first { $0["id"] == "ml" })

        let opStyle = timeline.computedStyle(for: opNode, pseudo: nil, base: [:])
        let opValue = try #require(opStyle["opacity"].flatMap(Double.init))
        #expect(abs(opValue - 0.7) < 1e-6)

        let trAddStyle = timeline.computedStyle(for: trAddNode, pseudo: nil, base: [:])
        #expect(trAddStyle["transform"] == "matrix(6, 0, 0, 6, 0, 0)")

        let trAccStyle = timeline.computedStyle(for: trAccNode, pseudo: nil, base: [:])
        #expect(trAccStyle["transform"] == "matrix(4, 0, 0, 4, 0, 0)")

        let mlStyle = timeline.computedStyle(for: mlNode, pseudo: nil, base: [:])
        #expect(mlStyle["margin-left"] == "35px")
    }

    @Test func startingStyleSeedsEntryTransitionsAndSkipsMatchingValues() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: "<div id='enter'></div><div id='same'></div><div id='toggle' class='hidden'></div>",
            css: """
                body { margin: 0 }
                #enter {
                  width: 10px; height: 10px;
                  opacity: 1;
                  transition: opacity 1s linear;
                  @starting-style { opacity: 0; }
                }
                #same {
                  width: 10px; height: 10px;
                  opacity: 0.5;
                  transition: opacity 1s linear;
                  @starting-style { opacity: 0.5; }
                }
                #toggle {
                  width: 10px; height: 10px;
                  opacity: 1;
                  transition: opacity 1s linear;
                }
                #toggle.hidden { display: none; }
                @starting-style {
                  #toggle { opacity: 0; }
                }
                """,
            timeline: timeline
        )

        let enterNode = try #require(document.descendants.first { $0["id"] == "enter" })
        let sameNode = try #require(document.descendants.first { $0["id"] == "same" })
        let toggleNode = try #require(document.descendants.first { $0["id"] == "toggle" })

        // At t = 500ms, #enter is halfway from starting opacity 0 -> 1.
        clock.withLock { $0 = start + .milliseconds(500) }
        _ = layout.refreshAnimatedStyles()
        let enterOp = try #require(
            timeline.computedStyle(for: enterNode, pseudo: nil, base: ["opacity": "1"])["opacity"]
                .flatMap(Double.init)
        )
        #expect(abs(enterOp - 0.5) < 0.05)

        // Matching starting-style and after-change style starts no transition.
        #expect(timeline.activeAnimations(for: sameNode).isEmpty)

        // Toggling display: none -> block starts a fresh @starting-style entry transition.
        toggleNode.attributes["class"] = nil
        let toggleStart = start + .milliseconds(600)
        clock.withLock { $0 = toggleStart }
        let sheet = StyleSheet(
            """
            body { margin: 0 }
            #enter {
              width: 10px; height: 10px;
              opacity: 1;
              transition: opacity 1s linear;
              @starting-style { opacity: 0; }
            }
            #same {
              width: 10px; height: 10px;
              opacity: 0.5;
              transition: opacity 1s linear;
              @starting-style { opacity: 0.5; }
            }
            #toggle {
              width: 10px; height: 10px;
              opacity: 1;
              transition: opacity 1s linear;
            }
            #toggle.hidden { display: none; }
            @starting-style {
              #toggle { opacity: 0; }
            }
            """,
            viewportWidth: 200
        )
        let rebuilt = makeEngine(document, sheet: sheet, timeline: timeline)
        #expect(timeline.activeAnimations(for: toggleNode).count == 1)
        clock.withLock { $0 = toggleStart + .milliseconds(500) }
        _ = rebuilt.refreshAnimatedStyles()
        let toggleOp = try #require(
            timeline.computedStyle(for: toggleNode, pseudo: nil, base: ["opacity": "1"])["opacity"]
                .flatMap(Double.init)
        )
        #expect(abs(toggleOp - 0.5) < 0.05)
    }

    @Test("transition-behavior: allow-discrete animates discrete properties and skips under normal")
    func allowDiscretePropertyTransition() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let css = """
            body { margin: 0 }
            #disc { text-align: left; transition: text-align 1s linear allow-discrete; }
            #disc.alt { text-align: right; }
            #norm { text-align: left; transition: text-align 1s linear normal; }
            #norm.alt { text-align: right; }
            """
        let (document, sheet, layout) = makeLayout(
            html: "<div id='disc'>a</div><div id='norm'>b</div>",
            css: css,
            timeline: timeline
        )
        let disc = try #require(document.descendants.first { $0["id"] == "disc" })
        let norm = try #require(document.descendants.first { $0["id"] == "norm" })

        disc.attributes["class"] = "alt"
        norm.attributes["class"] = "alt"
        _ = makeEngine(document, sheet: sheet, timeline: timeline)

        // Default `normal` skips discrete transition; `allow-discrete` runs.
        #expect(timeline.activeAnimations(for: norm).isEmpty)
        #expect(timeline.activeAnimations(for: disc).count == 1)

        // Before 50% progress, computed style holds initial value `left`.
        clock.withLock { $0 = start + .milliseconds(400) }
        #expect(
            timeline.computedStyle(for: disc, pseudo: nil, base: ["text-align": "right"])["text-align"]
                == "left"
        )
        // At/after 50% progress, computed style flips to `right`.
        clock.withLock { $0 = start + .milliseconds(550) }
        #expect(
            timeline.computedStyle(for: disc, pseudo: nil, base: ["text-align": "right"])["text-align"]
                == "right"
        )
        _ = layout
    }

    @Test("display: block -> none exit transition holds block until completion and supports reversal")
    func allowDiscreteDisplayExitAndReversal() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let css = """
            body { margin: 0 }
            #exit {
              display: block;
              opacity: 1;
              transition: display 1s linear allow-discrete, opacity 1s linear;
            }
            #exit.hidden { display: none; opacity: 0; }
            #skip {
              display: block;
              opacity: 1;
              transition: display 1s linear normal, opacity 1s linear;
            }
            #skip.hidden { display: none; opacity: 0; }
            """
        let (document, sheet, _) = makeLayout(
            html: "<div id='exit'>x</div><div id='skip'>y</div>",
            css: css,
            timeline: timeline
        )
        let exitNode = try #require(document.descendants.first { $0["id"] == "exit" })
        let skipNode = try #require(document.descendants.first { $0["id"] == "skip" })

        // Trigger display: block -> none on both elements and rebuild layout tree.
        exitNode.attributes["class"] = "hidden"
        skipNode.attributes["class"] = "hidden"
        _ = makeEngine(document, sheet: sheet, timeline: timeline)

        // Default `normal` cancels/skips exit transition; `allow-discrete` keeps display: block alive.
        #expect(timeline.activeAnimations(for: skipNode).isEmpty)
        #expect(timeline.activeAnimations(for: exitNode).count == 2)

        clock.withLock { $0 = start + .milliseconds(500) }
        let midStyle = timeline.computedStyle(
            for: exitNode,
            pseudo: nil,
            base: ["display": "none", "opacity": "0"]
        )
        #expect(midStyle["display"] == "block")
        let midOpacity = try #require(midStyle["opacity"].flatMap(Double.init))
        #expect(abs(midOpacity - 0.5) < 0.05)

        // After completion (1.0s), display becomes none and exit state cleans up on next update.
        clock.withLock { $0 = start + .milliseconds(1000) }
        let endStyle = timeline.computedStyle(
            for: exitNode,
            pseudo: nil,
            base: ["display": "none", "opacity": "0"]
        )
        #expect(endStyle["display"] == "none")
        _ = makeEngine(document, sheet: sheet, timeline: timeline)
        #expect(timeline.activeAnimations(for: exitNode).isEmpty)

        // Start a second exit transition and reverse back to block mid-flight.
        let reverseStart = start + .milliseconds(1200)
        clock.withLock { $0 = reverseStart }
        exitNode.attributes["class"] = nil
        _ = makeEngine(document, sheet: sheet, timeline: timeline)
        exitNode.attributes["class"] = "hidden"
        let exitStart = reverseStart + .milliseconds(100)
        clock.withLock { $0 = exitStart }
        _ = makeEngine(document, sheet: sheet, timeline: timeline)
        #expect(timeline.activeAnimations(for: exitNode).count == 2)

        clock.withLock { $0 = exitStart + .milliseconds(500) }
        exitNode.attributes["class"] = nil
        timeline.updateStyle(
            for: exitNode,
            pseudo: nil,
            style: sheet.style(for: exitNode, inheriting: [:], containers: [], rootFontSize: 16),
            sheet: sheet
        )
        let reversedStyle = timeline.computedStyle(
            for: exitNode,
            pseudo: nil,
            base: ["display": "block", "opacity": "1"]
        )
        #expect(reversedStyle["display"] == "block")
        let reversedOpacity = try #require(reversedStyle["opacity"].flatMap(Double.init))
        #expect(reversedOpacity > 0.3 && reversedOpacity < 0.7)
    }

    @Test("scroll-driven animations sample from scroll offsets without idle wall-clock timers")
    func scrollDrivenAnimations() throws {
        let start = ContinuousClock.now
        let timeline = DocumentTimeline(now: { start })
        let (document, _, layout) = makeLayout(
            html: """
                <div id="spacer">
                  <div id="root-anim"></div>
                  <div id="named-scroller">
                    <div id="named-anim"></div>
                  </div>
                  <div id="none-anim"></div>
                  <div id="missing-anim"></div>
                </div>
                """,
            css: """
                body { margin: 0 }
                #spacer { height: 560px; }
                @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
                #root-anim { width: 40px; height: 20px; opacity: 0; background: red;
                             animation: fade linear; animation-timeline: scroll(root block); }
                #named-scroller { height: 100px; overflow: auto; scroll-timeline: --panel y; }
                #named-anim { width: 40px; height: 300px; opacity: 0; background: blue;
                              animation: fade linear; animation-timeline: --panel;
                              animation-range: 25% 75%; }
                #none-anim { width: 40px; height: 20px; opacity: 0.2;
                             animation: fade linear; animation-timeline: none; }
                #missing-anim { width: 40px; height: 20px; opacity: 0.3;
                                animation: fade linear; animation-timeline: --does-not-exist; }
                """,
            timeline: timeline
        )

        func opacity(of id: String) throws -> Double {
            let node = try #require(document.descendants.first { $0["id"] == id })
            let style = timeline.computedStyle(for: node, pseudo: nil, base: ["opacity": "0"])
            return try #require(style["opacity"].flatMap(Double.init))
        }

        // Viewport height is 160, content height is 560 -> max root scroll = 400.
        layout.refreshScrollTimelines(scroll: 0)
        #expect(timeline.nextStyleTick == nil)
        #expect(abs(try opacity(of: "root-anim") - 0.0) < 0.01)
        let list0 = layout.paint(scroll: 0).displayList
        #expect(!list0.sampled(at: start).needsFrame)

        layout.refreshScrollTimelines(scroll: 200)
        #expect(abs(try opacity(of: "root-anim") - 0.5) < 0.01)
        #expect(!layout.paint(scroll: 200).displayList.sampled(at: start).needsFrame)

        layout.refreshScrollTimelines(scroll: 400)
        #expect(abs(try opacity(of: "root-anim") - 1.0) < 0.01)

        // Named scroll-timeline on element with animation-range: 25% 75% (maxScroll = 200 -> [50, 150]).
        func findBox(_ id: String, in box: Box) -> Box? {
            if box.node["id"] == id { return box }
            for child in box.children {
                if let found = findBox(id, in: child) { return found }
            }
            return nil
        }
        let scrollerBox = try #require(findBox("named-scroller", in: layout.root))
        scrollerBox.setScrollOffset(CGPoint(x: 0, y: 100))
        layout.refreshScrollTimelines(scroll: 0)
        #expect(abs(try opacity(of: "named-anim") - 0.5) < 0.01)

        // animation-timeline: none and missing named timeline remain inactive.
        let noneNode = try #require(document.descendants.first { $0["id"] == "none-anim" })
        let missingNode = try #require(document.descendants.first { $0["id"] == "missing-anim" })
        #expect(
            timeline.computedStyle(for: noneNode, pseudo: nil, base: ["opacity": "0.2"])["opacity"] == "0.2"
        )
        #expect(
            timeline.computedStyle(for: missingNode, pseudo: nil, base: ["opacity": "0.3"])["opacity"]
                == "0.3"
        )
        #expect(timeline.nextStyleTick == nil)
    }

    @Test(
        "view() and named view-timeline sample subject visibility across cover/entry/contain/exit and insets"
    )
    func viewTimelinePipelineSampling() throws {
        let start = ContinuousClock.now
        let timeline = DocumentTimeline(now: { start })
        let (document, _, layout) = makeLayout(
            html: """
                <div id="top"></div>
                <div id="cover-box"></div>
                <div id="entry-box"></div>
                <div id="contain-box"></div>
                <div id="exit-box"></div>
                <div id="inset-subject"><div id="inset-child"></div></div>
                <div id="asym-subject"><div id="asym-child"></div></div>
                <div id="bottom"></div>
                """,
            css: """
                body { margin: 0 }
                @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
                #top { height: 240px; }
                #cover-box, #entry-box, #contain-box, #exit-box, #inset-subject, #asym-subject {
                    position: absolute; left: 0; top: 240px; width: 40px; height: 80px; opacity: 0;
                    animation: fade linear;
                }
                #cover-box { animation-timeline: view(); animation-range: cover; }
                #entry-box { animation-timeline: view(); animation-range: entry; }
                #contain-box { animation-timeline: view(); animation-range: contain; }
                #exit-box { animation-timeline: view(); animation-range: exit; }
                #inset-subject { view-timeline: --inset-subj y 20px 20px; animation: none; opacity: 1; }
                #inset-child { width: 20px; height: 20px; opacity: 0;
                               animation: fade linear; animation-timeline: --inset-subj; animation-range: cover; }
                #asym-subject { view-timeline: --asym-subj y 40px 10px; animation: none; opacity: 1; }
                #asym-child { width: 20px; height: 20px; opacity: 0;
                              animation: fade linear; animation-timeline: --asym-subj; animation-range: cover; }
                #bottom { height: 600px; }
                """,
            timeline: timeline
        )

        func opacity(of id: String) throws -> Double {
            let node = try #require(document.descendants.first { $0["id"] == id })
            let style = timeline.computedStyle(for: node, pseudo: nil, base: ["opacity": "0"])
            return try #require(style["opacity"].flatMap(Double.init))
        }

        // Viewport height = 160, subject = [240, 320] (size 80):
        // cover = [80, 320], entry = [80, 160], contain = [160, 240], exit = [240, 320].
        // With inset 20px 20px: cover = [100, 300] (midpoint = 200).
        layout.refreshScrollTimelines(scroll: 80)
        #expect(timeline.nextStyleTick == nil)
        #expect(abs(try opacity(of: "cover-box") - 0.0) < 0.01)
        #expect(abs(try opacity(of: "entry-box") - 0.0) < 0.01)
        #expect(abs(try opacity(of: "contain-box") - 0.0) < 0.01)
        #expect(abs(try opacity(of: "inset-child") - 0.0) < 0.01)

        layout.refreshScrollTimelines(scroll: 120)
        #expect(abs(try opacity(of: "entry-box") - 0.5) < 0.01)
        #expect(abs(try opacity(of: "inset-child") - 0.1) < 0.01)

        layout.refreshScrollTimelines(scroll: 200)
        #expect(abs(try opacity(of: "cover-box") - 0.5) < 0.01)
        #expect(abs(try opacity(of: "entry-box") - 1.0) < 0.01)
        #expect(abs(try opacity(of: "contain-box") - 0.5) < 0.01)
        #expect(abs(try opacity(of: "exit-box") - 0.0) < 0.01)
        #expect(abs(try opacity(of: "inset-child") - 0.5) < 0.01)

        layout.refreshScrollTimelines(scroll: 280)
        #expect(abs(try opacity(of: "contain-box") - 1.0) < 0.01)
        #expect(abs(try opacity(of: "exit-box") - 0.5) < 0.01)
        #expect(abs(try opacity(of: "inset-child") - 0.9) < 0.01)

        layout.refreshScrollTimelines(scroll: 320)
        #expect(abs(try opacity(of: "cover-box") - 1.0) < 0.01)
        #expect(abs(try opacity(of: "exit-box") - 1.0) < 0.01)
        #expect(abs(try opacity(of: "inset-child") - 1.0) < 0.01)

        // The subject enters at the bottom inset and leaves at the top inset.
        // Cover spans 240 - (160 - 10) = 90 through 320 - 40 = 280.
        layout.refreshScrollTimelines(scroll: 90)
        #expect(abs(try opacity(of: "asym-child") - 0.0) < 0.01)
        layout.refreshScrollTimelines(scroll: 185)
        #expect(abs(try opacity(of: "asym-child") - 0.5) < 0.01)
        layout.refreshScrollTimelines(scroll: 280)
        #expect(abs(try opacity(of: "asym-child") - 1.0) < 0.01)
        #expect(timeline.nextStyleTick == nil)
    }

    @Test func staticInitialLoadPreservesTransitionBaselinesAndDeclarationParsing() throws {
        // Zero-allocation declaration predicates handle case variants, lists, and zero times.
        var style = ComputedStyle()
        #expect(!DocumentTimeline.hasAnimationName(style))
        #expect(!DocumentTimeline.hasActiveTransitionDeclaration(style))

        style["animation-name"] = "none"
        #expect(!DocumentTimeline.hasAnimationName(style))
        style["animation-name"] = "NONE"
        #expect(!DocumentTimeline.hasAnimationName(style))
        style["animation-name"] = "None"
        #expect(!DocumentTimeline.hasAnimationName(style))
        style["animation-name"] = "slide"
        #expect(DocumentTimeline.hasAnimationName(style))
        style["animation-name"] = "none, slide"
        #expect(DocumentTimeline.hasAnimationName(style))

        var trStyle = ComputedStyle()
        trStyle["transition-duration"] = "0s, 0MS, 0"
        trStyle["transition-delay"] = " 0S , 0ms "
        #expect(!DocumentTimeline.hasActiveTransitionDeclaration(trStyle))
        trStyle["transition-duration"] = "0s, 200ms"
        #expect(DocumentTimeline.hasActiveTransitionDeclaration(trStyle))
        trStyle["transition-property"] = " None "
        #expect(!DocumentTimeline.hasActiveTransitionDeclaration(trStyle))
        trStyle["transition-property"] = "opacity"
        #expect(DocumentTimeline.hasActiveTransitionDeclaration(trStyle))
        trStyle["transition-duration"] = "0s"
        trStyle["transition-delay"] = "100ms"
        #expect(DocumentTimeline.hasActiveTransitionDeclaration(trStyle))
        trStyle["transition-delay"] = "calc(0s + 100ms)"
        #expect(DocumentTimeline.hasActiveTransitionDeclaration(trStyle))

        // Static elements on initial load (no rules, animation: NONE, zero transitions,
        // and transition rule without @starting-style) still record full baselines so
        // subsequent transitions interpolate from their initial computed values and reference box.
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, sheet, initialLayout) = makeLayout(
            html: "<div id='plain'></div><div id='idle-tr'></div><div id='none-anim'></div>",
            css: """
                body { margin: 0 }
                #plain { width: 100px; height: 20px; opacity: 1; transform: translateX(0px); }
                #plain.moved {
                  width: 200px; opacity: 0; transform: translateX(50%);
                  transition: width 1s linear, opacity 1s linear, transform 1s linear;
                }
                #idle-tr { width: 40px; height: 20px; opacity: 1; transition: opacity 1s linear; }
                #idle-tr.dim { opacity: 0.2; }
                #none-anim {
                  width: 60px; height: 20px;
                  animation-name: NONE;
                  transition-duration: 0s, 0ms;
                }
                #none-anim.grown { width: 120px; transition: width 1s linear; }
                """,
            timeline: timeline
        )

        #expect(timeline.activeAnimations().isEmpty)
        #expect(timeline.nextStyleTick == nil)
        #expect(timeline.nextDeadline == nil)

        let plain = try #require(document.descendants.first { $0["id"] == "plain" })
        let idleTr = try #require(document.descendants.first { $0["id"] == "idle-tr" })
        let noneAnim = try #require(document.descendants.first { $0["id"] == "none-anim" })

        plain.attributes["class"] = "moved"
        idleTr.attributes["class"] = "dim"
        noneAnim.attributes["class"] = "grown"
        let updated = makeEngine(document, sheet: sheet, timeline: timeline)

        #expect(timeline.activeAnimations(for: plain).count == 3)
        #expect(timeline.activeAnimations(for: idleTr).count == 1)
        #expect(timeline.activeAnimations(for: noneAnim).count == 1)

        clock.withLock { $0 = start + .milliseconds(500) }
        // Before refreshAnimatedStyles relays out width to 150px, referenceBox is still the 100px
        // box captured after static initial load -> 50% is 50px, midpoint 25px.
        let preReflowTransform = timeline.computedStyle(for: plain, pseudo: nil, base: [:])["transform"]
        #expect(preReflowTransform == "matrix(1, 0, 0, 1, 25, 0)")

        #expect(updated.refreshAnimatedStyles() == .rebuild)
        let plainStyle = timeline.computedStyle(for: plain, pseudo: nil, base: [:])
        #expect(plainStyle["width"] == "150px")
        let plainOpacity = try #require(plainStyle["opacity"].flatMap(Double.init))
        #expect(abs(plainOpacity - 0.5) < 0.01)
        // After refreshAnimatedStyles, referenceBox width is 150px -> 50% is 75px, midpoint 37.5px.
        #expect(plainStyle["transform"] == "matrix(1, 0, 0, 1, 37.5, 0)")

        let idleOpacity = try #require(
            timeline.computedStyle(for: idleTr, pseudo: nil, base: ["opacity": "0.2"])["opacity"]
                .flatMap(Double.init)
        )
        #expect(abs(idleOpacity - 0.6) < 0.01)
        #expect(timeline.computedStyle(for: noneAnim, pseudo: nil, base: [:])["width"] == "90px")
        _ = initialLayout
    }

    @Test func staticInitialLoadSupportsInheritedAnimatedCustomPropertiesAndLateWebAnimations() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, _, layout) = makeLayout(
            html: """
                <section id='host'><div id='child'></div></section>
                <article id='css-host'><div id='css-child'></div></article>
                """,
            css: """
                body { margin: 0 }
                @property --shift { syntax: "<length>"; inherits: true; initial-value: 10px; }
                @property --own { syntax: "<length>"; inherits: false; initial-value: 4px; }
                @keyframes slideVar { from { --shift: 20px; --own: 20px } to { --shift: 100px; --own: 100px } }
                div { margin-left: var(--shift); padding-left: var(--own); width: 20px; height: 10px; }
                #css-host { animation: slideVar 1s linear forwards; }
                """,
            timeline: timeline
        )

        let host = try #require(document.descendants.first { $0["id"] == "host" })
        let child = try #require(document.descendants.first { $0["id"] == "child" })
        let cssChild = try #require(document.descendants.first { $0["id"] == "css-child" })

        // #host and #child started completely static on initial load, while #css-child inherited
        // --shift from its animated parent.
        #expect(timeline.activeAnimations(for: host).isEmpty)
        let initialFrames = layout.paint(scroll: 0).frames
        #expect(initialFrames[ObjectIdentifier(child)]?.minX == 10)
        #expect(initialFrames[ObjectIdentifier(cssChild)]?.minX == 20)

        // Attach a late Web Animation on a registered @property to the previously static #host;
        // lazy sheet registration attachment must interpolate <length> and propagate --shift to #child.
        let effect = CSSAnimationEffect(
            name: "",
            properties: [
                "--shift": [
                    CSSKeyframeStop(offset: 0, value: "10px"),
                    CSSKeyframeStop(offset: 1, value: "90px"),
                ],
                "--own": [
                    CSSKeyframeStop(offset: 0, value: "10px"),
                    CSSKeyframeStop(offset: 1, value: "90px"),
                ],
            ],
            duration: 1.0,
            timing: .linear,
            fill: .forwards
        )
        let web = timeline.addWebAnimation(on: host, effect: effect, id: "late-var")

        clock.withLock { $0 = start + .milliseconds(500) }
        #expect(layout.refreshAnimatedStyles() == .rebuild)
        let midFrames = layout.paint(scroll: 0).frames
        // #child inherits animated --shift (50px) while non-inherited --own stays at initial 4px.
        #expect(abs((midFrames[ObjectIdentifier(child)]?.minX ?? -1) - 50) < 0.5)
        #expect(abs((midFrames[ObjectIdentifier(child)]?.width ?? -1) - 24) < 0.5)
        #expect(abs((midFrames[ObjectIdentifier(cssChild)]?.minX ?? -1) - 60) < 0.5)

        // Canceling restores static #child back to 10px cleanly.
        #expect(timeline.cancel(web.handle))
        #expect(layout.refreshAnimatedStyles() == .rebuild)
        let restoredFrames = layout.paint(scroll: 0).frames
        #expect(abs((restoredFrames[ObjectIdentifier(child)]?.minX ?? -1) - 10) < 0.5)
    }

    @Test func staticInitialLoadPreservesStartingStyleDisplayExitAndPlaceholderTransitions() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, sheet, initialLayout) = makeLayout(
            html: """
                <div id='static'></div>
                <div id='entry'></div>
                <div id='non-matching-tr'></div>
                <div id='exit'></div>
                <input id='field' placeholder='hint'>
                """,
            css: """
                body { margin: 0 }
                #static { width: 20px; height: 20px; }
                #entry {
                  width: 20px; height: 20px; opacity: 1;
                  transition: opacity 1s linear;
                  @starting-style { opacity: 0; }
                }
                #non-matching-tr {
                  width: 20px; height: 20px; opacity: 1;
                  transition: opacity 1s linear;
                }
                #non-matching-tr.faded { opacity: 0.2; }
                #exit {
                  display: block; width: 20px; height: 20px; opacity: 1;
                  transition: display 1s linear allow-discrete, opacity 1s linear;
                }
                #exit.hidden { display: none; opacity: 0; }
                #field::placeholder { color: rgb(255, 0, 0); transition: color 1s linear; }
                #field.alt::placeholder { color: rgb(0, 0, 255); }
                """,
            timeline: timeline
        )

        let staticNode = try #require(document.descendants.first { $0["id"] == "static" })
        let entryNode = try #require(document.descendants.first { $0["id"] == "entry" })
        let nonMatchingTr = try #require(document.descendants.first { $0["id"] == "non-matching-tr" })
        let exitNode = try #require(document.descendants.first { $0["id"] == "exit" })
        let fieldNode = try #require(document.descendants.first { $0["id"] == "field" })

        #expect(timeline.activeAnimations(for: staticNode).isEmpty)
        #expect(timeline.activeAnimations(for: entryNode).count == 1)
        #expect(timeline.activeAnimations(for: nonMatchingTr).isEmpty)
        #expect(timeline.activeAnimations(for: exitNode).isEmpty)

        // Trigger transition on non-matching @starting-style sibling, display: none exit, and placeholder transition.
        nonMatchingTr.attributes["class"] = "faded"
        exitNode.attributes["class"] = "hidden"
        fieldNode.attributes["class"] = "alt"
        let updated = makeEngine(document, sheet: sheet, timeline: timeline)

        #expect(timeline.activeAnimations(for: nonMatchingTr).count == 1)
        #expect(timeline.activeAnimations(for: exitNode).count == 2)

        clock.withLock { $0 = start + .milliseconds(500) }
        _ = updated.refreshAnimatedStyles()
        let entryOpacity = try #require(
            timeline.computedStyle(for: entryNode, pseudo: nil, base: ["opacity": "1"])["opacity"]
                .flatMap(Double.init)
        )
        #expect(abs(entryOpacity - 0.5) < 0.05)

        let nonMatchingOpacity = try #require(
            timeline.computedStyle(for: nonMatchingTr, pseudo: nil, base: ["opacity": "0.2"])["opacity"]
                .flatMap(Double.init)
        )
        #expect(abs(nonMatchingOpacity - 0.6) < 0.05)

        let exitStyle = timeline.computedStyle(
            for: exitNode,
            pseudo: nil,
            base: ["display": "none", "opacity": "0"]
        )
        #expect(exitStyle["display"] == "block")
        let exitOpacity = try #require(exitStyle["opacity"].flatMap(Double.init))
        #expect(abs(exitOpacity - 0.5) < 0.05)

        let placeholderColor = timeline.computedStyle(
            for: fieldNode,
            pseudo: "placeholder",
            base: ["color": "rgb(0, 0, 255)"]
        )["color"]
        #expect(placeholderColor == "rgb(128, 0, 128)")
        _ = initialLayout
    }
}
