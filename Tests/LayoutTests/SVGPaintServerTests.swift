import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG paint servers")
struct SVGPaintServerTests {
    /// The red component of the pixel at `x` in the middle row of a 100 by 20 raster.
    private func red(
        at x: Int,
        _ contents: String,
        root: String = ""
    ) throws -> Int {
        let document = HTMLParser.parse("<svg \(root)>\(contents)</svg>")
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let size = CGSize(width: 100, height: 20)
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: size,
                scale: 1,
                currentColor: Color(0, 0, 0, 1),
                sheet: StyleSheet("", viewportWidth: size.width),
                image: { _ in nil }
            )
        )
        let bytes = Array(try #require(image.dataProvider?.data) as Data)
        return Int(bytes[10 * image.bytesPerRow + x * 4])
    }

    private static let blackToWhite = "<stop stop-color='black'/><stop offset='1' stop-color='white'/>"

    /// Halfway between black and white is 50% in encoded values and about 73.5% in linear light.
    @Test(
        "linear gradients blend in the color space of color-interpolation",
        arguments: [
            ("<linearGradient id='g'>\(blackToWhite)</linearGradient>", 128),
            ("<linearGradient id='g' color-interpolation='auto'>\(blackToWhite)</linearGradient>", 128),
            ("<linearGradient id='g' color-interpolation='sRGB'>\(blackToWhite)</linearGradient>", 128),
            ("<linearGradient id='g' color-interpolation='linearRGB'>\(blackToWhite)</linearGradient>", 188),
            (
                "<linearGradient id='g' style='color-interpolation: linearRGB'>\(blackToWhite)</linearGradient>",
                188
            ),
            // Not a keyword of the property.
            ("<linearGradient id='g' color-interpolation='bogus'>\(blackToWhite)</linearGradient>", 128),
        ]
    )
    func linearGradient(gradient: String, expected: Int) throws {
        let value = try red(at: 50, "<defs>\(gradient)</defs><rect width='100' height='20' fill='url(#g)'/>")
        #expect(abs(value - expected) <= 6)
    }

    @Test(
        "radial gradients blend in the color space of color-interpolation",
        arguments: [("", 128), ("color-interpolation='linearRGB'", 188), ("color-interpolation='sRGB'", 128)]
    )
    func radialGradient(attribute: String, expected: Int) throws {
        // Black in the middle and white at the edge, so 25 units out is halfway.
        let value = try red(
            at: 75,
            """
            <defs><radialGradient id='g' \(attribute)>\(Self.blackToWhite)</radialGradient></defs>
            <rect width='100' height='20' fill='url(#g)'/>
            """
        )
        #expect(abs(value - expected) <= 6)
    }

    @Test("a shape's own color-interpolation does not change the gradient that paints it")
    func shapeProperty() throws {
        let value = try red(
            at: 50,
            """
            <defs><linearGradient id='g'>\(Self.blackToWhite)</linearGradient></defs>
            <rect width='100' height='20' fill='url(#g)' color-interpolation='linearRGB'/>
            """
        )
        #expect(abs(value - 128) <= 6)
    }

    @Test(
        "gradients inherit color-interpolation from their ancestors and a nearer value wins",
        arguments: [
            ("color-interpolation='linearRGB'", "", 188),
            ("color-interpolation='linearRGB'", "color-interpolation='sRGB'", 128),
            ("", "color-interpolation='linearRGB'", 188),
        ]
    )
    func inheritance(root: String, gradient: String, expected: Int) throws {
        let value = try red(
            at: 50,
            """
            <defs><linearGradient id='g' \(gradient)>\(Self.blackToWhite)</linearGradient></defs>
            <rect width='100' height='20' fill='url(#g)'/>
            """,
            root: root
        )
        #expect(abs(value - expected) <= 6)
    }

    @Test("color-interpolation is inherited and accepts only its keywords")
    func property() {
        #expect(StyleSheet.supports("color-interpolation: linearRGB"))
        #expect(StyleSheet.supports("color-interpolation: sRGB"))
        #expect(StyleSheet.supports("color-interpolation: auto"))
        #expect(!StyleSheet.supports("color-interpolation: fast"))
    }
}
