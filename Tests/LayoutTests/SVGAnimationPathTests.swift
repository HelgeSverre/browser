import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG SMIL <animate> path d, polygon/polyline points, and viewBox")
struct SVGAnimationPathTests {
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

        func matches(_ x: Int, _ y: Int, _ color: [Int], tolerance: Int = 6) -> Bool {
            zip(self[x, y], color).allSatisfy { abs($0 - $1) <= tolerance }
        }

        var ink: CGRect {
            var bounds = CGRect.null
            for y in 0..<image.height {
                for x in 0..<image.width where self[x, y][3] >= 128 {
                    bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            return bounds
        }
    }

    private func rasterSVG(
        _ svgMarkup: String,
        time: Double,
        size: CGSize = CGSize(width: 100, height: 100)
    ) throws -> Raster {
        let document = HTMLParser.parse(svgMarkup)
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let image = SVGImage.rasterize(
            svg,
            size: size,
            scale: 1,
            currentColor: Color(0, 0, 0, 1),
            sheet: StyleSheet("", viewportWidth: size.width),
            animationTime: time
        )
        return Raster(try #require(image))
    }

    private func rasterAt(
        _ contents: String,
        time: Double,
        size: CGSize = CGSize(width: 100, height: 100)
    ) throws -> Raster {
        try rasterSVG(
            "<svg width='\(Int(size.width))' height='\(Int(size.height))'>\(contents)</svg>",
            time: time,
            size: size
        )
    }

    @Test("SMIL <animate attributeName='d'> interpolates matching paths, relative/absolute pairs, and curves")
    func pathDContinuousInterpolation() throws {
        // Rectangle morphing width from 20 to 60 and height from 20 to 40.
        let morph = """
            <path d="M 10 10 L 30 10 L 30 30 L 10 30 Z" fill="red">
              <animate attributeName="d"
                       from="M 10 10 L 30 10 L 30 30 L 10 30 Z"
                       to="M 10 10 L 70 10 L 70 50 L 10 50 Z"
                       dur="2s" fill="freeze"/>
            </path>
            """
        let mid = try rasterAt(morph, time: 1.0)
        // At t=0.5: rect [10..50] x [10..40].
        #expect(abs(mid.ink.minX - 10) <= 1)
        #expect(abs(mid.ink.maxX - 50) <= 1)
        #expect(abs(mid.ink.minY - 10) <= 1)
        #expect(abs(mid.ink.maxY - 40) <= 1)
        #expect(mid.matches(45, 35, [255, 0, 0, 255]))
        #expect(mid.matches(55, 25, [0, 0, 0, 0]))

        // Relative-to-absolute command normalization: from uses lowercase `l`/`h`/`v`/`z`, to uses uppercase.
        let mixedCase = """
            <path fill="blue">
              <animate attributeName="d"
                       from="M 10 10 h 20 v 20 h -20 z"
                       to="M 10 10 H 70 V 50 H 10 Z"
                       dur="2s" fill="freeze"/>
            </path>
            """
        let mixedMid = try rasterAt(mixedCase, time: 1.0)
        #expect(abs(mixedMid.ink.minX - 10) <= 1)
        #expect(abs(mixedMid.ink.maxX - 50) <= 1)
        #expect(abs(mixedMid.ink.maxY - 40) <= 1)

        // Cubic Bezier curve + arc flags compact syntax interpolation.
        let curved = """
            <path stroke="green" stroke-width="4" fill="none">
              <animate attributeName="d"
                       from="M 10 50 C 30 50 70 50 90 50"
                       to="M 10 50 C 30 10 70 10 90 50"
                       dur="2s" fill="freeze"/>
            </path>
            """
        // At t=0.5, control points are at y=30; cubic midpoint at u=0.5 has y = 0.25*50 + 0.75*30 = 35.
        let curveMid = try rasterAt(curved, time: 1.0)
        #expect(curveMid.matches(50, 35, [0, 128, 0, 255]))
        #expect(curveMid.matches(50, 50, [0, 0, 0, 0]))
    }

    @Test(
        "SMIL <animate attributeName='d'> supports additive=sum, accumulate=sum, paced mode, and discrete fallback"
    )
    func pathDAdditiveAccumulatePacedAndFallback() throws {
        // Additive + accumulate: base rect [10..20]x[10..20], animate delta (+0,+0) -> (+10,+0) x2.
        // At t=1.5 (iter 1, progress 0.5): anim = (5,0) + 1*(10,0) = (+15,0) => rect [25..35]x[10..20].
        let addAcc = """
            <path d="M 10 10 L 20 10 L 20 20 L 10 20 Z" fill="red">
              <animate attributeName="d"
                       from="M 0 0 L 0 0 L 0 0 L 0 0 Z"
                       by="M 10 0 L 10 0 L 10 0 L 10 0 Z"
                       dur="1s" repeatCount="2"
                       additive="sum" accumulate="sum" fill="freeze"/>
            </path>
            """
        let mid1 = try rasterAt(addAcc, time: 1.5)
        #expect(abs(mid1.ink.minX - 25) <= 1)
        #expect(abs(mid1.ink.maxX - 35) <= 1)

        // calcMode="paced" Euclidean distance on d:
        // Step 0: M 0 10 H 10 -> M 0 10 H 20 (distance 10).
        // Step 1: M 0 10 H 20 -> M 0 10 H 100 (distance 80). Total = 90.
        // At t=0.5 (distance 45): H = 55. Linear mode with keyTimes="0;0.9;1" would be near H=15!
        let paced = """
            <path stroke="blue" stroke-width="6" fill="none">
              <animate attributeName="d"
                       values="M 0 20 H 10; M 0 20 H 20; M 0 20 H 100"
                       keyTimes="0;0.9;1" calcMode="paced" dur="2s" fill="freeze"/>
            </path>
            """
        let pacedMid = try rasterAt(paced, time: 1.0, size: CGSize(width: 110, height: 40))
        #expect(abs(pacedMid.ink.maxX - 55) <= 1)

        // Incompatible path structures fall back cleanly to discrete without crashing.
        let mismatch = """
            <path fill="red">
              <animate attributeName="d"
                       from="M 0 0 L 20 0 L 20 20 Z"
                       to="M 40 40 L 80 40 L 80 80 L 40 80 Z"
                       dur="2s" fill="freeze"/>
            </path>
            """
        let beforeEnd = try rasterAt(mismatch, time: 1.0)
        #expect(abs(beforeEnd.ink.maxX - 20) <= 1)
        let atEnd = try rasterAt(mismatch, time: 2.0)
        #expect(abs(atEnd.ink.minX - 40) <= 1)
        #expect(abs(atEnd.ink.maxX - 80) <= 1)
    }

    @Test(
        "SMIL <animate attributeName='points'> interpolates, adds, accumulates, and paces polygons and polylines"
    )
    func pointsInterpolationAdditiveAccumulatePaced() throws {
        // Continuous interpolation on <polygon> + `to`-only from base `points`.
        let poly = """
            <polygon points="10,10 30,10 30,30 10,30" fill="red">
              <animate attributeName="points" to="10,10 70,10 70,50 10,50" dur="2s" fill="freeze"/>
            </polygon>
            """
        let mid = try rasterAt(poly, time: 1.0)
        #expect(abs(mid.ink.minX - 10) <= 1)
        #expect(abs(mid.ink.maxX - 50) <= 1)
        #expect(abs(mid.ink.maxY - 40) <= 1)

        // Additive + accumulate on <polyline> with `by`-only:
        // Base segment (10,20)-(20,20), by (10,0) (10,0), repeatCount=3, accumulate=sum.
        // At t=1.5 (factor 1.5): shifted +15 -> (25,20)-(35,20).
        let line = """
            <polyline points="10,20 20,20" stroke="blue" stroke-width="6" fill="none">
              <animate attributeName="points" by="10,0 10,0" dur="1s" repeatCount="3"
                       accumulate="sum" fill="freeze"/>
            </polyline>
            """
        let lineMid = try rasterAt(line, time: 1.5, size: CGSize(width: 80, height: 40))
        #expect(abs(lineMid.ink.minX - 25) <= 1)
        #expect(abs(lineMid.ink.maxX - 35) <= 1)

        // calcMode="paced" Euclidean distance on points:
        // Vertex 1 moves (10,20)->(20,20) (dist 10) then (20,20)->(100,20) (dist 80), total 90.
        // At t=0.5 (dist 45): x reaches 55 (ignoring authored keyTimes="0;0.9;1").
        let paced = """
            <polyline stroke="green" stroke-width="6" fill="none">
              <animate attributeName="points"
                       values="0,20 10,20; 0,20 20,20; 0,20 100,20"
                       keyTimes="0;0.9;1" calcMode="paced" dur="2s" fill="freeze"/>
            </polyline>
            """
        let pacedMid = try rasterAt(paced, time: 1.0, size: CGSize(width: 110, height: 40))
        #expect(abs(pacedMid.ink.maxX - 55) <= 1)

        // Mismatched point counts fall back cleanly to discrete (never LCM-repeat).
        let mismatched = """
            <polygon fill="red">
              <animate attributeName="points"
                       from="0,0 20,0 20,20"
                       to="40,40 80,40 80,80 40,80"
                       dur="2s" fill="freeze"/>
            </polygon>
            """
        let mMid = try rasterAt(mismatched, time: 1.0)
        #expect(abs(mMid.ink.maxX - 20) <= 1)
        let mEnd = try rasterAt(mismatched, time: 2.0)
        #expect(abs(mEnd.ink.minX - 40) <= 1)
    }

    @Test(
        "SMIL <animate attributeName='viewBox'> animates root and nested viewports with additive, accumulate, and paced"
    )
    func viewBoxRootAndNestedAnimation() throws {
        // Root <svg> zooming viewBox from "0 0 100 100" to "0 0 50 50" on a 100x100 viewport:
        // A 25x25 rect at (0,0) spans 25px at t=0, ~33px (25 * 100/75) at t=1s, and 50px at t=2s.
        let rootZoom = """
            <svg width="100" height="100" viewBox="0 0 100 100">
              <animate attributeName="viewBox" from="0 0 100 100" to="0 0 50 50" dur="2s" fill="freeze"/>
              <rect x="0" y="0" width="25" height="25" fill="red"/>
            </svg>
            """
        let r0 = try rasterSVG(rootZoom, time: 0.0)
        let r1 = try rasterSVG(rootZoom, time: 1.0)
        let r2 = try rasterSVG(rootZoom, time: 2.0)
        #expect(abs(r0.ink.width - 25) <= 1)
        #expect(abs(r1.ink.width - 33) <= 1)
        #expect(abs(r2.ink.width - 50) <= 1)

        // Root <svg> additive + accumulate pan: base "0 0 100 100", by="20 0 0 0", repeatCount=2.
        // At t=1.5 (factor 1.5): viewBox is "30 0 100 100" -> rect at x=40 renders at x=10.
        let rootPan = """
            <svg width="100" height="100" viewBox="0 0 100 100">
              <animate attributeName="viewBox" by="20 0 0 0" dur="1s" repeatCount="2"
                       accumulate="sum" fill="freeze"/>
              <rect x="40" y="10" width="20" height="20" fill="blue"/>
            </svg>
            """
        let panMid = try rasterSVG(rootPan, time: 1.5)
        #expect(abs(panMid.ink.minX - 10) <= 1)
        #expect(abs(panMid.ink.maxX - 30) <= 1)

        // Nested <svg> with calcMode="paced" viewBox pan:
        // "0 0 100 100" -> "10 0 100 100" (dist 10) -> "90 0 100 100" (dist 80), total 90.
        // At t=0.5 (dist 45): viewBox minX = 45 -> rect at x=60 inside nested svg appears at x=15.
        let nestedPaced = """
            <svg width="100" height="100">
              <svg x="0" y="0" width="100" height="100" viewBox="0 0 100 100">
                <animate attributeName="viewBox"
                         values="0 0 100 100; 10 0 100 100; 90 0 100 100"
                         keyTimes="0;0.9;1" calcMode="paced" dur="2s" fill="freeze"/>
                <rect x="60" y="10" width="20" height="20" fill="green"/>
              </svg>
            </svg>
            """
        let nestedMid = try rasterSVG(nestedPaced, time: 1.0)
        #expect(abs(nestedMid.ink.minX - 15) <= 1)
        #expect(abs(nestedMid.ink.maxX - 35) <= 1)
    }
}
