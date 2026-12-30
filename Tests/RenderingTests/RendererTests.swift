import ColorSync
import CoreGraphics
import CoreText
import Foundation
import Graphics
import HTML
import Layout
import Metal
import XCTest

@testable import Rendering

final class RendererTests: XCTestCase {
    func testScrollBetweenPaintsKeepsFixedLayersInFrontOfClippedContent() throws {
        let lines = (0..<20).map { "row\($0)" }.joined(separator: "\n")
        let layout = LayoutEngine(
            HTMLParser.parse(
                """
                <header></header><main><div></div></main><aside><i></i></aside>
                <svg width="16" height="16"><rect width="12" height="12" fill="blue"/></svg>
                <pre>\(lines)</pre>
                """
            ),
            css: """
                body { margin:0; height:300px; position:relative; padding-top:112.25px; background:#ffe }
                header { position:fixed; top:4px; width:21px; height:9px; background:blue }
                main { overflow:hidden; border-radius:9px; width:36px; height:28px }
                div { height:60px; background:linear-gradient(red, green) }
                aside { position:absolute; top:166px; width:16px; height:44px; transform:rotate(180deg) }
                i { display:block; height:8px; background:green }
                svg { position:absolute; top:258px; left:4px }
                pre { position:absolute; top:0; left:22px; width:16px; margin:0;
                      overflow:auto; font:10px/15px Menlo }
                """,
            viewport: CGSize(width: 40, height: 36),
            images: [:],
            fonts: [:],
            scale: 2
        )
        let (snapshot, _) = try XCTUnwrap(layout.scrollSnapshot(palette: .fallback))
        XCTAssertNil(snapshot.displayList(at: 110.25))
        XCTAssertNil(snapshot.displayList(at: 196), "A clipped rotation depends on the visible descendants")
        XCTAssertNil(snapshot.displayList(at: 246), "An offscreen vector still needs its first rasterization")
        let (nearby, _) = try XCTUnwrap(layout.scrollSnapshot(near: 224, palette: .fallback))
        for (scene, offset) in [(snapshot, 110.5), (nearby, 246), (snapshot, 88)] {
            let view = try SoftwareRenderer.render(XCTUnwrap(scene.displayList(at: offset)), scale: 2)
            let expected = try SoftwareRenderer.render(layout.paint(scroll: offset).displayList, scale: 2)
            XCTAssertTrue(rgbaBytes(view) == rgbaBytes(expected), "Scroll at \(offset)")
        }
    }

    func testImageToneCurveBeforeReduction() throws {
        // Keep sRGB primaries and give the three channels a simple ICC gamma of 2.
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let data = try XCTUnwrap(space.copyICCData())
        let base = try XCTUnwrap(ColorSyncProfileCreate(data, nil)).takeRetainedValue()
        let profile = try XCTUnwrap(ColorSyncProfileCreateMutableCopy(base)).takeRetainedValue()
        let curve = Data("curv".utf8) + Data([0, 0, 0, 0, 0, 0, 0, 1, 2, 0])
        for tag in ["rTRC", "gTRC", "bTRC"] {
            ColorSyncProfileSetTag(profile, tag as CFString, curve as CFData)
        }
        let encoded = try XCTUnwrap(ColorSyncProfileCopyData(profile, nil)).takeRetainedValue()
        let rgb = try XCTUnwrap(CGColorSpace(iccData: encoded))
        let row: [UInt8] = [8, 10, 12, 255, 32, 0, 128, 128]
        let control = try rgbaImage(width: 2, height: 2, pixels: row + row)
        let image = try XCTUnwrap(control.copy(colorSpace: rgb))
        var reduced = [BitmapMip.Pixel.zero]
        let seeded = reduced.withUnsafeMutableBufferPointer {
            BitmapMip(width: 2, height: 2).seed(from: image, into: $0)
        }
        XCTAssertTrue(seeded)
        XCTAssertEqual(reduced[0], [19, 2, 67, 191])
        let list = DisplayList(
            size: CGSize(width: 5, height: 2),
            commands: [
                .image(image, CGRect(x: 0, y: 0, width: 2, height: 2)),
                .image(image, CGRect(x: 2, y: 0, width: 1, height: 1)),
                .image(control, CGRect(x: 3, y: 0, width: 2, height: 2)),
            ]
        )
        func check(_ output: CGImage) {
            // Square the straight components, apply the sRGB transfer function and premultiply.
            XCTAssertEqual(pixel(output, x: 0, y: 0), [3, 5, 7, 255])
            XCTAssertEqual(pixel(output, x: 1, y: 0), [35, 0, 128, 128])
            XCTAssertEqual(pixel(output, x: 2, y: 0), [19, 2, 67, 191])
            XCTAssertEqual(pixel(output, x: 3, y: 0), [8, 10, 12, 255])
        }
        check(try SoftwareRenderer.render(list))
        try requireMetal()
        check(try MetalRenderer().render(list))
    }

    func testAutomaticReductionSamplesPixelCentersBeforeTheFirstMipLevel() throws {
        let row: [UInt8] = (0..<6).flatMap { [0, UInt8($0 % 2) * 224, 0, 255] }
        let source = try rgbaImage(width: 6, height: 3, pixels: row + row + row)
        let list = DisplayList(
            size: CGSize(width: 5, height: 4),
            commands: [
                .image(source, CGRect(x: 0, y: 0, width: 5, height: 2)),
                .image(source, CGRect(x: 0, y: 2, width: 4, height: 2)),
            ]
        )
        func check(_ image: CGImage) {
            // Map destination centers to the source and truncate the bilinear weights to sixteenths.
            XCTAssertEqual((0..<5).map { pixel(image, x: $0, y: 0)[1] }, [14, 168, 112, 70, 196])
            XCTAssertEqual((0..<4).map { pixel(image, x: $0, y: 2)[1] }, [56, 56, 168, 168])
        }
        check(try SoftwareRenderer.render(list))
        try requireMetal()
        check(try MetalRenderer().render(list))
    }

    func testImageMaskUsesAlphaAcrossTheRotatedElementAndItsChildren() throws {
        let white: [UInt8] = [255, 255, 255, 255]
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let mask = try rgbaImage(width: 2, height: 1, pixels: [0, 0, 0, 255, 0, 0, 0, 0])
        let result = LayoutEngine.render(
            HTMLParser.parse("<div><p></p></div><div class=turned><p></p></div>"),
            css: """
                body, p { margin: 0 }
                div { width: 12px; height: 12px; background: red; --shape: url(shape);
                      mask: var(--shape) no-repeat; mask-size: 100% 100% }
                p { height: 6px; background: blue }
                .turned { transform: rotate(.25turn) }
                """,
            viewport: CGSize(width: 12, height: 24),
            images: ["shape": mask]
        )
        func check(_ image: CGImage) {
            XCTAssertEqual(pixel(image, x: 1, y: 1), blue)
            XCTAssertEqual(pixel(image, x: 1, y: 10), red)
            XCTAssertEqual(pixel(image, x: 10, y: 1), white)
            XCTAssertEqual(pixel(image, x: 1, y: 13), red)
            XCTAssertEqual(pixel(image, x: 10, y: 13), blue)
            XCTAssertEqual(pixel(image, x: 1, y: 22), white)
        }
        check(try SoftwareRenderer.render(result.displayList))
        try requireMetal()
        check(try MetalRenderer().render(result.displayList))
    }

    /// A wave keeps its middle on one row, and its crests reach the same distance above and
    /// below it. Two pixels of thickness repeat every 1 + 2 * round(4.5) = 11 pixels.
    func testWavyLinesRepeatWithoutSeamsInBothRenderers() throws {
        try requireMetal()
        for (color, ink) in [("red", 0), ("rgb(255 0 0 / 50%)", 128)] {
            let list = LayoutEngine.render(
                HTMLParser.parse("<a>abc<b>def</b> ghi</a>"),
                css: """
                    body { margin: 0; font: 20px/40px Menlo; color: transparent }
                    a { text-decoration: underline wavy \(color) 2px; text-decoration-skip-ink: none }
                    """,
                viewport: CGSize(width: 140, height: 40)
            ).displayList
            for image in [try SoftwareRenderer.render(list), try MetalRenderer().render(list)] {
                let columns = (0..<110).map { x in (0..<40).map { pixel(image, x: x, y: $0)[1] } }
                for x in 0..<(columns.count - 11) { XCTAssertEqual(columns[x], columns[x + 11], "\(x)") }
                let rows = (0..<40).map { y in columns.contains { $0[y] < 250 } }
                let top = try XCTUnwrap(rows.firstIndex(of: true))
                XCTAssertEqual(rows.lastIndex(of: true), top + 6)
                XCTAssertEqual(rows.count { $0 }, 7)
                let darkest = columns.joined().min() ?? 255
                XCTAssertEqual(Double(darkest), Double(ink), accuracy: 3)
            }
        }
    }

    /// A one-color background clipped to transparent text looks like text of that color.
    /// Padding keeps overhanging glyph edges inside the border box, which clips them.
    func testBackgroundsClippedToTextShowOnlyThroughGlyphsAndDecorations() throws {
        let viewport = CGSize(width: 120, height: 120)
        func render(_ markup: String, _ css: String) throws -> [[UInt8]] {
            let list = LayoutEngine.render(
                HTMLParser.parse(markup),
                css: """
                    body { margin: 4px; font: 20px/24px Helvetica }
                    u { text-decoration: underline }
                    span { padding: 0 4px; box-decoration-break: clone }
                    \(css)
                    """,
                viewport: viewport
            ).displayList
            return try [SoftwareRenderer.render(list), MetalRenderer().render(list)].map(rgbaBytes)
        }
        try requireMetal()
        let clipped = "background: red; background-clip: text; color: transparent"
        for (markup, target) in [
            ("<div>Plain <b>bold</b> <u>under</u></div>", "div"),
            ("<div style='display:flow-root'><p>Nested</p><p style='float:left'>float</p></div>", "div"),
            ("<div>ab <span>wrapped inline <u>text</u> run</span></div>", "span"),
            ("<div><span>a <i style='display:inline-block'>box</i></span></div>", "span"),
            ("<div><em style='opacity:.5'>x <span>faded</span></em></div>", "span"),
            ("<table><tr height=60><td><u>cell</u></table>", "td"),
        ] {
            let expected = try render(markup, "\(target) { color: red }")
            let actual = try render(markup, "\(target) { \(clipped) }")
            let blank = try render("", "")
            for renderer in expected.indices {
                XCTAssertNotEqual(expected[renderer], blank[renderer], markup)
                let difference =
                    zip(expected[renderer], actual[renderer])
                    .map { abs(Int($0) - Int($1)) }.max() ?? 0
                XCTAssertLessThanOrEqual(difference, 24, "\(markup), renderer \(renderer)")
            }
        }
        // Selecting other text moves the background and its mask together.
        let engine = LayoutEngine(
            HTMLParser.parse("<div>ab <span>cd</span></div>"),
            css: "body { margin: 9px } span { \(clipped) }",
            viewport: viewport,
            images: [:],
            fonts: [:],
            scale: 1
        )
        let selection = TextSelection(anchor: 0, focus: 1)
        let selected = engine.paint(scroll: 0, selection: selection, palette: .fallback).displayList
        let plain = engine.paint(scroll: 0).displayList
        let ends = try [selected, plain].map { try SoftwareRenderer.render($0) }
        XCTAssertNotEqual(rgbaBytes(ends[0]), rgbaBytes(ends[1]))
        let tail = CGRect(x: 26, y: 0, width: 94, height: 120)
        let tails = try ends.map { try rgbaBytes(XCTUnwrap($0.cropping(to: tail))) }
        XCTAssertEqual(tails[0], tails[1])
        XCTAssertTrue(tails[0].contains { $0 < 128 })
        // Text keeps its own ink above the clipped background, and other layers keep their boxes.
        let covered = try render(
            "<div>Ink</div>",
            "div { background: red; background-clip: text; color: blue }"
        )
        XCTAssertEqual(covered[0][3], 255)
        let layered = try render(
            "<div>Ink</div>",
            """
            div { color: transparent; background-image: linear-gradient(red, red), linear-gradient(blue, blue);
                  background-clip: text, border-box }
            """
        )
        let base = try render("<div>Ink</div>", "div { color: red; background: blue }")
        for renderer in base.indices {
            let difference = zip(base[renderer], layered[renderer]).map { abs(Int($0) - Int($1)) }.max() ?? 0
            XCTAssertLessThanOrEqual(difference, 24)
        }
    }

    func testTextFillColorOverridesColorForGlyphs() throws {
        let viewport = CGSize(width: 80, height: 40)
        func render(_ css: String) throws -> [UInt8] {
            let list = LayoutEngine.render(
                HTMLParser.parse("<div>Ab <b>cd</b></div>"),
                css: "div { font: 20px Helvetica } \(css)",
                viewport: viewport
            ).displayList
            return try rgbaBytes(SoftwareRenderer.render(list))
        }
        XCTAssertEqual(
            try render("div { color: red; -webkit-text-fill-color: blue }"),
            try render("div { color: blue }")
        )
        XCTAssertEqual(
            try render("div { -webkit-text-fill-color: currentcolor } b { color: red }"),
            try render("b { color: red }")
        )
    }

    func testImageRenderingInheritsAndKeepsIntegralEnlargementsSharp() throws {
        let colors: [UInt8] = [255, 0, 0, 255, 0, 0, 255, 255]
        let source = try rgbaImage(width: 2, height: 1, pixels: colors)
        let red = Array(colors[..<4])
        let blue = Array(colors[4...])
        let viewport = CGSize(width: 6, height: 9)
        let result = LayoutEngine.render(
            HTMLParser.parse(
                "<div><img src=bitmap><img src=bitmap class=crisp><img src=bitmap class=smooth></div>"
            ),
            css: """
                body { margin: 0 }
                div { image-rendering: pixelated }
                img { display: block; width: 6px; height: 3px }
                .crisp { image-rendering: crisp-edges }
                .smooth { image-rendering: auto }
                """,
            viewport: viewport,
            images: ["bitmap": source]
        )
        let reference = DisplayList(
            size: viewport,
            commands: [.image(source, CGRect(x: 0, y: 6, width: 6, height: 3))]
        )
        func compare(_ rendered: CGImage, defaultImage: CGImage) {
            for x in 0..<6 {
                XCTAssertEqual(pixel(rendered, x: x, y: 1), x < 3 ? red : blue)
                XCTAssertEqual(pixel(rendered, x: x, y: 4), x < 3 ? red : blue)
                XCTAssertEqual(pixel(rendered, x: x, y: 7), pixel(defaultImage, x: x, y: 7))
            }
            XCTAssertNotEqual(pixel(defaultImage, x: 2, y: 7), red)
        }
        compare(
            try SoftwareRenderer.render(result.displayList),
            defaultImage: try SoftwareRenderer.render(reference)
        )
        try requireMetal()
        let gpu = try MetalRenderer()
        compare(try gpu.render(result.displayList), defaultImage: try gpu.render(reference))
    }

    func testBackgroundImageRenderingMatchesAcrossSingleAndTiledLayers() throws {
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let source = try rgbaImage(width: 2, height: 1, pixels: red + blue)
        let viewport = CGSize(width: 12, height: 18)
        let result = LayoutEngine.render(
            HTMLParser.parse(
                """
                <div class="single smooth"></div>
                <div class="single crisp"></div>
                <div class="single pixel"></div>
                <div class="tiled smooth"></div>
                <div class="tiled crisp"></div>
                <div class="tiled pixel"></div>
                """
            ),
            css: """
                body { margin: 0 }
                div { width: 12px; height: 3px; background-image: url(bitmap); background-size: 6px 3px }
                .single { background-repeat: no-repeat }
                .tiled { background-repeat: repeat }
                .smooth { image-rendering: auto }
                .crisp { image-rendering: crisp-edges }
                .pixel { image-rendering: pixelated }
                """,
            viewport: viewport,
            images: ["bitmap": source]
        )

        func check(_ rendered: CGImage) {
            // Single upscaled background: auto blends around the midpoint (x = 2, 3),
            // while crisp-edges and pixelated stay sharp red/blue steps.
            XCTAssertNotEqual(pixel(rendered, x: 2, y: 1), red)
            XCTAssertNotEqual(pixel(rendered, x: 3, y: 1), blue)
            for x in 0..<6 {
                XCTAssertEqual(pixel(rendered, x: x, y: 4), x < 3 ? red : blue)
                XCTAssertEqual(pixel(rendered, x: x, y: 7), x < 3 ? red : blue)
            }
            // Tiled upscaled background: both tiles blend under auto and stay sharp under crisp/pixelated.
            XCTAssertNotEqual(pixel(rendered, x: 2, y: 10), red)
            XCTAssertNotEqual(pixel(rendered, x: 8, y: 10), red)
            for x in 0..<12 {
                let expected = (x % 6) < 3 ? red : blue
                XCTAssertEqual(pixel(rendered, x: x, y: 13), expected)
                XCTAssertEqual(pixel(rendered, x: x, y: 16), expected)
            }
        }

        let software = try SoftwareRenderer.render(result.displayList)
        check(software)
        try requireMetal()
        let metal = try MetalRenderer().render(result.displayList)
        check(metal)

        // Spaced tiling exercises the paintPattern fallback in Software and patternColor in Metal.
        let spaced = LayoutEngine.render(
            HTMLParser.parse("<div class='smooth'></div><div class='pixel'></div>"),
            css: """
                body { margin: 0 }
                div { width: 14px; height: 2px; background: url(bitmap) 0 0 / 6px 2px space }
                .smooth { image-rendering: auto }
                .pixel { image-rendering: pixelated }
                """,
            viewport: CGSize(width: 14, height: 4),
            images: ["bitmap": source]
        ).displayList
        func checkSpaced(_ rendered: CGImage) {
            XCTAssertNotEqual(pixel(rendered, x: 2, y: 0), red)
            XCTAssertNotEqual(pixel(rendered, x: 3, y: 0), blue)
            XCTAssertNotEqual(pixel(rendered, x: 10, y: 0), red)
            for x in 0..<6 {
                XCTAssertEqual(pixel(rendered, x: x, y: 2), x < 3 ? red : blue)
                XCTAssertEqual(pixel(rendered, x: x + 8, y: 2), x < 3 ? red : blue)
            }
        }
        checkSpaced(try SoftwareRenderer.render(spaced))
        checkSpaced(try MetalRenderer().render(spaced))
    }

    func testObjectPositionUsesTheSpaceLeftByTheFittedImage() throws {
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let white: [UInt8] = [255, 255, 255, 255]
        let source = try rgbaImage(width: 2, height: 1, pixels: red + blue)
        let result = LayoutEngine.render(
            HTMLParser.parse(
                "<img src=a><img src=a class=small><img src=a class=edge><img src=a class=corner>"
            ),
            css: """
                body { margin: 0 }
                img { display: block; width: 8px; height: 8px; image-rendering: pixelated;
                      object-fit: cover; object-position: 25% }
                .small { object-fit: contain; object-position: center 75% }
                .edge { object-fit: scale-down; object-position: bottom 1px right 2px }
                .corner { object-position: top right; object-position: left top 2px }
                """,
            viewport: CGSize(width: 10, height: 32),
            images: ["a": source]
        )
        func check(_ image: CGImage) {
            XCTAssertEqual(pixel(image, x: 5, y: 4), red)
            XCTAssertEqual(pixel(image, x: 6, y: 4), blue)
            XCTAssertEqual(pixel(image, x: 8, y: 4), white)
            XCTAssertEqual(pixel(image, x: 1, y: 10), white)
            XCTAssertEqual(pixel(image, x: 1, y: 11), red)
            XCTAssertEqual(pixel(image, x: 5, y: 22), blue)
            XCTAssertEqual(pixel(image, x: 6, y: 22), white)
            XCTAssertEqual(pixel(image, x: 0, y: 28), blue)
        }
        check(try SoftwareRenderer.render(result.displayList))
        try requireMetal()
        check(try MetalRenderer().render(result.displayList))
    }

    func testCoverReducesTheSourceCropIndependentlyOfAncestorClips() throws {
        let stripe: [UInt8] = (0..<32).flatMap { [0, UInt8($0 / 2 % 2) * 224, 0, 255] }
        let source = try rgbaImage(
            width: 32,
            height: 12,
            pixels: Array(repeating: stripe, count: 12).flatMap { $0 }
        )
        let layout = LayoutEngine.render(
            HTMLParser.parse("<img src=a><div><img src=a></div><img src=a class=left>"),
            css: """
                body { margin: 0 }
                img { display: block; width: 7px; height: 4px; object-fit: cover }
                div { width: 2px; overflow: hidden }
                .left { object-position: left }
                """,
            viewport: CGSize(width: 8, height: 12),
            images: ["a": source]
        )
        func check(_ image: CGImage) {
            // The centered crop encloses columns 5…26. Each adjacent pair
            // contains one green and one black sample, regardless of outer clipping.
            for x in 0..<7 {
                XCTAssertEqual(pixel(image, x: x, y: 0), [0, 112, 0, 255])
                XCTAssertEqual(pixel(image, x: x, y: 4), x < 2 ? [0, 112, 0, 255] : [255, 255, 255, 255])
            }
            XCTAssertEqual(pixel(image, x: 0, y: 8), [0, 56, 0, 255])
        }
        check(try SoftwareRenderer.render(layout.displayList))
        try requireMetal()
        check(try MetalRenderer().render(layout.displayList))
    }

    func testImageRenderingScalesCanvasBeforeClippingItsPixels() throws {
        let canvas = try XCTUnwrap(CanvasBitmap(width: 2, height: 1))
        let colors: [UInt8] = [255, 0, 0, 255, 0, 0, 255, 255]
        XCTAssertTrue(
            canvas.replace(
                colors,
                width: 2,
                height: 1,
                at: .zero,
                dirty: CGRect(x: 0, y: 0, width: 2, height: 1)
            )
        )
        let viewport = CGSize(width: 10, height: 6)
        let layout = LayoutEngine(
            HTMLParser.parse("<div><canvas></canvas><canvas class=crisp></canvas></div>"),
            sheet: LayoutEngine.styleSheet(
                css: """
                    body { margin: 0 }
                    div { width: 7px; overflow: hidden; image-rendering: pixelated }
                    canvas { display: block; width: 9px; height: 3px }
                    .crisp { image-rendering: crisp-edges }
                    """,
                scriptingEnabled: true,
                viewportWidth: viewport.width
            ),
            viewport: viewport,
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            canvasProvider: { _ in (CGSize(width: 2, height: 1), canvas.image) }
        )
        let list = layout.paint(scroll: 0).displayList
        let red = Array(colors[..<4])
        let blue = Array(colors[4...])
        func compare(_ rendered: CGImage) {
            XCTAssertEqual(pixel(rendered, x: 3, y: 1), red)
            let transition = pixel(rendered, x: 4, y: 1)
            XCTAssertEqual(transition[1], 0)
            XCTAssertEqual(transition[3], 255)
            XCTAssertTrue((126...129).contains(transition[0]) && (126...129).contains(transition[2]))
            XCTAssertEqual(pixel(rendered, x: 6, y: 1), blue)
            for x in 0..<7 {
                XCTAssertTrue([red, blue].contains(pixel(rendered, x: x, y: 4)))
            }
            XCTAssertEqual(pixel(rendered, x: 7, y: 1), [255, 255, 255, 255])
            XCTAssertEqual(pixel(rendered, x: 7, y: 4), [255, 255, 255, 255])
        }
        compare(try SoftwareRenderer.render(list))
        try requireMetal()
        compare(try MetalRenderer().render(list))
    }

    func testRangeControlPaintsNormalizedValuesWithinItsContentBox() throws {
        let cases: [(attributes: String, fraction: Double)] = [
            ("", 0.5),
            ("min=0 max=100 step=20 value=50", 0.6),
            ("min=0 max=9 step=4 value=40", 8.0 / 9),
            ("min=-10 max=50 value=-100", 0),
            ("min=10 max=5 value=12", 0),
            ("step=any value=37.5", 0.375),
            ("value=25 step=30", 0.25),
            ("min=0 max=3 value=1.5 step=0", 2.0 / 3),
            ("min=0 max=0.5 value=0.15 step=0.1", 0.4),
            ("min=0.1 max=0.3 value=0.3 step=0.1", 1),
            ("min=0 max=5.e1 value=25", 0.5),
            ("step=ANY value='+25'", 0.5),
            ("min=-1e308 max=1e308 value=0 step=any", 0.5),
        ]
        let metal = MTLCreateSystemDefaultDevice() == nil ? nil : try MetalRenderer()
        for sample in cases {
            let layout = LayoutEngine.render(
                HTMLParser.parse("<input type=range \(sample.attributes)>"),
                css: """
                    body { margin: 0 }
                    input { margin: 0; width: 116px; height: 24px; vertical-align: top; accent-color: red }
                    """,
                viewport: CGSize(width: 130, height: 36)
            )
            let x = Int((8 + 100 * sample.fraction).rounded())
            let image = try SoftwareRenderer.render(layout.displayList)
            XCTAssertEqual(pixel(image, x: x, y: 7), [255, 0, 0, 255], sample.attributes)
            XCTAssertEqual(pixel(image, x: 126, y: 7), [255, 255, 255, 255], sample.attributes)
            if let metal {
                let gpu = try metal.render(layout.displayList)
                let trackX = x > 58 ? 4 : 111
                for (column, row) in [(x, 7), (trackX, 12), (126, 7)] {
                    XCTAssertEqual(
                        pixel(gpu, x: column, y: row),
                        pixel(image, x: column, y: row),
                        sample.attributes
                    )
                }
            }
        }
    }

    func testRangeControlMirrorsItsTrackAndSuppressesNativePaintWhenRequested() throws {
        let document = HTMLParser.parse(
            """
            <div dir=RTL><input class=slider type=RANGE value=25></div>
            <input class=slider type=range value=25 disabled>
            <input class=slider type=range style='appearance:auto; -webkit-appearance:none; background:yellow'>
            <input class=slider type=text style='box-sizing:border-box; background:#efefef'>
            <input class=slider type=range style='accent-color:auto'>
            """
        )
        let layout = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; accent-color: red }
                .slider { display: block; margin: 0; width: 116px; height: 24px }
                """,
            viewport: CGSize(width: 130, height: 124)
        )
        let image = try SoftwareRenderer.render(layout.displayList)
        // Zero-margin block controls align to the right edge of their RTL containing block.
        let rtlLeft = 130 - 116
        XCTAssertEqual(pixel(image, x: rtlLeft + 83, y: 7), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: rtlLeft + 33, y: 7), [255, 255, 255, 255])
        XCTAssertEqual(pixel(image, x: rtlLeft + 98, y: 12), [255, 0, 0, 255])
        XCTAssertNotEqual(pixel(image, x: 33, y: 31), [255, 0, 0, 255])
        XCTAssertNotEqual(pixel(image, x: 33, y: 31), [255, 255, 255, 255])
        XCTAssertEqual(pixel(image, x: 83, y: 31), [255, 255, 255, 255])
        XCTAssertEqual(pixel(image, x: 58, y: 60), [255, 255, 0, 255])
        XCTAssertEqual(pixel(image, x: 58, y: 84), [239, 239, 239, 255])
        XCTAssertEqual(pixel(image, x: 58, y: 103), [0, 117, 255, 255])
    }

    func testStyledFormControlPseudoElementsPaintCustomParts() throws {
        let document = HTMLParser.parse(
            """
            <input id="range" type="range" value="50">
            <div dir="rtl"><input id="rtl-range" type="range" value="0"></div>
            <progress id="prog" max="100" value="50"></progress>
            <input id="file-plain" type="file">
            <input id="file-styled" type="file">
            """
        )
        let layout = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                #range, #rtl-range {
                  display: block;
                  margin: 0;
                  width: 100px;
                  height: 24px;
                  appearance: none;
                }
                #range::-webkit-slider-runnable-track,
                #rtl-range::-webkit-slider-runnable-track {
                  background: #00ff00;
                  height: 8px;
                }
                #range::-webkit-slider-thumb,
                #rtl-range::-webkit-slider-thumb {
                  background: #ff0000;
                  width: 20px;
                  height: 20px;
                  border-radius: 4px;
                }
                #prog {
                  display: block;
                  margin: 0;
                  width: 100px;
                  height: 20px;
                }
                #prog::-webkit-progress-bar {
                  background: #0000ff;
                }
                #prog::-webkit-progress-value {
                  background: #ffff00;
                }
                #file-plain, #file-styled {
                  display: block;
                  margin: 0;
                  font: 12px/16px Menlo;
                }
                #file-styled::file-selector-button {
                  background: #ff00ff;
                  color: #ffffff;
                  padding: 4px 10px;
                  border: 2px solid #000000;
                  border-radius: 4px;
                }
                """,
            viewport: CGSize(width: 280, height: 140)
        )
        let image = try SoftwareRenderer.render(layout.displayList)

        // Custom range: track is green away from center thumb; thumb is red at x=50.
        XCTAssertEqual(pixel(image, x: 10, y: 12), [0, 255, 0, 255])
        XCTAssertEqual(pixel(image, x: 50, y: 12), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 90, y: 12), [0, 255, 0, 255])

        // The minimum value puts the thumb at the right end of the right-aligned range.
        let rtlLeft = 280 - 100
        XCTAssertEqual(pixel(image, x: rtlLeft + 90, y: 36), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: rtlLeft + 10, y: 36), [0, 255, 0, 255])

        // Custom progress (y=48...68): left half yellow value, right half blue bar.
        XCTAssertEqual(pixel(image, x: 20, y: 58), [255, 255, 0, 255])
        XCTAssertEqual(pixel(image, x: 80, y: 58), [0, 0, 255, 255])

        // File inputs emit button + status text, and styled ::file-selector-button paints magenta background.
        let drawnText = layout.displayList.commands.compactMap { command -> String? in
            if case .text(let text, _, _, _, _) = command { return text }
            return nil
        }
        XCTAssertTrue(drawnText.contains("Choose File"))
        XCTAssertTrue(drawnText.contains("No file chosen"))
        let hasMagentaFill = layout.displayList.commands.contains { command in
            if case .fill(_, let color, _) = command {
                return color == SIMD4<Float>(1, 0, 1, 1)
            }
            return false
        }
        XCTAssertTrue(hasMagentaFill)
    }

    func testSelectionPaintsOnlyTheSelectedPartOfAnExistingRun() throws {
        let viewport = CGSize(width: 125, height: 60)
        let palette = SelectionPalette(foreground: SIMD4(1, 0, 0, 1), background: SIMD4(0, 0, 1, 1))
        let cases: [(rule: String, background: [UInt8], ink: [UInt8])] = [
            ("", [0, 0, 255, 255], [255, 0, 0, 255]),
            ("background-color: var(--mark)", [0, 255, 0, 255], [0, 0, 0, 255]),
            ("color: red; background-color: transparent", [255, 255, 255, 255], [255, 0, 0, 255]),
            ("color: transparent; background-color: lime", [0, 255, 0, 255], [0, 255, 0, 255]),
        ]
        let metal = MTLCreateSystemDefaultDevice() == nil ? nil : try MetalRenderer()
        for sample in cases {
            let layout = LayoutEngine(
                HTMLParser.parse("<p><span>HHH</span></p>"),
                css:
                    "body,p { margin: 0; font: 24px/40px Menlo; --mark: lime } p::selection { \(sample.rule) }",
                viewport: viewport,
                images: [:],
                fonts: [:]
            )
            let selection = TextSelection(anchor: 1, focus: 2)
            let rect = try XCTUnwrap(layout.selectionRects(for: selection, scroll: 0).first)
            let base = try SoftwareRenderer.render(layout.paint(scroll: 0).displayList)
            let painted = layout.paint(scroll: 0, selection: selection, palette: palette).displayList
            let selected = try SoftwareRenderer.render(painted)
            XCTAssertEqual(
                pixel(selected, x: Int(rect.midX), y: Int(rect.minY.rounded(.up)) + 1),
                sample.background
            )

            let original = rgbaBytes(base)
            let actual = rgbaBytes(selected)
            let sampleColumns = (Int(rect.minX.rounded(.up)) + 1)..<(Int(rect.maxX.rounded(.down)) - 1)
            let sampleRows = (Int(rect.minY.rounded(.up)) + 1)..<(Int(rect.maxY.rounded(.down)) - 1)
            let colors = sampleRows.flatMap { y in
                sampleColumns.map { x in
                    Array(actual[((y * selected.width + x) * 4)..<((y * selected.width + x) * 4 + 4)])
                }
            }
            XCTAssertTrue(colors.contains(sample.ink), sample.rule)
            if sample.ink == sample.background {
                XCTAssertTrue(colors.allSatisfy { $0 == sample.background })
            }
            for y in 0..<selected.height {
                let start = y * selected.width * 4
                let left = start + Int(rect.minX.rounded(.down)) * 4
                let right = start + Int(rect.maxX.rounded(.up)) * 4
                let end = start + selected.width * 4
                XCTAssertEqual(actual[start..<left], original[start..<left], sample.rule)
                XCTAssertEqual(actual[right..<end], original[right..<end], sample.rule)
            }
            if let metal {
                let actual = try metal.render(painted)
                XCTAssertEqual(
                    pixel(actual, x: Int(rect.midX), y: Int(rect.minY.rounded(.up)) + 1),
                    sample.background
                )
                XCTAssertEqual(
                    pixel(actual, x: Int(rect.maxX.rounded(.up)) + 4, y: Int(rect.minY)),
                    [255, 255, 255, 255]
                )
            }
        }
    }

    func testSelectionOfASpacePaintsWithinItsInlineOpacityAndBelowPositionedContent() throws {
        let layout = LayoutEngine(
            HTMLParser.parse("<p><span class=gone>XX</span><span class=soft>H H</span>J</p><div></div>"),
            css: """
                body,p { margin: 0; font: 20px/40px Menlo }
                p { width: 65px; white-space: nowrap; overflow: hidden }
                p::selection { background: red }
                .gone { opacity: 0 }
                .soft { opacity: .5; background: green }
                div { position: absolute; left: 0; top: 0; width: 36px; height: 40px; background: blue }
                """,
            viewport: CGSize(width: 130, height: 55),
            images: [:],
            fonts: [:]
        )
        let selection = try XCTUnwrap(layout.selectAllText())
        let space = try XCTUnwrap(layout.matches(for: " ").first?.rects.first)
        let sampleY = Int(space.minY.rounded(.up)) + 1
        let list = layout.paint(scroll: 0, selection: selection, palette: .fallback).displayList
        let image = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(image, x: 30, y: sampleY), [0, 0, 255, 255])
        XCTAssertEqual(pixel(image, x: Int(space.midX), y: sampleY), [255, 127, 127, 255])
        let last = try XCTUnwrap(layout.matches(for: "J").first?.rects.first)
        XCTAssertEqual(pixel(image, x: Int(last.midX), y: sampleY), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 69, y: sampleY), [255, 255, 255, 255])
        try requireMetal()
        let gpu = try MetalRenderer().render(list)
        for x in [30, Int(space.midX), Int(last.midX), 69] {
            XCTAssertEqual(pixel(gpu, x: x, y: sampleY), pixel(image, x: x, y: sampleY))
        }
    }

    func testSelectionFollowsVerticallyAlignedCellText() throws {
        let layout = LayoutEngine(
            HTMLParser.parse("<!doctype html><table><tr><td>H</td><td><div></div></td></tr></table>"),
            css: """
                body { margin: 0; font: 20px/40px Menlo }
                td { padding: 0; vertical-align: bottom }
                div { height: 80px }
                td::selection { background: lime }
                """,
            viewport: CGSize(width: 100, height: 110),
            images: [:],
            fonts: [:]
        )
        let all = try XCTUnwrap(layout.selectAllText())
        let list = layout.paint(scroll: 0, selection: all, palette: .fallback).displayList
        let image = try SoftwareRenderer.render(list)
        let aligned = pixel(image, x: 8, y: 52)
        XCTAssertGreaterThan(aligned[1], max(aligned[0], aligned[2]))
        XCTAssertEqual(pixel(image, x: 8, y: 16), [255, 255, 255, 255])
    }

    func testNativeCheckboxCornersKeepTheirSizeWhenTheControlGrows() throws {
        let list = LayoutEngine.render(
            HTMLParser.parse("<input type=checkbox><input type=checkbox>"),
            css: """
                body { margin:0; background:black }
                input { margin:0; vertical-align:top; width:16px; height:16px }
                input + input { width:32px; height:32px }
                """,
            viewport: CGSize(width: 48, height: 32)
        ).displayList
        for image in [try SoftwareRenderer.render(list), try MetalRenderer().render(list)] {
            let bytes = rgbaBytes(image)
            func corner(at x: Int) -> [UInt8] {
                (0..<5).flatMap { y in
                    let start = (y * image.width + x) * 4
                    return bytes[start..<(start + 5 * 4)]
                }
            }
            XCTAssertEqual(corner(at: 0), corner(at: 16))
            XCTAssertEqual(pixel(image, x: 8, y: 8), [255, 255, 255, 255])
        }
    }

    func testNativeRadioHairlineJoinsAtThePixelCenter() throws {
        let metal = try MetalRenderer()
        for side in [15, 21] {
            let list = LayoutEngine.render(
                HTMLParser.parse("<div></div><input type=radio><input type=radio>"),
                css: """
                    body { margin:0; background:white }
                    div { position:absolute; inset:0; background:cyan }
                    input { position:relative; margin:0; vertical-align:top; width:\(side)px; height:\(side)px }
                    """,
                viewport: CGSize(width: 2 * side, height: side)
            ).displayList
            // On an odd diameter the two arcs each cover half the top pixel.
            // Source-over leaves a quarter of the white field visible.
            let expected = (3 * 118 + 255) / 4
            for image in [try SoftwareRenderer.render(list), try metal.render(list)] {
                let top = pixel(image, x: side / 2, y: 0)
                XCTAssertEqual(Int(top[1]), expected, accuracy: 2)
                // A sibling behind the control must still show through the
                // inset field, even when the parent has a solid background.
                XCTAssertLessThan(top[0], top[1])
                XCTAssertEqual(pixel(image, x: 0, y: 0), [0, 255, 255, 255])
                XCTAssertEqual(pixel(image, x: side + side / 2, y: 0), top)
            }
        }
    }

    func testLiveCheckableStateAndAuthorAppearance() throws {
        let document = HTMLParser.parse(
            """
            <input type=radio checked><input type=radio><input type=radio checked style='appearance:none'>\
            <input type=checkbox><input type=checkbox>
            """
        )
        let inputs = document.descendants.filter { $0.tag == "input" }
        inputs[0].inputChecked = false
        inputs[1].inputChecked = true
        inputs[3].inputChecked = true
        inputs[4].inputIndeterminate = true
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin:0; background:lime }
                input { margin:0; width:20px; height:20px; vertical-align:top; accent-color:red }
                """,
            viewport: CGSize(width: 100, height: 20)
        ).displayList
        let image = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(image, x: 0, y: 0), [0, 255, 0, 255])
        XCTAssertEqual(pixel(image, x: 10, y: 10), [255, 255, 255, 255])
        XCTAssertEqual(pixel(image, x: 30, y: 10), [255, 0, 0, 255])
        // Blue isolates the white backing against red ink and lime. Two
        // coincident edges can leak up to 25% white at half coverage.
        for scale: CGFloat in [1, 2] {
            let raster = try SoftwareRenderer.render(list, scale: scale)
            let edge = (20 * Int(scale)..<40 * Int(scale)).map { pixel(raster, x: $0, y: 0)[2] }
            XCTAssertLessThan(try XCTUnwrap(edge.max()), 255 / 5)
        }
        XCTAssertEqual(pixel(image, x: 50, y: 10), [0, 255, 0, 255])
        XCTAssertEqual(pixel(image, x: 70, y: 3), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 90, y: 3), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 90, y: 10), [255, 255, 255, 255])
    }

    func testPositionedDescendantPaintAndHitsUseTheEnclosingStackingContext() throws {
        for (ancestor, position, sibling, onTop) in [
            ("", "fixed", "", true),
            ("overflow:hidden", "fixed", "", true),
            ("float:left", "fixed", "", true),
            ("clip-path:inset(0)", "fixed", "", false),
            ("", "fixed", "position:relative", false),
            ("position:relative", "fixed;z-index:2", "position:relative;z-index:1", true),
            ("position:relative;z-index:0", "fixed;z-index:2", "position:relative;z-index:1", false),
            ("opacity:0.5", "fixed;z-index:2", "position:relative;z-index:1", false),
            ("", "absolute", "", true),
            ("position:relative;overflow:hidden", "absolute", "", false),
            ("", "absolute;z-index:-1", "", false),
            ("position:relative", "absolute;z-index:2", "position:relative;z-index:1", true),
            ("position:relative;z-index:0", "absolute;z-index:2", "position:relative;z-index:1", false),
        ] {
            let document = HTMLParser.parse("<section><div><a href='/a'></a></div></section><aside></aside>")
            let target = try XCTUnwrap(document.descendants.first { $0.tag == (onTop ? "a" : "aside") })
            let engine = LayoutEngine(
                document,
                css: """
                    body { margin:0 }
                    section { \(ancestor) }
                    a { display:block; position:\(position); left:2px; top:3px; width:8px; height:6px;
                        background:lime }
                    aside { height:80px; background:red; \(sibling) }
                    """,
                viewport: CGSize(width: 16, height: 16),
                images: [:],
                fonts: [:]
            )
            for scroll in position.hasPrefix("fixed") ? [0.0, 40.0] : [0.0] {
                let result = engine.paint(scroll: scroll)
                let image = try SoftwareRenderer.render(result.displayList)
                let hit = result.hitRegions.last { $0.contains(CGPoint(x: 5, y: 6)) }
                let scenario =
                    "ancestor=\(ancestor), position=\(position), sibling=\(sibling), scroll=\(scroll)"
                XCTAssertEqual(
                    pixel(image, x: 5, y: 6),
                    onTop ? [0, 255, 0, 255] : [255, 0, 0, 255],
                    scenario
                )
                XCTAssertEqual(hit?.nodeID, ObjectIdentifier(target), scenario)
            }
        }
    }

    func testInsetClipsPositionedDescendantsAndRestoresTheSibling() throws {
        let list = LayoutEngine.render(
            HTMLParser.parse("<section><div></div></section><aside></aside><footer></footer>"),
            css: """
                body { margin:0 }
                section {
                    position:relative; left:4px; width:20px; height:16px; padding:2px; border:2px solid red;
                    background:blue; clip-path:content-box inset(0 25% 0 -2px);
                }
                section div { position:absolute; left:-7px; top:6px; width:35px; height:8px; background:lime }
                aside { position:absolute; left:34px; top:0; width:20px; height:16px;
                        background:blue; clip-path:inset(0 80% 0 70%) }
                footer { position:absolute; left:56px; top:0; width:5px; height:16px; background:red }
                """,
            viewport: CGSize(width: 64, height: 26)
        ).displayList
        let image = try SoftwareRenderer.render(list)
        let white: [UInt8] = [255, 255, 255, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let lime: [UInt8] = [0, 255, 0, 255]
        let red: [UInt8] = [255, 0, 0, 255]
        XCTAssertEqual(
            [5, 6, 9, 22, 23, 38, 58].map { pixel(image, x: $0, y: 12) },
            [white, lime, lime, lime, white, white, red]
        )
        XCTAssertEqual(pixel(image, x: 9, y: 5), blue)
        XCTAssertEqual(pixel(image, x: 9, y: 2), white)
        try requireMetal()
        XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(image))
    }

    func testTiledImagesRetainPhaseAndPixelOrder() throws {
        let tile = try rgbaImage(
            width: 2,
            height: 2,
            pixels: [
                255, 0, 0, 255, 0, 255, 0, 255,
                0, 0, 255, 255, 0, 0, 0, 255,
            ]
        )
        let list = DisplayList(
            size: CGSize(width: 8, height: 8),
            commands: [
                .tile(
                    tile,
                    CGRect(x: 1, y: 1, width: 6, height: 6),
                    pattern: TilePattern(size: CGSize(width: 2, height: 2))
                )
            ]
        )
        let image = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(image, x: 1, y: 1), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 6, y: 5), [0, 255, 0, 255])
        XCTAssertEqual(pixel(image, x: 5, y: 6), [0, 0, 255, 255])
        try requireMetal()
        XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(image))
    }

    func testInlineSVGUsesCSSPixelsBeforeBackingScaleAndRounding() throws {
        let layout = LayoutEngine(
            HTMLParser.parse(
                """
                <svg viewBox="0 0 7 4"><path d="M0 0H4V4H0Z"/></svg>
                <svg><rect width="7" height="7"/></svg>
                """
            ),
            css: "body { margin:0 } svg { display:block; width:25%; height:7px }",
            viewport: CGSize(width: 49, height: 14),
            images: [:],
            fonts: [:]
        )
        for scale in [1, 2] {
            // At 12.25 × 7 CSS pixels the viewBox fits exactly. Both shapes
            // cover the same seven CSS pixels from the left edge.
            layout.resize(to: CGSize(width: 49, height: 14), scale: Double(scale))
            let list = layout.paint(scroll: 0).displayList
            let software = try SoftwareRenderer.render(list, scale: Double(scale))
            for y in [3, 10] {
                XCTAssertEqual(pixel(software, x: 0, y: y * scale), [0, 0, 0, 255])
                XCTAssertEqual(pixel(software, x: 7 * scale - 1, y: y * scale), [0, 0, 0, 255])
                XCTAssertEqual(pixel(software, x: 7 * scale, y: y * scale), [255, 255, 255, 255])
            }
            // At 1× the wider viewport still needs 13 backing pixels, but
            // centering the viewBox moves the path right by a quarter pixel.
            layout.resize(to: CGSize(width: 51, height: 14))
            let wider = try SoftwareRenderer.render(layout.paint(scroll: 0).displayList, scale: Double(scale))
            XCTAssertGreaterThan(pixel(wider, x: 0, y: 3 * scale)[0], 0)
            XCTAssertEqual(pixel(wider, x: 0, y: 10 * scale), [0, 0, 0, 255])
            if MTLCreateSystemDefaultDevice() != nil {
                let metal = try MetalRenderer().render(list, scale: Double(scale))
                XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
            }
        }
    }

    func testInlineSVGPaintVariablesFollowTheCascade() throws {
        let document = HTMLParser.parse(
            """
            <svg width="32" height="8" fill="var(--base)">
              <g style="--edge: lime" stroke-width="2">
                <rect x="1" y="1" width="6" height="6" fill="var(--ink)" stroke="var(--missing, var(--edge))"/>
                <rect x="9" y="1" width="6" height="6" fill="var(--missing)"/>
                <rect x="17" y="1" width="6" height="6" fill="var(--ink)" stroke="var(--ink)" style="stroke:blue"/>
              </g>
              <linearGradient id="g"><stop stop-color="lime"/></linearGradient>
              <path d="M25 1h6v6h-6z" fill="url(#g)"/>
            </svg>
            """
        )
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0; --base:blue; --ink:red }
                svg { display:block }
                svg:hover g { --ink:blue }
                rect:last-child { fill:var(--edge) }
                """,
            viewport: CGSize(width: 32, height: 8),
            images: [:],
            fonts: [:]
        )

        let list = engine.paint(scroll: 0).displayList
        let software = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(software, x: 4, y: 4), [255, 0, 0, 255])
        XCTAssertEqual(pixel(software, x: 1, y: 4), [0, 255, 0, 255])
        XCTAssertEqual(pixel(software, x: 12, y: 4), [0, 0, 255, 255])
        XCTAssertEqual(pixel(software, x: 20, y: 4), [0, 255, 0, 255])
        XCTAssertEqual(pixel(software, x: 17, y: 4), [0, 0, 255, 255])
        XCTAssertEqual(pixel(software, x: 28, y: 4), [0, 255, 0, 255])

        let svg = try XCTUnwrap(document.descendants.first { $0.tag == "svg" })
        svg.userActionState.insert(.hover)
        XCTAssertTrue(engine.updateUserActions(.hover))
        let updated = try SoftwareRenderer.render(engine.paint(scroll: 0).displayList)
        XCTAssertEqual(pixel(updated, x: 4, y: 4), [0, 0, 255, 255])
        try requireMetal()
        XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(software))
    }

    func testInlineSVGRootOpacityIsCompositedOnce() throws {
        let list = LayoutEngine.render(
            HTMLParser.parse(
                """
                <svg id='css' viewBox='0 0 2 2'><rect width='2' height='2' fill='red'/></svg>
                <svg opacity='.5' viewBox='0 0 2 2'><rect width='2' height='2' fill='red'/></svg>
                <svg id='override' opacity='.7' viewBox='0 0 2 2'><rect width='2' height='2' fill='red'/></svg>
                """
            ),
            css: """
                body { margin:0; background:white }
                svg { display:block; width:2px; height:2px }
                #css, #override { opacity:.5 }
                """,
            viewport: CGSize(width: 2, height: 6)
        ).displayList

        let software = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(software, x: 1, y: 1), [255, 127, 127, 255])
        XCTAssertEqual(pixel(software, x: 1, y: 3), [255, 127, 127, 255])
        XCTAssertEqual(pixel(software, x: 1, y: 5), [255, 127, 127, 255])
        try requireMetal()
        XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(software))
    }

    func testRepeatingRadialAndLinearGradients() throws {
        let stops = [
            (0.0, color(1, 0, 0)), (1.0, color(1, 0, 0)), (1.0, color(0, 0, 1)), (2.0, color(0, 0, 1)),
        ]
        let radial = try XCTUnwrap(Gradient(origin: SIMD2(0.5, 0.5), repeating: true, stops: stops))
        let linear = try XCTUnwrap(
            Gradient(origin: .zero, direction: SIMD2(1, 0), repeating: false, stops: stops)
        )
        let list = DisplayList(
            size: CGSize(width: 8, height: 6),
            commands: [
                .gradient(radial, CGRect(x: 0, y: 0, width: 8, height: 3)),
                .gradient(linear, CGRect(x: 0, y: 3, width: 8, height: 3)),
            ]
        )
        let image = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(image, x: 2, y: 0), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 3, y: 0), [0, 0, 255, 255])
        XCTAssertEqual(pixel(image, x: 2, y: 3), [0, 0, 255, 255])
        try requireMetal()
        XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(image))
    }

    func testBackgroundAttachmentLocalAndFixedInsideTransformInBothRenderers() throws {
        // 1. background-attachment: local shifts with element scrollTop, while scroll stays fixed.
        let scrollDoc = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="local"><div class="tall"></div></div>
              <div id="scroll"><div class="tall"></div></div>
            </body>
            """
        )
        let localNode = try XCTUnwrap(scrollDoc.descendants.first { $0["id"] == "local" })
        let scrollNode = try XCTUnwrap(scrollDoc.descendants.first { $0["id"] == "scroll" })
        let scrollEngine = LayoutEngine(
            scrollDoc,
            css: """
                body { margin: 0; background: white; }
                #local, #scroll {
                  width: 40px; height: 20px; overflow: auto;
                  background-image: linear-gradient(to bottom, rgb(255, 0, 0) 0px, rgb(255, 0, 0) 20px, rgb(0, 0, 255) 20px, rgb(0, 0, 255) 40px);
                  background-size: 40px 40px;
                }
                #local { background-attachment: local; }
                #scroll { background-attachment: scroll; }
                .tall { height: 60px; }
                """,
            viewport: CGSize(width: 40, height: 40),
            images: [:],
            fonts: [:]
        )
        // Set scrollTop without revealing the overlay thumbs over the gradients.
        let clients = scrollEngine.clientBoxes(scroll: 0)
        for node in [localNode, scrollNode] {
            let client = try XCTUnwrap(clients[ObjectIdentifier(node)])
            XCTAssertTrue(scrollEngine.scroll(client, to: CGPoint(x: 0, y: 20)))
        }
        let scrollList = scrollEngine.paint(scroll: 0).displayList
        let scrollSW = try SoftwareRenderer.render(scrollList)
        // #local scrolled down 20px shows blue; #scroll stays on red.
        XCTAssertEqual(pixel(scrollSW, x: 10, y: 5), [0, 0, 255, 255])
        XCTAssertEqual(pixel(scrollSW, x: 10, y: 25), [255, 0, 0, 255])
        try requireMetal()
        let scrollMetal = try MetalRenderer().render(scrollList)
        XCTAssertEqual(rgbaBytes(scrollMetal), rgbaBytes(scrollSW))

        // A wheel input reveals the thumb only on the scroller that moved.
        XCTAssertEqual(
            scrollEngine.scroll(at: ObjectIdentifier(scrollNode), by: CGVector(dx: 0, dy: 1)),
            .zero
        )
        let active = scrollEngine.paint(scroll: 0).displayList
        XCTAssertEqual(pixel(scrollSW, x: 35, y: 30), [255, 0, 0, 255])
        for image in [try SoftwareRenderer.render(active), try MetalRenderer().render(active)] {
            XCTAssertEqual(pixel(image, x: 35, y: 10), [0, 0, 255, 255])
            // The center is 40% opaque black over red.
            XCTAssertEqual(pixel(image, x: 35, y: 30), [153, 0, 0, 255])
        }

        // 2. background-attachment: fixed inside a transformed ancestor anchors to its padding box.
        let fixedDoc = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="host"><div id="inner"></div></div>
            </body>
            """
        )
        let fixedList = LayoutEngine.render(
            fixedDoc,
            css: """
                body { margin: 0; background: white; }
                #host { margin: 20px 0 0 30px; padding: 10px; transform: translateX(0); }
                #inner {
                  width: 40px; height: 20px;
                  background-image: linear-gradient(to right, rgb(255, 0, 0) 0px, rgb(255, 0, 0) 20px, rgb(0, 0, 255) 20px, rgb(0, 0, 255) 40px);
                  background-size: 40px 20px;
                  background-repeat: no-repeat;
                  background-attachment: fixed;
                }
                """,
            viewport: CGSize(width: 100, height: 80)
        ).displayList
        let fixedSW = try SoftwareRenderer.render(fixedList)
        // #host padding box starts at x=30, so #inner (x=40..80) spans red [30..50) and blue [50..70):
        // x=45 is red, x=55 is blue (viewport-anchored would have painted empty white at x=45).
        XCTAssertEqual(pixel(fixedSW, x: 45, y: 35), [255, 0, 0, 255])
        XCTAssertEqual(pixel(fixedSW, x: 55, y: 35), [0, 0, 255, 255])
        let fixedMetal = try MetalRenderer().render(fixedList)
        XCTAssertEqual(rgbaBytes(fixedMetal), rgbaBytes(fixedSW))
    }

    func testFieldsetNotchesTopBorderBehindRenderedLegendInBothRenderers() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <fieldset id="custom"><legend id="leg"></legend><div id="content"></div></fieldset>
              <fieldset id="plain"><div id="pcontent"></div></fieldset>
            </body>
            """
        )
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; background: white; }
                fieldset { margin: 0; }
                #custom { width: 100px; border: 4px solid rgb(255, 0, 0); padding: 8px; background: white; }
                #leg { width: 40px; height: 16px; padding: 0; background: transparent; }
                #content { height: 20px; }
                #plain { width: 100px; border: 4px solid rgb(0, 0, 255); padding: 8px; background: white; }
                #pcontent { height: 10px; }
                """,
            viewport: CGSize(width: 140, height: 120)
        ).displayList
        let software = try SoftwareRenderer.render(list)

        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let white: [UInt8] = [255, 255, 255, 255]

        func check(_ image: CGImage) {
            // Legend height is 16px over a 4px border, so painted top border sits at y = 6..9.
            XCTAssertEqual(pixel(image, x: 4, y: 2), white)
            XCTAssertEqual(pixel(image, x: 4, y: 7), red)
            XCTAssertEqual(pixel(image, x: 80, y: 7), red)
            // Top border is notched behind the legend (x = 12..51).
            XCTAssertEqual(pixel(image, x: 30, y: 7), white)
            // Left border stays continuous along the shifted border box.
            XCTAssertEqual(pixel(image, x: 2, y: 20), red)
            // Custom fieldset total height is 56px, so plain fieldset top border sits at y = 56..59.
            XCTAssertEqual(pixel(image, x: 30, y: 57), blue)
        }

        check(software)
        try requireMetal()
        let metal = try MetalRenderer().render(list)
        check(metal)
        XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
    }

    func testWrappedInlineOutlineJoinsWithoutInteriorSeamInBothRenderers() throws {
        let document = HTMLParser.parse(
            "<!doctype html><body><span>aaaa<br>aaaa<br>aa</span></body>"
        )
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 10px; background: white; font: 16px/16px monospace; }
                span { color: transparent; outline: 2px solid rgb(255, 0, 0); outline-offset: 0; }
                """,
            viewport: CGSize(width: 120, height: 80)
        ).displayList
        let software = try SoftwareRenderer.render(list)
        let red: [UInt8] = [255, 0, 0, 255]
        let white: [UInt8] = [255, 255, 255, 255]

        func check(_ image: CGImage) {
            // Outer top border (just above line 1) and outer bottom border (just below line 3) are red.
            XCTAssertEqual(pixel(image, x: 20, y: 9), red)
            XCTAssertEqual(pixel(image, x: 20, y: 58), red)
            // Interior seam between abutting lines 1 and 2 (x = 20, y = 26) must be white (no red stroke).
            XCTAssertEqual(pixel(image, x: 20, y: 26), white)
            // Outer right edge of line 1 and left edge of line 2 are red.
            XCTAssertEqual(pixel(image, x: 9, y: 32), red)
        }

        check(software)
        try requireMetal()
        let metal = try MetalRenderer().render(list)
        check(metal)
        XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
    }

    func testGradientColorInterpolationSpacesMatchInBothRenderers() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="short"></div>
              <div id="long"></div>
              <div id="oklch"></div>
              <div id="p3"></div>
              <div id="modern"></div>
              <div id="fade"></div>
            </body>
            """
        )
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; background: white; }
                div { width: 41px; height: 4px; }
                #short { background-image: linear-gradient(to right in hsl shorter hue, red, blue); }
                #long { background-image: linear-gradient(in hsl longer hue to right, red, blue); }
                #oklch { background-image: linear-gradient(in oklch to right, red, blue); }
                #p3 { background-image: radial-gradient(in display-p3, red, blue); }
                #modern { background-image: linear-gradient(to right, oklch(0.627955 0.257683 29.233885), oklch(0.452014 0.313214 264.052021)); }
                #fade { background-image: linear-gradient(to right in oklch, transparent, red); }
                """,
            viewport: CGSize(width: 41, height: 24)
        ).displayList
        let software = try SoftwareRenderer.render(list)

        func check(_ image: CGImage) {
            // Shorter hue 0->240 passes through magenta (r & b high, g low).
            let shortMid = pixel(image, x: 20, y: 1)
            XCTAssertGreaterThan(shortMid[0], 220)
            XCTAssertLessThan(shortMid[1], 30)
            XCTAssertGreaterThan(shortMid[2], 220)

            // Longer hue 0->240 passes through green (g high, r & b low).
            let longMid = pixel(image, x: 20, y: 5)
            XCTAssertLessThan(longMid[0], 30)
            XCTAssertGreaterThan(longMid[1], 220)
            XCTAssertLessThan(longMid[2], 30)

            // Explicit `in oklch` and default non-legacy `oklab` both produce smooth non-black midpoints.
            let oklchMid = pixel(image, x: 20, y: 9)
            XCTAssertGreaterThan(Int(oklchMid[0]) + Int(oklchMid[1]) + Int(oklchMid[2]), 180)
            let modernMid = pixel(image, x: 20, y: 17)
            XCTAssertGreaterThan(modernMid[0], 100)
            XCTAssertGreaterThan(modernMid[2], 100)

            // Radial display-p3 paints red center transitioning smoothly toward blue edge.
            let p3Center = pixel(image, x: 20, y: 13)
            let p3Edge = pixel(image, x: 0, y: 13)
            XCTAssertGreaterThan(p3Center[0], p3Center[2])
            XCTAssertGreaterThan(p3Edge[2], p3Edge[0])

            // Transparent -> red in oklch produces clean tinted white-over-red blend with zero black fringe.
            let fadeMid = pixel(image, x: 20, y: 21)
            XCTAssertGreaterThan(fadeMid[0], 230)
            XCTAssertGreaterThan(fadeMid[1], 80)
        }

        check(software)
        try requireMetal()
        let metal = try MetalRenderer().render(list)
        check(metal)
        let softwareBytes = rgbaBytes(software)
        let metalBytes = rgbaBytes(metal)
        XCTAssertEqual(metalBytes.count, softwareBytes.count)
        let maxDiff = zip(metalBytes, softwareBytes).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(maxDiff, 1)
    }

    func testLegacyWebKitGradientsPaintWithLegacyDirectionsInBothRenderers() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="angle"></div>
              <div id="side"></div>
              <div id="rep"></div>
              <div id="rad"></div>
              <div id="oldlin"></div>
              <div id="oldrad"></div>
            </body>
            """
        )
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; background: white; }
                div { width: 40px; height: 8px; }
                #angle { background-image: -webkit-linear-gradient(0deg, red, blue); }
                #side { background-image: -webkit-linear-gradient(top, red, blue); }
                #rep { background-image: -webkit-repeating-linear-gradient(left, red 0px, red 10px, blue 10px, blue 20px); }
                #rad { background-image: -webkit-radial-gradient(10px 4px, circle contain, red, blue); }
                #oldlin { background-image: -webkit-gradient(linear, 0 0, 40 0, from(red), color-stop(50%, green), to(blue)); }
                #oldrad { background-image: -webkit-gradient(radial, 20 4, 0, 20 4, 20, from(red), to(blue)); }
                """,
            viewport: CGSize(width: 40, height: 48)
        ).displayList
        let software = try SoftwareRenderer.render(list)

        func check(_ image: CGImage) {
            // -webkit-linear-gradient(0deg, red, blue): 0deg = East -> left red, right blue.
            XCTAssertGreaterThan(pixel(image, x: 1, y: 4)[0], 220)
            XCTAssertGreaterThan(pixel(image, x: 38, y: 4)[2], 220)
            // -webkit-linear-gradient(top, red, blue): starts at top -> top red, bottom blue.
            XCTAssertGreaterThan(pixel(image, x: 20, y: 8)[0], 220)
            XCTAssertGreaterThan(pixel(image, x: 20, y: 15)[2], 220)
            // -webkit-repeating-linear-gradient(left, ...): repeats at 20px.
            XCTAssertEqual(pixel(image, x: 5, y: 20), [255, 0, 0, 255])
            XCTAssertEqual(pixel(image, x: 15, y: 20), [0, 0, 255, 255])
            XCTAssertEqual(pixel(image, x: 25, y: 20), [255, 0, 0, 255])
            // -webkit-radial-gradient(10px 4px, circle contain, red, blue): radius 4px -> pixel (10.5, 4.5) is ~0.7px from center (r=210), x=15 is pure blue.
            XCTAssertGreaterThan(pixel(image, x: 10, y: 28)[0], 200)
            XCTAssertEqual(pixel(image, x: 15, y: 28), [0, 0, 255, 255])
            // -webkit-gradient(linear, 0 0, 40 0, from(red), color-stop(50%, green), to(blue)).
            XCTAssertGreaterThan(pixel(image, x: 1, y: 36)[0], 220)
            XCTAssertGreaterThan(pixel(image, x: 20, y: 36)[1], 100)
            XCTAssertGreaterThan(pixel(image, x: 38, y: 36)[2], 220)
            // -webkit-gradient(radial, 20 4, 0, 20 4, 20, from(red), to(blue)).
            XCTAssertGreaterThan(pixel(image, x: 20, y: 44)[0], 220)
            XCTAssertGreaterThan(pixel(image, x: 0, y: 44)[2], 220)
        }

        check(software)
        try requireMetal()
        let metal = try MetalRenderer().render(list)
        check(metal)
        XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
    }

    func testConicAndRepeatingConicGradientsMatchInBothRenderers() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="basic"></div>
              <div id="rotated"></div>
              <div id="shifted"></div>
              <div id="hard"></div>
              <div id="repeat"></div>
              <div id="degen"></div>
              <div id="polar"></div>
              <div id="fade"></div>
            </body>
            """
        )
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; background: white; display: flex; flex-wrap: wrap; width: 164px; }
                div { width: 41px; height: 41px; }
                #basic { background-image: conic-gradient(red 0deg, lime 90deg, blue 180deg, yellow 270deg); }
                #rotated { background-image: conic-gradient(from 90deg, red 0deg, lime 90deg, blue 180deg, yellow 270deg); }
                #shifted { background-image: conic-gradient(at 25% 25%, red 0% 25%, blue 25% 50%, lime 50% 75%, yellow 75% 100%); }
                #hard { background-image: conic-gradient(red 0% 25%, blue 25% 50%, lime 50% 100%); }
                #repeat { background-image: repeating-conic-gradient(red 0deg 45deg, blue 45deg 90deg); }
                #degen { background-image: repeating-conic-gradient(red 45deg, blue 45deg); }
                #polar { background-image: conic-gradient(in hsl longer hue, red, blue); }
                #fade { background-image: conic-gradient(transparent, red); }
                """,
            viewport: CGSize(width: 164, height: 82)
        ).displayList

        func check(_ image: CGImage) {
            func sample(_ col: Int, _ row: Int, _ x: Int, _ y: Int) -> [UInt8] {
                pixel(image, x: col * 41 + x, y: row * 41 + y)
            }
            // #basic: 0deg = north (red), 90deg = east (lime), 180deg = south (blue), 270deg = west (yellow).
            XCTAssertEqual(sample(0, 0, 20, 4), [255, 0, 0, 255])
            XCTAssertEqual(sample(0, 0, 36, 20), [0, 255, 0, 255])
            XCTAssertEqual(sample(0, 0, 20, 36), [0, 0, 255, 255])
            XCTAssertEqual(sample(0, 0, 4, 20), [255, 255, 0, 255])

            // #rotated: from 90deg shifts start clockwise to east.
            XCTAssertEqual(sample(1, 0, 36, 20), [255, 0, 0, 255])
            XCTAssertEqual(sample(1, 0, 20, 36), [0, 255, 0, 255])
            XCTAssertEqual(sample(1, 0, 4, 20), [0, 0, 255, 255])
            XCTAssertEqual(sample(1, 0, 20, 4), [255, 255, 0, 255])

            // #shifted: origin at 25% 25% (~10.25, 10.25).
            XCTAssertEqual(sample(2, 0, 30, 2), [255, 0, 0, 255])
            XCTAssertEqual(sample(2, 0, 30, 30), [0, 0, 255, 255])
            XCTAssertEqual(sample(2, 0, 2, 30), [0, 255, 0, 255])
            XCTAssertEqual(sample(2, 0, 2, 2), [255, 255, 0, 255])

            // #hard: sharp quadrant fills.
            XCTAssertEqual(sample(3, 0, 30, 10), [255, 0, 0, 255])
            XCTAssertEqual(sample(3, 0, 30, 30), [0, 0, 255, 255])
            XCTAssertEqual(sample(3, 0, 10, 30), [0, 255, 0, 255])
            XCTAssertEqual(sample(3, 0, 10, 10), [0, 255, 0, 255])

            // #repeat: 8 alternating 45deg wedges.
            for (x, y, expected): (Int, Int, [UInt8]) in [
                (26, 7, [255, 0, 0, 255]),
                (34, 15, [0, 0, 255, 255]),
                (34, 26, [255, 0, 0, 255]),
                (26, 34, [0, 0, 255, 255]),
                (15, 34, [255, 0, 0, 255]),
                (7, 26, [0, 0, 255, 255]),
                (7, 15, [255, 0, 0, 255]),
                (15, 7, [0, 0, 255, 255]),
            ] {
                XCTAssertEqual(sample(0, 1, x, y), expected, "wedge at (\(x), \(y))")
            }

            // #degen: zero-period repeating conic renders solid average color (purple).
            let degen = sample(1, 1, 10, 10)
            XCTAssertEqual(degen[0], 128, accuracy: 1)
            XCTAssertEqual(degen[1], 0)
            XCTAssertEqual(degen[2], 128, accuracy: 1)
            XCTAssertEqual(degen[3], 255)

            // #polar: `in hsl longer hue` from red to blue passes through green at 180deg (south).
            let polarMid = sample(2, 1, 20, 36)
            XCTAssertLessThan(polarMid[0], 30)
            XCTAssertGreaterThan(polarMid[1], 220)
            XCTAssertLessThan(polarMid[2], 30)

            // #fade: premultiplied alpha interpolation over white at 180deg has no dark fringe.
            let fadeMid = sample(3, 1, 20, 36)
            XCTAssertGreaterThan(fadeMid[0], 240)
            XCTAssertGreaterThan(fadeMid[1], 110)
            XCTAssertGreaterThan(fadeMid[2], 110)
        }

        let software = try SoftwareRenderer.render(list)
        check(software)
        try requireMetal()
        let metal = try MetalRenderer().render(list)
        check(metal)
        let swBytes = rgbaBytes(software)
        let mtBytes = rgbaBytes(metal)
        XCTAssertEqual(mtBytes.count, swBytes.count)
        var maxDiff = 0
        var firstDiff = ""
        for i in stride(from: 0, to: swBytes.count, by: 4) {
            for c in 0..<4 {
                let diff = abs(Int(mtBytes[i + c]) - Int(swBytes[i + c]))
                if diff > maxDiff {
                    maxDiff = diff
                    if diff > 1 {
                        let px = (i / 4) % software.width
                        let py = (i / 4) / software.width
                        firstDiff =
                            "px=(\(px),\(py)) sw=\(Array(swBytes[i..<i+4])) mt=\(Array(mtBytes[i..<i+4]))"
                    }
                }
            }
        }
        XCTAssertLessThanOrEqual(maxDiff, 1, firstDiff)

        // Verify scale invariance (stop angles must not be multiplied by device scale).
        let software2x = try SoftwareRenderer.render(list, scale: 2)
        let metal2x = try MetalRenderer().render(list, scale: 2)
        // #basic at 2x: 0deg=north (red), 90deg=east (lime), 180deg=south (blue), 270deg=west (yellow).
        // Pixel center (40.5, 8.5) is 0.5px left of exact north (41.0), so allow slight stop blending.
        func sample2x(_ col: Int, _ row: Int, _ x: Int, _ y: Int, in image: CGImage) -> [UInt8] {
            pixel(image, x: (col * 41 + x) * 2, y: (row * 41 + y) * 2)
        }
        for image in [software2x, metal2x] {
            let n = sample2x(0, 0, 20, 4, in: image)
            let e = sample2x(0, 0, 36, 20, in: image)
            let s = sample2x(0, 0, 20, 36, in: image)
            let w = sample2x(0, 0, 4, 20, in: image)
            XCTAssertGreaterThan(n[0], 240)
            XCTAssertLessThan(n[2], 10)
            XCTAssertGreaterThan(e[1], 240)
            XCTAssertLessThan(e[0], 10)
            XCTAssertGreaterThan(s[2], 240)
            XCTAssertLessThan(s[1], 10)
            XCTAssertGreaterThan(w[0], 240)
            XCTAssertGreaterThan(w[1], 240)
            // Hard stops and repeating 8-wedge pinwheel stay exact at 2x.
            XCTAssertEqual(sample2x(3, 0, 30, 10, in: image), [255, 0, 0, 255])
            XCTAssertEqual(sample2x(3, 0, 30, 30, in: image), [0, 0, 255, 255])
            XCTAssertEqual(sample2x(0, 1, 26, 7, in: image), [255, 0, 0, 255])
            XCTAssertEqual(sample2x(0, 1, 34, 15, in: image), [0, 0, 255, 255])
            XCTAssertEqual(sample2x(0, 1, 34, 26, in: image), [255, 0, 0, 255])
            XCTAssertEqual(sample2x(0, 1, 26, 34, in: image), [0, 0, 255, 255])
        }
        let sw2Bytes = rgbaBytes(software2x)
        let mt2Bytes = rgbaBytes(metal2x)
        XCTAssertEqual(mt2Bytes.count, sw2Bytes.count)
        let maxDiff2x = zip(mt2Bytes, sw2Bytes).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(maxDiff2x, 1)
    }

    func testPropagatedBackgroundCanPaintBeyondAnEmptyPositioningBox() throws {
        let document = HTMLParser.parse("<body><div></div></body>")
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let image = try rgbaImage(width: 1, height: 1, pixels: red)
        for size in ["auto", "auto 100%"] {
            let list = LayoutEngine.render(
                document,
                css: """
                    body { margin: 0; background: blue url(dot.png) no-repeat 2px 1px;
                           background-size: \(size); }
                    div { position: absolute; height: 10px }
                    """,
                viewport: CGSize(width: 12, height: 8),
                images: ["dot.png": image]
            ).displayList
            let rendered = try SoftwareRenderer.render(list)
            XCTAssertEqual(pixel(rendered, x: 2, y: 1), size == "auto" ? red : blue)
            XCTAssertEqual(pixel(rendered, x: 2, y: 2), blue)
            if MTLCreateSystemDefaultDevice() != nil {
                XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(rendered))
            }
        }
    }

    func testBackgroundTilesUseThePositioningBoxAndPaintOnlyInsideTheClip() throws {
        let redStops = String(repeating: "red 50%, ", count: 144)
        let document = HTMLParser.parse("<!doctype html><body><div></div></body>")
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                div {
                  width: 34px; height: 12px; padding: 3px; border: 2px solid transparent;
                  background-image: linear-gradient(to right, \(redStops)blue 50%);
                  background-size: 25%100%; background-clip: content-box;
                }
                """,
            viewport: CGSize(width: 44, height: 22)
        ).displayList
        for scale in [1.0, 2.0] {
            let image = try SoftwareRenderer.render(list, scale: scale)
            // Tiles start at the padding edge (2) while the clip starts at the content edge (5).
            let row = [4, 5, 7, 12, 32, 39].map { pixel(image, x: $0 * Int(scale), y: 7 * Int(scale)) }
            let white: [UInt8] = [255, 255, 255, 255]
            let red: [UInt8] = [255, 0, 0, 255]
            let blue: [UInt8] = [0, 0, 255, 255]
            XCTAssertEqual(row, [white, red, blue, red, red, white])
            if MTLCreateSystemDefaultDevice() != nil {
                XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list, scale: scale)), rgbaBytes(image))
            }
        }
    }

    func testRoundedBackgroundColorShowsOnlyWhereTheGradientLeavesSpace() throws {
        let document = HTMLParser.parse(
            """
            <div></div><div class=layers></div><div class=fade></div>
            <div class=gap></div><div class=offset></div><div class=inner></div>
            """
        )
        let css = """
            body { margin: 0 }
            div { width: 14px; height: 8px; padding: 2px; border-radius: 4px;
                  background: linear-gradient(black, black), red }
            .layers { opacity: .4; background: linear-gradient(white 50%, transparent 50%),
                      repeating-radial-gradient(black, black 2px), red }
            .fade { background-image: linear-gradient(to right, transparent 50%, black) }
            .gap { background-size: 7px 100%; background-repeat: space no-repeat }
            .offset { background-origin: content-box; background-repeat: no-repeat }
            .inner { background-clip: content-box, border-box }
            """
        func check(_ image: CGImage, scale: Int) {
            // Black over white has equal channels, even at an antialiased edge.
            let bytes = rgbaBytes(image)
            let end = 24 * scale * image.width * 4
            XCTAssertTrue(stride(from: 0, to: end, by: 4).allSatisfy { bytes[$0] == bytes[$0 + 1] })
            func sample(_ x: Int, _ y: Int) -> [UInt8] { pixel(image, x: x * scale, y: y * scale) }
            XCTAssertEqual(sample(9, 6), [0, 0, 0, 255])
            XCTAssertEqual(sample(9, 15), [255, 255, 255, 255])
            XCTAssertEqual(sample(9, 21), [153, 153, 153, 255])
            let red: [UInt8] = [255, 0, 0, 255]
            XCTAssertEqual(sample(3, 30), red, "transparent stop")
            XCTAssertEqual(sample(8, 42), red, "space between tiles")
            XCTAssertEqual(sample(0, 54), red, "outside the positioned tile")
            XCTAssertEqual(sample(0, 66), red, "outside the image clip")
        }
        for scale in [1.0, 2.0] {
            let list = LayoutEngine.render(
                document,
                css: css,
                viewport: CGSize(width: 18, height: 72),
                scale: scale
            ).displayList
            check(try SoftwareRenderer.render(list, scale: scale), scale: Int(scale))
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(list, scale: scale), scale: Int(scale))
            }
        }
    }

    func testTranslatedGradientCoversEachBoundaryOnce() throws {
        let list = LayoutEngine.render(
            HTMLParser.parse("<div></div>"),
            css: """
                body { margin: 0 }
                div { width: 2px; height: 1px; translate: .75px;
                      background: linear-gradient(to right, red 50%, blue 50%) }
                """,
            viewport: CGSize(width: 3, height: 1)
        ).displayList
        // The outer pixels see one quarter red and three quarters blue on white.
        func check(_ image: CGImage) {
            XCTAssertEqual(pixel(image, x: 0, y: 0), [255, 192, 192, 255])
            XCTAssertEqual(pixel(image, x: 1, y: 0), [255, 0, 0, 255])
            XCTAssertEqual(pixel(image, x: 2, y: 0), [64, 64, 255, 255])
        }
        check(try SoftwareRenderer.render(list))
        try requireMetal()
        check(try MetalRenderer().render(list))
    }

    func testRoundRepeatBlendsAcrossAFractionalTileBoundary() throws {
        let document = HTMLParser.parse("<!doctype html><body><div></div></body>")
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                div { width: 5px; height: 1px;
                      background: linear-gradient(to right, red 50%, blue 50%) 0 0 / 3px 100% round no-repeat }
                """,
            viewport: CGSize(width: 5, height: 1)
        ).displayList
        // Two tiles fill five pixels. The middle pixel straddles the red/blue seam.
        let midpoint: [UInt8] = [128, 0, 128, 255]
        XCTAssertEqual(pixel(try SoftwareRenderer.render(list), x: 2, y: 0), midpoint)
        try requireMetal()
        XCTAssertEqual(pixel(try MetalRenderer().render(list), x: 2, y: 0), midpoint)
    }

    func testDefaultRadialGradientIsAnEllipseThroughTheFarthestCorner() throws {
        let document = HTMLParser.parse("<!doctype html><body><div></div></body>")
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0 }
                div { width: 40px; height: 10px; background-image: radial-gradient(red 50%, blue 50%) }
                """,
            viewport: CGSize(width: 40, height: 10)
        ).displayList
        let image = try SoftwareRenderer.render(list)
        // Halfway to the corner gives radii of 10√2 horizontally and 2.5√2 vertically.
        XCTAssertEqual(pixel(image, x: 20, y: 0), [0, 0, 255, 255])
        XCTAssertEqual(pixel(image, x: 31, y: 5), [255, 0, 0, 255])
        try requireMetal()
        XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(image))
    }

    func testMetalSamplesFractionalRoundedGradientCoverage() throws {
        try requireMetal()
        let list = LayoutEngine.render(
            HTMLParser.parse("<div></div>"),
            css: """
                body { margin:0; background:white }
                div {
                  position:absolute; left:10.25px; top:12.5px; width:83.5px; height:53.5px;
                  border-radius:16.25px 10.75px 13.5px 7.25px / 9.5px 15.25px 6.75px 12.5px;
                  background:linear-gradient(37deg, #143b70 0%, #143b70 48%, #219653 48%, #219653 100%);
                }
                """,
            viewport: CGSize(width: 110, height: 80)
        ).displayList
        let image = try MetalRenderer().render(list)
        // A 4 × 4 sample grid covers fourteen subsamples at this curved edge.
        XCTAssertEqual(pixel(image, x: 18, y: 14), [61, 163, 105, 255])
    }

    func testSoftwareRendererUsesTopLeftCSSCoordinates() throws {
        let image = try SoftwareRenderer.render(
            DisplayList(
                size: CGSize(width: 4, height: 4),
                commands: [.fill(CGRect(x: 0, y: 0, width: 2, height: 2), color(1, 0, 0), radius: 0)]
            )
        )

        XCTAssertEqual(pixel(image, x: 0, y: 0), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 0, y: 3), [0, 0, 0, 0])
    }

    func testSoftwareRendererHonorsNestedClipAndRestore() throws {
        let list = DisplayList(
            size: CGSize(width: 8, height: 8),
            commands: [
                .fill(CGRect(x: 0, y: 0, width: 8, height: 8), color(0, 0, 1), radius: 0),
                .clip(CGRect(x: 2, y: 2, width: 2, height: 2), radius: 0),
                .fill(CGRect(x: 0, y: 0, width: 8, height: 8), color(1, 0, 0), radius: 0),
                .restore,
                .fill(CGRect(x: 6, y: 6, width: 2, height: 2), color(0, 1, 0), radius: 0),
            ]
        )
        let image = try SoftwareRenderer.render(list)

        XCTAssertEqual(pixel(image, x: 2, y: 2), [255, 0, 0, 255])
        XCTAssertEqual(pixel(image, x: 0, y: 0), [0, 0, 255, 255])
        XCTAssertEqual(pixel(image, x: 7, y: 7), [0, 255, 0, 255])
    }

    func testChildDisplayListsTranslateGroupsAndClipToTheirViewports() throws {
        let child = DisplayList(
            size: CGSize(width: 5, height: 4),
            commands: [
                .fill(CGRect(x: 0, y: 0, width: 5, height: 4), color(1, 0, 0), radius: 0),
                .clip(CGRect(x: 1, y: 1, width: 3, height: 2), radius: 0),
                .group(
                    bounds: CGRect(x: 0, y: 0, width: 5, height: 4),
                    effects: GroupEffects(opacity: 0.5),
                    commands: [.fill(CGRect(x: 0, y: 0, width: 5, height: 4), color(0, 0, 1), radius: 0)]
                ),
                .restore,
            ]
        )
        let second = DisplayList(
            size: CGSize(width: 2, height: 2),
            commands: [.fill(CGRect(x: 0, y: 0, width: 2, height: 2), color(0, 1, 0), radius: 0)]
        )
        var list = DisplayList(
            size: CGSize(width: 14, height: 8),
            commands: [.fill(CGRect(x: 0, y: 0, width: 14, height: 8), color(1, 1, 1), radius: 0)]
        )
        list.append(child, at: CGPoint(x: 2, y: 2), clippedTo: CGRect(x: 3, y: 3, width: 3, height: 2))
        list.append(second, at: CGPoint(x: 10, y: 0), clippedTo: CGRect(x: 0, y: 0, width: 14, height: 8))

        func check(_ image: CGImage, scale: Int) {
            XCTAssertEqual(pixel(image, x: 3 * scale, y: 3 * scale), [127, 0, 128, 255])
            XCTAssertEqual(pixel(image, x: 2 * scale, y: 3 * scale), [255, 255, 255, 255])
            XCTAssertEqual(pixel(image, x: 6 * scale, y: 3 * scale), [255, 255, 255, 255])
            XCTAssertEqual(pixel(image, x: 10 * scale, y: 0), [0, 255, 0, 255])
        }
        for scale in [1, 2] {
            let software = try SoftwareRenderer.render(list, scale: Double(scale))
            check(software, scale: scale)
            if MTLCreateSystemDefaultDevice() != nil {
                let metal = try MetalRenderer().render(list, scale: Double(scale))
                check(metal, scale: scale)
                XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
            }
        }
    }

    func testOpacityCompositesOverlappingDescendantsAsOneGroup() throws {
        let document = HTMLParser.parse("<div><i></i></div>")
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; background: blue }
                div { width: 4px; height: 2px; background: red; opacity: 50%; box-shadow: 2px 0 black }
                i { display: block; width: 2px; height: 2px; background: lime }
                """,
            viewport: CGSize(width: 6, height: 2)
        ).displayList

        // The child occludes the red background before the group blends with blue.
        func check(_ image: CGImage) {
            XCTAssertEqual(pixel(image, x: 1, y: 1), [0, 128, 127, 255])
            XCTAssertEqual(pixel(image, x: 3, y: 1), [128, 0, 127, 255])
            XCTAssertEqual(pixel(image, x: 5, y: 1), [0, 0, 127, 255])
        }
        check(try SoftwareRenderer.render(list))
        if MTLCreateSystemDefaultDevice() != nil {
            check(try MetalRenderer().render(list))
        }
    }

    func testOpacityGroupsRespectNestedClipsAtBackingScales() throws {
        let group = DrawCommand.group(
            bounds: CGRect(x: 1, y: 1, width: 2, height: 2),
            effects: GroupEffects(opacity: 0.5),
            commands: [
                .fill(CGRect(x: 1, y: 1, width: 2, height: 2), color(1, 0, 0), radius: 0),
                .group(
                    bounds: CGRect(x: 2, y: 2, width: 1, height: 1),
                    effects: GroupEffects(opacity: 0.5),
                    commands: [.fill(CGRect(x: 2, y: 2, width: 1, height: 1), color(0, 1, 0), radius: 0)]
                ),
            ]
        )
        let list = DisplayList(
            size: CGSize(width: 4, height: 4),
            commands: [
                .fill(CGRect(x: 0, y: 0, width: 4, height: 4), color(0, 0, 1), radius: 0),
                .clip(CGRect(x: 1, y: 1, width: 2, height: 2), radius: 0), group, .restore,
            ]
        )
        for scale in [1.0, 2.0] {
            let software = try SoftwareRenderer.render(list, scale: scale)
            let factor = Int(scale)
            XCTAssertEqual(pixel(software, x: 0, y: 0), [0, 0, 255, 255])
            XCTAssertEqual(pixel(software, x: factor, y: factor), [128, 0, 127, 255])
            XCTAssertEqual(pixel(software, x: 2 * factor, y: 2 * factor), [64, 64, 127, 255])
            if MTLCreateSystemDefaultDevice() != nil {
                XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list, scale: scale)), rgbaBytes(software))
            }
        }
    }

    func testSampledOpacityFreezesNestedGroupsAndStopsOffscreen() throws {
        let start = ContinuousClock.now - .seconds(2)
        let end = start + .seconds(1)
        let bounds = CGRect(x: 0, y: 0, width: 2, height: 2)
        var effects = GroupEffects(opacity: 0)
        effects.opacityEffect = { time in
            OpacityFrame(opacity: time < end ? 0.5 : 1, needsFrame: time < end)
        }
        let child = DrawCommand.group(
            bounds: bounds,
            effects: effects,
            commands: [.fill(bounds, [1, 0, 0, 1], radius: 0)]
        )
        var list = DisplayList(size: CGSize(width: 4, height: 2))
        list.append(
            DisplayList(
                size: bounds.size,
                commands: [
                    .group(bounds: bounds, effects: GroupEffects(opacity: 0.5), commands: [child])
                ]
            ),
            at: CGPoint(x: 2, y: 0),
            clippedTo: CGRect(origin: .zero, size: list.size)
        )
        let first = list.sampled(at: start)
        let last = list.sampled(at: end)
        XCTAssertTrue(first.needsFrame)
        XCTAssertFalse(last.needsFrame)
        // Rendering a frozen sample later must preserve that sample's time.
        XCTAssertFalse(first.list.sampled(at: end).needsFrame)
        let metal = try MTLCreateSystemDefaultDevice().map { _ in try MetalRenderer() }
        for (sample, value) in [(first.list, UInt8(64)), (last.list, 128)] {
            let image = try SoftwareRenderer.render(sample)
            XCTAssertEqual(pixel(image, x: 2, y: 0), [value, 0, 0, value])
            if let metal {
                XCTAssertEqual(rgbaBytes(try metal.render(sample)), rgbaBytes(image))
            }
        }
        XCTAssertEqual(pixel(try SoftwareRenderer.render(list), x: 2, y: 0), [128, 0, 0, 128])
        if let metal {
            XCTAssertEqual(pixel(try metal.render(list), x: 2, y: 0), [128, 0, 0, 128])
        }
        list.size.width = 1
        XCTAssertFalse(list.sampled(at: start).needsFrame)
    }

    func testSampledOpacityWaitsForTheFirstVisibleChange() {
        let start = ContinuousClock.now
        let bounds = CGRect(x: 0, y: 0, width: 8, height: 4)
        func delayed(_ delay: Duration, x: Double) -> DrawCommand {
            let box = CGRect(x: x, y: 0, width: 2, height: 2)
            let deadline = start + delay
            var effects = GroupEffects(opacity: 0)
            effects.opacityEffect = { time in
                time < deadline
                    ? OpacityFrame(opacity: 0, needsFrame: false, wake: deadline)
                    : OpacityFrame(opacity: 1, needsFrame: false)
            }
            return .group(bounds: box, effects: effects, commands: [.fill(box, [1, 0, 0, 1], radius: 0)])
        }
        let list = DisplayList(
            size: bounds.size,
            commands: [
                delayed(.seconds(3), x: 2), delayed(.seconds(2), x: 0),
                .clip(bounds.insetBy(dx: 2, dy: 0), radius: 0), delayed(.seconds(1), x: 6), .restore,
            ]
        )
        let waiting = list.sampled(at: start)
        XCTAssertFalse(waiting.needsFrame)
        XCTAssertEqual(waiting.wake, start + .seconds(2))
        let second = list.sampled(at: start + .seconds(2))
        XCTAssertEqual(second.wake, start + .seconds(3))
        XCTAssertEqual(second.opacities, [0, 1])
        XCTAssertNil(list.sampled(at: start + .seconds(3)).wake)
    }

    func testOpacityGroupKeepsItsOriginAtAFractionalBackingScale() throws {
        let origin = 2.0 / 3.0
        let list = DisplayList(
            size: CGSize(width: 4, height: 4),
            commands: [
                .fill(CGRect(x: 0, y: 0, width: 4, height: 4), color(0, 0, 1), radius: 0),
                .group(
                    bounds: CGRect(x: origin, y: origin, width: 2, height: 2),
                    effects: GroupEffects(opacity: 0.5),
                    commands: [
                        .fill(CGRect(x: origin, y: origin, width: 2, height: 2), color(1, 0, 0), radius: 0)
                    ]
                ),
            ]
        )
        let software = try SoftwareRenderer.render(list, scale: 1.5)
        XCTAssertEqual(pixel(software, x: 2, y: 2), [128, 0, 127, 255])
        if MTLCreateSystemDefaultDevice() != nil {
            XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list, scale: 1.5)), rgbaBytes(software))
        }
    }

    func testColorFiltersProcessThePaintedGroupInOrderBeforeOpacity() throws {
        let tile = try rgbaImage(width: 1, height: 1, pixels: [128, 0, 0, 128])
        let list = LayoutEngine.render(
            HTMLParser.parse("<div><img src='sample'></div>"),
            css: """
                body { margin:0; background:black }
                div { margin-left:2px; width:4px; height:2px; background:#204080;
                      filter:brightness(200%) invert(1); opacity:.5 }
                img { display:block; width:2px; height:1px }
                """,
            viewport: CGSize(width: 8, height: 4),
            images: ["sample": tile]
        ).displayList

        for scale in [1, 2] {
            let software = try SoftwareRenderer.render(list, scale: Double(scale))
            XCTAssertEqual(pixel(software, x: scale, y: 0), [0, 0, 0, 255])
            XCTAssertEqual(pixel(software, x: 2 * scale, y: 0), [0, 96, 64, 255])
            XCTAssertEqual(pixel(software, x: 2 * scale, y: scale), [96, 64, 0, 255])
            if MTLCreateSystemDefaultDevice() != nil {
                let metal = try MetalRenderer().render(list, scale: Double(scale))
                XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
            }
        }
    }

    func testFilteredAlphaRoundsAfterBlendingWithTheBackdrop() throws {
        let document = HTMLParser.parse("<div></div>")
        let filtered: [UInt8] = [144, 160, 192, 255]
        let declarations: [(String, [UInt8])] = [
            ("", filtered),
            ("opacity: 1", filtered),
            ("opacity: invalid", filtered),
            ("opacity: -50%", [255, 255, 255, 255]),
        ]
        for (declaration, expected) in declarations {
            let list = LayoutEngine.render(
                document,
                css: """
                    body { margin:0; background:white }
                    div { margin-left:1px; width:2px; height:1px; background:#204080;
                          filter:opacity(50%); \(declaration) }
                    """,
                viewport: CGSize(width: 4, height: 2)
            ).displayList
            let software = try SoftwareRenderer.render(list)
            XCTAssertEqual(pixel(software, x: 1, y: 0), expected, declaration)
            if MTLCreateSystemDefaultDevice() != nil {
                let metal = try MetalRenderer().render(list)
                XCTAssertEqual(pixel(metal, x: 1, y: 0), expected, declaration)
            }
        }
    }

    func testGroupOpacityPreservesSpacedGlyphInk() throws {
        func render(opacity: Double) throws -> [UInt8] {
            let document = HTMLParser.parse("<div>H\u{00a0}H</div>")
            let list = LayoutEngine.render(
                document,
                css: """
                    body { margin: 0; background: white }
                    div { font: 16px/24px Times; word-spacing: 26px; color: black; opacity: \(opacity) }
                    """,
                viewport: CGSize(width: 72, height: 24)
            ).displayList
            return rgbaBytes(try SoftwareRenderer.render(list))
        }
        let solid = try render(opacity: 1)
        let translucent = try render(opacity: 0.5)
        // Every pixel covered by the second glyph should retain half its ink.
        let ink = solid.indices.filter { $0 % 4 == 0 && $0 / 4 % 72 > 36 && solid[$0] < 160 }
        XCTAssertFalse(ink.isEmpty)
        XCTAssertTrue(ink.allSatisfy { abs(2 * Int(translucent[$0]) - Int(solid[$0]) - 255) <= 2 })
    }

    func testInlineEffectsBlendWrappedLinesOnceAndKeepLinks() throws {
        let document = HTMLParser.parse("<a href='#next'><span>HH HH HH</span></a>")
        func layout(_ alpha: Double, filter: String = "none") -> LayoutResult {
            LayoutEngine.render(
                document,
                css: """
                    body { margin:0; background:white; font:20px/10px Helvetica }
                    a { filter:\(filter) }
                    a, span { opacity:\(alpha); color:black; text-decoration:line-through; text-decoration-thickness:6px }
                    """,
                viewport: CGSize(width: 40, height: 40)
            )
        }
        let faded = layout(0.5)
        XCTAssertGreaterThan(faded.links.count, 1)
        XCTAssertEqual(faded.links, layout(1).links)
        let inverted = layout(0.5, filter: "invert(1)")
        XCTAssertEqual(inverted.links, faded.links)
        for (result, expected) in [(faded, UInt8(191)), (inverted, 255)] {
            func check(_ image: CGImage) {
                let pixels = rgbaBytes(image)
                let darkest = stride(from: 0, to: pixels.count, by: 4).map { pixels[$0] }.min()
                XCTAssertEqual(darkest, expected)
            }
            check(try SoftwareRenderer.render(result.displayList))
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(result.displayList))
            }
        }
    }

    func testOpacityGroupHonorsItsInternalClip() throws {
        let document = HTMLParser.parse("<div><i></i></div>")
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; background: blue }
                div { width: 1px; height: 1px; overflow: hidden; opacity: .5 }
                i { display: block; width: 5000px; height: 5000px; background: red }
                """,
            viewport: CGSize(width: 2, height: 2)
        ).displayList
        let software = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(software, x: 0, y: 0), [128, 0, 127, 255])
        XCTAssertEqual(pixel(software, x: 1, y: 1), [0, 0, 255, 255])
        if MTLCreateSystemDefaultDevice() != nil {
            XCTAssertEqual(rgbaBytes(try MetalRenderer().render(list)), rgbaBytes(software))
        }
    }

    func testSoftwareRendererScalesTheBackingStore() throws {
        let image = try SoftwareRenderer.render(
            DisplayList(
                size: CGSize(width: 3, height: 2),
                commands: [.fill(CGRect(x: 0, y: 0, width: 3, height: 2), color(1, 1, 1), radius: 0)]
            ),
            scale: 2
        )

        XCTAssertEqual(image.width, 6)
        XCTAssertEqual(image.height, 4)
        XCTAssertEqual(pixel(image, x: 5, y: 3), [255, 255, 255, 255])
    }

    func testFractionalTextOriginsPreserveGlyphCoverageAcrossFrames() throws {
        let font = CTFontCreateWithName("Helvetica" as CFString, 17, nil)
        let renderer = MTLCreateSystemDefaultDevice() == nil ? nil : try MetalRenderer()
        func sample(
            _ text: String = "Leaf gy",
            x: Double = 8.25,
            y: Double = 19.25,
            ink: Color = SIMD4(1, 0, 0, 1),
            spacing: TextSpacing = .init(letter: 0.25)
        ) -> DisplayList {
            DisplayList(
                size: CGSize(width: 88, height: 32),
                commands: [.text(text, font, ink, origin: CGPoint(x: x, y: y), spacing: spacing)]
            )
        }
        for scale in [1.0, 2.0] {
            func glyph(at phase: Double) throws -> [UInt8] {
                let frame = sample("H", x: 8 + phase / scale)
                return rgbaBytes(try SoftwareRenderer.render(frame, scale: scale))
            }
            XCTAssertTrue(try glyph(at: 0) == glyph(at: 0.0625))
            XCTAssertTrue(try glyph(at: 0.125) == glyph(at: 0.25))
            XCTAssertFalse(try glyph(at: 0) == glyph(at: 0.25))

            let image = try SoftwareRenderer.render(sample(), scale: scale)
            let baseline = (19.25 * scale).rounded() / scale
            let aligned = try SoftwareRenderer.render(sample(y: baseline), scale: scale)
            let shifted = try SoftwareRenderer.render(sample(x: 8, y: baseline), scale: scale)
            XCTAssertTrue(rgbaBytes(image) == rgbaBytes(aligned), "Vertical baselines snap to device pixels")
            XCTAssertFalse(
                rgbaBytes(image) == rgbaBytes(shifted),
                "Horizontal positions retain subpixel precision"
            )
            XCTAssertGreaterThan(
                numberOfOpaquePixels(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)),
                0
            )
            guard let renderer else { continue }
            let frames = [
                sample(), sample(x: 11.25, y: 22.25), sample(x: 8), sample(y: 19.75),
                sample("Wind"), sample(ink: color(0, 0, 1)), sample(spacing: .init(letter: 1)),
                sample(spacing: .init(letter: 0.25, word: 3)),
            ]
            for (index, frame) in frames.enumerated() {
                let gpu = try renderer.render(frame, scale: scale)
                let cpu = try SoftwareRenderer.render(frame, scale: scale)
                XCTAssertTrue(
                    rgbaBytes(gpu) == rgbaBytes(cpu),
                    "Text coverage changed in frame \(index) at scale \(scale)"
                )
            }
        }
    }

    func testSyntheticStylesSlantAndThickenGlyphsInBothRenderers() throws {
        func font(_ change: (inout FontSynthesis) -> Void) -> CTFont {
            var synthesis = FontSynthesis()
            change(&synthesis)
            return attach(synthesis, to: CTFontCreateWithName("Arial" as CFString, 40, nil))
        }
        let renderer = MTLCreateSystemDefaultDevice() == nil ? nil : try MetalRenderer()
        /// The horizontal extent of the ink in one row of pixels.
        func ink(_ text: String, _ font: CTFont, row: Int, alpha: Float = 1) throws -> ClosedRange<Int> {
            let list = DisplayList(
                size: CGSize(width: 80, height: 60),
                commands: [
                    .text(
                        text,
                        font,
                        SIMD4(0, 0, 0, alpha),
                        origin: CGPoint(x: 20, y: 50),
                        spacing: TextSpacing()
                    )
                ]
            )
            let bytes = rgbaBytes(try SoftwareRenderer.render(list))
            if let renderer { XCTAssertTrue(bytes == rgbaBytes(try renderer.render(list)), text) }
            let columns = (0..<80).filter { bytes[(row * 80 + $0) * 4 + 3] > UInt8(100 * alpha) }
            return try XCTUnwrap(columns.first)...XCTUnwrap(columns.last)
        }
        // The stem of this letter is a vertical bar.
        let plain = try ink("l", font { _ in }, row: 30)
        let slanted = font { $0.slant = 0.5 }
        // Ten rows apart, a slant of one half moves the stem by five pixels.
        XCTAssertEqual(try ink("l", slanted, row: 30).lowerBound - ink("l", slanted, row: 40).lowerBound, 5)
        XCTAssertEqual(try ink("l", slanted, row: 30).lowerBound, plain.lowerBound + 10)
        for alpha: Float in [1, 0.6] {
            let bold = try ink("l", font { $0.boldness = 4 }, row: 30, alpha: alpha)
            XCTAssertEqual(bold.lowerBound, plain.lowerBound - 2)
            XCTAssertEqual(bold.upperBound, plain.upperBound + 2)
        }
        // Core Text takes this character from another font.
        let bar = "\u{4E28}"
        let upright = try ink(bar, font { _ in }, row: 35)
        let substituted = font { $0.fallbackSlant = 0.5 }
        XCTAssertEqual(try ink("l", substituted, row: 30), plain)
        XCTAssertGreaterThan(try ink(bar, substituted, row: 35).lowerBound, upright.lowerBound + 5)
    }

    func testOpaqueTextColorsUseTheGlyphMaskOverColoredBackgrounds() throws {
        let font = CTFontCreateWithName("Verdana" as CFString, 17, nil)
        let size = CGSize(width: 48, height: 24)
        let renderer = MTLCreateSystemDefaultDevice() == nil ? nil : try MetalRenderer()
        func text(_ ink: Color) -> DrawCommand {
            .text("Fig", font, ink, origin: CGPoint(x: 3.25, y: 17.5), spacing: .init())
        }
        let clip = DrawCommand.clip(CGRect(x: 5, y: 3, width: 19, height: 16), radius: 0)
        for scale in [1.0, 2.0] {
            let mask = DisplayList(size: size, commands: [clip, text(Color(repeating: 1)), .restore])
            let coverage = rgbaBytes(try SoftwareRenderer.render(mask, scale: scale))
            XCTAssertTrue(coverage.contains { $0 > 0 && $0 < 255 })
            let pairs: [(SIMD4<UInt8>, SIMD4<UInt8>)] = [
                ([175, 211, 73, 255], [21, 38, 55, 255]),
                ([27, 55, 98, 255], [254, 223, 82, 255]),
            ]
            for (ink, background) in pairs {
                let fill = DrawCommand.fill(
                    CGRect(origin: .zero, size: size),
                    Color(background) / 255,
                    radius: 0
                )
                let glyphs = text(Color(ink) / 255)
                // Independently truncate the two contributions of an 8-bit coverage mask.
                let expected = coverage.indices.map { i -> UInt8 in
                    let channel = i % 4
                    let alpha = Int(coverage[i - channel + 3])
                    let source = Int(ink[channel]) * (alpha + 1) / 256
                    let backdrop = Int(background[channel]) * (256 - alpha) / 256
                    return UInt8(source + backdrop)
                }
                let outer = CGRect(x: -26, y: -10.25, width: 98, height: 48)
                for commands: [DrawCommand] in [
                    [fill, clip, glyphs, .restore],
                    [fill, .clip(outer, radius: 24), clip, glyphs, .restore, .restore],
                ] {
                    let list = DisplayList(size: size, commands: commands)
                    XCTAssertTrue(try rgbaBytes(SoftwareRenderer.render(list, scale: scale)) == expected)
                    if let renderer {
                        XCTAssertTrue(try rgbaBytes(renderer.render(list, scale: scale)) == expected)
                    }
                }

                // Accumulate overlapping glyphs on clear pixels. The layer is
                // then composited over the page with a single rounded blend.
                for runs in [[glyphs], [glyphs, glyphs]] {
                    let group = DrawCommand.group(
                        bounds: CGRect(origin: .zero, size: size),
                        effects: GroupEffects(opacity: 1),
                        commands: runs
                    )
                    let isolated = coverage.indices.map { i -> UInt8 in
                        let channel = i % 4
                        let a = Int(coverage[i - channel + 3])
                        func layer(_ value: UInt8) -> Int {
                            let source = Int(value) * (a + 1) / 256
                            return runs.count == 1 ? source : source + source * (256 - a) / 256
                        }
                        return UInt8(
                            layer(ink[channel]) + (Int(background[channel]) * (255 - layer(255)) + 127) / 255
                        )
                    }
                    // The glyphs extend past the rounded clip, but the inner
                    // rectangle cuts off their ink before either corner.
                    let rounded = DrawCommand.clip(CGRect(x: 0, y: 0, width: 24, height: 24), radius: 2)
                    for commands: [DrawCommand] in [
                        [fill, clip, group, .restore],
                        [fill, rounded, clip, group, .restore, .restore],
                    ] {
                        let list = DisplayList(size: size, commands: commands)
                        XCTAssertTrue(try rgbaBytes(SoftwareRenderer.render(list, scale: scale)) == isolated)
                        if let renderer {
                            XCTAssertTrue(try rgbaBytes(renderer.render(list, scale: scale)) == isolated)
                        }
                    }
                }
            }
        }
    }

    func testOnlyScrollableTextWithoutAnOpaqueBackingBlendsSeparately() throws {
        let renderer = MTLCreateSystemDefaultDevice() == nil ? nil : try MetalRenderer()
        func render(_ overflow: String, width: Int = 64, style: String = "", offset: Double = 0) throws
            -> [UInt8]
        {
            let document = HTMLParser.parse("<div><span>Fig</span></div>")
            let layout = LayoutEngine(
                document,
                css: """
                    body { margin:0; background:#152637; color:#afd349; font:17px/24px Verdana }
                    div { width:40px; overflow:\(overflow) }
                    span { display:block; width:\(width)px }
                    \(style)
                    """,
                viewport: CGSize(width: 44, height: 24),
                images: [:],
                fonts: [:],
                scale: 1
            )
            if offset != 0 {
                _ = layout.paint(scroll: 0)
                let box = try XCTUnwrap(document.descendants.first { $0.tag == "div" })
                XCTAssertEqual(
                    layout.scroll(at: ObjectIdentifier(box), by: CGVector(dx: offset, dy: 0)),
                    .zero
                )
            }
            let list = layout.paint(scroll: 0).displayList
            let bytes = rgbaBytes(try SoftwareRenderer.render(list))
            if let renderer { XCTAssertTrue(try rgbaBytes(renderer.render(list)) == bytes) }
            return bytes
        }
        let direct = try render("hidden")
        XCTAssertTrue(try render("auto", width: 40) == direct)
        XCTAssertTrue(try render("auto", style: "span { width:40.375px }") == direct)
        XCTAssertTrue(try render("auto", style: "div { background:#152637 }") == direct)
        XCTAssertTrue(try render("auto", style: "span { background:#152637 }") == direct)
        let isolated = try render("auto")
        XCTAssertFalse(isolated == direct)
        XCTAssertTrue(try render("scroll") == isolated)
        // Rotating around the port center brings the far edge into view.
        // Keep the text at the same distance from that edge in both ports.
        let rotation = "div { transform:rotate(180deg) }"
        let narrow = try render("auto", style: rotation + "span { margin-left:14px }")
        let wide = try render("auto", style: rotation + "div { width:80px } span { margin-left:54px }")
        XCTAssertTrue(wide == narrow)
        let shifted = try render("auto", offset: 7)
        for row in 0..<24 {
            let start = row * 44 * 4
            XCTAssertTrue(
                shifted[start..<(start + 33 * 4)].elementsEqual(isolated[(start + 7 * 4)..<(start + 40 * 4)])
            )
        }
    }

    func testGlyphsRespectRoundedCornersFractionalEdgesAndExclusions() throws {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 36, nil)
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let fill = DrawCommand.fill(rect, color(0, 0, 0), radius: 0)
        let text = DrawCommand.text("H", font, color(1, 1, 1), origin: CGPoint(x: 3, y: 34), spacing: .init())
        let renderer = MTLCreateSystemDefaultDevice() == nil ? nil : try MetalRenderer()
        // Both samples lie inside the left stem. Only the upper one is outside the circle.
        let cases: [(DrawCommand, UInt8, UInt8)] = [
            (.clip(rect, radius: 0), 255, 255),
            (.clip(rect, radius: 50), 0, 255),
            (.clip(rect.offsetBy(dx: 8.5, dy: 0), radius: 0), 128, 128),
            (.clipOut(CGRect(x: 0, y: 0, width: 16, height: 40), radii: .zero), 0, 0),
        ]
        for (clip, top, bottom) in cases {
            let list = DisplayList(
                size: rect.size,
                commands: [fill, clip, .clip(rect, radius: 0), text, .restore, .restore]
            )
            func check(_ image: CGImage) {
                XCTAssertEqual(pixel(image, x: 8, y: 12)[0], top, accuracy: 1)
                XCTAssertEqual(pixel(image, x: 8, y: 30)[0], bottom, accuracy: 1)
            }
            try check(SoftwareRenderer.render(list))
            if let renderer { try check(renderer.render(list)) }
        }
    }

    func testImageRowOrderIsPreservedInSoftwareAndMetal() throws {
        try requireMetal()
        let source = try rgbaImage(
            width: 2,
            height: 2,
            pixels: [
                255, 0, 0, 255, 0, 255, 0, 255,
                0, 0, 255, 255, 255, 255, 255, 255,
            ]
        )
        let list = DisplayList(
            size: CGSize(width: 2, height: 2),
            commands: [
                .image(source, CGRect(x: 0, y: 0, width: 2, height: 2))
            ]
        )
        let software = try SoftwareRenderer.render(list)
        let metal = try MetalRenderer().render(list)

        XCTAssertEqual(pixel(software, x: 0, y: 0), [255, 0, 0, 255])
        XCTAssertEqual(pixel(software, x: 1, y: 0), [0, 255, 0, 255])
        XCTAssertEqual(pixel(software, x: 0, y: 1), [0, 0, 255, 255])
        XCTAssertEqual(pixel(software, x: 1, y: 1), [255, 255, 255, 255])
        XCTAssertEqual(rgbaBytes(metal), rgbaBytes(software))
    }

    func testMetalCompositorMatchesSoftwareForPixelAlignedFill() throws {
        try requireMetal()
        let list = DisplayList(
            size: CGSize(width: 8, height: 8),
            commands: [.fill(CGRect(x: 0, y: 0, width: 4, height: 4), color(1, 0, 0), radius: 0)]
        )

        XCTAssertEqual(
            rgbaBytes(try MetalRenderer().render(list)),
            rgbaBytes(try SoftwareRenderer.render(list))
        )
    }

    func testMetalCompositorHonorsClipStack() throws {
        try requireMetal()
        let box = CGRect(x: 0, y: 0, width: 12, height: 12)
        var list = DisplayList(size: box.size)
        list.commands.append(.clip(box, radius: 6))
        let outer = box.insetBy(dx: -3, dy: -3)
        list.commands += Array(repeating: .clip(outer, radius: 1), count: 72)
        list.commands.append(.clip(CGRect(x: 0, y: 0, width: 8, height: 12), radius: 0))
        list.commands.append(.fill(box, color(0, 1, 0), radius: 0))
        list.commands.append(.restore)
        list.commands.append(.fill(CGRect(x: 9, y: 5, width: 1, height: 1), color(1, 0, 0), radius: 0))
        let image = try MetalRenderer().render(list)

        XCTAssertEqual(pixel(image, x: 5, y: 5), [0, 255, 0, 255])
        XCTAssertEqual(pixel(image, x: 0, y: 0), [0, 0, 0, 0])
        XCTAssertEqual(pixel(image, x: 8, y: 5), [0, 0, 0, 0])
        XCTAssertEqual(pixel(image, x: 9, y: 5), [255, 0, 0, 255])
    }

    func testMetalCompositorAppliesBackingScaleToGeometry() throws {
        try requireMetal()
        let list = DisplayList(
            size: CGSize(width: 3, height: 2),
            commands: [.fill(CGRect(x: 1, y: 0, width: 1, height: 1), color(0, 0, 1), radius: 0)]
        )
        let image = try MetalRenderer().render(list, scale: 2)

        XCTAssertEqual(image.width, 6)
        XCTAssertEqual(image.height, 4)
        XCTAssertEqual(pixel(image, x: 2, y: 0), [0, 0, 255, 255])
        XCTAssertEqual(pixel(image, x: 1, y: 0), [0, 0, 0, 0])
    }

    func testCornerRadiiOnBackgroundsBordersAndClippedContent() throws {
        let source = try rgbaImage(width: 1, height: 1, pixels: [255, 0, 0, 255])
        let document = HTMLParser.parse(
            "<div></div><section><aside></aside></section><img src=tile><footer></footer>"
        )
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                div { width:40px; height:20px; background:red; border-radius:100% 50% 0 0 / 60% 60% 0 0 }
                section { width:40px; height:24px; border:4px solid blue; border-left-color:lime; overflow:hidden;
                          border-top-left-radius:24px 16px }
                aside { height:40px; margin:-4px; background:red }
                img { display:block; width:40px; height:24px; padding:4px; background:blue;
                      border-top-right-radius:24px 16px }
                footer { width:40px; height:24px; border:4px solid blue; border-radius: 0 0 24px 0 / 0 0 16px 0 }
                """,
            viewport: CGSize(width: 48, height: 116),
            images: ["tile": source]
        ).displayList
        func check(_ image: CGImage, scale: Int) {
            let white: [UInt8] = [255, 255, 255, 255]
            let red: [UInt8] = [255, 0, 0, 255]
            let blue: [UInt8] = [0, 0, 255, 255]
            func sample(_ x: Int, _ y: Int) -> [UInt8] { pixel(image, x: x * scale, y: y * scale) }
            // The top radii total 150%, scaling both axes by 2/3.
            XCTAssertEqual(sample(1, 1), white)
            XCTAssertEqual(sample(8, 4), red)
            XCTAssertEqual(sample(39, 0), white)
            XCTAssertEqual(sample(39, 19), red)
            // The inner corner is 20 by 12 after subtracting the border or padding.
            XCTAssertEqual(sample(1, 21), white)
            XCTAssertEqual(sample(8, 25), blue)
            XCTAssertEqual(sample(5, 27), [0, 255, 0, 255])
            XCTAssertEqual(sample(12, 31), red)
            XCTAssertEqual(sample(47, 51), blue)
            XCTAssertEqual(sample(47, 52), white)
            XCTAssertEqual(sample(40, 58), blue)
            XCTAssertEqual(sample(35, 63), red)
            XCTAssertEqual(sample(4, 56), red)
            XCTAssertEqual(sample(47, 115), white)
            XCTAssertEqual(sample(40, 109), blue)
            XCTAssertEqual(sample(1, 114), blue)
        }
        for scale in [1, 2] {
            check(try SoftwareRenderer.render(list, scale: Double(scale)), scale: scale)
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(list, scale: Double(scale)), scale: scale)
            }
        }
    }

    func testSolidBorderJoinsFollowTheInnerCorner() throws {
        let document = HTMLParser.parse("<div></div>")
        let css = """
            body { margin:0 }
            div { width:4px; height:3px; border:4px solid blue;
                  border-left:8px solid #80000080; border-right-color:lime; border-bottom-color:transparent }
            """
        for scale in [1, 2] {
            let list = LayoutEngine.render(
                document,
                css: css,
                viewport: CGSize(width: 16, height: 11),
                scale: Double(scale)
            ).displayList
            func check(_ image: CGImage) {
                XCTAssertEqual(pixel(image, x: 5 * scale, y: 1 * scale), [0, 0, 255, 255])
                XCTAssertEqual(pixel(image, x: 5 * scale, y: 3 * scale), [191, 127, 127, 255])
                XCTAssertEqual(pixel(image, x: 6 * scale, y: 9 * scale), [255, 255, 255, 255])
                // Both right-hand joins cross pixel centers. A half-pixel
                // boundary snaps down the screen, keeping the upper color.
                XCTAssertEqual(pixel(image, x: 14 * scale - 1, y: 2 * scale), [0, 0, 255, 255])
                XCTAssertEqual(pixel(image, x: 14 * scale, y: 9 * scale), [0, 255, 0, 255])
            }
            check(try SoftwareRenderer.render(list, scale: Double(scale)))
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(list, scale: Double(scale)))
            }
        }
    }

    func testMixedBordersKeepDotAndDashGapsAtEachScale() throws {
        let document = HTMLParser.parse("<div></div>")
        let css = """
            body { margin: 0 }
            div { box-sizing: border-box; width: 33px; height: 28px;
                  border-top: .5px dotted black; border-left: 4px dotted red; border-right: 3px dashed blue }
            """
        let white: [UInt8] = [255, 255, 255, 255]
        for scale in [1, 2] {
            let list = LayoutEngine.render(
                document,
                css: css,
                viewport: CGSize(width: 33, height: 28),
                scale: Double(scale)
            ).displayList
            func check(_ image: CGImage) {
                let top = (8 * scale..<24 * scale).map { pixel(image, x: $0, y: 0) }
                XCTAssertTrue(top.contains([0, 0, 0, 255]) && top.contains(white))
                XCTAssertEqual(pixel(image, x: 2 * scale, y: 10 * scale), [255, 0, 0, 255])
                XCTAssertEqual(pixel(image, x: 2 * scale, y: 6 * scale), white)
                XCTAssertNotEqual(pixel(image, x: 0, y: 8 * scale), [255, 0, 0, 255])
                let dashes = (3 * scale..<25 * scale).map { pixel(image, x: 31 * scale, y: $0) }
                XCTAssertTrue(dashes.contains(white))
                XCTAssertTrue(dashes.split { $0 != [0, 0, 255, 255] }.contains { $0.count >= 4 * scale })
            }
            check(try SoftwareRenderer.render(list, scale: Double(scale)))
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(list, scale: Double(scale)))
            }
        }
    }

    func testRoundedDashedAndDottedBordersPaintCornerArcs() throws {
        let document = HTMLParser.parse("<div></div>")
        let white: [UInt8] = [255, 255, 255, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let red: [UInt8] = [255, 0, 0, 255]
        let viewport = CGSize(width: 80, height: 80)

        let dashedCSS = """
            body { margin: 0 }
            div { box-sizing: border-box; width: 80px; height: 80px;
                  border: 4px dashed #0000ff; border-radius: 24px }
            """
        let dottedCSS = """
            body { margin: 0 }
            div { box-sizing: border-box; width: 80px; height: 80px;
                  border: 4px dotted #ff0000; border-radius: 24px }
            """
        let circleCSS = """
            body { margin: 0 }
            div { box-sizing: border-box; width: 64px; height: 64px;
                  border: 4px dotted #ff0000; border-radius: 50% }
            """

        // Sample arc pixels around the top-left corner centerline.
        func cornerSamples(_ image: CGImage, center: CGFloat, radius: CGFloat) -> [[UInt8]] {
            (1...19).map { step in
                let t = (Double(step) / 20.0) * (.pi / 2)
                let x = Int((center - radius * sin(t)).rounded())
                let y = Int((center - radius * cos(t)).rounded())
                return pixel(image, x: x, y: y)
            }
        }

        let dashedList = LayoutEngine.render(document, css: dashedCSS, viewport: viewport, scale: 1)
            .displayList
        let groupCount = dashedList.commands.filter {
            if case .group = $0 { return true }
            return false
        }.count
        XCTAssertGreaterThanOrEqual(groupCount, 4)

        let dottedList = LayoutEngine.render(document, css: dottedCSS, viewport: viewport, scale: 1)
            .displayList
        let dotFillCount = dottedList.commands.filter {
            if case .fill(_, _, let radii) = $0, radii != .zero { return true }
            return false
        }.count
        XCTAssertGreaterThan(dotFillCount, 8)

        let circleList = LayoutEngine.render(
            document,
            css: circleCSS,
            viewport: CGSize(width: 64, height: 64),
            scale: 1
        ).displayList

        for (list, ink, center, radius) in [
            (dashedList, blue, CGFloat(24), CGFloat(22)),
            (dottedList, red, CGFloat(24), CGFloat(22)),
            (circleList, red, CGFloat(32), CGFloat(30)),
        ] {
            func check(_ image: CGImage) {
                let samples = cornerSamples(image, center: center, radius: radius)
                let hasInk = samples.contains { $0[0] == ink[0] && $0[1] == ink[1] && $0[2] == ink[2] }
                let hasGap = samples.contains(white)
                XCTAssertTrue(hasInk, "expected ink along rounded corner arc")
                XCTAssertTrue(hasGap, "expected gaps along rounded corner arc")
                XCTAssertEqual(pixel(image, x: Int(center), y: Int(center)), white)
            }
            check(try SoftwareRenderer.render(list, scale: 1))
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(list, scale: 1))
            }
        }
    }

    func testMetalCompositorRendersAnInsideStroke() throws {
        try requireMetal()
        let list = DisplayList(
            size: CGSize(width: 8, height: 8),
            commands: [
                .stroke(CGRect(x: 1, y: 1, width: 6, height: 6), color(1, 0, 1), width: 2, radius: 0)
            ]
        )
        let image = try MetalRenderer().render(list)

        XCTAssertEqual(pixel(image, x: 1, y: 1), [255, 0, 255, 255])
        XCTAssertEqual(pixel(image, x: 4, y: 4), [0, 0, 0, 0])
    }

    func testShadowSpreadPreservesFullCurvesAndScalesPartialCorners() {
        let box = CGRect(x: 0, y: 0, width: 16, height: 8)
        let ink = color(0, 0, 0)
        let corners = CornerRadii(
            topLeft: CGSize(width: 4, height: 4),
            topRight: CGSize(width: 8, height: 4),
            bottomRight: .zero,
            bottomLeft: .zero
        )
        let shadow = BoxShadow(box, color: ink, radii: corners, spread: 8)
        // At half coverage, a radius of 4 grows by 8 × (1 − 0.5³ × (1 − 0.5³)).
        // The fully elliptical corner grows by the entire spread on both axes.
        XCTAssertEqual(
            shadow.silhouetteRadii,
            CornerRadii(
                topLeft: CGSize(width: 11.125, height: 11.125),
                topRight: CGSize(width: 16, height: 12),
                bottomRight: .zero,
                bottomLeft: .zero
            )
        )
        let square = CGRect(x: 0, y: 0, width: 10, height: 10)
        let circle = BoxShadow(square, color: ink, radii: CornerRadii(5), spread: 15)
        XCTAssertEqual(circle.silhouetteRadii, CornerRadii(20))
        let smaller = BoxShadow(square, color: ink, radii: CornerRadii(5), spread: -2)
        XCTAssertEqual(smaller.silhouetteRadii, CornerRadii(3))
    }

    func testOpaqueRoundedBackgroundMeetsItsSpreadShadowWithoutAGap() throws {
        let document = HTMLParser.parse(
            """
            <div></div><div class=offset></div><div class=faded></div>
            <div class=border></div><div class=padding></div>
            """
        )
        let css = """
            body { margin: 0; background: white }
            div { margin: 8px; width: 16px; height: 12px; border-radius: 5px; box-sizing: border-box;
                  background: black; box-shadow: 0 0 0 3px black }
            .offset { background: red; border-radius: 4px; box-shadow: 5px 0 0 3px red }
            .faded { background: #0009 }
            .border { background-clip: padding-box; border: 2px solid rgb(255 0 0 / 50%) }
            .padding { background-clip: content-box; padding: 2px }
            """
        for scale in [1, 2] {
            let list = LayoutEngine.render(
                document,
                css: css,
                viewport: CGSize(width: 36, height: 108),
                scale: Double(scale)
            ).displayList
            func check(_ image: CGImage) {
                func sample(_ x: Int, _ y: Int) -> [UInt8] { pixel(image, x: x * scale, y: y * scale) }
                // The shadow covers the entire corner, including the background's antialiased arc.
                XCTAssertEqual(sample(9, 9), [0, 0, 0, 255])
                XCTAssertEqual(sample(23, 30), [255, 0, 0, 255])
                XCTAssertEqual(sample(8, 28), [255, 255, 255, 255])
                // The page still shows through translucent and clipped backgrounds.
                XCTAssertEqual(sample(16, 54), [102, 102, 102, 255])
                XCTAssertEqual(sample(8, 74)[0], 255)
                XCTAssertEqual(sample(8, 94), [255, 255, 255, 255])
            }
            check(try SoftwareRenderer.render(list, scale: Double(scale)))
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(list, scale: Double(scale)))
            }
        }
    }

    func testUnblurredShadowUnderOpaqueBoxMatchesAnExpandedFill() throws {
        // Half corner coverage gives an outset radius of 4 + 5 × (1 − 0.2³ × (1 − 0.5³)).
        let size = CGSize(width: 30, height: 22)
        for scale in [1.0, 2.0] {
            func scene(_ shadow: Bool) -> DisplayList {
                let style = shadow ? "box-shadow: 0 0 0 5px black" : ""
                return LayoutEngine.render(
                    HTMLParser.parse(shadow ? "<div></div>" : "<aside></aside><div></div>"),
                    css: """
                        body { margin: 0; background: white }
                        aside { position: absolute; left: 2px; top: 2px; width: 26px; height: 18px;
                                background: black; border-radius: 8.965px }
                        div { position: absolute; left: 7px; top: 7px; width: 16px; height: 8px;
                              background: green; border-radius: 4px; \(style) }
                        """,
                    viewport: size,
                    scale: scale
                ).displayList
            }
            let actual = scene(true)
            let expected = scene(false)
            func check(_ render: (DisplayList) throws -> CGImage) throws {
                let lhs = try rgbaBytes(render(actual))
                let rhs = try rgbaBytes(render(expected))
                XCTAssertTrue(
                    lhs.elementsEqual(rhs),
                    "Expanded shadow differs from its reference fill at \(scale)×"
                )
            }
            try check { try SoftwareRenderer.render($0, scale: scale) }
            if MTLCreateSystemDefaultDevice() != nil {
                let renderer = try MetalRenderer()
                try check { try renderer.render($0, scale: scale) }
            }
        }
    }

    func testShadowsRespectSpreadAndClipToTheOriginalBoxAtEachScale() throws {
        let rect = CGRect(x: 10, y: 10, width: 8, height: 8)
        let list = DisplayList(
            size: CGSize(width: 32, height: 32),
            commands: [
                .fill(
                    CGRect(x: 10, y: 21, width: 2, height: 1),
                    color(64 / 255, 128 / 255, 192 / 255),
                    radius: 0
                ),
                .shadow(
                    BoxShadow(rect, color: color(0, 0, 0, 0.8), blur: 1, offset: CGSize(width: 0, height: 5))
                ),
                .shadow(BoxShadow(rect, color: color(1, 0, 0), spread: 2)),
                .shadow(BoxShadow(rect, color: color(0, 1, 0), spread: 1, inset: true)),
                .shadow(
                    BoxShadow(
                        CGRect(x: 2, y: 4, width: 16, height: 18),
                        color: color(0.2, 0.4, 0.8, 0.4),
                        blur: 2,
                        offset: CGSize(width: 20, height: 0)
                    )
                ),
            ]
        )
        let renderer =
            MTLCreateSystemDefaultDevice()?.supportsFamily(.apple2) == true
            ? try MetalRenderer() : nil
        for scale in [1, 2] {
            let software = try SoftwareRenderer.render(list, scale: Double(scale))
            XCTAssertEqual(pixel(software, x: 14 * scale, y: 7 * scale), [0, 0, 0, 0])
            XCTAssertEqual(pixel(software, x: 14 * scale, y: 8 * scale), [255, 0, 0, 255])
            XCTAssertEqual(pixel(software, x: 14 * scale, y: 10 * scale), [0, 255, 0, 255])
            XCTAssertEqual(pixel(software, x: 14 * scale, y: 14 * scale), [0, 0, 0, 0])
            XCTAssertGreaterThan(pixel(software, x: 14 * scale, y: 21 * scale)[3], 180)
            XCTAssertEqual(pixel(software, x: 11 * scale, y: 21 * scale), [13, 26, 39, 255])
            // At the blurred left edge, the mask scales both the premultiplied ink and its alpha.
            XCTAssertEqual(
                pixel(software, x: 22 * scale, y: 14 * scale),
                scale == 1 ? [13, 28, 56, 69] : [11, 24, 49, 60]
            )
            if let renderer {
                // Expand the clip after a partial paint, then change only the shadow color.
                var clipped = list
                clipped.commands.insert(.clip(rect, radius: 0), at: 0)
                clipped.commands.append(.restore)
                var changed = list
                changed.commands[2] = .shadow(BoxShadow(rect, color: color(0, 0, 1), spread: 2))
                for frame in [clipped, list, changed, list] {
                    let metal = try renderer.render(frame, scale: Double(scale))
                    let reference = try SoftwareRenderer.render(frame, scale: Double(scale))
                    XCTAssertTrue(rgbaBytes(metal) == rgbaBytes(reference))
                }
            }
        }
    }

    func testInvalidScaleIsRejected() {
        XCTAssertThrowsError(
            try SoftwareRenderer.render(DisplayList(size: CGSize(width: 1, height: 1)), scale: 0)
        )
        XCTAssertThrowsError(
            try SoftwareRenderer.render(DisplayList(size: CGSize(width: 1, height: 1)), scale: .infinity)
        )
        XCTAssertThrowsError(
            try SoftwareRenderer.render(
                DisplayList(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 2))
            )
        )
        if MTLCreateSystemDefaultDevice() != nil {
            XCTAssertThrowsError(
                try MetalRenderer().render(DisplayList(size: CGSize(width: 1, height: 1)), scale: .nan)
            )
        }
    }

    func testOffscreenTileEdgesPreserveGroupCoordinates() throws {
        try requireMetal()
        let renderer = try MetalRenderer()
        let edge = RenderLimits.maximumDimension
        for horizontal in [true, false] {
            let size = horizontal ? CGSize(width: edge + 7, height: 3) : CGSize(width: 3, height: edge + 7)
            let stripe = CGRect(
                x: horizontal ? edge - 2 : 0,
                y: horizontal ? 0 : edge - 2,
                width: horizontal ? 5 : 3,
                height: horizontal ? 3 : 5
            )
            let list = DisplayList(
                size: size,
                commands: [
                    .fill(CGRect(origin: .zero, size: size), color(1, 1, 1), radius: 0),
                    .group(
                        bounds: stripe,
                        effects: GroupEffects(opacity: 0.5),
                        commands: [.fill(stripe, color(1, 0, 0), radius: 0)]
                    ),
                ]
            )
            let expected = try SoftwareRenderer.render(list)
            let result = try renderer.render(list)
            XCTAssertTrue(rgbaBytes(result) == rgbaBytes(expected))
        }
    }

    func testAlignedReadbackByteCountDoesNotQuadruple() throws {
        let bytesPerRow = alignedBytesPerRow(for: 100)
        XCTAssertEqual(bytesPerRow, 512)
        XCTAssertEqual(try checkedByteCount(bytesPerRow: bytesPerRow, height: 10), 5_120)
        XCTAssertEqual(try checkedByteCount(width: 100, height: 10), 4_000)
    }

    func testMetalQuantizesEachOpacityGroupBeforeCompositing() throws {
        try requireMetal()
        let pixelBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let list = DisplayList(
            size: pixelBounds.size,
            commands: [
                .fill(pixelBounds, color(0.2, 0.4, 0.7), radius: 0),
                .group(
                    bounds: pixelBounds,
                    effects: GroupEffects(opacity: 0.37),
                    commands: [.fill(pixelBounds, color(0.8, 0.1, 0.3), radius: 0)]
                ),
                .group(
                    bounds: pixelBounds,
                    effects: GroupEffects(opacity: 0.61),
                    commands: [.fill(pixelBounds, color(0.1, 0.9, 0.4), radius: 0)]
                ),
            ]
        )
        let software = try SoftwareRenderer.render(list)
        XCTAssertEqual(pixel(software, x: 0, y: 0), [58, 170, 117, 255])
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let preferred = MetalRenderer.Backdrop.preferred(on: device)
        // Also exercise compositing without attachment reads on hosts that support them.
        for mode in preferred == .copy ? [.copy] : [preferred, .copy] {
            let renderer = try MetalRenderer(device: device, format: .rgba8Unorm, backdrop: mode)
            XCTAssertEqual(rgbaBytes(try renderer.render(list)), rgbaBytes(software))
        }
    }

    func testBatchedMixedGeometryAndOverlappingGlyphsMatchSoftwareAcrossBackdrops() throws {
        try requireMetal()
        let regular = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        let italic = CTFontCreateWithName("Times-Italic" as CFString, 18, nil)
        let size = CGSize(width: 160, height: 140)
        var commands: [DrawCommand] = [
            .fill(CGRect(origin: .zero, size: size), color(0.95, 0.96, 0.98), radius: 0)
        ]
        // Emit >60 mixed fills, strokes, and text runs to exceed the 4 KiB inline batch threshold.
        for row in 0..<18 {
            let y = Double(row * 7 + 4)
            let tint = Float(row % 5) * 0.15 + 0.1
            commands.append(
                .fill(
                    CGRect(x: Double(4 + (row % 4) * 34), y: y, width: 28, height: 5),
                    color(tint, 0.35, 0.75 - tint),
                    radius: 0
                )
            )
            commands.append(
                .stroke(
                    CGRect(x: Double(6 + (row % 4) * 34), y: y + 1, width: 24, height: 4),
                    color(0.15, 0.2, 0.3),
                    width: 1,
                    radius: 0
                )
            )
        }
        // Consecutive non-overlapping runs, fractional scroll positions, shared masks with varied ink,
        // italic overhang, negative letter-spacing (overlapping glyphs), and translucent text.
        commands.append(
            .text(
                "Alpha Beta",
                regular,
                color(0.1, 0.1, 0.1),
                origin: CGPoint(x: 6.25, y: 24.3),
                spacing: .init()
            )
        )
        commands.append(
            .text(
                "Alpha Beta",
                regular,
                color(0.8, 0.1, 0.2),
                origin: CGPoint(x: 6.25, y: 44.6),
                spacing: .init()
            )
        )
        commands.append(
            .text(
                "fifl AV",
                italic,
                color(0.05, 0.3, 0.6),
                origin: CGPoint(x: 8.5, y: 74.2),
                spacing: .init()
            )
        )
        commands.append(
            .text(
                "Tight",
                regular,
                color(0.2, 0.5, 0.1),
                origin: CGPoint(x: 10.75, y: 104.4),
                spacing: TextSpacing(letter: -2.5)
            )
        )
        commands.append(
            .text(
                "Translucent",
                regular,
                color(0.7, 0.2, 0.1, 0.5),
                origin: CGPoint(x: 12.1, y: 126.3),
                spacing: .init()
            )
        )

        let list = DisplayList(size: size, commands: commands)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let preferred = MetalRenderer.Backdrop.preferred(on: device)
        let modes: [MetalRenderer.Backdrop] = preferred == .copy ? [.copy] : [preferred, .copy]

        for scale in [1.0, 2.0] {
            let software = rgbaBytes(try SoftwareRenderer.render(list, scale: scale))
            for mode in modes {
                let renderer = try MetalRenderer(device: device, format: .rgba8Unorm, backdrop: mode)
                let first = rgbaBytes(try renderer.render(list, scale: scale))
                let second = rgbaBytes(try renderer.render(list, scale: scale))
                XCTAssertTrue(first == software, "First frame mismatch at scale \(scale) in mode \(mode)")
                XCTAssertTrue(second == software, "Second frame mismatch at scale \(scale) in mode \(mode)")
            }
        }

        // Verify batched rounded fills & uniform strokes match the single-item Metal path bit-for-bit.
        var roundedCommands: [DrawCommand] = [
            .fill(CGRect(origin: .zero, size: size), color(1, 1, 1), radius: 0)
        ]
        for row in 0..<24 {
            let y = Double(row) * 5.25 + 2.1
            roundedCommands.append(
                .fill(
                    CGRect(x: 4.5 + Double(row % 3) * 48, y: y, width: 38, height: 4.5),
                    color(0.2, 0.4, 0.8),
                    radius: 1.5
                )
            )
            roundedCommands.append(
                .stroke(
                    CGRect(x: 6.5 + Double(row % 3) * 48, y: y + 0.5, width: 34, height: 3.5),
                    color(0.8, 0.2, 0.1),
                    width: 1,
                    radius: 1
                )
            )
        }
        let roundedList = DisplayList(size: size, commands: roundedCommands)
        if preferred != .copy {
            let batched = try MetalRenderer(device: device, format: .rgba8Unorm, backdrop: preferred)
            let unbatched = try MetalRenderer(device: device, format: .rgba8Unorm, backdrop: .copy)
            XCTAssertTrue(
                rgbaBytes(try batched.render(roundedList, scale: 2))
                    == rgbaBytes(try unbatched.render(roundedList, scale: 2))
            )
        }
    }

    func testImageSetSelectsByResolutionTypeGradientAndScalesIntrinsicSize() throws {
        func solidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                pixels[i] = r
                pixels[i + 1] = g
                pixels[i + 2] = b
                pixels[i + 3] = 255
            }
            let data = Data(pixels)
            let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
            return try XCTUnwrap(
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

        let red16 = try solidImage(width: 16, height: 16, r: 255, g: 0, b: 0)
        let blue32 = try solidImage(width: 32, height: 32, r: 0, g: 0, b: 255)
        let green32 = try solidImage(width: 32, height: 32, r: 0, g: 255, b: 0)
        let images = ["low.png": red16, "high.png": blue32, "skip.jxl": green32]
        let doc = HTMLParser.parse("<div></div>")
        let viewport = CGSize(width: 40, height: 40)

        let css = """
            body { margin: 0 }
            div { width: 40px; height: 40px; background-repeat: no-repeat;
                  background-image: image-set("low.png" 1x, "skip.jxl" 2x type("image/jxl"), url(high.png) 2x type("image/png")) }
            """
        // At 1x, selects low.png (red, 16x16 CSS px).
        let list1x = LayoutEngine.render(doc, css: css, viewport: viewport, images: images, scale: 1)
            .displayList
        // At 2x, skips unsupported image/jxl and selects high.png (blue, 32x32 bitmap -> 16x16 CSS px).
        let list2x = LayoutEngine.render(doc, css: css, viewport: viewport, images: images, scale: 2)
            .displayList

        for (list, expected, scale) in [
            (list1x, [UInt8(255), 0, 0, 255], 1.0),
            (list2x, [UInt8(0), 0, 255, 255], 2.0),
        ] {
            func check(_ image: CGImage) {
                XCTAssertEqual(pixel(image, x: Int(8 * scale), y: Int(8 * scale)), expected)
                // Outside the 16x16 CSS px scaled image remains white.
                XCTAssertEqual(pixel(image, x: Int(24 * scale), y: Int(8 * scale)), [255, 255, 255, 255])
            }
            check(try SoftwareRenderer.render(list, scale: scale))
            if MTLCreateSystemDefaultDevice() != nil {
                check(try MetalRenderer().render(list, scale: scale))
            }
        }

        // Gradient candidate inside image-set().
        let gradCSS = """
            body { margin: 0 }
            div { width: 20px; height: 20px;
                  background-image: image-set(linear-gradient(#ff0000, #ff0000) 1x, linear-gradient(#0000ff, #0000ff) 2x) }
            """
        let grad1x = LayoutEngine.render(doc, css: gradCSS, viewport: CGSize(width: 20, height: 20), scale: 1)
            .displayList
        let grad2x = LayoutEngine.render(doc, css: gradCSS, viewport: CGSize(width: 20, height: 20), scale: 2)
            .displayList
        XCTAssertEqual(pixel(try SoftwareRenderer.render(grad1x, scale: 1), x: 10, y: 10), [255, 0, 0, 255])
        XCTAssertEqual(pixel(try SoftwareRenderer.render(grad2x, scale: 2), x: 20, y: 20), [0, 0, 255, 255])
        if MTLCreateSystemDefaultDevice() != nil {
            XCTAssertEqual(
                pixel(try MetalRenderer().render(grad2x, scale: 2), x: 20, y: 20),
                [0, 0, 255, 255]
            )
        }
    }

    private func requireMetal() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "This macOS host has no Metal device.")
    }

    private func color(_ red: Float, _ green: Float, _ blue: Float, _ alpha: Float = 1) -> Color {
        SIMD4(red, green, blue, alpha)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let bytes = rgbaBytes(image)
        let offset = (y * image.width + x) * 4
        return Array(bytes[offset..<offset + 4])
    }

    private func numberOfOpaquePixels(_ image: CGImage, in rect: CGRect) -> Int {
        let bytes = rgbaBytes(image)
        return (Int(rect.minY)..<Int(rect.maxY)).reduce(into: 0) { count, y in
            count += (Int(rect.minX)..<Int(rect.maxX)).reduce(into: 0) { rowCount, x in
                if bytes[(y * image.width + x) * 4 + 3] > 0 { rowCount += 1 }
            }
        }
    }

    func testTextStrokeAndPaintOrderMatchInBothRenderers() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="default">H</div>
              <div id="under">H</div>
              <div id="hollow">H</div>
              <div id="shadow">H</div>
            </body>
            """
        )
        let list = LayoutEngine.render(
            document,
            css: """
                body { margin: 0; background: white; font: bold 48px Helvetica; }
                div { height: 60px; line-height: 60px; padding-left: 12px; }
                #default { color: rgb(255, 0, 0); -webkit-text-stroke: 6px rgb(0, 0, 255); }
                #under { color: rgb(255, 0, 0); -webkit-text-stroke: 6px rgb(0, 0, 255); paint-order: stroke fill; }
                #hollow { -webkit-text-fill-color: transparent; -webkit-text-stroke: 4px rgb(0, 128, 0); }
                #shadow { color: rgb(255, 0, 0); -webkit-text-stroke: 4px rgb(0, 0, 255); text-shadow: 4px 4px 0 rgb(0, 0, 0); }
                """,
            viewport: CGSize(width: 100, height: 240)
        ).displayList

        func counts(in image: CGImage, yRange: Range<Int>, predicate: ([UInt8]) -> Bool) -> Int {
            let bytes = rgbaBytes(image)
            var total = 0
            for y in yRange {
                for x in 0..<image.width {
                    let i = (y * image.width + x) * 4
                    if predicate([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]]) { total += 1 }
                }
            }
            return total
        }

        func check(_ image: CGImage, scale: Int) {
            let isRed: ([UInt8]) -> Bool = { $0[0] > 180 && $0[2] < 80 }
            let isBlue: ([UInt8]) -> Bool = { $0[2] > 180 && $0[0] < 80 }
            let isGreen: ([UInt8]) -> Bool = { $0[1] > 80 && $0[0] < 60 && $0[2] < 60 }

            let defaultRed = counts(in: image, yRange: 0..<(60 * scale), predicate: isRed)
            let defaultBlue = counts(in: image, yRange: 0..<(60 * scale), predicate: isBlue)
            let underRed = counts(in: image, yRange: (60 * scale)..<(120 * scale), predicate: isRed)
            let underBlue = counts(in: image, yRange: (60 * scale)..<(120 * scale), predicate: isBlue)
            let hollowRed = counts(in: image, yRange: (120 * scale)..<(180 * scale), predicate: isRed)
            let hollowGreen = counts(in: image, yRange: (120 * scale)..<(180 * scale), predicate: isGreen)
            let shadowBlue = counts(in: image, yRange: (180 * scale)..<(240 * scale), predicate: isBlue)
            let shadowDark = counts(
                in: image,
                yRange: (180 * scale)..<(240 * scale),
                predicate: { $0[0] < 40 && $0[1] < 40 && $0[2] < 40 }
            )

            // `paint-order: stroke fill` preserves more red fill and hides the inner blue stroke half.
            XCTAssertGreaterThan(defaultBlue, 0)
            XCTAssertGreaterThan(underBlue, 0)
            XCTAssertGreaterThan(underRed, defaultRed)
            XCTAssertGreaterThan(defaultBlue, underBlue)

            // Transparent fill leaves only the green stroke.
            XCTAssertEqual(hollowRed, 0)
            XCTAssertGreaterThan(hollowGreen, 0)

            // text-shadow renders alongside stroked text.
            XCTAssertGreaterThan(shadowBlue, 0)
            XCTAssertGreaterThan(shadowDark, 0)
        }

        try requireMetal()
        for scale in [1.0, 2.0] {
            let software = try SoftwareRenderer.render(list, scale: scale)
            let metal = try MetalRenderer().render(list, scale: scale)
            check(software, scale: Int(scale))
            check(metal, scale: Int(scale))
            let swBytes = rgbaBytes(software)
            let mtBytes = rgbaBytes(metal)
            XCTAssertEqual(mtBytes.count, swBytes.count)
            var maxDiff = 0
            var firstDiff = ""
            for i in stride(from: 0, to: swBytes.count, by: 4) {
                for c in 0..<4 {
                    let diff = abs(Int(mtBytes[i + c]) - Int(swBytes[i + c]))
                    if diff > maxDiff {
                        maxDiff = diff
                        let px = (i / 4) % software.width
                        let py = (i / 4) / software.width
                        firstDiff =
                            "scale=\(scale) px=(\(px),\(py)) sw=\(Array(swBytes[i..<i+4])) mt=\(Array(mtBytes[i..<i+4]))"
                    }
                }
            }
            XCTAssertLessThanOrEqual(maxDiff, 1, firstDiff)
        }
    }

    func testObjectViewBoxCroppingAndObjectFitInteraction() throws {
        // 40x40 quadrant image: TL=red, TR=green, BL=blue, BR=yellow.
        let red: [UInt8] = [255, 0, 0, 255]
        let green: [UInt8] = [0, 255, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let yellow: [UInt8] = [255, 255, 0, 255]
        let white: [UInt8] = [255, 255, 255, 255]
        var pixels: [UInt8] = []
        pixels.reserveCapacity(40 * 40 * 4)
        for y in 0..<40 {
            for x in 0..<40 {
                let c: [UInt8] = y < 20 ? (x < 20 ? red : green) : (x < 20 ? blue : yellow)
                pixels.append(contentsOf: c)
            }
        }
        let quad = try rgbaImage(width: 40, height: 40, pixels: pixels)
        let html = """
            <img id="inset" src="q.png">
            <img id="rect" src="q.png">
            <img id="xywh" src="q.png">
            <img id="contain" src="q.png">
            <img id="outset" src="q.png">
            <img id="outsetxywh" src="q.png">
            <img id="empty" src="q.png">
            <img id="none" src="q.png">
            <img id="rounded" src="q.png">
            """
        let css = """
            body { margin: 0; background: white; }
            img { position: absolute; top: 0; width: 40px; height: 40px; image-rendering: pixelated; }
            #inset { left: 0; object-view-box: inset(0% 50% 50% 0%); }
            #rect { left: 40px; object-view-box: rect(0px auto auto 20px); }
            #xywh { left: 80px; object-view-box: xywh(20px 20px 20px 20px); }
            #contain { left: 120px; object-fit: contain; object-view-box: xywh(0px 0px 40px 20px); }
            #outset { left: 0; top: 40px; object-view-box: inset(-20px); }
            #outsetxywh { left: 40px; top: 40px; object-view-box: xywh(-20px -20px 80px 80px); }
            #empty { left: 80px; top: 40px; object-view-box: inset(60%); }
            #none { left: 120px; top: 40px; object-view-box: none; }
            #rounded { left: 160px; top: 40px; object-view-box: inset(50% 50% 0 0 round 8px); }
            """
        let document = HTMLParser.parse(html)
        let list = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 200, height: 80),
            images: ["q.png": quad],
            fonts: [:],
            scale: 1
        ).paint(scroll: 0).displayList

        func verify(_ img: CGImage) {
            // inset(0% 50% 50% 0%) fills box with top-left red quadrant.
            XCTAssertEqual(pixel(img, x: 20, y: 20), red)
            // rect(0px auto auto 20px) shows right half: TR=green, BR=yellow.
            XCTAssertEqual(pixel(img, x: 60, y: 10), green)
            XCTAssertEqual(pixel(img, x: 60, y: 30), yellow)
            // xywh(20px 20px 20px 20px) fills box with bottom-right yellow quadrant.
            XCTAssertEqual(pixel(img, x: 100, y: 20), yellow)
            // object-fit: contain with 40x20 top-half view-box centers 40x20 strip at y=[10..30).
            XCTAssertEqual(pixel(img, x: 130, y: 5), white)
            XCTAssertEqual(pixel(img, x: 130, y: 20), red)
            XCTAssertEqual(pixel(img, x: 150, y: 20), green)
            XCTAssertEqual(pixel(img, x: 130, y: 35), white)
            // inset(-20px) outsets to 80x80 view-box -> centered 20x20 image with 10px white margin.
            XCTAssertEqual(pixel(img, x: 5, y: 60), white)
            XCTAssertEqual(pixel(img, x: 15, y: 55), red)
            XCTAssertEqual(pixel(img, x: 25, y: 65), yellow)
            XCTAssertEqual(pixel(img, x: 35, y: 60), white)
            // xywh(-20px -20px 80px 80px) matches inset(-20px).
            XCTAssertEqual(pixel(img, x: 45, y: 60), white)
            XCTAssertEqual(pixel(img, x: 55, y: 55), red)
            XCTAssertEqual(pixel(img, x: 65, y: 65), yellow)
            // inset(60%) produces an empty view-box -> paints nothing (white background).
            XCTAssertEqual(pixel(img, x: 100, y: 60), white)
            // none uses the full natural image.
            XCTAssertEqual(pixel(img, x: 130, y: 50), red)
            XCTAssertEqual(pixel(img, x: 150, y: 70), yellow)
            // The view box uses the rectangle's bounds. Its radii do not clip the image.
            XCTAssertEqual(pixel(img, x: 161, y: 41), blue)
            XCTAssertEqual(pixel(img, x: 190, y: 70), blue)
        }

        verify(try SoftwareRenderer.render(list, scale: 1))
        try requireMetal()
        verify(try MetalRenderer().render(list, scale: 1))
    }
}
