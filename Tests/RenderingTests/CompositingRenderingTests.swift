import CoreGraphics
import Graphics
import HTML
import Layout
import Metal
import Rendering
import Testing

@Suite("Stacking, visibility, masks, clip shapes and blending")
struct CompositingRenderingTests {
    private static let modes: [(name: String, color: [Int])] = [
        ("multiply", [47, 42, 11]),
        ("screen", [173, 198, 109]),
        ("overlay", [94, 85, 21]),
        ("darken", [100, 60, 30]),
        ("lighten", [120, 180, 90]),
        ("color-dodge", [189, 204, 46]),
        ("color-burn", [0, 0, 0]),
        ("hard-light", [94, 140, 21]),
        ("soft-light", [96, 86, 22]),
        ("difference", [20, 120, 60]),
        ("exclusion", [126, 155, 99]),
        ("hue", [44, 90, 20]),
        ("saturation", [109, 58, 19]),
        ("color", [37, 97, 7]),
        ("luminosity", [183, 143, 113]),
        ("plus-lighter", [220, 240, 120]),
    ]

    /// Colors at the given points of a page that the software or the Metal renderer painted.
    private func colors(
        _ html: String,
        css: String,
        at points: [(Int, Int)],
        metal: Bool,
        size: CGSize = CGSize(width: 60, height: 40)
    ) throws -> [[Int]] {
        let list = LayoutEngine.render(
            HTMLParser.parse(html),
            css: "body { margin:0 } " + css,
            viewport: size
        ).displayList
        let image = try metal ? MetalRenderer().render(list) : SoftwareRenderer.render(list)
        let bytes = rgbaBytes(image)
        return points.map { x, y in (0..<3).map { Int(bytes[(y * image.width + x) * 4 + $0]) } }
    }

    private func isClose(_ color: [Int], _ expected: [Int], within tolerance: Int = 2) -> Bool {
        zip(color, expected).allSatisfy { abs($0 - $1) <= tolerance }
    }

    private static let renderers = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]

    @Test("Compositing and Blending 1 defines a color for each blend mode", arguments: renderers)
    func blendModes(metal: Bool) throws {
        for (mode, expected) in Self.modes {
            for alpha in [1, 0.5] {
                let color = try colors(
                    "<div></div>",
                    css: """
                        body { background:rgb(100, 60, 30) }
                        div { width:20px; height:20px; background:rgb(120, 180, 90);
                              mix-blend-mode:\(mode); opacity:\(alpha) }
                        """,
                    at: [(10, 10), (40, 10)],
                    metal: metal
                )
                // Plus-lighter adds the premultiplied source instead of mixing with the backdrop.
                let backdrop = mode == "plus-lighter" ? [100, 60, 30] : nil
                let mixed = zip(expected, [100, 60, 30]).enumerated().map { index, pair in
                    backdrop.map { $0[index] + Int(Double(pair.0 - pair.1) * alpha) }
                        ?? Int((Double(pair.0) * alpha + Double(pair.1) * (1 - alpha)).rounded())
                }
                #expect(isClose(color[0], mixed), "\(mode) at \(alpha): \(color[0]) not \(mixed)")
                #expect(color[1] == [100, 60, 30])
            }
        }
    }

    @Test(
        "An element blends only with the content of its stacking context",
        arguments: renderers,
        [
            // The product of yellow and cyan is green.
            ("", [0, 255, 0]), ("position:relative", [0, 255, 0]), ("overflow:hidden", [0, 255, 0]),
            ("isolation:isolate", [0, 255, 255]), ("position:relative; z-index:0", [0, 255, 255]),
            ("transform:translate(0)", [0, 255, 255]), ("will-change:opacity", [0, 255, 255]),
        ]
    )
    func blendingBackdrop(metal: Bool, parent: (style: String, color: [Int])) throws {
        let color = try colors(
            "<section><div>x</div></section>",
            css: """
                body { background:yellow } section { height:30px; \(parent.style) }
                div { width:20px; height:20px; background:cyan; color:cyan; mix-blend-mode:multiply }
                """,
            at: [(10, 10)],
            metal: metal
        )
        #expect(color[0] == parent.color)
    }

    @Test(
        "The text, backgrounds and atomic children of an inline box form one group",
        arguments: renderers,
        [
            // The page is yellow, the padding of the span cyan and the box in it magenta.
            ("", "", [0, 255, 255], [255, 0, 255]),
            ("mix-blend-mode:multiply", "", [0, 255, 0], [255, 0, 0]),
            ("isolation:isolate", "mix-blend-mode:multiply", [0, 255, 255], [0, 0, 255]),
            ("opacity:0.5", "", [128, 255, 128], [255, 128, 128]),
            ("filter:invert(1)", "", [255, 0, 0], [0, 255, 0]),
        ] as [(String, String, [Int], [Int])]
    )
    func inlineGroups(
        metal: Bool,
        example: (span: String, box: String, padding: [Int], overlap: [Int])
    ) throws {
        let result = try colors(
            "<p><span><i></i></span></p>",
            css: """
                body { background:yellow } p { margin:0; font:20px/20px serif }
                span { padding-left:20px; background:cyan; \(example.span) }
                i { display:inline-block; width:20px; height:20px; background:magenta; \(example.box) }
                """,
            at: [(10, 14), (30, 14)],
            metal: metal
        )
        #expect(isClose(result[0], example.padding), "\(result[0])")
        #expect(isClose(result[1], example.overlap), "\(result[1])")
    }

    @Test("An inline stacking context limits the backdrop of blended text", arguments: renderers)
    func inlineIsolation(metal: Bool) throws {
        for (style, expected) in [("", [0, 255, 0]), ("isolation:isolate", [0, 255, 255])] {
            let color = try colors(
                "<p><span><b></b></span></p>",
                css: """
                    body { background:yellow } p { margin:0; font:20px/20px serif } span { \(style) }
                    b { padding-left:20px; background:cyan; mix-blend-mode:multiply }
                    """,
                at: [(10, 14)],
                metal: metal
            )
            #expect(color[0] == expected)
        }
    }

    @Test("A child blends with the planes behind it in a 3D context", arguments: renderers)
    func blendingIn3D(metal: Bool) throws {
        for transform in ["translateZ(10px)", "perspective(1000px) translateZ(10px) rotateX(1deg)"] {
            let result = try colors(
                "<section><div></div></section>",
                css: """
                    body { background:red }
                    section { width:20px; height:20px; background:cyan; transform-style:preserve-3d }
                    div { width:40px; height:20px; background:yellow; mix-blend-mode:multiply;
                          transform:\(transform) }
                    """,
                at: [(10, 10), (30, 10), (50, 10)],
                metal: metal
            )
            for (color, expected) in zip(result, [[0, 255, 0], [255, 255, 0], [255, 0, 0]]) {
                #expect(isClose(color, expected), "\(transform): \(color)")
            }
        }
    }

    @Test("The effects of the root element apply to the canvas background", arguments: renderers)
    func canvasEffects(metal: Bool) throws {
        for effect in [
            "mask-image:linear-gradient(to right, black 50%, transparent 50%)", "clip-path:inset(0 50% 0 0)",
            "clip-path:polygon(0 0, 50% 0, 50% 100%, 0 100%)",
        ] {
            let result = try colors(
                "<p></p>",
                css: "html { height:40px; background:red; \(effect) }",
                at: [(10, 20), (50, 20)],
                metal: metal
            )
            #expect(result == [[255, 0, 0], [255, 255, 255]], "\(effect)")
        }
    }

    @Test("Masks and clip shapes apply to inline boxes", arguments: renderers)
    func inlineMasksAndShapes(metal: Bool) throws {
        for effect in [
            "clip-path:inset(0 50% 0 0)", "clip-path:polygon(0 0, 50% 0, 50% 100%, 0 100%)",
            "mask-image:linear-gradient(to right, black 50%, transparent 50%)",
        ] {
            let result = try colors(
                "<p><span></span></p>",
                css: """
                    p { margin:0 0 0 10px; font:20px/20px serif }
                    span { padding-left:40px; background:red; \(effect) }
                    """,
                at: [(5, 10), (20, 10), (40, 10)],
                metal: metal
            )
            #expect(result == [[255, 255, 255], [255, 0, 0], [255, 255, 255]], "\(effect)")
        }
        // The mask continues from the first line to the second.
        let result = try colors(
            "<p><span><i></i><br><i></i></span></p>",
            css: """
                p { margin:0; font:20px/20px serif } i { display:inline-block; width:40px; height:20px }
                i { background:red }
                span { mask-image:linear-gradient(to right, black 50%, transparent 50%) }
                """,
            at: [(35, 10), (5, 32)],
            metal: metal
        )
        #expect(result == [[255, 0, 0], [255, 255, 255]])
    }

    @Test("Filters, masks and clip shapes apply before blending", arguments: renderers)
    func blendingAfterOtherEffects(metal: Bool) throws {
        for effect in [
            "filter:brightness(1) blur(0.01px)", "clip-path:polygon(0 0, 20px 0, 20px 20px, 0 20px)",
            "mask-image:linear-gradient(black, black)", "transform:rotate(90deg)",
        ] {
            let color = try colors(
                "<div></div>",
                css: """
                    body { background:yellow }
                    div { width:20px; height:20px; background:cyan; mix-blend-mode:multiply; \(effect) }
                    """,
                at: [(10, 10), (30, 10)],
                metal: metal
            )
            #expect(isClose(color[0], [0, 255, 0]), "\(effect): \(color[0])")
            #expect(color[1] == [255, 255, 0])
        }
    }

    @Test("The alpha of a gradient fades the content that it masks", arguments: renderers)
    func gradientMasks(metal: Bool) throws {
        func expectReds(_ mask: String, _ expected: [(x: Int, y: Int, coverage: Double)]) throws {
            let result = try colors(
                "<div></div>",
                css: "div { width:40px; height:40px; background:red; \(mask) }",
                at: expected.map { ($0.x, $0.y) },
                metal: metal
            )
            for (color, sample) in zip(result, expected) {
                let rest = Int((255 * (1 - sample.coverage)).rounded())
                #expect(isClose(color, [255, rest, rest], within: 3), "\(mask) at \(sample): \(color)")
            }
        }
        // The center of column x is (x + 0.5) / 40 along the gradient. Its colors do not matter.
        try expectReds(
            "mask-image:linear-gradient(to right, transparent, white)",
            [(4, 5, 4.5 / 40), (20, 30, 20.5 / 40), (35, 20, 35.5 / 40)]
        )
        try expectReds(
            "-webkit-mask-image:radial-gradient(circle 20px, black 50%, transparent)",
            [(20, 20, 1), (28, 20, 1), (35, 20, 1 - (hypot(15.5, 0.5) - 10) / 10), (2, 2, 0)]
        )
        try expectReds(
            "mask:linear-gradient(black, black) 100% 0 / 10px 20px no-repeat",
            [(35, 10, 1), (25, 10, 0), (35, 30, 0)]
        )
        try expectReds(
            "mask:linear-gradient(black 0 0) 0 0 / 10px 10px repeat-x",
            [(35, 5, 1), (5, 5, 1), (5, 15, 0)]
        )
        // Layers add up, and a layer without an image adds nothing.
        try expectReds(
            "mask:none, linear-gradient(black 0 0) left / 10px 100% no-repeat, "
                + "linear-gradient(black 0 0) right / 10px 100% no-repeat",
            [(5, 20, 1), (20, 20, 0), (35, 20, 1)]
        )
        try expectReds("mask-image:none, none", [(20, 20, 1)])
        // A hint between two opaque stops changes nothing.
        try expectReds("mask-image:linear-gradient(black, 60%, black)", [(20, 20, 1), (20, 35, 1)])
        try expectReds(
            "mask-image:linear-gradient(to right, black 50%, transparent 50%); transform:rotate(90deg)",
            [(20, 10, 1), (20, 30, 0)]
        )
    }

    @Test("mask-composite operators combine mask layers bottom-to-top", arguments: renderers)
    func maskCompositeOperators(metal: Bool) throws {
        // Two 40x40 masks overlapping in the middle band (x: 10..30):
        //   Top layer (index 0, S): x in [0, 30]
        //   Bottom layer (index 1, D): x in [10, 40]
        // Regions: left (x=5: S=1, D=0), middle (x=20: S=1, D=1), right (x=35: S=0, D=1).
        func expectCoverage(_ op: String, left: Double, middle: Double, right: Double) throws {
            let maskCSS = """
                mask-image: linear-gradient(black, black), linear-gradient(black, black);
                mask-size: 30px 40px, 30px 40px;
                mask-position: 0 0, 10px 0;
                mask-repeat: no-repeat;
                mask-composite: \(op);
                """
            let result = try colors(
                "<div></div>",
                css: "div { width:40px; height:40px; background:red; \(maskCSS) }",
                at: [(5, 20), (20, 20), (35, 20)],
                metal: metal
            )
            for (color, coverage) in zip(result, [left, middle, right]) {
                let rest = Int((255 * (1 - coverage)).rounded())
                #expect(isClose(color, [255, rest, rest], within: 3), "\(op): \(color) expected \(coverage)")
            }
        }
        try expectCoverage("add", left: 1, middle: 1, right: 1)
        // CSS Masking 1 §7.10: subtract is source-out (S * (1 - D)).
        try expectCoverage("subtract", left: 1, middle: 0, right: 0)
        try expectCoverage("intersect", left: 0, middle: 1, right: 0)
        try expectCoverage("exclude", left: 1, middle: 0, right: 1)
    }

    @Test("mask-mode switches gradient masks between alpha and luminance", arguments: renderers)
    func maskModeLuminanceAndAlpha(metal: Bool) throws {
        // An opaque gradient from black (left) to white (right):
        //   alpha / match-source: full coverage everywhere (alpha = 1).
        //   luminance: 0 on the left (black), 1 on the right (white), ~0.214 at mid-gray (128).
        // At pixel centers (0.5/40, 20.5/40, 39.5/40) along linear-gradient(to right, black, white):
        // sRGB values linearize to (~0.001, ~0.226, ~0.970), so white remainder is (~255, ~197, ~7).
        func sample(_ mode: String) throws -> [[Int]] {
            try colors(
                "<div></div>",
                css: """
                    div {
                      width: 40px; height: 40px; background: red;
                      mask-image: linear-gradient(to right, black, white);
                      mask-mode: \(mode);
                    }
                    """,
                at: [(0, 20), (20, 20), (39, 20)],
                metal: metal
            )
        }
        let alphaColors = try sample("alpha")
        for color in alphaColors { #expect(isClose(color, [255, 0, 0], within: 3)) }
        let matchColors = try sample("match-source")
        for color in matchColors { #expect(isClose(color, [255, 0, 0], within: 3)) }
        let lumColors = try sample("luminance")
        #expect(isClose(lumColors[0], [255, 255, 255], within: 3))
        #expect(isClose(lumColors[1], [255, 197, 197], within: 4))
        #expect(isClose(lumColors[2], [255, 7, 7], within: 3))

        // Per-layer mask-mode cycled independently with mask-composite:
        // black top layer (luminance = 0) intersected with opaque white bottom layer (alpha = 1) -> hidden.
        let combined = try colors(
            "<div></div>",
            css: """
                div {
                  width: 40px; height: 40px; background: red;
                  mask-image: linear-gradient(black, black), linear-gradient(white, white);
                  mask-mode: luminance, alpha;
                  mask-composite: intersect;
                }
                """,
            at: [(20, 20)],
            metal: metal
        )
        #expect(isClose(combined[0], [255, 255, 255], within: 3))

        // Intersecting `none` (transparent) over an opaque mask yields zero coverage.
        let noneIntersect = try colors(
            "<div></div>",
            css: """
                div {
                  width: 40px; height: 40px; background: red;
                  mask-image: none, linear-gradient(black, black);
                  mask-composite: intersect;
                }
                """,
            at: [(20, 20)],
            metal: metal
        )
        #expect(isClose(noneIntersect[0], [255, 255, 255], within: 3))
    }

    @Test(
        "Basic shapes clip to their reference box",
        arguments: renderers,
        [
            // Each shape in a 40 by 40 box keeps the first point and removes the second.
            ("circle()", (6, 20), (4, 4)), ("circle(25%)", (12, 20), (8, 20)),
            ("circle(10px at right 10px top 10px)", (30, 10), (10, 30)),
            ("circle(farthest-side at 0 0)", (25, 25), (32, 32)),
            ("ellipse(20px 5px)", (4, 20), (20, 12)),
            ("ellipse(closest-side 25% at 10px 50%)", (4, 20), (24, 20)),
            ("polygon(0 0, 100% 0, 0 100%)", (10, 10), (30, 30)),
            (
                "polygon(evenodd, 0 0, 40px 0, 40px 40px, 0 40px, 0 0, 10px 10px, 30px 10px, 30px 30px, 10px 30px, 10px 10px)",
                (5, 20), (20, 20)
            ),
            ("path('M0 0H20V20H0z')", (10, 10), (30, 10)),
            ("path('m20 20 h20 v20 h-20 z')", (30, 30), (10, 10)),
            ("rect(10px auto 30px 50%)", (30, 20), (10, 20)), ("xywh(50% 0 10px 100%)", (25, 20), (35, 20)),
            ("shape(from 0 0, hline to 50%, vline by 100%, hline to left, close)", (10, 30), (30, 30)),
            ("shape(from left center, arc to right center of 50% cw, close)", (20, 5), (20, 35)),
            ("shape(from 0 0, curve to 100% 0 with 50% 200%)", (20, 30), (2, 30)),
            ("content-box polygon(0 0, 100% 0, 100% 100%, 0 100%)", (20, 20), (2, 20)),
        ] as [(String, (Int, Int), (Int, Int))]
    )
    func basicShapes(
        metal: Bool,
        shape: (value: String, inside: (Int, Int), outside: (Int, Int))
    ) throws {
        for effect in ["", "opacity:0.999; filter:blur(0.01px)", "transform:translateZ(0) rotate(360deg)"] {
            let result = try colors(
                "<div></div>",
                css: """
                    div { box-sizing:border-box; width:40px; height:40px; padding:5px; background:red;
                          clip-path:\(shape.value); \(effect) }
                    """,
                at: [shape.inside, shape.outside],
                metal: metal
            )
            #expect(isClose(result[0], [255, 0, 0]), "\(shape.value) \(effect): \(result[0])")
            #expect(isClose(result[1], [255, 255, 255]), "\(shape.value) \(effect): \(result[1])")
        }
    }

    @Test("A lone reference box clips to its rounded corners", arguments: renderers)
    func clipsToReferenceBox(metal: Bool) throws {
        let result = try colors(
            "<div><p></p></div>",
            css: """
                div { width:20px; height:20px; padding:10px; border-radius:10px; clip-path:border-box }
                p { margin:-10px; height:40px; background:red }
                """,
            at: [(20, 1), (1, 1)],
            metal: metal
        )
        #expect(result == [[255, 0, 0], [255, 255, 255]])
    }

    @Test(
        "Backdrop filters apply behind the content, inside the opacity and the filters of the element",
        arguments: renderers,
        [
            // The page is red. The inverse of red is cyan.
            ("backdrop-filter:invert(1)", [0, 255, 255]),
            // Half of the content over cyan.
            ("backdrop-filter:invert(1); background:rgb(0 255 0 / .5)", [0, 255, 128]),
            // The same color at half its strength over red.
            ("backdrop-filter:invert(1); background:rgb(0 255 0 / .5); opacity:.5", [128, 128, 64]),
            ("backdrop-filter:invert(1); background:rgb(0 255 0 / .5); filter:invert(1)", [255, 0, 128]),
            // Red has a luminance of 0.2126.
            ("backdrop-filter:grayscale(1)", [54, 54, 54]),
            ("backdrop-filter:blur(3px) saturate(0)", [54, 54, 54]),
            ("backdrop-filter:grayscale(1); background:cyan; mix-blend-mode:multiply", [0, 54, 54]),
            ("backdrop-filter:invert(1); clip-path:inset(0 0 0 50%)", [255, 0, 0]),
            ("backdrop-filter:invert(1); visibility:hidden", [255, 0, 0]),
        ]
    )
    func backdropFilters(metal: Bool, element: (style: String, color: [Int])) throws {
        let color = try colors(
            "<div></div>",
            css: "body { background:red } div { width:40px; height:30px; \(element.style) }",
            at: [(10, 10), (50, 10)],
            metal: metal
        )
        #expect(isClose(color[0], element.color), "\(color[0])")
        #expect(color[1] == [255, 0, 0])
    }

    @Test("A backdrop filter keeps to the rounded border box", arguments: renderers)
    func roundedBackdrop(metal: Bool) throws {
        let color = try colors(
            "<div></div>",
            css:
                "body { background:red } div { width:40px; height:40px; border-radius:20px; backdrop-filter:invert(1) }",
            at: [(2, 2), (37, 37), (20, 20), (3, 20)],
            metal: metal
        )
        #expect(color == [[255, 0, 0], [255, 0, 0], [0, 255, 255], [0, 255, 255]])
    }

    @Test(
        "A backdrop blur mixes only what is behind the element, at the scale of the element",
        arguments: renderers,
        [
            "left:0; width:120px; height:40px; backdrop-filter:blur(8px)",
            "left:30px; top:10px; width:60px; height:20px; transform:scale(2); backdrop-filter:blur(4px)",
        ]
    )
    func backdropBlur(metal: Bool, element: String) throws {
        // The page changes from red to blue at 60, in the middle of the first element.
        // The second one has only blue behind it.
        let color = try colors(
            "<section></section><div></div><i></i>",
            css: """
                section { height:80px; background:linear-gradient(to right, red 60px, blue 60px) }
                div, i { position:absolute; top:0 } div { \(element) }
                i { top:40px; left:60px; width:60px; height:40px; backdrop-filter:blur(8px) }
                """,
            at: [(51, 20), (59, 20), (67, 20), (75, 20), (61, 60), (58, 60)],
            metal: metal,
            size: CGSize(width: 120, height: 80)
        )
        // The share of blue is the normal distribution at (x + 0.5 - 60) / 8.
        #expect(isClose(color[0], [218, 0, 37], within: 5), "\(color[0])")
        #expect(isClose(color[1], [134, 0, 121], within: 5), "\(color[1])")
        #expect(isClose(color[2], [44, 0, 211], within: 5), "\(color[2])")
        #expect(isClose(color[3], [7, 0, 248], within: 5), "\(color[3])")
        #expect(color[4] == [0, 0, 255])
        #expect(color[5] == [255, 0, 0])
    }

    @Test(
        "A filter around the element limits the backdrop, and the parts of an inline box share one",
        arguments: renderers
    )
    func backdropExtent(metal: Bool) throws {
        let css =
            "body { background:red; font:10px/20px Menlo } b { color:transparent; backdrop-filter:invert(1) }"
        // Nothing is behind the element in the group of the outer filter.
        let isolated = try colors(
            "<section style='filter:brightness(1); height:20px'><b style='display:block'>x</b></section>",
            css: css,
            at: [(10, 10)],
            metal: metal
        )
        #expect(isolated == [[255, 0, 0]])
        // The first line starts at 30, the second one at 0, and the backdrop covers both.
        let inline = try colors(
            "<i style='display:inline-block;width:30px'></i><b>xxx<br>xxxxxx</b>",
            css: css,
            at: [(5, 10), (32, 10), (5, 30), (45, 30), (55, 10)],
            metal: metal
        )
        #expect(inline[0...3].allSatisfy { $0 == [0, 255, 255] }, "\(inline)")
        #expect(inline[4] == [255, 0, 0])
    }

    @Test(
        "A backdrop filter looks through transforms and 3D contexts, up to the nearest Backdrop Root",
        arguments: renderers,
        [
            ("", true), ("opacity:1", true), ("transform:scale(1.5)", true),
            ("transform:rotate(90deg)", true),
            ("transform:perspective(99px) rotateX(20deg)", true), ("backface-visibility:hidden", true),
            ("transform-style:preserve-3d", true), ("transform-style:preserve-3d; perspective:99px", true),
            ("opacity:.99", false), ("clip-path:inset(0)", false),
            ("transform:scale(1.5); opacity:.99", false),
            ("transform:scale(1.5); clip-path:inset(0)", false), ("filter:blur(0)", false),
            ("will-change:top, opacity", false), ("will-change:transform", true),
        ]
    )
    func backdropRoot(metal: Bool, parent: (style: String, isSeenThrough: Bool)) throws {
        let color = try colors(
            "<section><div></div></section>",
            css: """
                body { background:red } section { height:40px; padding:10px; box-sizing:border-box; \(parent.style) }
                div { height:20px; backdrop-filter:invert(1) }
                """,
            at: [(30, 20), (3, 2)],
            metal: metal
        )
        #expect(color == [parent.isSeenThrough ? [0, 255, 255] : [255, 0, 0], [255, 0, 0]], "\(color)")
    }

    @Test(
        "The parts of a transformed group keep their order and clips around a backdrop filter",
        arguments: renderers,
        ["scaleX(-1)", "perspective(500px) rotateY(180deg)"]
    )
    func backdropInTransform(metal: Bool, transform: String) throws {
        // The transform mirrors the section, so its clip shows from 20 to 60.
        let color = try colors(
            "<section><p><i></i><u><b></b></u><s></s></p></section>",
            css: """
                body { background:red } section { height:40px; transform:\(transform) }
                p { position:relative; margin:0; width:40px; height:40px; overflow:hidden }
                i, u, b, s { position:absolute; top:0; height:40px }
                i { width:20px; background:blue } u { width:60px; transform:rotate(360deg) }
                b { width:60px; backdrop-filter:invert(1) } s { left:30px; width:10px; background:lime }
                """,
            at: [(10, 20), (25, 20), (35, 20), (50, 20)],
            metal: metal
        )
        #expect(color == [[255, 0, 0], [0, 255, 0], [0, 255, 255], [255, 255, 0]], "\(color)")
    }

    @Test("A backdrop filter in a 3D context reads the planes behind it", arguments: renderers)
    func backdropIn3DContext(metal: Bool) throws {
        // The blue plane follows in the tree and is behind the filter. Blending gives the context a surface
        // of its own, where nothing is behind the rest of the filter.
        for (blend, rest) in [("normal", [0, 255, 255]), ("multiply", [255, 0, 0])] {
            let color = try colors(
                "<section><div></div><i></i><b></b></section>",
                css: """
                    body { background:red } section { height:40px; transform-style:preserve-3d }
                    div, i, b { position:absolute; top:0; width:60px; height:30px }
                    div { transform:translateZ(9px); backdrop-filter:invert(1) }
                    i { width:20px; background:blue; transform:translateZ(1px) }
                    b { top:30px; height:10px; background:lime; mix-blend-mode:\(blend) }
                    """,
                at: [(10, 10), (40, 10)],
                metal: metal
            )
            #expect(color == [[255, 255, 0], rest], "\(blend): \(color)")
        }
    }

    @Test("A fixed backdrop filter follows the content that scrolls behind it", arguments: renderers)
    func scrollingBackdrop(metal: Bool) throws {
        let engine = LayoutEngine(
            HTMLParser.parse("<div></div><section></section><section style='background:blue'></section>"),
            css: """
                body { margin:0 } section { height:100px; background:red }
                div { position:fixed; width:20px; height:20px; backdrop-filter:invert(1) }
                """,
            viewport: CGSize(width: 40, height: 40),
            images: [:],
            fonts: [:]
        )
        // A recording cannot hold the pixels behind the element.
        #expect(engine.scrollSnapshot(near: 0, palette: .fallback) == nil)
        for (scroll, color) in [(0.0, [0, 255, 255]), (90, [0, 255, 255]), (100, [255, 255, 0])] {
            let list = engine.paint(scroll: scroll).displayList
            let image = try metal ? MetalRenderer().render(list) : SoftwareRenderer.render(list)
            let offset = (5 * image.width + 5) * 4
            #expect(rgbaBytes(image)[offset..<offset + 3].map(Int.init) == color)
        }
    }

    @Test(
        "A fixed blur samples the projected stripes and keeps its link anchored",
        arguments: renderers,
        [false, true]
    )
    func retainedFixedBlur(metal: Bool, transparent: Bool) throws {
        let document = HTMLParser.parse(
            String(repeating: "<section></section>", count: 100) + "<div><a href='#more'></a></div>"
        )
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                section { height:24px; background:red }
                section:nth-child(even) { background:blue }
                \(transparent ? "section:first-child {opacity:.5} div {opacity:0}" : "")
                div { position:fixed; left:4px; top:6px; width:48px; height:36px;
                      background:rgba(255,255,255,.1); backdrop-filter:blur(3px) }
                a { display:block; width:12px; height:12px; background:black }
                """,
            viewport: CGSize(width: 64, height: 52),
            images: [:],
            fonts: [:],
            scale: 2
        )
        let (snapshot, recorded) = try #require(engine.scrollSnapshot(near: 0, palette: .fallback))
        let point = CGPoint(x: 8, y: 10)
        let link = try #require(recorded.hitRegions.last { $0.contains(point) && $0.linkHref != nil })
        #expect(snapshot.fixed.contains(link.nodeID))
        func pixels(_ list: DisplayList) throws -> [UInt8] {
            let image =
                try metal ? MetalRenderer().render(list, scale: 2) : SoftwareRenderer.render(list, scale: 2)
            return rgbaBytes(image)
        }
        var samples = Set<UInt8>()
        for offset in [0.0, 12.5, 264] {
            let projected = try #require(snapshot.displayList(at: offset))
            let fresh = engine.paint(scroll: offset)
            let hit = fresh.hitRegions.last { $0.contains(point) }
            #expect(hit?.nodeID == link.nodeID)
            #expect(hit?.rect == link.rect)
            let retained = try pixels(projected)
            let expected = try pixels(fresh.displayList)
            #expect(retained.elementsEqual(expected), "offset \(offset)")
            samples.insert(retained[(24 * 128 + 64) * 4])
        }
        if !transparent { #expect(samples.count == 3) }
    }

    @Test("A retained page blur re-rasterizes while visible", arguments: renderers)
    func scrollingPageBackdrop(metal: Bool) throws {
        let engine = LayoutEngine(
            HTMLParser.parse("<section><div></div></section><section></section>"),
            css: """
                body { margin:0 } section { box-sizing:border-box; height:240px; padding-top:80px;
                background:repeating-linear-gradient(red 0 8px, blue 8px 16px) }
                div { width:30px; height:30px; margin-left:5px;
                backdrop-filter:blur(4px); border-radius:8px }
                """,
            viewport: CGSize(width: 40, height: 40),
            images: [:],
            fonts: [:],
            scale: 2
        )
        let (snapshot, _) = try #require(engine.scrollSnapshot(near: 80, palette: .fallback))
        for offset in [48.0, 79.5, 80, 88.5, 112] {
            let retainedList = snapshot.displayList(at: offset)
            let freshList = engine.paint(scroll: offset).displayList
            if retainedList == nil {
                // A visible backdrop is freshly painted rather than projected from the page.
                #expect(offset == 48 || offset == 79.5 || offset == 80 || offset == 88.5)
                continue
            }
            let retained = try #require(retainedList)
            #expect(offset == 112)
            let recorded =
                try metal
                ? MetalRenderer().render(retained, scale: 2)
                : SoftwareRenderer.render(retained, scale: 2)
            let scrolled =
                try metal
                ? MetalRenderer().render(freshList, scale: 2)
                : SoftwareRenderer.render(freshList, scale: 2)
            #expect(
                rgbaBytes(recorded) == rgbaBytes(scrolled),
                "scroll \(offset), commands \(retained.commands.count)/\(freshList.commands.count)"
            )
        }
    }

    @Test("Static absolute backdrops re-rasterize while either control is visible", arguments: renderers)
    func scrollingAbsoluteBackdrops(metal: Bool) throws {
        let engine = LayoutEngine(
            HTMLParser.parse(
                "<section><div></div></section><section><div></div></section><section></section>"
            ),
            css: """
                body { margin:0 } section { position:relative; box-sizing:border-box; height:180px;
                overflow:hidden; background:repeating-linear-gradient(red 0 8px, blue 8px 16px) }
                div { position:absolute; right:5px; top:50%; width:30px; height:30px;
                transform:translateY(-50%); backdrop-filter:blur(4px); border-radius:8px }
                """,
            viewport: CGSize(width: 40, height: 40),
            images: [:],
            fonts: [:],
            scale: 2
        )
        let (snapshot, _) = try #require(engine.scrollSnapshot(near: 80, palette: .fallback))
        for offset in [0.0, 70, 120, 250, 300] {
            let retainedList = snapshot.displayList(at: offset)
            let freshList = engine.paint(scroll: offset).displayList
            if offset == 70 || offset == 250 {
                #expect(retainedList == nil, "scroll \(offset)")
                continue
            }
            let retained = try #require(retainedList)
            let recorded =
                try metal
                ? MetalRenderer().render(retained, scale: 2)
                : SoftwareRenderer.render(retained, scale: 2)
            let scrolled =
                try metal
                ? MetalRenderer().render(freshList, scale: 2)
                : SoftwareRenderer.render(freshList, scale: 2)
            #expect(rgbaBytes(recorded) == rgbaBytes(scrolled), "scroll \(offset)")
        }
    }

    @Test("Separate in-flow and absolute backdrops retain when both are offscreen", arguments: renderers)
    func mixedScrollingBackdrops(metal: Bool) throws {
        let engine = LayoutEngine(
            HTMLParser.parse(
                "<section><div class=flow></div></section><section><div class=absolute></div></section>"
            ),
            css: """
                body { margin:0 } section { position:relative; box-sizing:border-box; height:180px;
                overflow:hidden; background:repeating-linear-gradient(red 0 8px, blue 8px 16px) }
                div { width:30px; height:30px; backdrop-filter:blur(4px); border-radius:8px }
                .flow { margin:80px 5px 0 } .absolute { position:absolute; right:5px; top:50%;
                transform:translateY(-50%) }
                """,
            viewport: CGSize(width: 40, height: 40),
            images: [:],
            fonts: [:],
            scale: 2
        )
        let (snapshot, _) = try #require(engine.scrollSnapshot(near: 80, palette: .fallback))
        for offset in [0.0, 120] {
            let retained = try #require(snapshot.displayList(at: offset))
            let recorded =
                try metal
                ? MetalRenderer().render(retained, scale: 2)
                : SoftwareRenderer.render(retained, scale: 2)
            let fresh =
                try metal
                ? MetalRenderer().render(engine.paint(scroll: offset).displayList, scale: 2)
                : SoftwareRenderer.render(engine.paint(scroll: offset).displayList, scale: 2)
            #expect(rgbaBytes(recorded) == rgbaBytes(fresh), "scroll \(offset)")
        }
        #expect(snapshot.displayList(at: 70) == nil)
        #expect(snapshot.displayList(at: 250) == nil)
    }

    @Test("Independent opacity groups do not change an offscreen backdrop", arguments: renderers)
    func scrollingPastOpacitySiblings(metal: Bool) throws {
        let engine = LayoutEngine(
            HTMLParser.parse("<section></section><div></div><section></section>"),
            css: """
                body { margin:0; background:white }
                section { height:100px; background:red; opacity:.5 }
                div { height:24px; backdrop-filter:blur(4px) }
                """,
            viewport: CGSize(width: 40, height: 40),
            images: [:],
            fonts: [:]
        )
        let (snapshot, _) = try #require(engine.scrollSnapshot(near: 0, palette: .fallback))
        #expect(snapshot.displayList(at: 90) == nil)
        for offset in [0.0, 140] {
            let projected = try #require(snapshot.displayList(at: offset))
            let fresh = engine.paint(scroll: offset).displayList
            let actual = try metal ? MetalRenderer().render(projected) : SoftwareRenderer.render(projected)
            let expected = try metal ? MetalRenderer().render(fresh) : SoftwareRenderer.render(fresh)
            #expect(rgbaBytes(actual).elementsEqual(rgbaBytes(expected)))
        }
    }

    @Test("Retained backdrops reject mixed, nested, transformed and fixed-background contexts")
    func unsupportedRetainedBackdropsFallBack() {
        let cases = [
            "<section></section><i></i><i style='left:40px'></i>",
            "<section></section><i><div></div></i>",
            "<section></section><div></div><i></i>",
            "<section><div><i></i></div></section>",
            "<section style='opacity:.5'><div></div></section>",
            "<section style='opacity:.5'><div style='position:absolute'></div></section>",
            "<section></section><i style='opacity:.5'></i>",
            "<section></section><i style='opacity:0;animation:fade 10s linear infinite'></i>",
            "<section style='transform:rotate(1deg)'><div></div></section>",
            "<section style='background-attachment:fixed'><div></div></section>",
        ]
        let css = """
            @keyframes fade { from { opacity:0 } to { opacity:1 } }
            body { margin:0 } section { height:200px } div, i { display:block; width:30px; height:30px;
            backdrop-filter:blur(4px) } i { position:fixed; top:0 }
            """
        for html in cases {
            let engine = LayoutEngine(
                HTMLParser.parse(html),
                css: css,
                viewport: CGSize(width: 40, height: 40),
                images: [:],
                fonts: [:]
            )
            #expect(engine.scrollSnapshot(near: 0, palette: .fallback) == nil)
        }
    }

    @Test("Scroll recordings keep levels, masks, clip shapes and blending in place")
    func scrollRecording() throws {
        let row = """
            <section><div class=back></div><div class=blend></div><div class=mask></div>
            <div class=clip></div><div class=hidden><p></p></div><b>ab<i>cd</i></b> ef</section>
            """
        let engine = LayoutEngine(
            HTMLParser.parse(String(repeating: row, count: 40)),
            css: """
                body { margin:0; background:yellow } p { margin:0; height:20px; visibility:visible }
                section { position:relative; height:100px } div { height:20px; background:cyan }
                .back { position:absolute; z-index:-1; width:30px; height:90px; background:red }
                .blend { mix-blend-mode:multiply } .clip { clip-path:circle() } .hidden { visibility:hidden }
                b { position:relative; z-index:1; background:lime } i { isolation:isolate; color:red }
                .mask { mask-image:linear-gradient(to right, black, transparent) } p { background:blue }
                """,
            viewport: CGSize(width: 60, height: 200),
            images: [:],
            fonts: [:]
        )
        let (snapshot, _) = try #require(engine.scrollSnapshot(near: 0, palette: .fallback))
        for offset in [0.0, 30, 950, 3800] {
            let recorded = try SoftwareRenderer.render(try #require(snapshot.displayList(at: offset)))
            let scrolled = try SoftwareRenderer.render(engine.paint(scroll: offset).displayList)
            #expect(rgbaBytes(recorded) == rgbaBytes(scrolled))
        }
    }

    @Test("Visible descendants of a hidden element paint", arguments: renderers)
    func visibleDescendants(metal: Bool) throws {
        let result = try colors(
            """
            <section><div></div><p></p><svg width=20 height=20><rect width=10 height=20 fill=red />
            <rect x=10 width=10 height=20 fill=red style="visibility:visible" /></svg></section>
            """,
            css: """
                section { visibility:hidden; background:blue; height:40px; line-height:0 }
                div, p { height:10px; margin:0; background:red } p { visibility:visible }
                """,
            at: [(5, 5), (5, 15), (5, 25), (15, 25), (40, 35)],
            metal: metal
        )
        let red = [255, 0, 0]
        let white = [255, 255, 255]
        #expect(result == [white, red, white, red, white])
    }

    @Test("A collapsed table row shows none of its content", arguments: renderers)
    func collapsedRow(metal: Bool) throws {
        let result = try colors(
            "<table><tr><td><p></p></td></tr></table>",
            css:
                "tr { visibility:collapse } p { width:40px; height:40px; background:red; visibility:visible }",
            at: [(20, 20)],
            metal: metal
        )
        #expect(result == [[255, 255, 255]])
    }

    @Test("Shapes in a hidden svg element follow the styles of a user action")
    func hiddenShapesFollowActions() throws {
        for style in [
            "section:hover rect { visibility:visible }", "section:hover svg { visibility:visible }",
        ] {
            let document = HTMLParser.parse(
                "<section><svg width=20 height=20><rect width=20 height=20 fill=red /></svg></section>"
            )
            let engine = LayoutEngine(
                document,
                css: "body { margin:0 } svg { display:block; visibility:hidden } \(style)",
                viewport: CGSize(width: 20, height: 20),
                images: [:],
                fonts: [:]
            )
            let section = try #require(document.descendants.first { $0.tag == "section" })
            func center() throws -> [UInt8] {
                Array(rgbaBytes(try SoftwareRenderer.render(engine.paint(scroll: 0).displayList))[840..<843])
            }
            #expect(try center() == [255, 255, 255])
            section.userActionState.insert(.hover)
            #expect(engine.updateUserActions(.hover))
            #expect(try center() == [255, 0, 0])
            section.userActionState.remove(.hover)
            #expect(engine.updateUserActions(.hover))
            #expect(try center() == [255, 255, 255])
        }
    }

    @Test(
        "Gradients support color hints, single stops, zero radii, and carried-forward none channels",
        arguments: renderers
    )
    func gradientEdgeCases(metal: Bool) throws {
        let size = CGSize(width: 100, height: 20)

        let hinted = try colors(
            "<div></div>",
            css: "div { width:100px; height:20px; background:linear-gradient(to right, red, 25%, blue) }",
            at: [(25, 10), (50, 10)],
            metal: metal,
            size: size
        )
        #expect(isClose(hinted[0], [126, 0, 129], within: 4))
        #expect(isClose(hinted[1], [74, 0, 181], within: 4))

        let stepped = try colors(
            "<div></div>",
            css: "div { width:100px; height:20px; background:linear-gradient(to right, red, 0%, blue) }",
            at: [(10, 10)],
            metal: metal,
            size: size
        )
        #expect(isClose(stepped[0], [0, 0, 255], within: 2))

        let singleStop = try colors(
            "<div></div>",
            css: "div { width:100px; height:20px; background:linear-gradient(red) }",
            at: [(10, 10), (90, 10)],
            metal: metal,
            size: size
        )
        #expect(singleStop == [[255, 0, 0], [255, 0, 0]])

        let repeatingSingle = try colors(
            "<div></div>",
            css: "div { width:100px; height:20px; background:repeating-linear-gradient(rgb(0 128 0)) }",
            at: [(50, 10)],
            metal: metal,
            size: size
        )
        #expect(isClose(repeatingSingle[0], [0, 128, 0], within: 2))

        for gradient in [
            "radial-gradient(circle 0px, red, blue)",
            "radial-gradient(0px 30px, red, blue)",
            "radial-gradient(30px 0px, red, blue)",
            "radial-gradient(0px 0px, red, blue)",
        ] {
            let zeroRadius = try colors(
                "<div></div>",
                css: "div { width:100px; height:20px; background:\(gradient) }",
                at: [(50, 10)],
                metal: metal,
                size: size
            )
            #expect(isClose(zeroRadius[0], [0, 0, 255], within: 2))
        }

        let carriedNone = try colors(
            "<div></div>",
            css:
                "div { width:100px; height:20px; background:linear-gradient(to right, rgb(none 255 0), rgb(100 0 0)) }",
            at: [(25, 10), (75, 10)],
            metal: metal,
            size: size
        )
        #expect(isClose(carriedNone[0], [100, 191, 0], within: 4))
        #expect(isClose(carriedNone[1], [100, 64, 0], within: 4))

        let middleNone = try colors(
            "<div></div>",
            css:
                "div { width:100px; height:20px; background:linear-gradient(to right, rgb(100 0 0), rgb(none 255 0), rgb(200 0 255)) }",
            at: [(25, 10), (75, 10)],
            metal: metal,
            size: size
        )
        #expect(isClose(middleNone[0], [100, 128, 0], within: 4))
        #expect(isClose(middleNone[1], [200, 128, 128], within: 4))

        let alphaNone = try colors(
            "<div></div>",
            css:
                "body { background:white } div { width:100px; height:20px; background:linear-gradient(to right, rgb(none 0 0 / none), rgb(100 0 0 / 0.5)) }",
            at: [(25, 10)],
            metal: metal,
            size: size
        )
        // Carried-forward red=100, alpha=0.5 composited over white(255) -> (178, 128, 128).
        #expect(isClose(alphaNone[0], [178, 128, 128], within: 4))

        let malformed = try colors(
            "<div></div>",
            css: """
                div { width:100px; height:20px; background:green;
                      background-image:linear-gradient(25%, red, blue) }
                """,
            at: [(50, 10)],
            metal: metal,
            size: size
        )
        #expect(isClose(malformed[0], [0, 128, 0], within: 2))
    }

    @Test("background-blend-mode blends layers and color in an isolated group", arguments: renderers)
    func backgroundBlendMode(metal: Bool) throws {
        // Blend modes against background-color do not bleed into the backdrop behind.
        for (mode, expected) in [
            ("multiply", [47, 42, 11]),
            ("screen", [173, 198, 109]),
            ("difference", [20, 120, 60]),
        ] {
            let result = try colors(
                "<div></div>",
                css: """
                    body { background:rgb(255, 0, 0) }
                    div {
                        width:20px; height:20px;
                        background-color:rgb(100, 60, 30);
                        background-image:linear-gradient(rgb(120, 180, 90), rgb(120, 180, 90));
                        background-blend-mode:\(mode);
                    }
                    """,
                at: [(10, 10), (40, 10)],
                metal: metal
            )
            #expect(isClose(result[0], expected), "\(mode): \(result[0]) not \(expected)")
            #expect(result[1] == [255, 0, 0])
        }

        // Transparent background-color isolates the layer from the parent backdrop.
        let isolated = try colors(
            "<section><div></div></section>",
            css: """
                section { background:yellow; height:30px }
                div {
                    width:20px; height:20px;
                    background-image:linear-gradient(cyan, cyan);
                    background-blend-mode:multiply;
                }
                """,
            at: [(10, 10), (40, 10)],
            metal: metal
        )
        #expect(isClose(isolated[0], [0, 255, 255]))
        #expect(isClose(isolated[1], [255, 255, 0]))

        // Multiple layers blend bottom-to-top, cycling the shorter blend-mode list.
        // Base (100,100,100) + screen blue -> (100,100,255)
        // + multiply red -> (100,0,0) + screen lime -> (100,255,0).
        let multi = try colors(
            "<div></div>",
            css: """
                body { background:white }
                div {
                    width:20px; height:20px;
                    background-color:rgb(100, 100, 100);
                    background-image:
                        linear-gradient(rgb(0, 255, 0), rgb(0, 255, 0)),
                        linear-gradient(rgb(255, 0, 0), rgb(255, 0, 0)),
                        linear-gradient(rgb(0, 0, 255), rgb(0, 0, 255));
                    background-blend-mode:screen, multiply;
                }
                """,
            at: [(10, 10)],
            metal: metal
        )
        #expect(isClose(multi[0], [100, 255, 0]), "multi: \(multi[0])")

        // Rounded corners clip the blended layer inside the element.
        let rounded = try colors(
            "<div></div>",
            css: """
                body { background:red }
                div {
                    width:30px; height:30px; border-radius:10px;
                    background-color:cyan;
                    background-image:linear-gradient(yellow, yellow);
                    background-blend-mode:multiply;
                }
                """,
            at: [(15, 15), (0, 0)],
            metal: metal
        )
        #expect(isClose(rounded[0], [0, 255, 0]))
        #expect(isClose(rounded[1], [255, 0, 0]))

        // Per-layer background-clip limits where the blended layer mixes with background-color.
        let clipped = try colors(
            "<div></div>",
            css: """
                body { background:red }
                div {
                    width:20px; height:20px; padding:10px;
                    background-color:cyan;
                    background-image:linear-gradient(yellow, yellow), none;
                    background-clip:content-box, border-box;
                    background-blend-mode:multiply, normal;
                }
                """,
            at: [(20, 20), (5, 5)],
            metal: metal
        )
        #expect(isClose(clipped[0], [0, 255, 0]))
        #expect(isClose(clipped[1], [0, 255, 255]))
    }

    @Test(
        "image(<color>) and cross-fade() render solid colors, fallbacks, and weighted blends",
        arguments: renderers
    )
    func imageFunctionAndCrossFadeRendering(metal: Bool) throws {
        // 1. image(red)
        let solid = try colors(
            "<div></div>",
            css: "div { width:20px; height:20px; background-image: image(red); }",
            at: [(10, 10)],
            metal: metal
        )
        #expect(isClose(solid[0], [255, 0, 0]))

        // 2. image(currentColor)
        let currentColor = try colors(
            "<div></div>",
            css:
                "div { width:20px; height:20px; color: rgb(0, 128, 255); background-image: image(currentColor); }",
            at: [(10, 10)],
            metal: metal
        )
        #expect(isClose(currentColor[0], [0, 128, 255]))

        // 3. image(url(missing), green) fallback
        let fallback = try colors(
            "<div></div>",
            css:
                "div { width:20px; height:20px; background-image: image(url(missing.png), rgb(0, 200, 0)); }",
            at: [(10, 10)],
            metal: metal
        )
        #expect(isClose(fallback[0], [0, 200, 0]))

        // 4. cross-fade(25% image(red), 75% image(blue)) -> (64, 0, 191)
        let weighted = try colors(
            "<div></div>",
            css:
                "div { width:20px; height:20px; background-image: cross-fade(25% image(red), 75% image(blue)); }",
            at: [(10, 10)],
            metal: metal
        )
        #expect(isClose(weighted[0], [64, 0, 191], within: 3))

        // 5. Unweighted cross-fade(image(red), image(blue)) -> (128, 0, 128)
        let equal = try colors(
            "<div></div>",
            css: "div { width:20px; height:20px; background-image: cross-fade(image(red), image(blue)); }",
            at: [(10, 10)],
            metal: metal
        )
        #expect(isClose(equal[0], [128, 0, 128], within: 3))

        // 6. Gradient cross-fade(50% linear-gradient(red, red), 50% linear-gradient(lime, lime)) -> (128, 128, 0)
        let gradients = try colors(
            "<div></div>",
            css: """
                div {
                  width: 20px; height: 20px;
                  background-image: cross-fade(50% linear-gradient(red, red), 50% linear-gradient(rgb(0, 255, 0), rgb(0, 255, 0)));
                }
                """,
            at: [(10, 10)],
            metal: metal
        )
        #expect(isClose(gradients[0], [128, 128, 0], within: 3))
    }
}
