import CoreGraphics
import DOM
import Foundation
import HTML
import Testing

@testable import Layout

@Suite("SVG hit-testing")
struct SVGHitTestTests {
    private func hitIDs(
        _ svgBody: String,
        css: String = "",
        size: CGSize = CGSize(width: 100, height: 100),
        viewBox: String? = nil,
        at point: CGPoint
    ) throws -> [String] {
        let vbAttr = viewBox.map { #" viewBox="\#($0)""# } ?? ""
        let html =
            #"<svg width="\#(Int(size.width))" height="\#(Int(size.height))"\#(vbAttr)>\#(svgBody)</svg>"#
        let document = HTMLParser.parse(html)
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let engine = LayoutEngine(
            document,
            css: "body { margin: 0 } svg { display: block }\n" + css,
            viewport: size,
            images: [:],
            fonts: [:]
        )
        _ = engine.paint(scroll: 0)
        return engine.svgHitTargets(at: point, outermost: svg, contentTransform: .identity)
            .compactMap { $0["id"] }
    }

    @Test("CSS basic-shape clip-path restricts pointer hit-testing on shapes and groups")
    func cssBasicShapeClipPathHitTesting() throws {
        let body = """
            <rect id="bg" x="0" y="0" width="100" height="100" fill="gray"/>
            <rect id="circ" x="0" y="0" width="40" height="40" fill="red"
                  style="clip-path: circle(15px at 20px 20px)"/>
            <rect id="inset" x="50" y="0" width="40" height="40" fill="blue"
                  style="clip-path: inset(8px round 10px)"/>
            <g style="clip-path: polygon(0% 0%, 100% 0%, 0% 100%)">
              <rect id="poly-child" x="0" y="50" width="40" height="40" fill="green"/>
            </g>
            <rect id="path-clip" x="50" y="50" width="40" height="40" fill="orange"
                  style="clip-path: path('M 0 0 H 20 V 20 H 0 Z')"/>
            """
        // Circle center hits; corner outside circle falls through to #bg.
        #expect(try hitIDs(body, at: CGPoint(x: 20, y: 20)) == ["circ", "bg"])
        #expect(try hitIDs(body, at: CGPoint(x: 2, y: 2)) == ["bg"])

        // Inset center hits; inset margin and rounded corner cutout fall through to #bg.
        #expect(try hitIDs(body, at: CGPoint(x: 70, y: 20)) == ["inset", "bg"])
        #expect(try hitIDs(body, at: CGPoint(x: 52, y: 20)) == ["bg"])
        #expect(try hitIDs(body, at: CGPoint(x: 59, y: 9)) == ["bg"])

        // Group polygon clip: inside upper-left triangle hits; lower-right half misses.
        #expect(try hitIDs(body, at: CGPoint(x: 5, y: 55)) == ["poly-child", "bg"])
        #expect(try hitIDs(body, at: CGPoint(x: 35, y: 85)) == ["bg"])

        // Path clip (relative to shape reference box origin (50, 50)): [50..70, 50..70] hits.
        #expect(try hitIDs(body, at: CGPoint(x: 60, y: 60)) == ["path-clip", "bg"])
        #expect(try hitIDs(body, at: CGPoint(x: 80, y: 80)) == ["bg"])
    }

    @Test("SVG <clipPath> url() honors userSpaceOnUse, objectBoundingBox, transforms, clip-rule, and <use>")
    func svgClipPathElementHitTesting() throws {
        let body = """
            <defs>
              <rect id="shared-clip" x="0" y="0" width="15" height="15"/>
              <clipPath id="user-clip" transform="translate(5, 0)">
                <rect x="0" y="0" width="20" height="20"/>
              </clipPath>
              <clipPath id="bbox-clip" clipPathUnits="objectBoundingBox">
                <circle cx="0.5" cy="0.5" r="0.5"/>
              </clipPath>
              <clipPath id="evenodd-hole">
                <path clip-rule="evenodd" d="M 0 0 H 40 V 40 H 0 Z M 10 10 H 30 V 30 H 10 Z"/>
              </clipPath>
              <clipPath id="union-clip">
                <rect x="0" y="0" width="20" height="20" clip-rule="evenodd"/>
                <rect x="10" y="0" width="20" height="20" clip-rule="evenodd"/>
              </clipPath>
              <clipPath id="use-clip">
                <use href="#shared-clip" x="10" y="10"/>
              </clipPath>
              <clipPath id="outer-clip">
                <rect x="0" y="0" width="30" height="30"/>
              </clipPath>
              <clipPath id="nested-clip" clip-path="url(#outer-clip)">
                <rect x="15" y="0" width="30" height="30"/>
              </clipPath>
              <clipPath id="empty-clip"></clipPath>
              <clipPath id="cyclic-clip" clip-path="url(#cyclic-clip)">
                <rect x="0" y="0" width="20" height="20"/>
              </clipPath>
            </defs>
            <g transform="translate(0, 0)" clip-path="url(#user-clip)">
              <rect id="u-rect" x="0" y="0" width="40" height="40" fill="red" pointer-events="all"/>
            </g>
            <g clip-path="url(#bbox-clip)">
              <rect id="b-rect" x="50" y="0" width="40" height="40" fill="blue"/>
            </g>
            <rect id="hole-rect" x="0" y="50" width="40" height="40" fill="green"
                  transform="translate(0, 50)" clip-path="url(#evenodd-hole)"/>
            """
        // userSpaceOnUse + <clipPath transform="translate(5,0)"> clips to x=[5..25], y=[0..20].
        // Even with pointer-events="all", clipped-out regions do not hit.
        #expect(try hitIDs(body, at: CGPoint(x: 15, y: 10)) == ["u-rect"])
        #expect(try hitIDs(body, at: CGPoint(x: 2, y: 10)) == [])
        #expect(try hitIDs(body, at: CGPoint(x: 30, y: 10)) == [])

        // objectBoundingBox on <g> maps unit circle onto [50..90, 0..40]: center hits, corner misses.
        #expect(try hitIDs(body, at: CGPoint(x: 70, y: 20)) == ["b-rect"])
        #expect(try hitIDs(body, at: CGPoint(x: 52, y: 2)) == [])

        // Even-odd hole: rim hits, center cutout misses.
        let holeBody = """
            <defs>
              <clipPath id="evenodd-hole">
                <path clip-rule="evenodd" d="M 0 0 H 40 V 40 H 0 Z M 10 10 H 30 V 30 H 10 Z"/>
              </clipPath>
              <clipPath id="union-clip">
                <rect x="0" y="0" width="20" height="20" clip-rule="evenodd"/>
                <rect x="10" y="0" width="20" height="20" clip-rule="evenodd"/>
              </clipPath>
              <rect id="shared-clip" x="0" y="0" width="15" height="15"/>
              <clipPath id="use-clip">
                <use href="#shared-clip" x="10" y="10"/>
              </clipPath>
              <clipPath id="outer-clip"><rect x="0" y="0" width="30" height="30"/></clipPath>
              <clipPath id="nested-clip" clip-path="url(#outer-clip)">
                <rect x="15" y="0" width="30" height="30"/>
              </clipPath>
              <clipPath id="empty-clip"></clipPath>
              <clipPath id="cyclic-clip" clip-path="url(#cyclic-clip)">
                <rect x="0" y="0" width="20" height="20"/>
              </clipPath>
            </defs>
            <rect id="hole" x="0" y="0" width="40" height="40" fill="red" clip-path="url(#evenodd-hole)"/>
            <rect id="union" x="0" y="0" width="40" height="20" transform="translate(50, 0)" fill="blue" clip-path="url(#union-clip)"/>
            <rect id="use" x="0" y="0" width="40" height="40" transform="translate(0, 50)" fill="green" clip-path="url(#use-clip)"/>
            <rect id="nested" x="0" y="0" width="50" height="30" transform="translate(50, 50)" fill="orange" clip-path="url(#nested-clip)"/>
            """
        #expect(try hitIDs(holeBody, at: CGPoint(x: 5, y: 5)) == ["hole"])
        #expect(try hitIDs(holeBody, at: CGPoint(x: 20, y: 20)) == [])
        // Overlapping <clipPath> children form a union (even if individually clip-rule="evenodd").
        #expect(try hitIDs(holeBody, at: CGPoint(x: 65, y: 10)) == ["union"])
        #expect(try hitIDs(holeBody, at: CGPoint(x: 85, y: 10)) == [])
        // <use> inside <clipPath> with x/y offset [10..25, 10..25] in translated rect's local space -> [10..25, 60..75].
        #expect(try hitIDs(holeBody, at: CGPoint(x: 18, y: 68)) == ["use"])
        #expect(try hitIDs(holeBody, at: CGPoint(x: 5, y: 55)) == [])
        // Nested <clipPath clip-path="url(#outer-clip)"> intersects [0..30] and [15..45] -> [15..30] (viewport x=[65..80]).
        #expect(try hitIDs(holeBody, at: CGPoint(x: 72, y: 65)) == ["nested"])
        #expect(try hitIDs(holeBody, at: CGPoint(x: 55, y: 65)) == [])
        #expect(try hitIDs(holeBody, at: CGPoint(x: 88, y: 65)) == [])

        // Edge cases: empty <clipPath> clips everything; missing url() is a no-op; cyclic <clipPath> terminates safely.
        let edgeBody = """
            <defs>
              <clipPath id="empty"></clipPath>
              <clipPath id="cyclic" clip-path="url(#cyclic)"><rect x="0" y="0" width="20" height="20"/></clipPath>
            </defs>
            <rect id="empty-r" x="0" y="0" width="20" height="20" fill="red" clip-path="url(#empty)"/>
            <rect id="missing-r" x="30" y="0" width="20" height="20" fill="blue" clip-path="url(#does-not-exist)"/>
            <rect id="cyclic-r" x="0" y="0" width="20" height="20" transform="translate(0, 30)" fill="green" clip-path="url(#cyclic)"/>
            """
        #expect(try hitIDs(edgeBody, at: CGPoint(x: 10, y: 10)) == [])
        #expect(try hitIDs(edgeBody, at: CGPoint(x: 40, y: 10)) == ["missing-r"])
        #expect(try hitIDs(edgeBody, at: CGPoint(x: 10, y: 40)) == ["cyclic-r"])
    }

    @Test("vector-effect: non-scaling-stroke hit-tests stroke thickness in host CSS pixels")
    func nonScalingStrokeHitTesting() throws {
        // 10x viewBox upscale: width=200, viewBox=0 0 20 20.
        // Line along y=10 (host y=100) with stroke-width=2:
        // - scaling stroke is 20 CSS px wide (y in [90..110])
        // - non-scaling-stroke is 2 CSS px wide (y in [99..101])
        let upscaled = """
            <line id="scaled" x1="2" y1="5" x2="18" y2="5" stroke="black" stroke-width="2" fill="none"/>
            <line id="non-scaled" x1="2" y1="15" x2="18" y2="15" stroke="black" stroke-width="2"
                  fill="none" vector-effect="non-scaling-stroke"/>
            """
        #expect(
            try hitIDs(
                upscaled,
                size: CGSize(width: 200, height: 200),
                viewBox: "0 0 20 20",
                at: CGPoint(x: 100, y: 55)
            )
                == ["scaled"]
        )
        #expect(
            try hitIDs(
                upscaled,
                size: CGSize(width: 200, height: 200),
                viewBox: "0 0 20 20",
                at: CGPoint(x: 100, y: 150.5)
            )
                == ["non-scaled"]
        )
        #expect(
            try hitIDs(
                upscaled,
                size: CGSize(width: 200, height: 200),
                viewBox: "0 0 20 20",
                at: CGPoint(x: 100, y: 155)
            )
                == []
        )

        // 0.1x viewBox downscale: width=40, viewBox=0 0 400 400.
        // Line along y=200 (host y=20) with stroke-width=10:
        // - scaling stroke is 1 CSS px wide (y in [19.5..20.5])
        // - non-scaling-stroke is 10 CSS px wide (y in [15..25])
        let downscaled = """
            <line id="scaled-down" x1="50" y1="100" x2="350" y2="100" stroke="black" stroke-width="10" fill="none"/>
            <line id="non-scaled-down" x1="50" y1="250" x2="350" y2="250" stroke="black" stroke-width="10"
                  fill="none" style="vector-effect: non-scaling-stroke; pointer-events: stroke"/>
            """
        #expect(
            try hitIDs(
                downscaled,
                size: CGSize(width: 40, height: 40),
                viewBox: "0 0 400 400",
                at: CGPoint(x: 20, y: 13)
            )
                == []
        )
        #expect(
            try hitIDs(
                downscaled,
                size: CGSize(width: 40, height: 40),
                viewBox: "0 0 400 400",
                at: CGPoint(x: 20, y: 28)
            )
                == ["non-scaled-down"]
        )

        // Anisotropic scale(10, 1) with non-scaling-stroke + clip-path:
        // Vertical stroke at x=5 (host x=50) stays 4 CSS px wide (x in [48..52]), not 40 CSS px!
        let anisotropic = """
            <defs>
              <clipPath id="top-half"><rect x="0" y="0" width="10" height="50"/></clipPath>
            </defs>
            <line id="aniso" x1="5" y1="10" x2="5" y2="90" transform="scale(10, 1)"
                  stroke="red" stroke-width="4" fill="none"
                  vector-effect="non-scaling-stroke" clip-path="url(#top-half)"/>
            """
        // Inside clip (y=25) and within 2px of host x=50 -> hits.
        #expect(try hitIDs(anisotropic, at: CGPoint(x: 51, y: 25)) == ["aniso"])
        // Inside clip (y=25) but 6px away from host x=50 -> misses (would hit if stroke scaled 10x to 40px!).
        #expect(try hitIDs(anisotropic, at: CGPoint(x: 56, y: 25)) == [])
        // Within 1px of host x=50, but clipped out (y=75 > 50) -> misses.
        #expect(try hitIDs(anisotropic, at: CGPoint(x: 50, y: 75)) == [])
    }
}
