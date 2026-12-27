import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG SMIL <animateColor> and <id>.repeat(n) syncbase timing")
struct SVGAnimationColorAndRepeatTests {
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
        size: CGSize = CGSize(width: 120, height: 20),
        currentColor: Color = Color(0, 0, 0, 1)
    ) throws -> Raster {
        let document = HTMLParser.parse(
            "<svg width='\(Int(size.width))' height='\(Int(size.height))'>\(contents)</svg>"
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let sheet = StyleSheet("", viewportWidth: size.width)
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
        let rendered = try #require(
            SVGRenderer.rasterize(
                fragment,
                scale: 1,
                currentColor: currentColor,
                animationTime: time
            )
        )
        return Raster(rendered.bitmap)
    }

    @Test("<animateColor> interpolates fill, stroke, color, currentColor, and href/xlink:href targets")
    func animateColorAttributesCurrentColorAndHref() throws {
        // Test fill via href="#r1", stroke via xlink:href="#r2", animated `color` via currentColor on r3,
        // and from="currentColor" on r4. Rects are spaced apart so strokes never overlap neighbors.
        let markup = """
            <rect id="r1" x="0" y="0" width="20" height="20" fill="rgb(200, 0, 0)"/>
            <rect id="r2" x="35" y="5" width="10" height="10" fill="none" stroke="black" stroke-width="10"/>
            <rect id="r3" x="60" y="0" width="20" height="20" color="rgb(0, 0, 0)" fill="currentColor">
              <animateColor attributeName="color" from="rgb(0, 0, 0)" to="rgb(0, 200, 0)" dur="2s" fill="freeze"/>
            </rect>
            <rect id="r4" x="90" y="0" width="20" height="20" color="rgb(200, 0, 0)" fill="currentColor">
              <animateColor attributeName="fill" from="currentColor" to="rgb(0, 0, 200)" dur="2s" fill="freeze"/>
            </rect>
            <animateColor href="#r1" attributeName="fill" from="rgb(200, 0, 0)" to="rgb(0, 0, 200)" dur="2s" fill="freeze"/>
            <animateColor xlink:href="#r2" attributeName="stroke" from="rgb(0, 0, 0)" to="rgb(200, 100, 0)" dur="2s" fill="freeze"/>
            """
        let mid = try rasterAt(markup, time: 1.0, size: CGSize(width: 120, height: 20))
        #expect(mid.matches(10, 10, [100, 0, 100, 255]))
        #expect(mid.matches(40, 5, [100, 50, 0, 255]))
        #expect(mid.matches(70, 10, [0, 100, 0, 255]))
        #expect(mid.matches(100, 10, [100, 0, 100, 255]))

        let end = try rasterAt(markup, time: 2.0, size: CGSize(width: 120, height: 20))
        #expect(end.matches(10, 10, [0, 0, 200, 255]))
        #expect(end.matches(40, 5, [200, 100, 0, 255]))
        #expect(end.matches(70, 10, [0, 200, 0, 255]))
        #expect(end.matches(100, 10, [0, 0, 200, 255]))
    }

    @Test("<animateColor> supports values, keyTimes, keySplines, calcMode, by, additive, and accumulate")
    func animateColorKeyframesModesAndAdditiveAccumulate() throws {
        // values + keyTimes + keySplines (calcMode="spline")
        let splineMarkup = """
            <rect width="20" height="20" fill="black">
              <animateColor attributeName="fill"
                            values="rgb(0,0,0); rgb(200,0,0); rgb(200,200,0)"
                            keyTimes="0; 0.5; 1"
                            keySplines="0 0 1 1; 0 0 1 1"
                            calcMode="spline" dur="2s" fill="freeze"/>
            </rect>
            """
        let spQuarter = try rasterAt(splineMarkup, time: 0.5, size: CGSize(width: 20, height: 20))
        #expect(spQuarter.matches(10, 10, [100, 0, 0, 255]))
        let spThreeQuarters = try rasterAt(splineMarkup, time: 1.5, size: CGSize(width: 20, height: 20))
        #expect(spThreeQuarters.matches(10, 10, [200, 100, 0, 255]))

        // calcMode="discrete"
        let discreteMarkup = """
            <rect width="20" height="20" fill="black">
              <animateColor attributeName="fill" values="rgb(200,0,0); rgb(0,200,0)"
                            calcMode="discrete" dur="2s" fill="freeze"/>
            </rect>
            """
        #expect(
            try rasterAt(discreteMarkup, time: 0.9, size: CGSize(width: 20, height: 20)).matches(
                10,
                10,
                [200, 0, 0, 255]
            )
        )
        #expect(
            try rasterAt(discreteMarkup, time: 1.1, size: CGSize(width: 20, height: 20)).matches(
                10,
                10,
                [0, 200, 0, 255]
            )
        )

        // by-only with accumulate="sum": base rgb(20, 0, 0), by rgb(40, 20, 0), dur=1s, repeatCount=3
        let byAccMarkup = """
            <rect width="20" height="20" fill="rgb(20, 0, 0)">
              <animateColor attributeName="fill" by="rgb(40, 20, 0)" dur="1s" repeatCount="3"
                            accumulate="sum" fill="freeze"/>
            </rect>
            """
        #expect(
            try rasterAt(byAccMarkup, time: 1.5, size: CGSize(width: 20, height: 20)).matches(
                10,
                10,
                [80, 30, 0, 255]
            )
        )
        #expect(
            try rasterAt(byAccMarkup, time: 3.0, size: CGSize(width: 20, height: 20)).matches(
                10,
                10,
                [140, 60, 0, 255]
            )
        )

        // from+by with additive="sum": base rgb(10, 20, 0) + from rgb(20, 0, 0) + by rgb(40, 60, 0)
        let fromByAddMarkup = """
            <rect width="20" height="20" fill="rgb(10, 20, 0)">
              <animateColor attributeName="fill" from="rgb(20, 0, 0)" by="rgb(40, 60, 0)" dur="2s"
                            additive="sum" fill="freeze"/>
            </rect>
            """
        #expect(
            try rasterAt(fromByAddMarkup, time: 1.0, size: CGSize(width: 20, height: 20)).matches(
                10,
                10,
                [50, 50, 0, 255]
            )
        )
        #expect(
            try rasterAt(fromByAddMarkup, time: 2.0, size: CGSize(width: 20, height: 20)).matches(
                10,
                10,
                [70, 80, 0, 255]
            )
        )
    }

    @Test("<id>.repeat(n)[±<clock>] resolves repeat-event syncbases for begin, end, offsets, and bounds")
    func repeatEventSyncbaseBeginEndAndOffsets() throws {
        // Driver `a` has dur=1s, repeatCount=3 -> interval [0, 3):
        //   a.repeat(1) fires at 1.0s
        //   a.repeat(2) fires at 2.0s
        //   a.repeat(3) NEVER fires (end of interval, not a 4th iteration)
        // `b` starts at a.repeat(1) + 500ms = 1.5s and ends at a.repeat(2) + 0.5s = 2.5s (out of dur=2s).
        // `c` starts at a.repeat(2) - 0.5s = 1.5s (negative offset) with dur=1s.
        // `d` waits on a.repeat(3) -> never starts!
        let markup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate id="b" attributeName="x" from="0" to="80"
                       begin="a.repeat(1) + 500ms" end="a.repeat(2) + 0.5s" dur="2s" fill="freeze"/>
            </rect>
            <rect x="0" y="10" width="10" height="10" fill="blue">
              <animate id="c" attributeName="x" from="0" to="100"
                       begin="a.repeat(2) - 0.5s" dur="1s" fill="freeze"/>
            </rect>
            <rect x="0" y="20" width="10" height="10" fill="green">
              <animate id="d" attributeName="x" from="0" to="80"
                       begin="a.repeat(3)" dur="1s" fill="freeze"/>
            </rect>
            <rect x="0" y="0" width="0" height="0" fill="none">
              <animate id="a" attributeName="opacity" from="1" to="0" begin="0s" dur="1s" repeatCount="3"/>
            </rect>
            """
        let size = CGSize(width: 120, height: 30)
        // Before 1.5s: b and c have not started (x=0).
        let at10 = try rasterAt(markup, time: 1.0, size: size)
        #expect(at10.matches(5, 5, [255, 0, 0, 255]))
        #expect(at10.matches(5, 15, [0, 0, 255, 255]))

        // At 2.0s: b is at (0.5 / 2.0) * 80 = 20; c is at (0.5 / 1.0) * 100 = 50; d stays at x=0.
        let at20 = try rasterAt(markup, time: 2.0, size: size)
        #expect(at20.matches(25, 5, [255, 0, 0, 255]))
        #expect(at20.matches(55, 15, [0, 0, 255, 255]))
        #expect(at20.matches(5, 25, [0, 128, 0, 255]))

        // At 3.5s: b ended at 2.5s -> frozen at (1.0 / 2.0) * 80 = 40; c finished at 100; d never started (x=0).
        let at35 = try rasterAt(markup, time: 3.5, size: size)
        #expect(at35.matches(45, 5, [255, 0, 0, 255]))
        #expect(at35.matches(105, 15, [0, 0, 255, 255]))
        #expect(at35.matches(5, 25, [0, 128, 0, 255]))

        // Fractional repeatCount="2.5" starts a 3rd partial iteration at t=2s, so repeat(2) DOES fire.
        let fractional = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="80" begin="f.repeat(2)" dur="1s" fill="freeze"/>
            </rect>
            <rect x="0" y="0" width="0" height="0" fill="none">
              <animate id="f" attributeName="opacity" from="1" to="0" begin="0s" dur="1s" repeatCount="2.5"/>
            </rect>
            """
        #expect(abs((try rasterAt(fractional, time: 2.5)).ink.minX - 40) <= 1)
    }

    @Test("repeat(n) handles chained, multi-interval, cyclic, and invalid repeat specifications")
    func repeatSyncbaseChainedMultiIntervalCyclesAndValidation() throws {
        // Multi-interval driver `a` runs [0, 3) and [5, 8) (dur=1s, repeatCount=3).
        // `a.repeat(1)` fires at 1s and 6s, driving `b` in [1, 2) and [6, 7) (dur=0.5s, repeatCount=2).
        // Chained `b.repeat(1)` fires at 1.5s and 6.5s, driving `c`.
        let chained = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate id="c" attributeName="x" from="0" to="80" begin="b.repeat(1)" dur="1s" fill="remove"/>
            </rect>
            <rect x="0" y="0" width="0" height="0" fill="none">
              <animate id="b" attributeName="opacity" from="1" to="0" begin="a.repeat(1)" dur="0.5s" repeatCount="2"/>
              <animate id="a" attributeName="opacity" from="1" to="0" begin="0s; 5s" dur="1s" repeatCount="3"/>
            </rect>
            """
        #expect(abs((try rasterAt(chained, time: 2.0)).ink.minX - 40) <= 1)
        #expect(abs((try rasterAt(chained, time: 4.0)).ink.minX - 0) <= 1)
        #expect(abs((try rasterAt(chained, time: 7.0)).ink.minX - 40) <= 1)

        // Ping-pong cycle and negative-offset cycle via repeat(1) terminate safely without hanging.
        let cycles = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate id="p1" attributeName="x" from="0" to="80" begin="0s; p2.repeat(1)" dur="1s" repeatCount="2" fill="remove"/>
              <animate id="p2" attributeName="x" from="80" to="0" begin="p1.repeat(1)" dur="1s" repeatCount="2" fill="remove"/>
            </rect>
            <rect x="20" y="10" width="10" height="10" fill="blue">
              <animate id="n1" attributeName="y" from="0" to="10" begin="0s; n2.repeat(1) - 2s" dur="1s" repeatCount="2"/>
              <animate id="n2" attributeName="y" from="0" to="10" begin="n1.repeat(1)" dur="1s" repeatCount="2"/>
            </rect>
            """
        let cyclicRaster = try rasterAt(cycles, time: 2.5, size: CGSize(width: 120, height: 20))
        #expect(cyclicRaster.ink.width > 0)

        // Invalid repeat specs (repeat(0), negative, fractional, non-numeric, empty) are rejected per SMIL 3.0.
        let invalidSpecs = """
            <rect x="10" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="80"
                       begin="drv.repeat(0); drv.repeat(-1); drv.repeat(1.5); drv.repeat(abc); drv.repeat()"
                       dur="1s" fill="freeze"/>
            </rect>
            <rect x="0" y="0" width="0" height="0" fill="none">
              <animate id="drv" attributeName="opacity" from="1" to="0" begin="0s" dur="1s" repeatCount="3"/>
            </rect>
            """
        let unchanged = try rasterAt(invalidSpecs, time: 2.0)
        #expect(abs(unchanged.ink.minX - 10) <= 1)
    }
}
