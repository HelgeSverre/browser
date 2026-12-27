import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG painting")
struct SVGPaintingTests {
    private struct Raster {
        let image: CGImage
        let bytes: [UInt8]

        init(_ image: CGImage) {
            self.image = image
            bytes = Array(image.dataProvider!.data! as Data)
        }

        /// The premultiplied components of a pixel.
        subscript(x: Int, y: Int) -> [Int] {
            let start = y * image.bytesPerRow + x * 4
            return bytes[start..<(start + 4)].map(Int.init)
        }

        func matches(_ x: Int, _ y: Int, _ color: [Int], tolerance: Int = 4) -> Bool {
            zip(self[x, y], color).allSatisfy { abs($0 - $1) <= tolerance }
        }

        /// The bounds of the pixels that anything covers by at least half.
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

    private static let red = [255, 0, 0, 255]
    private static let blue = [0, 0, 255, 255]
    private static let lime = [0, 255, 0, 255]
    private static let clear = [0, 0, 0, 0]

    private func raster(
        _ contents: String,
        size: CGSize = CGSize(width: 100, height: 20),
        scale: Double = 1,
        css: String = "",
        images: [String: DecodedImage] = [:]
    ) throws -> Raster {
        let document = HTMLParser.parse("<svg>\(contents)</svg>")
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let image = SVGImage.rasterize(
            svg,
            size: size,
            scale: scale,
            currentColor: Color(0, 0, 0, 1),
            sheet: StyleSheet(css, viewportWidth: size.width),
            image: { images[$0] }
        )
        return Raster(try #require(image))
    }

    private static let stops = "<stop stop-color='red'/><stop offset='1' stop-color='blue'/>"
    private static let steps = """
        <stop stop-color='red'/><stop offset='50%' stop-color='red'/>\
        <stop offset='50%' style='stop-color:blue'/><stop offset='1' stop-color='blue'/>
        """

    /// The colors are at the pixels 10, 30, 60 and 90 of a rectangle that is 100 units wide.
    @Test(
        "gradients cover the shape in the units, order and repetition they declare",
        arguments: [
            ("<linearGradient id='g'>\(steps)</linearGradient>", [red, red, blue, blue]),
            (
                "<linearGradient id='g' gradientUnits='userSpaceOnUse' x1='50' x2='90'>\(steps)</linearGradient>",
                [red, red, red, blue]
            ),
            (
                "<linearGradient id='a' x2='.4'>\(steps)</linearGradient><linearGradient id='g' href='#a'/>",
                [red, blue, blue, blue]
            ),
            (
                """
                <linearGradient id='a' x1='1' x2='0'>\(steps)</linearGradient>\
                <linearGradient id='g' xlink:href='#a' x1='0' x2='1'/>
                """,
                [red, red, blue, blue]
            ),
            (
                "<linearGradient id='g' x2='.4' spreadMethod='repeat'>\(steps)</linearGradient>",
                [red, blue, blue, red]
            ),
            (
                "<linearGradient id='g' x2='.4' spreadMethod='reflect'>\(steps)</linearGradient>",
                [red, blue, red, red]
            ),
            (
                "<linearGradient id='g' gradientTransform='translate(.5) scale(.2)'>\(steps)</linearGradient>",
                [red, red, blue, blue]
            ),
            // The distance from the center at 50 is relative to the radius of 50 in both directions.
            ("<radialGradient id='g'>\(steps)</radialGradient>", [blue, red, red, blue]),
            (
                "<radialGradient id='g' r='.2' spreadMethod='repeat'>\(steps)</radialGradient>",
                [blue, blue, blue, red]
            ),
            ("<radialGradient id='g' fx='.1' fy='.5'>\(steps)</radialGradient>", [red, red, blue, blue]),
            // A single stop fills the area. So does the last one of a gradient without a length.
            ("<linearGradient id='g'><stop stop-color='lime'/></linearGradient>", [lime, lime, lime, lime]),
            ("<linearGradient id='g' x2='0'>\(steps)</linearGradient>", [blue, blue, blue, blue]),
            ("<linearGradient id='g'></linearGradient>", [clear, clear, clear, clear]),
            // An offset below the one before it takes that value.
            (
                """
                <linearGradient id='g'><stop offset='.5' stop-color='red'/>\
                <stop offset='.2' stop-color='blue'/></linearGradient>
                """,
                [red, red, blue, blue]
            ),
        ]
    )
    private func gradients(server: String, colors: [[Int]]) throws {
        let image = try raster(server + "<rect width='100' height='20' fill='url(#g)'/>")
        for (x, color) in zip([10, 30, 60, 90], colors) {
            #expect(image.matches(x, 10, color), "\(x): \(image[x, 10])")
        }
    }

    @Test func gradientsBlendTheirStopsAndOpacities() throws {
        let image = try raster(
            """
            <linearGradient id='g'>\(Self.stops)</linearGradient>
            <linearGradient id='h' color='lime'><stop stop-color='currentColor' stop-opacity='.5'/></linearGradient>
            <rect width='100' height='10' fill='url(#g)'/>
            <rect y='10' width='50' height='10' fill='url(#h)' color='red'/>
            <rect x='50' y='10' width='50' height='10' fill='url(#h)' fill-opacity='50%'/>
            """
        )
        // The middle of pixel 24 is 24.5 percent along the gradient.
        #expect(image.matches(24, 5, [193, 0, 62, 255]))
        #expect(image.matches(74, 5, [65, 0, 190, 255]))
        #expect(image.matches(25, 15, [0, 128, 0, 128]))
        #expect(image.matches(75, 15, [0, 64, 0, 64]))
    }

    @Test(
        "a reference that names no usable paint server uses its fallback color",
        arguments: [
            ("url(#none) lime", lime), ("url(#none)", clear), ("url(#none) none", clear),
            ("url(#none) currentColor", blue), ("url(#shape) lime", lime), ("url(#hidden) lime", lime),
            ("url(#flat) lime", lime), ("url('#good') lime", red),
        ]
    )
    private func fallbacks(paint: String, color: [Int]) throws {
        let image = try raster(
            """
            <linearGradient id='good'><stop stop-color='red'/></linearGradient>
            <g display='none'><linearGradient id='hidden'><stop stop-color='red'/></linearGradient></g>
            <pattern id='flat' width='0' height='1'><rect width='9' height='9'/></pattern>
            <circle id='shape'/>
            <rect width='100' height='20' fill="\(paint)" color='blue'/>
            """
        )
        #expect(image.matches(50, 10, color))
    }

    @Test func strokesAndLinesUseThePaintServersOfTheirBoundingBox() throws {
        let image = try raster(
            """
            <linearGradient id='g'>\(Self.steps)</linearGradient>
            <g stroke-width='4' fill='none' stroke='url(#g) lime'>
              <rect x='10' y='2' width='80' height='6'/><path d='M10 15H90'/>
            </g>
            """
        )
        #expect(image.matches(20, 2, Self.red))
        #expect(image.matches(80, 2, Self.blue))
        #expect(image.matches(50, 5, Self.clear))
        // A line has no area to which the gradient could be relative.
        #expect(image.matches(20, 15, Self.lime))
    }

    /// The colors are at the pixels 2, 7, 12 and 97. More than a few tiles repeat a bitmap.
    @Test(
        "patterns repeat their contents in tiles",
        arguments: [
            (
                "<pattern id='p' width='10' height='20' patternUnits='userSpaceOnUse'>",
                "<rect width='5' height='20' fill='red'/>", [red, clear, red, clear]
            ),
            (
                "<pattern id='p' x='5' width='10' height='20' patternUnits='userSpaceOnUse'>",
                "<rect width='5' height='20' fill='red'/>", [clear, red, clear, red]
            ),
            (
                "<pattern id='p' width='.1' height='1' patternContentUnits='objectBoundingBox'>",
                "<rect width='.05' height='1' fill='red'/>", [red, clear, red, clear]
            ),
            (
                "<pattern id='p' width='.1' height='1' viewBox='0 0 2 4'>",
                "<path d='M0 0H1V4H0Z' fill='red'/><path d='M1 0H9V4H1Z' fill='blue'/>",
                [red, blue, red, blue]
            ),
            (
                """
                <pattern id='p' width='5' height='20' patternUnits='userSpaceOnUse' patternTransform='scale(2)'>
                """,
                "<rect width='2.5' height='20' fill='red'/>", [red, clear, red, clear]
            ),
            (
                "<pattern id='p' width='50' height='20' patternUnits='userSpaceOnUse'>",
                "<rect width='5' height='20' fill='red'/>", [red, clear, clear, clear]
            ),
            // The contents of a pattern cannot use that pattern.
            (
                "<pattern id='p' width='10' height='20' patternUnits='userSpaceOnUse'>",
                "<rect width='5' height='20' fill='red'/><rect x='5' width='5' height='20' fill='url(#p) blue'/>",
                [red, clear, red, clear]
            ),
        ]
    )
    private func patterns(start: String, contents: String, colors: [[Int]]) throws {
        let image = try raster("\(start)\(contents)</pattern><rect width='100' height='20' fill='url(#p)'/>")
        for (x, color) in zip([2, 7, 12, 97], colors) {
            #expect(image.matches(x, 10, color), "\(x): \(image[x, 10])")
        }
    }

    /// The pixels 5, 15, 25, 35 and 95 of a line from 0 to 100.
    @Test(
        "neighboring tiles leave no gap",
        arguments: [
            ("width='33.4' height='20'", 0), ("width='33.4' height='7.3'", 0),
            ("width='40' height='40' patternTransform='rotate(20)'", 0),
            ("width='60' height='60' patternTransform='rotate(20)'", 0),
            // A slanted tile that is larger than the image is not drawn from a bitmap.
            ("width='300' height='300' patternTransform='rotate(20)'", -300),
        ]
    )
    func joinedTiles(tile: String, start: Int) throws {
        let image = try raster(
            """
            <pattern id='p' patternUnits='userSpaceOnUse' \(tile)>
              <rect x='\(start)' y='\(start)' width='900' height='900' fill='red'/>
            </pattern>
            <rect width='100' height='20' fill='url(#p)'/>
            """
        )
        let gaps = (0..<20).flatMap { y in (0..<100).filter { !image.matches($0, y, Self.red) } }
        #expect(gaps.isEmpty)
    }

    @Test(
        "dash patterns repeat along the outline",
        arguments: [
            ("stroke-dasharray='10'", "10100"), ("stroke-dasharray='10,20'", "10011"),
            ("stroke-dasharray='10 10 20'", "10110"), ("stroke-dasharray='1em 1em' font-size='10'", "10100"),
            ("stroke-dasharray='10' stroke-dashoffset='10'", "01011"),
            ("stroke-dasharray='10' stroke-dashoffset='-10'", "01011"),
            ("stroke-dasharray='.1' pathLength='1'", "10100"),
            ("stroke-dasharray='.3 .7' stroke-dashoffset='-.2' pathLength='1'", "00110"),
            ("stroke-dasharray='0'", "11111"), ("stroke-dasharray='none'", "11111"),
            ("stroke-dasharray='5 -1'", "11111"), ("style='stroke-dasharray:calc(5px + 5px), 10px'", "10100"),
        ]
    )
    func dashes(attributes: String, pixels: String) throws {
        let image = try raster("<path d='M0 10H100' stroke='red' stroke-width='10' \(attributes)/>")
        let covered = [5, 15, 25, 35, 95].map { image[$0, 10][3] > 128 ? "1" : "0" }.joined()
        #expect(covered == pixels)
    }

    @Test(
        "stroke widths resolve against the font and the viewport",
        // The diagonal of 100 by 20 is 72.11 after normalization.
        arguments: [
            ("stroke-width='4'", 4), ("stroke-width='1em' font-size='6'", 6),
            ("style='stroke-width:calc(2px + 4px)'", 6), ("stroke-width='13.87%'", 10),
            ("transform='scale(2)' stroke-width='2'", 4),
            ("transform='scale(2)' stroke-width='2' vector-effect='non-scaling-stroke'", 2),
        ]
    )
    func strokeWidths(attributes: String, height: Int) throws {
        let y = attributes.contains("scale") ? 5 : 10
        let image = try raster("<path d='M0 \(y)H100' stroke='red' \(attributes)/>")
        #expect(image.ink == CGRect(x: 0, y: 10 - height / 2, width: 100, height: height))
    }

    @Test func paintOrderCanPutTheStrokeBelowTheFill() throws {
        let image = try raster(
            """
            <g fill='red' stroke='blue' stroke-width='8'><path d='M10 5H30V15H10Z'/>
            <path paint-order='stroke' d='M50 5H70V15H50Z'/></g>
            """
        )
        #expect(image.matches(12, 10, Self.blue))
        #expect(image.matches(52, 10, Self.red))
        #expect(image.matches(48, 10, Self.blue))
    }

    @Test(
        "shapes take their geometry from attributes and style sheets in any unit",
        arguments: [
            ("<rect width='calc(20px + 10px)' height='50%'/>", CGRect(x: 0, y: 0, width: 30, height: 10)),
            (
                "<rect x='1em' font-size='10' width='25%' height='1in'/>",
                CGRect(x: 10, y: 0, width: 25, height: 20)
            ),
            ("<rect class='sized' x='3' width='5' height='5'/>", CGRect(x: 40, y: 5, width: 20, height: 10)),
            (
                "<line x1='10%' x2='30%' y1='50%' y2='50%' stroke='red' stroke-width='2'/>",
                CGRect(x: 10, y: 9, width: 20, height: 2)
            ),
            ("<path class='drawn' d='M0 0H9V9H0Z'/>", CGRect(x: 20, y: 0, width: 10, height: 10)),
        ]
    )
    func geometry(markup: String, area: CGRect) throws {
        let css = """
            .sized { x:40px; y:25%; width:20px; height:calc(5px * 2) }
            .drawn { d:path("M20 0H30V10H20Z") }
            """
        #expect(try raster(markup, css: css).ink == area)
    }

    @Test func circlesAndEllipsesFollowStyleSheets() throws {
        let image = try raster(
            "<circle r='1'/><ellipse cx='80' cy='10' ry='5'/>",
            css: "circle { cx:20px; cy:50%; r:10px }"
        )
        #expect(image.matches(20, 1, [0, 0, 0, 255]))
        #expect(image.matches(28, 10, [0, 0, 0, 255]))
        #expect(image.matches(32, 10, Self.clear))
        // An automatic radius equals the other one.
        #expect(image.matches(76, 10, [0, 0, 0, 255]))
        #expect(image.matches(72, 10, Self.clear))
    }

    @Test(
        "use elements show a copy of their target",
        arguments: [
            ("<use href='#sized' x='10'/>", CGRect(x: 15, y: 5, width: 10, height: 10)),
            ("<use href='#box' x='20' y='5'/>", CGRect(x: 20, y: 5, width: 10, height: 10)),
            ("<use xlink:href='#box' transform='scale(2)'/>", CGRect(x: 0, y: 0, width: 20, height: 20)),
            // A symbol fits its viewBox into the size of the use element.
            (
                "<use href='#symbol' x='40' width='20' height='20'/>",
                CGRect(x: 40, y: 0, width: 10, height: 20)
            ),
            (
                "<use href='#symbol' width='10' height='50%'/>",
                CGRect(x: 0, y: 0, width: 5, height: 10)
            ),
            (
                "<g id='group'><rect x='7' width='3' height='3'/><use href='#group' x='50'/></g>",
                CGRect(x: 7, y: 0, width: 3, height: 3)
            ),
            (
                "<use id='own' href='#own'/><rect width='2' height='2'/>",
                CGRect(x: 0, y: 0, width: 2, height: 2)
            ),
            ("<use href='#none'/><rect width='2' height='2'/>", CGRect(x: 0, y: 0, width: 2, height: 2)),
        ]
    )
    func uses(markup: String, area: CGRect) throws {
        let image = try raster(
            """
            <defs><rect id='box' width='10' height='10'/>
              <symbol id='symbol' viewBox='0 0 4 4'><rect width='2' height='9'/></symbol>
              <symbol id='sized' x='5' y='5' width='10' height='10'><rect width='99' height='99'/></symbol></defs>
            \(markup)
            """
        )
        #expect(image.ink == area)
    }

    @Test func usedElementsInheritFromTheUseElementAndMatchOnlyInsideTheCopy() throws {
        let image = try raster(
            """
            <g class='outer'><g id='shape'><rect width='10' height='20'/></g></g>
            <use href='#shape' x='20' fill='red'/>
            <use href='#shape' x='40'/>
            """,
            css: ".outer rect { fill:blue } #shape rect { stroke:none }"
        )
        #expect(image.matches(5, 10, Self.blue))
        #expect(image.matches(25, 10, Self.red))
        #expect(image.matches(45, 10, [0, 0, 0, 255]))
    }

    @Test func nestedViewportsScaleAndClipTheirContents() throws {
        let image = try raster(
            """
            <svg x='10' y='5' width='20' height='10' viewBox='0 0 2 1'><rect width='9' height='9' fill='red'/></svg>
            <svg class='all' x='50' width='10' height='10' overflow='visible'><rect width='50%' height='20' fill='blue'/></svg>
            """,
            css: ".all { width:100px; height:20px }"
        )
        #expect(image.matches(10, 5, Self.red) && image.matches(29, 14, Self.red))
        #expect(image.matches(31, 10, Self.clear) && image.matches(20, 16, Self.clear))
        #expect(image.matches(52, 18, Self.blue) && image.matches(56, 5, Self.clear))
    }

    @Test(
        "a viewBox without an area disables rendering, and one with a negative size has no effect",
        arguments: [("0 0 0 5", clear), ("0 0 5 0", clear), ("0 0 -5 5", red), ("0 0 5 5", red)]
    )
    private func degenerateViewBoxes(viewBox: String, color: [Int]) throws {
        let contents = "<rect width='100' height='100' fill='red'/>"
        let nested = try raster("<svg viewBox='\(viewBox)'>\(contents)</svg>")
        #expect(nested.matches(50, 10, color))
        let used = try raster("<symbol id='s' viewBox='\(viewBox)'>\(contents)</symbol><use href='#s'/>")
        #expect(used.matches(50, 10, color))
    }

    @Test(
        "image elements fit their picture into the frame",
        arguments: [
            ("x='10' y='2' width='20' height='10'", CGRect(x: 10, y: 2, width: 20, height: 10)),
            ("width='20' height='20'", CGRect(x: 0, y: 5, width: 20, height: 10)),
            ("width='20' height='20' preserveAspectRatio='none'", CGRect(x: 0, y: 0, width: 20, height: 20)),
            (
                "width='20' height='20' preserveAspectRatio='xMinYMin slice'",
                CGRect(x: 0, y: 0, width: 20, height: 20)
            ),
            ("height='4'", CGRect(x: 0, y: 0, width: 8, height: 4)),
            ("x='30'", CGRect(x: 30, y: 0, width: 4, height: 2)),
        ]
    )
    func images(attributes: String, area: CGRect) throws {
        // The top half of the picture is red.
        let picture = try raster(
            "<rect width='4' height='2' fill='blue'/><rect width='4' height='1' fill='red'/>",
            size: CGSize(width: 4, height: 2)
        )
        let image = try raster("<image href='a' \(attributes)/>", images: ["a": DecodedImage(picture.image)])
        #expect(image.ink == area)
        #expect(image.matches(Int(area.minX) + 1, Int(area.minY), Self.red, tolerance: 60))
        #expect(image.matches(Int(area.minX) + 1, Int(area.maxY) - 1, Self.blue, tolerance: 60))
    }

    @Test func switchElementsRenderTheFirstChildThatPasses() throws {
        let image = try raster(
            """
            <switch><rect requiredExtensions='urn:none' width='9' height='9'/>
            <rect x='20' width='5' height='5'/><rect x='40' width='5' height='5'/></switch>
            """
        )
        #expect(image.ink == CGRect(x: 20, y: 0, width: 5, height: 5))
    }

    /// The letter I has a stem from the baseline to the cap height, in the middle of its cell.
    private static func text(_ attributes: String, _ contents: String) -> String {
        "<text font-family='Helvetica' font-size='20' \(attributes)>\(contents)</text>"
    }

    private func layout(_ markup: String) throws -> SVGTextLayout {
        let document = HTMLParser.parse("<svg width='100' height='100'>\(markup)</svg>")
        let engine = LayoutEngine(
            document,
            css: "",
            viewport: CGSize(width: 200, height: 200),
            images: [:],
            fonts: [:]
        )
        let text = try #require(document.descendants.first { $0.tag == "text" })
        return try #require(engine.svgTextLayout(of: text))
    }

    @Test(
        "text is painted at the positions that its layout reports",
        arguments: [
            text("x='10' y='40'", "I"), text("x='50' y='40' text-anchor='middle'", "I"),
            text("x='90' y='40' text-anchor='end'", "I"),
            text("x='10' y='40'", "<tspan dx='30' dy='20'>I</tspan>"),
            text("x='20' y='30' dominant-baseline='hanging'", "I"),
            text("x='20' y='30'", "<tspan baseline-shift='super'>I</tspan>"),
            text("x='20' y='60' textLength='12' lengthAdjust='spacingAndGlyphs'", "I"),
            text("x='20' y='60' rotate='90'", "I"),
            "<path id='down' d='M30 10V90' fill='none'/>"
                + text("", "<textPath href='#down' startOffset='50%'>I</textPath>"),
        ]
    )
    private func textPositions(markup: String) throws {
        let ink = try raster(markup, size: CGSize(width: 100, height: 100), scale: 4).ink
            .applying(CGAffineTransform(scaleX: 0.25, y: 0.25))
        let character = try #require(try layout(markup).characters.first)
        let cell = character.extent
        #expect(cell.insetBy(dx: -0.5, dy: -0.5).contains(ink), "\(ink) \(cell)")
        // A rotated stem lies along the horizontal axis.
        if character.rotation == 0 {
            #expect(abs(ink.midX - cell.midX) < 0.5)
            #expect(ink.height > ink.width)
        } else {
            #expect(abs(ink.midY - cell.midY) < 0.5)
            #expect(ink.width > ink.height)
        }
    }

    @Test func textTakesPaintServersStrokesAndDecorations() throws {
        let image = try raster(
            """
            <linearGradient id='g' gradientUnits='userSpaceOnUse' x2='100'>\(Self.steps)</linearGradient>
            <g font-family='Helvetica' font-size='60'>
              <text y='45' fill='url(#g)'>I<tspan x='80'>I</tspan></text>
              <text x='40' y='45' fill='none' stroke='lime' stroke-width='2'>I</text>
            </g>
            <text y='70' font-size='20' fill='blue' text-decoration='underline'><tspan fill='red'>I</tspan></text>
            """,
            size: CGSize(width: 100, height: 100)
        )
        // Half of an advance of 0.278 em is the middle of the stem.
        #expect(image.matches(8, 25, Self.red))
        #expect(image.matches(88, 25, Self.blue))
        #expect(image.matches(48, 25, Self.clear))
        #expect((42..<48).contains { image.matches($0, 25, Self.lime, tolerance: 40) })
        // The element that declares the line also colors it.
        #expect((70..<76).contains { image.matches(1, $0, Self.blue) })
    }

    @Test("SVG textPath supports side=right, method=stretch, and inline path attribute")
    func textPathSideMethodAndInlinePath() throws {
        // 1. Inline path attribute takes precedence over href (SVG 2 §11.8).
        let inlineVsHref = """
            <path id="ignored" d="M 0 10 L 100 10"/>
            <text font-family="Helvetica" font-size="16" fill="red">\
            <textPath href="#ignored" path="M 0 80 L 100 80" startOffset="10">H</textPath></text>
            """
        let inlineLayout = try layout(inlineVsHref)
        let inlineChar = try #require(inlineLayout.characters.first)
        #expect(inlineChar.isRendered)
        #expect(abs(inlineChar.origin.y - 80) < 0.5)
        #expect(abs(inlineChar.origin.x - 10) < 0.5)

        // 2. side="right" traverses the path in reverse with tangent rotated by 180°.
        let leftPath = """
            <text font-family="Helvetica" font-size="16" fill="red">\
            <textPath path="M 0 50 L 100 50" side="left" startOffset="10">H</textPath></text>
            """
        let rightPath = """
            <text font-family="Helvetica" font-size="16" fill="red">\
            <textPath path="M 0 50 L 100 50" side="right" startOffset="10">H</textPath></text>
            """
        let leftChar = try #require(try layout(leftPath).characters.first)
        let rightChar = try #require(try layout(rightPath).characters.first)
        #expect(abs(leftChar.rotation) < 0.1)
        #expect(abs(rightChar.rotation - 180) < 0.1)
        #expect(leftChar.origin.x < 20)
        #expect(rightChar.origin.x > 80)

        // Rendered ink appears on opposite sides of the y=50 baseline.
        let leftInk = try raster(leftPath, size: CGSize(width: 100, height: 100)).ink
        let rightInk = try raster(rightPath, size: CGSize(width: 100, height: 100)).ink
        #expect(leftInk.midY < 50)
        #expect(rightInk.midY > 50)

        // 3. method="stretch" fits wide glyph endpoints along a curved path, reducing stretch factor on tight curves.
        let alignCurve = """
            <text font-family="Helvetica" font-size="30" fill="red">\
            <textPath path="M 10 80 Q 50 0 90 80" method="align" startOffset="40%">W</textPath></text>
            """
        let stretchCurve = """
            <text font-family="Helvetica" font-size="30" fill="red">\
            <textPath path="M 10 80 Q 50 0 90 80" method="stretch" startOffset="40%">W</textPath></text>
            """
        let alignChar = try #require(try layout(alignCurve).characters.first)
        let stretchChar = try #require(try layout(stretchCurve).characters.first)
        #expect(abs(alignChar.stretch - 1.0) < 1e-6)
        #expect(stretchChar.stretch < 0.99 && stretchChar.stretch > 0.3)
        let alignRaster = try raster(alignCurve, size: CGSize(width: 100, height: 100))
        let stretchRaster = try raster(stretchCurve, size: CGSize(width: 100, height: 100))
        #expect(alignRaster.bytes != stretchRaster.bytes)
    }

    @Test func filesUseTheirOwnStyleSheets() throws {
        let document = HTMLParser.parse(
            """
            <svg viewBox='0 0 4 2'><style>.dot { fill:url(#g) }</style>
            <linearGradient id='g'>\(Self.steps)</linearGradient><rect class='dot' width='4' height='2'/></svg>
            """
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let image = try #require(SVGImage.standalone(svg))
        #expect(image.naturalSize == CGSize(width: 300, height: 150))
        #expect(!image.hasIntrinsicDimensions && image.hasNaturalRatio)
        let bitmap = Raster(image.bitmap(for: CGSize(width: 40, height: 20), scale: 2))
        #expect(bitmap.image.width == 80)
        #expect(bitmap.matches(10, 10, Self.red) && bitmap.matches(70, 10, Self.blue))
    }

    @Test func filesWithoutAViewBoxStretchLikeBitmaps() throws {
        let document = HTMLParser.parse(
            "<svg width='2' height='2'><rect width='1' height='2' fill='red'/></svg>"
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let image = try #require(SVGImage.standalone(svg))
        let bitmap = Raster(image.bitmap(for: CGSize(width: 40, height: 10), scale: 1))
        #expect(bitmap.ink == CGRect(x: 0, y: 0, width: 20, height: 10))
    }

    @Test func boundingBoxesFollowStylesReferencesAndConditions() throws {
        let document = HTMLParser.parse(
            """
            <svg width='100' height='100'>
              <rect id='a' width='50%' height='1' />
              <g id='b'><use href='#c' x='10' width='20' height='20' transform='translate(0 5)'/></g>
              <symbol id='c' viewBox='0 0 1 1'><rect width='1' height='1'/></symbol>
            </svg>
            """
        )
        let engine = LayoutEngine(
            document,
            css: "#a { x:3px; height:calc(2px * 2) }",
            viewport: CGSize(width: 200, height: 200),
            images: [:],
            fonts: [:]
        )
        func box(_ id: String) -> CGRect? {
            document.elementByID(.unicode(id)).flatMap(engine.svgBoundingBox)
        }
        #expect(box("a") == CGRect(x: 3, y: 0, width: 50, height: 4))
        #expect(box("b") == CGRect(x: 10, y: 5, width: 20, height: 20))
    }

    @Test func cssTransformsApplyWithOriginAndTransformBox() throws {
        let size = CGSize(width: 100, height: 100)

        // CSS translate on a shape and scale on a group.
        let translated = try raster(
            "<rect x='10' y='10' width='10' height='10' fill='red'/>",
            size: size,
            css: "rect { transform: translate(30px, 20px); }"
        )
        #expect(translated.ink == CGRect(x: 40, y: 30, width: 10, height: 10))

        let scaledGroup = try raster(
            "<g><rect x='5' y='5' width='10' height='10' fill='red'/></g>",
            size: size,
            css: "g { transform: scale(2); }"
        )
        #expect(scaledGroup.ink == CGRect(x: 10, y: 10, width: 20, height: 20))

        // Default transform-origin for SVG is 0 0 (not 50% 50%).
        // Compare default 0 0 origin vs view-box 50% 50% on a rect at (50, 0, 20, 10).
        let viewBoxDefault = try raster(
            "<rect x='50' y='0' width='20' height='10' fill='red'/>",
            size: size,
            css: "rect { transform: rotate(90deg); }"
        )
        #expect(viewBoxDefault.ink.isNull)

        let viewBoxCenter = try raster(
            "<rect x='50' y='0' width='20' height='10' fill='red'/>",
            size: size,
            css: "rect { transform-box: view-box; transform-origin: 50% 50%; transform: rotate(90deg); }"
        )
        // About (50,50): (50..70, 0..10) -> (90..100, 50..70).
        #expect(viewBoxCenter.ink == CGRect(x: 90, y: 50, width: 10, height: 20))

        // fill-box + default origin (0 0) rotates about the rect's own top-left (40, 20),
        // whether set via CSS transform or the SVG transform attribute.
        let fillBoxDefault = try raster(
            "<rect x='40' y='20' width='20' height='10' fill='red'/>",
            size: size,
            css: "rect { transform-box: fill-box; transform: rotate(90deg); }"
        )
        // About (40,20): (40..60, 20..30) -> (30..40, 20..40).
        #expect(fillBoxDefault.ink == CGRect(x: 30, y: 20, width: 10, height: 20))

        let fillBoxAttribute = try raster(
            "<rect x='40' y='20' width='20' height='10' transform='rotate(90)' fill='red'/>",
            size: size,
            css: "rect { transform-box: fill-box; }"
        )
        #expect(fillBoxAttribute.ink == CGRect(x: 30, y: 20, width: 10, height: 20))

        // fill-box + 50% 50% rotates about the rect's own center (50, 30).
        let fillBoxCenter = try raster(
            "<rect x='40' y='20' width='20' height='20' fill='red'/>",
            size: size,
            css: "rect { transform-box: fill-box; transform-origin: 50% 50%; transform: rotate(90deg); }"
        )
        #expect(fillBoxCenter.ink == CGRect(x: 40, y: 20, width: 20, height: 20))

        // stroke-box includes half stroke-width on each side: fill (40,20,20,10), stroke-width 10 -> (35,15,30,20).
        // Rotating 90deg about stroke-box origin (35,15) maps (35..65, 15..35) -> (15..35, 15..45).
        let strokeBoxDefault = try raster(
            "<rect x='40' y='20' width='20' height='10' fill='red' stroke='red' stroke-width='10'/>",
            size: size,
            css: "rect { transform-box: stroke-box; transform: rotate(90deg); }"
        )
        #expect(strokeBoxDefault.ink == CGRect(x: 15, y: 15, width: 20, height: 30))

        // CSS transform (and transform: none) override the SVG transform attribute.
        let cssOverrides = try raster(
            "<rect x='0' y='0' width='10' height='10' transform='translate(60, 0)' fill='red'/>",
            size: size,
            css: "rect { transform: translate(20px, 0); }"
        )
        #expect(cssOverrides.ink == CGRect(x: 20, y: 0, width: 10, height: 10))

        let noneOverrides = try raster(
            "<rect x='0' y='0' width='10' height='10' transform='translate(60, 0)' fill='red'/>",
            size: size,
            css: "rect { transform: none; }"
        )
        #expect(noneOverrides.ink == CGRect(x: 0, y: 0, width: 10, height: 10))

        // Individual transform properties and svgTransform(of:) agree; root SVG ignores CSS transform.
        let document = HTMLParser.parse(
            """
            <svg width='100' height='100'>
              <rect id='r' x='10' y='10' width='20' height='20' fill='red'/>
            </svg>
            """
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let rect = try #require(document.elementByID(.unicode("r")))
        let engine = LayoutEngine(
            document,
            css: "svg { transform: translate(50px, 0); } #r { translate: 15px 5px; }",
            viewport: size,
            images: [:],
            fonts: [:]
        )
        #expect(
            engine.svgTransform(of: rect, toOutermost: true)
                == CGAffineTransform(translationX: 15, y: 5)
        )
        #expect(engine.svgTransform(of: svg, toOutermost: true) == .identity)
    }

    @Test func markersPlaceAtStartMidAndEndVertices() throws {
        let image = try raster(
            """
            <defs>
              <marker id='s' markerUnits='userSpaceOnUse' markerWidth='6' markerHeight='6' refX='3' refY='3'>
                <rect width='6' height='6' fill='red'/>
              </marker>
              <marker id='m' markerUnits='userSpaceOnUse' markerWidth='6' markerHeight='6' refX='3' refY='3'>
                <rect width='6' height='6' fill='lime'/>
              </marker>
              <marker id='e' markerUnits='userSpaceOnUse' markerWidth='6' markerHeight='6' refX='3' refY='3'>
                <rect width='6' height='6' fill='blue'/>
              </marker>
            </defs>
            <polyline points='10,10 50,10 90,10' fill='none' stroke='black' stroke-width='2'
                      marker-start='url(#s)' marker-mid='url(#m)' marker-end='url(#e)'/>
            """
        )
        #expect(image.matches(10, 10, Self.red))
        #expect(image.matches(50, 10, Self.lime))
        #expect(image.matches(90, 10, Self.blue))

        let shorthand = try raster(
            """
            <defs>
              <marker id='Dot' markerUnits='userSpaceOnUse' markerWidth='6' markerHeight='6' refX='3' refY='3'>
                <rect width='6' height='6' fill='red'/>
              </marker>
            </defs>
            <path d='M10 10 L50 10 L90 10' fill='none' stroke='none'/>
            """,
            css: "path { marker: url(#Dot); marker-end: none; }"
        )
        #expect(shorthand.matches(10, 10, Self.red))
        #expect(shorthand.matches(50, 10, Self.red))
        #expect(shorthand.matches(90, 10, Self.clear))
    }

    @Test func markersHonorOrientAndTangentBisectors() throws {
        let size = CGSize(width: 100, height: 100)
        func renderOrient(_ orient: String) throws -> Raster {
            try raster(
                """
                <defs>
                  <marker id='arr' markerUnits='userSpaceOnUse' markerWidth='12' markerHeight='6'
                          refX='0' refY='3' orient='\(orient)'>
                    <rect x='6' y='0' width='6' height='6' fill='red'/>
                  </marker>
                </defs>
                <path d='M20 20 L60 20 L60 60' fill='none' stroke='none'
                      marker-start='url(#arr)' marker-mid='url(#arr)' marker-end='url(#arr)'/>
                """,
                size: size
            )
        }

        let auto = try renderOrient("auto")
        #expect(auto.matches(28, 20, Self.red))
        #expect(auto.matches(12, 20, Self.clear))
        // Mid vertex bisects +x and +y -> +45deg (down-right).
        #expect(auto.matches(66, 26, Self.red))
        #expect(auto.matches(60, 68, Self.red))

        let reversed = try renderOrient("auto-start-reverse")
        #expect(reversed.matches(12, 20, Self.red))
        #expect(reversed.matches(28, 20, Self.clear))
        #expect(reversed.matches(66, 26, Self.red))
        #expect(reversed.matches(60, 68, Self.red))

        let fixed = try renderOrient("90deg")
        #expect(fixed.matches(20, 28, Self.red))
        #expect(fixed.matches(28, 20, Self.clear))

        // Geometry checks for curves, zero-length segments, closed subpaths, and 180deg reversals.
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 20, y: 0))
        path.addLine(to: CGPoint(x: 0, y: 0))
        path.closeSubpath()
        let reversedVertices = SVGMarker.vertices(of: path)
        #expect(reversedVertices.count == 5)
        #expect(reversedVertices.allSatisfy { $0.angle.isFinite })
        #expect(abs(reversedVertices[0].angle) < 1e-6 || abs(abs(reversedVertices[0].angle) - .pi / 2) < 1e-6)
        #expect(abs(reversedVertices[2].angle - .pi / 2) < 1e-6)

        let curved = CGMutablePath()
        curved.move(to: CGPoint(x: 0, y: 0))
        curved.addQuadCurve(to: CGPoint(x: 20, y: 20), control: CGPoint(x: 20, y: 0))
        curved.addCurve(
            to: CGPoint(x: 40, y: 20),
            control1: CGPoint(x: 20, y: 40),
            control2: CGPoint(x: 40, y: 40)
        )
        let curvedVertices = SVGMarker.vertices(of: curved)
        #expect(curvedVertices.count == 3)
        #expect(abs(curvedVertices[0].angle) < 1e-6)
        #expect(abs(curvedVertices[1].angle - .pi / 2) < 1e-6)
        #expect(abs(curvedVertices[2].angle + .pi / 2) < 1e-6)
    }

    @Test func markersHonorMarkerUnitsViewBoxAndOverflow() throws {
        let size = CGSize(width: 60, height: 40)
        let strokeScaled = try raster(
            """
            <defs>
              <marker id='box' viewBox='0 0 10 10' markerWidth='4' markerHeight='4'
                      refX='center' refY='center'>
                <rect width='10' height='10' fill='red'/>
              </marker>
            </defs>
            <line x1='30' y1='20' x2='50' y2='20' stroke='none' stroke-width='3'
                  marker-start='url(#box)'/>
            """,
            size: size
        )
        // 4 * strokeWidth(3) = 12x12 centered at (30, 20) -> [24..36, 14..26].
        #expect(strokeScaled.ink == CGRect(x: 24, y: 14, width: 12, height: 12))

        let zeroStrokeWidth = try raster(
            """
            <defs>
              <marker id='sw' markerWidth='4' markerHeight='4'><rect width='4' height='4' fill='red'/></marker>
              <marker id='us' markerUnits='userSpaceOnUse' markerWidth='6' markerHeight='6'
                      refX='3' refY='3'><rect width='6' height='6' fill='blue'/></marker>
            </defs>
            <line x1='10' y1='20' x2='40' y2='20' stroke='none' stroke-width='0'
                  marker-start='url(#sw)' marker-end='url(#us)'/>
            """,
            size: size
        )
        #expect(zeroStrokeWidth.ink == CGRect(x: 37, y: 17, width: 6, height: 6))
        #expect(zeroStrokeWidth.matches(40, 20, Self.blue))

        let clipped = try raster(
            """
            <defs>
              <marker id='clip' markerUnits='userSpaceOnUse' markerWidth='10' markerHeight='10'>
                <rect x='-10' y='-10' width='30' height='30' fill='red'/>
              </marker>
            </defs>
            <line x1='20' y1='15' x2='50' y2='15' stroke='none' marker-start='url(#clip)'/>
            """,
            size: size
        )
        #expect(clipped.ink == CGRect(x: 20, y: 15, width: 10, height: 10))

        let unclipped = try raster(
            """
            <defs>
              <marker id='open' markerUnits='userSpaceOnUse' markerWidth='10' markerHeight='10'
                      overflow='visible'>
                <rect x='-5' y='-5' width='20' height='20' fill='red'/>
              </marker>
            </defs>
            <line x1='20' y1='15' x2='50' y2='15' stroke='none' marker-start='url(#open)'/>
            """,
            size: size
        )
        #expect(unclipped.ink == CGRect(x: 15, y: 10, width: 20, height: 20))
    }

    @Test func markersResolveContextPaintAndPaintOrder() throws {
        let contextPaint = try raster(
            """
            <defs>
              <marker id='ctx' markerUnits='userSpaceOnUse' markerWidth='12' markerHeight='12'
                      refX='6' refY='6'>
                <rect x='1' y='1' width='10' height='10' fill='context-fill'
                      stroke='context-stroke' stroke-width='2'/>
              </marker>
            </defs>
            <path d='M20 10 H60' fill='lime' stroke='blue' stroke-width='2' marker-end='url(#ctx)'/>
            <rect x='0' y='0' width='10' height='10' fill='context-fill'/>
            """
        )
        #expect(contextPaint.matches(60, 10, Self.lime))
        #expect(contextPaint.matches(55, 10, Self.blue))
        #expect(contextPaint.matches(5, 5, Self.clear))

        let defaultOrder = try raster(
            """
            <defs>
              <marker id='dot' markerUnits='userSpaceOnUse' markerWidth='10' markerHeight='10'
                      refX='5' refY='5'>
                <rect width='10' height='10' fill='blue'/>
              </marker>
            </defs>
            <path d='M10 10 H50' fill='none' stroke='red' stroke-width='6' marker-end='url(#dot)'/>
            """
        )
        #expect(defaultOrder.matches(48, 10, Self.blue))

        let markersBehindStroke = try raster(
            """
            <defs>
              <marker id='dot' markerUnits='userSpaceOnUse' markerWidth='10' markerHeight='10'
                      refX='5' refY='5'>
                <rect width='10' height='10' fill='blue'/>
              </marker>
            </defs>
            <path d='M10 10 H50' fill='none' stroke='red' stroke-width='6'
                  paint-order='markers stroke' marker-end='url(#dot)'/>
            """
        )
        #expect(markersBehindStroke.matches(48, 10, Self.red))
        #expect(markersBehindStroke.matches(53, 10, Self.blue))
    }

    @Test func recursiveMarkerReferencesDoNotLoop() throws {
        let selfCycle = try raster(
            """
            <defs>
              <marker id='self' markerUnits='userSpaceOnUse' markerWidth='10' markerHeight='10'
                      refX='5' refY='5'>
                <path d='M0 0 H10 V10 H0 Z' fill='red' marker-end='url(#self)'/>
              </marker>
            </defs>
            <path d='M20 10 H50' fill='none' stroke='none' marker-end='url(#self)'/>
            """
        )
        #expect(selfCycle.matches(50, 10, Self.red))

        let mutualCycle = try raster(
            """
            <defs>
              <marker id='a' markerUnits='userSpaceOnUse' markerWidth='10' markerHeight='10'
                      refX='5' refY='5'>
                <path d='M0 0 H10 V10 H0 Z' fill='red' marker-end='url(#b)'/>
              </marker>
              <marker id='b' markerUnits='userSpaceOnUse' markerWidth='6' markerHeight='6'
                      refX='3' refY='3'>
                <path d='M0 0 H6 V6 H0 Z' fill='blue' marker-end='url(#a)'/>
              </marker>
            </defs>
            <path d='M20 10 H50' fill='none' stroke='none' marker-end='url(#a)'/>
            """
        )
        #expect(mutualCycle.matches(45, 5, Self.blue))
        #expect(mutualCycle.matches(52, 12, Self.red))
    }

    // MARK: - Outer Inline <svg> overflow: visible (SVG 2 §8.2)

    private func paintInlineSVG(
        _ markup: String,
        css: String = "",
        viewport: CGSize = CGSize(width: 100, height: 100),
        scale: Double = 1
    ) throws -> (bitmap: CGImage, destination: CGRect, clips: [CGRect]) {
        let layout = LayoutEngine(
            HTMLParser.parse(markup),
            css: css,
            viewport: viewport,
            images: [:],
            fonts: [:],
            scale: scale
        )
        let list = layout.paint(scroll: 0).displayList
        let image = try #require(
            list.commands.compactMap { command -> (CGImage, CGRect)? in
                if case .image(let img, let rect, _) = command { return (img, rect) }
                return nil
            }.first
        )
        let clips = list.commands.compactMap { command -> CGRect? in
            if case .clip(let rect, _) = command { return rect }
            return nil
        }
        return (image.0, image.1, clips)
    }

    @Test(arguments: [1.0, 2.0])
    func outerInlineSVGOverflowVisibleExpandsBitmapAndAlignsOrigin(scale: Double) throws {
        let painted = try paintInlineSVG(
            """
            <svg width="20" height="20">
              <rect x="-10" y="-8" width="44" height="38" fill="red"/>
            </svg>
            """,
            css: "body { margin: 0; } svg { position: absolute; left: 40px; top: 30px; overflow: visible; }",
            viewport: CGSize(width: 200, height: 200),
            scale: scale
        )
        #expect(painted.destination == CGRect(x: 30, y: 22, width: 44, height: 38))
        #expect(painted.bitmap.width == Int(44 * scale))
        #expect(painted.bitmap.height == Int(38 * scale))
        #expect(painted.clips.allSatisfy { $0.contains(painted.destination) })

        let pixels = Raster(painted.bitmap)
        #expect(pixels.matches(0, 0, Self.red))
        #expect(pixels.matches(painted.bitmap.width - 1, painted.bitmap.height - 1, Self.red))
    }

    @Test func outerInlineSVGOverflowVisibleIncludesStrokesAndClampsExtremeCoords() throws {
        // Stroke extends 5px past each edge of the 20x20 viewport.
        let stroke = try paintInlineSVG(
            """
            <svg width="20" height="20">
              <rect x="0" y="0" width="20" height="20" fill="none" stroke="lime" stroke-width="10"/>
            </svg>
            """,
            css: "body { margin: 0; } svg { position: absolute; left: 20px; top: 20px; overflow: visible; }"
        )
        #expect(stroke.destination == CGRect(x: 15, y: 15, width: 30, height: 30))
        let strokePixels = Raster(stroke.bitmap)
        #expect(strokePixels.matches(2, 15, Self.lime))
        #expect(strokePixels.matches(27, 15, Self.lime))
        #expect(strokePixels.matches(15, 15, Self.clear))

        // Extreme coordinates clamp to DecodedImage.maximumTextureDimension.
        let extreme = try paintInlineSVG(
            """
            <svg width="20" height="20">
              <rect x="0" y="0" width="100000" height="10" fill="red"/>
            </svg>
            """,
            css: "body { margin: 0; } svg { overflow: visible; }"
        )
        #expect(extreme.bitmap.width == DecodedImage.maximumTextureDimension)
        #expect(extreme.bitmap.height == 20)
    }

    @Test func outerInlineSVGDefaultOverflowHiddenAndIndependentAxes() throws {
        // Default UA SVG overflow stays hidden.
        let defaultSVG = try paintInlineSVG(
            """
            <svg width="20" height="20">
              <rect x="-10" y="-10" width="50" height="50" fill="blue"/>
            </svg>
            """,
            css: "body { margin: 0; } svg { position: absolute; left: 20px; top: 20px; }"
        )
        #expect(defaultSVG.destination == CGRect(x: 20, y: 20, width: 20, height: 20))
        #expect(defaultSVG.bitmap.width == 20)
        #expect(defaultSVG.bitmap.height == 20)

        // Independent overflow-x: visible; overflow-y: hidden expands X only and keeps Y clipped.
        let xOnly = try paintInlineSVG(
            """
            <svg width="20" height="20">
              <rect x="-10" y="-10" width="44" height="50" fill="red"/>
            </svg>
            """,
            css:
                "body { margin: 0; } svg { position: absolute; left: 20px; top: 20px; overflow-x: visible; overflow-y: hidden; }"
        )
        #expect(xOnly.destination == CGRect(x: 10, y: 20, width: 44, height: 20))
        #expect(xOnly.bitmap.width == 44)
        #expect(xOnly.bitmap.height == 20)

        // Independent overflow-x: clip; overflow-y: visible expands Y only and keeps X clipped.
        let yOnly = try paintInlineSVG(
            """
            <svg width="20" height="20">
              <rect x="-10" y="-8" width="50" height="40" fill="red"/>
            </svg>
            """,
            css:
                "body { margin: 0; } svg { position: absolute; left: 20px; top: 20px; overflow-x: clip; overflow-y: visible; }"
        )
        #expect(yOnly.destination == CGRect(x: 20, y: 12, width: 20, height: 40))
        #expect(yOnly.bitmap.width == 20)
        #expect(yOnly.bitmap.height == 40)

        // Standalone SVGImage.rasterize stays clipped to its box even with overflow='visible'.
        let standalone = HTMLParser.parse(
            "<svg width='20' height='20' overflow='visible'><rect x='-10' y='-10' width='50' height='50' fill='red'/></svg>"
        )
        let svgNode = try #require(standalone.descendants.first { $0.tag == "svg" })
        let standaloneImage = try #require(
            SVGImage.rasterize(
                svgNode,
                size: CGSize(width: 20, height: 20),
                currentColor: Color(0, 0, 0, 1),
                sheet: StyleSheet("", viewportWidth: 20)
            )
        )
        #expect(standaloneImage.width == 20)
        #expect(standaloneImage.height == 20)
    }

    @Test("SVG filter colorMatrix, offset, and gaussianBlur transform pixels in filter region")
    func svgFilterColorMatrixOffsetAndBlur() throws {
        let matrix = try raster(
            """
            <defs>
              <filter id="Swap">
                <feColorMatrix type="matrix" values="0 0 0 0 0  1 0 0 0 0  0 0 0 0 0  0 0 0 1 0"/>
              </filter>
              <filter id="Lum">
                <feColorMatrix type="luminanceToAlpha"/>
              </filter>
              <filter id="Off" x="0" y="0" width="300%" height="200%">
                <feOffset dx="20" dy="0"/>
              </filter>
              <filter id="Blur" x="-50%" y="-50%" width="200%" height="200%">
                <feGaussianBlur stdDeviation="2"/>
              </filter>
            </defs>
            <rect x="0" y="0" width="10" height="10" fill="red" filter="url(#Swap)"/>
            <rect x="15" y="0" width="10" height="10" fill="rgb(255,255,255)" filter="url(#Lum)"/>
            <rect x="30" y="0" width="10" height="10" fill="blue" filter="url(#Off)"/>
            <rect x="75" y="5" width="10" height="10" fill="lime" filter="url(#Blur)"/>
            """,
            size: CGSize(width: 100, height: 20)
        )
        #expect(matrix.matches(5, 5, Self.lime))
        #expect(matrix.matches(20, 5, [0, 0, 0, 255]))
        // Offset shifts [30..40) to [50..60).
        #expect(matrix.matches(35, 5, Self.clear))
        #expect(matrix.matches(55, 5, Self.blue))
        // Blur spreads alpha outside [75..85).
        #expect(matrix[73, 10][3] > 0 && matrix[73, 10][3] < 255)
        #expect(matrix[80, 10][1] > 100)
    }

    @Test("SVG filter flood, composite, blend, dropShadow, and merge chains")
    func svgFilterFloodCompositeBlendDropShadowAndMerge() throws {
        let img = try raster(
            """
            <defs>
              <filter id="Comp" x="0" y="0" width="100%" height="100%">
                <feFlood flood-color="blue" flood-opacity="1" result="bg"/>
                <feComposite in="SourceGraphic" in2="bg" operator="in"/>
              </filter>
              <filter id="Arith" x="0" y="0" width="100%" height="100%">
                <feFlood flood-color="rgb(0,255,0)" result="g"/>
                <feComposite in="SourceGraphic" in2="g" operator="arithmetic" k1="0" k2="1" k3="1" k4="0"/>
              </filter>
              <filter id="Mul" x="0" y="0" width="100%" height="100%">
                <feFlood flood-color="rgb(255,0,0)" result="r"/>
                <feBlend in="SourceGraphic" in2="r" mode="multiply"/>
              </filter>
              <filter id="Shadow" x="-20%" y="-20%" width="220%" height="220%">
                <feDropShadow dx="10" dy="0" stdDeviation="0" flood-color="blue" flood-opacity="1"/>
              </filter>
              <filter id="Chain" x="-20%" y="-20%" width="260%" height="200%">
                <feOffset in="SourceAlpha" dx="10" dy="0" result="shifted"/>
                <feFlood flood-color="red" result="tint"/>
                <feComposite in="tint" in2="shifted" operator="in" result="shadow"/>
                <feMerge>
                  <feMergeNode in="shadow"/>
                  <feMergeNode in="SourceGraphic"/>
                </feMerge>
              </filter>
            </defs>
            <rect x="0" y="0" width="10" height="10" fill="red" filter="url(#Comp)"/>
            <rect x="15" y="0" width="10" height="10" fill="rgb(255,0,0)" filter="url(#Arith)"/>
            <rect x="30" y="0" width="10" height="10" fill="rgb(255,255,0)" filter="url(#Mul)"/>
            <rect x="45" y="0" width="10" height="10" fill="lime" filter="url(#Shadow)"/>
            <rect x="70" y="0" width="10" height="10" fill="lime" filter="url(#Chain)"/>
            """,
            size: CGSize(width: 100, height: 20)
        )
        // `in` keeps SourceGraphic (red) inside opaque blue flood.
        #expect(img.matches(5, 5, Self.red))
        // `arithmetic` adds red + green = yellow.
        #expect(img.matches(20, 5, [255, 255, 0, 255]))
        // `multiply` yellow (1,1,0) * red (1,0,0) = red (1,0,0).
        #expect(img.matches(35, 5, Self.red))
        // `feDropShadow` keeps lime rect and places blue shadow at x + 10.
        #expect(img.matches(50, 5, Self.lime))
        #expect(img.matches(60, 5, Self.blue))
        // `feMerge` places red shifted SourceAlpha shadow beneath lime SourceGraphic.
        #expect(img.matches(75, 5, Self.lime))
        #expect(img.matches(85, 5, Self.red))
    }

    @Test("SVG filter handles empty filter, missing or mismatched IDs, and cycles safely")
    func svgFilterEdgeCasesAndCycles() throws {
        let img = try raster(
            """
            <defs>
              <filter id="Empty"></filter>
              <filter id="Swap">
                <feColorMatrix type="matrix" values="0 0 0 0 0  0 1 0 0 0  1 0 0 0 0  0 0 0 1 0"/>
              </filter>
              <rect id="NotAFilter" width="5" height="5"/>
              <g id="CyclicGroup" filter="url(#Swap)">
                <rect x="60" y="0" width="10" height="10" fill="red"/>
                <use href="#CyclicGroup"/>
              </g>
            </defs>
            <rect x="0" y="0" width="10" height="10" fill="red" filter="url(#Empty)"/>
            <rect x="15" y="0" width="10" height="10" fill="red" filter="url(#Missing)"/>
            <rect x="30" y="0" width="10" height="10" fill="red" filter="url(#swap)"/>
            <rect x="45" y="0" width="10" height="10" fill="red" filter="url(#NotAFilter)"/>
            <use href="#CyclicGroup"/>
            """,
            size: CGSize(width: 80, height: 20)
        )
        // Empty <filter> yields transparent output.
        #expect(img.matches(5, 5, Self.clear))
        // Missing ID, wrong case, and non-<filter> target are no-ops.
        #expect(img.matches(20, 5, Self.red))
        #expect(img.matches(35, 5, Self.red))
        #expect(img.matches(50, 5, Self.red))
        // Cyclic <use> terminates cleanly and still applies #Swap (red -> blue).
        #expect(img.matches(65, 5, Self.blue))
    }

    @Test("partial primitive subregion and CSS filters on scaled or stroked SVGs do not clip")
    func svgFilterPartialSubregionAndScaledCSSFilters() throws {
        // Default units: filterUnits=objectBoundingBox, primitiveUnits=userSpaceOnUse.
        // Omitted width/height on feFlood must fall back to the filter region, not 1x1px.
        let partial = try raster(
            """
            <defs>
              <filter id="HalfFlood">
                <feFlood x="15" flood-color="blue"/>
              </filter>
            </defs>
            <rect x="0" y="0" width="30" height="10" fill="red" filter="url(#HalfFlood)"/>
            """,
            size: CGSize(width: 40, height: 12)
        )
        #expect(partial.matches(5, 5, Self.clear))
        #expect(partial.matches(20, 5, Self.blue))
        #expect(partial.matches(31, 5, Self.blue))

        // Scaled viewBox (scale = 0.2) with CSS filter blur must not clip content on the far right.
        let doc = HTMLParser.parse(
            """
            <svg viewBox="0 0 1000 500">
              <rect x="750" y="150" width="100" height="200" fill="red" style="filter: blur(10px)"/>
            </svg>
            """
        )
        let svg = try #require(doc.descendants.first { $0.tag == "svg" })
        let scaledImg = Raster(
            try #require(
                SVGImage.rasterize(
                    svg,
                    size: CGSize(width: 200, height: 100),
                    scale: 1,
                    currentColor: Color(0, 0, 0, 1),
                    sheet: StyleSheet("", viewportWidth: 200)
                )
            )
        )
        // Rect spans x=[150..170], y=[30..70] in output pixels.
        #expect(scaledImg[160, 50][0] > 150)
        #expect(scaledImg[160, 50][3] > 150)

        // Thick stroke extending outside fill bbox must survive CSS opacity filter.
        let stroked = try raster(
            """
            <rect x="10" y="10" width="20" height="20" fill="none" stroke="red" stroke-width="8" style="filter: opacity(0.5)"/>
            """,
            size: CGSize(width: 40, height: 40)
        )
        // Outer half of left stroke sits at x=7 (outside fill bbox x=10..30).
        #expect(stroked[7, 20][0] > 100 && stroked[7, 20][0] < 160)
        #expect(stroked[7, 20][3] > 100 && stroked[7, 20][3] < 160)
    }

    @Test("inner SVG clip-path supports userSpaceOnUse, objectBoundingBox, evenodd, CSS shapes, and cycles")
    func innerSVGClipPathUnitsRulesAndCycles() throws {
        let img = try raster(
            """
            <defs>
              <clipPath id="LeftHalf">
                <rect x="0" y="0" width="10" height="20"/>
              </clipPath>
              <clipPath id="TopHalfOBB" clipPathUnits="objectBoundingBox">
                <rect x="0" y="0" width="1" height="0.5"/>
              </clipPath>
              <clipPath id="Donut">
                <path clip-rule="evenodd" d="M40 0 H60 V20 H40 Z M46 6 H54 V14 H46 Z"/>
              </clipPath>
              <clipPath id="Cyclic">
                <use href="#Cyclic"/>
                <rect x="80" y="0" width="10" height="20"/>
              </clipPath>
            </defs>
            <rect x="0" y="0" width="20" height="20" fill="red" clip-path="url(#LeftHalf)"/>
            <rect x="20" y="0" width="20" height="20" fill="lime" clip-path="url(#TopHalfOBB)"/>
            <rect x="40" y="0" width="20" height="20" fill="blue" clip-path="url(#Donut)"/>
            <rect x="60" y="0" width="20" height="20" fill="red" style="clip-path: circle(5px at 50% 50%)"/>
            <rect x="80" y="0" width="20" height="20" fill="lime" clip-path="url(#Cyclic)"/>
            """,
            size: CGSize(width: 100, height: 20)
        )
        // userSpaceOnUse left half
        #expect(img.matches(5, 10, Self.red))
        #expect(img.matches(15, 10, Self.clear))
        // objectBoundingBox top half
        #expect(img.matches(30, 5, Self.lime))
        #expect(img.matches(30, 15, Self.clear))
        // evenodd donut hole
        #expect(img.matches(42, 10, Self.blue))
        #expect(img.matches(50, 10, Self.clear))
        // CSS basic shape circle() centered on [60..80, 0..20] -> (70, 10)
        #expect(img.matches(70, 10, Self.red))
        #expect(img.matches(61, 1, Self.clear))
        // Cyclic <clipPath> terminates cleanly and still applies valid shape.
        #expect(img.matches(85, 10, Self.lime))
        #expect(img.matches(95, 10, Self.clear))

        // Cyclic <use> with objectBoundingBox clip-path must not overflow the stack.
        let cyclicUse = try raster(
            """
            <defs>
              <clipPath id="OBB" clipPathUnits="objectBoundingBox">
                <rect x="0" y="0" width="1" height="0.5"/>
              </clipPath>
              <g id="Loop">
                <rect x="0" y="0" width="20" height="20" fill="red"/>
                <use href="#Loop" clip-path="url(#OBB)"/>
              </g>
            </defs>
            <use id="u1" href="#u2" clip-path="url(#OBB)"/>
            <use id="u2" href="#u1"/>
            <use href="#Loop"/>
            """,
            size: CGSize(width: 20, height: 20)
        )
        #expect(cyclicUse.matches(10, 5, Self.red))
    }

    @Test("inner SVG mask supports top-to-bottom luminance, alpha mode, OBB units, and cycles")
    func innerSVGMaskOrientationAlphaAndCycles() throws {
        let img = try raster(
            """
            <defs>
              <mask id="TopWhite" maskUnits="userSpaceOnUse" x="0" y="0" width="20" height="20">
                <rect x="0" y="0" width="20" height="10" fill="white"/>
                <rect x="0" y="10" width="20" height="10" fill="black"/>
              </mask>
              <mask id="AlphaTop" mask-type="alpha" maskUnits="userSpaceOnUse" x="20" y="0" width="20" height="20">
                <rect x="20" y="0" width="20" height="10" fill="black"/>
                <rect x="20" y="10" width="20" height="10" fill="white" fill-opacity="0"/>
              </mask>
              <mask id="OBBMask" maskUnits="objectBoundingBox" maskContentUnits="objectBoundingBox">
                <rect x="0" y="0" width="0.5" height="1" fill="white"/>
              </mask>
              <mask id="SelfMask" maskUnits="userSpaceOnUse" x="60" y="0" width="20" height="20">
                <rect x="60" y="0" width="20" height="20" fill="white" mask="url(#SelfMask)"/>
              </mask>
            </defs>
            <rect x="0" y="0" width="20" height="20" fill="red" mask="url(#TopWhite)"/>
            <rect x="20" y="0" width="20" height="20" fill="lime" mask="url(#AlphaTop)"/>
            <rect x="40" y="0" width="20" height="20" fill="blue" mask="url(#OBBMask)"/>
            <rect x="60" y="0" width="20" height="20" fill="red" mask="url(#SelfMask)"/>
            """,
            size: CGSize(width: 80, height: 20)
        )
        // Luminance mask: top half white (visible), bottom half black (hidden).
        #expect(img.matches(10, 5, Self.red))
        #expect(img.matches(10, 15, Self.clear))
        // Alpha mask: opaque black keeps top half visible; alpha=0 hides bottom half.
        #expect(img.matches(30, 5, Self.lime))
        #expect(img.matches(30, 15, Self.clear))
        // objectBoundingBox mask: left half visible, right half hidden.
        #expect(img.matches(45, 10, Self.blue))
        #expect(img.matches(55, 10, Self.clear))
        // Self-referencing mask terminates cleanly and reveals masked rect.
        #expect(img.matches(70, 10, Self.red))
    }

    @Test("inner SVG mix-blend-mode composites overlapping shapes cleanly")
    func innerSVGMixBlendMode() throws {
        let img = try raster(
            """
            <rect x="0" y="0" width="20" height="20" fill="rgb(255,255,0)"/>
            <rect x="0" y="0" width="20" height="20" fill="rgb(0,255,255)" style="mix-blend-mode: multiply"/>
            <rect x="20" y="0" width="20" height="20" fill="rgb(255,0,0)"/>
            <rect x="20" y="0" width="20" height="20" fill="rgb(0,255,0)" style="mix-blend-mode: difference"/>
            <g style="mix-blend-mode: multiply">
              <rect x="40" y="0" width="20" height="20" fill="rgb(255,255,0)"/>
            </g>
            """,
            size: CGSize(width: 60, height: 20)
        )
        // yellow (1,1,0) * cyan (0,1,1) = lime (0,1,0)
        #expect(img.matches(10, 10, Self.lime))
        // difference(red (1,0,0), lime (0,1,0)) = yellow (1,1,0)
        #expect(img.matches(30, 10, [255, 255, 0, 255]))
        // Over transparent backdrop, multiply preserves source color.
        #expect(img.matches(50, 10, [255, 255, 0, 255]))
    }

    private func rasterInline(
        _ contents: String,
        size: CGSize = CGSize(width: 100, height: 60),
        scale: Double = 1,
        css: String = "",
        images: [String: DecodedImage] = [:]
    ) throws -> Raster {
        let document = HTMLParser.parse(
            "<svg width=\"\(Int(size.width))\" height=\"\(Int(size.height))\">\(contents)</svg>"
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let engine = Engine(
            viewport: size,
            sheet: StyleSheet(author: css, userAgent: userAgentCSS, viewport: size),
            images: images,
            fonts: FontBook(fonts: [:]),
            scale: scale
        )
        let box = engine.build(svg)
        engine.rasterizeSVG(box, size: size, scale: scale)
        return Raster(try #require(box.image?.bitmap))
    }

    @Test("foreignObject renders HTML background, border, and right-side-up text")
    func foreignObjectHTMLBlockAndText() throws {
        let img = try rasterInline(
            """
            <foreignObject x="10" y="10" width="80" height="40">
              <div style="width:80px;height:40px;box-sizing:border-box;background:blue;border:4px solid red;color:white;font-size:28px;line-height:32px;font-family:sans-serif;text-align:center">T</div>
            </foreignObject>
            """,
            size: CGSize(width: 100, height: 60)
        )
        // Outside foreignObject remains transparent.
        #expect(img.matches(5, 5, Self.clear))
        #expect(img.matches(95, 55, Self.clear))
        // Red border sits along the inner edge of [10..90, 10..50].
        #expect(img.matches(12, 30, Self.red))
        #expect(img.matches(87, 30, Self.red))
        // Blue background fills interior corners away from the glyph.
        #expect(img.matches(20, 20, Self.blue))

        // Verify right-side-up orientation: capital "T" has far more white ink
        // in the upper half of its content box than in the lower half.
        var topInk = 0
        var bottomInk = 0
        for y in 14..<30 {
            for x in 14..<86 {
                let p = img[x, y]
                if p[0] > 180 && p[1] > 180 && p[2] > 180 { topInk += 1 }
            }
        }
        for y in 30..<46 {
            for x in 14..<86 {
                let p = img[x, y]
                if p[0] > 180 && p[1] > 180 && p[2] > 180 { bottomInk += 1 }
            }
        }
        #expect(topInk > 0)
        #expect(bottomInk > 0)
        #expect(topInk > bottomInk)
    }

    @Test("foreignObject clips overflow by default and honors overflow: visible")
    func foreignObjectOverflowClipping() throws {
        let clipped = try rasterInline(
            """
            <foreignObject x="10" y="10" width="30" height="20">
              <div style="width:60px;height:50px;background:lime"></div>
            </foreignObject>
            """,
            size: CGSize(width: 100, height: 80)
        )
        #expect(clipped.matches(25, 20, Self.lime))
        #expect(clipped.matches(50, 20, Self.clear))
        #expect(clipped.matches(25, 45, Self.clear))

        let visible = try rasterInline(
            """
            <foreignObject x="10" y="10" width="30" height="20" style="overflow: visible">
              <div style="width:60px;height:50px;background:lime"></div>
            </foreignObject>
            """,
            size: CGSize(width: 100, height: 80)
        )
        #expect(visible.matches(25, 20, Self.lime))
        #expect(visible.matches(55, 20, Self.lime))
        #expect(visible.matches(25, 45, Self.lime))
        #expect(visible.matches(80, 70, Self.clear))
    }

    @Test("foreignObject composes with SVG transform and opacity and skips zero sizes")
    func foreignObjectTransformOpacityAndZeroSize() throws {
        let img = try rasterInline(
            """
            <foreignObject x="0" y="0" width="20" height="20" transform="translate(20, 10)" opacity="0.5">
              <div style="width:20px;height:20px;background:red"></div>
            </foreignObject>
            <foreignObject x="0" y="0" width="0" height="20">
              <div style="width:20px;height:20px;background:lime"></div>
            </foreignObject>
            <foreignObject x="0" y="0" width="20" height="0">
              <div style="width:20px;height:20px;background:blue"></div>
            </foreignObject>
            """,
            size: CGSize(width: 60, height: 40)
        )
        // Original origin stays clear (both translated and zero-sized skipped).
        #expect(img.matches(10, 10, Self.clear))
        // Translated rect at [20..40, 10..30] with 0.5 opacity (premultiplied red ~128, 0, 0, 128).
        let p = img[30, 20]
        #expect(p[0] > 100 && p[0] < 160)
        #expect(p[1] == 0)
        #expect(p[2] == 0)
        #expect(p[3] > 100 && p[3] < 160)
    }

    @Test("foreignObject guards re-entrant SVG cycles while rendering nested non-cyclic SVG")
    func foreignObjectCycleSafetyAndNestedSVG() throws {
        let img = try rasterInline(
            """
            <defs>
              <foreignObject id="CycleFO" x="0" y="0" width="20" height="20">
                <div style="width:20px;height:20px;background:red">
                  <svg width="20" height="20"><use href="#CycleFO"/></svg>
                </div>
              </foreignObject>
            </defs>
            <use href="#CycleFO"/>
            <foreignObject x="20" y="0" width="20" height="20">
              <svg width="20" height="20"><rect x="0" y="0" width="20" height="20" fill="lime"/></svg>
            </foreignObject>
            """,
            size: CGSize(width: 40, height: 20)
        )
        // Cyclic foreignObject terminates cleanly and still paints non-cyclic background.
        #expect(img.matches(10, 10, Self.red))
        // Nested non-cyclic SVG inside foreignObject renders properly.
        #expect(img.matches(30, 10, Self.lime))
    }

    @Test("foreignObject normalizes CSS pixel-offset linear and radial gradients")
    func foreignObjectGradients() throws {
        let img = try rasterInline(
            """
            <foreignObject x="0" y="0" width="100" height="40">
              <div style="width:100px;height:20px;background:linear-gradient(to right, red, blue)"></div>
              <div style="width:100px;height:20px;background:radial-gradient(circle, red, blue)"></div>
            </foreignObject>
            """,
            size: CGSize(width: 100, height: 40)
        )
        // Linear gradient spans [0..100]: left red, center purple blend, right blue.
        #expect(img[2, 10][0] > 230 && img[2, 10][2] < 25)
        #expect(img[50, 10][0] > 90 && img[50, 10][2] > 90)
        #expect(img[98, 10][2] > 230 && img[98, 10][0] < 25)

        // Radial gradient centered at (50, 30): center red, far edge blue.
        #expect(img[50, 30][0] > 220 && img[50, 30][2] < 35)
        #expect(img[2, 30][2] > 220 && img[2, 30][0] < 35)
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

    @Test("declarative SVG <set> applies during active interval and honors fill=freeze vs remove")
    func declarativeSetAnimation() throws {
        let markup = """
            <rect id="frozen" x="0" y="0" width="20" height="20" fill="rgb(255, 0, 0)">
              <set attributeName="fill" to="rgb(0, 128, 0)" begin="0.5s" dur="1s" fill="freeze"/>
            </rect>
            <rect id="removed" x="30" y="0" width="20" height="20" fill="rgb(255, 0, 0)">
              <set attributeName="fill" to="rgb(0, 128, 0)" begin="0.5s" dur="1s" fill="remove"/>
            </rect>
            """
        let green = [0, 128, 0, 255]
        let before = try rasterAt(markup, time: 0.25)
        #expect(before.matches(10, 10, Self.red))
        #expect(before.matches(40, 10, Self.red))

        let active = try rasterAt(markup, time: 1.0)
        #expect(active.matches(10, 10, green))
        #expect(active.matches(40, 10, green))

        let after = try rasterAt(markup, time: 2.0)
        #expect(after.matches(10, 10, green))
        #expect(after.matches(40, 10, Self.red))
    }

    @Test("declarative SVG <animate> interpolates numeric geometry and colors across time")
    func declarativeAnimateNumericAndColor() throws {
        let markup = """
            <rect x="0" y="0" width="20" height="20" fill="rgb(255, 0, 0)">
              <animate attributeName="x" from="0" to="40" dur="2s" fill="freeze"/>
              <animate attributeName="fill" values="rgb(255, 0, 0); rgb(0, 0, 255)" dur="2s" fill="freeze"/>
            </rect>
            """
        let t0 = try rasterAt(markup, time: 0)
        #expect(t0.matches(10, 10, Self.red))
        #expect(t0.matches(50, 10, Self.clear))

        let t1 = try rasterAt(markup, time: 1)
        #expect(t1.matches(10, 10, Self.clear))
        #expect(t1.matches(30, 10, [128, 0, 128, 255], tolerance: 6))

        let t2 = try rasterAt(markup, time: 2)
        #expect(t2.matches(50, 10, Self.blue))
        #expect(t2.matches(30, 10, Self.clear))
    }

    @Test("declarative SVG <animateTransform> supports translate, scale, rotate, and additive=sum")
    func declarativeAnimateTransform() throws {
        let translateMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 255, 0)" transform="translate(10, 0)">
              <animateTransform attributeName="transform" type="translate" from="0 0" to="20 10"
                                dur="1s" additive="sum" fill="freeze"/>
            </rect>
            """
        let t0 = try rasterAt(translateMarkup, time: 0)
        #expect(t0.matches(15, 5, Self.lime))
        let tMid = try rasterAt(translateMarkup, time: 0.5)
        #expect(tMid.matches(25, 10, Self.lime))
        #expect(tMid.matches(12, 2, Self.clear))
        let tEnd = try rasterAt(translateMarkup, time: 1)
        #expect(tEnd.matches(35, 15, Self.lime))

        let scaleMarkup = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 0, 255)">
              <animateTransform attributeName="transform" type="scale" from="1" to="3"
                                dur="1s" fill="freeze"/>
            </rect>
            """
        let scaled = try rasterAt(scaleMarkup, time: 1)
        #expect(scaled.matches(25, 25, Self.blue))
        #expect(scaled.matches(35, 25, Self.clear))

        let rotateMarkup = """
            <rect x="20" y="0" width="20" height="10" fill="rgb(255, 0, 0)">
              <animateTransform attributeName="transform" type="rotate" from="0 20 0" to="90 20 0"
                                dur="1s" fill="freeze"/>
            </rect>
            """
        let rotated = try rasterAt(rotateMarkup, time: 1)
        #expect(rotated.matches(15, 15, Self.red))
        #expect(rotated.matches(35, 5, Self.clear))
    }

    @Test("declarative SVG animations wrap repeatCount=indefinite and safely ignore malformed timing")
    func declarativeAnimateRepeatAndMalformedInputs() throws {
        let repeating = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(255, 0, 0)">
              <animate attributeName="x" from="0" to="40" dur="1s" repeatCount="indefinite"/>
            </rect>
            """
        let wrap = try rasterAt(repeating, time: 2.5)
        #expect(wrap.matches(25, 5, Self.red))
        #expect(wrap.matches(5, 5, Self.clear))

        let malformed = """
            <rect x="0" y="0" width="20" height="20" fill="rgb(0, 255, 0)">
              <animate attributeName="x" from="40" to="80" dur="0s"/>
              <animate attributeName="fill" values="rgb(255, 0, 0)" begin="bad" dur="2s"/>
              <set attributeName="fill" to="rgb(0, 0, 255)" dur="-1s"/>
            </rect>
            """
        let safe = try rasterAt(malformed, time: 1)
        #expect(safe.matches(10, 10, Self.lime))
        #expect(safe.matches(50, 10, Self.clear))

        // Extreme finite timing values must never trap or produce NaN progress.
        let extreme = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(255, 0, 0)">
              <animate attributeName="x" from="0" to="40" begin="-1e20" dur="1s" repeatCount="indefinite"/>
              <animate attributeName="y" from="0" to="10" begin="-1s" dur="1e-300" repeatCount="1e30" fill="freeze"/>
              <set attributeName="fill" to="rgb(0, 0, 255)" dur="indefinite" end="1s" fill="remove"/>
            </rect>
            """
        let extremeAt0 = try rasterAt(extreme, time: 0)
        #expect(extremeAt0.matches(5, 15, Self.blue))
        let extremeAt2 = try rasterAt(extreme, time: 2)
        #expect(extremeAt2.matches(5, 15, Self.red))
    }

    @Test("declarative SVG animations support calcMode=spline, keySplines, and repeatDur")
    func declarativeAnimateSplineAndRepeatDur() throws {
        // 1. Ease-in cubic-bezier(0.8, 0, 1, 1) moves far less than linear (x=40) at midpoint t=1s.
        let splineIn = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(255, 0, 0)">
              <animate attributeName="x" values="0; 80" keyTimes="0; 1"
                       calcMode="spline" keySplines="0.8 0 1 1" dur="2s" fill="freeze"/>
            </rect>
            """
        let midIn = try rasterAt(splineIn, time: 1.0)
        // Cubic bezier(0.8, 0, 1, 1) at x=0.5 has y≈0.147 -> rect x≈11.8 (covers x=16, clear at x=40).
        #expect(midIn.matches(16, 5, Self.red))
        #expect(midIn.matches(40, 5, Self.clear))

        // 2. Ease-out cubic-bezier(0, 0, 0.2, 1) moves far ahead of linear at midpoint t=1s.
        let splineOut = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 0, 255)">
              <animate attributeName="x" values="0; 80" keyTimes="0; 1"
                       calcMode="spline" keySplines="0 0 0.2 1" dur="2s" fill="freeze"/>
            </rect>
            """
        let midOut = try rasterAt(splineOut, time: 1.0)
        // At x=0.5, y≈0.85 -> rect x≈68 (covers x=72, clear at x=40).
        #expect(midOut.matches(72, 5, Self.blue))
        #expect(midOut.matches(40, 5, Self.clear))

        // 3. Invalid keySplines (x outside [0, 1]) falls back safely to linear interpolation (x=40 at t=1s).
        let badSpline = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 255, 0)">
              <animate attributeName="x" values="0; 80" keyTimes="0; 1"
                       calcMode="spline" keySplines="1.5 0 0.5 1" dur="2s" fill="freeze"/>
            </rect>
            """
        let fallbackMid = try rasterAt(badSpline, time: 1.0)
        #expect(fallbackMid.matches(45, 5, Self.lime))

        // 4. repeatDur without repeatCount repeats for full repeatDur (dur=2s, repeatDur=5s -> 2.5 cycles).
        let repeatDurOnly = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(255, 0, 0)">
              <animate attributeName="x" from="0" to="80" dur="2s" repeatDur="5s" fill="freeze"/>
            </rect>
            """
        // At t=3s (cycle 1, progress 0.5): x=40. At t=5s (frozen at 2.5 cycles, progress 0.5): x=40.
        #expect(try rasterAt(repeatDurOnly, time: 3.0).matches(45, 5, Self.red))
        #expect(try rasterAt(repeatDurOnly, time: 8.0).matches(45, 5, Self.red))

        // 5. repeatDur caps repeatCount and indefinite repeats, and end caps repeatDur.
        let capped = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 0, 255)">
              <animate attributeName="x" from="0" to="80" dur="2s" repeatCount="5" repeatDur="3s" fill="freeze"/>
            </rect>
            """
        #expect(try rasterAt(capped, time: 6.0).matches(45, 5, Self.blue))

        let indefiniteDur = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 255, 0)">
              <animate attributeName="x" from="0" to="80" dur="2s" repeatDur="indefinite"/>
            </rect>
            """
        #expect(try rasterAt(indefiniteDur, time: 9.0).matches(45, 5, Self.lime))

        // 6. end attribute caps repeatDur earlier than repeatDur itself.
        let endCapsRepeatDur = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(255, 0, 0)">
              <animate attributeName="x" from="0" to="80" dur="2s" repeatDur="10s" end="1s" fill="freeze"/>
            </rect>
            """
        #expect(try rasterAt(endCapsRepeatDur, time: 5.0).matches(45, 5, Self.red))

        // 7. animateTransform and animateMotion both honor calcMode=spline + keySplines.
        let splineMotion = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 0, 255)">
              <animateMotion path="M 0 0 L 80 0" dur="2s" calcMode="spline" keySplines="0.8 0 1 1" fill="freeze"/>
            </rect>
            """
        let motionMid = try rasterAt(splineMotion, time: 1.0)
        #expect(motionMid.matches(16, 5, Self.blue))
        #expect(motionMid.matches(40, 5, Self.clear))
    }

    @Test(
        "SVG animateMotion follows path, mpath, keyPoints, rotate, additive=sum, and ignores malformed paths"
    )
    func declarativeAnimateMotion() throws {
        let tall = CGSize(width: 100, height: 60)

        // 1. Direct path attribute sampled at t=0, t=1, t=2 (with fill="freeze").
        let linear = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(255, 0, 0)">
              <animateMotion path="M 0 0 L 40 20" dur="2s" fill="freeze"/>
            </rect>
            """
        let t0 = try rasterAt(linear, time: 0, size: tall)
        #expect(t0.matches(5, 5, Self.red))
        let t1 = try rasterAt(linear, time: 1, size: tall)
        #expect(t1.matches(25, 15, Self.red))
        #expect(t1.matches(5, 5, Self.clear))
        let t2 = try rasterAt(linear, time: 2, size: tall)
        #expect(t2.matches(45, 25, Self.red))
        #expect(t2.matches(25, 15, Self.clear))

        // 2. Child <mpath href="#motionPath"/> references <defs><path id="motionPath"/>.
        let mpath = """
            <defs>
              <path id="motionPath" d="M 10 30 L 50 30"/>
            </defs>
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 255, 0)">
              <animateMotion dur="2s" fill="freeze">
                <mpath href="#motionPath"/>
              </animateMotion>
            </rect>
            """
        let mpMid = try rasterAt(mpath, time: 1, size: tall)
        #expect(mpMid.matches(35, 35, Self.lime))
        #expect(mpMid.matches(15, 35, Self.clear))

        // 3. rotate="auto", rotate="auto-reverse", and fixed rotate="90" on vertical path M 30 10 L 30 50.
        // At t=1 (midpoint: tx=30, ty=30), tangent angle = +90deg.
        let autoRot = """
            <rect x="0" y="0" width="20" height="6" fill="rgb(255, 0, 0)">
              <animateMotion path="M 30 10 L 30 50" dur="2s" rotate="auto" fill="freeze"/>
            </rect>
            """
        let autoSample = try rasterAt(autoRot, time: 1, size: tall)
        // Rotated +90deg: (10, 3) -> (-3, 10) + (30, 30) = (27, 40).
        #expect(autoSample.matches(27, 40, Self.red))
        #expect(autoSample.matches(40, 33, Self.clear))

        let autoRev = """
            <rect x="0" y="0" width="20" height="6" fill="rgb(0, 0, 255)">
              <animateMotion path="M 30 10 L 30 50" dur="2s" rotate="auto-reverse" fill="freeze"/>
            </rect>
            """
        let revSample = try rasterAt(autoRev, time: 1, size: tall)
        // Rotated +270deg (-90deg): (10, 3) -> (3, -10) + (30, 30) = (33, 20).
        #expect(revSample.matches(33, 20, Self.blue))
        #expect(revSample.matches(27, 40, Self.clear))

        let fixedRot = """
            <rect x="0" y="0" width="20" height="6" fill="rgb(255, 0, 0)">
              <animateMotion path="M 30 30 L 70 30" dur="2s" rotate="90" fill="freeze"/>
            </rect>
            """
        let fixedSample = try rasterAt(fixedRot, time: 0, size: tall)
        // Rotated fixed 90deg at (30, 30): (10, 3) -> (-3, 10) + (30, 30) = (27, 40).
        #expect(fixedSample.matches(27, 40, Self.red))
        #expect(fixedSample.matches(40, 33, Self.clear))

        // 4. keyPoints + keyTimes + calcMode="linear" and additive="sum" composing with base transform.
        let keyPoints = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(255, 0, 0)">
              <animateMotion path="M 0 0 L 80 0" dur="2s" calcMode="linear"
                             keyPoints="0;0.25;1" keyTimes="0;0.5;1" fill="freeze"/>
            </rect>
            """
        let kpMid = try rasterAt(keyPoints, time: 1, size: tall)
        #expect(kpMid.matches(25, 5, Self.red))
        #expect(kpMid.matches(45, 5, Self.clear))

        let additive = """
            <rect x="0" y="0" width="10" height="10" fill="rgb(0, 255, 0)" transform="translate(10 15)">
              <animateMotion path="M 0 0 L 40 0" dur="2s" additive="sum" fill="freeze"/>
            </rect>
            """
        let addEnd = try rasterAt(additive, time: 2, size: tall)
        #expect(addEnd.matches(55, 20, Self.lime))
        #expect(addEnd.matches(45, 5, Self.clear))

        // 5. Missing <mpath>, malformed path="", and zero-length path are safe no-ops.
        let safeNoOps = """
            <rect x="0" y="0" width="15" height="15" fill="rgb(0, 0, 255)">
              <animateMotion dur="1s" fill="freeze">
                <mpath href="#doesNotExist"/>
              </animateMotion>
              <animateMotion path="" dur="1s" fill="freeze"/>
              <animateMotion path="M 40 40 L 40 40" dur="1s" fill="freeze"/>
            </rect>
            """
        let safeSample = try rasterAt(safeNoOps, time: 1, size: tall)
        #expect(safeSample.matches(7, 7, Self.blue))
        #expect(safeSample.matches(45, 45, Self.clear))
    }

    @Test("SVG shape-rendering parses, inherits, rejects invalid keywords, and toggles antialiasing")
    func shapeRendering() throws {
        // 1. Parsing, case normalization, inheritance, and invalid keyword rejection.
        let html = """
            <svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
              <g id="g" shape-rendering="crispEdges">
                <rect id="child" x="0" y="0" width="10" height="10"/>
                <rect id="override" x="0" y="0" width="10" height="10" shape-rendering="geometricPrecision"/>
                <rect id="bad" x="0" y="0" width="10" height="10" shape-rendering="invalidValue"/>
              </g>
              <rect id="speed" x="0" y="0" width="10" height="10" style="shape-rendering: optimizeSpeed"/>
              <rect id="badcss" x="0" y="0" width="10" height="10" style="shape-rendering: bogus"/>
            </svg>
            """
        let document = HTMLParser.parse(html)
        let sheet = StyleSheet("", viewportWidth: 40)
        func find(_ id: String) -> Node? {
            document.descendants.first { $0["id"] == id }
        }
        let gStyle = sheet.style(for: try #require(find("g")))
        let childStyle = sheet.style(for: try #require(find("child")), inheriting: gStyle)
        let overrideStyle = sheet.style(for: try #require(find("override")), inheriting: gStyle)
        let badStyle = sheet.style(for: try #require(find("bad")), inheriting: gStyle)
        let speedStyle = sheet.style(for: try #require(find("speed")))
        let badCSSStyle = sheet.style(for: try #require(find("badcss")))
        #expect(gStyle["shape-rendering"] == "crispedges")
        #expect(childStyle["shape-rendering"] == "crispedges")
        #expect(overrideStyle["shape-rendering"] == "geometricprecision")
        #expect(badStyle["shape-rendering"] == "crispedges")
        #expect(speedStyle["shape-rendering"]?.lowercased() == "optimizespeed")
        #expect(badCSSStyle["shape-rendering"] == nil)

        // 2. Diagonal line produces partial-alpha edge pixels under auto/geometricPrecision,
        //    but binary 0 or 255 alpha pixels under crispEdges/optimizeSpeed.
        let box = CGSize(width: 40, height: 40)
        func countPartialAlpha(_ rendering: String) throws -> Int {
            let body =
                "<line x1='2' y1='2' x2='38' y2='20' stroke='rgb(255,0,0)' stroke-width='2' shape-rendering='\(rendering)'/>"
            let pixels = try raster(body, size: box)
            var count = 0
            for y in 0..<40 {
                for x in 0..<40 {
                    let a = pixels[x, y][3]
                    if a > 0 && a < 255 { count += 1 }
                }
            }
            return count
        }
        #expect(try countPartialAlpha("auto") > 0)
        #expect(try countPartialAlpha("geometricPrecision") > 0)
        #expect(try countPartialAlpha("crispEdges") == 0)
        #expect(try countPartialAlpha("optimizeSpeed") == 0)
    }

    @Test("SVG text honors text-decoration-color, text-decoration-thickness, and text-underline-offset")
    func svgTextDecorationProperties() throws {
        let box = CGSize(width: 80, height: 60)

        // 1. Explicit text-decoration-color overrides fill; currentcolor/unset falls back to fill.
        let redLine = try raster(
            """
            <text x="5" y="25" font-size="20" fill="rgb(0,0,255)"
                  style="text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 4px; text-underline-offset: 6px">HH</text>
            """,
            size: box
        )
        // Underline band sits at y=[31, 35) in red while glyph remains blue above y=25.
        #expect(redLine.matches(12, 32, Self.red))
        #expect(redLine.matches(12, 34, Self.red))
        #expect(redLine.matches(12, 29, Self.clear))

        // 2. currentcolor falls back to element's fill color.
        let fallbackLine = try raster(
            """
            <text x="5" y="25" font-size="20" fill="rgb(0,0,255)"
                  style="text-decoration: underline; text-decoration-color: currentcolor; text-decoration-thickness: 4px; text-underline-offset: 6px">HH</text>
            """,
            size: box
        )
        #expect(fallbackLine.matches(12, 32, Self.blue))

        // 3. Percentage thickness and offset resolve against font-size (20px: 20% = 4px, 50% = 10px).
        let pctLine = try raster(
            """
            <text x="5" y="25" font-size="20" fill="rgb(0,255,0)"
                  style="text-decoration: underline; text-decoration-thickness: 20%; text-underline-offset: 50%">HH</text>
            """,
            size: box
        )
        // Underline band sits at y=[35, 39).
        #expect(pctLine.matches(12, 36, Self.lime))
        #expect(pctLine.matches(12, 38, Self.lime))
        #expect(pctLine.matches(12, 33, Self.clear))

        // 4. Default (auto/unset) renders a thinner line closer to baseline than thick/offset line.
        let defaultLine = try raster(
            """
            <text x="5" y="25" font-size="20" fill="rgb(255,0,0)"
                  style="text-decoration: underline">HH</text>
            """,
            size: box
        )
        #expect(defaultLine.matches(12, 26, Self.red))
        #expect(defaultLine.matches(12, 32, Self.clear))
    }

    @Test("SVG text honors text-decoration-style values (solid, double, dotted, dashed, wavy)")
    func svgTextDecorationStyles() throws {
        let box = CGSize(width: 140, height: 50)
        func renderStyle(_ style: String, line: String = "underline", tag: String = "text") throws -> Raster {
            let content =
                tag == "tspan"
                ? """
                <text x="4" y="26" font-size="22" fill="rgb(0,0,255)">\
                <tspan style="text-decoration: \(line) \(style); text-decoration-color: rgb(255,0,0); \
                text-decoration-thickness: 2px; text-underline-offset: 4px">HHHHHH</tspan></text>
                """
                : """
                <text x="4" y="26" font-size="22" fill="rgb(0,0,255)"
                      style="text-decoration: \(line) \(style); text-decoration-color: rgb(255,0,0); \
                      text-decoration-thickness: 2px; text-underline-offset: 4px">HHHHHH</text>
                """
            return try raster(content, size: box)
        }

        let styles = ["solid", "double", "dotted", "dashed", "wavy"]
        var rasters: [String: Raster] = [:]
        for style in styles {
            rasters[style] = try renderStyle(style)
        }

        // All 5 styles produce pairwise distinct rendered output.
        for i in styles.indices {
            for j in (i + 1)..<styles.count {
                let lhs = rasters[styles[i]]!.bytes
                let rhs = rasters[styles[j]]!.bytes
                #expect(lhs != rhs, "Expected \(styles[i]) and \(styles[j]) to differ")
            }
        }

        func redColumns(in r: Raster, y: Int, xRange: Range<Int>) -> [Bool] {
            xRange.map { x in r[x, y][0] > 180 && r[x, y][2] < 40 }
        }
        func transitions(_ flags: [Bool]) -> Int {
            zip(flags, flags.dropFirst()).filter { $0 != $1 }.count
        }
        func redCount(in r: Raster, y: Int, xRange: Range<Int>) -> Int {
            redColumns(in: r, y: y, xRange: xRange).filter { $0 }.count
        }

        let xRange = 6..<90

        // Solid: continuous horizontal band at y=31.
        let solidRow = redColumns(in: rasters["solid"]!, y: 31, xRange: xRange)
        #expect(solidRow.allSatisfy { $0 })

        // Double: two separate continuous bands (y=31 and y=34) with a clear gap between (y=32).
        #expect(redColumns(in: rasters["double"]!, y: 31, xRange: xRange).allSatisfy { $0 })
        #expect(redCount(in: rasters["double"]!, y: 32, xRange: xRange) == 0)
        #expect(redColumns(in: rasters["double"]!, y: 34, xRange: xRange).allSatisfy { $0 })

        // Dotted & dashed: alternating marks and gaps along y=31, with dotted having more transitions than dashed.
        let dottedRow = redColumns(in: rasters["dotted"]!, y: 31, xRange: xRange)
        let dashedRow = redColumns(in: rasters["dashed"]!, y: 31, xRange: xRange)
        let dottedTrans = transitions(dottedRow)
        let dashedTrans = transitions(dashedRow)
        #expect(dottedTrans > dashedTrans)
        #expect(dashedTrans >= 6)

        // Wavy: spans multiple vertical rows beyond the flat solid band (y=30..31).
        let wavy = rasters["wavy"]!
        let wavyYRange = 30..<38
        let coveredRows = wavyYRange.filter { redCount(in: wavy, y: $0, xRange: xRange) > 0 }
        #expect(coveredRows.count >= 4)

        // <tspan> also honors text-decoration-style and matches <text>.
        let tspanDashed = try renderStyle("dashed", tag: "tspan")
        #expect(tspanDashed.bytes == rasters["dashed"]!.bytes)

        // Overline and line-through also support wavy/double without crashing and differ from solid.
        #expect(
            try renderStyle("double", line: "overline").bytes != renderStyle("solid", line: "overline").bytes
        )
        #expect(
            try renderStyle("wavy", line: "line-through").bytes
                != renderStyle("solid", line: "line-through").bytes
        )

        // Large coordinates where x + step == x in IEEE-754 Double must terminate cleanly.
        let farText = try raster(
            """
            <text x="4e16" y="26" font-size="22"
                  style="text-decoration: underline dotted; text-decoration-thickness: 2px">AAAA</text>
            """,
            size: box
        )
        #expect(farText.bytes.count == Int(box.width) * Int(box.height) * 4)
    }

    /// Filter Effects 1 §9.16. The element renders in the user space of the filtered element, and a
    /// stated subregion origin moves it as the `x` and `y` of a `use` element would.
    @Test(
        "feImage shows a referenced element inside its subregion",
        arguments: [
            ("", CGRect(x: 10, y: 0, width: 10, height: 10)),
            ("x='30'", CGRect(x: 40, y: 0, width: 10, height: 10)),
            ("x='5' y='4'", CGRect(x: 15, y: 4, width: 10, height: 10)),
            ("width='15'", CGRect(x: 10, y: 0, width: 5, height: 10)),
        ]
    )
    func filterImageShowsElement(attributes: String, area: CGRect) throws {
        let image = try raster(
            """
            <defs>
              <filter id='f' x='0' y='0' width='100%' height='100%'>
                <feImage href='#r' \(attributes)/>
              </filter>
              <rect id='r' x='10' width='10' height='10' fill='red'/>
            </defs>
            <rect width='100' height='20' fill='blue' filter='url(#f)'/>
            """
        )
        #expect(image.ink == area)
        #expect(image.matches(Int(area.minX), Int(area.minY), Self.red))
    }

    @Test(
        "feImage fits an image resource into its subregion with preserveAspectRatio",
        arguments: [
            ("", CGRect(x: 10, y: 5, width: 20, height: 10)),
            ("preserveAspectRatio='none'", CGRect(x: 10, y: 0, width: 20, height: 20)),
            ("preserveAspectRatio='xMinYMin'", CGRect(x: 10, y: 0, width: 20, height: 10)),
            ("preserveAspectRatio='xMaxYMax'", CGRect(x: 10, y: 10, width: 20, height: 10)),
            ("preserveAspectRatio='xMinYMin slice'", CGRect(x: 10, y: 0, width: 20, height: 20)),
        ]
    )
    func filterImageFitsPicture(attributes: String, area: CGRect) throws {
        // The top half of the picture is red.
        let picture = try raster(
            "<rect width='4' height='2' fill='blue'/><rect width='4' height='1' fill='red'/>",
            size: CGSize(width: 4, height: 2)
        )
        let image = try raster(
            """
            <filter id='f' x='0' y='0' width='100%' height='100%'>
              <feImage href='a' x='10' y='0' width='20' height='20' \(attributes)/>
            </filter>
            <rect width='100' height='20' fill='blue' filter='url(#f)'/>
            """,
            images: ["a": DecodedImage(picture.image)]
        )
        #expect(image.ink == area)
        #expect(image.matches(Int(area.minX) + 1, Int(area.minY), Self.red, tolerance: 60))
        #expect(image.matches(Int(area.minX) + 1, Int(area.maxY) - 1, Self.blue, tolerance: 60))
    }

    @Test("feImage output feeds the primitives after it")
    func filterImageComposes() throws {
        let image = try raster(
            """
            <defs>
              <filter id='f' filterUnits='userSpaceOnUse' x='0' y='0' width='100' height='20'>
                <feImage href='#r' result='picture'/>
                <feOffset in='picture' dx='30' dy='0' result='moved'/>
                <feComposite in='moved' in2='SourceGraphic' operator='in'/>
              </filter>
              <rect id='r' x='10' width='10' height='10' fill='red'/>
            </defs>
            <rect x='40' width='10' height='10' fill='blue' filter='url(#f)'/>
            """
        )
        // The shifted red square lies over the source and keeps only the source's coverage.
        #expect(image.ink == CGRect(x: 40, y: 0, width: 10, height: 10))
        #expect(image.matches(45, 5, Self.red))
    }

    @Test(
        "feImage without a usable reference is transparent",
        arguments: ["<feImage/>", "<feImage href='#missing'/>", "<feImage href='unknown.png'/>"]
    )
    func filterImageWithoutSource(primitive: String) throws {
        let image = try raster(
            """
            <filter id='f' x='0' y='0' width='100%' height='100%'>\(primitive)</filter>
            <rect width='100' height='20' fill='blue' filter='url(#f)'/>
            """
        )
        #expect(image.ink.isNull)
    }

    @Test("feImage that references its own filtered element terminates")
    func filterImageCycle() throws {
        let image = try raster(
            """
            <filter id='f' x='0' y='0' width='100%' height='100%'><feImage href='#r'/></filter>
            <rect id='r' width='10' height='10' fill='red' filter='url(#f)'/>
            """
        )
        #expect(image.ink == CGRect(x: 0, y: 0, width: 10, height: 10))
    }

    @Test(
        "SVG filter color-interpolation-filters defaults to linearRGB and switches per filter or primitive",
        arguments: [
            ("", "", 188),
            ("color-interpolation-filters='auto'", "", 188),
            ("color-interpolation-filters='linearRGB'", "", 188),
            ("color-interpolation-filters='sRGB'", "", 128),
            ("style='color-interpolation-filters: sRGB'", "", 128),
            ("color-interpolation-filters='bogus'", "", 188),
            ("color-interpolation-filters='sRGB'", "color-interpolation-filters='linearRGB'", 188),
            ("color-interpolation-filters='sRGB'", "color-interpolation-filters='bogus'", 128),
            ("color-interpolation-filters='linearRGB'", "color-interpolation-filters='sRGB'", 128),
        ]
    )
    func svgFilterColorInterpolationFiltersModes(
        filterAttr: String,
        primitiveAttr: String,
        expected: Int
    ) throws {
        // Averaging white (1) and black (0) via arithmetic composite yields 0.5 in the working space:
        // ~188 in linearRGB vs ~128 in sRGB.
        let image = try raster(
            """
            <defs>
              <filter id='f' x='0' y='0' width='100%' height='100%' \(filterAttr)>
                <feFlood flood-color='white' result='w'/>
                <feFlood flood-color='black' result='k'/>
                <feComposite in='w' in2='k' operator='arithmetic' k1='0' k2='0.5' k3='0.5' k4='0' \(primitiveAttr)/>
              </filter>
            </defs>
            <rect width='20' height='20' fill='red' filter='url(#f)'/>
            """,
            size: CGSize(width: 20, height: 20)
        )
        #expect(abs(Int(image[10, 10][0]) - expected) <= 2)
    }

    @Test(
        "SVG color-interpolation-filters inherits from filter ancestors, honors CSS rules, and ignores filtered shape"
    )
    func svgFilterColorInterpolationInheritanceAndProperty() throws {
        // Property grammar and initial value in CSSOM.
        #expect(StyleSheet.supports("color-interpolation-filters: linearRGB"))
        #expect(StyleSheet.supports("color-interpolation-filters: sRGB"))
        #expect(StyleSheet.supports("color-interpolation-filters: auto"))
        #expect(!StyleSheet.supports("color-interpolation-filters: fast"))
        let resolved = CSSResolvedStyle(
            style: [:],
            viewport: CGSize(width: 100, height: 100),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(resolved.value(for: "color-interpolation-filters") == "linearrgb")

        let compositeBody = """
            <feFlood flood-color='white' result='w'/>
            <feFlood flood-color='black' result='k'/>
            <feComposite in='w' in2='k' operator='arithmetic' k1='0' k2='0.5' k3='0.5' k4='0'/>
            """

        // Inherited from <svg> ancestor into <defs><filter>.
        let docInherited = HTMLParser.parse(
            """
            <svg color-interpolation-filters='sRGB'>
              <defs><filter id='f' x='0' y='0' width='100%' height='100%'>\(compositeBody)</filter></defs>
              <rect width='20' height='20' fill='red' filter='url(#f)'/>
            </svg>
            """
        )
        let svgInherited = try #require(docInherited.descendants.first { $0.tag == "svg" })
        let inheritedImg = Raster(
            try #require(
                SVGImage.rasterize(
                    svgInherited,
                    size: CGSize(width: 20, height: 20),
                    scale: 1,
                    currentColor: Color(0, 0, 0, 1),
                    sheet: StyleSheet("", viewportWidth: 20)
                )
            )
        )
        #expect(abs(Int(inheritedImg[10, 10][0]) - 128) <= 2)

        // Filtered shape's own color-interpolation-filters does not alter the <filter>.
        let shapeImg = try raster(
            """
            <defs><filter id='f' x='0' y='0' width='100%' height='100%'>\(compositeBody)</filter></defs>
            <rect width='20' height='20' fill='red' color-interpolation-filters='sRGB' filter='url(#f)'/>
            """,
            size: CGSize(width: 20, height: 20)
        )
        #expect(abs(Int(shapeImg[10, 10][0]) - 188) <= 2)

        // Author stylesheet rule targeting <filter> sets sRGB mode.
        let cssImg = try raster(
            """
            <defs><filter id='f' x='0' y='0' width='100%' height='100%'>\(compositeBody)</filter></defs>
            <rect width='20' height='20' fill='red' filter='url(#f)'/>
            """,
            size: CGSize(width: 20, height: 20),
            css: "#f { color-interpolation-filters: sRGB; }"
        )
        #expect(abs(Int(cssImg[10, 10][0]) - 128) <= 2)

        // feFlood and CSS filter shorthand functions stay in sRGB.
        let floodAndCSS = try raster(
            """
            <defs>
              <filter id='fl' x='0' y='0' width='100%' height='100%'>
                <feFlood flood-color='rgb(128, 0, 0)'/>
              </filter>
            </defs>
            <rect x='0' y='0' width='10' height='20' fill='white' filter='url(#fl)'/>
            <rect x='10' y='0' width='10' height='20' fill='white' style='filter: brightness(0.5)'/>
            """,
            size: CGSize(width: 20, height: 20)
        )
        #expect(abs(Int(floodAndCSS[5, 10][0]) - 128) <= 2)
        #expect(abs(Int(floodAndCSS[15, 10][0]) - 128) <= 2)
    }

    @Test(
        "SVG filter FillPaint and StrokePaint inputs resolve solid, gradient, pattern, opacity, and color space"
    )
    func svgFilterFillPaintAndStrokePaintInputs() throws {
        // Solid colors, in + in2 combination, fill-opacity/stroke-opacity, none/default, and <g> target.
        let basic = try raster(
            """
            <defs>
              <filter id='F' x='0' y='0' width='100%' height='100%'>
                <feOffset in='FillPaint' dx='0' dy='0'/>
              </filter>
              <filter id='S' x='0' y='0' width='100%' height='100%'>
                <feOffset in='StrokePaint' dx='0' dy='0'/>
              </filter>
              <filter id='Mix' x='0' y='0' width='100%' height='100%'>
                <feComposite in='FillPaint' in2='StrokePaint' operator='arithmetic' k1='0' k2='1' k3='1' k4='0'/>
              </filter>
              <filter id='Case' x='0' y='0' width='100%' height='100%'>
                <feFlood flood-color='blue' result='FillPaint'/>
                <feFlood flood-color='lime' result='fillpaint'/>
                <feComposite in='FillPaint' in2='fillpaint' operator='arithmetic' k1='0' k2='1' k3='1' k4='0'/>
              </filter>
            </defs>
            <rect x='0' y='0' width='10' height='10' fill='red' stroke='blue' filter='url(#Mix)'/>
            <rect x='12' y='0' width='10' height='10' fill='none' stroke='lime' stroke-width='0' filter='url(#S)'/>
            <rect x='24' y='0' width='10' height='10' fill='none' filter='url(#F)'/>
            <rect x='36' y='0' width='10' height='10' filter='url(#F)'/>
            <rect x='48' y='0' width='10' height='10' fill='red' fill-opacity='0.5' filter='url(#F)'/>
            <g fill='lime' stroke='blue' filter='url(#S)'>
              <rect x='60' y='0' width='10' height='10' fill='red' stroke='yellow'/>
            </g>
            <rect x='72' y='0' width='10' height='10' fill='red' filter='url(#Case)'/>
            """,
            size: CGSize(width: 84, height: 12)
        )
        // Red fill + blue stroke = magenta.
        #expect(basic.matches(5, 5, [255, 0, 255, 255]))
        // StrokePaint resolves stroke color even when fill="none" and stroke-width="0".
        #expect(basic.matches(17, 5, Self.lime))
        // fill="none" -> transparent black.
        #expect(basic.matches(29, 5, Self.clear))
        // Omitted fill defaults to opaque black.
        #expect(basic.matches(41, 5, [0, 0, 0, 255]))
        // fill-opacity="0.5" produces half-alpha premultiplied red (~128, 0, 0, 128).
        #expect(abs(Int(basic[53, 5][0]) - 128) <= 2)
        #expect(abs(Int(basic[53, 5][3]) - 128) <= 2)
        // Filtered <g> uses its own stroke (blue), not child rect's stroke (yellow).
        #expect(basic.matches(65, 5, Self.blue))
        // Built-in FillPaint (red) is not shadowed by result="FillPaint"; lowercase "fillpaint" resolves to named result (lime) -> yellow.
        #expect(basic.matches(77, 5, [255, 255, 0, 255]))

        // Gradient (objectBoundingBox on transformed shape) and pattern paint servers + feTile + color-interpolation-filters.
        let servers = try raster(
            """
            <defs>
              <linearGradient id='g' x1='0' y1='0' x2='1' y2='0'>
                <stop offset='0' stop-color='red'/>
                <stop offset='1' stop-color='blue'/>
              </linearGradient>
              <pattern id='p' width='10' height='10' patternUnits='userSpaceOnUse'>
                <rect x='0' y='0' width='5' height='10' fill='lime'/>
                <rect x='5' y='0' width='5' height='10' fill='blue'/>
              </pattern>
              <filter id='FillOnly' x='0' y='0' width='100%' height='100%'>
                <feComposite in='FillPaint' in2='SourceAlpha' operator='in'/>
              </filter>
              <filter id='AvgLin' x='0' y='0' width='100%' height='100%'>
                <feComposite in='FillPaint' in2='StrokePaint' operator='arithmetic' k1='0' k2='0.5' k3='0.5' k4='0'/>
              </filter>
              <filter id='AvgSRGB' color-interpolation-filters='sRGB' x='0' y='0' width='100%' height='100%'>
                <feComposite in='FillPaint' in2='StrokePaint' operator='arithmetic' k1='0' k2='0.5' k3='0.5' k4='0'/>
              </filter>
            </defs>
            <rect x='0' y='0' width='20' height='10' transform='translate(4, 2)' fill='url(#g)' filter='url(#FillOnly)'/>
            <rect x='30' y='2' width='20' height='10' fill='url(#p)' filter='url(#FillOnly)'/>
            <rect x='54' y='2' width='10' height='10' fill='white' stroke='black' filter='url(#AvgLin)'/>
            <rect x='66' y='2' width='10' height='10' fill='white' stroke='black' filter='url(#AvgSRGB)'/>
            """,
            size: CGSize(width: 80, height: 14)
        )
        // Translated gradient rect at x=[4..24): left is mostly red, right is mostly blue.
        #expect(servers[5, 6][0] > 200 && servers[5, 6][2] < 55)
        #expect(servers[22, 6][2] > 200 && servers[22, 6][0] < 55)
        // Pattern rect at x=[30..50): 5px lime, 5px blue repeating.
        #expect(servers.matches(32, 6, Self.lime))
        #expect(servers.matches(37, 6, Self.blue))
        #expect(servers.matches(42, 6, Self.lime))
        #expect(servers.matches(47, 6, Self.blue))
        // White FillPaint averaged with black StrokePaint: ~188 in linearRGB vs ~128 in sRGB.
        #expect(abs(Int(servers[59, 6][0]) - 188) <= 2)
        #expect(abs(Int(servers[71, 6][0]) - 128) <= 2)
    }

    @Test("SVG <filter> href template chains inherit attributes and primitives safely across cycles")
    func svgFilterHrefTemplateInheritanceAndCycles() throws {
        let img = try raster(
            """
            <defs>
              <filter id='Base' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feColorMatrix type='matrix' values='0 0 0 0 0  1 0 0 0 0  0 0 0 0 0  0 0 0 1 0'/>
              </filter>
              <filter id='InheritAll' href='#Base'/>
              <filter id='InheritXLink' xlink:href='#Base'/>
              <filter id='MetaOnly' href='#Base'><title>metadata</title><desc>no primitives</desc></filter>
              <filter id='HalfRegion' href='#Base' width='50%'/>
              <filter id='OwnPrim' href='#Base'>
                <feFlood flood-color='blue'/>
              </filter>
              <filter id='Hop1' href='#Base' width='50%'/>
              <filter id='Hop2' href='#Hop1'/>
              <filter id='CycleA' href='#CycleB'/>
              <filter id='CycleB' href='#CycleA' x='0' y='0' width='100%' height='100%'>
                <feFlood flood-color='lime'/>
              </filter>
              <filter id='SelfCycle' href='#SelfCycle'/>
              <rect id='NotAFilter' width='5' height='5'/>
              <filter id='BadTarget' href='#NotAFilter'/>
            </defs>
            <rect x='0' y='0' width='10' height='10' fill='red' filter='url(#InheritAll)'/>
            <rect x='12' y='0' width='10' height='10' fill='red' filter='url(#InheritXLink)'/>
            <rect x='24' y='0' width='10' height='10' fill='red' filter='url(#MetaOnly)'/>
            <rect x='36' y='0' width='10' height='10' fill='red' filter='url(#HalfRegion)'/>
            <rect x='48' y='0' width='10' height='10' fill='red' filter='url(#OwnPrim)'/>
            <rect x='60' y='0' width='10' height='10' fill='red' filter='url(#Hop2)'/>
            <rect x='72' y='0' width='10' height='10' fill='red' filter='url(#CycleA)'/>
            <rect x='84' y='0' width='10' height='10' fill='red' filter='url(#SelfCycle)'/>
            <rect x='96' y='0' width='10' height='10' fill='red' filter='url(#BadTarget)'/>
            """,
            size: CGSize(width: 108, height: 12)
        )
        // InheritAll, InheritXLink, and MetaOnly inherit Base's R->G swap (red -> lime).
        #expect(img.matches(5, 5, Self.lime))
        #expect(img.matches(17, 5, Self.lime))
        #expect(img.matches(29, 5, Self.lime))
        // HalfRegion overrides width="50%" while inheriting Base's primitives: left half lime, right half clipped.
        #expect(img.matches(38, 5, Self.lime))
        #expect(img.matches(44, 5, Self.clear))
        // OwnPrim inherits Base's x/y/width/height (0..100%) but uses its own blue flood instead of Base's matrix.
        #expect(img.matches(53, 5, Self.blue))
        // Two-hop chain Hop2 -> Hop1 -> Base inherits width="50%" from Hop1 and matrix from Base.
        #expect(img.matches(62, 5, Self.lime))
        #expect(img.matches(68, 5, Self.clear))
        // Mutual cycle CycleA -> CycleB -> CycleA terminates and inherits CycleB's lime flood.
        #expect(img.matches(77, 5, Self.lime))
        // Self-cycle and non-<filter> href have no primitives -> transparent output.
        #expect(img.matches(89, 5, Self.clear))
        #expect(img.matches(101, 5, Self.clear))
    }

    @Test("SVG <feGaussianBlur> edgeMode and kernelUnitLength on convolve and lighting primitives")
    func svgFilterBlurEdgeModeAndKernelUnitLength() throws {
        // Test feGaussianBlur edgeMode="none", "duplicate", "wrap", and large-sigma duplicate.
        let blurImg = try raster(
            """
            <defs>
              <filter id='BlurNone' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feGaussianBlur stdDeviation='3' edgeMode='none'/>
              </filter>
              <filter id='BlurDup' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feGaussianBlur stdDeviation='3' edgeMode='duplicate'/>
              </filter>
              <filter id='BlurWrap' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feGaussianBlur stdDeviation='3' edgeMode='wrap'/>
              </filter>
              <filter id='BlurLargeDup' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feGaussianBlur stdDeviation='40' edgeMode='duplicate'/>
              </filter>
            </defs>
            <rect x='4' y='4' width='20' height='20' fill='red' filter='url(#BlurNone)'/>
            <rect x='28' y='4' width='20' height='20' fill='red' filter='url(#BlurDup)'/>
            <g filter='url(#BlurWrap)'>
              <rect x='52' y='4' width='10' height='20' fill='red'/>
              <rect x='62' y='4' width='10' height='20' fill='blue'/>
            </g>
            <rect x='76' y='4' width='20' height='20' fill='lime' filter='url(#BlurLargeDup)'/>
            """,
            size: CGSize(width: 100, height: 28)
        )
        // edgeMode="none" fades the border pixel (x=4) against transparent outside.
        #expect(blurImg[4, 14][3] > 60 && blurImg[4, 14][3] < 200)
        // edgeMode="duplicate" keeps the solid red box opaque red all the way to its corner/edge.
        #expect(blurImg.matches(28, 4, Self.red))
        #expect(blurImg.matches(28, 14, Self.red))
        // edgeMode="wrap" blends blue from the right edge into the left edge (x=52) and red into the right edge (x=71).
        #expect(blurImg[52, 14][2] > 60 && blurImg[52, 14][0] > 60)
        #expect(blurImg[71, 14][0] > 60 && blurImg[71, 14][2] > 60)
        // Large-sigma (> directGaussianMaxSigma) box-blur path with edgeMode="duplicate" stays solid lime at the edge.
        #expect(blurImg.matches(76, 14, Self.lime))

        // Test kernelUnitLength on feConvolveMatrix, feDiffuseLighting, and feSpecularLighting.
        let kulImg = try raster(
            """
            <defs>
              <filter id='ConvStep4' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feConvolveMatrix order='3 1' kernelMatrix='0 0 1' targetX='1' targetY='0' edgeMode='none' kernelUnitLength='4 1'/>
              </filter>
              <filter id='ConvInvalidKul' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feConvolveMatrix order='3 1' kernelMatrix='0 0 1' targetX='1' targetY='0' edgeMode='none' kernelUnitLength='0 -2'/>
              </filter>
              <filter id='DiffStep1' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feDiffuseLighting surfaceScale='4' diffuseConstant='1' lighting-color='white' kernelUnitLength='1'>
                  <feDistantLight azimuth='0' elevation='45'/>
                </feDiffuseLighting>
              </filter>
              <filter id='DiffStep4' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feDiffuseLighting surfaceScale='4' diffuseConstant='1' lighting-color='white' kernelUnitLength='4'>
                  <feDistantLight azimuth='0' elevation='45'/>
                </feDiffuseLighting>
              </filter>
              <filter id='SpecStep4' x='0' y='0' width='100%' height='100%' color-interpolation-filters='sRGB'>
                <feSpecularLighting surfaceScale='4' specularConstant='1' specularExponent='4' lighting-color='white' kernelUnitLength='4'>
                  <feDistantLight azimuth='0' elevation='45'/>
                </feSpecularLighting>
              </filter>
            </defs>
            <g filter='url(#ConvStep4)'>
              <rect x='0' y='0' width='6' height='10' fill='red'/>
              <rect x='6' y='0' width='6' height='10' fill='blue'/>
            </g>
            <g filter='url(#ConvInvalidKul)'>
              <rect x='14' y='0' width='6' height='10' fill='red'/>
              <rect x='20' y='0' width='6' height='10' fill='blue'/>
            </g>
            <g filter='url(#DiffStep1)'>
              <rect x='30' y='0' width='20' height='20' fill='transparent'/>
              <rect x='40' y='0' width='10' height='20' fill='black'/>
            </g>
            <g filter='url(#DiffStep4)'>
              <rect x='54' y='0' width='20' height='20' fill='transparent'/>
              <rect x='64' y='0' width='10' height='20' fill='black'/>
            </g>
            <g filter='url(#SpecStep4)'>
              <rect x='78' y='0' width='20' height='20' fill='transparent'/>
              <rect x='88' y='0' width='10' height='20' fill='black'/>
            </g>
            """,
            size: CGSize(width: 100, height: 22)
        )
        // ConvStep4 flips [0, 0, 1] -> samples x - 4: x=8 samples x=4 (red), x=10 samples x=6 (blue).
        #expect(kulImg.matches(8, 5, Self.red))
        #expect(kulImg.matches(10, 5, Self.blue))
        // ConvInvalidKul ignores non-positive kernelUnitLength and falls back to 1px step: x=22 samples x=21 (blue), x=20 samples x=19 (red).
        #expect(kulImg.matches(20, 5, Self.red))
        #expect(kulImg.matches(22, 5, Self.blue))
        // DiffStep1 bevel only affects x=39..40 (1px from edge at x=40), so x=37 is flat (~180 for sin(45°)=0.707).
        // DiffStep4 samples ±4px so x=61 (3px left of step at x=64) already sees the rising edge -> darker normal facing -X!
        let flatDiff = kulImg[37, 10][0]
        let wideBevelDiff = kulImg[61, 10][0]
        #expect(abs(Int(flatDiff) - 180) <= 3)
        #expect(wideBevelDiff < flatDiff - 40)
        // SpecStep4 at x=85 (3px left of step at x=88) also responds to the widened bevel vs flat specular at x=80.
        #expect(kulImg[85, 10][0] != kulImg[80, 10][0])
    }
}
