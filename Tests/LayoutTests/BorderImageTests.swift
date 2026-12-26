import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS border-image 9-slice painting")
struct BorderImageTests {
    @Test("Parses border-image-slice, width, outset, and repeat longhands")
    func parsesBorderImageLonghands() throws {
        let slice = try #require(BorderImageSlice.parse("10 20% fill"))
        #expect(slice.top == .number(10))
        #expect(slice.right == .percentage(0.2))
        #expect(slice.bottom == .number(10))
        #expect(slice.left == .percentage(0.2))
        #expect(slice.fill)

        let sliceLeadingFill = try #require(BorderImageSlice.parse("fill 12"))
        #expect(sliceLeadingFill.fill)
        #expect(sliceLeadingFill.left == .number(12))
        #expect(BorderImageSlice.parse("-5") == nil)
        #expect(BorderImageSlice.parse("fill fill 10") == nil)
        #expect(BorderImageSlice.parse("10 fill 20") == nil)
        #expect(BorderImageWidth.parse("-10px") == nil)
        #expect(BorderImageOutset.parse("-10px") == nil)

        let width = try #require(BorderImageWidth.parse("10px 2 auto"))
        let resolved = width.resolve(
            in: CGSize(width: 100, height: 100),
            borderWidths: (10, 10, 10, 10),
            slices: (12, 12, 12, 12),
            resolveLength: { raw, _ in raw == "10px" ? 10 : nil }
        )
        #expect(resolved.top == 10)
        #expect(resolved.right == 20)
        #expect(resolved.bottom == 12)
        #expect(resolved.left == 20)

        // Proportional clamping when opposing widths exceed area dimensions (CSS Backgrounds 3 §6.4).
        let clamped = BorderImageWidth.parse("60px 80px")!.resolve(
            in: CGSize(width: 80, height: 100),
            borderWidths: (10, 10, 10, 10),
            slices: (10, 10, 10, 10),
            resolveLength: { raw, _ in raw == "60px" ? 60 : (raw == "80px" ? 80 : nil) }
        )
        // fx = 80 / 160 = 0.5, fy = 100 / 120 = 0.833 -> factor = 0.5.
        #expect(clamped.top == 30)
        #expect(clamped.right == 40)
        #expect(clamped.bottom == 30)
        #expect(clamped.left == 40)

        let outset = try #require(BorderImageOutset.parse("5px 2"))
        let resolvedOutset = outset.resolve(borderWidths: (10, 10, 10, 10)) { $0 == "5px" ? 5 : nil }
        #expect(resolvedOutset.top == 5)
        #expect(resolvedOutset.right == 20)
        #expect(BorderImageOutset.parse("10%") == nil)

        let rep = try #require(BorderImageRepeat.parse("round space"))
        #expect(rep.horizontal == .round)
        #expect(rep.vertical == .space)
        #expect(BorderImageRepeat.parse("invalid") == nil)
    }

    @Test("9-slice raster border-image paints corners, edges, fill, outset, and repeat modes")
    func paintsRasterNineSliceBorderImage() throws {
        // 30x30 synthetic RGBA image: solid opaque red.
        let imageSize = 30
        var pixels = Data(count: imageSize * imageSize * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            pixels[index] = 255
            pixels[index + 3] = 255
        }
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let cgImage = try #require(
            CGImage(
                width: imageSize,
                height: imageSize,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: imageSize * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let url = "https://example.test/frame.png"

        func render(_ extraCSS: String) -> DisplayList {
            let document = HTMLParser.parse("<!DOCTYPE html><body><div id='box'></div></body>")
            let css = """
                body { margin: 0; position: relative; }
                #box {
                  position: absolute;
                  left: 20px;
                  top: 20px;
                  width: 60px;
                  height: 40px;
                  border: 10px solid blue;
                  border-image-source: url(\(url));
                  border-image-slice: 10;
                  \(extraCSS)
                }
                """
            return LayoutEngine.render(
                document,
                css: css,
                viewport: CGSize(width: 200, height: 200),
                images: [url: cgImage]
            ).displayList
        }

        // Without fill: 4 corners + 4 edges = 8 image draws, no center fill.
        let noFill = render("")
        let noFillImages = noFill.commands.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }
        #expect(noFillImages.count == 8)
        // Border box is (20, 20, 80, 60); top-left corner is (20, 20, 10, 10).
        #expect(noFillImages.contains(CGRect(x: 20, y: 20, width: 10, height: 10)))

        // With fill: adds center slice (30, 30, 60, 40).
        let withFill = render("border-image-slice: 10 fill;")
        let fillImages = withFill.commands.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }
        #expect(fillImages.count == 9)
        #expect(fillImages.contains(CGRect(x: 30, y: 30, width: 60, height: 40)))

        // With outset: expands border-image area outward from (20, 20, 80, 60) by 5px.
        let withOutset = render("border-image-outset: 5px;")
        let outsetImages = withOutset.commands.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }
        #expect(outsetImages.contains(CGRect(x: 15, y: 15, width: 10, height: 10)))

        // Default border-image-slice: 100% still emits all 4 corners (not just top-left).
        let defaultSlice = render("border-image-slice: 100%;")
        let defaultCornerImages = defaultSlice.commands.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }
        #expect(defaultCornerImages.count == 4)

        // Repeat modes emit `.tile` commands for the 4 edges.
        for mode in ["repeat", "round", "space"] {
            let tiled = render("border-image-repeat: \(mode);")
            let tileCount = tiled.commands.filter {
                if case .tile = $0 { return true }
                return false
            }.count
            #expect(tileCount == 4, "Expected 4 tiled edges for border-image-repeat: \(mode)")
        }
    }

    @Test("Gradient border-image slices cleanly and missing/none sources fall back to solid border")
    func gradientBorderImageAndFallback() throws {
        let document = HTMLParser.parse("<!DOCTYPE html><body><div id='box'></div></body>")
        let gradientResult = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; }
                #box {
                  width: 60px;
                  height: 40px;
                  border: 10px solid blue;
                  border-image-source: linear-gradient(to right, red, green);
                  border-image-slice: 10;
                }
                """,
            viewport: CGSize(width: 200, height: 200)
        )
        let groupCount = gradientResult.displayList.commands.filter {
            if case .group = $0 { return true }
            return false
        }.count
        #expect(groupCount == 8)

        // Missing URL falls back to normal blue border (no border-image groups/images).
        let fallbackResult = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; }
                #box {
                  width: 60px;
                  height: 40px;
                  border: 10px solid rgb(0, 0, 255);
                  border-image-source: url(https://example.test/missing.png);
                }
                """,
            viewport: CGSize(width: 200, height: 200)
        )
        let hasBlueStroke = fallbackResult.displayList.commands.contains {
            if case .stroke(_, let color, _, _) = $0 { return color == Color(0, 0, 1, 1) }
            return false
        }
        #expect(hasBlueStroke)
    }
}
