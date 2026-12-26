import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG <foreignObject> box-shadow, conic-gradient, and CSS filter effects")
struct SVGForeignObjectTests {
    private struct Raster {
        let image: CGImage
        let bytes: [UInt8]

        init(_ image: CGImage) {
            self.image = image
            bytes = Array(image.dataProvider!.data! as Data)
        }

        subscript(x: Int, y: Int) -> [Int] {
            let start = y * image.bytesPerRow + x * 4
            return bytes[start..<(start + 4)].map(Int.init)
        }

        func matches(_ x: Int, _ y: Int, _ color: [Int], tolerance: Int = 6) -> Bool {
            zip(self[x, y], color).allSatisfy { abs($0 - $1) <= tolerance }
        }
    }

    private func raster(
        _ contents: String,
        css: String = "",
        size: CGSize = CGSize(width: 120, height: 60),
        scale: Double = 1
    ) throws -> Raster {
        let document = HTMLParser.parse(
            "<svg width='\(Int(size.width))' height='\(Int(size.height))'>\(contents)</svg>"
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let sheet = StyleSheet(author: css, userAgent: userAgentCSS, viewport: size)
        let engine = Engine(
            viewport: size,
            sheet: sheet,
            images: [:],
            fonts: FontBook(fonts: [:]),
            scale: scale
        )
        let box = engine.build(svg)
        engine.rasterizeSVG(box, size: size, scale: scale)
        return Raster(try #require(box.image?.bitmap))
    }

    @Test("outer and inset box-shadow (crisp and blurred) render inside <foreignObject>")
    func boxShadowOuterAndInset() throws {
        let img = try raster(
            """
            <rect width="120" height="60" fill="white"/>
            <foreignObject x="0" y="0" width="120" height="60">
              <div xmlns="http://www.w3.org/1999/xhtml" class="outer-crisp"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="outer-blur"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="inset-crisp"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="inset-blur"></div>
            </foreignObject>
            """,
            css: """
                div { position: absolute; width: 20px; height: 20px; }
                .outer-crisp { left: 10px; top: 10px; background: red; box-shadow: 8px 6px 0 0 blue; }
                .outer-blur { left: 45px; top: 10px; background: white; box-shadow: 0 0 8px 0 rgb(0, 0, 255); }
                .inset-crisp { left: 80px; top: 10px; background: white; box-shadow: inset 6px 0 0 0 rgb(0, 128, 0); }
                .inset-blur { left: 80px; top: 36px; width: 24px; height: 20px; background: white;
                              box-shadow: inset 0 0 8px 0 rgb(255, 0, 0); }
                """
        )
        // Outer crisp shadow: red box at [10..30, 10..30], blue shadow extends to [18..38, 16..36].
        #expect(img.matches(15, 15, [255, 0, 0, 255]))
        #expect(img.matches(34, 25, [0, 0, 255, 255]))
        #expect(img.matches(5, 15, [255, 255, 255, 255]))

        // Outer blurred shadow: soft blue halo outside [45..65, 10..30], white inside box.
        #expect(img.matches(55, 20, [255, 255, 255, 255]))
        let halo = img[67, 20]
        #expect(halo[2] == 255 && halo[0] < 240 && halo[0] > 50)

        // Inset crisp shadow: green strip along left inner edge [80..86], white on right [90..100].
        #expect(img.matches(83, 20, [0, 128, 0, 255]))
        #expect(img.matches(95, 20, [255, 255, 255, 255]))
        // Strictly clipped inside box.
        #expect(img.matches(78, 20, [255, 255, 255, 255]))

        // Inset blurred shadow: reddish near inner border, near-white at center, white outside.
        let insetEdge = img[81, 46]
        let insetCenter = img[92, 46]
        #expect(insetEdge[0] == 255 && insetEdge[1] < 220)
        #expect(insetCenter[1] > insetEdge[1] + 20)
        #expect(img.matches(78, 46, [255, 255, 255, 255]))
    }

    @Test("conic-gradient and repeating-conic-gradient paint quadrants accurately inside <foreignObject>")
    func conicGradientInsideForeignObject() throws {
        let img = try raster(
            """
            <rect width="120" height="60" fill="white"/>
            <foreignObject x="0" y="0" width="120" height="60">
              <div xmlns="http://www.w3.org/1999/xhtml" class="quad"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="rotated"></div>
            </foreignObject>
            """,
            css: """
                div { position: absolute; width: 40px; height: 40px; top: 10px; }
                .quad {
                  left: 10px;
                  background: conic-gradient(red 0deg 90deg, lime 90deg 180deg, blue 180deg 270deg, yellow 270deg 360deg);
                }
                .rotated {
                  left: 65px;
                  background: conic-gradient(from 90deg, red 0deg 180deg, blue 180deg 360deg);
                }
                """
        )
        // Center of .quad is (30, 30): NE=red, SE=lime, SW=blue, NW=yellow.
        #expect(img.matches(40, 20, [255, 0, 0, 255]))
        #expect(img.matches(40, 40, [0, 255, 0, 255]))
        #expect(img.matches(20, 40, [0, 0, 255, 255]))
        #expect(img.matches(20, 20, [255, 255, 0, 255]))

        // Center of .rotated is (85, 30): from 90deg means bottom half [90..270deg] is red, top half is blue.
        #expect(img.matches(85, 42, [255, 0, 0, 255]))
        #expect(img.matches(85, 18, [0, 0, 255, 255]))
    }

    @Test(
        "CSS filter effects (color matrix, blur, drop-shadow, and SVG url(#id)) render inside <foreignObject>"
    )
    func cssFiltersInsideForeignObject() throws {
        let img = try raster(
            """
            <defs>
              <filter id="Swap">
                <feColorMatrix type="matrix" values="0 0 0 0 0  0 0 0 0 0  1 0 0 0 0  0 0 0 1 0"/>
              </filter>
            </defs>
            <rect width="140" height="60" fill="white"/>
            <foreignObject x="0" y="0" width="140" height="60">
              <div xmlns="http://www.w3.org/1999/xhtml" class="invert"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="blur"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="shadow"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="svgf"></div>
            </foreignObject>
            """,
            css: """
                div { position: absolute; width: 16px; height: 16px; top: 16px; }
                .invert { left: 8px; background: red; filter: invert(1); }
                .blur { left: 40px; background: rgb(0, 0, 255); filter: blur(3px); }
                .shadow { left: 74px; background: rgb(0, 255, 0); filter: drop-shadow(8px 4px 0 rgb(255, 0, 0)); }
                .svgf { left: 112px; background: red; filter: url(#Swap); }
                """,
            size: CGSize(width: 140, height: 60)
        )
        // invert(1) turns red into cyan.
        #expect(img.matches(16, 24, [0, 255, 255, 255]))

        // blur(3px) spreads blue outside [40..56] onto the white backdrop.
        let blurEdge = img[58, 24]
        #expect(blurEdge[2] == 255 && blurEdge[0] < 240 && blurEdge[0] > 40)

        // drop-shadow(8px 4px 0 red) keeps green box at [74..90, 16..32] and casts red shadow at [82..98, 20..36].
        #expect(img.matches(80, 24, [0, 255, 0, 255]))
        #expect(img.matches(94, 28, [255, 0, 0, 255]))

        // SVG url(#Swap) maps red -> blue.
        #expect(img.matches(120, 24, [0, 0, 255, 255]))
    }

    @Test(
        "CSS mask-image, SVG <mask>, mask-mode: luminance, mask-composite, and background-clip: text render inside <foreignObject>"
    )
    func cssMaskImageAndBackgroundClipTextInsideForeignObject() throws {
        let img = try raster(
            """
            <defs>
              <mask id="RightHalf" maskUnits="objectBoundingBox" maskContentUnits="objectBoundingBox">
                <rect x="0.5" y="0" width="0.5" height="1" fill="white"/>
              </mask>
            </defs>
            <rect width="160" height="60" fill="white"/>
            <foreignObject x="0" y="0" width="160" height="60">
              <div xmlns="http://www.w3.org/1999/xhtml" class="grad-mask"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="lum-mask"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="comp-mask"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="svg-mask"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="clip-text">██</div>
            </foreignObject>
            """,
            css: """
                div { position: absolute; width: 24px; height: 24px; top: 8px; }
                .grad-mask {
                  left: 4px; background: rgb(255, 0, 0);
                  mask-image: linear-gradient(to right, black 50%, transparent 50%);
                }
                .lum-mask {
                  left: 34px; background: rgb(0, 0, 255);
                  mask-image: linear-gradient(to right, white 50%, black 50%);
                  mask-mode: luminance;
                }
                .comp-mask {
                  left: 64px; background: rgb(0, 128, 0);
                  mask-image: linear-gradient(to right, black 75%, transparent 75%),
                              linear-gradient(to right, transparent 25%, black 25%);
                  mask-composite: intersect;
                }
                .svg-mask {
                  left: 94px; background: rgb(255, 0, 0);
                  mask-image: url(#RightHalf);
                }
                .clip-text {
                  left: 124px; width: 32px; height: 32px;
                  font-size: 24px; line-height: 24px;
                  background: rgb(255, 0, 0);
                  color: transparent;
                  background-clip: text;
                  -webkit-background-clip: text;
                }
                """,
            size: CGSize(width: 160, height: 60)
        )
        // Alpha gradient mask: left half [4..16] is red, right half [16..28] is masked out (white bg).
        #expect(img.matches(10, 20, [255, 0, 0, 255]))
        #expect(img.matches(22, 20, [255, 255, 255, 255]))

        // Luminance mask: white left half [34..46] shows blue, black right half [46..58] hides it.
        #expect(img.matches(40, 20, [0, 0, 255, 255]))
        #expect(img.matches(52, 20, [255, 255, 255, 255]))

        // Intersect composite: [0..75%] ∩ [25..100%] = middle [25..75%] ([70..82]) shows green; edges hidden.
        #expect(img.matches(66, 20, [255, 255, 255, 255]))
        #expect(img.matches(76, 20, [0, 128, 0, 255]))
        #expect(img.matches(86, 20, [255, 255, 255, 255]))

        // SVG <mask id="RightHalf">: left half [94..106] hidden, right half [106..118] shows red.
        #expect(img.matches(98, 20, [255, 255, 255, 255]))
        #expect(img.matches(112, 20, [255, 0, 0, 255]))

        // background-clip: text: red appears inside glyph area, white remains outside glyph bottom margin.
        var redGlyphPixels = 0
        for y in 8..<36 {
            for x in 124..<156 {
                let p = img[x, y]
                if p[0] > 200 && p[1] < 80 && p[2] < 80 { redGlyphPixels += 1 }
            }
        }
        #expect(redGlyphPixels > 20)
        #expect(img.matches(140, 50, [255, 255, 255, 255]))
    }

    @Test("CSS backdrop-filter filters SVG and HTML content behind elements inside <foreignObject>")
    func backdropFilterInsideForeignObject() throws {
        let img = try raster(
            """
            <rect x="0" y="0" width="60" height="60" fill="rgb(255, 0, 0)"/>
            <rect x="60" y="0" width="60" height="60" fill="white"/>
            <foreignObject x="0" y="0" width="120" height="60">
              <div xmlns="http://www.w3.org/1999/xhtml" class="invert-svg"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="html-bg-left"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="html-bg-right"></div>
              <div xmlns="http://www.w3.org/1999/xhtml" class="blur-html"></div>
            </foreignObject>
            """,
            css: """
                div { position: absolute; }
                .invert-svg {
                  left: 10px; top: 10px; width: 40px; height: 40px;
                  border-radius: 12px;
                  backdrop-filter: invert(1);
                }
                .html-bg-left { left: 60px; top: 0; width: 30px; height: 60px; background: rgb(255, 0, 0); }
                .html-bg-right { left: 90px; top: 0; width: 30px; height: 60px; background: rgb(0, 0, 255); }
                .blur-html {
                  left: 70px; top: 10px; width: 40px; height: 40px;
                  backdrop-filter: blur(4px);
                }
                """,
            size: CGSize(width: 120, height: 60)
        )
        // Center of .invert-svg inverts SVG red -> cyan.
        #expect(img.matches(30, 30, [0, 255, 255, 255]))
        // Outside .invert-svg and outside its rounded corner remains original SVG red.
        #expect(img.matches(4, 30, [255, 0, 0, 255]))
        #expect(img.matches(11, 11, [255, 0, 0, 255]))

        // Inside .blur-html along the red/blue seam (x=90): red and blue blend into purple (~128, 0, 128).
        let seam = img[90, 30]
        #expect(seam[0] > 70 && seam[0] < 190 && seam[2] > 70 && seam[2] < 190 && seam[1] < 20)
        // Above .blur-html (y=4): unblurred sharp red on left of seam, blue on right.
        #expect(img.matches(88, 4, [255, 0, 0, 255]))
        #expect(img.matches(92, 4, [0, 0, 255, 255]))
    }
}
