import CoreGraphics
import DOM
import HTML
import Testing

@testable import Layout

@Suite("CSS Scroll Snap 1 large snap areas (covering ranges) and 2D correlated snapping")
struct ScrollSnapLargeAreaAnd2DTests {
    private let viewportSize = CGSize(width: 400, height: 300)

    private func makeLayout(_ html: String, css: String) -> (Node, LayoutEngine) {
        let document = HTMLParser.parse(html)
        let layout = LayoutEngine(document, css: css, viewport: viewportSize, images: [:], fonts: [:])
        return (document, layout)
    }

    @Test(
        "large snap area taller than snapport allows free scrolling inside covering range and snaps outside"
    )
    func largeVerticalSnapAreaCoveringRange() throws {
        let (document, layout) = makeLayout(
            """
            <div id="scroller">
              <section id="s1"></section>
              <section id="tall"></section>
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
                #s1 { height: 200px; scroll-snap-align: start }
                #tall { height: 500px; scroll-snap-align: start }
                #s3 { height: 200px; scroll-snap-align: start }
                """
        )
        let scroller = try #require(document.descendants.first { $0["id"] == "scroller" })
        let port = CGSize(width: 200, height: 200)
        let maxOffset = CGPoint(x: 0, y: 700)
        // #s1: [0..200] -> target 0.
        // #tall: [200..700] (500px > 200px port) -> covering range [200...500].
        // #s3: [700..900] -> target 700.

        // Offsets inside [200...500] remain un-snapped so the user can read the whole tall section.
        for offset: CGFloat in [200, 260, 350, 480, 500] {
            let snapped = layout.snappedScrollOffset(
                for: scroller,
                from: CGPoint(x: 0, y: 200),
                proposed: CGPoint(x: 0, y: offset),
                maxOffset: maxOffset,
                portSize: port
            )
            #expect(snapped.y == offset)
        }

        // Between #s1 (0) and #tall's leading edge (200): 140 snaps to 200; 60 snaps to 0.
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: 0, y: 140),
                maxOffset: maxOffset,
                portSize: port
            ).y == 200
        )
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: .zero,
                proposed: CGPoint(x: 0, y: 60),
                maxOffset: maxOffset,
                portSize: port
            ).y == 0
        )

        // Between #tall's trailing boundary (500) and #s3 (700): 560 snaps to 500; 650 snaps to 700.
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: CGPoint(x: 0, y: 500),
                proposed: CGPoint(x: 0, y: 560),
                maxOffset: maxOffset,
                portSize: port
            ).y == 500
        )
        #expect(
            layout.snappedScrollOffset(
                for: scroller,
                from: CGPoint(x: 0, y: 500),
                proposed: CGPoint(x: 0, y: 650),
                maxOffset: maxOffset,
                portSize: port
            ).y == 700
        )
    }

    @Test(
        "covering ranges honor scroll-margin, scroll-padding, RTL negative ranges, and scroll-snap-stop: always"
    )
    func coveringRangeMarginPaddingRTLAndStopAlways() throws {
        // 1. scroll-padding & scroll-margin shrink/expand the covering range.
        let (doc1, layout1) = makeLayout(
            """
            <div id="scroller">
              <div id="lead"></div>
              <div id="big"></div>
              <div id="tail"></div>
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
                  scroll-padding-bottom: 30px;
                }
                #lead { height: 200px; scroll-snap-align: start }
                #big {
                  height: 400px;
                  scroll-margin-top: 10px;
                  scroll-margin-bottom: 15px;
                  scroll-snap-align: start;
                  scroll-snap-stop: always;
                }
                #tail { height: 200px; scroll-snap-align: start }
                """
        )
        let scroller1 = try #require(doc1.descendants.first { $0["id"] == "scroller" })
        // portRect = [20..170] (height 150).
        // #big frame = [200..600]; with scroll-margin top=10, bottom=15 -> area = [190..615] (height 425 > 150).
        // coverMin = 190 - 20 = 170; coverMax = 615 - 170 = 445.
        let port = CGSize(width: 200, height: 200)
        let maxOffset = CGPoint(x: 0, y: 600)

        // Inside covering range [170...445] stays un-snapped.
        #expect(
            layout1.snappedScrollOffset(
                for: scroller1,
                from: CGPoint(x: 0, y: 200),
                proposed: CGPoint(x: 0, y: 310),
                maxOffset: maxOffset,
                portSize: port
            ).y == 310
        )
        // scroll-snap-stop: always stops forward jump (0 -> 580) at #big's entry boundary 170.
        #expect(
            layout1.snappedScrollOffset(
                for: scroller1,
                from: .zero,
                proposed: CGPoint(x: 0, y: 580),
                maxOffset: maxOffset,
                portSize: port
            ).y == 170
        )
        // Scrolling from INSIDE #big (250) past #big to 580 is NOT trapped at 170 (snaps to #tail at 580).
        #expect(
            layout1.snappedScrollOffset(
                for: scroller1,
                from: CGPoint(x: 0, y: 250),
                proposed: CGPoint(x: 0, y: 580),
                maxOffset: maxOffset,
                portSize: port
            ).y == 580
        )
        // Backward jump (600 -> 0) stops at #big's trailing boundary 445.
        #expect(
            layout1.snappedScrollOffset(
                for: scroller1,
                from: CGPoint(x: 0, y: 600),
                proposed: .zero,
                maxOffset: maxOffset,
                portSize: port
            ).y == 445
        )

        // 2. RTL horizontal large snap area in negative scroll range.
        let (doc2, layout2) = makeLayout(
            """
            <div id="rtl">
              <div id="track">
                <div id="a"></div>
                <div id="wide"></div>
                <div id="c"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #rtl {
                  width: 200px;
                  height: 100px;
                  overflow-x: auto;
                  direction: rtl;
                  scroll-snap-type: x mandatory;
                }
                #track { display: flex; width: 900px; height: 100px }
                #a { flex: 0 0 200px; height: 100px; scroll-snap-align: start }
                #wide { flex: 0 0 500px; height: 100px; scroll-snap-align: start }
                #c { flex: 0 0 200px; height: 100px; scroll-snap-align: end }
                """
        )
        let rtl = try #require(doc2.descendants.first { $0["id"] == "rtl" })
        // Track width 900, port 200 -> scrollOrigin.x = 700, scrollLimit.x = -700.
        // RTL order: #a=[700..900] (target 0), #wide=[200..700] (coverMin = 200-700 = -500, coverMax = 500-700 = -200),
        // #c=[0..200] (target -700).
        let rtlPort = CGSize(width: 200, height: 100)
        let rtlMax = CGPoint(x: -700, y: 0)
        // Inside [-500 ... -200] stays un-snapped.
        #expect(
            layout2.snappedScrollOffset(
                for: rtl,
                from: CGPoint(x: -200, y: 0),
                proposed: CGPoint(x: -360, y: 0),
                maxOffset: rtlMax,
                portSize: rtlPort
            ).x == -360
        )
        // Just outside right boundary (-160 between -200 and 0) snaps to -200.
        #expect(
            layout2.snappedScrollOffset(
                for: rtl,
                from: .zero,
                proposed: CGPoint(x: -160, y: 0),
                maxOffset: rtlMax,
                portSize: rtlPort
            ).x == -200
        )
        // Just outside left boundary (-540 between -700 and -500) snaps to -500.
        #expect(
            layout2.snappedScrollOffset(
                for: rtl,
                from: CGPoint(x: -500, y: 0),
                proposed: CGPoint(x: -540, y: 0),
                maxOffset: rtlMax,
                portSize: rtlPort
            ).x == -500
        )
    }

    @Test("Pair snapping uses one area aligned on both axes")
    func pairSnappingUsesOneArea() throws {
        func snap(_ type: String, to point: CGPoint, withTiles: Bool = true) throws -> CGPoint {
            let (document, layout) = makeLayout(
                """
                <section><div>
                  \(withTiles ? "<i class=a></i><i class=b></i>" : "")
                  <i class=c></i>
                </div></section>
                """,
                css: """
                    body { margin: 0 }
                    section { height: 100px; width: 100px; overflow: auto; scroll-snap-type: \(type) }
                    div { position: relative; width: 420px; height: 420px }
                    i { position: absolute; width: 70px; height: 70px; scroll-snap-align: start }
                    .a { top: 90px; left: 130px }
                    .b { top: 140px; left: 80px }
                    .c { top: 95px; left: 85px; scroll-snap-align: none start; scroll-snap-stop: always }
                    """
            )
            let section = try #require(document.descendants.first { $0.tag == "section" })
            return layout.snappedScrollOffset(
                for: section,
                from: .zero,
                proposed: point,
                maxOffset: CGPoint(x: 320, y: 320),
                portSize: CGSize(width: 100, height: 100)
            )
        }

        let between = CGPoint(x: 93, y: 99)
        #expect(try snap("pair mandatory", to: between) == CGPoint(x: 130, y: 90))
        #expect(try snap("both mandatory", to: between) == CGPoint(x: 85, y: 90))
        #expect(try snap("pair mandatory", to: between, withTiles: false) == between)
        #expect(try snap("pair", to: between) == CGPoint(x: 130, y: 90))
        let far = CGPoint(x: 280, y: 280)
        #expect(try snap("pair proximity", to: far) == far)
    }

    @Test("2D scroll-snap-type: both correlates X and Y and filters orthogonally invisible snap areas")
    func correlated2DSnappingFiltersOffscreenOrthogonalCandidates() throws {
        // Staggered 2D canvas (port 100x100):
        // Row 0 (y=0..100): Tile A at x=0..100, Tile B at x=200..300
        // Row 1 (y=200..300): Tile C at x=50..150 (shifted X!)
        // Independent 1D snapping at proposed=(10, 190) would mix Tile A's x=0 with Tile C's y=200 -> (0, 200),
        // even though Tile A is completely off-screen at y=200!
        // Correlated 2D snapping must pick Tile C at (50, 200).
        let (document, layout) = makeLayout(
            """
            <div id="grid">
              <div id="canvas">
                <div id="a"></div>
                <div id="b"></div>
                <div id="c"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #grid {
                  width: 100px;
                  height: 100px;
                  overflow: auto;
                  scroll-snap-type: both mandatory;
                }
                #canvas { position: relative; width: 400px; height: 400px }
                #a { position: absolute; left: 0px; top: 0px; width: 100px; height: 100px; scroll-snap-align: start }
                #b { position: absolute; left: 200px; top: 0px; width: 100px; height: 100px; scroll-snap-align: start }
                #c { position: absolute; left: 50px; top: 200px; width: 100px; height: 100px; scroll-snap-align: start }
                """
        )
        let grid = try #require(document.descendants.first { $0["id"] == "grid" })
        let port = CGSize(width: 100, height: 100)
        let maxOffset = CGPoint(x: 300, y: 300)

        let nearC = layout.snappedScrollOffset(
            for: grid,
            from: .zero,
            proposed: CGPoint(x: 10, y: 190),
            maxOffset: maxOffset,
            portSize: port
        )
        #expect(nearC == CGPoint(x: 50, y: 200))

        // Near (190, 20): Tile B at (200, 0) has Euclidean dist hypot(10, 20) ≈ 22.36 (wins over A and C).
        let nearB = layout.snappedScrollOffset(
            for: grid,
            from: .zero,
            proposed: CGPoint(x: 190, y: 20),
            maxOffset: maxOffset,
            portSize: port
        )
        #expect(nearB == CGPoint(x: 200, y: 0))

        // Near (15, 25): Tile A at (0, 0) wins.
        let nearA = layout.snappedScrollOffset(
            for: grid,
            from: CGPoint(x: 50, y: 200),
            proposed: CGPoint(x: 15, y: 25),
            maxOffset: maxOffset,
            portSize: port
        )
        #expect(nearA == CGPoint(x: 0, y: 0))
    }

    @Test("2D both combines mutually-visible 1D axis candidates and supports 2D large areas and proximity")
    func crossAxis2DVisibilityLargeAreaAndProximity() throws {
        // Full-height column guides (X-only) + full-width row guides (Y-only) are mutually visible everywhere.
        let (doc1, layout1) = makeLayout(
            """
            <div id="sheet">
              <div id="plane">
                <div id="col1"></div>
                <div id="col2"></div>
                <div id="row1"></div>
                <div id="row2"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #sheet { width: 100px; height: 100px; overflow: auto; scroll-snap-type: both mandatory }
                #plane { position: relative; width: 400px; height: 400px }
                #col1 { position: absolute; left: 0px; top: 0px; width: 100px; height: 400px; scroll-snap-align: none start }
                #col2 { position: absolute; left: 150px; top: 0px; width: 100px; height: 400px; scroll-snap-align: none start }
                #row1 { position: absolute; left: 0px; top: 0px; width: 400px; height: 100px; scroll-snap-align: start none }
                #row2 { position: absolute; left: 0px; top: 180px; width: 400px; height: 100px; scroll-snap-align: start none }
                """
        )
        let sheet = try #require(doc1.descendants.first { $0["id"] == "sheet" })
        let snapped = layout1.snappedScrollOffset(
            for: sheet,
            from: .zero,
            proposed: CGPoint(x: 130, y: 160),
            maxOffset: CGPoint(x: 300, y: 300),
            portSize: CGSize(width: 100, height: 100)
        )
        #expect(snapped == CGPoint(x: 150, y: 180))

        // 2D large snap area (300x300 inside 100x100 port) at (0, 0) -> covering [0...200] x [0...200].
        let (doc2, layout2) = makeLayout(
            """
            <div id="box">
              <div id="plane">
                <div id="big"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #box { width: 100px; height: 100px; overflow: auto; scroll-snap-type: both mandatory }
                #plane { position: relative; width: 400px; height: 400px }
                #big { position: absolute; left: 0px; top: 0px; width: 300px; height: 300px; scroll-snap-align: start }
                """
        )
        let box = try #require(doc2.descendants.first { $0["id"] == "box" })
        // Inside [0...200] x [0...200]: stays un-snapped on both axes.
        #expect(
            layout2.snappedScrollOffset(
                for: box,
                from: .zero,
                proposed: CGPoint(x: 110, y: 75),
                maxOffset: CGPoint(x: 300, y: 300),
                portSize: CGSize(width: 100, height: 100)
            ) == CGPoint(x: 110, y: 75)
        )
        // Outside X (240 > 200) while inside Y (75): snaps X to 200, keeps Y at 75.
        #expect(
            layout2.snappedScrollOffset(
                for: box,
                from: CGPoint(x: 110, y: 75),
                proposed: CGPoint(x: 240, y: 75),
                maxOffset: CGPoint(x: 300, y: 300),
                portSize: CGSize(width: 100, height: 100)
            ) == CGPoint(x: 200, y: 75)
        )

        // 2D proximity: snaps when within 30px on both axes, leaves unchanged when far away.
        let (doc3, layout3) = makeLayout(
            """
            <div id="prox">
              <div id="plane">
                <div id="t1"></div>
                <div id="t2"></div>
              </div>
            </div>
            """,
            css: """
                body { margin: 0 }
                #prox { width: 100px; height: 100px; overflow: auto; scroll-snap-type: both proximity }
                #plane { position: relative; width: 400px; height: 400px }
                #t1 { position: absolute; left: 0px; top: 0px; width: 100px; height: 100px; scroll-snap-align: start }
                #t2 { position: absolute; left: 200px; top: 200px; width: 100px; height: 100px; scroll-snap-align: start }
                """
        )
        let prox = try #require(doc3.descendants.first { $0["id"] == "prox" })
        #expect(
            layout3.snappedScrollOffset(
                for: prox,
                from: .zero,
                proposed: CGPoint(x: 185, y: 190),
                maxOffset: CGPoint(x: 300, y: 300),
                portSize: CGSize(width: 100, height: 100)
            ) == CGPoint(x: 200, y: 200)
        )
        #expect(
            layout3.snappedScrollOffset(
                for: prox,
                from: .zero,
                proposed: CGPoint(x: 100, y: 100),
                maxOffset: CGPoint(x: 300, y: 300),
                portSize: CGSize(width: 100, height: 100)
            ) == CGPoint(x: 100, y: 100)
        )
    }
}
