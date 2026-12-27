import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG animation calcMode=paced")
struct SVGAnimationPacedTests {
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

        /// Bounds of pixels with at least half opacity.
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
        size: CGSize = CGSize(width: 120, height: 40)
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

    /// With unequal numeric steps `0;10;100`, linear mode places `t=0.5` at `10`, while paced mode
    /// has total distance `100` so `t=0.5` is at `50` regardless of authored `keyTimes`.
    @Test("numeric animate with calcMode=paced moves at constant velocity and ignores keyTimes")
    func numericPacedIgnoresKeyTimes() throws {
        let markup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" values="0;10;100" keyTimes="0;0.9;1"
                       calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let mid = try rasterAt(markup, time: 1.0)
        #expect(abs(mid.ink.minX - 50) <= 1)

        // At t=0.1s (progress=0.05), distance traveled is 5 (halfway through the first 10-unit step).
        let early = try rasterAt(markup, time: 0.1)
        #expect(abs(early.ink.minX - 5) <= 1)

        // Duplicate adjacent value `0;10;10;100` keeps the same constant-velocity midpoint.
        let withPause = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" values="0;10;10;100" calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let pauseMid = try rasterAt(withPause, time: 1.0)
        #expect(abs(pauseMid.ink.minX - 50) <= 1)
    }

    /// RGB distances:
    /// - rgb(0,0,0) -> rgb(51,0,0) is 0.2
    /// - rgb(51,0,0) -> rgb(255,0,0) is 0.8
    /// Total distance is 1.0, so at `t=0.5` (progress 0.5) paced mode is at rgb(128, 0, 0)
    /// instead of linear mode's rgb(51, 0, 0).
    @Test("color animate with calcMode=paced spaces stops by color distance")
    func colorPaced() throws {
        let markup = """
            <rect x="0" y="0" width="20" height="20" fill="rgb(0,0,0)">
              <animate attributeName="fill" values="rgb(0,0,0);rgb(51,0,0);rgb(255,0,0)"
                       keyTimes="0;0.95;1" calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let mid = try rasterAt(markup, time: 1.0, size: CGSize(width: 20, height: 20))
        #expect(mid.matches(10, 10, [128, 0, 0, 255]))

        let early = try rasterAt(markup, time: 0.2, size: CGSize(width: 20, height: 20))
        #expect(early.matches(10, 10, [26, 0, 0, 255]))
    }

    /// `translate(0,0) -> (10,0) -> (10,90)` has segment lengths 10 and 90 (total 100).
    /// At progress 0.5 (distance 50), paced mode reaches (10, 40), whereas linear mode is at (10, 0).
    @Test("animateTransform translate with calcMode=paced uses 2D path distance")
    func transformTranslatePaced() throws {
        let markup = """
            <rect x="0" y="0" width="10" height="10" fill="blue">
              <animateTransform attributeName="transform" type="translate"
                                values="0 0;10 0;10 90" keyTimes="0;0.9;1"
                                calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let mid = try rasterAt(markup, time: 1.0, size: CGSize(width: 40, height: 110))
        #expect(abs(mid.ink.minX - 10) <= 1)
        #expect(abs(mid.ink.minY - 40) <= 1)

        // At progress 0.05 (distance 5), halfway across the first leg.
        let early = try rasterAt(markup, time: 0.1, size: CGSize(width: 40, height: 110))
        #expect(abs(early.ink.minX - 5) <= 1)
        #expect(abs(early.ink.minY - 0) <= 1)
    }

    /// `rotate(0) -> (18) -> (180)` has angular distances 18 and 162 (total 180).
    /// At progress 0.5 (angle 90°), a horizontal bar anchored at (50, 50) extends downward along +y.
    @Test("animateTransform rotate with calcMode=paced uses angular distance")
    func transformRotatePaced() throws {
        let markup = """
            <rect x="50" y="48" width="30" height="4" fill="green">
              <animateTransform attributeName="transform" type="rotate"
                                values="0 50 50;18 50 50;180 50 50" keyTimes="0;0.9;1"
                                calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let mid = try rasterAt(markup, time: 1.0, size: CGSize(width: 100, height: 100))
        // At 90°, (50+25, 50) rotates to (50, 75). Linear would stay near 18° (~(74, 58)).
        #expect(mid[50, 75][3] >= 200)
        #expect(mid[74, 58][3] == 0)
    }

    /// Degenerate paced lists (all equal values or incompatible units) fall back cleanly without crashing.
    @Test("calcMode=paced falls back cleanly on zero distance and unmeasurable values")
    func pacedDegenerateCases() throws {
        let equalValues = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" values="25;25;25" calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let eq = try rasterAt(equalValues, time: 1.0)
        #expect(abs(eq.ink.minX - 25) <= 1)

        let mixedUnits = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" values="10px;20%;50px" calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let mixed = try rasterAt(mixedUnits, time: 1.0)
        #expect(mixed.bytes.count == 120 * 40 * 4)

        let zeroTranslate = """
            <rect x="12" y="8" width="10" height="10" fill="blue">
              <animateTransform attributeName="transform" type="translate"
                                values="0 0;0 0" calcMode="paced" dur="2s" fill="freeze"/>
            </rect>
            """
        let zero = try rasterAt(zeroTranslate, time: 1.0)
        #expect(abs(zero.ink.minX - 12) <= 1)
    }
}
