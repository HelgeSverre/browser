import CoreGraphics
import Graphics
import HTML
import Layout
import Metal
import Rendering
import Testing

@Suite("CSS rounded inset clip-path and spatial filters")
struct ClipAndFilterRenderingTests {
    private func render(
        _ html: String,
        css: String,
        size: CGSize,
        scale: Double = 1,
        metal: Bool = false
    ) throws -> CGImage {
        let document = HTMLParser.parse(html)
        let list = LayoutEngine.render(document, css: css, viewport: size, scale: scale).displayList
        if metal {
            return try MetalRenderer().render(list, scale: scale)
        }
        return try SoftwareRenderer.render(list, scale: scale)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let bytes = rgbaBytes(image)
        let offset = (y * image.width + x) * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    private func maxChannelDifference(_ lhs: CGImage, _ rhs: CGImage) -> Int {
        let a = rgbaBytes(lhs)
        let b = rgbaBytes(rhs)
        precondition(a.count == b.count)
        var maxDiff = 0
        for i in a.indices {
            maxDiff = max(maxDiff, abs(Int(a[i]) - Int(b[i])))
        }
        return maxDiff
    }

    /// The input's color, color scheme and font apply to the hint, which has a color of its own.
    @Test(
        "placeholder colors depend on the input",
        arguments: [
            ("currentcolor", "#0f0"), ("inherit", "#0f0"), ("light-dark(red, blue)", "blue"),
            ("color-mix(in srgb, currentcolor 50%, transparent)", "rgba(0, 255, 0, .5)"),
        ]
    )
    func placeholderColor(_ color: String, _ plain: String) throws {
        func hint(_ style: String) throws -> [UInt8] {
            rgbaBytes(
                try render(
                    "<input placeholder=MMM>",
                    css: """
                        body { margin: 0 }
                        input { background: black; color: #0f0; color-scheme: dark; font-size: 30px }
                        ::placeholder { \(style) }
                        """,
                    size: CGSize(width: 120, height: 40)
                )
            )
        }
        let expected = try hint("color: \(plain)")
        #expect(try hint("color: \(color)") == expected)
        #expect(try hint("") != expected)
    }

    @Test("placeholder background stays inside borders and opacity applies to decoration")
    func placeholderVisualStyling() throws {
        let size = CGSize(width: 140, height: 50)
        let border = try render(
            "<input placeholder=hi>",
            css: """
                body { margin: 0; background: white }
                input { border: 4px solid #0000ff; padding: 4px; background: #ffffff;
                    font: 16px Arial; width: 100px; height: 24px }
                ::placeholder { background-color: #ffff00; color: #000000;
                    text-transform: uppercase; text-decoration: underline solid #ff0000;
                    opacity: 0.5 }
                """,
            size: size
        )
        // Border pixel stays pure blue; content area shows blended yellow (not raw yellow or white).
        #expect(pixel(border, x: 1, y: 1) == [0, 0, 255, 255])
        // Padding pixel (between border 4 and content edge 8) stays white.
        #expect(pixel(border, x: 5, y: 5) == [255, 255, 255, 255])
        let contentPixel = pixel(border, x: 100, y: 10)
        #expect(
            contentPixel[0] == 255 && contentPixel[1] == 255 && contentPixel[2] > 100 && contentPixel[2] < 160
        )
    }

    /// CSS Values 4 §10.12. Each calculation is negative where only positive lengths are allowed.
    @Test("negative calculations take the nearest allowed length")
    func clampedLengths() throws {
        func box(_ length: String) throws -> [UInt8] {
            rgbaBytes(
                try render(
                    "<main><div>M</div><div>M</div></main>",
                    css: """
                        body { margin: 0 }
                        main { display: grid; gap: \(length); grid-template-columns: \(length) 30px }
                        div { padding: 2px 0 0 \(length); margin: 10px; background: #eee;
                            border-radius: \(length); font-size: 20px;
                            box-shadow: 0 6px \(length) red; text-shadow: 0 6px \(length) blue }
                        """,
                    size: CGSize(width: 100, height: 60)
                )
            )
        }
        #expect(try box("calc(6px - 10vw)") == box("0px"))
        #expect(try box("calc(10vw - 6px)") != box("0px"))
    }

    /// Every pair of declarations computes to the same value.
    @Test("calculations and dependent colors paint like plain values", arguments: [false, true])
    func calculatedPaint(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        func page(_ box: String, _ item: String, _ fill: String) throws -> CGImage {
            try render(
                "<main><div></div><div></div></main><svg viewBox='0 0 10 10'><path d='M0 0H10V10H0Z'/></svg>",
                css: """
                    body { margin: 0; background: white; color: #00f; font-size: 20px }
                    main { display: grid; grid-template-columns: 30px 30px }
                    div { height: 20px; margin: 5px; \(box) }
                    div + div { \(item) }
                    svg { display: block; width: 20px; \(fill) }
                    """,
                size: CGSize(width: 80, height: 90),
                metal: metal
            )
        }
        let calculated = try page(
            """
            border-radius: calc(infinity * 1px); opacity: calc(1 / 2); rotate: calc(10deg * -1);
            border: round(up, 1.5px, 1px) solid rgb(from currentcolor r g b / .5);
            background: linear-gradient(calc(45deg * 2), currentcolor, light-dark(red, blue));
            box-shadow: 2px 2px color-mix(in srgb, currentcolor 50%, transparent)
            """,
            """
            grid-row: calc(1 + 1); transform: skewX(calc(5deg * 2)); outline: 1px solid hsl(120 60 40);
            filter: hue-rotate(calc(45deg * 2)) drop-shadow(1px 1px color-mix(in srgb, currentcolor, red))
            """,
            "fill: color-mix(in srgb, currentcolor 50%, transparent)"
        )
        let plain = try page(
            """
            border-radius: 1000px; opacity: .5; rotate: -10deg;
            border: 2px solid rgba(0, 0, 255, .5);
            background: linear-gradient(90deg, blue, red);
            box-shadow: 2px 2px rgba(0, 0, 255, .5)
            """,
            """
            grid-row: 2; transform: skewX(10deg); outline: 1px solid rgb(41, 163, 41);
            filter: hue-rotate(90deg) drop-shadow(1px 1px rgba(128, 0, 128, 1))
            """,
            "fill: rgba(0, 0, 255, .5)"
        )
        #expect(maxChannelDifference(calculated, plain) <= 1)
        #expect(maxChannelDifference(plain, try page("", "", "")) > 100)
    }

    @Test(
        "clip-path: inset(... round ...) clips rounded and elliptical corners smoothly",
        arguments: [false, true]
    )
    func roundedInsetClipPathClipsCorners(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // 60x60 box inset by 10px -> [10, 50) x [10, 50) with 12px uniform corner radius.
        let uniform = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { width: 60px; height: 60px; background: rgb(255, 0, 0);
                      clip-path: inset(10px round 12px); }
                """,
            size: CGSize(width: 60, height: 60),
            metal: metal
        )
        // Center of inset rect is opaque red.
        #expect(pixel(uniform, x: 30, y: 30) == [255, 0, 0, 255])
        // Midpoints of inset edges remain inside the clip.
        #expect(pixel(uniform, x: 30, y: 12) == [255, 0, 0, 255])
        #expect(pixel(uniform, x: 12, y: 30) == [255, 0, 0, 255])
        // Corners of the inset rect outside the 12px arc are clipped to white.
        #expect(pixel(uniform, x: 11, y: 11) == [255, 255, 255, 255])
        #expect(pixel(uniform, x: 48, y: 11) == [255, 255, 255, 255])
        #expect(pixel(uniform, x: 11, y: 48) == [255, 255, 255, 255])
        #expect(pixel(uniform, x: 48, y: 48) == [255, 255, 255, 255])
        // Outside the inset rect is clipped to white.
        #expect(pixel(uniform, x: 5, y: 30) == [255, 255, 255, 255])

        // Elliptical corner radius: 24px horizontal / 8px vertical on 60x40 box.
        let elliptical = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { width: 60px; height: 40px; background: rgb(0, 0, 255);
                      clip-path: inset(0 round 24px / 8px); }
                """,
            size: CGSize(width: 60, height: 40),
            metal: metal
        )
        // At (4, 2): dx=20/24, dy=6/8 -> (0.833)^2 + (0.75)^2 > 1 -> clipped out (white).
        #expect(pixel(elliptical, x: 4, y: 2) == [255, 255, 255, 255])
        // At (4, 10): below the 8px vertical radius -> inside (blue).
        #expect(pixel(elliptical, x: 4, y: 10) == [0, 0, 255, 255])
        // At (26, 2): past the 24px horizontal radius -> inside (blue).
        #expect(pixel(elliptical, x: 26, y: 2) == [0, 0, 255, 255])

        // Overlapping corner radii (100px on 40x20 box) scale to a clean 10px pill.
        let pill = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { width: 40px; height: 20px; background: rgb(0, 128, 0);
                      clip-path: inset(0 round 100px); }
                """,
            size: CGSize(width: 40, height: 20),
            metal: metal
        )
        #expect(pixel(pill, x: 1, y: 1) == [255, 255, 255, 255])
        #expect(pixel(pill, x: 20, y: 2) == [0, 128, 0, 255])
        #expect(pixel(pill, x: 20, y: 10) == [0, 128, 0, 255])
    }

    @Test(
        "filter: blur(...) produces a smooth halo beyond box bounds and blur(0px) is identity",
        arguments: [false, true]
    )
    func blurCreatesSmoothUnclippedHalo(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; left: 25px; top: 25px; width: 30px; height: 30px;
                  background: rgb(255, 0, 0); filter: blur(4px); }
            """
        let image = try render("<div></div>", css: css, size: CGSize(width: 80, height: 80), metal: metal)

        // Deep interior remains nearly pure red.
        let center = pixel(image, x: 40, y: 40)
        #expect(center[0] == 255)
        #expect(center[1] < 5)
        #expect(center[2] < 5)

        // Outside the sharp box right edge (x = 55), blur extends a smooth monotonic halo into white.
        let at54 = pixel(image, x: 54, y: 40)
        let at56 = pixel(image, x: 56, y: 40)
        let at59 = pixel(image, x: 59, y: 40)
        let at63 = pixel(image, x: 63, y: 40)
        let far = pixel(image, x: 76, y: 40)
        // Green/blue channels increase monotonically from red interior toward white exterior.
        #expect(at54[1] > 10 && at54[1] < 160)
        #expect(at56[1] > at54[1] && at56[1] < 245)
        #expect(at59[1] > at56[1] && at59[1] < 254)
        #expect(at63[1] >= at59[1])
        #expect(far == [255, 255, 255, 255])

        // blur(0px) matches filter: none pixel-for-pixel.
        let noneImage = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { width: 20px; height: 20px; background: rgb(0, 128, 255); filter: none; }
                """,
            size: CGSize(width: 30, height: 30),
            metal: metal
        )
        let zeroBlur = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { width: 20px; height: 20px; background: rgb(0, 128, 255); filter: blur(0px); }
                """,
            size: CGSize(width: 30, height: 30),
            metal: metal
        )
        #expect(rgbaBytes(noneImage) == rgbaBytes(zeroBlur))
    }

    @Test(
        "filter: drop-shadow(...) renders tinted offset shadow behind non-rectangular alpha silhouette",
        arguments: [false, true]
    )
    func dropShadowUsesAlphaMaskBehindOriginal(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // Hollow red square frame (border only, transparent center) casting a sharp blue shadow (+10px, +10px).
        let frame = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: 10px; top: 10px; width: 20px; height: 20px;
                      border: 6px solid rgb(255, 0, 0); background: transparent;
                      filter: drop-shadow(10px 10px 0px rgb(0, 0, 255)); }
                """,
            size: CGSize(width: 70, height: 70),
            metal: metal
        )
        // Original top border at (20, 12) stays pure red (shadow is behind it).
        #expect(pixel(frame, x: 20, y: 12) == [255, 0, 0, 255])
        // Inside the transparent interior at (28, 22), the shifted top border (y in [20, 26)) casts a blue shadow!
        #expect(pixel(frame, x: 28, y: 22) == [0, 0, 255, 255])
        // Inside the transparent interior where neither frame nor shifted frame covers (e.g. (18, 18)) stays white!
        #expect(pixel(frame, x: 18, y: 18) == [255, 255, 255, 255])
        // Shifted bottom-right border outside original box at (48, 48) is pure blue!
        #expect(pixel(frame, x: 48, y: 48) == [0, 0, 255, 255])

        // Blurred drop-shadow with negative offset and default currentcolor.
        let blurredShadow = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: 30px; top: 30px; width: 20px; height: 20px;
                      background: rgb(255, 0, 0); color: rgb(0, 0, 255);
                      filter: drop-shadow(-10px -8px 3px); }
                """,
            size: CGSize(width: 70, height: 70),
            metal: metal
        )
        // Original box center stays pure red.
        #expect(pixel(blurredShadow, x: 40, y: 40) == [255, 0, 0, 255])
        // Offset shadow center at (25, 26) is strongly blue-tinted.
        let shadowCore = pixel(blurredShadow, x: 25, y: 26)
        #expect(shadowCore[2] == 255 && shadowCore[0] < 30 && shadowCore[1] < 30)
        // Blurred shadow halo extends further up-left to (18, 20) (neither pure blue nor pure white).
        let shadowHalo = pixel(blurredShadow, x: 18, y: 20)
        #expect(shadowHalo[2] == 255 && shadowHalo[0] > 40 && shadowHalo[0] < 250)
    }

    @Test(
        "mixed color and spatial filters execute strictly in declaration order",
        arguments: [false, true]
    )
    func mixedFilterDeclarationOrderIsPreserved(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // Case 1: grayscale first, THEN blue drop-shadow -> box becomes gray, shadow stays blue.
        let grayThenShadow = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: 10px; top: 10px; width: 20px; height: 20px;
                      background: rgb(255, 0, 0);
                      filter: grayscale(100%) drop-shadow(24px 0px 0px rgb(0, 0, 255)); }
                """,
            size: CGSize(width: 70, height: 40),
            metal: metal
        )
        let box1 = pixel(grayThenShadow, x: 20, y: 20)
        let shadow1 = pixel(grayThenShadow, x: 44, y: 20)
        #expect(box1[0] == box1[1] && box1[1] == box1[2] && box1[0] > 40 && box1[0] < 70)
        #expect(shadow1 == [0, 0, 255, 255])

        // Case 2: blue drop-shadow first, THEN grayscale -> BOTH box AND shadow become gray.
        let shadowThenGray = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: 10px; top: 10px; width: 20px; height: 20px;
                      background: rgb(255, 0, 0);
                      filter: drop-shadow(24px 0px 0px rgb(0, 0, 255)) grayscale(100%); }
                """,
            size: CGSize(width: 70, height: 40),
            metal: metal
        )
        let box2 = pixel(shadowThenGray, x: 20, y: 20)
        let shadow2 = pixel(shadowThenGray, x: 44, y: 20)
        #expect(box2[0] == box2[1] && box2[1] == box2[2] && box2[0] > 40 && box2[0] < 70)
        #expect(shadow2[0] == shadow2[1] && shadow2[1] == shadow2[2] && shadow2[0] < 30)
    }

    @Test("CPU and Metal renderers closely match on blur, drop-shadow, and HiDPI scale")
    func softwareAndMetalSpatialFiltersMatch() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; left: 20px; top: 20px; width: 20px; height: 20px;
                  background: rgb(220, 40, 80); border-radius: 6px;
                  filter: blur(2px) drop-shadow(8px 6px 3px rgba(0, 80, 200, 0.75));
                  opacity: 0.9; }
            """
        for scale in [1.0, 2.0] {
            let software = try render(
                "<div></div>",
                css: css,
                size: CGSize(width: 70, height: 70),
                scale: scale,
                metal: false
            )
            let metal = try render(
                "<div></div>",
                css: css,
                size: CGSize(width: 70, height: 70),
                scale: scale,
                metal: true
            )
            #expect(maxChannelDifference(software, metal) <= 2)
        }
    }

    @Test(
        "large Gaussian blur radius renders smoothly without clipping or failure",
        arguments: [false, true]
    )
    func largeBlurRadiusRendersSmoothly(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let image = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: 50px; top: 50px; width: 40px; height: 40px;
                      background: rgb(255, 0, 0); filter: blur(36px); }
                """,
            size: CGSize(width: 140, height: 140),
            metal: metal
        )
        let center = pixel(image, x: 70, y: 70)
        let edge = pixel(image, x: 110, y: 70)
        // Center is clearly red-tinted over white, and blur spreads far beyond the box edge.
        #expect(center[0] == 255 && center[1] < 220)
        #expect(edge[0] == 255 && edge[1] > center[1] && edge[1] < 254)
    }

    @Test(
        "partially offscreen source still casts drop-shadow into viewport and works with transforms",
        arguments: [false, true]
    )
    func offscreenSourceShadowAndTransformedFilter(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        // Red box is entirely offscreen to the left (x in [-20, 0)), casting a blue shadow into [10, 30).
        let offscreen = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: -20px; top: 10px; width: 20px; height: 20px;
                      background: rgb(255, 0, 0);
                      filter: drop-shadow(30px 0px 0px rgb(0, 0, 255)); }
                """,
            size: CGSize(width: 50, height: 40),
            metal: metal
        )
        #expect(pixel(offscreen, x: 20, y: 20) == [0, 0, 255, 255])
        #expect(pixel(offscreen, x: 5, y: 20) == [255, 255, 255, 255])

        // Combined transform + drop-shadow (exercises rasterized transform path with spatial filter).
        let transformed = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: 10px; top: 10px; width: 20px; height: 20px;
                      background: rgb(255, 0, 0); transform-origin: 0 0; transform: scale(1.5);
                      filter: drop-shadow(10px 0px 0px rgb(0, 0, 255)); }
                """,
            size: CGSize(width: 80, height: 60),
            metal: metal
        )
        // Scaled red box covers x in [10, 40), y in [10, 40); scaled shadow extends to x in [40, 55).
        #expect(pixel(transformed, x: 25, y: 25) == [255, 0, 0, 255])
        #expect(pixel(transformed, x: 47, y: 25) == [0, 0, 255, 255])
    }

    @Test(
        "extreme blur radii and drop-shadow offsets render safely without throwing or trapping",
        arguments: [false, true]
    )
    func extremeSpatialFiltersRenderSafely(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        for (filter, scale) in [
            ("blur(1e20px)", 1.0),
            ("blur(3000px)", 2.0),
            ("drop-shadow(1e20px 0px black)", 1.0),
            ("drop-shadow(9000px 0px black)", 2.0),
        ] {
            let image = try render(
                "<div></div>",
                css: """
                    body { margin: 0; background: white; }
                    div { position: absolute; left: 10px; top: 10px; width: 20px; height: 20px;
                          background: rgb(255, 0, 0); filter: \(filter); }
                    """,
                size: CGSize(width: 60, height: 60),
                scale: scale,
                metal: metal
            )
            #expect(image.width == Int(60 * scale))
            #expect(image.height == Int(60 * scale))
            if filter.hasPrefix("drop-shadow") {
                #expect(pixel(image, x: Int(20 * scale), y: Int(20 * scale)) == [255, 0, 0, 255])
                #expect(pixel(image, x: Int(50 * scale), y: Int(20 * scale)) == [255, 255, 255, 255])
            }
        }
    }

    @Test(
        "near-singular 2D affine transforms and sub-ULP translucent boxes render safely",
        arguments: [false, true]
    )
    func nearSingularAffineAndSubUlpBoxesRenderSafely(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        for transform in ["scaleX(1e-9)", "scaleX(1e-20) scaleY(1e9)"] {
            let image = try render(
                "<div></div>",
                css: """
                    body { margin: 0; background: white; }
                    div { width: 100px; height: 100px; background: rgb(255, 0, 0);
                          transform: \(transform); }
                    """,
                size: CGSize(width: 100, height: 100),
                metal: metal
            )
            #expect(image.width == 100)
            #expect(image.height == 100)
        }

        let subUlp = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { position: absolute; left: 100px; top: 10px; width: 1e-16px; height: 20px;
                      background: rgb(255, 0, 0); opacity: 0.5; }
                """,
            size: CGSize(width: 120, height: 40),
            metal: metal
        )
        #expect(pixel(subUlp, x: 100, y: 20) == [255, 255, 255, 255])
    }

    @Test(
        "clip-path clips the filtered output rather than allowing blur or shadow to bleed outside",
        arguments: [false, true]
    )
    func clipPathClipsFilteredOutputAtBoundary(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let blurred = try render(
            "<div></div>",
            css: """
                body { margin: 0; background: white; }
                div { width: 60px; height: 60px; background: rgb(255, 0, 0);
                      clip-path: inset(10px); filter: blur(8px); }
                """,
            size: CGSize(width: 60, height: 60),
            metal: metal
        )
        // Pixels outside clip-path inset(10px) ([10, 50) x [10, 50)) stay pure white.
        #expect(pixel(blurred, x: 5, y: 30) == [255, 255, 255, 255])
        #expect(pixel(blurred, x: 9, y: 30) == [255, 255, 255, 255])
        #expect(pixel(blurred, x: 51, y: 30) == [255, 255, 255, 255])
        #expect(pixel(blurred, x: 30, y: 5) == [255, 255, 255, 255])
        // Just inside the clip boundary, the full 60x60 box was blurred before clipping so it stays strongly red.
        let insideEdge = pixel(blurred, x: 12, y: 30)
        #expect(insideEdge[0] == 255 && insideEdge[1] < 40 && insideEdge[2] < 40)

        let shadowed = try render(
            "<div class='outer'><div class='inner'></div></div>",
            css: """
                body { margin: 0; background: white; }
                .outer { position: relative; width: 60px; height: 60px;
                         clip-path: inset(10px);
                         filter: drop-shadow(20px 0px 0px rgb(255, 0, 0)); }
                .inner { position: absolute; left: 15px; top: 20px; width: 20px; height: 20px;
                         background: rgb(0, 0, 255); }
                """,
            size: CGSize(width: 70, height: 60),
            metal: metal
        )
        // Original blue child inside clip.
        #expect(pixel(shadowed, x: 25, y: 30) == [0, 0, 255, 255])
        // Red drop-shadow inside clip ([35, 50)).
        #expect(pixel(shadowed, x: 42, y: 30) == [255, 0, 0, 255])
        // Red drop-shadow past the right clip boundary (x = 50) is clipped to white.
        #expect(pixel(shadowed, x: 52, y: 30) == [255, 255, 255, 255])
    }

    @Test(arguments: [false, true]) func offsetBlurredDropShadowPreservesTrailingHaloAndLargeBlurMatchesMetal(
        metal: Bool
    ) throws {
        // Trailing blur halo of an offset blurred drop-shadow (CSS x = 35..39) must not be hard-clipped.
        let halo = try render(
            "<div class='box'></div>",
            css: """
                body { margin: 0; background: white; }
                .box { position: absolute; left: 10px; top: 10px; width: 20px; height: 20px;
                       background: rgb(255, 0, 0); filter: drop-shadow(30px 0px 10px rgb(0, 0, 0)); }
                """,
            size: CGSize(width: 120, height: 60),
            metal: metal
        )
        let trailingHalo = pixel(halo, x: 38, y: 20)
        // Smooth dark gray blur halo (not pure white 255, not opaque black 0).
        #expect(trailingHalo[0] < 220 && trailingHalo[0] > 80)

        // Large blur (sigma = 40 > directGaussianMaxSigma) preserves center energy on both CPU and Metal.
        let largeBlur = try render(
            "<div class='big'></div>",
            css: """
                body { margin: 0; background: white; }
                .big { width: 40px; height: 40px; background: rgb(255, 0, 0); filter: blur(40px); }
                """,
            size: CGSize(width: 40, height: 40),
            metal: metal
        )
        let center = pixel(largeBlur, x: 20, y: 20)
        // Center red-over-white alpha ~0.147 -> green/blue ~217 (not collapsed to ~249).
        #expect(center[0] == 255 && center[1] < 230 && center[1] > 190)
    }

    @Test(
        "text-shadow paints glyph-shaped shadows beneath the text, first shadow on top",
        arguments: [false, true]
    )
    func textShadowPaintsGlyphShapesBeneathText(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let size = CGSize(width: 60, height: 200)
        func text(_ style: String) throws -> [UInt8] {
            try rgbaBytes(
                render(
                    "<p>H</p>",
                    css: """
                        body { margin: 0; background: white; }
                        p { margin: 0; font: 40px/50px Helvetica; \(style) }
                        """,
                    size: size,
                    metal: metal
                )
            )
        }
        func rows(_ bytes: [UInt8], _ range: Range<Int>) -> ArraySlice<UInt8> {
            let stride = Int(size.width) * 4
            return bytes[(range.lowerBound * stride)..<(range.upperBound * stride)]
        }
        let plain = try text("color: black")
        let moved = try text("color: blue; position: relative; top: 60px")
        let blank = try text("color: transparent")

        // A sharp shadow is the glyph repainted at the offset, below the text.
        let shadowed = try text("color: black; text-shadow: 0 60px blue")
        #expect(rows(shadowed, 0..<60) == rows(plain, 0..<60))
        #expect(rows(shadowed, 60..<120) == rows(moved, 60..<120))
        #expect(rows(shadowed, 0..<60) != rows(blank, 0..<60))

        // The glyph shape casts the shadow, whatever the text's own alpha.
        for color in ["transparent", "rgba(0, 0, 0, 0.25)"] {
            let faint = try text("color: \(color); text-shadow: blue 0 60px")
            #expect(rows(faint, 60..<120) == rows(moved, 60..<120))
        }

        // The first shadow is on top, and no shadow casts another.
        let stacked = try text("color: black; text-shadow: 0 60px blue, 0 60px red, 0 120px green")
        let solid: [UInt8] = [0, 0, 255, 255]
        let covered = stride(from: 0, to: moved.count, by: 4).filter { Array(moved[$0..<($0 + 4)]) == solid }
        #expect(!covered.isEmpty)
        #expect(covered.allSatisfy { Array(stacked[$0..<($0 + 4)]) == solid })
        #expect(rows(stacked, 180..<200) == rows(blank, 180..<200))
        #expect(rows(stacked, 120..<180) != rows(blank, 120..<180))

        // A blur radius softens the shadow beyond the glyph's sharp edges.
        let blurred = try text("color: black; text-shadow: 0 60px 8px blue")
        #expect(rows(blurred, 0..<50) == rows(plain, 0..<50))
        #expect(rows(blurred, 60..<120) != rows(moved, 60..<120))
        #expect(rows(blurred, 60..<120) != rows(blank, 60..<120))

        // Omitted color defaults to currentcolor; `none` and negative blur cast no shadow.
        let inheritedColor = try text("color: blue; text-shadow: 0 60px")
        #expect(rows(inheritedColor, 60..<120) == rows(moved, 60..<120))
        for ignored in [
            "none", "0 60px -2px blue", "0 60px 0 4px blue",
            "0 60px blue,", ", 0 60px blue", "0 60px blue, , 0 80px red",
        ] {
            let result = try text("color: black; text-shadow: \(ignored)")
            #expect(result == plain)
        }

        // Semi-transparent shadow with text decoration isolates the silhouette
        // so glyph and underline cast one uniform shadow without double-blending.
        let underlined = try text(
            "color: black; text-decoration: underline; text-shadow: 0 60px rgba(0, 0, 255, 0.5)"
        )
        #expect(rows(underlined, 60..<120) != rows(blank, 60..<120))
        let maxBlueShadowAlpha =
            stride(from: 60 * Int(size.width) * 4, to: 120 * Int(size.width) * 4, by: 4)
            .map { 255 - Int(underlined[$0]) }
            .max() ?? 0
        #expect(maxBlueShadowAlpha > 110 && maxBlueShadowAlpha < 140)
    }

    @Test("clip-path: url(#id) and mask: url(#id) apply inline SVG clipPath and mask definitions")
    func svgClipPathAndMaskReferences() throws {
        let html = """
            <svg width="0" height="0" style="position:absolute">
              <defs>
                <clipPath id="ClipUser">
                  <rect x="0" y="0" width="10" height="20"/>
                  <rect x="10" y="10" width="10" height="10"/>
                </clipPath>
                <clipPath id="ClipBBox" clipPathUnits="objectBoundingBox">
                  <rect x="0.5" y="0" width="0.5" height="0.5"/>
                </clipPath>
                <clipPath id="ClipCycle">
                  <use href="#ClipCycle"/>
                  <rect x="0" y="0" width="10" height="20"/>
                </clipPath>
                <mask id="MaskLum" maskUnits="userSpaceOnUse" x="0" y="0" width="20" height="20">
                  <rect x="0" y="0" width="10" height="20" fill="white"/>
                  <rect x="10" y="0" width="10" height="10" fill="#808080"/>
                  <rect x="10" y="10" width="10" height="10" fill="black"/>
                </mask>
                <mask id="MaskBBox" maskContentUnits="objectBoundingBox">
                  <rect x="0" y="0.5" width="0.5" height="0.5" fill="white"/>
                </mask>
                <mask id="MaskAlpha" mask-type="alpha" maskUnits="userSpaceOnUse" x="0" y="0" width="20" height="20">
                  <rect x="0" y="0" width="10" height="20" fill="black"/>
                </mask>
                <mask id="MaskCycle" maskUnits="userSpaceOnUse" x="0" y="0" width="20" height="20">
                  <use href="#MaskCycle"/>
                  <rect x="0" y="0" width="10" height="20" fill="white"/>
                </mask>
              </defs>
            </svg>
            <div class="box" style="left:0; clip-path:url(#ClipUser)"></div>
            <div class="box" style="left:20px; clip-path:url(#ClipBBox)"></div>
            <div class="box" style="left:40px; clip-path:url(#clipuser)"></div>
            <div class="box" style="left:60px; clip-path:url(#ClipCycle)"></div>
            <div class="box" style="left:0; top:20px; mask:url(#MaskLum)"></div>
            <div class="box" style="left:20px; top:20px; mask-image:url(#MaskBBox)"></div>
            <div class="box" style="left:40px; top:20px; mask:url(#MaskAlpha)"></div>
            <div class="box" style="left:60px; top:20px; mask:url(#MaskCycle)"></div>
            """
        let css = """
            body { margin: 0; background: white }
            .box { position: absolute; top: 0; width: 20px; height: 20px; background: rgb(255, 0, 0) }
            """
        let size = CGSize(width: 80, height: 40)
        let red: [UInt8] = [255, 0, 0, 255]
        let white: [UInt8] = [255, 255, 255, 255]

        func verify(_ img: CGImage) {
            // clip-path: url(#ClipUser) (userSpaceOnUse, two rects)
            #expect(pixel(img, x: 5, y: 5) == red)
            #expect(pixel(img, x: 15, y: 5) == white)
            #expect(pixel(img, x: 15, y: 15) == red)

            // clip-path: url(#ClipBBox) (objectBoundingBox, top-right quadrant)
            #expect(pixel(img, x: 25, y: 5) == white)
            #expect(pixel(img, x: 35, y: 5) == red)
            #expect(pixel(img, x: 35, y: 15) == white)

            // Case-sensitive ID mismatch (#clipuser != #ClipUser) leaves element unclipped
            #expect(pixel(img, x: 55, y: 5) == red)

            // Recursive <use href="#ClipCycle"> terminates cleanly and still clips
            #expect(pixel(img, x: 65, y: 5) == red)
            #expect(pixel(img, x: 75, y: 5) == white)

            // mask: url(#MaskLum) (luminance: white=opaque, gray=partial, black=transparent)
            #expect(pixel(img, x: 5, y: 25) == red)
            let grayMasked = pixel(img, x: 15, y: 25)
            #expect(grayMasked[0] == 255 && grayMasked[1] > 150 && grayMasked[1] < 240)
            #expect(pixel(img, x: 15, y: 35) == white)

            // mask-image: url(#MaskBBox) (maskContentUnits="objectBoundingBox", bottom-left quadrant)
            #expect(pixel(img, x: 25, y: 25) == white)
            #expect(pixel(img, x: 25, y: 35) == red)
            #expect(pixel(img, x: 35, y: 35) == white)

            // mask: url(#MaskAlpha) (mask-type="alpha": opaque black masks in!)
            #expect(pixel(img, x: 45, y: 25) == red)
            #expect(pixel(img, x: 55, y: 25) == white)

            // Recursive <use href="#MaskCycle"> terminates cleanly and still masks
            #expect(pixel(img, x: 65, y: 25) == red)
            #expect(pixel(img, x: 75, y: 25) == white)
        }

        verify(try render(html, css: css, size: size, metal: false))
        if MTLCreateSystemDefaultDevice() != nil {
            verify(try render(html, css: css, size: size, metal: true))
        }
    }

    @Test("HTML filter: url(#id) resolves SVG filters with Software and Metal parity")
    func htmlSVGFilterURLAndParity() throws {
        let size = CGSize(width: 120, height: 60)
        let html = """
            <svg width="0" height="0" style="position:absolute">
              <defs>
                <filter id="Swap">
                  <feColorMatrix type="matrix" values="0 0 0 0 0  0 0 0 0 0  1 0 0 0 0  0 0 0 1 0"/>
                </filter>
                <filter id="Off" x="0" y="0" width="250%" height="150%">
                  <feOffset dx="20" dy="0"/>
                </filter>
                <filter id="Shadow" x="-20%" y="-20%" width="250%" height="250%">
                  <feDropShadow dx="12" dy="0" stdDeviation="0" flood-color="blue" flood-opacity="1"/>
                </filter>
                <filter id="Empty"></filter>
              </defs>
            </svg>
            <div id="swap"></div>
            <div id="off"></div>
            <div id="shadow"></div>
            <div id="missing"></div>
            <div id="wrongcase"></div>
            <div id="empty"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; width: 10px; height: 10px; background: red; }
            #swap { left: 5px; top: 5px; filter: url(#Swap); }
            #off { left: 5px; top: 20px; filter: url(#Off); }
            #shadow { left: 5px; top: 40px; filter: url(#Shadow); }
            #missing { left: 60px; top: 5px; filter: url(#DoesNotExist); }
            #wrongcase { left: 80px; top: 5px; filter: url(#swap); }
            #empty { left: 100px; top: 5px; filter: url(#Empty); }
            """
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let white: [UInt8] = [255, 255, 255, 255]

        func verify(_ img: CGImage) {
            // #Swap maps red -> blue.
            #expect(pixel(img, x: 10, y: 10) == blue)
            // #Off (objectBoundingBox width="250%") shifts [5..15) to [25..35), clipped at x=30.
            #expect(pixel(img, x: 10, y: 25) == white)
            #expect(pixel(img, x: 27, y: 25) == red)
            #expect(pixel(img, x: 32, y: 25) == white)
            // #Shadow keeps red box and paints blue shadow at x + 12.
            #expect(pixel(img, x: 10, y: 45) == red)
            #expect(pixel(img, x: 22, y: 45) == blue)
            // Missing ID and case mismatch are no-ops.
            #expect(pixel(img, x: 65, y: 10) == red)
            #expect(pixel(img, x: 85, y: 10) == red)
            // Empty <filter> yields transparent output (shows white page background).
            #expect(pixel(img, x: 105, y: 10) == white)
        }

        let software = try render(html, css: css, size: size, metal: false)
        verify(software)
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try render(html, css: css, size: size, metal: true)
            verify(metal)
            #expect(maxChannelDifference(software, metal) == 0)
        }
    }

    @Test("SVG feMorphology, feTile, and feConvolveMatrix render accurately with Software and Metal parity")
    func svgFilterMorphologyTileConvolve() throws {
        let size = CGSize(width: 140, height: 80)
        let html = """
            <svg width="0" height="0" style="position:absolute">
              <defs>
                <filter id="Dilate" x="-50%" y="-50%" width="200%" height="200%">
                  <feMorphology operator="dilate" radius="2"/>
                </filter>
                <filter id="Erode" x="-20%" y="-20%" width="140%" height="140%">
                  <feMorphology operator="erode" radius="2"/>
                </filter>
                <filter id="NegRadius" x="0" y="0" width="100%" height="100%">
                  <feMorphology operator="dilate" radius="-2"/>
                </filter>
                <filter id="Tile" x="0" y="0" width="100%" height="100%">
                  <feFlood x="0" y="0" width="5" height="10" flood-color="red" result="r"/>
                  <feFlood x="5" y="0" width="5" height="10" flood-color="blue" result="b"/>
                  <feMerge x="0" y="0" width="10" height="10" result="pair">
                    <feMergeNode in="r"/>
                    <feMergeNode in="b"/>
                  </feMerge>
                  <feTile in="pair"/>
                </filter>
                <filter id="TileZero" x="0" y="0" width="100%" height="100%">
                  <feFlood x="0" y="0" width="0" height="10" flood-color="red" result="empty"/>
                  <feTile in="empty"/>
                </filter>
                <filter id="Invert" x="0" y="0" width="100%" height="100%">
                  <feConvolveMatrix order="1 1" kernelMatrix="-1" divisor="1" bias="1" preserveAlpha="true"/>
                </filter>
                <filter id="EdgeNone" x="-20%" y="-20%" width="140%" height="140%">
                  <feConvolveMatrix order="3" kernelMatrix="1 1 1 1 1 1 1 1 1" edgeMode="none"/>
                </filter>
                <filter id="EdgeDup" x="0" y="0" width="100%" height="100%">
                  <feConvolveMatrix order="3" kernelMatrix="1 1 1 1 1 1 1 1 1" edgeMode="duplicate"/>
                </filter>
                <filter id="EdgeWrap" x="0" y="0" width="100%" height="100%">
                  <feConvolveMatrix order="3" kernelMatrix="0 0 0 0 0 1 0 0 0" targetX="1" targetY="1" edgeMode="wrap"/>
                </filter>
                <filter id="BadKernel" x="0" y="0" width="100%" height="100%">
                  <feConvolveMatrix order="3" kernelMatrix="1 2" divisor="0"/>
                </filter>
              </defs>
            </svg>
            <div id="dilate"></div>
            <div id="erode"></div>
            <div id="negradius"></div>
            <div id="tile"></div>
            <div id="tilezero"></div>
            <div id="invert"></div>
            <div id="edgenone"></div>
            <div id="edgedup"></div>
            <div id="edgewrap"></div>
            <div id="badkernel"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; width: 10px; height: 10px; background: red; }
            #dilate { left: 10px; top: 10px; filter: url(#Dilate); }
            #erode { left: 30px; top: 10px; filter: url(#Erode); }
            #negradius { left: 50px; top: 10px; filter: url(#NegRadius); }
            #tile { left: 70px; top: 10px; width: 20px; height: 10px; filter: url(#Tile); }
            #tilezero { left: 100px; top: 10px; filter: url(#TileZero); }
            #invert { left: 10px; top: 40px; filter: url(#Invert); }
            #edgenone { left: 30px; top: 40px; filter: url(#EdgeNone); }
            #edgedup { left: 50px; top: 40px; filter: url(#EdgeDup); }
            #edgewrap { left: 70px; top: 40px; background: linear-gradient(to right, blue 50%, red 50%); filter: url(#EdgeWrap); }
            #badkernel { left: 95px; top: 40px; filter: url(#BadKernel); }
            """
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let cyan: [UInt8] = [0, 255, 255, 255]
        let white: [UInt8] = [255, 255, 255, 255]

        func verify(_ img: CGImage) {
            // Dilate expands [10..20, 10..20] by 2px to [8..22, 8..22].
            #expect(pixel(img, x: 9, y: 15) == red)
            #expect(pixel(img, x: 21, y: 15) == red)
            #expect(pixel(img, x: 7, y: 15) == white)

            // Erode shrinks [30..40, 10..20] by 2px to [32..38, 12..18].
            #expect(pixel(img, x: 35, y: 15) == red)
            #expect(pixel(img, x: 30, y: 15) == white)
            #expect(pixel(img, x: 39, y: 15) == white)

            // Negative radius is a no-op.
            #expect(pixel(img, x: 55, y: 15) == red)
            #expect(pixel(img, x: 49, y: 15) == white)

            // Tile repeats the 10px [red(5), blue(5)] strip across the 20px box.
            #expect(pixel(img, x: 72, y: 15) == red)
            #expect(pixel(img, x: 77, y: 15) == blue)
            #expect(pixel(img, x: 82, y: 15) == red)
            #expect(pixel(img, x: 87, y: 15) == blue)

            // Zero-width tile source produces transparent output (shows white page).
            #expect(pixel(img, x: 105, y: 15) == white)

            // Invert kernel with bias=1 and preserveAlpha=true turns red into opaque cyan.
            #expect(pixel(img, x: 15, y: 45) == cyan)

            // edgeMode="none" dims/fades edge pixel against transparent out-of-bounds vs duplicate staying solid red.
            let edgeNone = pixel(img, x: 30, y: 40)
            #expect(edgeNone[0] == 255 && edgeNone[1] > 50 && edgeNone[1] < 220)
            #expect(pixel(img, x: 50, y: 40) == red)

            // W3C Filter Effects 1 §15.13 flips the kernel 180°: weight at (2, 1) samples offset -1 (shifts right).
            // Leftmost column wraps from rightmost red; x=75 samples x=74 (blue).
            #expect(pixel(img, x: 70, y: 45) == red)
            #expect(pixel(img, x: 75, y: 45) == blue)

            // Invalid kernelMatrix length / divisor=0 safely passes input through unchanged.
            #expect(pixel(img, x: 100, y: 45) == red)
        }

        let software = try render(html, css: css, size: size, metal: false)
        verify(software)
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try render(html, css: css, size: size, metal: true)
            verify(metal)
            #expect(maxChannelDifference(software, metal) == 0)
        }
    }

    @Test(
        "SVG feComponentTransfer, feTurbulence, and feDisplacementMap render accurately with Software and Metal parity"
    )
    func svgFilterComponentTransferTurbulenceDisplacement() throws {
        let size = CGSize(width: 160, height: 100)
        let html = """
            <svg width="0" height="0" style="position:absolute">
              <defs>
                <filter id="CTLinear" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer>
                    <feFuncR type="linear" slope="-1" intercept="1"/>
                    <feFuncG type="linear" slope="0" intercept="0.5"/>
                    <feFuncB type="identity"/>
                    <feFuncA type="linear" slope="0" intercept="1"/>
                  </feComponentTransfer>
                </filter>
                <filter id="CTTable" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer>
                    <feFuncR type="table" tableValues="0 1"/>
                    <feFuncG type="table" tableValues="0.5"/>
                    <feFuncB type="table" tableValues=""/>
                  </feComponentTransfer>
                </filter>
                <filter id="CTDiscrete" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer>
                    <feFuncR type="discrete" tableValues="0 0.5 1"/>
                    <feFuncG type="discrete" tableValues="0 1"/>
                    <feFuncB type="discrete" tableValues=""/>
                  </feComponentTransfer>
                </filter>
                <filter id="CTGamma" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer>
                    <feFuncR type="gamma" amplitude="1" exponent="2" offset="0"/>
                    <feFuncG type="gamma" amplitude="1" exponent="-1" offset="0"/>
                    <feFuncB type="gamma" amplitude="0" exponent="-1" offset="0.5"/>
                  </feComponentTransfer>
                </filter>
                <filter id="TurbA" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="turbulence" baseFrequency="0.1" numOctaves="2" seed="3"/>
                </filter>
                <filter id="TurbB" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="turbulence" baseFrequency="0.1" numOctaves="2" seed="7"/>
                </filter>
                <filter id="Fractal" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="fractalNoise" baseFrequency="0.08" numOctaves="2" seed="3" stitchTiles="stitch"/>
                </filter>
                <filter id="TurbNeg" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="turbulence" baseFrequency="-0.1" numOctaves="2" seed="1"/>
                </filter>
                <filter id="TurbFractalNeg" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="fractalNoise" baseFrequency="-0.1" numOctaves="2" seed="1"/>
                </filter>
                <filter id="TurbExtreme" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="turbulence" baseFrequency="1e20" numOctaves="1e30" seed="1"/>
                </filter>
                <filter id="TurbZeroOct" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="fractalNoise" baseFrequency="0.1" numOctaves="0" seed="1"/>
                </filter>
                <filter id="DispPos" x="-50%" y="-50%" width="200%" height="200%">
                  <feFlood flood-color="rgb(255,0,0)" result="map"/>
                  <feDisplacementMap in="SourceGraphic" in2="map" scale="12" xChannelSelector="R" yChannelSelector="A"/>
                </filter>
                <filter id="DispNeg" x="-50%" y="-50%" width="200%" height="200%">
                  <feFlood flood-color="rgb(255,0,0)" result="map"/>
                  <feDisplacementMap in="SourceGraphic" in2="map" scale="-12" xChannelSelector="R" yChannelSelector="A"/>
                </filter>
                <filter id="DispZero" x="0" y="0" width="100%" height="100%">
                  <feFlood flood-color="rgb(255,0,0)" result="map"/>
                  <feDisplacementMap in="SourceGraphic" in2="map" scale="0" xChannelSelector="R" yChannelSelector="B"/>
                </filter>
                <filter id="DispBlack" x="-50%" y="-50%" width="200%" height="200%">
                  <feFlood flood-color="rgb(0,0,0)" result="map"/>
                  <feDisplacementMap in="SourceGraphic" in2="map" scale="12" xChannelSelector="R" yChannelSelector="A"/>
                </filter>
              </defs>
            </svg>
            <div id="ctlinear"></div>
            <div id="cttable"></div>
            <div id="ctdiscrete"></div>
            <div id="ctgamma"></div>
            <div id="turba"></div>
            <div id="turbb"></div>
            <div id="fractal"></div>
            <div id="turbneg"></div>
            <div id="turbfractalneg"></div>
            <div id="turbextreme"></div>
            <div id="turbzero"></div>
            <div id="disppos"></div>
            <div id="dispneg"></div>
            <div id="dispzero"></div>
            <div id="dispblack"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; width: 16px; height: 16px; }
            #ctlinear { left: 4px; top: 4px; background: rgba(255, 0, 0, 0); filter: url(#CTLinear); }
            #cttable { left: 24px; top: 4px; background: rgb(128, 0, 64); filter: url(#CTTable); }
            #ctdiscrete { left: 44px; top: 4px; background: rgb(128, 200, 64); filter: url(#CTDiscrete); }
            #ctgamma { left: 64px; top: 4px; background: rgb(128, 0, 0); filter: url(#CTGamma); }
            #turba { left: 4px; top: 28px; width: 20px; height: 20px; filter: url(#TurbA); }
            #turbb { left: 28px; top: 28px; width: 20px; height: 20px; filter: url(#TurbB); }
            #fractal { left: 52px; top: 28px; width: 20px; height: 20px; filter: url(#Fractal); }
            #turbneg { left: 76px; top: 28px; width: 20px; height: 20px; filter: url(#TurbNeg); }
            #turbfractalneg { left: 124px; top: 28px; width: 16px; height: 16px; filter: url(#TurbFractalNeg); }
            #turbextreme { left: 142px; top: 28px; width: 14px; height: 14px; filter: url(#TurbExtreme); }
            #turbzero { left: 100px; top: 28px; width: 20px; height: 20px; filter: url(#TurbZeroOct); }
            #disppos { left: 16px; top: 60px; width: 10px; height: 10px; background: blue; filter: url(#DispPos); }
            #dispneg { left: 46px; top: 60px; width: 10px; height: 10px; background: blue; filter: url(#DispNeg); }
            #dispzero { left: 76px; top: 60px; width: 10px; height: 10px; background: blue; filter: url(#DispZero); }
            #dispblack { left: 106px; top: 60px; width: 10px; height: 10px; background: blue; filter: url(#DispBlack); }
            """
        let blue: [UInt8] = [0, 0, 255, 255]
        let white: [UInt8] = [255, 255, 255, 255]

        func verify(_ img: CGImage) {
            // Linear turns transparent pixel into opaque rgb(255, 128, 0).
            let ctLin = pixel(img, x: 10, y: 10)
            #expect(ctLin[0] == 255 && ctLin[1] >= 127 && ctLin[1] <= 128 && ctLin[2] == 0 && ctLin[3] == 255)

            // Table keeps R≈128, sets constant G≈128 (single value), leaves B=64 (empty = identity).
            let ctTab = pixel(img, x: 30, y: 10)
            #expect(
                abs(Int(ctTab[0]) - 128) <= 2 && abs(Int(ctTab[1]) - 128) <= 2 && ctTab[2] == 64
                    && ctTab[3] == 255
            )

            // Discrete maps R=0.502 -> bin 1 (0.5 -> 128), G=0.784 -> bin 1 (1.0 -> 255), B=64 (empty = identity).
            let ctDisc = pixel(img, x: 50, y: 10)
            #expect(abs(Int(ctDisc[0]) - 128) <= 2 && ctDisc[1] == 255 && ctDisc[2] == 64 && ctDisc[3] == 255)

            // Gamma: R=(128/255)^2≈64, G=(0^-1)*1+0 -> clamped 255, B=amplitude 0 -> offset 128.
            let ctGam = pixel(img, x: 70, y: 10)
            #expect(
                abs(Int(ctGam[0]) - 64) <= 2 && ctGam[1] == 255 && abs(Int(ctGam[2]) - 128) <= 2
                    && ctGam[3] == 255
            )

            // Turbulence produces non-uniform noise and varies by seed.
            var turbASamples: Set<[UInt8]> = []
            var turbDiffCount = 0
            for dy in [4, 10, 16] {
                for dx in [4, 10, 16] {
                    let a = pixel(img, x: 4 + dx, y: 28 + dy)
                    let b = pixel(img, x: 28 + dx, y: 28 + dy)
                    turbASamples.insert(a)
                    if a != b { turbDiffCount += 1 }
                }
            }
            #expect(turbASamples.count > 1)
            #expect(turbDiffCount > 0)

            // FractalNoise with stitchTiles produces non-uniform output.
            var fractalSamples: Set<[UInt8]> = []
            for dy in [4, 10, 16] {
                for dx in [4, 10, 16] {
                    fractalSamples.insert(pixel(img, x: 52 + dx, y: 28 + dy))
                }
            }
            #expect(fractalSamples.count > 1)

            // Negative baseFrequency renders safely as transparent (shows white background) for both types.
            #expect(pixel(img, x: 86, y: 38) == white)
            #expect(pixel(img, x: 132, y: 36) == white)
            // Extreme baseFrequency and numOctaves do not trap.
            #expect(pixel(img, x: 149, y: 35) == white)

            // fractalNoise with numOctaves=0 produces neutral 0.5 gray composited over white (~191).
            let zeroOct = pixel(img, x: 110, y: 38)
            #expect(
                abs(Int(zeroOct[0]) - 191) <= 2 && abs(Int(zeroOct[1]) - 191) <= 2
                    && abs(Int(zeroOct[2]) - 191) <= 2
            )

            // DisplacementMap with R=1, A=1, scale=+12 shifts x=[16..26) left by 6px to [10..20), y up by 6px to [54..64).
            #expect(pixel(img, x: 12, y: 56) == blue)
            #expect(pixel(img, x: 24, y: 68) == white)

            // Negative scale=-12 shifts x=[46..56) right by 6px to [52..62), y down by 6px to [66..76).
            #expect(pixel(img, x: 58, y: 72) == blue)
            #expect(pixel(img, x: 48, y: 62) == white)

            // Zero scale leaves source box in place.
            #expect(pixel(img, x: 80, y: 65) == blue)

            // Black map (R=0, A=1, scale=+12) shifts x=[106..116) right by 6px to [112..122), y up by 6px to [54..64).
            #expect(pixel(img, x: 118, y: 56) == blue)
            #expect(pixel(img, x: 108, y: 68) == white)
        }

        let software = try render(html, css: css, size: size, metal: false)
        verify(software)
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try render(html, css: css, size: size, metal: true)
            verify(metal)
            #expect(maxChannelDifference(software, metal) == 0)
        }
    }

    @Test(
        "root color-scheme resolves default canvas color and composites body backgrounds",
        arguments: [false, true]
    )
    func rootColorSchemeDefaultCanvas(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let size = CGSize(width: 20, height: 20)
        let darkCanvas: [UInt8] = [18, 18, 18, 255]
        let whiteCanvas: [UInt8] = [255, 255, 255, 255]

        // 1. :root { color-scheme: dark } paints dark Canvas (#121212) matching system `Canvas`.
        let dark = try render(
            "<div class='swatch'></div>",
            css: """
                :root { color-scheme: dark; }
                body { margin: 0; }
                .swatch { width: 10px; height: 10px; background: Canvas; }
                """,
            size: size,
            metal: metal
        )
        #expect(pixel(dark, x: 15, y: 15) == darkCanvas)
        #expect(pixel(dark, x: 5, y: 5) == pixel(dark, x: 15, y: 15))

        let metadata = "<meta name='color-scheme' content='dark'><div></div>"
        let swatch = "body { margin: 0 } div { width: 10px; height: 10px; background: currentColor }"
        let preferred = try render(metadata, css: swatch, size: size, metal: metal)
        #expect(pixel(preferred, x: 15, y: 15) == darkCanvas)
        #expect(pixel(preferred, x: 5, y: 5) == whiteCanvas)
        let link = try render(
            "<a href='/item'></a>",
            css: """
                html { color-scheme: dark }
                body { margin: 0 }
                a { display: block; height: 10px; background: currentColor }
                """,
            size: size,
            metal: metal
        )
        #expect(pixel(link, x: 5, y: 5) == [158, 158, 255, 255])
        let overridden = try render(
            metadata,
            css: swatch + ":root { color-scheme: light; color: red }",
            size: size,
            metal: metal
        )
        #expect(pixel(overridden, x: 15, y: 15) == whiteCanvas)
        #expect(pixel(overridden, x: 5, y: 5) == [255, 0, 0, 255])

        // 2. :root { color-scheme: light } and `light dark` (under light preference) stay white.
        for scheme in ["light", "light dark", "normal"] {
            let light = try render(
                "",
                css: ":root { color-scheme: \(scheme); } body { margin: 0; }",
                size: size,
                metal: metal
            )
            #expect(pixel(light, x: 10, y: 10) == whiteCanvas)
        }

        // 3. Explicit opaque body background overrides dark canvas.
        let explicit = try render(
            "",
            css: ":root { color-scheme: dark; } body { margin: 0; background: rgb(10, 20, 30); }",
            size: size,
            metal: metal
        )
        #expect(pixel(explicit, x: 10, y: 10) == [10, 20, 30, 255])

        // 4. Semi-transparent body background composites over dark canvas base.
        let translucent = try render(
            "",
            css: ":root { color-scheme: dark; } body { margin: 0; background: rgba(255, 0, 0, 0.5); }",
            size: size,
            metal: metal
        )
        let blended = pixel(translucent, x: 10, y: 10)
        #expect(blended[0] >= 134 && blended[0] <= 139)
        #expect(blended[1] >= 7 && blended[1] <= 11)
        #expect(blended[2] >= 7 && blended[2] <= 11)
        #expect(blended[3] == 255)

        // 5. color-scheme on <body> alone does not alter the root canvas color.
        let bodyOnly = try render(
            "",
            css: "body { margin: 0; color-scheme: dark; }",
            size: size,
            metal: metal
        )
        #expect(pixel(bodyOnly, x: 10, y: 10) == whiteCanvas)
    }

    @Test(
        "overflow-clip-margin selects visual box and expands overflow: clip without affecting hidden",
        arguments: [false, true]
    )
    func overflowClipMarginRendering(metal: Bool) throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let size = CGSize(width: 120, height: 80)

        // 1. Default overflow: clip clips at padding-box ([25, 75) x [25, 55));
        //    overflow-clip-margin: 10px expands to [15, 85) x [15, 65).
        let expanded = try render(
            "<div class='clip'><div class='fill'></div></div>",
            css: """
                body { margin: 0; background: white; }
                .clip { position: absolute; left: 20px; top: 20px; width: 40px; height: 20px;
                        padding: 5px; border: 5px solid transparent;
                        overflow: clip; overflow-clip-margin: 10px; }
                .fill { position: absolute; left: -20px; top: -20px; width: 100px; height: 80px;
                        background: rgb(255, 0, 0); }
                """,
            size: size,
            metal: metal
        )
        #expect(pixel(expanded, x: 18, y: 35) == [255, 0, 0, 255])
        #expect(pixel(expanded, x: 82, y: 35) == [255, 0, 0, 255])
        #expect(pixel(expanded, x: 12, y: 35) == [255, 255, 255, 255])
        #expect(pixel(expanded, x: 88, y: 35) == [255, 255, 255, 255])

        // 2. content-box clips strictly inside padding ([30, 70) x [30, 50)).
        let contentBox = try render(
            "<div class='clip'><div class='fill'></div></div>",
            css: """
                body { margin: 0; background: white; }
                .clip { position: absolute; left: 20px; top: 20px; width: 40px; height: 20px;
                        padding: 5px; border: 5px solid transparent;
                        overflow: clip; overflow-clip-margin: content-box; }
                .fill { position: absolute; left: -20px; top: -20px; width: 100px; height: 80px;
                        background: rgb(0, 128, 0); }
                """,
            size: size,
            metal: metal
        )
        #expect(pixel(contentBox, x: 35, y: 40) == [0, 128, 0, 255])
        #expect(pixel(contentBox, x: 27, y: 40) == [255, 255, 255, 255])

        // 3. border-box + 5px expands 5px past border edge ([15, 85)).
        let borderBox = try render(
            "<div class='clip'><div class='fill'></div></div>",
            css: """
                body { margin: 0; background: white; }
                .clip { position: absolute; left: 20px; top: 20px; width: 40px; height: 20px;
                        padding: 5px; border: 5px solid transparent;
                        overflow: clip; overflow-clip-margin: border-box 5px; }
                .fill { position: absolute; left: -20px; top: -20px; width: 100px; height: 80px;
                        background: rgb(0, 0, 255); }
                """,
            size: size,
            metal: metal
        )
        #expect(pixel(borderBox, x: 17, y: 35) == [0, 0, 255, 255])
        #expect(pixel(borderBox, x: 13, y: 35) == [255, 255, 255, 255])

        // 4. Negative length is rejected and overflow: hidden ignores overflow-clip-margin.
        let ignored = try render(
            "<div class='neg'><div class='fill'></div></div><div class='hid'><div class='fill'></div></div>",
            css: """
                body { margin: 0; background: white; }
                .neg { position: absolute; left: 20px; top: 10px; width: 20px; height: 20px;
                       overflow: clip; overflow-clip-margin: -10px; }
                .hid { position: absolute; left: 70px; top: 10px; width: 20px; height: 20px;
                       overflow: hidden; overflow-clip-margin: 15px; }
                .fill { position: absolute; left: -10px; top: 0; width: 40px; height: 20px;
                        background: rgb(255, 0, 0); }
                """,
            size: size,
            metal: metal
        )
        // Negative length leaves padding-box ([20, 40)) intact (not shrunk to empty).
        #expect(pixel(ignored, x: 30, y: 20) == [255, 0, 0, 255])
        #expect(pixel(ignored, x: 15, y: 20) == [255, 255, 255, 255])
        // overflow: hidden ignores overflow-clip-margin: 15px ([70, 90) stays clipped).
        #expect(pixel(ignored, x: 80, y: 20) == [255, 0, 0, 255])
        #expect(pixel(ignored, x: 65, y: 20) == [255, 255, 255, 255])
    }

    @Test(
        "SVG feDiffuseLighting and feSpecularLighting support distant, point, and spot lights with Software and Metal parity"
    )
    func svgFilterLightingPrimitives() throws {
        let size = CGSize(width: 180, height: 100)
        let html = """
            <svg width="0" height="0" style="position:absolute">
              <defs>
                <filter id="DiffTop" x="0" y="0" width="100%" height="100%">
                  <feDiffuseLighting diffuseConstant="1" surfaceScale="1" lighting-color="rgb(200, 100, 50)">
                    <feDistantLight azimuth="0" elevation="90"/>
                  </feDiffuseLighting>
                </filter>
                <filter id="DiffAngle" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feDiffuseLighting diffuseConstant="1" surfaceScale="1" lighting-color="white">
                    <feDistantLight azimuth="0" elevation="30"/>
                  </feDiffuseLighting>
                </filter>
                <filter id="DiffBump" x="-20%" y="-20%" width="140%" height="140%">
                  <feGaussianBlur in="SourceAlpha" stdDeviation="2" result="blur"/>
                  <feDiffuseLighting in="blur" surfaceScale="6" diffuseConstant="1" lighting-color="white">
                    <feDistantLight azimuth="0" elevation="45"/>
                  </feDiffuseLighting>
                </filter>
                <filter id="DiffPoint" x="0" y="0" width="100%" height="100%">
                  <feDiffuseLighting surfaceScale="1" diffuseConstant="1" lighting-color="white">
                    <fePointLight x="5" y="10" z="5"/>
                  </feDiffuseLighting>
                </filter>
                <filter id="DiffSpot" x="0" y="0" width="100%" height="100%">
                  <feDiffuseLighting surfaceScale="1" diffuseConstant="1" lighting-color="white">
                    <feSpotLight x="10" y="10" z="10" pointsAtX="10" pointsAtY="10" pointsAtZ="0"
                                 specularExponent="1" limitingConeAngle="30"/>
                  </feDiffuseLighting>
                </filter>
                <filter id="SpecDistant" x="0" y="0" width="100%" height="100%">
                  <feSpecularLighting surfaceScale="1" specularConstant="1" specularExponent="8" lighting-color="rgb(0, 128, 255)">
                    <feDistantLight azimuth="0" elevation="90"/>
                  </feSpecularLighting>
                </filter>
                <filter id="SpecPoint" x="0" y="0" width="100%" height="100%">
                  <feSpecularLighting surfaceScale="1" specularConstant="1" specularExponent="20" lighting-color="white">
                    <fePointLight x="10" y="10" z="10"/>
                  </feSpecularLighting>
                </filter>
                <filter id="SpecSpot" x="0" y="0" width="100%" height="100%">
                  <feSpecularLighting surfaceScale="1" specularConstant="1" specularExponent="10" lighting-color="red">
                    <feSpotLight x="10" y="10" z="10" pointsAtX="10" pointsAtY="10" pointsAtZ="0"
                                 specularExponent="2" limitingConeAngle="25"/>
                  </feSpecularLighting>
                </filter>
                <filter id="DiffNoLight" x="0" y="0" width="100%" height="100%">
                  <feDiffuseLighting diffuseConstant="1"/>
                </filter>
                <filter id="DiffExtreme" x="0" y="0" width="100%" height="100%">
                  <feDiffuseLighting surfaceScale="1e200" diffuseConstant="1e200" lighting-color="white">
                    <feSpotLight x="10" y="10" z="10" pointsAtX="10" pointsAtY="10" pointsAtZ="10"
                                 specularExponent="1e200" limitingConeAngle="1e200"/>
                  </feDiffuseLighting>
                </filter>
              </defs>
            </svg>
            <div id="difftop"></div>
            <div id="diffangle"></div>
            <div id="diffbump"></div>
            <div id="diffpoint"></div>
            <div id="diffspot"></div>
            <div id="specdist"></div>
            <div id="specpoint"></div>
            <div id="specspot"></div>
            <div id="diffnolight"></div>
            <div id="diffextreme"></div>
            """
        let css = """
            body { margin: 0; background: rgb(20, 20, 20); }
            div { position: absolute; width: 20px; height: 20px; background: black; }
            #difftop { left: 10px; top: 10px; filter: url(#DiffTop); }
            #diffangle { left: 40px; top: 10px; filter: url(#DiffAngle); }
            #diffbump { left: 70px; top: 10px; filter: url(#DiffBump); }
            #diffpoint { left: 100px; top: 10px; filter: url(#DiffPoint); }
            #diffspot { left: 130px; top: 10px; filter: url(#DiffSpot); }
            #specdist { left: 10px; top: 50px; filter: url(#SpecDistant); }
            #specpoint { left: 40px; top: 50px; filter: url(#SpecPoint); }
            #specspot { left: 70px; top: 50px; filter: url(#SpecSpot); }
            #diffnolight { left: 100px; top: 50px; filter: url(#DiffNoLight); }
            #diffextreme { left: 130px; top: 50px; filter: url(#DiffExtreme); }
            """

        let bg: [UInt8] = [20, 20, 20, 255]

        func verify(_ img: CGImage) {
            // Distant light straight overhead (elevation=90°) on flat surface: N·L = 1 -> lighting-color verbatim.
            let top = pixel(img, x: 20, y: 20)
            #expect(abs(Int(top[0]) - 200) <= 1 && abs(Int(top[1]) - 100) <= 1 && abs(Int(top[2]) - 50) <= 1)

            // Distant light at elevation=30° on flat surface: N·L = sin(30°) = 0.5 -> mid gray (~128).
            let angle = pixel(img, x: 50, y: 20)
            #expect(abs(Int(angle[0]) - 128) <= 2 && angle[0] == angle[1] && angle[1] == angle[2])

            // Blurred alpha bump with light from +X (azimuth=0°): right edge faces light (brighter than left edge).
            let bumpLeft = pixel(img, x: 70, y: 20)[0]
            let bumpRight = pixel(img, x: 89, y: 20)[0]
            #expect(bumpRight > bumpLeft + 40)

            // Point light near (5, 10, 5) relative to element origin: brighter under light than far right edge.
            let ptNear = pixel(img, x: 105, y: 20)[0]
            let ptFar = pixel(img, x: 118, y: 20)[0]
            #expect(ptNear > ptFar + 40)

            // Spot light centered at (10, 10) pointing down with 30° cone: center bright, far corner culled to black.
            let spotCenter = pixel(img, x: 140, y: 20)
            let spotOutside = pixel(img, x: 131, y: 11)
            #expect(spotCenter[0] > 230)
            #expect(spotOutside == [0, 0, 0, 255])

            // Specular distant light straight overhead: H = (0,0,1), N·H = 1 -> full lighting-color (0, 128, 255).
            let specDist = pixel(img, x: 20, y: 60)
            #expect(specDist[0] == 0 && abs(Int(specDist[1]) - 128) <= 1 && specDist[2] == 255)

            // Specular point light centered at (10, 10, 10): sharp highlight at center, dim at corners.
            let specPtCenter = pixel(img, x: 50, y: 60)[0]
            let specPtCorner = pixel(img, x: 41, y: 51)[0]
            #expect(specPtCenter > specPtCorner + 100)

            // Specular spot light in red: bright red center over dark gray bg, unlit corner shows bg (20,20,20).
            let specSpCenter = pixel(img, x: 80, y: 60)
            let specSpOutside = pixel(img, x: 71, y: 51)
            #expect(specSpCenter[0] > 230 && specSpCenter[1] < 5 && specSpCenter[2] < 5)
            #expect(specSpOutside == bg)

            // Missing light source child yields transparent output (shows page background).
            #expect(pixel(img, x: 110, y: 60) == bg)

            // Extreme finite inputs with degenerate spotlight axis do not trap and produce black.
            #expect(pixel(img, x: 140, y: 60) == [0, 0, 0, 255])
        }

        let software = try render(html, css: css, size: size, metal: false)
        verify(software)
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try render(html, css: css, size: size, metal: true)
            verify(metal)
            #expect(maxChannelDifference(software, metal) == 0)
        }
    }

    @Test(
        "SVG color-interpolation-filters defaults to linearRGB, honors sRGB and per-primitive overrides with Software and Metal parity"
    )
    func svgFilterColorInterpolationFiltersParity() throws {
        let size = CGSize(width: 180, height: 80)
        let html = """
            <svg width="0" height="0" style="position:absolute">
              <defs>
                <filter id="LinDefault" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer>
                    <feFuncR type="linear" slope="0" intercept="0.5"/>
                    <feFuncG type="linear" slope="0" intercept="0.5"/>
                    <feFuncB type="linear" slope="0" intercept="0.5"/>
                  </feComponentTransfer>
                </filter>
                <filter id="LinAuto" color-interpolation-filters="auto" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer>
                    <feFuncR type="linear" slope="0" intercept="0.5"/>
                    <feFuncG type="linear" slope="0" intercept="0.5"/>
                    <feFuncB type="linear" slope="0" intercept="0.5"/>
                  </feComponentTransfer>
                </filter>
                <filter id="SRGBFilter" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer>
                    <feFuncR type="linear" slope="0" intercept="0.5"/>
                    <feFuncG type="linear" slope="0" intercept="0.5"/>
                    <feFuncB type="linear" slope="0" intercept="0.5"/>
                  </feComponentTransfer>
                </filter>
                <filter id="OverrideToLin" color-interpolation-filters="sRGB" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer color-interpolation-filters="linearRGB">
                    <feFuncR type="linear" slope="0" intercept="0.5"/>
                    <feFuncG type="linear" slope="0" intercept="0.5"/>
                    <feFuncB type="linear" slope="0" intercept="0.5"/>
                  </feComponentTransfer>
                </filter>
                <filter id="OverrideToSRGB" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer style="color-interpolation-filters: sRGB">
                    <feFuncR type="linear" slope="0" intercept="0.5"/>
                    <feFuncG type="linear" slope="0" intercept="0.5"/>
                    <feFuncB type="linear" slope="0" intercept="0.5"/>
                  </feComponentTransfer>
                </filter>
                <filter id="MixedChain" x="0" y="0" width="100%" height="100%">
                  <feComponentTransfer result="linHalf">
                    <feFuncR type="linear" slope="0" intercept="0.5"/>
                  </feComponentTransfer>
                  <feComponentTransfer in="linHalf" color-interpolation-filters="sRGB">
                    <feFuncR type="linear" slope="0.5" intercept="0"/>
                  </feComponentTransfer>
                </filter>
                <filter id="DiffLin" x="0" y="0" width="100%" height="100%">
                  <feDiffuseLighting diffuseConstant="1" surfaceScale="1" lighting-color="white">
                    <feDistantLight azimuth="0" elevation="30"/>
                  </feDiffuseLighting>
                </filter>
                <filter id="TurbLin" x="0" y="0" width="100%" height="100%">
                  <feTurbulence type="fractalNoise" baseFrequency="0.1" numOctaves="0" seed="1"/>
                </filter>
                <filter id="DispLin" x="-50%" y="-50%" width="200%" height="200%">
                  <feFlood flood-color="rgb(128,0,0)" result="map"/>
                  <feDisplacementMap in="SourceGraphic" in2="map" scale="20" xChannelSelector="R" yChannelSelector="A"/>
                </filter>
                <filter id="DispSRGB" color-interpolation-filters="sRGB" x="-50%" y="-50%" width="200%" height="200%">
                  <feFlood flood-color="rgb(128,0,0)" result="map"/>
                  <feDisplacementMap in="SourceGraphic" in2="map" scale="20" xChannelSelector="R" yChannelSelector="A"/>
                </filter>
              </defs>
            </svg>
            <div id="lin-default"></div>
            <div id="lin-auto"></div>
            <div id="srgb-filter"></div>
            <div id="override-lin"></div>
            <div id="override-srgb"></div>
            <div id="mixed"></div>
            <div id="diff-lin"></div>
            <div id="turb-lin"></div>
            <div id="disp-lin"></div>
            <div id="disp-srgb"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; width: 16px; height: 16px; background: black; }
            #lin-default { left: 4px; top: 4px; filter: url(#LinDefault); }
            #lin-auto { left: 24px; top: 4px; filter: url(#LinAuto); }
            #srgb-filter { left: 44px; top: 4px; filter: url(#SRGBFilter); }
            #override-lin { left: 64px; top: 4px; filter: url(#OverrideToLin); }
            #override-srgb { left: 84px; top: 4px; filter: url(#OverrideToSRGB); }
            #mixed { left: 104px; top: 4px; filter: url(#MixedChain); }
            #diff-lin { left: 124px; top: 4px; filter: url(#DiffLin); }
            #turb-lin { left: 144px; top: 4px; filter: url(#TurbLin); }
            #disp-lin { left: 20px; top: 40px; width: 10px; height: 10px; background: rgb(0, 0, 255); filter: url(#DispLin); }
            #disp-srgb { left: 60px; top: 40px; width: 10px; height: 10px; background: rgb(0, 0, 255); filter: url(#DispSRGB); }
            """

        func verify(_ img: CGImage) {
            // linearRGB 0.5 encodes to sRGB ≈ 188; sRGB 0.5 stays ≈ 128.
            #expect(abs(Int(pixel(img, x: 10, y: 10)[0]) - 188) <= 2)
            #expect(abs(Int(pixel(img, x: 30, y: 10)[0]) - 188) <= 2)
            #expect(abs(Int(pixel(img, x: 50, y: 10)[0]) - 128) <= 2)
            #expect(abs(Int(pixel(img, x: 70, y: 10)[0]) - 188) <= 2)
            #expect(abs(Int(pixel(img, x: 90, y: 10)[0]) - 128) <= 2)
            // Mixed chain: linear 0.5 -> sRGB 0.735 -> * 0.5 in sRGB = 0.368 -> ~94.
            #expect(abs(Int(pixel(img, x: 110, y: 10)[0]) - 94) <= 2)
            // Default linearRGB feDiffuseLighting at elevation 30°: sin(30°)=0.5 -> sRGB ~188.
            #expect(abs(Int(pixel(img, x: 130, y: 10)[0]) - 188) <= 2)
            // Default linearRGB feTurbulence fractalNoise (0 octaves): 0.5 linear (~188) at alpha 0.5 over white -> ~221.
            #expect(abs(Int(pixel(img, x: 150, y: 10)[0]) - 221) <= 2)
            // feDisplacementMap: A=1 shifts y=[40..50) up 10px to [30..40). For X, rgb(128,0,0) in linearRGB
            // has R≈0.216 -> dx = 20*(0.216-0.5) ≈ -5.7px (shifts blue right to x≈25.7..35.7), whereas in sRGB
            // R≈0.502 -> dx ≈ +0.04px (stays at x≈60..70).
            #expect(pixel(img, x: 32, y: 35) == [0, 0, 255, 255])
            #expect(pixel(img, x: 65, y: 35) == [0, 0, 255, 255])
            #expect(pixel(img, x: 72, y: 35) == [255, 255, 255, 255])
        }

        let software = try render(html, css: css, size: size, metal: false)
        verify(software)
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try render(html, css: css, size: size, metal: true)
            verify(metal)
            #expect(maxChannelDifference(software, metal) == 0)
        }
    }

    @Test("SVG filter FillPaint and StrokePaint inputs render with Software and Metal parity")
    func svgFilterFillAndStrokePaintParity() throws {
        let size = CGSize(width: 140, height: 40)
        let html = """
            <svg width="100" height="40" viewBox="0 0 100 40" style="position:absolute;left:0;top:0">
              <defs>
                <linearGradient id="FillGrad" x1="0" y1="0" x2="1" y2="0">
                  <stop offset="0" stop-color="rgb(255,0,0)"/>
                  <stop offset="1" stop-color="rgb(0,0,255)"/>
                </linearGradient>
                <filter id="FillOnly" x="0" y="0" width="100%" height="100%">
                  <feOffset in="FillPaint" dx="0" dy="0"/>
                </filter>
                <filter id="StrokeOnly" x="0" y="0" width="100%" height="100%">
                  <feOffset in="StrokePaint" dx="0" dy="0"/>
                </filter>
                <filter id="FillAndStroke" x="0" y="0" width="100%" height="100%">
                  <feComposite in="FillPaint" in2="StrokePaint" operator="arithmetic" k1="0" k2="1" k3="1" k4="0"/>
                </filter>
              </defs>
              <rect x="4" y="10" width="20" height="20" fill="url(#FillGrad)" filter="url(#FillOnly)"/>
              <rect x="28" y="10" width="20" height="20" fill="none" stroke="rgb(0,255,0)" filter="url(#StrokeOnly)"/>
              <rect x="52" y="10" width="20" height="20" fill="rgb(255,0,0)" stroke="rgb(0,0,255)" filter="url(#FillAndStroke)"/>
              <rect x="76" y="10" width="20" height="20" fill="rgb(0,0,255)" fill-opacity="0.5" filter="url(#FillOnly)"/>
            </svg>
            <div id="html-target"></div>
            """
        let css = """
            body { margin: 0; background: white; }
            #html-target { position: absolute; left: 108px; top: 10px; width: 20px; height: 20px; background: red; filter: url(#FillOnly); }
            """

        func verify(_ img: CGImage) {
            // Gradient FillPaint: left red, right blue.
            #expect(pixel(img, x: 6, y: 20)[0] > 200 && pixel(img, x: 6, y: 20)[2] < 55)
            #expect(pixel(img, x: 22, y: 20)[2] > 200 && pixel(img, x: 22, y: 20)[0] < 55)
            // StrokePaint with fill="none": green.
            #expect(pixel(img, x: 38, y: 20) == [0, 255, 0, 255])
            // FillPaint (red) + StrokePaint (blue) = magenta.
            #expect(pixel(img, x: 62, y: 20) == [255, 0, 255, 255])
            // Half-opacity blue over white background -> ~(128, 128, 255, 255).
            let halfBlue = pixel(img, x: 86, y: 20)
            #expect(
                abs(Int(halfBlue[0]) - 128) <= 3 && abs(Int(halfBlue[1]) - 128) <= 3 && halfBlue[2] == 255
            )
            // Non-SVG HTML element: FillPaint evaluates to transparent black, revealing white background.
            #expect(pixel(img, x: 118, y: 20) == [255, 255, 255, 255])
        }

        let software = try render(html, css: css, size: size, metal: false)
        verify(software)
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try render(html, css: css, size: size, metal: true)
            verify(metal)
            #expect(maxChannelDifference(software, metal) == 0)
        }
    }

    @Test(
        "SVG <filter href>, <feGaussianBlur edgeMode>, and kernelUnitLength render with Software and Metal parity"
    )
    func svgFilterHrefEdgeModeAndKernelUnitLengthParity() throws {
        let size = CGSize(width: 160, height: 80)
        let html = """
            <svg width="0" height="0" style="position:absolute">
              <defs>
                <filter id="BaseSwap" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
                  <feColorMatrix type="matrix" values="0 0 0 0 0  0 0 0 0 0  1 0 0 0 0  0 0 0 1 0"/>
                </filter>
                <filter id="DerivedSwap" href="#BaseSwap"/>
                <filter id="BlurNone" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
                  <feGaussianBlur stdDeviation="3" edgeMode="none"/>
                </filter>
                <filter id="BlurDup" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
                  <feGaussianBlur stdDeviation="3" edgeMode="duplicate"/>
                </filter>
                <filter id="BlurWrap" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
                  <feGaussianBlur stdDeviation="3" edgeMode="wrap"/>
                </filter>
                <filter id="ConvKul" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
                  <feConvolveMatrix order="3 1" kernelMatrix="0 0 1" targetX="1" targetY="0" edgeMode="wrap" kernelUnitLength="4 1"/>
                </filter>
                <filter id="DiffKul" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
                  <feDiffuseLighting surfaceScale="4" diffuseConstant="1" lighting-color="white" kernelUnitLength="4">
                    <feDistantLight azimuth="0" elevation="45"/>
                  </feDiffuseLighting>
                </filter>
                <filter id="SpecKul" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
                  <feSpecularLighting surfaceScale="4" specularConstant="1" specularExponent="4" lighting-color="blue" kernelUnitLength="4">
                    <feDistantLight azimuth="0" elevation="45"/>
                  </feSpecularLighting>
                </filter>
              </defs>
            </svg>
            <div id="derived"></div>
            <div id="blur-none"></div>
            <div id="blur-dup"></div>
            <div id="blur-wrap"></div>
            <div id="conv-kul"></div>
            <div id="diff-kul"><span class="half"></span></div>
            <div id="spec-kul"><span class="half"></span></div>
            """
        let css = """
            body { margin: 0; background: white; }
            div { position: absolute; width: 20px; height: 20px; }
            #derived { left: 4px; top: 4px; background: rgb(255, 0, 0); filter: url(#DerivedSwap); }
            #blur-none { left: 28px; top: 4px; background: rgb(255, 0, 0); filter: url(#BlurNone); }
            #blur-dup { left: 52px; top: 4px; background: rgb(255, 0, 0); filter: url(#BlurDup); }
            #blur-wrap { left: 76px; top: 4px; background: linear-gradient(to right, rgb(255, 0, 0) 50%, rgb(0, 0, 255) 50%); filter: url(#BlurWrap); }
            #conv-kul { left: 100px; top: 4px; background: linear-gradient(to right, rgb(255, 0, 0) 50%, rgb(0, 0, 255) 50%); filter: url(#ConvKul); }
            #diff-kul { left: 4px; top: 36px; background: rgba(0, 0, 0, 0.02); filter: url(#DiffKul); }
            #spec-kul { left: 32px; top: 36px; background: rgba(0, 0, 0, 0.02); filter: url(#SpecKul); }
            .half { display: block; margin-left: 10px; width: 10px; height: 20px; background: black; }
            """

        func verify(_ img: CGImage) {
            // DerivedSwap inherits BaseSwap's R->B matrix: red -> blue.
            #expect(pixel(img, x: 14, y: 14) == [0, 0, 255, 255])
            // BlurNone fades edge against white background; BlurDup stays solid red at the edge.
            let noneEdge = pixel(img, x: 28, y: 14)
            #expect(noneEdge[1] > 40 && noneEdge[1] < 210)
            #expect(pixel(img, x: 52, y: 14) == [255, 0, 0, 255])
            // BlurWrap wraps blue from right edge into left edge (x=76) and red into right edge (x=95).
            #expect(pixel(img, x: 76, y: 14)[2] > 60 && pixel(img, x: 76, y: 14)[0] > 60)
            #expect(pixel(img, x: 95, y: 14)[0] > 60 && pixel(img, x: 95, y: 14)[2] > 60)
            // ConvKul wraps by -4px: x=102 samples wrapped right side (blue), x=112 samples x=108 (red).
            #expect(pixel(img, x: 102, y: 14) == [0, 0, 255, 255])
            #expect(pixel(img, x: 112, y: 14) == [255, 0, 0, 255])
            // DiffKul bevel extends 3px left of the x=14 step (at x=11), darker than flat region at x=5.
            #expect(pixel(img, x: 11, y: 46)[0] < pixel(img, x: 5, y: 46)[0] - 40)
            // SpecKul (blue specular over white bg): bevel at x=39 is dimmer (higher red channel) than flat at x=33.
            #expect(pixel(img, x: 39, y: 46)[0] > pixel(img, x: 33, y: 46)[0] + 40)
        }

        let software = try render(html, css: css, size: size, metal: false)
        verify(software)
        if MTLCreateSystemDefaultDevice() != nil {
            let metal = try render(html, css: css, size: size, metal: true)
            verify(metal)
            #expect(maxChannelDifference(software, metal) == 0)
        }
    }
}
