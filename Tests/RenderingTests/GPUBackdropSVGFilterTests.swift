import CoreGraphics
import Foundation
import Graphics
import HTML
import Layout
import Metal
import Rendering
import Testing

@Suite("Metal GPUCompositor backdrop-filter SVG filter graphs and mixed chains")
struct GPUBackdropSVGFilterTests {
    private func render(
        _ html: String,
        css: String,
        size: CGSize,
        images: [String: CGImage] = [:],
        scale: Double = 1,
        metal: Bool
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

    private func pixels(of image: CGImage) -> [UInt8] {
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
        return bytes
    }

    private func pixel(_ bytes: [UInt8], width: Int, x: Int, y: Int) -> [UInt8] {
        let offset = (y * width + x) * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    private func matches(_ actual: [UInt8], _ expected: [UInt8], tolerance: Int = 4) -> Bool {
        zip(actual, expected).allSatisfy { abs(Int($0) - Int($1)) <= tolerance }
    }

    private func maxChannelDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }

    private func makeSolidImage(width: Int, height: Int, rgba: [UInt8]) throws -> CGImage {
        var bytes = Data(capacity: width * height * 4)
        for _ in 0..<(width * height) {
            bytes.append(contentsOf: rgba)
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

    @Test("backdrop-filter: url(#id) SVG filter graph matches CPU and Metal pixels")
    func pureSVGBackdropFilterParity() throws {
        // Channel swap matrix: swaps Red -> Green and Green -> Blue on the backdrop behind #lens.
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="swap" color-interpolation-filters="sRGB">
                  <feColorMatrix type="matrix"
                    values="0 0 1 0 0
                            1 0 0 0 0
                            0 1 0 0 0
                            0 0 0 1 0"/>
                </filter>
              </defs>
            </svg>
            <div class="bg"></div>
            <div class="lens"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            .bg { position: absolute; left: 0; top: 0; width: 80px; height: 80px; background: rgb(255, 0, 0); }
            .lens {
              position: absolute; left: 20px; top: 20px; width: 40px; height: 40px;
              backdrop-filter: url(#swap);
            }
            """
        let size = CGSize(width: 80, height: 80)

        let cpu = try render(html, css: css, size: size, metal: false)
        let cpuBytes = pixels(of: cpu)
        // Outside lens remains red; inside lens becomes green (R -> G).
        #expect(matches(pixel(cpuBytes, width: 80, x: 5, y: 5), [255, 0, 0, 255]))
        #expect(matches(pixel(cpuBytes, width: 80, x: 40, y: 40), [0, 255, 0, 255]))

        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let gpu = try render(html, css: css, size: size, metal: true)
        let gpuBytes = pixels(of: gpu)
        #expect(matches(pixel(gpuBytes, width: 80, x: 5, y: 5), [255, 0, 0, 255]))
        #expect(matches(pixel(gpuBytes, width: 80, x: 40, y: 40), [0, 255, 0, 255]))
        #expect(maxChannelDifference(cpuBytes, gpuBytes) <= 2)
    }

    @Test(
        "backdrop-filter: url(#id) evaluates <feImage> and FillPaint/StrokePaint identically on CPU and Metal"
    )
    func svgBackdropFeImageAndPaintKeywordsParity() throws {
        let overlay = try makeSolidImage(width: 20, height: 20, rgba: [0, 0, 255, 255])
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="img-filter" x="0%" y="0%" width="100%" height="100%">
                  <feImage href="tile.png" preserveAspectRatio="none"/>
                </filter>
                <filter id="paint-filter" x="0%" y="0%" width="100%" height="100%">
                  <feComposite in="FillPaint" in2="SourceGraphic" operator="over"/>
                </filter>
              </defs>
            </svg>
            <div class="bg"></div>
            <div class="box-img"></div>
            <div class="box-paint"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            .bg { position: absolute; left: 0; top: 0; width: 120px; height: 60px; background: rgb(255, 0, 0); }
            .box-img {
              position: absolute; left: 10px; top: 10px; width: 40px; height: 40px;
              backdrop-filter: url(#img-filter);
            }
            .box-paint {
              position: absolute; left: 70px; top: 10px; width: 40px; height: 40px;
              fill: rgb(0, 200, 0);
              backdrop-filter: url(#paint-filter);
            }
            """
        let size = CGSize(width: 120, height: 60)

        let cpu = try render(html, css: css, size: size, images: ["tile.png": overlay], metal: false)
        let cpuBytes = pixels(of: cpu)
        #expect(matches(pixel(cpuBytes, width: 120, x: 30, y: 30), [0, 0, 255, 255]))
        #expect(matches(pixel(cpuBytes, width: 120, x: 90, y: 30), [0, 200, 0, 255]))

        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let gpu = try render(html, css: css, size: size, images: ["tile.png": overlay], metal: true)
        let gpuBytes = pixels(of: gpu)
        #expect(matches(pixel(gpuBytes, width: 120, x: 30, y: 30), [0, 0, 255, 255]))
        #expect(matches(pixel(gpuBytes, width: 120, x: 90, y: 30), [0, 200, 0, 255]))
        #expect(maxChannelDifference(cpuBytes, gpuBytes) <= 2)
    }

    @Test(
        "mixed CSS + SVG backdrop-filter chains preserve exact filter order, rounding, and opacity on Metal"
    )
    func mixedBackdropFilterChainOrderAndParity() throws {
        // Order-sensitive chain:
        // - #order-a: invert(1) THEN url(#swap) on red (255,0,0) -> cyan (0,255,255) -> swap (R=B, G=R, B=G) -> (255,0,255) magenta!
        // - #order-b: url(#swap) THEN invert(1) on red (255,0,0) -> green (0,255,0) -> invert -> (255,0,255)... wait:
        //   Make non-commuting ops: url(#keep-red) zeroes G & B; invert(1) inverts RGB!
        //   - invert(1) then keep-red on red (255,0,0) -> (0,255,255) -> keep-red -> (0,0,0) black!
        //   - keep-red then invert(1) on red (255,0,0) -> (255,0,0) -> invert -> (0,255,255) cyan!
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="keep-red" color-interpolation-filters="sRGB">
                  <feColorMatrix type="matrix"
                    values="1 0 0 0 0
                            0 0 0 0 0
                            0 0 0 0 0
                            0 0 0 1 0"/>
                </filter>
              </defs>
            </svg>
            <div class="bg"></div>
            <div class="a"></div>
            <div class="b"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            .bg { position: absolute; left: 0; top: 0; width: 120px; height: 60px; background: rgb(255, 0, 0); }
            .a {
              position: absolute; left: 10px; top: 10px; width: 40px; height: 40px;
              backdrop-filter: invert(1) url(#keep-red);
            }
            .b {
              position: absolute; left: 70px; top: 10px; width: 40px; height: 40px;
              opacity: 0.8;
              backdrop-filter: url(#keep-red) invert(1);
            }
            """
        let size = CGSize(width: 120, height: 60)

        let cpu = try render(html, css: css, size: size, metal: false)
        let cpuBytes = pixels(of: cpu)
        // #a center: black (0, 0, 0, 255).
        #expect(matches(pixel(cpuBytes, width: 120, x: 30, y: 30), [0, 0, 0, 255]))
        // #b center: cyan (0, 255, 255) at 0.8 opacity over red (255, 0, 0) -> (51, 204, 204, 255).
        #expect(matches(pixel(cpuBytes, width: 120, x: 90, y: 30), [51, 204, 204, 255]))

        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let gpu = try render(html, css: css, size: size, metal: true)
        let gpuBytes = pixels(of: gpu)
        #expect(matches(pixel(gpuBytes, width: 120, x: 30, y: 30), [0, 0, 0, 255]))
        #expect(matches(pixel(gpuBytes, width: 120, x: 90, y: 30), [51, 204, 204, 255]))
        #expect(maxChannelDifference(cpuBytes, gpuBytes) <= 2)

        // Rounded corner masking with SVG backdrop-filter clips outside corners cleanly on both renderers.
        let roundedCSS = css.replacingOccurrences(
            of: "backdrop-filter: invert(1) url(#keep-red);",
            with: "border-radius: 10px; backdrop-filter: invert(1) url(#keep-red);"
        )
        let roundedCPU = pixels(of: try render(html, css: roundedCSS, size: size, metal: false))
        let roundedGPU = pixels(of: try render(html, css: roundedCSS, size: size, metal: true))
        #expect(matches(pixel(roundedCPU, width: 120, x: 30, y: 30), [0, 0, 0, 255]))
        #expect(matches(pixel(roundedCPU, width: 120, x: 11, y: 11), [255, 0, 0, 255]))
        #expect(matches(pixel(roundedGPU, width: 120, x: 30, y: 30), [0, 0, 0, 255]))
        #expect(matches(pixel(roundedGPU, width: 120, x: 11, y: 11), [255, 0, 0, 255]))
    }

    @Test("backdrop-filter: blur() + url(#id) renders at full scale without downscale artifacts on Metal")
    func mixedBlurAndSVGBackdropAtFullScale() throws {
        let html = """
            <svg width="0" height="0">
              <defs>
                <filter id="boost" color-interpolation-filters="sRGB">
                  <feColorMatrix type="matrix"
                    values="0 1 0 0 0
                            0 0 1 0 0
                            1 0 0 0 0
                            0 0 0 1 0"/>
                </filter>
              </defs>
            </svg>
            <div class="left"></div>
            <div class="right"></div>
            <div class="glass"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            .left { position: absolute; left: 0; top: 0; width: 50px; height: 80px; background: rgb(255, 0, 0); }
            .right { position: absolute; left: 50px; top: 0; width: 50px; height: 80px; background: rgb(0, 255, 0); }
            .glass {
              position: absolute; left: 20px; top: 20px; width: 60px; height: 40px;
              backdrop-filter: blur(6px) url(#boost);
            }
            """
        let size = CGSize(width: 100, height: 80)

        let cpu = try render(html, css: css, size: size, scale: 2, metal: false)
        let cpuBytes = pixels(of: cpu)

        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let gpu = try render(html, css: css, size: size, scale: 2, metal: true)
        let gpuBytes = pixels(of: gpu)
        #expect(maxChannelDifference(cpuBytes, gpuBytes) <= 4)
    }
}
