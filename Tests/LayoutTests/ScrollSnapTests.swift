import CoreGraphics
import DOM
import HTML
import Testing

@testable import Layout

@Suite("CSS Scroll Snap")
struct ScrollSnapTests {
    private let viewportSize = CGSize(width: 300, height: 200)

    private func makeLayout(_ html: String, css: String) -> (Node, LayoutEngine) {
        let document = HTMLParser.parse(html)
        let layout = LayoutEngine(document, css: css, viewport: viewportSize, images: [:], fonts: [:])
        return (document, layout)
    }

    @Test("parses scroll-snap-type, scroll-snap-align, and scroll-snap-stop")
    func parsesScrollSnapProperties() {
        #expect(ScrollSnapType("none") == .none)
        #expect(ScrollSnapType("y") == ScrollSnapType(axis: .y, strictness: .proximity))
        #expect(ScrollSnapType("x mandatory") == ScrollSnapType(axis: .x, strictness: .mandatory))
        #expect(ScrollSnapType("both proximity") == ScrollSnapType(axis: .both, strictness: .proximity))
        #expect(ScrollSnapType("block mandatory").snapsY(writingMode: "horizontal-tb"))
        #expect(ScrollSnapType("block mandatory").snapsX(writingMode: "vertical-rl"))
        #expect(ScrollSnapType("invalid") == .none)
        #expect(ScrollSnapType("x unknown") == .none)

        #expect(ScrollSnapAlign("start") == ScrollSnapAlign(block: .start, inline: .start))
        #expect(ScrollSnapAlign("center end") == ScrollSnapAlign(block: .center, inline: .end))
        #expect(ScrollSnapAlign("none") == .none)
        #expect(ScrollSnapAlign("bogus") == .none)

        #expect(ScrollSnapStop("always") == .always)
        #expect(ScrollSnapStop("normal") == .normal)
        #expect(ScrollSnapStop("") == .normal)
    }

    @Test("mandatory snapping chooses nearest start, center, or end alignment target")
    func mandatorySnapAlignments() throws {
        let (document, layout) = makeLayout(
            """
            <div id="scroller">
              <section id="s1"></section>
              <section id="s2"></section>
              <section id="s3"></section>
            </div>
            """,
            css: """
                body { margin: 0 }
                #scroller {
                  width: 200px;
                  height: 200px;
                  overflow-y: auto;
                  scroll-snap-type: y mandatory;
                }
                section { height: 150px }
                #s1 { scroll-snap-align: start }
                #s2 { scroll-snap-align: center }
                #s3 { scroll-snap-align: end }
                """
        )
        let scroller = try #require(document.descendants.first { $0["id"] == "scroller" })
        // s1 start = 0; s2 (150..300) center = 225 - 100 = 125; s3 (300..450) end = 450 - 200 = 250.
        let maxOffset = CGPoint(x: 0, y: 250)
        let port = CGSize(width: 200, height: 200)

        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: 0, y: 40),
                maxOffset: maxOffset,
                portSize: port
            ).y == 0
        )
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: 0, y: 110),
                maxOffset: maxOffset,
                portSize: port
            ).y == 125
        )
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: 0, y: 210),
                maxOffset: maxOffset,
                portSize: port
            ).y == 250
        )
    }

    @Test("proximity snapping only snaps within threshold and none disables snapping")
    func proximityAndNoneBehavior() throws {
        let (document, layout) = makeLayout(
            """
            <div id="prox">
              <div class="item"></div>
              <div class="item"></div>
              <div class="item"></div>
            </div>
            <div id="off">
              <div class="item"></div>
              <div class="item"></div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #prox { width: 200px; height: 200px; overflow-y: auto; scroll-snap-type: y proximity }
                #off { width: 200px; height: 200px; overflow-y: auto; scroll-snap-type: none }
                .item { height: 200px; scroll-snap-align: start }
                """
        )
        let prox = try #require(document.descendants.first { $0["id"] == "prox" })
        let off = try #require(document.descendants.first { $0["id"] == "off" })
        let port = CGSize(width: 200, height: 200)
        let maxOffset = CGPoint(x: 0, y: 400)

        // Within 30% (60px) of 200 snaps to 200.
        #expect(
            layout.snappedScrollOffset(
                for: prox,
                from: .zero,
                proposed: CGPoint(x: 0, y: 150),
                maxOffset: maxOffset,
                portSize: port
            ).y == 200
        )
        // Beyond 60px from both 0 and 200 leaves proposed offset intact.
        #expect(
            layout.snappedScrollOffset(
                for: prox,
                from: .zero,
                proposed: CGPoint(x: 0, y: 100),
                maxOffset: maxOffset,
                portSize: port
            ).y == 100
        )
        // scroll-snap-type: none never snaps.
        #expect(
            layout.snappedScrollOffset(
                for: off,
                from: .zero,
                proposed: CGPoint(x: 0, y: 190),
                maxOffset: CGPoint(x: 0, y: 200),
                portSize: port
            ).y == 190
        )
    }

    @Test("scroll-padding and scroll-margin offset snap positions")
    func scrollPaddingAndMargin() throws {
        let (document, layout) = makeLayout(
            """
            <div id="scroller">
              <div id="a"></div>
              <div id="b"></div>
              <div id="c"></div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #scroller {
                  width: 200px;
                  height: 200px;
                  overflow-y: auto;
                  scroll-snap-type: y mandatory;
                  scroll-padding-top: 20px;
                }
                #a, #b, #c { height: 200px; scroll-snap-align: start }
                #b { scroll-margin-top: 10px }
                """
        )
        let scroller = try #require(document.descendants.first { $0["id"] == "scroller" })
        // #b starts at y=200; scroll-margin-top=10 -> area.minY=190; scroll-padding-top=20 -> target=170.
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: 0, y: 160),
                maxOffset: CGPoint(x: 0, y: 400),
                portSize: CGSize(width: 200, height: 200)
            ).y == 170
        )
    }

    @Test("scroll-snap-stop: always prevents skipping past intermediate stops in either direction")
    func scrollSnapStopAlways() throws {
        let (document, layout) = makeLayout(
            """
            <div id="scroller">
              <div id="s0"></div>
              <div id="s1"></div>
              <div id="s2"></div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #scroller { width: 200px; height: 200px; overflow-y: auto; scroll-snap-type: y mandatory }
                #s0, #s1, #s2 { height: 200px; scroll-snap-align: start }
                #s1 { scroll-snap-stop: always }
                """
        )
        let scroller = try #require(document.descendants.first { $0["id"] == "scroller" })
        let port = CGSize(width: 200, height: 200)
        let maxOffset = CGPoint(x: 0, y: 400)

        // Forward from 0 to 400 must stop at s1 (200).
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: 0, y: 400),
                maxOffset: maxOffset,
                portSize: port
            ).y == 200
        )
        // Backward from 400 to 0 must stop at s1 (200).
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: CGPoint(x: 0, y: 400),
                proposed: .zero,
                maxOffset: maxOffset,
                portSize: port
            ).y == 200
        )
    }

    @Test("nested scroll containers isolate their snap areas and both-axis snapping works independently")
    func nestedIsolationAndBothAxes() throws {
        let (document, layout) = makeLayout(
            """
            <div id="outer">
              <div id="row">
                <div class="card"></div>
                <div class="card"></div>
                <div class="card"></div>
              </div>
              <div id="inner">
                <div id="leaked"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #outer {
                  width: 100px;
                  height: 100px;
                  overflow: auto;
                  scroll-snap-type: both mandatory;
                }
                #row { display: flex; width: 300px; height: 100px }
                .card { flex: 0 0 100px; height: 100px; scroll-snap-align: start }
                #inner { width: 100px; height: 100px; overflow: auto }
                #leaked { height: 200px; margin-top: 0; scroll-snap-align: start }
                """
        )
        let outer = try #require(document.descendants.first { $0["id"] == "outer" })
        // #row is at y=0 (height=100) so .card contributes snap targets x={0,100,200} and y=0.
        // #inner starts at y=100; if #leaked (at y=100 inside #inner) leaked into #outer,
        // proposed y=70 would snap to 100 instead of 0.
        let snapped = layout.snappedScrollOffset(
            for: outer,
            from: .zero,
            proposed: CGPoint(x: 130, y: 70),
            maxOffset: CGPoint(x: 200, y: 100),
            portSize: CGSize(width: 100, height: 100)
        )
        #expect(snapped.x == 100)
        #expect(snapped.y == 0)
    }

    @Test("viewport scroll-snap propagates from html and clamps targets to reachable range")
    func viewportPropagationAndClamping() {
        let (_, layout) = makeLayout(
            """
            <div id="top"></div>
            <div id="bottom"></div>
            """,
            css: """
                html { scroll-snap-type: y mandatory }
                body { margin: 0 }
                #top, #bottom { height: 200px; scroll-snap-align: start }
                """
        )
        // contentHeight = 400, viewport = 200 -> maxOffset = 200.
        #expect(layout.viewportScrollSnapType == ScrollSnapType(axis: .y, strictness: .mandatory))
        #expect(layout.snappedViewportScrollOffset(from: 0, proposed: 130, viewportSize: viewportSize) == 200)
        #expect(layout.snappedViewportScrollOffset(from: 0, proposed: 50, viewportSize: viewportSize) == 0)
        #expect(layout.snappedViewportScrollOffset(from: 0, proposed: 999, viewportSize: viewportSize) == 200)

        let (_, paddedLayout) = makeLayout(
            """
            <div id="top"></div>
            <div id="bottom"></div>
            """,
            css: """
                html { scroll-snap-type: y mandatory; scroll-padding-top: 20px }
                body { margin: 0 }
                #top, #bottom { height: 200px; scroll-snap-align: start }
                """
        )
        // #bottom starts at y=200; scroll-padding-top=20 -> target=180.
        #expect(
            paddedLayout.snappedViewportScrollOffset(from: 0, proposed: 150, viewportSize: viewportSize)
                == 180
        )
    }

    @Test("RTL horizontal scroll-snap aligns start/center/end in signed negative scroll ranges")
    func rtlHorizontalScrollSnapAndSignedRanges() throws {
        let (document, layout) = makeLayout(
            """
            <div id="scroller">
              <div id="track">
                <div id="c1"></div>
                <div id="c2"></div>
                <div id="c3"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #scroller {
                  width: 200px;
                  height: 100px;
                  overflow-x: auto;
                  direction: rtl;
                  scroll-snap-type: x mandatory;
                }
                #track { display: flex; width: 450px; height: 100px }
                #c1, #c2, #c3 { flex: 0 0 150px; height: 100px }
                #c1 { scroll-snap-align: start }
                #c2 { scroll-snap-align: center }
                #c3 { scroll-snap-align: end }
                """
        )
        let scroller = try #require(document.descendants.first { $0["id"] == "scroller" })
        let port = CGSize(width: 200, height: 100)
        // RTL track [0..450] with port 200 has scrollOrigin.x = 250, scrollLimit.x = -250.
        // c1=[300..450] start(right->right) = (450-200)-250 = 0
        // c2=[150..300] center = (225-100)-250 = -125
        // c3=[0..150]   end(left->left) = (0-0)-250 = -250
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: -40, y: 0),
                maxOffset: CGPoint(x: -250, y: 0),
                portSize: port
            ).x == 0
        )
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: -110, y: 0),
                maxOffset: CGPoint(x: -250, y: 0),
                portSize: port
            ).x == -125
        )
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: -210, y: 0),
                maxOffset: CGPoint(x: -250, y: 0),
                portSize: port
            ).x == -250
        )
        // Positive magnitude maxOffset (as passed by ClientGeometry) still snaps within box.scrollLimit [-250, 0].
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: -110, y: 0),
                maxOffset: CGPoint(x: 250, y: 0),
                portSize: port
            ).x == -125
        )
        // Out-of-range proposed offsets clamp to [-250, 0].
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: -999, y: 0),
                maxOffset: CGPoint(x: -250, y: 0),
                portSize: port
            ).x == -250
        )
    }

    @Test("RTL scroll-padding, scroll-margin, and scroll-snap-stop: always work across negative ranges")
    func rtlScrollPaddingAndSnapStopAlways() throws {
        let (document, layout) = makeLayout(
            """
            <div id="padded">
              <div class="track">
                <div id="p1"></div>
                <div id="p2"></div>
                <div id="p3"></div>
              </div>
            </div>
            <div id="stops">
              <div class="track">
                <div id="s0"></div>
                <div id="s1"></div>
                <div id="s2"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #padded, #stops {
                  width: 200px;
                  height: 80px;
                  overflow-x: auto;
                  direction: rtl;
                  scroll-snap-type: x mandatory;
                }
                #padded { scroll-padding-right: 20px; scroll-padding-left: 15px }
                .track { display: flex; width: 600px; height: 80px }
                .track > div { flex: 0 0 200px; height: 80px }
                #p1 { scroll-snap-align: start }
                #p2 { scroll-snap-align: start; scroll-margin-right: 10px }
                #p3 { scroll-snap-align: end }
                #s0, #s1, #s2 { scroll-snap-align: start }
                #s1 { scroll-snap-stop: always }
                """
        )
        let padded = try #require(document.descendants.first { $0["id"] == "padded" })
        let stops = try #require(document.descendants.first { $0["id"] == "stops" })
        let port = CGSize(width: 200, height: 80)
        // Track [0..600], port 200 -> scrollOrigin.x = 400, scrollLimit.x = -400.
        // #p2 is [200..400], scroll-margin-right=10 -> area.maxX=410; scroll-padding-right=20 -> port.maxX=180.
        // Target = (410 - 180) - 400 = -170.
        #expect(
            layout.snappedScrollOffset(
                for: padded,
                from: .zero,
                proposed: CGPoint(x: -160, y: 0),
                maxOffset: CGPoint(x: -400, y: 0),
                portSize: port
            ).x == -170
        )
        // #p3 is [0..200], end (left->left): area.minX=0, port.minX=15 -> (0 - 15) - 400 = -415 -> clamped to -400.
        #expect(
            layout.snappedScrollOffset(
                for: padded,
                from: .zero,
                proposed: CGPoint(x: -350, y: 0),
                maxOffset: CGPoint(x: -400, y: 0),
                portSize: port
            ).x == -400
        )

        // scroll-snap-stop: always at #s1 (-200) stops traversal in both directions across [-400, 0].
        #expect(
            layout.snappedScrollOffset(
                for: stops,
                from: .zero,
                proposed: CGPoint(x: -400, y: 0),
                maxOffset: CGPoint(x: -400, y: 0),
                portSize: port
            ).x == -200
        )
        #expect(
            layout.snappedScrollOffset(
                for: stops,
                from: CGPoint(x: -400, y: 0),
                proposed: .zero,
                maxOffset: CGPoint(x: -400, y: 0),
                portSize: port
            ).x == -200
        )

        // Direct unit check for proximity & tie-breaking in negative ranges.
        let negTargets = [
            ScrollSnapTarget(offset: -200, always: false),
            ScrollSnapTarget(offset: 0, always: false),
        ]
        // Exact midpoint -100 breaks tie toward scroll origin (0).
        #expect(
            ScrollSnap.snapAxis(
                targets: negTargets,
                from: 0,
                proposed: -100,
                maxOffset: -200,
                portSize: 200,
                strictness: .mandatory
            ) == 0
        )
        // Proximity (threshold 60px) snaps -150 to -200, leaves -100 unchanged.
        #expect(
            ScrollSnap.snapAxis(
                targets: negTargets,
                from: 0,
                proposed: -150,
                maxOffset: -200,
                portSize: 200,
                strictness: .proximity
            ) == -200
        )
        #expect(
            ScrollSnap.snapAxis(
                targets: negTargets,
                from: 0,
                proposed: -100,
                maxOffset: -200,
                portSize: 200,
                strictness: .proximity
            ) == -100
        )
    }
}
