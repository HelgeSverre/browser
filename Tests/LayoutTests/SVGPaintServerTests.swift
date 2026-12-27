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

    private func pixel(
        at x: Int,
        y: Int = 10,
        _ contents: String,
        size: CGSize = CGSize(width: 100, height: 20)
    ) throws -> [UInt8] {
        let document = HTMLParser.parse(
            "<svg width='\(Int(size.width))' height='\(Int(size.height))' viewBox='0 0 \(Int(size.width)) \(Int(size.height))'>\(contents)</svg>"
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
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
        let offset = y * image.bytesPerRow + x * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    @Test(
        "radialGradient negative r or fr falls back to paint fallback while r=0 and coincident circles paint last stop"
    )
    func radialGradientRadiusAndCoincidentEdges() throws {
        // Negative r -> invalid paint server -> uses fallback color blue.
        let negR = try pixel(
            at: 50,
            """
            <defs>
              <radialGradient id='g' r='-0.5'>
                <stop offset='0' stop-color='red'/>
                <stop offset='1' stop-color='lime'/>
              </radialGradient>
            </defs>
            <rect width='100' height='20' fill='url(#g) blue'/>
            """
        )
        #expect(negR == [0, 0, 255, 255])

        // Negative fr -> invalid paint server -> uses fallback color blue (and transparent without fallback).
        let negFR = try pixel(
            at: 50,
            """
            <defs>
              <radialGradient id='g' r='0.5' fr='-0.1'>
                <stop offset='0' stop-color='red'/>
                <stop offset='1' stop-color='lime'/>
              </radialGradient>
            </defs>
            <rect width='100' height='20' fill='url(#g) blue'/>
            """
        )
        #expect(negFR == [0, 0, 255, 255])

        let negFRNoFallback = try pixel(
            at: 50,
            """
            <defs>
              <radialGradient id='g' r='0.5' fr='-0.1'>
                <stop offset='0' stop-color='red'/>
                <stop offset='1' stop-color='lime'/>
              </radialGradient>
            </defs>
            <rect width='100' height='20' fill='url(#g)'/>
            """
        )
        #expect(negFRNoFallback == [0, 0, 0, 0])

        // r == 0 -> paints solid last stop color (lime), NOT fallback.
        let zeroR = try pixel(
            at: 50,
            """
            <defs>
              <radialGradient id='g' r='0'>
                <stop offset='0' stop-color='red'/>
                <stop offset='1' stop-color='lime'/>
              </radialGradient>
            </defs>
            <rect width='100' height='20' fill='url(#g) blue'/>
            """
        )
        #expect(zeroR == [0, 255, 0, 255])

        // Coincident focal and outer circles (fx==cx, fy==cy, fr==r) -> paints solid last stop color (lime).
        let coincident = try pixel(
            at: 50,
            """
            <defs>
              <radialGradient id='g' cx='0.5' cy='0.5' r='0.4' fx='0.5' fy='0.5' fr='0.4'>
                <stop offset='0' stop-color='red'/>
                <stop offset='1' stop-color='lime'/>
              </radialGradient>
            </defs>
            <rect width='100' height='20' fill='url(#g) blue'/>
            """
        )
        #expect(coincident == [0, 255, 0, 255])
    }

    @Test("radialGradient clamps out-of-circle focal point onto outer circumference safely")
    func radialGradientFocalPointClamping() throws {
        // Outer circle centered at (50, 50) radius 40 in userSpaceOnUse: right edge is x=90.
        // fx=160 lies far outside the circle and must clamp to x≈90, so x=88 is near red (stop 0)
        // while x=12 (opposite edge) is near blue (stop 1).
        let svg = """
            <defs>
              <radialGradient id='g' gradientUnits='userSpaceOnUse' cx='50' cy='50' r='40' fx='160' fy='50'>
                <stop offset='0' stop-color='rgb(255,0,0)'/>
                <stop offset='1' stop-color='rgb(0,0,255)'/>
              </radialGradient>
            </defs>
            <rect x='0' y='0' width='100' height='100' fill='url(#g)'/>
            """
        let nearClampedFocus = try pixel(at: 88, y: 50, svg, size: CGSize(width: 100, height: 100))
        let midCircle = try pixel(at: 50, y: 50, svg, size: CGSize(width: 100, height: 100))
        let farEdge = try pixel(at: 12, y: 50, svg, size: CGSize(width: 100, height: 100))
        #expect(nearClampedFocus[0] > 220 && nearClampedFocus[2] < 40)
        #expect(midCircle[0] > 80 && midCircle[2] > 80)
        #expect(farEdge[2] > 220 && farEdge[0] < 40)
    }

    @Test("radialGradient supports fr >= r and off-center repeat/reflect spreadMethod")
    func radialGradientFrGreaterOrEqualAndOffCenterSpread() throws {
        // 1. Concentric shrinking gradient (`fr > r`) with `spreadMethod="repeat"`:
        //    fr=40 (red, t=0), r=20 (blue, t=1), period=20px.
        //    At radius 10 from center (x=60): t=1.5 -> mid-period (purple), NOT clamped solid blue!
        //    At radius 50 from center (x=100-50=0 -> x=10, dist=40 -> t=0 red; x=0, dist=50 -> t=-0.5 purple!).
        let shrinkingRepeat = """
            <defs>
              <radialGradient id='g' gradientUnits='userSpaceOnUse' cx='50' cy='50' r='20' fx='50' fy='50' fr='40' spreadMethod='repeat'>
                <stop offset='0' stop-color='rgb(255,0,0)'/>
                <stop offset='1' stop-color='rgb(0,0,255)'/>
              </radialGradient>
            </defs>
            <rect width='100' height='100' fill='url(#g)'/>
            """
        let atR30 = try pixel(at: 80, y: 50, shrinkingRepeat, size: CGSize(width: 100, height: 100))
        let atR10 = try pixel(at: 60, y: 50, shrinkingRepeat, size: CGSize(width: 100, height: 100))
        // Both r=30 (t=0.5) and r=10 (t=1.5, wrapped to 0.5) are blended red+blue.
        #expect(atR30[0] > 90 && atR30[2] > 90)
        #expect(atR10[0] > 90 && atR10[2] > 90)

        // 2. Off-center `fr < r` where `||C - F|| > r - fr` (`a < 0`) with `spreadMethod="repeat"`:
        //    F=(70,50) fr=15, C=(50,50) r=25 -> ||E||=20 > r-fr=10.
        //    At t=1: circle centered at (50,50) r=25 (left edge x=25).
        //    At t=2: circle centered at (30,50) r=35 (left edge x=-5) -> x=10 sits in period 1..2,
        //    so `repeat` produces a blended color at x=10 rather than pad's solid blue!
        let offCenterRepeat = """
            <defs>
              <radialGradient id='g' gradientUnits='userSpaceOnUse' cx='50' cy='50' r='25' fx='70' fy='50' fr='15' spreadMethod='repeat'>
                <stop offset='0' stop-color='rgb(255,0,0)'/>
                <stop offset='1' stop-color='rgb(0,0,255)'/>
              </radialGradient>
            </defs>
            <rect width='100' height='100' fill='url(#g)'/>
            """
        let offCenterPad = """
            <defs>
              <radialGradient id='g' gradientUnits='userSpaceOnUse' cx='50' cy='50' r='25' fx='70' fy='50' fr='15' spreadMethod='pad'>
                <stop offset='0' stop-color='rgb(255,0,0)'/>
                <stop offset='1' stop-color='rgb(0,0,255)'/>
              </radialGradient>
            </defs>
            <rect width='100' height='100' fill='url(#g)'/>
            """
        let repeatLeft = try pixel(at: 10, y: 50, offCenterRepeat, size: CGSize(width: 100, height: 100))
        let padLeft = try pixel(at: 10, y: 50, offCenterPad, size: CGSize(width: 100, height: 100))
        // Pad is solid blue at x=10; repeat is in period [1..2] with substantial red component!
        #expect(padLeft[0] < 10 && padLeft[2] > 245)
        #expect(repeatLeft[0] > 80)

        // 3. Equal radii (`fr == r`) with off-center focus and `spreadMethod="reflect"` renders cleanly.
        let equalRadiiReflect = """
            <defs>
              <radialGradient id='g' gradientUnits='userSpaceOnUse' cx='60' cy='50' r='20' fx='40' fy='50' fr='20' spreadMethod='reflect'>
                <stop offset='0' stop-color='rgb(255,0,0)'/>
                <stop offset='1' stop-color='rgb(0,0,255)'/>
              </radialGradient>
            </defs>
            <rect width='100' height='100' fill='url(#g)'/>
            """
        let eqSample = try pixel(at: 70, y: 50, equalRadiiReflect, size: CGSize(width: 100, height: 100))
        #expect(eqSample[3] == 255)
        #expect(eqSample[0] > 40 || eqSample[2] > 40)
    }
}
