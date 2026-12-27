import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG <switch> conditional processing and <symbol> refX/refY alignment")
struct SVGSwitchAndSymbolTests {
    private struct Raster {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: CGImage) {
            width = image.width
            height = image.height
            var data = [UInt8](repeating: 0, count: width * height * 4)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let context = CGContext(
                data: &data,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            bytes = data
        }

        subscript(x: Int, y: Int) -> [UInt8] {
            let offset = (y * width + x) * 4
            return Array(bytes[offset..<(offset + 4)])
        }

        func matches(_ x: Int, _ y: Int, _ expected: [UInt8], tolerance: Int = 2) -> Bool {
            zip(self[x, y], expected).allSatisfy { abs(Int($0) - Int($1)) <= tolerance }
        }
    }

    private static let red: [UInt8] = [255, 0, 0, 255]
    private static let lime: [UInt8] = [0, 255, 0, 255]
    private static let blue: [UInt8] = [0, 0, 255, 255]
    private static let clear: [UInt8] = [0, 0, 0, 0]

    private func raster(_ body: String, size: CGSize) throws -> Raster {
        let doc = HTMLParser.parse(
            "<svg width='\(Int(size.width))' height='\(Int(size.height))' viewBox='0 0 \(Int(size.width)) \(Int(size.height))'>\(body)</svg>"
        )
        let svg = try #require(doc.descendants.first { $0.tag == "svg" })
        let image = try #require(
            SVGImage.rasterize(
                svg,
                size: size,
                scale: 1,
                currentColor: Color(0, 0, 0, 1),
                sheet: StyleSheet("", viewportWidth: size.width)
            )
        )
        return Raster(image)
    }

    private var matchingPrimaryLanguage: String {
        let first = Locale.preferredLanguages.first ?? "en"
        let normalized = first.replacingOccurrences(of: "_", with: "-")
        return normalized.split(separator: "-").first.map(String.init) ?? "en"
    }

    @Test("BCP 47 systemLanguage matching handles prefixes, lists, case, underscores, and empty values")
    func systemLanguageMatchingRules() {
        #expect(Node.matchesSVGSystemLanguage("en", preferredLanguages: ["en-US"]))
        #expect(Node.matchesSVGSystemLanguage("EN-US", preferredLanguages: ["en-us"]))
        #expect(Node.matchesSVGSystemLanguage("en-US", preferredLanguages: ["en"]))
        #expect(Node.matchesSVGSystemLanguage("en_US", preferredLanguages: ["en-US"]))
        #expect(Node.matchesSVGSystemLanguage("fr, de, en", preferredLanguages: ["en-GB"]))
        #expect(Node.matchesSVGSystemLanguage("  ,  fr \n , nb-NO ", preferredLanguages: ["nb"]))
        #expect(!Node.matchesSVGSystemLanguage("en-GB", preferredLanguages: ["en-US"]))
        #expect(!Node.matchesSVGSystemLanguage("en", preferredLanguages: ["enx"]))
        #expect(!Node.matchesSVGSystemLanguage("enx", preferredLanguages: ["en"]))
        #expect(!Node.matchesSVGSystemLanguage("", preferredLanguages: ["en-US"]))
        #expect(!Node.matchesSVGSystemLanguage(" , , ", preferredLanguages: ["en-US"]))
        #expect(!Node.matchesSVGSystemLanguage("en", preferredLanguages: []))
    }

    @Test("<switch> selects first matching renderable child, bypasses metadata, and honors display:none")
    func switchSelectionAndConditions() throws {
        let lang = matchingPrimaryLanguage
        let img = try raster(
            """
            <!-- First matching child wins; failing requiredExtensions (non-empty and empty) and non-matching systemLanguage are skipped -->
            <switch>
              <title>Switch title</title>
              <desc>Switch description</desc>
              <rect x='0' y='0' width='10' height='10' fill='red' requiredExtensions='http://example.invalid/ext'/>
              <rect x='0' y='0' width='10' height='10' fill='red' requiredExtensions=''/>
              <rect x='0' y='0' width='10' height='10' fill='red' systemLanguage='zz-ZZ'/>
              <rect x='0' y='0' width='10' height='10' fill='lime' systemLanguage='zz-ZZ, \(lang)'/>
              <rect x='0' y='0' width='10' height='10' fill='blue'/>
            </switch>

            <!-- SVG 2 §5.9.1: display="none" does not disqualify a matching <switch> child -->
            <switch>
              <rect x='12' y='0' width='10' height='10' fill='red' display='none'/>
              <rect x='12' y='0' width='10' height='10' fill='blue'/>
            </switch>

            <!-- Direct graphics, container elements, and <use> targets obey conditional processing -->
            <rect x='24' y='0' width='10' height='10' fill='red' requiredExtensions=''/>
            <g systemLanguage='zz-ZZ'>
              <rect x='36' y='0' width='10' height='10' fill='red'/>
            </g>
            <g systemLanguage='\(lang)'>
              <rect x='48' y='0' width='10' height='10' fill='blue'/>
            </g>
            <defs>
              <rect id='FailingTarget' x='60' y='0' width='10' height='10' fill='red' requiredExtensions='http://example.invalid/ext'/>
              <clipPath id='SwitchClip'>
                <switch>
                  <rect x='72' y='0' width='10' height='10' requiredExtensions='http://example.invalid/ext'/>
                  <rect x='72' y='0' width='5' height='10'/>
                  <rect x='77' y='0' width='5' height='10'/>
                </switch>
              </clipPath>
            </defs>
            <use href='#FailingTarget'/>
            <rect x='72' y='0' width='10' height='10' fill='lime' clip-path='url(#SwitchClip)'/>
            """,
            size: CGSize(width: 84, height: 12)
        )
        // First matching child is lime (metadata skipped, failing conditions skipped, trailing blue bypassed).
        #expect(img.matches(5, 5, Self.lime))
        // display="none" first child is still selected -> renders transparent instead of falling through to blue.
        #expect(img.matches(17, 5, Self.clear))
        // Direct elements with failing requiredExtensions="" or non-matching systemLanguage do not render.
        #expect(img.matches(29, 5, Self.clear))
        #expect(img.matches(41, 5, Self.clear))
        // Direct container with matching systemLanguage renders.
        #expect(img.matches(53, 5, Self.blue))
        // <use> target with failing requiredExtensions does not render.
        #expect(img.matches(65, 5, Self.clear))
        // <switch> inside SVG <clipPath> clips to only the first matching rect [72..77), excluding [77..82).
        #expect(img.matches(74, 5, Self.lime))
        #expect(img.matches(79, 5, Self.clear))
    }

    @Test("svgClientRects and hitTest respect <switch> selection and conditional processing")
    func switchClientRectsAndHitTest() throws {
        let html = """
            <!doctype html>
            <html><body style='margin:0'>
            <svg width='80' height='40' viewBox='0 0 80 40'>
              <switch>
                <rect id='fail' x='0' y='0' width='20' height='20' fill='red' requiredExtensions='http://example.invalid/ext'/>
                <rect id='win' x='0' y='0' width='20' height='20' fill='lime'/>
                <rect id='skip' x='0' y='0' width='20' height='20' fill='blue'/>
              </switch>
              <rect id='directFail' x='30' y='0' width='20' height='20' fill='red' systemLanguage='zz-ZZ'/>
            </svg>
            </body></html>
            """
        let doc = HTMLParser.parse(html)
        let size = CGSize(width: 80, height: 40)
        let layout = LayoutEngine(doc, css: "", viewport: size, images: [:], fonts: [:])
        let svg = try #require(doc.descendants.first { $0.tag == "svg" })
        let fail = try #require(doc.elementByID(.unicode("fail")))
        let win = try #require(doc.elementByID(.unicode("win")))
        let skip = try #require(doc.elementByID(.unicode("skip")))
        let directFail = try #require(doc.elementByID(.unicode("directFail")))

        #expect(layout.svgClientRects(of: fail, contentTransform: .identity).isEmpty)
        #expect(layout.svgClientRects(of: skip, contentTransform: .identity).isEmpty)
        #expect(layout.svgClientRects(of: directFail, contentTransform: .identity).isEmpty)
        let winRects = layout.svgClientRects(of: win, contentTransform: .identity)
        #expect(winRects.count == 1)
        #expect(winRects[0] == CGRect(x: 0, y: 0, width: 20, height: 20))

        #expect(
            layout.svgHitTargets(at: CGPoint(x: 10, y: 10), outermost: svg, contentTransform: .identity)
                .first === win
        )
        #expect(
            layout.svgHitTargets(at: CGPoint(x: 40, y: 10), outermost: svg, contentTransform: .identity)
                .first !== directFail
        )
    }

    @Test("<symbol refX refY> aligns lengths, percentages, keywords, scaled viewBoxes, and overflow clip")
    func symbolRefXRefYAlignment() throws {
        let img = try raster(
            """
            <defs>
              <!-- Numeric refX/refY centering 20x20 symbol around use (20, 20) -> occupies [10..30, 10..30] -->
              <symbol id='NumCenter' viewBox='0 0 20 20' refX='10' refY='10'>
                <rect x='-10' y='-10' width='40' height='40' fill='red'/>
              </symbol>
              <!-- Percentage refX="50%" refY="50%" with non-zero viewBox origin (10, 20) and 2x scale -->
              <symbol id='PctScaled' viewBox='10 20 10 10' refX='15' refY='25'>
                <rect x='10' y='20' width='10' height='10' fill='lime'/>
              </symbol>
              <!-- Keyword refX="right" refY="bottom" on viewBox="10 20 20 10" -> bottom-right (30,30) aligns to use (80,30) -> [60..80, 20..30] -->
              <symbol id='KeywordRB' viewBox='10 20 20 10' refX='right' refY='bottom'>
                <rect x='10' y='20' width='20' height='10' fill='blue'/>
              </symbol>
              <!-- Keyword refX="center" refY="top" with percentage on no-viewBox symbol -->
              <symbol id='NoViewBox' width='20' height='10' refX='50%' refY='top'>
                <rect x='0' y='0' width='20' height='10' fill='red'/>
              </symbol>
              <!-- Partial refX only (refY omitted) -->
              <symbol id='OnlyRefX' viewBox='0 0 20 10' refX='right'>
                <rect x='0' y='0' width='20' height='10' fill='lime'/>
              </symbol>
            </defs>
            <use href='#NumCenter' x='20' y='20' width='20' height='20'/>
            <use href='#PctScaled' x='45' y='20' width='20' height='20'/>
            <use href='#KeywordRB' x='80' y='30' width='20' height='10'/>
            <use href='#NoViewBox' x='20' y='35'/>
            <use href='#OnlyRefX' x='70' y='35' width='20' height='10'/>
            """,
            size: CGSize(width: 90, height: 50)
        )
        // NumCenter: centered at (20, 20) with 20x20 viewport -> [10..30, 10..30] painted, outside clipped by overflow:hidden.
        #expect(img.matches(12, 12, Self.red))
        #expect(img.matches(28, 28, Self.red))
        #expect(img.matches(8, 20, Self.clear))
        #expect(img.matches(32, 20, Self.clear))

        // PctScaled: viewBox (10,20,10,10) scaled 2x to 20x20, ref (15,25) is center -> occupies [35..55, 10..30].
        #expect(img.matches(37, 12, Self.lime))
        #expect(img.matches(53, 28, Self.lime))
        #expect(img.matches(33, 20, Self.clear))
        #expect(img.matches(57, 20, Self.clear))

        // KeywordRB: right/bottom aligns to (80, 30) -> occupies [60..80, 20..30].
        #expect(img.matches(62, 25, Self.blue))
        #expect(img.matches(78, 25, Self.blue))
        #expect(img.matches(82, 25, Self.clear))
        #expect(img.matches(70, 32, Self.clear))

        // NoViewBox: refX="50%" shifts -10, refY="top" shifts 0 -> occupies [10..30, 35..45].
        #expect(img.matches(12, 40, Self.red))
        #expect(img.matches(28, 40, Self.red))
        #expect(img.matches(8, 40, Self.clear))
        #expect(img.matches(32, 40, Self.clear))

        // OnlyRefX: refX="right" shifts -20, refY omitted (0) -> occupies [50..70, 35..45].
        #expect(img.matches(52, 40, Self.lime))
        #expect(img.matches(68, 40, Self.lime))
        #expect(img.matches(72, 40, Self.clear))
    }

    @Test("hitTest and bounds follow <symbol refX refY> shifted viewport")
    func symbolRefXRefYHitTestAndBounds() throws {
        let html = """
            <!doctype html>
            <html><body style='margin:0'>
            <svg width='60' height='60' viewBox='0 0 60 60'>
              <defs>
                <symbol id='S' viewBox='0 0 20 20' refX='center' refY='center'>
                  <rect x='-10' y='-10' width='40' height='40' fill='red'/>
                </symbol>
              </defs>
              <use id='u' href='#S' x='30' y='30' width='20' height='20'/>
            </svg>
            </body></html>
            """
        let doc = HTMLParser.parse(html)
        let layout = LayoutEngine(
            doc,
            css: "",
            viewport: CGSize(width: 60, height: 60),
            images: [:],
            fonts: [:]
        )
        let svg = try #require(doc.descendants.first { $0.tag == "svg" })
        let useEl = try #require(doc.elementByID(.unicode("u")))

        // Shifted symbol viewport spans [20..40, 20..40].
        #expect(
            layout.svgHitTargets(at: CGPoint(x: 22, y: 22), outermost: svg, contentTransform: .identity)
                .first === useEl
        )
        #expect(
            layout.svgHitTargets(at: CGPoint(x: 38, y: 38), outermost: svg, contentTransform: .identity)
                .first === useEl
        )
        // Outside the shifted overflow:hidden viewport [20..40, 20..40] does not hit #u.
        #expect(
            layout.svgHitTargets(at: CGPoint(x: 15, y: 30), outermost: svg, contentTransform: .identity)
                .first !== useEl
        )
        #expect(
            layout.svgHitTargets(at: CGPoint(x: 45, y: 30), outermost: svg, contentTransform: .identity)
                .first !== useEl
        )
    }
}
