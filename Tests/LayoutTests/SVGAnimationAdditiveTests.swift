import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG animation color additive/accumulate, stroke-dasharray, and transform by/accumulate")
struct SVGAnimationAdditiveTests {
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

        func matches(_ x: Int, _ y: Int, _ color: [Int], tolerance: Int = 5) -> Bool {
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

    private func rasterAt(
        _ contents: String,
        time: Double,
        size: CGSize = CGSize(width: 100, height: 40)
    ) throws -> Raster {
        let document = HTMLParser.parse(
            "<svg width='\(Int(size.width))' height='\(Int(size.height))'>\(contents)</svg>"
        )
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

    @Test("SMIL <animate> color supports by, from+by, additive=sum, and accumulate=sum")
    func colorByFromByAdditiveAndAccumulate() throws {
        // Color by-only with accumulate=sum: base rgb(20, 0, 0), by rgb(40, 20, 0), dur=1s, repeatCount=3.
        let byMarkup = """
            <rect width="20" height="20" fill="rgb(20, 0, 0)">
              <animate attributeName="fill" by="rgb(40, 20, 0)" dur="1s" repeatCount="3"
                       accumulate="sum" fill="freeze"/>
            </rect>
            """
        let byMid0 = try rasterAt(byMarkup, time: 0.5, size: CGSize(width: 20, height: 20))
        #expect(byMid0.matches(10, 10, [40, 10, 0, 255]))
        let byMid1 = try rasterAt(byMarkup, time: 1.5, size: CGSize(width: 20, height: 20))
        #expect(byMid1.matches(10, 10, [80, 30, 0, 255]))
        let byEnd = try rasterAt(byMarkup, time: 3.0, size: CGSize(width: 20, height: 20))
        #expect(byEnd.matches(10, 10, [140, 60, 0, 255]))

        // Color from+by with additive=sum: base rgb(10, 20, 0), from rgb(20, 0, 0), by rgb(40, 60, 0).
        let fromByMarkup = """
            <rect width="20" height="20" fill="rgb(10, 20, 0)">
              <animate attributeName="fill" from="rgb(20, 0, 0)" by="rgb(40, 60, 0)" dur="2s"
                       additive="sum" fill="freeze"/>
            </rect>
            """
        let fbMid = try rasterAt(fromByMarkup, time: 1.0, size: CGSize(width: 20, height: 20))
        #expect(fbMid.matches(10, 10, [50, 50, 0, 255]))
        let fbEnd = try rasterAt(fromByMarkup, time: 2.0, size: CGSize(width: 20, height: 20))
        #expect(fbEnd.matches(10, 10, [70, 80, 0, 255]))

        // Color values with accumulate=sum and saturation clamping at 255.
        let accMarkup = """
            <rect width="20" height="20" fill="black">
              <animate attributeName="fill" values="rgb(0,0,0);rgb(100,40,0)" dur="1s" repeatCount="3"
                       accumulate="sum" fill="freeze"/>
            </rect>
            """
        let accMid1 = try rasterAt(accMarkup, time: 1.5, size: CGSize(width: 20, height: 20))
        #expect(accMid1.matches(10, 10, [150, 60, 0, 255]))
        let accEnd = try rasterAt(accMarkup, time: 3.0, size: CGSize(width: 20, height: 20))
        #expect(accEnd.matches(10, 10, [255, 120, 0, 255]))
    }

    @Test(
        "SMIL <animate> stroke-dasharray supports LCM list interpolation, paced mode, additive, and accumulate"
    )
    func strokeDasharrayLCMInterpolationPacedAdditiveAccumulate() throws {
        // LCM(1, 2) = 2: from="10" ([10, 10]) to="30 10" -> at t=0.5, dasharray is "20 10".
        // Line x=0..100: dash [0..20), gap [20..30), dash [30..50).
        let lcmMarkup = """
            <line x1="0" y1="10" x2="100" y2="10" stroke="red" stroke-width="6" fill="none">
              <animate attributeName="stroke-dasharray" from="10" to="30 10" dur="2s" fill="freeze"/>
            </line>
            """
        let mid = try rasterAt(lcmMarkup, time: 1.0, size: CGSize(width: 100, height: 20))
        #expect(mid.matches(15, 10, [255, 0, 0, 255]))
        #expect(mid.matches(25, 10, [0, 0, 0, 0]))
        #expect(mid.matches(35, 10, [255, 0, 0, 255]))

        // LCM(2, 3) = 6: values="10 20; 30 40 50" at t=0.5 -> [20, 30, 30, 25, 25, 35].
        // Dash 1: [0..20), gap 1: [20..50), dash 2: [50..80), gap 2: [80..105).
        let lcm23 = """
            <line x1="0" y1="10" x2="100" y2="10" stroke="blue" stroke-width="6" fill="none">
              <animate attributeName="stroke-dasharray" values="10 20; 30 40 50" dur="2s" fill="freeze"/>
            </line>
            """
        let mid23 = try rasterAt(lcm23, time: 1.0, size: CGSize(width: 100, height: 20))
        #expect(mid23.matches(15, 10, [0, 0, 255, 255]))
        #expect(mid23.matches(35, 10, [0, 0, 0, 0]))
        #expect(mid23.matches(65, 10, [0, 0, 255, 255]))
        #expect(mid23.matches(90, 10, [0, 0, 0, 0]))

        // calcMode="paced" on stroke-dasharray:
        // (0,0) -> (3,4) has distance 5; (3,4) -> (15,20) has distance 20 (total 25).
        // At t=0.6 (progress 0.6, distance 15 = halfway through seg 1): dasharray = (9, 12) -> dash [0..9), gap [9..21), dash [21..30).
        // Linear mode would be at (3,4) at t=0.5 and (5.4, 7.2) at t=0.6!
        let pacedMarkup = """
            <line x1="0" y1="10" x2="60" y2="10" stroke="red" stroke-width="6" fill="none">
              <animate attributeName="stroke-dasharray" values="0 0; 3 4; 15 20" keyTimes="0;0.9;1"
                       calcMode="paced" dur="1s" fill="freeze"/>
            </line>
            """
        let paced = try rasterAt(pacedMarkup, time: 0.6, size: CGSize(width: 60, height: 20))
        #expect(paced.matches(7, 10, [255, 0, 0, 255]))
        #expect(paced.matches(15, 10, [0, 0, 0, 0]))
        #expect(paced.matches(25, 10, [255, 0, 0, 255]))

        // Additive + accumulate on stroke-dasharray:
        // Base "10 10", animate from="0 0" by="10 0" repeatCount="2" additive="sum" accumulate="sum".
        // At t=1.5 (iter 1, progress 0.5): anim = (5, 0) + 1*(10, 0) = (15, 0), + base (10, 10) = (25, 10).
        // Dash [0..25), gap [25..35), dash [35..60).
        let addAccMarkup = """
            <line x1="0" y1="10" x2="60" y2="10" stroke="red" stroke-width="6" stroke-dasharray="10 10" fill="none">
              <animate attributeName="stroke-dasharray" from="0 0" by="10 0" dur="1s" repeatCount="2"
                       additive="sum" accumulate="sum" fill="freeze"/>
            </line>
            """
        let addAcc = try rasterAt(addAccMarkup, time: 1.5, size: CGSize(width: 60, height: 20))
        #expect(addAcc.matches(22, 10, [255, 0, 0, 255]))
        #expect(addAcc.matches(30, 10, [0, 0, 0, 0]))
        #expect(addAcc.matches(45, 10, [255, 0, 0, 255]))
    }

    @Test("SMIL <animateTransform> scale by-only animates [1, 1 + by] and accumulates by delta")
    func animateTransformScaleByOnly() throws {
        // 10x10 rect at (0,0) with type="scale" by="2" dur="2s":
        // t=0 -> scale(1) => width 10; t=1 -> scale(2) => width 20; t=2 -> scale(3) => width 30.
        let byMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animateTransform attributeName="transform" type="scale" by="2" dur="2s" fill="freeze"/>
            </rect>
            """
        let t0 = try rasterAt(byMarkup, time: 0.0, size: CGSize(width: 60, height: 60))
        let t1 = try rasterAt(byMarkup, time: 1.0, size: CGSize(width: 60, height: 60))
        let t2 = try rasterAt(byMarkup, time: 2.0, size: CGSize(width: 60, height: 60))
        #expect(abs(t0.ink.width - 10) <= 1)
        #expect(abs(t1.ink.width - 20) <= 1)
        #expect(abs(t2.ink.width - 30) <= 1)

        // Accumulate on scale by="1" repeatCount="3":
        // iter 0: 1 -> 2 (width 10..20); iter 1: 2 -> 3 (width 20..30); iter 2 end: 4 (width 40).
        let accMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="blue">
              <animateTransform attributeName="transform" type="scale" by="1" dur="1s" repeatCount="3"
                                accumulate="sum" fill="freeze"/>
            </rect>
            """
        let accStart1 = try rasterAt(accMarkup, time: 1.0, size: CGSize(width: 60, height: 60))
        let accMid1 = try rasterAt(accMarkup, time: 1.5, size: CGSize(width: 60, height: 60))
        let accEnd = try rasterAt(accMarkup, time: 3.0, size: CGSize(width: 60, height: 60))
        #expect(abs(accStart1.ink.width - 20) <= 1)
        #expect(abs(accMid1.ink.width - 25) <= 1)
        #expect(abs(accEnd.ink.width - 40) <= 1)
    }

    @Test("SMIL <animateTransform> rotate(angle, cx, cy) preserves pivot for from+by and accumulate")
    func animateTransformRotatePreservesPivot() throws {
        // 10x10 rect centered at (50, 20) rotated around its own center (50, 50) from 0 to +90 via from+by:
        // Center of rect starts at (50, 20) (30px above pivot (50, 50)).
        // After rotating +90° clockwise around (50, 50), center moves to (50 - 30, 50) or (50 + 30, 50):
        // In SVG Y-down coordinates, positive angle rotates clockwise: (0, -30) -> (+30, 0) => center at (80, 50)!
        let fromByMarkup = """
            <rect x="45" y="15" width="10" height="10" fill="red">
              <animateTransform attributeName="transform" type="rotate"
                                from="0 50 50" by="90 50 50" dur="1s" fill="freeze"/>
            </rect>
            """
        let rot90 = try rasterAt(fromByMarkup, time: 1.0, size: CGSize(width: 100, height: 100))
        #expect(rot90.matches(80, 50, [255, 0, 0, 255]))
        #expect(abs(rot90.ink.midX - 80) <= 2 && abs(rot90.ink.midY - 50) <= 2)

        // Accumulate 2 iterations of 0..90 around (50, 50) -> ends at 180° around (50, 50):
        // (0, -30) rotated 180° around (50, 50) => center at (50, 80)!
        // (Previously, summing the pivot shifted it to (100, 100) and moved the rect offscreen!)
        let accMarkup = """
            <rect x="45" y="15" width="10" height="10" fill="blue">
              <animateTransform attributeName="transform" type="rotate"
                                from="0 50 50" to="90 50 50" dur="1s" repeatCount="2"
                                accumulate="sum" fill="freeze"/>
            </rect>
            """
        let rot180 = try rasterAt(accMarkup, time: 2.0, size: CGSize(width: 100, height: 100))
        #expect(rot180.matches(50, 80, [0, 0, 255, 255]))
        #expect(abs(rot180.ink.midX - 50) <= 2 && abs(rot180.ink.midY - 80) <= 2)
    }
}
