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
        timeline: DocumentTimeline
    ) -> LayoutEngine {
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: viewport,
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets()
        )
        return LayoutEngine(prepared, timeline: timeline)
    }

    private func makeLayout(
        html: String,
        css: String,
        timeline: DocumentTimeline
    ) -> (document: Node, sheet: StyleSheet, layout: LayoutEngine) {
        let document = HTMLParser.parse(html)
        let sheet = LayoutEngine.styleSheet(
            css: css,
            scriptingEnabled: false,
            viewportWidth: viewport.width
        )
        let layout = makeEngine(document, sheet: sheet, timeline: timeline)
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

        // Verify getComputedStyle transform matrix matches Chrome 159 at 25%, 50%, 75%.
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
    }
}
