import CoreGraphics
import Foundation
import Graphics
import HTML
import ImageIO
import Layout
import Metal
import Rendering
import Testing
import UniformTypeIdentifiers

@Suite("HTML filter/backdrop-filter url(#id) <feImage> and FillPaint/StrokePaint")
struct HTMLSVGFilterFeImageTests {
    private func render(
        _ html: String,
        css: String,
        size: CGSize,
        images: [String: CGImage] = [:],
        scale: Double = 1,
        metal: Bool = false
    ) throws -> CGImage {
        let document = HTMLParser.parse(html)
        let list = LayoutEngine.render(
            document,
            css: css,
            viewport: size,
            images: images,
            scale: scale
        ).displayList
        if metal {
            return try MetalRenderer().render(list, scale: scale)
        }
        return try SoftwareRenderer.render(list, scale: scale)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let offset = (y * width + x) * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    private func matches(_ actual: [UInt8], _ expected: [UInt8], tolerance: Int = 6) -> Bool {
        zip(actual, expected).allSatisfy { abs(Int($0) - Int($1)) <= tolerance }
    }

    private func makeSplitImage(width: Int, height: Int, left: [UInt8], right: [UInt8]) throws -> CGImage {
        var bytes = Data(capacity: width * height * 4)
        for _ in 0..<height {
            for x in 0..<width {
                bytes.append(contentsOf: x < width / 2 ? left : right)
            }
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let info = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        return try #require(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: info,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
    }

    private func pngDataURL(for image: CGImage) throws -> String {
        let data = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return "data:image/png;base64,\((data as Data).base64EncodedString())"
    }

    @Test("HTML filter: url(#id) evaluates loaded <feImage> with preserveAspectRatio meet, slice, and none")
    func htmlFilterFeImageLoadedAndPreserveAspectRatio() throws {
        // 40x20 landscape image (aspect 2:1): left half red, right half blue.
        let landscape = try makeSplitImage(
            width: 40,
            height: 20,
            left: [255, 0, 0, 255],
            right: [0, 0, 255, 255]
        )
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="f-meet" x="0%" y="0%" width="100%" height="100%">
                  <feImage href="split.png" preserveAspectRatio="xMidYMid meet"/>
                </filter>
                <filter id="f-slice" x="0%" y="0%" width="100%" height="100%">
                  <feImage href="split.png" preserveAspectRatio="xMidYMid slice"/>
                </filter>
                <filter id="f-none" x="0%" y="0%" width="100%" height="100%">
                  <feImage href="split.png" preserveAspectRatio="none"/>
                </filter>
              </defs>
            </svg>
            <div class="box meet"></div>
            <div class="box slice"></div>
            <div class="box none"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            .box { position: absolute; top: 10px; width: 40px; height: 40px; background: yellow; }
            .meet { left: 10px; filter: url(#f-meet); }
            .slice { left: 60px; filter: url(#f-slice); }
            .none { left: 110px; filter: url(#f-none); }
            """
        let size = CGSize(width: 160, height: 60)

        for useMetal in (MTLCreateSystemDefaultDevice() != nil ? [false, true] : [false]) {
            let img = try render(
                html,
                css: css,
                size: size,
                images: ["split.png": landscape],
                metal: useMetal
            )
            // meet: 40x20 centered vertically inside 40x40 -> y=[20..40] has red/blue, y=[10..20) & [40..50) are transparent -> white bg.
            #expect(matches(pixel(img, x: 20, y: 30), [255, 0, 0, 255]))
            #expect(matches(pixel(img, x: 40, y: 30), [0, 0, 255, 255]))
            #expect(matches(pixel(img, x: 30, y: 13), [255, 255, 255, 255]))
            #expect(matches(pixel(img, x: 30, y: 47), [255, 255, 255, 255]))

            // slice: 40x20 scaled to 80x40 centered -> fills full 40x40 vertically (no letterbox bars), red on left, blue on right.
            #expect(matches(pixel(img, x: 70, y: 13), [255, 0, 0, 255]))
            #expect(matches(pixel(img, x: 90, y: 47), [0, 0, 255, 255]))

            // none: stretched to fill full 40x40 -> red on left, blue on right at top and bottom.
            #expect(matches(pixel(img, x: 120, y: 13), [255, 0, 0, 255]))
            #expect(matches(pixel(img, x: 140, y: 47), [0, 0, 255, 255]))
        }
    }

    @Test("HTML filter: url(#id) decodes inline data: PNG <feImage> and composites with SourceGraphic")
    func htmlFilterFeImageDataURL() throws {
        let greenTile = try makeSplitImage(
            width: 8,
            height: 8,
            left: [0, 200, 0, 255],
            right: [0, 200, 0, 255]
        )
        let dataURL = try pngDataURL(for: greenTile)
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="f-data" x="0%" y="0%" width="100%" height="100%">
                  <feImage href="\(dataURL)" preserveAspectRatio="none" result="img"/>
                  <feComposite in="img" in2="SourceGraphic" operator="in"/>
                </filter>
              </defs>
            </svg>
            <div class="target"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            .target { position: absolute; left: 10px; top: 10px; width: 30px; height: 30px;
                      background: red; filter: url(#f-data); }
            """
        for useMetal in (MTLCreateSystemDefaultDevice() != nil ? [false, true] : [false]) {
            let img = try render(html, css: css, size: CGSize(width: 60, height: 60), metal: useMetal)
            #expect(matches(pixel(img, x: 25, y: 25), [0, 200, 0, 255]))
            #expect(matches(pixel(img, x: 4, y: 4), [255, 255, 255, 255]))
        }
    }

    @Test("HTML filter: url(#id) resolves FillPaint and StrokePaint from element fill/stroke styles")
    func htmlFilterFillPaintAndStrokePaint() throws {
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="f-fill" x="0%" y="0%" width="100%" height="100%">
                  <feComposite in="FillPaint" in2="SourceAlpha" operator="in"/>
                </filter>
                <filter id="f-stroke" x="0%" y="0%" width="100%" height="100%">
                  <feComposite in="StrokePaint" in2="SourceAlpha" operator="in"/>
                </filter>
                <filter id="f-default-fill" x="0%" y="0%" width="100%" height="100%">
                  <feComposite in="FillPaint" in2="SourceAlpha" operator="in"/>
                </filter>
              </defs>
            </svg>
            <div class="a"></div>
            <div class="b"></div>
            <div class="c"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; top: 10px; width: 30px; height: 30px; background: yellow; }
            .a { left: 10px; fill: rgb(255, 0, 0); filter: url(#f-fill); }
            .b { left: 50px; stroke: rgb(0, 0, 255); filter: url(#f-stroke); }
            .c { left: 90px; filter: url(#f-default-fill); }
            """
        let size = CGSize(width: 130, height: 50)

        for useMetal in (MTLCreateSystemDefaultDevice() != nil ? [false, true] : [false]) {
            let img = try render(html, css: css, size: size, metal: useMetal)
            // .a uses FillPaint = red.
            #expect(matches(pixel(img, x: 25, y: 25), [255, 0, 0, 255]))
            // .b uses StrokePaint = blue.
            #expect(matches(pixel(img, x: 65, y: 25), [0, 0, 255, 255]))
            // .c omits fill on an HTML element -> transparent black FillPaint reveals white page background.
            #expect(matches(pixel(img, x: 105, y: 25), [255, 255, 255, 255]))
        }
    }

    @Test("HTML backdrop-filter: url(#id) evaluates loaded <feImage> and FillPaint over backdrop")
    func htmlBackdropFilterFeImageAndFillPaint() throws {
        let blueTile = try makeSplitImage(
            width: 10,
            height: 10,
            left: [0, 0, 255, 255],
            right: [0, 0, 255, 255]
        )
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="bf-img" x="0%" y="0%" width="100%" height="100%">
                  <feImage href="blue.png" preserveAspectRatio="none"/>
                </filter>
                <filter id="bf-fill" x="0%" y="0%" width="100%" height="100%">
                  <feComposite in="FillPaint" in2="SourceAlpha" operator="in"/>
                </filter>
              </defs>
            </svg>
            <div class="bg"></div>
            <div class="glass-img"></div>
            <div class="glass-fill"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            .bg { position: absolute; left: 0; top: 0; width: 120px; height: 60px; background: rgb(255, 0, 0); }
            .glass-img {
              position: absolute; left: 10px; top: 10px; width: 40px; height: 40px;
              backdrop-filter: url(#bf-img);
            }
            .glass-fill {
              position: absolute; left: 70px; top: 10px; width: 40px; height: 40px;
              fill: rgb(0, 128, 0);
              backdrop-filter: url(#bf-fill);
            }
            """
        let size = CGSize(width: 120, height: 60)
        let img = try render(
            html,
            css: css,
            size: size,
            images: ["blue.png": blueTile],
            metal: false
        )
        // Behind glass-img replaced by blue <feImage>; outside remains red backdrop.
        #expect(matches(pixel(img, x: 30, y: 30), [0, 0, 255, 255]))
        #expect(matches(pixel(img, x: 4, y: 30), [255, 0, 0, 255]))
        // Behind glass-fill tinted to FillPaint green; outside remains red backdrop.
        #expect(matches(pixel(img, x: 90, y: 30), [0, 128, 0, 255]))
        #expect(matches(pixel(img, x: 60, y: 30), [255, 0, 0, 255]))
    }
}
