import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import Testing

@testable import Layout

@Suite("inline SVG rasterization")
struct SVGImageTests {
    @Test func preservesTopLeftViewBoxGeometry() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewbox": "0 0 20 10"])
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
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewbox": "0 0 10 10"])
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
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewbox": "0 0 24 24"])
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

    @Test func composesGroupOpacityOnceAndAcceptsAdjacentArcFlags() throws {
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewbox": "0 0 20 10"])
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
        let svg = Node(tag: "svg", namespace: .svg, attributes: ["viewbox": "0 0 2 2"])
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

    @Test func reportsIntrinsicSizeAndRejectsHostileInput() {
        let svg = Node(
            tag: "svg",
            namespace: .svg,
            attributes: ["width": "16", "height": "8", "viewbox": "0 0 100 100"]
        )
        #expect(SVGImage.intrinsicSize(svg) == CGSize(width: 16, height: 8))
        let malformed = Node(tag: "svg", namespace: .svg, attributes: ["viewbox": "0 0 10 10"])
        malformed.append(
            Node(tag: "path", namespace: .svg, attributes: ["d": String(repeating: "M 0 0 ", count: 9_000)])
        )
        #expect(
            SVGImage.rasterize(
                malformed,
                size: CGSize(width: 20, height: 20),
                currentColor: Color(0, 0, 0, 1),
                sheet: sheet
            )
                != nil
        )
        #expect(
            SVGImage.rasterize(
                svg,
                size: CGSize(width: 8_000, height: 2),
                currentColor: Color(0, 0, 0, 1),
                sheet: sheet
            )
                == nil
        )
    }

    private var sheet: StyleSheet { StyleSheet("", viewportWidth: 100) }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        let bytes = image.dataProvider!.data! as Data
        let start = y * image.bytesPerRow + x * 4
        return Array(bytes[start..<(start + 4)])
    }
}
