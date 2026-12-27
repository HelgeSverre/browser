import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG stroke-linejoin miter-clip and arcs")
struct SVGStrokeLineJoinTests {
    private struct Raster {
        let image: CGImage
        let bytes: [UInt8]

        init(_ image: CGImage) {
            self.image = image
            bytes = Array(image.dataProvider!.data! as Data)
        }

        subscript(x: Int, y: Int) -> [Int] {
            let start = y * image.bytesPerRow + x * 4
            return bytes[start..<(start + 4)].map(Int.init)
        }

        func alpha(_ x: Int, _ y: Int) -> Int {
            self[x, y][3]
        }

        func matches(_ x: Int, _ y: Int, _ color: [Int], tolerance: Int = 6) -> Bool {
            zip(self[x, y], color).allSatisfy { abs($0 - $1) <= tolerance }
        }
    }

    private func raster(
        _ contents: String,
        size: CGSize = CGSize(width: 120, height: 120),
        css: String = ""
    ) throws -> Raster {
        let html =
            #"<svg width="\#(Int(size.width))" height="\#(Int(size.height))">\#(contents)</svg>"#
        let document = HTMLParser.parse(html)
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let image = SVGImage.rasterize(
            svg,
            size: size,
            scale: 1,
            currentColor: Color(0, 0, 0, 1),
            sheet: StyleSheet(css, viewportWidth: size.width)
        )
        return Raster(try #require(image))
    }

    private func hitIDs(
        _ contents: String,
        css: String = "",
        size: CGSize = CGSize(width: 120, height: 120),
        at point: CGPoint
    ) throws -> [String] {
        let html =
            #"<svg width="\#(Int(size.width))" height="\#(Int(size.height))">\#(contents)</svg>"#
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

    private func bounds(
        _ contents: String,
        css: String = "",
        size: CGSize = CGSize(width: 120, height: 120)
    ) throws -> CGRect {
        let html =
            #"<svg width="\#(Int(size.width))" height="\#(Int(size.height))">\#(contents)</svg>"#
        let document = HTMLParser.parse(html)
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let sheet = StyleSheet(css, viewportWidth: size.width)
        let fragment = SVGBounds(
            svg,
            style: sheet.style(for: svg),
            size: size,
            contentSize: size,
            container: size,
            sheet: sheet,
            fonts: FontBook(fonts: [:]),
            viewport: size,
            rootFontSize: 16
        )
        return try #require(fragment.paintedBounds(in: .identity, viewport: size))
    }

    @Test("CSS parser and SVGStroke accept miter-clip and arcs and reject invalid values")
    func parsingAndStrokeJoinEnum() throws {
        let html = """
            <svg width="100" height="100">
              <path id="mc-attr" d="M0 0 L10 10" stroke="black" stroke-linejoin="miter-clip"/>
              <path id="arcs-css" d="M0 0 L10 10"/>
              <path id="bad" d="M0 0 L10 10" stroke="black" stroke-linejoin="not-a-join"/>
            </svg>
            """
        let document = HTMLParser.parse(html)
        let sheet = StyleSheet(
            "#arcs-css { stroke: black; stroke-linejoin: arcs; }",
            viewportWidth: 100
        )
        let lengths = SVGLengthContext(
            viewport: CGSize(width: 100, height: 100),
            lengths: CSSLength(fontSize: 16, viewport: CGSize(width: 100, height: 100))
        )

        let mcNode = try #require(document.descendants.first { $0["id"] == "mc-attr" })
        let mcStyle = sheet.style(for: mcNode)
        #expect(mcStyle["stroke-linejoin"] == "miter-clip")
        let mcStroke = try #require(SVGStroke(mcStyle, lengths: lengths))
        #expect(mcStroke.join == .miterClip)
        #expect(mcStroke.requiresCustomOutline)

        let arcsNode = try #require(document.descendants.first { $0["id"] == "arcs-css" })
        let arcsStyle = sheet.style(for: arcsNode)
        #expect(arcsStyle["stroke-linejoin"] == "arcs")
        let arcsStroke = try #require(SVGStroke(arcsStyle, lengths: lengths))
        #expect(arcsStroke.join == .arcs)
        #expect(arcsStroke.requiresCustomOutline)

        let badNode = try #require(document.descendants.first { $0["id"] == "bad" })
        let badStyle = sheet.style(for: badNode)
        #expect(badStyle["stroke-linejoin"] == nil)
        let badStroke = try #require(SVGStroke(badStyle, lengths: lengths))
        #expect(badStroke.join == .miter)
        #expect(!badStroke.requiresCustomOutline)
    }

    @Test("miter-clip clips at miterlimit * stroke-width / 2 instead of falling back to bevel")
    func miterClipAcuteCornerPainting() throws {
        // Sharp corner pointing right at (60, 60): segments from (10, 48) -> (60, 60) -> (10, 72).
        // Half-angle: tan(theta/2) = 12/50 = 0.24 -> sin(theta/2) = 0.23337, miter ratio = 4.285.
        // With stroke-width = 20 (w = 10) and stroke-miterlimit = 2.5:
        // - bevel stops at x = 60 + 10 * 0.233 = 62.33
        // - miter exceeds 2.5 and falls back to bevel (stops around x = 62.33)
        // - miter-clip clips cleanly at x = 60 + 2.5 * 10 = 85.0
        // - unclipped miter (miterlimit = 10) extends to x = 60 + 42.85 = 102.85
        let pathD = "M 10 48 L 60 60 L 10 72"

        let miterRaster = try raster(
            """
            <path d="\(pathD)" fill="none" stroke="red" stroke-width="20"
                  stroke-linejoin="miter" stroke-miterlimit="2.5"/>
            """
        )
        let miterClipRaster = try raster(
            """
            <path d="\(pathD)" fill="none" stroke="red" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """
        )

        // Miter fell back to bevel: clear at x = 70 and x = 80.
        #expect(miterRaster.alpha(70, 60) == 0)
        #expect(miterRaster.alpha(80, 60) == 0)

        // miter-clip paints past bevel up to x = 85 and stops right after.
        #expect(miterClipRaster.alpha(70, 60) == 255)
        #expect(miterClipRaster.alpha(82, 60) == 255)
        #expect(miterClipRaster.alpha(88, 60) == 0)
        #expect(miterClipRaster.alpha(96, 60) == 0)

        // When miterlimit is NOT exceeded (limit = 10 > 4.285), miter-clip reaches full miter tip (~102.8).
        let unclippedRaster = try raster(
            """
            <path d="\(pathD)" fill="none" stroke="red" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="10"/>
            """
        )
        #expect(unclippedRaster.alpha(96, 60) == 255)
        #expect(unclippedRaster.alpha(106, 60) == 0)
    }

    @Test("miter-clip handles 180-degree hairpin reversal and closed path closing join")
    func miterClipHairpinAndClosedPath() throws {
        // 180-degree reversal at (50, 60) with stroke-width=20 (w=10), miterlimit=2 -> extends to x=70.
        let hairpin = try raster(
            """
            <path d="M 10 60 L 50 60 L 10 60" fill="none" stroke="blue" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2"/>
            """
        )
        #expect(hairpin.alpha(65, 60) == 255)
        #expect(hairpin.alpha(65, 53) == 255)
        #expect(hairpin.alpha(65, 67) == 255)
        #expect(hairpin.alpha(74, 60) == 0)

        // Closed triangle whose closing vertex is at (60, 60) pointing right:
        // Start at (60, 60) -> (10, 48) -> (10, 72) -> Z. Closing join at (60, 60) must also miter-clip to x=85.
        let closed = try raster(
            """
            <path d="M 60 60 L 10 48 L 10 72 Z" fill="none" stroke="red" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """
        )
        #expect(closed.alpha(80, 60) == 255)
        #expect(closed.alpha(88, 60) == 0)
    }

    @Test("miter-clip works with gradient strokes, dashes/pathLength, and non-scaling-stroke")
    func miterClipPaintServersDashesAndNonScalingStroke() throws {
        // Gradient stroke
        let gradRaster = try raster(
            """
            <defs>
              <linearGradient id="g" gradientUnits="userSpaceOnUse" x1="60" y1="60" x2="86" y2="60">
                <stop offset="0%" stop-color="red"/>
                <stop offset="100%" stop-color="blue"/>
              </linearGradient>
            </defs>
            <path d="M 10 48 L 60 60 L 10 72" fill="none" stroke="url(#g)" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """
        )
        // Near x=82 the gradient is strongly blue.
        #expect(gradRaster.alpha(82, 60) == 255)
        #expect(gradRaster[82, 60][2] > 180)
        #expect(gradRaster.alpha(88, 60) == 0)

        // Dashed path with pathLength: dash covers the vertex at 50% of path length, so join is drawn.
        let dashedRaster = try raster(
            """
            <path d="M 10 48 L 60 60 L 10 72" pathLength="100" fill="none" stroke="red"
                  stroke-width="20" stroke-dasharray="60 40" stroke-dashoffset="-20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """
        )
        #expect(dashedRaster.alpha(80, 60) == 255)
        #expect(dashedRaster.alpha(88, 60) == 0)

        // non-scaling-stroke under 2x transform: path vertex (30, 30) maps to host (60, 60),
        // stroke-width 20 stays 20px in host space, so miter-clip extends to host x = 60 + 25 = 85.
        let nonScaling = try raster(
            """
            <path d="M 5 24 L 30 30 L 5 36" transform="scale(2)" fill="none" stroke="red"
                  stroke-width="20" vector-effect="non-scaling-stroke"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """
        )
        #expect(nonScaling.alpha(80, 60) == 255)
        #expect(nonScaling.alpha(88, 60) == 0)
    }

    @Test("arcs joins curved segments with outer curvature arcs and respects miterlimit clipping")
    func arcsCurvedJoinAndClipping() throws {
        // Two symmetric cubic arcs curving inward toward each other and meeting at (60, 60)
        // pointing right (+x) at a sharp cusp.
        // Incoming arrives at (60, 60) with tangent (0.96, 0.28) curving downward (+y in SVG coords).
        // Outgoing leaves (60, 60) with tangent (-0.96, 0.28) curving downward.
        // Wait: make the cusp point right along +x:
        // Upper arc from (10, 10) curving down-right to (60, 60) with horizontal-ish tangent near cusp,
        // lower arc from (60, 60) curving down-left to (10, 110).
        // Specifically:
        // Segment 1: M 10 20 Q 45 45 60 60 -> end tangent (15, 15) = (0.707, 0.707) -> Wait, that's 90 deg.
        // Let's make a sharper convex cusp pointing right at (60, 60):
        // Upper arc curves strongly convexly into (60, 60): M 20 10 Q 55 48 60 60
        // Wait: for Q(P0, P1, P2), curvature sign is cross(P1-P0, P2-P1).
        // P0=(10, 35), P1=(35, 50), P2=(60, 60):
        //   P1-P0 = (25, 15), P2-P1 = (25, 10) -> cross = 25*10 - 15*25 = -125 < 0 (curves upward, toward -y!)
        // We want upper arc to curve DOWNWARD (toward +y, interior of cusp) as it approaches (60, 60):
        //   P0=(10, 50), P1=(40, 48), P2=(60, 60):
        //   P1-P0 = (30, -2), P2-P1 = (20, 12) -> cross = 360 - (-40) = +400 > 0 (curves toward +y, interior!)
        //   End tangent T1 = normalize(20, 12) = (0.8575, 0.5145).
        //   End curvature k1 = 400 / (2 * (23.324)^3) = 0.01576 -> R = 63.4!
        // Lower arc leaves (60, 60) curving UPWARD (toward -y, wait no, interior is to the LEFT of outgoing (-0.8575, 0.5145)?
        //   Outgoing goes back to (10, 70): P0=(60, 60), P1=(40, 72), P2=(10, 70):
        //   P1-P0 = (-20, 12), P2-P1 = (-30, -2) -> cross = 40 - (-360) = +400 > 0!
        //   Start tangent T2 = normalize(-20, 12) = (-0.8575, 0.5145).
        //   Turn = cross(T1, T2) = 0.8575*0.5145 - 0.5145*(-0.8575) = +0.882 > 0!
        //   So outer side is RIGHT of T1 & T2, which points toward +x (bisector = (1, 0))!
        //   sin(theta/2) = 0.5145, so miter ratio = 1.9437.
        //   With stroke-width = 24 (w = 12):
        //   - straight miter tip is at x = 60 + 12 / 0.5145 = 83.32!
        //   - convex arcs outer circles have radius R + w = 75.4, curving INWARD toward the bisector,
        //     so their outer edges meet EARLIER than x = 83.32 (around x = 79.4)!
        // Let's verify both shapes cleanly with high miterlimit (no clip) and low miterlimit (clipped)!
        let d = "M 10 50 Q 40 48 60 60 Q 40 72 10 70"

        let miterRaster = try raster(
            """
            <path d="\(d)" fill="none" stroke="red" stroke-width="24"
                  stroke-linejoin="miter" stroke-miterlimit="10"/>
            """
        )
        let arcsRaster = try raster(
            """
            <path d="\(d)" fill="none" stroke="red" stroke-width="24"
                  stroke-linejoin="arcs" stroke-miterlimit="10"/>
            """
        )

        // Straight miter reaches x = 82..83; convex arcs curves inward and stops earlier (~79).
        #expect(miterRaster.alpha(81, 60) > 200)
        #expect(arcsRaster.alpha(74, 60) == 255)
        #expect(arcsRaster.alpha(81, 60) == 0)

        // Asymmetric line + curve join with small miterlimit exercises circle-line intersection
        // and curved bisecting-arc clipping cleanly without degenerate overshoot.
        let asymmetricClipped = try raster(
            """
            <path d="M 10 48 L 60 60 Q 40 72 10 70" fill="none" stroke="red" stroke-width="24"
                  stroke-linejoin="arcs" stroke-miterlimit="1.2"/>
            """
        )
        #expect(asymmetricClipped.alpha(70, 60) == 255)
        #expect(asymmetricClipped.alpha(79, 60) == 0)

        // Clipping arcs with small miterlimit = 1.15 (clipDist = 1.15 * 12 = 13.8 -> x = 73.8)
        // truncates the arcs tip cleanly before x = 76.
        let clippedArcsRaster = try raster(
            """
            <path d="\(d)" fill="none" stroke="red" stroke-width="24"
                  stroke-linejoin="arcs" stroke-miterlimit="1.15"/>
            """
        )
        #expect(clippedArcsRaster.alpha(71, 60) == 255)
        #expect(clippedArcsRaster.alpha(76, 60) == 0)

        // Straight-line corner with stroke-linejoin: arcs falls back to miter-clip.
        let straightArcs = try raster(
            """
            <path d="M 10 48 L 60 60 L 10 72" fill="none" stroke="red" stroke-width="20"
                  stroke-linejoin="arcs" stroke-miterlimit="2.5"/>
            """
        )
        #expect(straightArcs.alpha(80, 60) == 255)
        #expect(straightArcs.alpha(88, 60) == 0)
    }

    @Test("bounding boxes and hit-testing reflect miter-clip and arcs outlines")
    func boundsAndHitTesting() throws {
        let pathD = "M 10 48 L 60 60 L 10 72"
        let bevelBounds = try bounds(
            """
            <path d="\(pathD)" fill="none" stroke="black" stroke-width="20"
                  stroke-linejoin="bevel" stroke-miterlimit="2.5"/>
            """
        )
        let miterClipBounds = try bounds(
            """
            <path d="\(pathD)" fill="none" stroke="black" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """
        )
        // miter-clip extends maxX to ~85, strictly larger than bevel (~62.3) and bounded <= 86.
        #expect(bevelBounds.maxX < 64)
        #expect(miterClipBounds.maxX > 84 && miterClipBounds.maxX < 86)

        // Hit-testing at (80, 60): hits miter-clip stroke, misses miter (which fell back to bevel).
        let miterHits = try hitIDs(
            """
            <path id="p" d="\(pathD)" fill="none" stroke="black" stroke-width="20"
                  stroke-linejoin="miter" stroke-miterlimit="2.5"/>
            """,
            at: CGPoint(x: 80, y: 60)
        )
        let miterClipHits = try hitIDs(
            """
            <path id="p" d="\(pathD)" fill="none" stroke="black" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """,
            at: CGPoint(x: 80, y: 60)
        )
        let miterClipOutsideHits = try hitIDs(
            """
            <path id="p" d="\(pathD)" fill="none" stroke="black" stroke-width="20"
                  stroke-linejoin="miter-clip" stroke-miterlimit="2.5"/>
            """,
            at: CGPoint(x: 88, y: 60)
        )
        #expect(miterHits.isEmpty)
        #expect(miterClipHits == ["p"])
        #expect(miterClipOutsideHits.isEmpty)

        // Curved arcs hit-testing: (74, 60) hits arcs, (81, 60) misses arcs (while hitting miter).
        let curveD = "M 10 50 Q 40 48 60 60 Q 40 72 10 70"
        let arcsInside = try hitIDs(
            """
            <path id="c" d="\(curveD)" fill="none" stroke="black" stroke-width="24"
                  stroke-linejoin="arcs" stroke-miterlimit="10"/>
            """,
            at: CGPoint(x: 74, y: 60)
        )
        let arcsOutside = try hitIDs(
            """
            <path id="c" d="\(curveD)" fill="none" stroke="black" stroke-width="24"
                  stroke-linejoin="arcs" stroke-miterlimit="10"/>
            """,
            at: CGPoint(x: 81, y: 60)
        )
        let miterAtSamePoint = try hitIDs(
            """
            <path id="c" d="\(curveD)" fill="none" stroke="black" stroke-width="24"
                  stroke-linejoin="miter" stroke-miterlimit="10"/>
            """,
            at: CGPoint(x: 81, y: 60)
        )
        #expect(arcsInside == ["c"])
        #expect(arcsOutside.isEmpty)
        #expect(miterAtSamePoint == ["c"])
    }
}
