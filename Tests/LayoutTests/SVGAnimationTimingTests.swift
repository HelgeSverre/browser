import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG SMIL timing intervals, syncbase, min/max, and restart")
struct SVGAnimationTimingTests {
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
        size: CGSize = CGSize(width: 120, height: 20)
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

    @Test("semicolon-separated begin and end lists drive multiple intervals with freeze and remove")
    func multiIntervalBeginAndEndLists() throws {
        // Two intervals: [1s, 2s) and [4s, 5s) with fill="remove".
        let removeMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="80" begin="1s; 4s" dur="1s" fill="remove"/>
            </rect>
            """
        #expect(abs((try rasterAt(removeMarkup, time: 0.5)).ink.minX - 0) <= 1)
        #expect(abs((try rasterAt(removeMarkup, time: 1.5)).ink.minX - 40) <= 1)
        #expect(abs((try rasterAt(removeMarkup, time: 3.0)).ink.minX - 0) <= 1)
        #expect(abs((try rasterAt(removeMarkup, time: 4.5)).ink.minX - 40) <= 1)
        #expect(abs((try rasterAt(removeMarkup, time: 5.5)).ink.minX - 0) <= 1)

        // Paired begin/end lists: [0s, 1s) and [3s, 3.5s) out of dur=2s with fill="freeze".
        let pairedMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="100" begin="0s; 3s" end="1s; 3.5s" dur="2s" fill="freeze"/>
            </rect>
            """
        // First interval freezes at 1s/2s = 50.
        #expect(abs((try rasterAt(pairedMarkup, time: 2.0)).ink.minX - 50) <= 1)
        // Second interval ends at 3.5s -> 0.5s/2s = 25, then stays frozen at 25.
        #expect(abs((try rasterAt(pairedMarkup, time: 3.25)).ink.minX - 12.5) <= 1.5)
        #expect(abs((try rasterAt(pairedMarkup, time: 4.0)).ink.minX - 25) <= 1)

        // When explicit finite end precedes a later begin, that later begin does not start.
        let unmatchedEnd = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="100" begin="0s; 5s" end="1s" dur="2s" fill="remove"/>
            </rect>
            """
        #expect(abs((try rasterAt(unmatchedEnd, time: 0.5)).ink.minX - 25) <= 1)
        #expect(abs((try rasterAt(unmatchedEnd, time: 5.5)).ink.minX - 0) <= 1)
    }

    @Test(
        "syncbase timing resolves id.begin and id.end with positive/negative offsets and forward references"
    )
    func syncbaseChainingAndOffsets() throws {
        // B appears before A in DOM order, starts at a.end + 0.5s (3.5s) and ends at a.end + 1.5s (4.5s).
        // C starts at b.begin - 0.5s (3.0s) and runs for 2s.
        let markup = """
            <rect x="0" y="0" width="10" height="10" fill="blue">
              <animate id="b" attributeName="x" from="0" to="80" begin="a.end + 500ms" end="a.end + 1.5s" dur="2s" fill="freeze"/>
            </rect>
            <rect x="0" y="10" width="10" height="10" fill="green">
              <animate id="c" attributeName="x" from="0" to="100" begin="b.begin - 0.5s" dur="2s" fill="freeze"/>
            </rect>
            <rect x="0" y="0" width="0" height="0" fill="none">
              <animate id="a" attributeName="opacity" from="1" to="0" begin="1s" dur="2s"/>
            </rect>
            """
        // At t=3.25s: B has not started (x=0 on top row), C is at (3.25 - 3.0)/2 = 12.5 (bottom row).
        let at325 = try rasterAt(markup, time: 3.25, size: CGSize(width: 120, height: 20))
        #expect(at325[5, 5][2] > 200)
        #expect(at325[17, 15][1] > 100)

        // At t=4.0s: B is at (4.0 - 3.5)/2 = 0.25 -> x=20; C is at (4.0 - 3.0)/2 = 0.5 -> x=50.
        let at40 = try rasterAt(markup, time: 4.0, size: CGSize(width: 120, height: 20))
        #expect(at40[25, 5][2] > 200)
        #expect(at40[55, 15][1] > 100)

        // At t=5.0s: B ended at 4.5s -> frozen at (1.0/2.0)*80 = 40.
        let at50 = try rasterAt(markup, time: 5.0, size: CGSize(width: 120, height: 20))
        #expect(at50[45, 5][2] > 200)
    }

    @Test("syncbase handles ping-pong cycles and pure/negative cycles without hanging")
    func syncbaseCyclesAndPingPong() throws {
        // Ping-pong cycle: A runs [0,1), [2,3), ...; B runs [1,2), [3,4), ...
        let pingPong = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate id="a" attributeName="x" from="0" to="80" begin="0s; b.end" dur="1s" fill="remove"/>
              <animate id="b" attributeName="x" from="80" to="0" begin="a.end" dur="1s" fill="remove"/>
            </rect>
            """
        #expect(abs((try rasterAt(pingPong, time: 0.5)).ink.minX - 40) <= 1)
        #expect(abs((try rasterAt(pingPong, time: 1.25)).ink.minX - 60) <= 1)
        #expect(abs((try rasterAt(pingPong, time: 2.5)).ink.minX - 40) <= 1)
        #expect(abs((try rasterAt(pingPong, time: 3.75)).ink.minX - 20) <= 1)

        // Pure unseeded cycle and negative-offset cycle must terminate safely.
        let degenerateCycles = """
            <rect x="15" y="0" width="10" height="10" fill="red">
              <animate id="p1" attributeName="x" from="0" to="80" begin="p2.end" dur="1s"/>
              <animate id="p2" attributeName="x" from="0" to="80" begin="p1.end" dur="1s"/>
              <animate id="n1" attributeName="y" from="0" to="10" begin="0s; n2.begin - 1s" dur="1s"/>
              <animate id="n2" attributeName="y" from="0" to="10" begin="n1.begin" dur="1s"/>
            </rect>
            """
        let safe = try rasterAt(degenerateCycles, time: 2.0)
        #expect(abs(safe.ink.minX - 15) <= 1)
    }

    @Test("min and max bound active duration, freeze during min extension, and ignore invalid min > max")
    func minAndMaxActiveDuration() throws {
        // min="3s" extends dur="1s" to [0s, 3s), freezing at final value during [1s, 3s) even with fill="remove",
        // then removing at t >= 3s. Syncbase `a.end` fires at 3s.
        let minMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate id="a" attributeName="x" from="0" to="80" begin="0s" dur="1s" min="3s" fill="remove"/>
            </rect>
            <rect x="0" y="10" width="10" height="10" fill="blue">
              <animate attributeName="x" from="0" to="60" begin="a.end" dur="1s" fill="freeze"/>
            </rect>
            """
        let at2 = try rasterAt(minMarkup, time: 2.0, size: CGSize(width: 120, height: 20))
        // Red rect is frozen at x=80 during min extension; blue rect hasn't started (x=0).
        #expect(at2[85, 5][0] > 200)
        #expect(at2[5, 15][2] > 200)

        let at35 = try rasterAt(minMarkup, time: 3.5, size: CGSize(width: 120, height: 20))
        // Red rect reverted to x=0 after min ended at 3s; blue rect is halfway to 60 (x=30).
        #expect(at35[5, 5][0] > 200)
        #expect(at35[35, 15][2] > 200)

        // max="1.5s" truncates dur="3s" at 1.5s (progress 0.5 -> x=50).
        let maxMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="100" begin="0s" dur="3s" max="1.5s" fill="freeze"/>
            </rect>
            """
        #expect(abs((try rasterAt(maxMarkup, time: 2.5)).ink.minX - 50) <= 1)

        // SMIL 3.0 §5.4.3: when max < min, both min and max are ignored (dur="2s" runs unmodified).
        let conflictMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="100" begin="0s" dur="2s" min="4s" max="1s" fill="remove"/>
            </rect>
            """
        #expect(abs((try rasterAt(conflictMarkup, time: 1.5)).ink.minX - 75) <= 1)
        #expect(abs((try rasterAt(conflictMarkup, time: 2.5)).ink.minX - 0) <= 1)
    }

    @Test("restart=always, whenNotActive, and never govern overlapping and subsequent intervals")
    func restartModes() throws {
        func markup(_ mode: String) -> String {
            """
            <rect x="0" y="0" width="10" height="10" fill="red">
              <animate attributeName="x" from="0" to="100" begin="0s; 1s; 3s" dur="2s"
                       restart="\(mode)" fill="freeze"/>
            </rect>
            """
        }

        // always: [0,1) cut short by restart at 1s -> [1,3) -> [3,5).
        #expect(abs((try rasterAt(markup("always"), time: 1.5)).ink.minX - 25) <= 1)
        #expect(abs((try rasterAt(markup("always"), time: 3.5)).ink.minX - 25) <= 1)

        // whenNotActive: [0,2) ignores 1s while active, then starts [3,5).
        #expect(abs((try rasterAt(markup("whenNotActive"), time: 1.5)).ink.minX - 75) <= 1)
        #expect(abs((try rasterAt(markup("whenNotActive"), time: 2.5)).ink.minX - 100) <= 1)
        #expect(abs((try rasterAt(markup("whenNotActive"), time: 3.5)).ink.minX - 25) <= 1)

        // never: only [0,2) runs; both 1s and 3s are ignored.
        #expect(abs((try rasterAt(markup("never"), time: 1.5)).ink.minX - 75) <= 1)
        #expect(abs((try rasterAt(markup("never"), time: 3.5)).ink.minX - 100) <= 1)
    }
}
