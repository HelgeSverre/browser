import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG <text> text-decoration-skip-ink and text-underline-position")
struct SVGTextDecorationSkipInkTests {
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

        func countPixels(in rect: CGRect? = nil, matching predicate: ([UInt8]) -> Bool) -> Int {
            let x0 = max(0, Int(floor(rect?.minX ?? 0)))
            let y0 = max(0, Int(floor(rect?.minY ?? 0)))
            let x1 = min(width, Int(ceil(rect.map { Double($0.maxX) } ?? Double(width))))
            let y1 = min(height, Int(ceil(rect.map { Double($0.maxY) } ?? Double(height))))
            var count = 0
            for y in y0..<y1 {
                for x in x0..<x1 where predicate(self[x, y]) {
                    count += 1
                }
            }
            return count
        }

        func inkBounds(
            in rect: CGRect? = nil,
            matching predicate: ([UInt8]) -> Bool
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

    private let isRed: ([UInt8]) -> Bool = { $0[0] > 180 && $0[1] < 60 && $0[2] < 60 && $0[3] > 180 }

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
        "text-decoration-skip-ink: auto interrupts underline around descenders while none draws continuously"
    )
    func horizontalSkipInkAutoVsNone() throws {
        // Use transparent glyph fill so only red decoration pixels are rasterized;
        // 'g', 'p', 'q', 'y' have descenders crossing the underline band.
        let size = CGSize(width: 240, height: 100)
        let autoImg = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='44' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 3px; text-decoration-skip-ink: auto'>agpqya</text>
            """,
            size: size
        )
        let noneImg = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='44' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 3px; text-decoration-skip-ink: none'>agpqya</text>
            """,
            size: size
        )
        let autoCount = autoImg.countPixels(matching: isRed)
        let noneCount = noneImg.countPixels(matching: isRed)
        // Both draw visible underline segments, and `auto` removes a substantial number of pixels around descenders.
        #expect(autoCount > 30)
        #expect(noneCount > autoCount + 40)

        // Verify the continuous line in `none` spans without internal horizontal gaps, while `auto` has gaps.
        let noneBounds = try #require(noneImg.inkBounds(matching: isRed))
        let midY = Int(noneBounds.midY)
        var autoEmptyColumns = 0
        var noneEmptyColumns = 0
        for x in Int(noneBounds.minX + 2)..<Int(noneBounds.maxX - 2) {
            if !isRed(autoImg[x, midY]) { autoEmptyColumns += 1 }
            if !isRed(noneImg[x, midY]) { noneEmptyColumns += 1 }
        }
        #expect(noneEmptyColumns == 0)
        #expect(autoEmptyColumns >= 15)
    }

    @Test("text-decoration-skip-ink: all suppresses underline and overline, never line-through")
    func skipInkAllSuppressesUnderlineOverlineNotStrike() throws {
        let size = CGSize(width: 200, height: 100)
        let underlineAll = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='36' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-skip-ink: all'>Hello</text>
            """,
            size: size
        )
        let overlineAll = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='36' fill='transparent'
                  style='text-decoration: overline; text-decoration-color: rgb(255,0,0); text-decoration-skip-ink: all'>Hello</text>
            """,
            size: size
        )
        let strikeAll = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='36' fill='transparent'
                  style='text-decoration: line-through; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 3px; text-decoration-skip-ink: all'>Hello</text>
            """,
            size: size
        )
        #expect(underlineAll.countPixels(matching: isRed) == 0)
        #expect(overlineAll.countPixels(matching: isRed) == 0)
        #expect(strikeAll.countPixels(matching: isRed) > 60)
    }

    @Test("horizontal text-underline-position: under and from-font compose with text-underline-offset")
    func horizontalUnderlinePositionAndOffset() throws {
        let size = CGSize(width: 200, height: 120)
        let fromFont = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='40' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 2px; text-decoration-skip-ink: none; text-underline-position: from-font'>HHHH</text>
            """,
            size: size
        )
        let under = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='40' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 2px; text-decoration-skip-ink: none; text-underline-position: under'>HHHH</text>
            """,
            size: size
        )
        let underPlusOffset = try raster(
            """
            <text x='15' y='60' font-family='Helvetica' font-size='40' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 2px; text-decoration-skip-ink: none; text-underline-position: under; text-underline-offset: 8px'>HHHH</text>
            """,
            size: size
        )
        let fromFontBounds = try #require(fromFont.inkBounds(matching: isRed))
        let underBounds = try #require(under.inkBounds(matching: isRed))
        let offsetBounds = try #require(underPlusOffset.inkBounds(matching: isRed))
        // `under` sits below `from-font` (past descenders), and `text-underline-offset: 8px` pushes it ~8px further down.
        #expect(underBounds.minY > fromFontBounds.minY)
        #expect(abs((offsetBounds.minY - underBounds.minY) - 8) <= 1.5)
    }

    @Test("vertical text honors text-underline-position left/right, text-underline-offset, and skip-ink auto")
    func verticalUnderlinePositionOffsetAndSkipInk() throws {
        let size = CGSize(width: 140, height: 180)
        // In vertical-rl, text-underline-position: left places underline left of x=70; right places it right of x=70.
        let leftImg = try raster(
            """
            <text x='70' y='15' writing-mode='vertical-rl' text-orientation='upright' font-family='Helvetica' font-size='24' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 2px; text-decoration-skip-ink: none; text-underline-position: left'>HHH</text>
            """,
            size: size
        )
        let rightImg = try raster(
            """
            <text x='70' y='15' writing-mode='vertical-rl' text-orientation='upright' font-family='Helvetica' font-size='24' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 2px; text-decoration-skip-ink: none; text-underline-position: right'>HHH</text>
            """,
            size: size
        )
        let rightOffsetImg = try raster(
            """
            <text x='70' y='15' writing-mode='vertical-rl' text-orientation='upright' font-family='Helvetica' font-size='24' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 2px; text-decoration-skip-ink: none; text-underline-position: right; text-underline-offset: 10px'>HHH</text>
            """,
            size: size
        )
        let leftBounds = try #require(leftImg.inkBounds(matching: isRed))
        let rightBounds = try #require(rightImg.inkBounds(matching: isRed))
        let rightOffsetBounds = try #require(rightOffsetImg.inkBounds(matching: isRed))
        #expect(leftBounds.midX < 62)
        #expect(rightBounds.midX > 78)
        #expect(abs((rightOffsetBounds.minX - rightBounds.minX) - 10) <= 1.5)

        // Vertical skip-ink: shift underline inward over the glyphs with negative text-underline-offset
        // so it intersects glyph ink; `auto` must carve gaps while `none` draws continuously.
        let vertAuto = try raster(
            """
            <text x='70' y='15' writing-mode='vertical-rl' text-orientation='upright' font-family='Helvetica' font-size='32' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 3px; text-decoration-skip-ink: auto; text-underline-position: right; text-underline-offset: -18px'>H H</text>
            """,
            size: size
        )
        let vertNone = try raster(
            """
            <text x='70' y='15' writing-mode='vertical-rl' text-orientation='upright' font-family='Helvetica' font-size='32' fill='transparent'
                  style='text-decoration: underline; text-decoration-color: rgb(255,0,0); text-decoration-thickness: 3px; text-decoration-skip-ink: none; text-underline-position: right; text-underline-offset: -18px'>H H</text>
            """,
            size: size
        )
        let vertAutoCount = vertAuto.countPixels(matching: isRed)
        let vertNoneCount = vertNone.countPixels(matching: isRed)
        #expect(vertAutoCount > 10)
        #expect(vertNoneCount > vertAutoCount + 30)
    }
}
