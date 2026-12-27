import Foundation
import Graphics
import HTML
import Synchronization
import Testing

@testable import CSS
@testable import DOM
@testable import Layout

@Suite("Timeline range keyframe selectors (Layout & Sampling)")
struct TimelineRangeKeyframesLayoutTests {
    private func renderLayout(
        html: String,
        css: String,
        viewport: CGSize = CGSize(width: 200, height: 160),
        timeline: DocumentTimeline
    ) -> (document: Node, layout: LayoutEngine) {
        let document = HTMLParser.parse(html)
        let sheet = LayoutEngine.styleSheet(
            css: "body { margin: 0; } " + css,
            scriptingEnabled: false,
            viewportWidth: viewport.width
        )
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
        let layout = LayoutEngine(prepared, timeline: timeline)
        return (document, layout)
    }

    @Test(
        "view() and named view-timeline resolve entry/contain/exit keyframes for opacity, transform, and main-thread properties"
    )
    func viewTimelineResolvesNamedKeyframes() throws {
        let now = ContinuousClock.now
        let timeline = DocumentTimeline(now: { now })
        // Viewport height = 160, subject = [240, 320] (size 80):
        // cover = [80, 320] (span 240)
        // entry = [80, 160] -> normalized [0, 1/3]
        // contain = [160, 240] -> normalized [1/3, 2/3]
        // exit = [240, 320] -> normalized [2/3, 1]
        let (document, layout) = renderLayout(
            html: """
                <div id="subject"></div>
                <div id="named-host"><div id="named-child"></div></div>
                <div id="narrow"></div>
                <div id="bottom"></div>
                """,
            css: """
                @keyframes fade-and-slide {
                    entry 0% { opacity: 0; margin-left: 0px; transform: translateX(0px); }
                    entry 100% { opacity: 1; margin-left: 60px; transform: translateX(100px); }
                    exit 0% { opacity: 1; margin-left: 60px; transform: translateX(100px); }
                    exit 100% { opacity: 0; margin-left: 0px; transform: translateX(0px); }
                }
                @keyframes contain-grow {
                    contain 0% { opacity: 0.2; }
                    contain 100% { opacity: 0.8; }
                }
                #subject, #named-host, #narrow {
                    position: absolute; left: 0; top: 240px; width: 40px; height: 80px;
                }
                #subject {
                    opacity: 0; margin-left: 0px;
                    animation: fade-and-slide linear;
                    animation-timeline: view();
                }
                #named-host { view-timeline: --card y; }
                #named-child {
                    width: 20px; height: 20px; opacity: 0;
                    animation: contain-grow linear;
                    animation-timeline: --card;
                }
                #narrow {
                    opacity: 0;
                    animation: fade-and-slide linear;
                    animation-timeline: view();
                    animation-range: entry 0% contain 100%;
                }
                #bottom { height: 600px; }
                """,
            timeline: timeline
        )

        func computed(_ id: String, _ prop: String, base: ComputedStyle) throws -> String {
            let node = try #require(document.descendants.first { $0["id"] == id })
            let style = timeline.computedStyle(for: node, pseudo: nil, base: base)
            return try #require(style[prop])
        }

        // scroll = 120 (mid-entry): subject opacity=0.5, margin-left=30px; narrow opacity=0.5.
        layout.refreshScrollTimelines(scroll: 120)
        #expect(abs((Double(try computed("subject", "opacity", base: ["opacity": "0"])) ?? -1) - 0.5) < 0.02)
        #expect(try computed("subject", "margin-left", base: ["margin-left": "0px"]) == "30px")
        #expect(abs((Double(try computed("narrow", "opacity", base: ["opacity": "0"])) ?? -1) - 0.5) < 0.02)

        // Verify composited transform sampler at scroll = 120 moves subject by +50px along X.
        let painted = layout.paint(scroll: 120)
        let subjectBox = try #require(layout.root.descendants.first { $0.node["id"] == "subject" })
        let samplerTransform = try #require(
            subjectBox.transformEffect?.sample(now, subjectBox.frame.size).transform
        )
        let mapped = samplerTransform.project(CGPoint(x: 0, y: 0)) ?? .zero
        #expect(abs(mapped.x - 50) < 0.5)
        _ = painted

        // scroll = 200 (mid-contain): subject holds opacity=1, margin-left=60px; named-child=0.5; narrow holds 1.0 (exit 100% excluded).
        layout.refreshScrollTimelines(scroll: 200)
        #expect(abs((Double(try computed("subject", "opacity", base: ["opacity": "0"])) ?? -1) - 1.0) < 0.02)
        #expect(try computed("subject", "margin-left", base: ["margin-left": "0px"]) == "60px")
        #expect(
            abs((Double(try computed("named-child", "opacity", base: ["opacity": "0"])) ?? -1) - 0.5) < 0.02
        )
        #expect(abs((Double(try computed("narrow", "opacity", base: ["opacity": "0"])) ?? -1) - 1.0) < 0.02)

        // scroll = 280 (mid-exit): subject fades back to opacity=0.5, margin-left=30px.
        layout.refreshScrollTimelines(scroll: 280)
        #expect(abs((Double(try computed("subject", "opacity", base: ["opacity": "0"])) ?? -1) - 0.5) < 0.02)
        #expect(try computed("subject", "margin-left", base: ["margin-left": "0px"]) == "30px")
    }

    @Test(
        "range-named keyframe stops are ignored on scroll() and document timelines without clobbering underlying styles"
    )
    func nonViewTimelinesIgnoreRangeNamedStops() throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let (document, layout) = renderLayout(
            html: """
                <div id="scroll-mixed"></div>
                <div id="scroll-range-only"></div>
                <div id="time-mixed"></div>
                <div id="bottom"></div>
                """,
            css: """
                @keyframes mixed {
                    from { opacity: 0; }
                    entry 50% { opacity: 0.95; }
                    to { opacity: 1; }
                }
                @keyframes range-only {
                    entry 0% { opacity: 0.1; transform: translateX(90px); }
                    entry 100% { opacity: 0.9; transform: translateX(180px); }
                }
                #scroll-mixed, #scroll-range-only, #time-mixed {
                    width: 40px; height: 40px;
                }
                #scroll-mixed {
                    opacity: 0;
                    animation: mixed linear;
                    animation-timeline: scroll(root);
                }
                #scroll-range-only {
                    opacity: 0.7;
                    transform: translateX(12px);
                    animation: range-only linear;
                    animation-timeline: scroll(root);
                }
                #time-mixed {
                    opacity: 0;
                    animation: mixed 1s linear forwards;
                }
                #bottom { height: 560px; }
                """,
            viewport: CGSize(width: 200, height: 160),
            timeline: timeline
        )

        // scroll() maxScroll = 680 - 160 = 520 (bottom + 3*40 = 680); scroll halfway -> 260.
        let halfScroll = max(0, layout.contentHeight - 160) / 2
        layout.refreshScrollTimelines(scroll: halfScroll)

        let scrollMixedNode = try #require(document.descendants.first { $0["id"] == "scroll-mixed" })
        let scrollMixedOpacity =
            Double(
                timeline.computedStyle(for: scrollMixedNode, pseudo: nil, base: ["opacity": "0"])["opacity"]
                    ?? ""
            )
            ?? -1
        #expect(abs(scrollMixedOpacity - 0.5) < 0.02)

        // Range-only keyframes on scroll() must leave underlying opacity (0.7) and transform (translateX(12px)) intact.
        let rangeOnlyNode = try #require(document.descendants.first { $0["id"] == "scroll-range-only" })
        let rangeOnlyStyle = timeline.computedStyle(
            for: rangeOnlyNode,
            pseudo: nil,
            base: ["opacity": "0.7", "transform": "translateX(12px)"]
        )
        #expect(abs((Double(rangeOnlyStyle["opacity"] ?? "") ?? -1) - 0.7) < 0.01)
        let rangeOnlyBox = try #require(
            layout.root.descendants.first { $0.node["id"] == "scroll-range-only" }
        )
        if let sample = rangeOnlyBox.transformEffect?.sample(start, rangeOnlyBox.frame.size) {
            let pt = sample.transform.project(CGPoint(x: 0, y: 0)) ?? .zero
            #expect(abs(pt.x - 12) < 0.5)
        }

        // Document timeline (time-based) at t = 0.5s ignores `entry 50% { opacity: 0.95 }` -> 0.5.
        clock.withLock { $0 = start.advanced(by: .milliseconds(500)) }
        let timeNode = try #require(document.descendants.first { $0["id"] == "time-mixed" })
        let timeOpacity =
            Double(
                timeline.computedStyle(for: timeNode, pseudo: nil, base: ["opacity": "0"])["opacity"] ?? ""
            )
            ?? -1
        #expect(abs(timeOpacity - 0.5) < 0.02)
    }
}

extension Box {
    fileprivate var descendants: [Box] {
        var result: [Box] = []
        var stack: [Box] = [self]
        while let current = stack.popLast() {
            result.append(current)
            for child in current.children.reversed() {
                stack.append(child)
            }
        }
        return result
    }
}
