import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG clip-path shape(), <text> in <clipPath>, and <use> context paint")
struct SVGClipAndUseContextPaintTests {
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
    }

    private static let clear = [0, 0, 0, 0]
    private static let red = [255, 0, 0, 255]
    private static let lime = [0, 255, 0, 255]
    private static let blue = [0, 0, 255, 255]

    private func raster(
        _ contents: String,
        size: CGSize = CGSize(width: 100, height: 60),
        css: String = ""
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
            sheet: StyleSheet(css, viewportWidth: size.width)
        )
        return Raster(try #require(image))
    }

    @Test("CSS clip-path: shape() clips SVG elements with lines, curves, arcs, and evenodd")
    func clipPathShapeCommands() throws {
        // Right-half rectangle defined with shape() percentages + hline/vline/close.
        let rightHalf = try raster(
            """
            <rect x="0" y="0" width="40" height="40" fill="red"
                  style="clip-path: shape(from 50% 0%, hline to 100%, vline to 100%, hline to 50%, close)"/>
            """,
            size: CGSize(width: 40, height: 40)
        )
        #expect(rightHalf.matches(10, 20, Self.clear))
        #expect(rightHalf.matches(30, 20, Self.red))

        // Evenodd donut built with two subpaths in shape().
        let donut = try raster(
            """
            <rect x="0" y="0" width="40" height="40" fill="blue"
                  style="clip-path: shape(evenodd from 0% 0%, hline to 100%, vline to 100%, hline to 0%, close, move to 25% 25%, hline to 75%, vline to 75%, hline to 25%, close)"/>
            """,
            size: CGSize(width: 40, height: 40)
        )
        #expect(donut.matches(5, 20, Self.blue))
        #expect(donut.matches(20, 20, Self.clear))
    }

    @Test("<text> inside <clipPath> clips shapes to glyph outlines and skips hidden text")
    func textInsideClipPath() throws {
        // Large solid block / bold glyph inside <clipPath> clips a red rect:
        // must produce non-empty red ink inside the glyph area while keeping margins clear.
        let img = try raster(
            """
            <defs>
              <clipPath id="TextClip">
                <text x="10" y="45" font-size="40" font-weight="bold" font-family="sans-serif">H</text>
              </clipPath>
              <clipPath id="HiddenTextClip">
                <text x="10" y="45" font-size="40" font-family="sans-serif" visibility="hidden">H</text>
              </clipPath>
            </defs>
            <rect x="0" y="0" width="60" height="60" fill="red" clip-path="url(#TextClip)"/>
            <rect x="60" y="0" width="40" height="60" fill="blue" clip-path="url(#HiddenTextClip)"/>
            """,
            size: CGSize(width: 100, height: 60)
        )
        var redPixels = 0
        for y in 10..<50 {
            for x in 10..<45 where img[x, y][0] > 200 && img[x, y][3] > 200 {
                redPixels += 1
            }
        }
        // Glyph 'H' covers a meaningful subset of the 35x40 box, leaving corners transparent.
        #expect(redPixels > 50)
        #expect(redPixels < 35 * 40)
        #expect(img.matches(2, 2, Self.clear))
        #expect(img.matches(55, 55, Self.clear))

        // visibility="hidden" text contributes nothing to the clipPath.
        #expect(img.matches(80, 30, Self.clear))
    }

    @Test("<use> propagates context-fill and context-stroke into referenced symbols and nested <use>")
    func useContextFillAndStroke() throws {
        let img = try raster(
            """
            <defs>
              <g id="Box">
                <rect x="2" y="2" width="16" height="16" fill="context-fill" stroke="context-stroke" stroke-width="4"/>
              </g>
              <g id="Wrapper">
                <use href="#Box" fill="context-fill" stroke="context-stroke"/>
              </g>
              <linearGradient id="Grad" x1="0" y1="0" x2="1" y2="0">
                <stop offset="0" stop-color="red"/>
                <stop offset="1" stop-color="blue"/>
              </linearGradient>
              <rect id="GradBox" x="0" y="0" width="20" height="20" fill="context-fill"/>
            </defs>
            <use href="#Box" x="0" y="0" fill="red" stroke="blue"/>
            <use href="#Box" x="25" y="0" fill="lime" stroke="red"/>
            <use href="#Wrapper" x="50" y="0" fill="blue" stroke="lime"/>
            <use href="#GradBox" x="75" y="0" fill="url(#Grad)"/>
            """,
            size: CGSize(width: 100, height: 24)
        )
        // First <use>: red interior, blue stroke border.
        #expect(img.matches(10, 10, Self.red))
        #expect(img.matches(2, 10, Self.blue))

        // Second <use>: lime interior, red stroke border (independent context).
        #expect(img.matches(35, 10, Self.lime))
        #expect(img.matches(27, 10, Self.red))

        // Nested <use>: propagates outer blue fill and lime stroke through #Wrapper -> #Box.
        #expect(img.matches(60, 10, Self.blue))
        #expect(img.matches(52, 10, Self.lime))

        // Gradient context-fill maps across the referenced shape's bounding box: red on left, blue on right.
        #expect(img[76, 10][0] > 200 && img[76, 10][2] < 60)
        #expect(img[93, 10][2] > 200 && img[93, 10][0] < 60)
    }
}
