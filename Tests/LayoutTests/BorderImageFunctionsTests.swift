import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS Images 4 border-image functions and viewport-clipped tiling")
struct BorderImageFunctionsTests {
    private func solidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
        var pixels = Data(count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            pixels[index] = r
            pixels[index + 1] = g
            pixels[index + 2] = b
            pixels[index + 3] = 255
        }
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        return try #require(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
    }

    private func render(
        _ boxCSS: String,
        viewport: CGSize = CGSize(width: 200, height: 200),
        images: [String: CGImage] = [:],
        scale: Double = 1
    ) -> [DrawCommand] {
        let document = HTMLParser.parse("<!DOCTYPE html><body><div id='box'></div></body>")
        let css = """
            body { margin: 0; position: relative; }
            #box {
              position: absolute;
              left: 0;
              top: 0;
              width: 60px;
              height: 40px;
              border: 10px solid rgb(0, 0, 255);
              \(boxCSS)
            }
            """
        return LayoutEngine(
            document,
            sheet: LayoutEngine.styleSheet(css: css, scriptingEnabled: false, viewportWidth: viewport.width),
            viewport: viewport,
            images: images.mapValues(DecodedImage.init),
            fontSources: [],
            scale: scale,
            scrollbarStyle: .overlay
        ).paint(scroll: 0).displayList.commands
    }

    private func flattenCommands(_ commands: [DrawCommand]) -> [DrawCommand] {
        var flat: [DrawCommand] = []
        for command in commands {
            flat.append(command)
            if case .group(_, _, let children) = command {
                flat.append(contentsOf: flattenCommands(children))
            }
        }
        return flat
    }

    @Test("image() solid color, loaded URL, fallback color, and unloaded fallback to normal border")
    func imageFunctionBorderImage() throws {
        let red = Color(1, 0, 0, 1)
        let green = Color(0, 0.5019608, 0, 1)
        let blue = Color(0, 0, 1, 1)

        // Solid color image(red): 8 slices without fill, 9 slices with fill, no blue border stroke.
        let solidNoFill = render("border-image-source: image(red); border-image-slice: 10;")
        let redFills = solidNoFill.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd, color == red { return rect }
            return nil
        }
        #expect(redFills.count == 8)
        #expect(redFills.contains(CGRect(x: 0, y: 0, width: 10, height: 10)))
        #expect(
            !solidNoFill.contains {
                if case .stroke(_, let c, _, _) = $0 { return c == blue }
                return false
            }
        )

        let solidWithFill = render("border-image-source: image(red); border-image-slice: 10 fill;")
        let redFillsWithCenter = solidWithFill.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd, color == red { return rect }
            return nil
        }
        #expect(redFillsWithCenter.count == 9)
        #expect(redFillsWithCenter.contains(CGRect(x: 10, y: 10, width: 60, height: 40)))

        // Spaced tiling of solid-color image() emits distinct tiles with gaps along horizontal edges.
        // Box area is 80x60; slice 10 35 -> srcMidW = 10, dstMidW = 60, naturalWidth = 10 -> 6 tiles?
        // Use slice 10 32 (srcMidW = 16, dstMidW = 60 -> floor(60/16) = 3 spaced tiles per horizontal edge).
        let spaced = render(
            """
            border-image-source: image(red);
            border-image-slice: 10 32;
            border-image-repeat: space stretch;
            """
        )
        let topEdgeTiles = spaced.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd, color == red, rect.minY == 0, rect.minX >= 10,
                rect.maxX <= 70
            {
                return rect
            }
            return nil
        }
        #expect(topEdgeTiles.count == 3)

        // image(url(...), green): uses loaded raster when present, green fallback when missing.
        let loaded = try solidImage(width: 30, height: 30, r: 255, g: 0, b: 0)
        let url = "https://example.test/border.png"
        let withLoaded = render(
            "border-image-source: image(url(\(url)), green); border-image-slice: 10;",
            images: [url: loaded]
        )
        let loadedImages = withLoaded.filter {
            if case .image = $0 { return true }
            return false
        }
        #expect(loadedImages.count == 8)

        let withFallbackColor = render(
            "border-image-source: image(url(\(url)), green); border-image-slice: 10;"
        )
        let greenFills = withFallbackColor.filter {
            if case .fill(_, let color, _) = $0 {
                return abs(color.x - green.x) < 0.01 && abs(color.y - green.y) < 0.01
                    && abs(color.z - green.z) < 0.01
            }
            return false
        }
        #expect(greenFills.count == 8)

        // image(url(missing)) without fallback color falls back to normal CSS blue border.
        let missingNoFallback = render("border-image-source: image(url(\(url))); border-image-slice: 10;")
        #expect(
            missingNoFallback.contains {
                if case .stroke(_, let c, _, _) = $0 { return c == blue }
                return false
            }
        )
    }

    @Test("image-set() resolves resolution-matched raster and gradient candidates in border-image-source")
    func imageSetBorderImage() throws {
        let lowRes = try solidImage(width: 30, height: 30, r: 255, g: 0, b: 0)
        let highRes = try solidImage(width: 60, height: 60, r: 0, g: 255, b: 0)
        let url1x = "https://example.test/frame-1x.png"
        let url2x = "https://example.test/frame-2x.png"

        let rasterSet = render(
            """
            border-image-source: image-set(url(\(url1x)) 1x, url(\(url2x)) 2x);
            border-image-slice: 10;
            """,
            images: [url1x: lowRes, url2x: highRes],
            scale: 2
        )
        let drawnImages = rasterSet.compactMap { cmd -> CGImage? in
            if case .image(let img, _, _) = cmd { return img }
            return nil
        }
        #expect(drawnImages.count == 8)

        let gradientSet = render(
            """
            border-image-source: image-set(linear-gradient(to right, red, green) 1x);
            border-image-slice: 10 fill;
            """
        )
        let gradients = flattenCommands(gradientSet).filter {
            if case .gradient = $0 { return true }
            return false
        }
        #expect(gradients.count == 9)
    }

    @Test("cross-fade() composites weighted colors, gradients, rasters, and nested functions across slices")
    func crossFadeBorderImage() throws {
        // Color + gradient cross-fade across 8 slices (no fill) and 9 slices (with fill).
        let mixed = render(
            """
            border-image-source: cross-fade(40% red, 60% linear-gradient(to right, blue, green));
            border-image-slice: 10;
            """
        )
        let flatMixed = flattenCommands(mixed)
        let plusLighterOpacities = flatMixed.compactMap { cmd -> Double? in
            if case .group(_, let effects, _) = cmd, effects.blendMode == .plusLighter {
                return effects.opacity
            }
            return nil
        }
        // 8 slices * 2 weighted items = 16 plus-lighter groups (8 at 0.4, 8 at 0.6).
        #expect(plusLighterOpacities.count == 16)
        #expect(plusLighterOpacities.filter { abs($0 - 0.4) < 0.01 }.count == 8)
        #expect(plusLighterOpacities.filter { abs($0 - 0.6) < 0.01 }.count == 8)
        let gradientCount = flatMixed.filter {
            if case .gradient = $0 { return true }
            return false
        }.count
        #expect(gradientCount == 8)

        // Two loaded raster images in cross-fade with `fill` slice (9 slices * 2 = 18 image draws).
        let imgA = try solidImage(width: 30, height: 30, r: 255, g: 0, b: 0)
        let imgB = try solidImage(width: 30, height: 30, r: 0, g: 0, b: 255)
        let urlA = "https://example.test/a.png"
        let urlB = "https://example.test/b.png"
        let rasterFade = render(
            """
            border-image-source: cross-fade(50% url(\(urlA)), 50% url(\(urlB)));
            border-image-slice: 10 fill;
            """,
            images: [urlA: imgA, urlB: imgB]
        )
        let flatRasterFade = flattenCommands(rasterFade)
        let imageDrawCount = flatRasterFade.filter {
            if case .image = $0 { return true }
            return false
        }.count
        #expect(imageDrawCount == 18)

        // cross-fade with all unloaded URLs falls back to normal blue CSS border.
        let failedFade = render(
            """
            border-image-source: cross-fade(50% url(\(urlA)), 50% url(\(urlB)));
            border-image-slice: 10;
            """
        )
        #expect(
            failedFade.contains {
                if case .stroke(_, let c, _, _) = $0 { return c == Color(0, 0, 1, 1) }
                return false
            }
        )
    }

    @Test("unbounded gradient edge tiling exceeds 256 tiles while culling strictly to the viewport")
    func viewportClippedUnboundedGradientEdgeTiling() {
        // Area is 4020x60 (width 4000 + 20 border, height 40 + 20 border).
        // border-image-slice: 10 2005 leaves srcMidW = 10px, srcMidH = 40px.
        // With top/bottom dst height = 10px, each repeated tile is 10px wide -> 400 tiles across
        // the 4000px edge (exceeding the old 256 cap).
        // Inside a 200x200 viewport, only tiles overlapping x in [10, 200] (~19 tiles per horizontal
        // edge) should be emitted — neither falling back to 1 stretched draw nor emitting all 400.
        for mode in ["repeat", "round", "space"] {
            let commands = render(
                """
                width: 4000px;
                height: 40px;
                border-image-source: linear-gradient(to right, red, green);
                border-image-slice: 10 2005;
                border-image-repeat: \(mode) stretch;
                """,
                viewport: CGSize(width: 200, height: 200)
            )
            let topEdgeGroups = commands.compactMap { cmd -> CGRect? in
                if case .group(let bounds, _, _) = cmd, bounds.minY == 0, bounds.minX >= 10,
                    bounds.width < 100
                {
                    return bounds
                }
                return nil
            }
            // Must tile cleanly (~19 visible tiles) instead of stretching to 1 or emitting 400.
            #expect(
                topEdgeGroups.count >= 18 && topEdgeGroups.count <= 22,
                "Expected ~19 visible tiles for \(mode), got \(topEdgeGroups.count)"
            )
            // Every emitted tile must intersect the viewport [0, 200].
            for tileBounds in topEdgeGroups {
                #expect(tileBounds.maxX > 0 && tileBounds.minX < 200)
            }
        }

        // Verify scrolled/offset element (left: -2000px) still emits only the visible ~20 tiles
        // inside [0, 200] for an edge whose total span has 400 tiles.
        let scrolled = render(
            """
            left: -2000px;
            width: 4000px;
            height: 40px;
            border-image-source: linear-gradient(to right, red, green);
            border-image-slice: 10 2005;
            border-image-repeat: repeat stretch;
            """,
            viewport: CGSize(width: 200, height: 200)
        )
        let scrolledTopTiles = scrolled.compactMap { cmd -> CGRect? in
            if case .group(let bounds, _, _) = cmd, bounds.minY == 0, bounds.width < 100 {
                return bounds
            }
            return nil
        }
        #expect(scrolledTopTiles.count >= 19 && scrolledTopTiles.count <= 22)
        for tileBounds in scrolledTopTiles {
            #expect(tileBounds.maxX > 0 && tileBounds.minX < 200)
        }
    }
}
