import CSS
import CoreGraphics
import DOM
import Graphics
import HTML
import Testing

@testable import Layout

struct SVGTextEmphasisTests {
    private func marks(_ content: String, _ style: String, position: String = "x='60' y='65'") throws
        -> CGRect
    {
        let doc = HTMLParser.parse(
            """
            <svg width="180" height="150"><text \(position) style="font:28px Menlo; text-emphasis-color:red; \(style)">\(content)</text></svg>
            """
        )
        let svg = try #require(doc.descendants.first { $0.tag == "svg" })
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: CGSize(width: 180, height: 150),
                scale: 1,
                currentColor: Color(0, 0, 0, 1),
                sheet: StyleSheet("", viewportWidth: 180)
            )
        )
        let context = try #require(
            CGContext(
                data: nil,
                width: 180,
                height: 150,
                bitsPerComponent: 8,
                bytesPerRow: 720,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.draw(image, in: CGRect(x: 0, y: 0, width: 180, height: 150))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var rect = CGRect.null
        for i in 0..<(180 * 150) where bytes[4 * i] > 50 && bytes[4 * i + 1] == 0 && bytes[4 * i + 2] == 0 {
            rect = rect.union(CGRect(x: i % 180, y: i / 180, width: 1, height: 1))
        }
        return rect
    }

    @Test func namedAndCustomMarks() throws {
        for shape in ["dot", "circle", "double-circle", "triangle", "sesame"] {
            for fill in ["filled", "open"] {
                let ink = try marks("A", "text-emphasis-style:\(fill) \(shape)")
                #expect(!ink.isNull && ink.maxY < 65, "\(fill) \(shape)")
            }
        }
        let custom = try marks(
            "<tspan style='text-emphasis-position:under'>B</tspan>",
            "text-emphasis-style:'*'"
        )
        #expect(!custom.isNull && custom.minY > 65)
        #expect(try marks("A", "text-emphasis-style:none").isNull)
    }

    @Test func skipCategories() throws {
        for (value, token) in [("!", "punctuation"), ("+", "symbols"), ("a", "narrow")] {
            let style = "text-emphasis-style:circle;text-emphasis-skip:"
            #expect(try marks(value, style + token).isNull)
            #expect(try !marks(value, style + "none").isNull)
        }
        let spaces = "text-emphasis-style:circle;text-emphasis-skip:"
        #expect(
            try marks(
                "<tspan style='text-emphasis-style:none'>A</tspan> <tspan style='text-emphasis-style:none'>B</tspan>",
                spaces + "spaces"
            ).isNull
        )
        #expect(try !marks("中", spaces + "narrow").isNull)
    }

    @Test func verticalSidesAndRotatedPath() throws {
        let style =
            "writing-mode:vertical-rl;text-orientation:upright;text-emphasis-style:dot;text-emphasis-position:over "
        let left = try marks("A", style + "left")
        let right = try marks("A", style + "right")
        #expect(!left.isNull && left.maxX < 60)
        #expect(!right.isNull && right.minX > 60)
        let path = try marks(
            "<textPath path='M60 15 V125'>A</textPath>",
            "text-emphasis-style:circle",
            position: ""
        )
        #expect(!path.isNull && path.minX > 60 && path.maxY < 60)
    }
}
