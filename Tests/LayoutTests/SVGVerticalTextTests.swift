import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG vertical writing-mode, text-orientation, and glyph-orientation-vertical")
struct SVGVerticalTextTests {
    private struct Raster {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: CGImage) {
            width = image.width
            height = image.height
            var data = [UInt8](repeating: 0, count: width * height * 4)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let context = CGContext(
                data: &data,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            bytes = data
        }

        subscript(x: Int, y: Int) -> [UInt8] {
            let offset = (y * width + x) * 4
            return Array(bytes[offset..<(offset + 4)])
        }

        func inkBounds(
            in rect: CGRect? = nil,
            predicate: ([UInt8]) -> Bool = { $0[3] > 20 }
        ) -> CGRect? {
            let x0 = max(0, Int(floor(rect?.minX ?? 0)))
            let y0 = max(0, Int(floor(rect?.minY ?? 0)))
            let x1 = min(width, Int(ceil(rect.map { Double($0.maxX) } ?? Double(width))))
            let y1 = min(height, Int(ceil(rect.map { Double($0.maxY) } ?? Double(height))))
            var minX = x1
            var maxX = -1
            var minY = y1
            var maxY = -1
            for y in y0..<y1 {
                for x in x0..<x1 where predicate(self[x, y]) {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
            guard maxX >= minX, maxY >= minY else { return nil }
            return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        }
    }

    private func textLayout(
        _ svgBody: String,
        css: String = "",
        id: String = "t",
        size: CGSize = CGSize(width: 200, height: 240)
    ) throws -> SVGTextLayout {
        let html = """
            <!doctype html>
            <html><body style='margin:0'>
            <svg width='\(Int(size.width))' height='\(Int(size.height))' viewBox='0 0 \(Int(size.width)) \(Int(size.height))'>
            \(svgBody)
            </svg>
            </body></html>
            """
        let doc = HTMLParser.parse(html)
        let engine = LayoutEngine(doc, css: css, viewport: size, images: [:], fonts: [:])
        let target = try #require(doc.elementByID(.unicode(id)))
        return try #require(engine.svgTextLayout(of: target))
    }

    private func raster(_ body: String, css: String = "", size: CGSize) throws -> Raster {
        let doc = HTMLParser.parse(
            "<svg width='\(Int(size.width))' height='\(Int(size.height))' viewBox='0 0 \(Int(size.width)) \(Int(size.height))'>\(body)</svg>"
        )
        let svg = try #require(doc.descendants.first { $0.tag == "svg" })
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: size,
                scale: 1,
                currentColor: Color(0, 0, 0, 1),
                sheet: StyleSheet(css, viewportWidth: size.width)
            )
        )
        return Raster(image)
    }

    @Test(
        "vertical writing-mode keywords (vertical-rl, vertical-lr, tb, tb-rl) advance characters vertically",
        arguments: ["vertical-rl", "vertical-lr", "tb", "tb-rl"]
    )
    func verticalInlineProgression(mode: String) throws {
        let layout = try textLayout(
            "<g writing-mode='\(mode)'><text id='t' x='50' y='20' font-size='20'>ABCD</text></g>"
        )
        #expect(layout.characters.count == 4)
        for i in 0..<4 {
            #expect(layout.characters[i].isVertical)
            #expect(abs(layout.characters[i].origin.x - 50) < 0.01)
        }
        #expect(abs(layout.characters[0].origin.y - 20) < 0.01)
        for i in 1..<4 {
            #expect(layout.characters[i].origin.y > layout.characters[i - 1].origin.y + 5)
        }

        // Rasterized ink is vertically elongated around x=50, starting near y=20.
        let img = try raster(
            "<text x='50' y='20' writing-mode='\(mode)' font-size='20' fill='black'>ABCD</text>",
            size: CGSize(width: 100, height: 140)
        )
        let bounds = try #require(img.inkBounds())
        #expect(bounds.height > bounds.width * 1.5)
        #expect(abs(bounds.midX - 50) < 8)
        #expect(bounds.minY >= 18 && bounds.minY <= 26)
    }

    @Test("text-orientation and glyph-orientation-vertical control upright vs sideways glyphs and inherit")
    func glyphOrientationAndInheritance() throws {
        // Default mixed: Latin 'A' sideways (90°), CJK '中' upright (0°), Latin 'B' sideways (90°).
        let mixed = try textLayout(
            "<text id='t' x='50' y='20' writing-mode='vertical-rl' font-size='20'>A中B</text>"
        )
        #expect(mixed.characters.count == 3)
        #expect(!mixed.characters[0].isUpright && abs(mixed.characters[0].rotation - 90) < 0.01)
        #expect(mixed.characters[1].isUpright && abs(mixed.characters[1].rotation) < 0.01)
        #expect(!mixed.characters[2].isUpright && abs(mixed.characters[2].rotation - 90) < 0.01)

        // text-orientation="upright" makes Latin upright; child <tspan text-orientation="sideways"> overrides.
        let upright = try textLayout(
            """
            <g text-orientation='upright'>
              <text id='t' x='50' y='20' writing-mode='vertical-rl' font-size='20'>A<tspan text-orientation='sideways'>B</tspan></text>
            </g>
            """
        )
        #expect(upright.characters[0].isUpright && abs(upright.characters[0].rotation) < 0.01)
        #expect(!upright.characters[1].isUpright && abs(upright.characters[1].rotation - 90) < 0.01)

        // Legacy glyph-orientation-vertical="0" forces upright; "90deg" forces sideways (even for CJK).
        let gov0 = try textLayout(
            "<text id='t' x='50' y='20' writing-mode='tb' glyph-orientation-vertical='0' font-size='20'>AB</text>"
        )
        #expect(gov0.characters[0].isUpright && abs(gov0.characters[0].rotation) < 0.01)
        #expect(gov0.characters[1].isUpright && abs(gov0.characters[1].rotation) < 0.01)

        let gov90 = try textLayout(
            "<text id='t' x='50' y='20' writing-mode='tb' glyph-orientation-vertical='90deg' font-size='20'>中A</text>"
        )
        #expect(!gov90.characters[0].isUpright && abs(gov90.characters[0].rotation - 90) < 0.01)
        #expect(!gov90.characters[1].isUpright && abs(gov90.characters[1].rotation - 90) < 0.01)

        // Explicit rotate attribute composes with vertical base rotation.
        let rotated = try textLayout(
            "<text id='t' x='50' y='20' writing-mode='vertical-rl' rotate='15' font-size='20'>A中</text>"
        )
        #expect(abs(rotated.characters[0].rotation - 105) < 0.01)
        #expect(abs(rotated.characters[1].rotation - 15) < 0.01)
    }

    @Test("vertical text-anchor aligns start, middle, and end along the Y inline axis")
    func verticalTextAnchor() throws {
        let startLayout = try textLayout(
            "<text id='t' x='50' y='100' writing-mode='vertical-rl' text-orientation='upright' text-anchor='start' font-size='20'>ABC</text>"
        )
        let middleLayout = try textLayout(
            "<text id='t' x='50' y='100' writing-mode='vertical-rl' text-orientation='upright' text-anchor='middle' font-size='20'>ABC</text>"
        )
        let endLayout = try textLayout(
            "<text id='t' x='50' y='100' writing-mode='vertical-rl' text-orientation='upright' text-anchor='end' font-size='20'>ABC</text>"
        )

        func verticalSpan(_ layout: SVGTextLayout) -> (top: Double, bottom: Double) {
            let top = layout.characters.map(\.origin.y).min() ?? 0
            let bottom = layout.characters.map { $0.origin.y + $0.advance }.max() ?? 0
            return (top, bottom)
        }

        let s = verticalSpan(startLayout)
        let m = verticalSpan(middleLayout)
        let e = verticalSpan(endLayout)
        let total = s.bottom - s.top
        #expect(total > 40)
        #expect(abs(s.top - 100) < 0.5)
        #expect(abs((m.top + m.bottom) / 2 - 100) < 0.5)
        #expect(abs(e.bottom - 100) < 0.5)
    }

    @Test("vertical textLength adjusts spacing and spacingAndGlyphs along the vertical inline axis")
    func verticalTextLength() throws {
        let spacing = try textLayout(
            "<text id='t' x='50' y='10' writing-mode='vertical-rl' text-orientation='upright' textLength='160' lengthAdjust='spacing' font-size='20'>ABC</text>"
        )
        let spacingTop = spacing.characters.first!.origin.y
        let spacingBottom = spacing.characters.last!.origin.y + spacing.characters.last!.advance
        #expect(abs((spacingBottom - spacingTop) - 160) < 0.5)
        #expect(abs(spacing.characters[0].stretch - 1.0) < 0.01)

        let glyphs = try textLayout(
            "<text id='t' x='50' y='10' writing-mode='vertical-rl' text-orientation='upright' textLength='160' lengthAdjust='spacingAndGlyphs' font-size='20'>ABC</text>"
        )
        let glyphsTop = glyphs.characters.first!.origin.y
        let glyphsBottom = glyphs.characters.last!.origin.y + glyphs.characters.last!.advance
        #expect(abs((glyphsBottom - glyphsTop) - 160) < 0.5)
        #expect(glyphs.characters[0].stretch > 1.5)
    }

    @Test("vertical text decorations paint vertical lines on line-under, line-over, and center")
    func verticalTextDecorations() throws {
        let img = try raster(
            """
            <text x='40' y='15' writing-mode='vertical-rl' text-orientation='upright' font-size='20' fill='transparent' text-decoration='underline' style='text-decoration-color: red'>III</text>
            <text x='90' y='15' writing-mode='vertical-rl' text-orientation='upright' font-size='20' fill='transparent' text-decoration='overline' style='text-decoration-color: blue'>III</text>
            <text x='140' y='15' writing-mode='vertical-rl' text-orientation='upright' font-size='20' fill='transparent' text-decoration='line-through' style='text-decoration-color: lime'>III</text>
            """,
            size: CGSize(width: 180, height: 110)
        )
        let isRed: ([UInt8]) -> Bool = { $0[0] > 200 && $0[1] < 50 && $0[2] < 50 && $0[3] > 200 }
        let isBlue: ([UInt8]) -> Bool = { $0[2] > 200 && $0[0] < 50 && $0[1] < 50 && $0[3] > 200 }
        let isLime: ([UInt8]) -> Bool = { $0[1] > 200 && $0[0] < 50 && $0[2] < 50 && $0[3] > 200 }

        let underline = try #require(img.inkBounds(predicate: isRed))
        let overline = try #require(img.inkBounds(predicate: isBlue))
        let strike = try #require(img.inkBounds(predicate: isLime))

        // All three decorations are vertical bars (much taller than wide).
        #expect(underline.height > 40 && underline.width <= 4)
        #expect(overline.height > 40 && overline.width <= 4)
        #expect(strike.height > 40 && strike.width <= 4)

        // In vertical-rl: underline sits to the left of x=40, overline to the right of x=90, strike centered on x=140.
        #expect(underline.midX < 35)
        #expect(overline.midX > 95)
        #expect(abs(strike.midX - 140) <= 2)
    }
}
