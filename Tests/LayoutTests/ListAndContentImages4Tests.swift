import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS Images 4 in list-style-image and generated content")
struct ListAndContentImages4Tests {
    private func solidCGImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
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

    private func orientedDecodedImage(shown: CGSize, raw: CGSize) throws -> DecodedImage {
        let shownBitmap = try solidCGImage(
            width: Int(shown.width),
            height: Int(shown.height),
            r: 255,
            g: 0,
            b: 0
        )
        let rawBitmap = try solidCGImage(
            width: Int(raw.width),
            height: Int(raw.height),
            r: 0,
            g: 0,
            b: 255
        )
        var decoded = DecodedImage(shownBitmap)
        decoded.unoriented = (bitmap: rawBitmap, naturalSize: raw, cropSource: nil)
        return decoded
    }

    private func renderCommands(
        _ html: String,
        css: String,
        images: [String: DecodedImage] = [:],
        scale: Double = 1
    ) -> [DrawCommand] {
        LayoutEngine(
            HTMLParser.parse("<!DOCTYPE html><body>\(html)</body>"),
            sheet: LayoutEngine.styleSheet(css: css, scriptingEnabled: false, viewportWidth: 240),
            viewport: CGSize(width: 240, height: 200),
            images: images,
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

    private func renderedText(_ commands: [DrawCommand]) -> String {
        let runs = flattenCommands(commands).compactMap { cmd -> (text: String, origin: CGPoint)? in
            if case .text(let s, _, _, let origin, _) = cmd, !s.allSatisfy(\.isWhitespace) {
                return (s, origin)
            }
            return nil
        }.sorted { ($0.origin.y, $0.origin.x) < ($1.origin.y, $1.origin.x) }
        return runs.map(\.text).joined().filter { !$0.isWhitespace }
    }

    @Test("list-style-image resolves image(), cross-fade(), image-set(), and EXIF orientation with fallback")
    func listStyleImageFunctionsAndOrientation() throws {
        let red = Color(1, 0, 0, 1)
        let green = Color(0, 0.5019608, 0, 1)

        // 1. Solid-color image(red) creates a 1em x 1em (20x20) red fill marker and suppresses decimal text.
        let solidList = renderCommands(
            "<ol><li>item</li></ol>",
            css: """
                body { margin: 0; font: 20px Times; }
                ol { margin: 0; padding-left: 40px; list-style-type: decimal; }
                li { list-style-image: image(red); }
                """
        )
        #expect(renderedText(solidList) == "item")
        let redMarkerRect = solidList.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd, color == red { return rect }
            return nil
        }.first
        #expect(redMarkerRect?.size == CGSize(width: 20, height: 20))

        // 2. image(url(...), green): loaded URL uses natural size; missing URL falls back to 1em green;
        //    image(url(missing)) without color falls back to list-style-type decimal ("1.").
        let img14 = DecodedImage(try solidCGImage(width: 14, height: 12, r: 255, g: 0, b: 0))
        let url = "https://example.test/bullet.png"
        let loadedList = renderCommands(
            "<ol><li>item</li></ol>",
            css: """
                body { margin: 0; font: 20px Times; }
                ol { margin: 0; padding-left: 40px; list-style-type: decimal; }
                li { list-style-image: image(url(\(url)), green); }
                """,
            images: [url: img14]
        )
        let loadedMarkerRect = loadedList.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }.first
        #expect(loadedMarkerRect?.size == CGSize(width: 14, height: 12))

        let fallbackColorList = renderCommands(
            "<ol><li>item</li></ol>",
            css: """
                body { margin: 0; font: 20px Times; }
                ol { margin: 0; padding-left: 40px; list-style-type: decimal; }
                li { list-style-image: image(url(\(url)), green); }
                """
        )
        #expect(renderedText(fallbackColorList) == "item")
        let greenMarkerRect = fallbackColorList.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd,
                abs(color.x - green.x) < 0.01 && abs(color.y - green.y) < 0.01
                    && abs(color.z - green.z) < 0.01
            {
                return rect
            }
            return nil
        }.first
        #expect(greenMarkerRect?.size == CGSize(width: 20, height: 20))

        let fallbackTypeList = renderCommands(
            "<ol><li>item</li></ol>",
            css: """
                body { margin: 0; font: 20px Times; }
                ol { margin: 0; padding-left: 40px; list-style-type: decimal; }
                li { list-style-image: image(url(\(url))); }
                """
        )
        #expect(renderedText(fallbackTypeList) == "1.item")

        // 3. cross-fade(40% red, 60% linear-gradient(...)) sizes to 1em square and emits plus-lighter groups;
        //    cross-fade with all unloaded URLs falls back to list-style-type.
        let fadeList = renderCommands(
            "<ol><li>item</li></ol>",
            css: """
                body { margin: 0; font: 20px Times; }
                ol { margin: 0; padding-left: 40px; list-style-type: decimal; }
                li { list-style-image: cross-fade(40% red, 60% linear-gradient(to right, blue, green)); }
                """
        )
        let flatFade = flattenCommands(fadeList)
        let plusLighter = flatFade.compactMap { cmd -> Double? in
            if case .group(_, let effects, _) = cmd, effects.blendMode == .plusLighter {
                return effects.opacity
            }
            return nil
        }
        #expect(plusLighter.count == 2)
        #expect(plusLighter.contains { abs($0 - 0.4) < 0.01 })
        #expect(plusLighter.contains { abs($0 - 0.6) < 0.01 })
        let fadeFillRect = flatFade.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd, color == red { return rect }
            return nil
        }.first
        #expect(fadeFillRect?.size == CGSize(width: 20, height: 20))

        let failedFadeList = renderCommands(
            "<ol><li>item</li></ol>",
            css: """
                body { margin: 0; font: 20px Times; }
                ol { margin: 0; padding-left: 40px; list-style-type: decimal; }
                li { list-style-image: cross-fade(50% url(\(url)), 50% url(https://example.test/b.png)); }
                """
        )
        #expect(renderedText(failedFadeList) == "1.item")

        // 4. image-set() selects resolution-scaled raster (40x20 @ 2x -> 20x10 CSS px) and gradient fallback.
        let lowRes = DecodedImage(try solidCGImage(width: 12, height: 12, r: 255, g: 0, b: 0))
        let hiRes = DecodedImage(try solidCGImage(width: 40, height: 20, r: 0, g: 0, b: 255))
        let url1x = "https://example.test/m1.png"
        let url2x = "https://example.test/m2.png"
        let setRasterList = renderCommands(
            "<ul><li>item</li></ul>",
            css: """
                body { margin: 0; font: 20px Times; }
                ul { margin: 0; padding-left: 40px; }
                li { list-style-image: image-set(url(\(url1x)) 1x, url(\(url2x)) 2x); }
                """,
            images: [url1x: lowRes, url2x: hiRes],
            scale: 2
        )
        let setImageRect = setRasterList.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }.first
        #expect(setImageRect?.size == CGSize(width: 20, height: 10))

        let setGradientList = renderCommands(
            "<ol><li>item</li></ol>",
            css: """
                body { margin: 0; font: 20px Times; }
                ol { margin: 0; padding-left: 40px; list-style-type: decimal; }
                li { list-style-image: image-set(url(\(url)) type("image/unknown-format"), linear-gradient(to right, red, blue) 1x); }
                """
        )
        #expect(renderedText(setGradientList) == "item")
        let setGradientRect = setGradientList.compactMap { cmd -> CGRect? in
            if case .gradient(_, let rect) = cmd { return rect }
            return nil
        }.first
        #expect(setGradientRect?.size == CGSize(width: 20, height: 20))

        // 5. EXIF image-orientation: none swaps natural dimensions on list-style-image.
        let oriented = try orientedDecodedImage(
            shown: CGSize(width: 24, height: 12),
            raw: CGSize(width: 12, height: 24)
        )
        let orientedDefault = renderCommands(
            "<ul><li>item</li></ul>",
            css: """
                body { margin: 0; font: 20px Times; }
                ul { margin: 0; padding-left: 40px; }
                li { list-style-image: url(\(url)); }
                """,
            images: [url: oriented]
        )
        let orientedNone = renderCommands(
            "<ul><li>item</li></ul>",
            css: """
                body { margin: 0; font: 20px Times; }
                ul { margin: 0; padding-left: 40px; }
                li { list-style-image: url(\(url)); image-orientation: none; }
                """,
            images: [url: oriented]
        )
        let defaultSize = orientedDefault.compactMap { cmd -> CGSize? in
            if case .image(_, let rect, _) = cmd { return rect.size }
            return nil
        }.first
        let noneSize = orientedNone.compactMap { cmd -> CGSize? in
            if case .image(_, let rect, _) = cmd { return rect.size }
            return nil
        }.first
        #expect(defaultSize == CGSize(width: 24, height: 12))
        #expect(noneSize == CGSize(width: 12, height: 24))
    }

    @Test("generated content resolves image(), cross-fade(), and image-set() with alt-text fallback")
    func generatedContentImages4FunctionsAndFallback() throws {
        let red = Color(1, 0, 0, 1)
        let url = "https://example.test/icon.png"
        let icon = DecodedImage(try solidCGImage(width: 18, height: 14, r: 0, g: 0, b: 255))

        // 1. Pseudo-element `content: image(red)` paints solid red fill in explicit box dimensions.
        let solidBefore = renderCommands(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t::before { content: image(red); display: block; width: 30px; height: 20px; }
                """
        )
        let redFill = solidBefore.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd, color == red { return rect }
            return nil
        }.first
        #expect(redFill == CGRect(x: 0, y: 0, width: 30, height: 20))

        // 2. `content: image(url(...), red)`: loaded URL resolves to `.image`; missing URL uses red fill;
        //    missing URL without fallback color renders alt text!
        let loadedBefore = renderCommands(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t::before { content: image(url(\(url)), red); display: block; }
                """,
            images: [url: icon]
        )
        let loadedRect = loadedBefore.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }.first
        #expect(loadedRect?.size == CGSize(width: 18, height: 14))

        let fallbackColorBefore = renderCommands(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t::before { content: image(url(\(url)), red); display: block; width: 25px; height: 15px; }
                """
        )
        let fallbackRedRect = fallbackColorBefore.compactMap { cmd -> CGRect? in
            if case .fill(let rect, let color, _) = cmd, color == red { return rect }
            return nil
        }.first
        #expect(fallbackRedRect == CGRect(x: 0, y: 0, width: 25, height: 15))

        let altFallbackImage = renderCommands(
            "<div id='t'></div>",
            css: """
                body { margin: 0; font: 16px Times; }
                #t::before { content: image(url(\(url))) / "Fallback"; }
                """
        )
        #expect(renderedText(altFallbackImage) == "Fallback")

        // 3. `content: cross-fade(...)` on ::before and replaced element emits isolated plus-lighter groups;
        //    all-unloaded cross-fade preserves alt-text fallback.
        let fadeBefore = renderCommands(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t::before {
                  content: cross-fade(30% red, 70% linear-gradient(to right, blue, green));
                  display: block; width: 40px; height: 20px;
                }
                """
        )
        let flatBefore = flattenCommands(fadeBefore)
        let opacities = flatBefore.compactMap { cmd -> Double? in
            if case .group(_, let effects, _) = cmd, effects.blendMode == .plusLighter {
                return effects.opacity
            }
            return nil
        }
        #expect(opacities.count == 2)
        #expect(opacities.contains { abs($0 - 0.3) < 0.01 })
        #expect(opacities.contains { abs($0 - 0.7) < 0.01 })
        #expect(
            flatBefore.contains {
                if case .gradient = $0 { return true }
                return false
            }
        )

        let replacedFade = renderCommands(
            "<div id='r'>hidden</div>",
            css: """
                body { margin: 0; font: 16px Times; }
                #r {
                  content: cross-fade(50% red, 50% blue);
                  width: 30px; height: 15px;
                }
                """
        )
        #expect(renderedText(replacedFade).isEmpty)
        let replacedPlusLighter = flattenCommands(replacedFade).filter {
            if case .group(_, let effects, _) = $0 { return effects.blendMode == .plusLighter }
            return false
        }
        #expect(replacedPlusLighter.count == 2)

        let altFallbackFade = renderCommands(
            "<div id='t'></div>",
            css: """
                body { margin: 0; font: 16px Times; }
                #t::before {
                  content: cross-fade(50% url(\(url)), 50% url(https://example.test/b.png)) / "CrossAlt";
                }
                """
        )
        #expect(renderedText(altFallbackFade) == "CrossAlt")

        // 4. Mixed text + image() / cross-fade() and image-set() gradient/resolution selection in content.
        let hiRes = DecodedImage(try solidCGImage(width: 40, height: 20, r: 0, g: 255, b: 0))
        let url2x = "https://example.test/hi.png"
        let setBefore = renderCommands(
            "<div id='a'></div><div id='b'></div>",
            css: """
                body { margin: 0; }
                #a::before { content: image-set(url(\(url)) 1x, url(\(url2x)) 2x); display: block; }
                #b::before { content: image-set(linear-gradient(to right, red, green) 1x); display: block; width: 32px; height: 16px; }
                """,
            images: [url: icon, url2x: hiRes],
            scale: 2
        )
        let scaledImgRect = setBefore.compactMap { cmd -> CGRect? in
            if case .image(_, let rect, _) = cmd { return rect }
            return nil
        }.first
        #expect(scaledImgRect?.size == CGSize(width: 20, height: 10))
        let setGradRect = setBefore.compactMap { cmd -> CGRect? in
            if case .gradient(_, let rect) = cmd { return rect }
            return nil
        }.first
        #expect(setGradRect?.size == CGSize(width: 32, height: 16))
    }
}
