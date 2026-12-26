import CSS
import CoreGraphics
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS mask-image conic-gradient, image(), cross-fade(), and legacy -webkit-* gradients")
struct MaskImageLayerTests {
    private func renderDisplayList(
        _ html: String,
        css: String,
        images: [String: CGImage] = [:],
        size: CGSize = CGSize(width: 120, height: 120)
    ) -> DisplayList {
        let doc = HTMLParser.parse(html)
        return LayoutEngine.render(doc, css: css, viewport: size, images: images).displayList
    }

    private func firstGroupMask(in commands: [DrawCommand]) -> GroupMask? {
        for command in commands {
            if case .group(_, let effects, let children) = command {
                if let mask = effects.mask { return mask }
                if let nested = firstGroupMask(in: children) { return nested }
            }
        }
        return nil
    }

    private func makeSolidImage(width: Int = 8, height: Int = 8) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try #require(
            CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        return try #require(context.makeImage())
    }

    @Test(
        "conic-gradient() and repeating-conic-gradient() emit mask gradients honoring size, origin, and clip"
    )
    func conicGradientMasks() throws {
        let conicList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 80px; height: 80px; padding: 10px; background: red;
                    mask-image: conic-gradient(from 45deg, black 0deg 180deg, transparent 180deg 360deg);
                    mask-origin: content-box;
                    mask-clip: content-box;
                    mask-size: 40px 40px;
                    mask-repeat: no-repeat;
                }
                """
        )
        let conicMask = try #require(firstGroupMask(in: conicList.commands))
        #expect(conicMask.clip == CGRect(x: 10, y: 10, width: 80, height: 80))
        #expect(conicMask.bounds == CGRect(x: 10, y: 10, width: 40, height: 40))
        guard case .gradient(let gradient, let rect)? = conicMask.commands.first else {
            Issue.record("Expected conic gradient command in mask")
            return
        }
        #expect(gradient.conicStartAngle != nil)
        #expect(!gradient.repeating)
        #expect(rect == CGRect(x: 10, y: 10, width: 40, height: 40))

        let repeatingList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 60px; height: 60px; background: red;
                    mask-image: repeating-conic-gradient(black 0deg 30deg, transparent 30deg 60deg);
                }
                """
        )
        let repeatingMask = try #require(firstGroupMask(in: repeatingList.commands))
        guard case .gradient(let repGrad, _)? = repeatingMask.commands.first else {
            Issue.record("Expected repeating conic gradient command in mask")
            return
        }
        #expect(repGrad.conicStartAngle != nil)
        #expect(repGrad.repeating)
    }

    @Test("image() resolves solid fallback colors, loaded URLs, and transparent-black failures in mask-image")
    func imageFunctionMasks() throws {
        // Fallback color when URL is missing, honoring mask-size and mask-repeat: no-repeat.
        let fallbackList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 60px; height: 60px; background: red;
                    mask-image: image("missing.png", rgba(0, 0, 0, 0.5));
                    mask-size: 20px 30px;
                    mask-repeat: no-repeat;
                }
                """
        )
        let fallbackMask = try #require(firstGroupMask(in: fallbackList.commands))
        guard case .fill(let fillRect, let fillColor, _)? = fallbackMask.commands.first else {
            Issue.record("Expected solid color fill from image() fallback")
            return
        }
        #expect(fillRect == CGRect(x: 0, y: 0, width: 20, height: 30))
        #expect(abs(fillColor.w - 0.5) < 0.01)

        // Present image URL (case-sensitive) takes precedence over fallback color.
        let sample = try makeSolidImage()
        let urlList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 40px; height: 40px; background: red;
                    mask-image: image("MaskTile.PNG", black);
                    mask-repeat: no-repeat;
                }
                """,
            images: ["MaskTile.PNG": sample]
        )
        let urlMask = try #require(firstGroupMask(in: urlList.commands))
        guard case .image(_, let imageRect, _)? = urlMask.commands.first else {
            Issue.record("Expected decoded image command from image() URL candidate")
            return
        }
        #expect(imageRect.size == CGSize(width: 8, height: 8))

        // Transparent image() hides the entire masked box (emits no group for #t).
        let hiddenList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 40px; height: 40px; background: red;
                    mask-image: image(transparent);
                }
                """
        )
        #expect(firstGroupMask(in: hiddenList.commands) == nil)
        #expect(hiddenList.paintedContent.isEmpty)
    }

    @Test("cross-fade() emits isolated weighted plus-lighter mask groups")
    func crossFadeMasks() throws {
        let list = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 60px; height: 40px; background: blue;
                    mask-image: cross-fade(25% black, 75% conic-gradient(black, transparent));
                }
                """
        )
        let mask = try #require(firstGroupMask(in: list.commands))
        guard case .group(let groupBounds, _, let children)? = mask.commands.first else {
            Issue.record("Expected isolated group command for cross-fade() mask layer")
            return
        }
        #expect(groupBounds == CGRect(x: 0, y: 0, width: 60, height: 40))
        #expect(children.count == 2)
        if case .group(_, let firstEffects, _) = children[0],
            case .group(_, let secondEffects, _) = children[1]
        {
            #expect(firstEffects.blendMode == .plusLighter)
            #expect(secondEffects.blendMode == .plusLighter)
            #expect(abs(firstEffects.opacity - 0.25) < 0.01)
            #expect(abs(secondEffects.opacity - 0.75) < 0.01)
        } else {
            Issue.record("Expected weighted plus-lighter child groups inside cross-fade() mask")
        }
    }

    @Test(
        "legacy -webkit-* gradient functions work in mask-image",
        arguments: [
            "-webkit-linear-gradient(left, black, transparent)",
            "-webkit-repeating-linear-gradient(left, black 0px, transparent 20px)",
            "-webkit-radial-gradient(center, circle cover, black, transparent)",
            "-webkit-repeating-radial-gradient(center, circle, black 0px, transparent 15px)",
            "-webkit-gradient(linear, left top, right bottom, from(black), to(transparent))",
            "-webkit-gradient(radial, 20 20, 0, 20 20, 20, from(black), to(transparent))",
        ]
    )
    func legacyWebKitGradientMasks(declaration: String) throws {
        let list = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 50px; height: 50px; background: green;
                    mask-image: \(declaration);
                }
                """
        )
        let mask = try #require(firstGroupMask(in: list.commands))
        guard case .gradient = mask.commands.first else {
            Issue.record("Expected gradient command for \(declaration)")
            return
        }
    }

    @Test("multi-layer mask-image with conic, image(), and cross-fade honors mask-mode and mask-composite")
    func multiLayerModeAndComposite() throws {
        let list = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 60px; height: 60px; background: red;
                    mask-image: conic-gradient(white, black), image(white), cross-fade(50% black, 50% white);
                    mask-mode: luminance, alpha, luminance;
                    mask-composite: subtract, intersect, add;
                }
                """
        )
        let mask = try #require(firstGroupMask(in: list.commands))
        let layers = try #require(mask.layers)
        // Layers are emitted bottom-to-top (index 2, 1, 0).
        #expect(layers.count == 3)
        #expect(layers[0].isLuminance == true && layers[0].composite == .add)
        #expect(layers[1].isLuminance == false && layers[1].composite == .intersect)
        #expect(layers[2].isLuminance == true && layers[2].composite == .subtract)
    }
}
