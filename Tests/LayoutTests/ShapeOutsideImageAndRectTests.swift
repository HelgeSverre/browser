import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import ImageIO
import Layout
import Testing
import UniformTypeIdentifiers

@Suite("CSS Shapes 1 rect()/xywh(), <image>, and shape-image-threshold")
struct ShapeOutsideImageAndRectTests {
    private func render(
        _ html: String,
        width: Double = 300,
        height: Double = 300,
        images: [String: CGImage] = [:],
        scale: Double = 1
    ) -> (doc: Node, result: LayoutResult) {
        let document = HTMLParser.parse(html)
        let styleText = document.descendants.filter { $0.tag == "style" }.map(\.textContent).joined(
            separator: "\n"
        )
        let result = LayoutEngine.render(
            document,
            css: styleText,
            viewport: CGSize(width: width, height: height),
            images: images,
            scale: scale
        )
        return (document, result)
    }

    private func frame(of id: String, in rendered: (doc: Node, result: LayoutResult)) throws -> CGRect {
        let node = try #require(rendered.doc.descendants.first { $0["id"] == id })
        return try #require(rendered.result.frames[ObjectIdentifier(node)])
    }

    /// Creates a synthetic RGBA CGImage where `alpha(x, y)` returns alpha in `0...255`.
    private func makeSyntheticImage(
        width: Int,
        height: Int,
        alpha: (Int, Int) -> UInt8
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let a = alpha(x, y)
                let i = (y * width + x) * 4
                bytes[i] = a
                bytes[i + 1] = 0
                bytes[i + 2] = 0
                bytes[i + 3] = a
            }
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let bitmapInfo = CGBitmapInfo(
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
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
    }

    private func encodePNGDataURL(_ image: CGImage) throws -> String {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return "data:image/png;base64,\((data as Data).base64EncodedString())"
    }

    @Test func parsesAndRejectsRectXywhAndImageValues() {
        // rect() and xywh() with optional round radii and <shape-box>
        #expect(
            StyleSheet.propertyValue("rect(10px 80px 60px 20px)", for: "shape-outside")
                == "rect(10px 80px 60px 20px)"
        )
        #expect(
            StyleSheet.propertyValue("rect(10px auto 60% 20px round 8px) content-box", for: "shape-outside")
                == "rect(10px auto 60% 20px round 8px) content-box"
        )
        #expect(
            StyleSheet.propertyValue("padding-box xywh(10px 20px 60px 40px round 5px)", for: "shape-outside")
                == "xywh(10px 20px 60px 40px round 5px) padding-box"
        )
        #expect(
            StyleSheet.propertyValue("xywh(0 0 50% 100%) margin-box", for: "shape-outside")
                == "xywh(0px 0px 50% 100%)"
        )

        // <image> values accepted standalone
        #expect(
            StyleSheet.propertyValue("url(mask.png)", for: "shape-outside")
                == "url(\"mask.png\")"
        )
        #expect(
            StyleSheet.propertyValue(
                "linear-gradient(to right, black 50%, transparent 50%)",
                for: "shape-outside"
            ) == "linear-gradient(to right, black 50%, transparent 50%)"
        )
        #expect(
            StyleSheet.propertyValue(
                "radial-gradient(circle, black 50%, transparent 50%)",
                for: "shape-outside"
            ) == "radial-gradient(circle, black 50%, transparent 50%)"
        )
        #expect(
            StyleSheet.propertyValue(
                "conic-gradient(black 0deg 180deg, transparent 180deg)",
                for: "shape-outside"
            ) == "conic-gradient(black 0deg 180deg, transparent 180deg)"
        )
        #expect(
            StyleSheet.propertyValue("image(url(\"a.png\"), rgba(0, 0, 0, 0.8))", for: "shape-outside")
                == "image(url(\"a.png\"), rgba(0, 0, 0, 0.8))"
        )
        #expect(
            StyleSheet.propertyValue("cross-fade(50% black, 50% transparent)", for: "shape-outside")
                == "cross-fade(50% black, 50% transparent)"
        )
        #expect(
            StyleSheet.propertyValue(
                "image-set(url(\"a.png\") 1x, url(\"b.png\") 2x)",
                for: "shape-outside"
            ) == "image-set(url(\"a.png\") 1x, url(\"b.png\") 2x)"
        )

        // CSS Shapes 1 §6.1: <image> MUST NOT pair with <shape-box>
        #expect(!StyleSheet.supports("shape-outside: url(mask.png) content-box"))
        #expect(!StyleSheet.supports("shape-outside: border-box url(mask.png)"))
        #expect(!StyleSheet.supports("shape-outside: linear-gradient(black, transparent) margin-box"))
        #expect(!StyleSheet.supports("shape-outside: image(black) padding-box"))
        #expect(!StyleSheet.supports("shape-outside: cross-fade(50% black, 50% white) border-box"))
        #expect(!StyleSheet.supports("shape-outside: image-set(url(a.png) 1x) content-box"))

        // Invalid rect()/xywh() forms rejected
        #expect(!StyleSheet.supports("shape-outside: rect(10px 20px 30px)"))
        #expect(!StyleSheet.supports("shape-outside: xywh(10px 20px -5px 30px)"))
        #expect(!StyleSheet.supports("shape-outside: linear-gradient(black)"))

        // Computed value converts rect()/xywh() to inset() per CSS Shapes 1 §3.1
        let resolved = CSSResolvedStyle(
            style: ["shape-outside": "rect(10px 80% auto 20px) content-box"],
            viewport: CGSize(width: 400, height: 300),
            rootFontSize: { 16 },
            box: nil
        )
        #expect(resolved.value(for: "shape-outside") == "inset(10px 20% 0% 20px) content-box")
    }

    @Test func wrapsLinesAroundRectAndXywhWithRoundAndShapeMargin() throws {
        // Float 100x100: rect(20px 60px 80px 0px) -> x=[0, 60], y=[20, 80].
        // Line 1 [0, 20]: above rect -> x = 0
        // Line 2 [20, 40]: overlaps rect -> x = 60
        // Line 5 [80, 100]: below rect -> x = 0
        let rectResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl { float: left; width: 100px; height: 100px; shape-outside: rect(20px 60px 80px 0px); }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="r1" class="m"></span><br>
              <span id="r2" class="m"></span><br>
              <span id="r3" class="m"></span><br>
              <span id="r4" class="m"></span><br>
              <span id="r5" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "r1", in: rectResult).minX - 0) < 0.5)
        #expect(abs(try frame(of: "r2", in: rectResult).minX - 60) < 0.5)
        #expect(abs(try frame(of: "r5", in: rectResult).minX - 0) < 0.5)

        // Float 100x100 with border 10px (border-box 120x120):
        // xywh(0px 0px 80px 80px round 40px) content-box -> content box starts at (10,10), size 100x100.
        // Shape is circle-like rounded rect x=[10, 90], y=[10, 90] with corner radius 40px.
        // At Line 1 [0, 20]: overlaps top corner y=[10, 20], dy = 50 - 20 = 30 -> dx = sqrt(40^2 - 30^2) = sqrt(700) ~= 26.46
        // maxX = 10 + 40 + 26.46 = 76.46.
        // At Line 3 [40, 60]: crosses middle y=50 -> maxX = 90.
        let xywhResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl {
                float: left; width: 100px; height: 100px; border: 10px solid black;
                shape-outside: xywh(0px 0px 80px 80px round 40px) content-box;
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="x1" class="m"></span><br>
              <span id="x2" class="m"></span><br>
              <span id="x3" class="m"></span><br>
              <span id="x4" class="m"></span><br>
              <span id="x5" class="m"></span><br>
              <span id="x6" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "x1", in: xywhResult).minX - (50 + sqrt(700))) < 0.5)
        #expect(abs(try frame(of: "x3", in: xywhResult).minX - 90) < 0.5)
        #expect(abs(try frame(of: "x6", in: xywhResult).minX - 0) < 0.5)
    }

    @Test func wrapsLinesAroundGradientWithThresholdAndShapeMargin() throws {
        // Linear gradient fading alpha linearly from 1.0 at x=0 to 0.0 at x=100.
        // At shape-image-threshold: 0.5 -> pixels with x < 50 have alpha > 0.5 -> maxX = 50.
        // At shape-image-threshold: 0.2 -> pixels with x < 80 have alpha > 0.2 -> maxX = 80.
        // At shape-image-threshold: 1.5 (clamped to 1.0) -> no pixel has alpha > 1.0 -> empty shape (x = 0).
        func gradientLineX(threshold: String, shapeMargin: String = "0px") throws -> Double {
            let result = render(
                """
                <style>
                * { margin: 0; padding: 0; }
                .wrap { width: 300px; font-size: 0; line-height: 20px; }
                .fl {
                    float: left; width: 100px; height: 60px; margin-right: 20px;
                    shape-outside: linear-gradient(to right, rgba(0, 0, 0, 1) 0%, rgba(0, 0, 0, 0) 100%);
                    shape-image-threshold: \(threshold);
                    shape-margin: \(shapeMargin);
                }
                .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
                </style>
                <div class="wrap">
                  <div class="fl"></div>
                  <span id="g1" class="m"></span>
                </div>
                """
            )
            return try frame(of: "g1", in: result).minX
        }

        #expect(abs(try gradientLineX(threshold: "0.5") - 50) <= 1.0)
        #expect(abs(try gradientLineX(threshold: "20%") - 80) <= 1.0)
        #expect(abs(try gradientLineX(threshold: "1.5") - 0) <= 0.5)
        // Negative threshold clamps to 0.0 -> all pixels up to x=100 have alpha > 0.
        #expect(abs(try gradientLineX(threshold: "-0.5") - 100) <= 1.0)
        // shape-margin expands contour beyond content box and clips to margin box (100 + 20 = 120).
        #expect(abs(try gradientLineX(threshold: "0.5", shapeMargin: "15px") - 65) <= 1.0)
        #expect(abs(try gradientLineX(threshold: "0.5", shapeMargin: "90px") - 120) <= 1.0)
    }

    @Test func wrapsLinesAroundLoadedImageDataURLImageFunctionCrossFadeAndImageSet() throws {
        // Asymmetric 100x100 bitmap: top half (y < 50) opaque for x < 80; bottom half (y >= 50) opaque for x < 30.
        // Also verifies top-down orientation (no vertical flip).
        let cgImage = try makeSyntheticImage(width: 100, height: 100) { x, y in
            if y < 50 { return x < 80 ? 255 : 0 }
            return x < 30 ? 255 : 0
        }
        let dataURL = try encodePNGDataURL(cgImage)

        // 1. Pre-loaded image via images dictionary + content-box offset (padding: 10px)
        let loadedResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 25px; }
            .fl {
                float: left; width: 100px; height: 100px; padding: 10px;
                shape-outside: url("step.png");
            }
            .m { display: inline-block; width: 10px; height: 25px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="l1" class="m"></span><br>
              <span id="l2" class="m"></span><br>
              <span id="l3" class="m"></span><br>
              <span id="l4" class="m"></span>
            </div>
            """,
            images: ["step.png": cgImage]
        )
        // Content box starts at (10, 10):
        // Line 1 [0, 25] overlaps content y=[10, 25] (top half -> x in [10, 90]) -> maxX = 90
        // Line 3 [50, 75] overlaps content y=[50, 60] (top half) and [60, 75] (bottom half) -> maxX = 90
        // Line 4 [75, 100] overlaps content y=[75, 100] (bottom half -> x in [10, 40]) -> maxX = 40
        #expect(abs(try frame(of: "l1", in: loadedResult).minX - 90) <= 1.0)
        #expect(abs(try frame(of: "l4", in: loadedResult).minX - 40) <= 1.0)

        // 2. Inline data: PNG URL (not in `images` map)
        let dataResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 50px; }
            .fl { float: left; width: 100px; height: 100px; shape-outside: url("\(dataURL)"); }
            .m { display: inline-block; width: 10px; height: 50px; vertical-align: top; }
            </style>
            <div class="wrap">
              <div class="fl"></div>
              <span id="d1" class="m"></span><br>
              <span id="d2" class="m"></span>
            </div>
            """
        )
        #expect(abs(try frame(of: "d1", in: dataResult).minX - 80) <= 1.0)
        #expect(abs(try frame(of: "d2", in: dataResult).minX - 30) <= 1.0)

        // 3. image() with missing URL falling back to semi-transparent color
        let imageFuncResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; overflow: hidden; }
            .f-hit {
                float: left; width: 80px; height: 40px;
                shape-outside: image(url("missing.png"), rgba(0, 0, 0, 0.6));
                shape-image-threshold: 0.5;
            }
            .f-miss {
                float: left; width: 80px; height: 40px;
                shape-outside: image(url("missing.png"), rgba(0, 0, 0, 0.5));
                shape-image-threshold: 0.5;
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap"><div class="f-hit"></div><span id="i1" class="m"></span></div>
            <div class="wrap"><div class="f-miss"></div><span id="i2" class="m"></span></div>
            """
        )
        #expect(abs(try frame(of: "i1", in: imageFuncResult).minX - 80) < 0.5)
        // Strict inequality alpha > threshold: 0.5 > 0.5 is false -> empty shape.
        #expect(abs(try frame(of: "i2", in: imageFuncResult).minX - 0) < 0.5)

        // 4. cross-fade() blends alpha of sub-images according to weights
        let crossFadeResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl {
                float: left; width: 100px; height: 40px;
                shape-outside: cross-fade(50% linear-gradient(to right, black 60%, transparent 60%), 50% transparent);
                shape-image-threshold: 0.4;
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap"><div class="fl"></div><span id="cf1" class="m"></span></div>
            """
        )
        #expect(abs(try frame(of: "cf1", in: crossFadeResult).minX - 60) <= 1.0)

        // 5. image-set() selects candidate by device scale
        let img1x = try makeSyntheticImage(width: 100, height: 40) { x, _ in x < 40 ? 255 : 0 }
        let img2x = try makeSyntheticImage(width: 100, height: 40) { x, _ in x < 70 ? 255 : 0 }
        let setHTML = """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl {
                float: left; width: 100px; height: 40px;
                shape-outside: image-set(url("low.png") 1x, url("high.png") 2x);
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap"><div class="fl"></div><span id="is1" class="m"></span></div>
            """
        let map = ["low.png": img1x, "high.png": img2x]
        let res1x = render(setHTML, images: map, scale: 1)
        let res2x = render(setHTML, images: map, scale: 2)
        #expect(abs(try frame(of: "is1", in: res1x).minX - 40) <= 1.0)
        #expect(abs(try frame(of: "is1", in: res2x).minX - 70) <= 1.0)

        // 6. Unavailable image falls back to normal rectangular margin-box (CSS Shapes 1 §5)
        let missingResult = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .wrap { width: 300px; font-size: 0; line-height: 20px; }
            .fl {
                float: left; width: 80px; height: 40px; margin-right: 15px;
                shape-outside: url("does-not-exist.png");
            }
            .m { display: inline-block; width: 10px; height: 20px; vertical-align: top; }
            </style>
            <div class="wrap"><div class="fl"></div><span id="u1" class="m"></span></div>
            """
        )
        #expect(abs(try frame(of: "u1", in: missingResult).minX - 95) < 0.5)
    }
}
