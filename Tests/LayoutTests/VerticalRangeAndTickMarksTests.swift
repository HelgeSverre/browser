import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Vertical writing-mode <input type=range>, <progress>, <meter>, and <datalist> tick marks")
struct VerticalRangeAndTickMarksTests {
    private func layoutResult(
        _ html: String,
        css: String = "",
        viewport: CGSize = CGSize(width: 320, height: 240)
    ) -> (Node, LayoutEngine, LayoutResult) {
        let doc = HTMLParser.parse(html)
        let engine = LayoutEngine(doc, css: css, viewport: viewport, images: [:], fonts: [:])
        let result = engine.paint(scroll: 0)
        return (doc, engine, result)
    }

    private func filledRects(in commands: [DrawCommand]) -> [(rect: CGRect, color: Color)] {
        commands.compactMap { command in
            if case .fill(let rect, let color, _) = command {
                return (rect, color)
            }
            return nil
        }
    }

    @Test(
        "vertical writing-mode swaps intrinsic default size of <input type=range> to 16x129 and paints vertically"
    )
    func verticalRangeDefaultSizeAndPainting() throws {
        let (doc, _, result) = layoutResult(
            """
            <!doctype html>
            <body style="margin:0">
              <input id="h" type="range" value="25">
              <input id="vrl" type="range" value="25" style="writing-mode: vertical-rl; accent-color: rgb(255, 0, 0)">
              <input id="slr" type="range" value="25" style="writing-mode: sideways-lr; accent-color: rgb(0, 128, 0)">
            </body>
            """
        )
        let hNode = try #require(doc.descendants.first { $0["id"] == "h" })
        let vrlNode = try #require(doc.descendants.first { $0["id"] == "vrl" })
        let slrNode = try #require(doc.descendants.first { $0["id"] == "slr" })
        let hFrame = try #require(result.frames[ObjectIdentifier(hNode)])
        let vrlFrame = try #require(result.frames[ObjectIdentifier(vrlNode)])
        let slrFrame = try #require(result.frames[ObjectIdentifier(slrNode)])

        #expect(hFrame.size == CGSize(width: 129, height: 16))
        #expect(vrlFrame.size == CGSize(width: 16, height: 129))
        #expect(slrFrame.size == CGSize(width: 16, height: 129))

        let fills = filledRects(in: result.displayList.commands)
        // Red vertical-rl (top-to-bottom): value=25% puts thumb in upper half of vrlFrame.
        let redFills = fills.filter { $0.color.x > 0.9 && $0.color.y < 0.1 && $0.color.z < 0.1 }
        let redThumb = try #require(
            redFills.first { abs($0.rect.width - $0.rect.height) < 1 && $0.rect.width >= 10 }
        )
        #expect(redThumb.rect.midY < vrlFrame.midY)
        // Red fill bar is vertical (taller than wide) and starts near top of vrlFrame.
        let redTrackFill = try #require(redFills.first { $0.rect.height > $0.rect.width * 2 })
        #expect(abs(redTrackFill.rect.minY - vrlFrame.minY) < 2)

        // Green sideways-lr (bottom-to-top): value=25% puts thumb in lower half of slrFrame.
        let greenFills = fills.filter { $0.color.y > 0.4 && $0.color.x < 0.1 && $0.color.z < 0.1 }
        let greenThumb = try #require(
            greenFills.first { abs($0.rect.width - $0.rect.height) < 1 && $0.rect.width >= 10 }
        )
        #expect(greenThumb.rect.midY > slrFrame.midY)
        // Green fill bar grows upward from bottom of slrFrame.
        let greenTrackFill = try #require(greenFills.first { $0.rect.height > $0.rect.width * 2 })
        #expect(abs(greenTrackFill.rect.maxY - slrFrame.maxY) < 2)
    }

    @Test(
        "vertical <progress> and <meter> paint vertical tracks, directional fills, and indeterminate segments"
    )
    func verticalProgressAndMeterPainting() throws {
        let (doc, _, result) = layoutResult(
            """
            <!doctype html>
            <body style="margin:0">
              <progress id="p-ttb" value="30" max="100"
                style="writing-mode: vertical-lr; width: 16px; height: 100px; accent-color: rgb(255, 0, 0)"></progress>
              <progress id="p-btt" value="30" max="100"
                style="writing-mode: sideways-lr; width: 16px; height: 100px; accent-color: rgb(0, 0, 255)"></progress>
              <progress id="p-ind"
                style="writing-mode: vertical-rl; width: 16px; height: 100px; accent-color: rgb(180, 0, 180)"></progress>
              <meter id="m-btt" value="0.4" min="0" max="1" optimum="0.8"
                style="writing-mode: vertical-rl; direction: rtl; width: 16px; height: 100px; accent-color: rgb(0, 160, 0)"></meter>
            </body>
            """
        )
        let pTTBNode = try #require(doc.descendants.first { $0["id"] == "p-ttb" })
        let pBTTNode = try #require(doc.descendants.first { $0["id"] == "p-btt" })
        let pIndNode = try #require(doc.descendants.first { $0["id"] == "p-ind" })
        let mBTTNode = try #require(doc.descendants.first { $0["id"] == "m-btt" })
        let pTTB = try #require(result.frames[ObjectIdentifier(pTTBNode)])
        let pBTT = try #require(result.frames[ObjectIdentifier(pBTTNode)])
        let pInd = try #require(result.frames[ObjectIdentifier(pIndNode)])
        let mBTT = try #require(result.frames[ObjectIdentifier(mBTTNode)])

        let fills = filledRects(in: result.displayList.commands)
        let redFill = try #require(fills.first { $0.color.x > 0.9 && $0.color.y < 0.1 && $0.color.z < 0.1 })
        let blueFill = try #require(fills.first { $0.color.z > 0.9 && $0.color.x < 0.1 && $0.color.y < 0.1 })
        let purpleFill = try #require(
            fills.first { $0.color.x > 0.6 && $0.color.z > 0.6 && $0.color.y < 0.1 }
        )
        let greenFill = try #require(fills.first { $0.color.y > 0.5 && $0.color.x < 0.1 && $0.color.z < 0.1 })

        // p-ttb (vertical-lr LTR): 30px tall fill starting at top of pTTB.
        #expect(abs(redFill.rect.height - 30) < 1)
        #expect(abs(redFill.rect.minY - pTTB.minY) < 1)
        #expect(redFill.rect.height > redFill.rect.width)

        // p-btt (sideways-lr LTR): 30px tall fill anchored at bottom of pBTT.
        #expect(abs(blueFill.rect.height - 30) < 1)
        #expect(abs(blueFill.rect.maxY - pBTT.maxY) < 1)

        // p-ind (indeterminate vertical): centered 30px tall vertical segment inside pInd.
        #expect(abs(purpleFill.rect.height - 30) < 1)
        #expect(abs(purpleFill.rect.midY - pInd.midY) < 1)

        // m-btt (vertical-rl RTL): 40px tall fill anchored at bottom of mBTT.
        #expect(abs(greenFill.rect.height - 40) < 1)
        #expect(abs(greenFill.rect.maxY - mBTT.maxY) < 1)
    }

    @Test("vertical range honors ::-webkit-slider-runnable-track and ::-webkit-slider-thumb pseudo-parts")
    func verticalRangePseudoParts() throws {
        let (doc, _, result) = layoutResult(
            """
            <!doctype html>
            <body style="margin:0">
              <input id="styled" type="range" value="0" style="writing-mode: vertical-rl; width: 20px; height: 120px">
            </body>
            """,
            css: """
                input::-webkit-slider-runnable-track { width: 8px; background: rgb(10, 20, 30) }
                input::-webkit-slider-thumb { width: 14px; height: 20px; background: rgb(250, 120, 10) }
                """
        )
        let styledNode = try #require(doc.descendants.first { $0["id"] == "styled" })
        let frame = try #require(result.frames[ObjectIdentifier(styledNode)])
        let fills = filledRects(in: result.displayList.commands)
        let trackFill = try #require(
            fills.first { $0.color.x < 0.1 && $0.color.y < 0.15 && $0.color.z > 0.08 && $0.color.z < 0.2 }
        )
        let thumbFill = try #require(fills.first { $0.color.x > 0.9 && $0.color.y > 0.4 && $0.color.z < 0.1 })

        #expect(abs(trackFill.rect.width - 8) < 0.5)
        #expect(abs(trackFill.rect.height - 120) < 0.5)
        #expect(abs(thumbFill.rect.width - 14) < 0.5)
        #expect(abs(thumbFill.rect.height - 20) < 0.5)
        // Value 0 in vertical-rl LTR sits at the top edge of the control.
        #expect(abs(thumbFill.rect.minY - frame.minY) < 1)
    }

    @Test(
        "<input type=range list=...> renders tick marks for valid numeric <option> values in horizontal and vertical orientations"
    )
    func datalistTickMarksBothOrientations() throws {
        // Horizontal range with 3 valid numeric options (0, 50, 100) plus invalid/out-of-range/disabled/off-step options.
        let (_, _, horizResult) = layoutResult(
            """
            <!doctype html>
            <body style="margin:0">
              <datalist id="ticks">
                <option value="0"></option>
                <option value="50"></option>
                <option value="100"></option>
                <option value="25"></option>
                <option value="200"></option>
                <option value="bad"></option>
                <option value="40" disabled></option>
              </datalist>
              <input id="hr" type="range" min="0" max="100" step="10" value="0" list="ticks"
                style="margin:0; width:116px; height:16px">
            </body>
            """
        )
        let horizFills = filledRects(in: horizResult.displayList.commands)
        // Tick marks are 1px wide vertical bars. Valid ticks are 0, 50, 100 (25 is step-mismatch, 200 out-of-range, bad non-numeric, 40 disabled).
        let horizTicks = horizFills.filter { abs($0.rect.width - 1) < 0.01 && $0.rect.height >= 4 }
        #expect(horizTicks.count == 3)
        let tickXs = horizTicks.map { Double($0.rect.midX) }.sorted()
        // Bounds width=116, diameter=16 -> travel [8...108]: 0% -> 8, 50% -> 58, 100% -> 108.
        #expect(abs(tickXs[0] - 8) < 0.5)
        #expect(abs(tickXs[1] - 58) < 0.5)
        #expect(abs(tickXs[2] - 108) < 0.5)

        // Vertical sideways-lr range (bottom-to-top) with 3 valid ticks (0, 25, 100).
        let (_, _, vertResult) = layoutResult(
            """
            <!doctype html>
            <body style="margin:0">
              <datalist id="vticks">
                <option value="0"></option>
                <option value="25"></option>
                <option value="100"></option>
              </datalist>
              <input id="vr" type="range" min="0" max="100" value="0" list="vticks"
                style="margin:0; writing-mode: sideways-lr; width:16px; height:116px">
            </body>
            """
        )
        let vertFills = filledRects(in: vertResult.displayList.commands)
        let vertTicks = vertFills.filter { abs($0.rect.height - 1) < 0.01 && $0.rect.width >= 4 }
        #expect(vertTicks.count == 3)
        let tickYs = vertTicks.map { Double($0.rect.midY) }.sorted()
        // Bottom-to-top travel [8...108]: 100% -> 8, 25% -> 83, 0% -> 108.
        #expect(abs(tickYs[0] - 8) < 0.5)
        #expect(abs(tickYs[1] - 83) < 0.5)
        #expect(abs(tickYs[2] - 108) < 0.5)
    }

    @Test("RangeGeometry maps CGPoint pointer coordinates and grab offsets across all four orientations")
    func rangeGeometryAllFourOrientations() throws {
        // Horizontal LTR & RTL
        let hBounds = CGRect(x: 0, y: 0, width: 116, height: 16)
        let ltr = RangeGeometry(bounds: hBounds, orientation: .leftToRight)
        let rtl = RangeGeometry(bounds: hBounds, orientation: .rightToLeft)
        #expect(!ltr.isVertical && !ltr.rightToLeft)
        #expect(!rtl.isVertical && rtl.rightToLeft)
        let ltrFrac = try #require(ltr.fraction(at: CGPoint(x: 33, y: 8)))
        let rtlFrac = try #require(rtl.fraction(at: CGPoint(x: 33, y: 8)))
        #expect(abs(ltrFrac - 0.25) < 1e-6)
        #expect(abs(rtlFrac - 0.75) < 1e-6)

        // Vertical top-to-bottom (`vertical-rl` LTR): y=8 -> 0.0, y=58 -> 0.5, y=108 -> 1.0
        let vBounds = CGRect(x: 10, y: 0, width: 16, height: 116)
        let ttb = RangeGeometry(bounds: vBounds, orientation: .topToBottom)
        #expect(ttb.isVertical)
        let ttbFrac1 = try #require(ttb.fraction(at: CGPoint(x: 18, y: 28)))
        let ttbFrac2 = try #require(ttb.fraction(at: CGPoint(x: 18, y: 78)))
        #expect(abs(ttbFrac1 - 0.2) < 1e-6)
        #expect(abs(ttbFrac2 - 0.7) < 1e-6)
        // Grab offset near thumb at 0.2 (center y=28): clicking y=31 yields offset +3.
        let ttbGrab = try #require(ttb.grabOffset(at: CGPoint(x: 18, y: 31), fraction: 0.2))
        #expect(abs(ttbGrab - 3) < 1e-6)
        let ttbDragged = try #require(ttb.fraction(at: CGPoint(x: 18, y: 81), offset: ttbGrab))
        #expect(abs(ttbDragged - 0.7) < 1e-6)

        // Vertical bottom-to-top (`sideways-lr` LTR / `vertical-rl` RTL): y=108 -> 0.0, y=8 -> 1.0
        let btt = RangeGeometry(bounds: vBounds, orientation: .bottomToTop)
        #expect(btt.isVertical)
        let bttFrac1 = try #require(btt.fraction(at: CGPoint(x: 18, y: 28)))
        let bttFrac2 = try #require(btt.fraction(at: CGPoint(x: 18, y: 88)))
        #expect(abs(bttFrac1 - 0.8) < 1e-6)
        #expect(abs(bttFrac2 - 0.2) < 1e-6)

        // Verify RangeGeometry resolved via ClientBox reflects computed writing-mode + direction.
        let (doc, engine, _) = layoutResult(
            """
            <!doctype html>
            <body style="margin:0">
              <input id="ttb" type="range" style="writing-mode: vertical-lr">
              <input id="btt1" type="range" style="writing-mode: sideways-lr">
              <input id="btt2" type="range" style="writing-mode: vertical-rl; direction: rtl">
              <input id="ttb2" type="range" style="writing-mode: sideways-lr; direction: rtl">
            </body>
            """
        )
        let boxes = engine.clientBoxes(scroll: 0)
        for (id, expected): (String, RangeOrientation) in [
            ("ttb", .topToBottom),
            ("btt1", .bottomToTop),
            ("btt2", .bottomToTop),
            ("ttb2", .topToBottom),
        ] {
            let node = try #require(doc.descendants.first { $0["id"] == id })
            let rangeGeom = try #require(boxes[ObjectIdentifier(node)]?.rangeGeometry(scale: 1))
            #expect(rangeGeom.orientation == expected)
        }
    }
}
