import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("inline SVG rasterization")
struct SVGImageTests {
    @Test func sharedPathDataParserPreservesCurrentPointAcrossClosedSubpaths() {
        let path = svgPathData("M2 3h5v4z l4 0")
        #expect(path?.currentPoint == CGPoint(x: 6, y: 3))
        #expect(svgPathData("M1 2H5V7L8")?.currentPoint == CGPoint(x: 5, y: 7))
        #expect(svgPathData("M1 8A4 4 0 0110 8")?.currentPoint == CGPoint(x: 10, y: 8))
        #expect(svgPathData("L2 3") == nil)
    }

    @Test func preservesTopLeftViewBoxGeometry() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewBox": "0 0 20 10"])
        svg.append(
            Node(
                tag: "rect",
                namespace: .svg,
                attributes: ["x": "0", "y": "0", "width": "10", "height": "10", "fill": "#f00"]
            )
        )
        svg.append(
            Node(
                tag: "rect",
                namespace: .svg,
                attributes: ["x": "10", "y": "0", "width": "10", "height": "5", "fill": "#00f"]
            )
        )
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: CGSize(width: 40, height: 20),
                currentColor: Color(0, 0, 0, 1),
                sheet: sheet
            )
        )
        #expect(pixel(image, 2, 2) == [255, 0, 0, 255])
        #expect(pixel(image, 30, 2) == [0, 0, 255, 255])
        #expect(pixel(image, 30, 15) == [0, 0, 0, 0])
    }

    @Test func resolvesCurrentColorAndPresentationWithAuthorStyles() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewBox": "0 0 10 10"])
        let group = Node(tag: "g", namespace: .svg, attributes: ["color": "#ff0000"])
        group.append(
            Node(
                tag: "circle",
                namespace: .svg,
                attributes: [
                    "class": "dot", "cx": "5", "cy": "5", "r": "4", "stroke": "#00ff00", "stroke-width": "2",
                ]
            )
        )
        svg.append(group)
        let styles = StyleSheet(".dot { fill: currentColor }", viewportWidth: 30)
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: CGSize(width: 30, height: 30),
                currentColor: Color(0, 0, 1, 1),
                sheet: styles
            )
        )
        #expect(pixel(image, 15, 15) == [255, 0, 0, 255])
        #expect(pixel(image, 3, 15) == [0, 255, 0, 255])
    }

    @Test func supportsPathCommandsTransformsAndArcs() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewBox": "0 0 24 24"])
        svg.append(
            Node(
                tag: "path",
                namespace: .svg,
                attributes: [
                    "transform": "translate(1 1) scale(.9)",
                    "d": "M 2 2 22 2 22 22 2 22 z M 6 12 Q 12 2 18 12 T 18 20 A 4 4 0 0 1 6 20 Z",
                    "fill": "#123456", "fill-rule": "evenodd",
                ]
            )
        )
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: CGSize(width: 48, height: 48),
                currentColor: Color(0, 0, 0, 1),
                sheet: sheet
            )
        )
        #expect(pixel(image, 8, 8) == [18, 52, 86, 255])
        #expect(pixel(image, 24, 24)[3] == 0)
        #expect(pixel(image, 42, 42)[3] == 0)
    }

    @Test(arguments: [1.0, 2.0])
    func transformListsMapSlopedEdgesIntoTheViewBox(scale: Double) throws {
        func raster(_ path: String, transform: String = "") throws -> Data {
            let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewBox": "4 2 16 20"])
            svg.append(Node(tag: "path", namespace: .svg, attributes: ["d": path, "transform": transform]))
            let image = try #require(
                SVGImage.rasterize(
                    svg,
                    size: CGSize(width: 16, height: 20.5),
                    scale: scale,
                    currentColor: Color(0, 0, 0, 1),
                    sheet: sheet
                )
            )
            return try #require(image.dataProvider?.data) as Data
        }

        let triangle = "M2 2L24 9L4 22Z"
        // Project vertices before clipping. A quarter turn about (12, 10)
        // maps (x, y) to (22 - y, x - 2) before scaling and translation.
        #expect(
            try raster(triangle, transform: "translate(4 6) scale(.75)")
                == raster("M5.5 7.5L22 12.75L7 22.5Z")
        )
        #expect(
            try raster(triangle, transform: "translate(4 2), scale(.75) rotate(90 12 10)")
                == raster("M19 2L13.75 18.5L4 3.5Z")
        )
    }

    @Test func composesGroupOpacityOnceAndAcceptsAdjacentArcFlags() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewBox": "0 0 20 10"])
        let group = Node(tag: "g", namespace: .svg, attributes: ["opacity": "0.5"])
        group.append(
            Node(
                tag: "path",
                namespace: .svg,
                attributes: [
                    "d": "M1 8 A4 4 0 0110 8 L1 8 Z", "fill": "#ff0000",
                ]
            )
        )
        svg.append(group)
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: CGSize(width: 40, height: 20),
                currentColor: Color(0, 0, 0, 1),
                sheet: sheet
            )
        )
        #expect(pixel(image, 4, 15) == [128, 0, 0, 128])
    }

    @Test func compositesOverlappingShapesBeforeApplyingGroupOpacity() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewBox": "0 0 2 2"])
        let group = Node(tag: "g", namespace: .svg, attributes: ["opacity": "0.5"])
        group.append(
            Node(tag: "rect", namespace: .svg, attributes: ["width": "2", "height": "2", "fill": "#f00"])
        )
        group.append(
            Node(
                tag: "rect",
                namespace: .svg,
                attributes: ["x": "1", "width": "1", "height": "2", "fill": "#00f"]
            )
        )
        svg.append(group)
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: CGSize(width: 20, height: 20),
                currentColor: Color(0, 0, 0, 1),
                sheet: sheet
            )
        )

        #expect(pixel(image, 5, 10) == [128, 0, 0, 128])
        #expect(pixel(image, 15, 10) == [0, 0, 128, 128])
    }

    @Test func preservesWideImagesAndLongPaths() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["width": "8000", "height": "2"])
        let natural = SVGNaturalSize(svg, lengths: CSSLength(fontSize: 16, viewport: .zero))
        #expect(natural.size == CGSize(width: 8000, height: 2))
        let path = String(repeating: "M 0 0 ", count: 9_000) + "M0 0H2V2H0Z"
        let transform = String(repeating: "translate(1) ", count: 70)
        svg.append(Node(tag: "path", namespace: .svg, attributes: ["d": path, "transform": transform]))
        let image = try #require(SVGImage.rasterizeStandalone(svg, size: CGSize(width: 8000, height: 2)))
        #expect(pixel(image, 71, 1) == [0, 0, 0, 255])
        #expect(
            SVGImage.rasterizeStandalone(svg, size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 2))
                == nil
        )
    }

    private var sheet: StyleSheet { StyleSheet("", viewportWidth: 100) }

    private func engine(_ document: Node) -> LayoutEngine {
        LayoutEngine(
            document,
            css: "",
            viewport: CGSize(width: 200, height: 200),
            images: [:],
            fonts: [:]
        )
    }

    @Test func deeplyNestedTextKeepsEveryCharacter() throws {
        let depth = 3_000
        let document = HTMLParser.parse(
            "<svg><text>a" + String(repeating: "<tspan>", count: depth) + "b"
                + String(repeating: "</tspan>", count: depth) + "c</text></svg>"
        )
        let text = try #require(document.descendants.first { $0.tag == "text" })
        let innermost = try #require(document.descendants.last { $0.tag == "tspan" })
        let content = SVGTextContent(text)
        #expect(content.units == Array("abc".utf16))
        #expect(content.range(of: innermost) == 1..<2)
        let layout = try #require(engine(document).svgTextLayout(of: text))
        #expect(layout.content.units == content.units)
        #expect(layout.characters(of: innermost).first?.start == layout.characters[0].end)
    }

    @Test func deeplyNestedViewportsResolveLengthsAndOffsets() throws {
        let depth = 1_000
        let document = HTMLParser.parse(
            "<svg width='100' height='40'>" + String(repeating: "<svg x='1'>", count: depth)
                + "<g font-size='5px'><svg y='2' width='4em'><rect width='50%' height='25%'/></svg></g>"
        )
        let rect = try #require(document.descendants.first { $0.tag == "rect" })
        let engine = engine(document)
        let toOutermost = engine.svgTransform(of: rect, toOutermost: true)
        #expect(toOutermost == CGAffineTransform(translationX: Double(depth), y: 2))
        #expect(
            engine.svgTransform(of: rect, toOutermost: false) == CGAffineTransform(translationX: 0, y: 2)
        )
        #expect(engine.svgBoundingBox(of: rect) == CGRect(x: 0, y: 0, width: 10, height: 10))
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        let bytes = image.dataProvider!.data! as Data
        let start = y * image.bytesPerRow + x * 4
        return Array(bytes[start..<(start + 4)])
    }
}
