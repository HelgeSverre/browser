import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("HTML clip-path: url(#...) SVG <text>/<tspan> children and per-child geometric union")
struct HTMLSVGClipPathTextAndUnionTests {
    private func resolveClip(
        svg: String,
        frame: CGRect = CGRect(x: 10, y: 20, width: 200, height: 100),
        targetStyle: String = "width: 200px; height: 100px; clip-path: url(#c);"
    ) throws -> BoxClip {
        let html = """
            <!doctype html>
            <html><body>
            <svg width="0" height="0">\(svg)</svg>
            <div id="target" style="\(targetStyle)"></div>
            </body></html>
            """
        let doc = HTMLParser.parse(html)
        let size = CGSize(width: 300, height: 200)
        let engine = Engine(
            viewport: size,
            sheet: StyleSheet(author: "", userAgent: userAgentCSS, viewport: size),
            images: [:],
            fonts: FontBook(fonts: [:]),
            scale: 1
        )
        let body = try #require(doc.descendants.first { $0.tag == "body" })
        let root = engine.build(body)
        engine.layout(root, width: size.width, height: size.height)
        let target = try #require(root.children.first { $0.node["id"] == "target" })
        return try #require(target.clipPath(in: frame))
    }

    private func contains(_ clip: BoxClip, x: Double, y: Double) -> Bool {
        let shape = clip.shape
        return shape.path.contains(CGPoint(x: x, y: y), using: shape.evenOdd ? .evenOdd : .winding)
    }

    private func filledSampleCount(_ clip: BoxClip, in rect: CGRect, step: Double = 2) -> Int {
        let shape = clip.shape
        let rule: CGPathFillRule = shape.evenOdd ? .evenOdd : .winding
        var hits = 0
        var y = rect.minY + step / 2
        while y < rect.maxY {
            var x = rect.minX + step / 2
            while x < rect.maxX {
                if shape.path.contains(CGPoint(x: x, y: y), using: rule) {
                    hits += 1
                }
                x += step
            }
            y += step
        }
        return hits
    }

    @Test(
        "overlapping children with clip-rule='evenodd' and mixed clip-rules form a true union without holes"
    )
    func overlappingChildrenGeometricUnion() throws {
        // Two overlapping rectangles both declaring clip-rule="evenodd":
        // Frame origin is (10, 20). Rect1: [0..60, 0..60] -> [10..70, 20..80]; Rect2: [30..90, 0..60] -> [40..100, 20..80].
        // Overlap [40..70, 20..80] MUST remain inside the clip (not XORed into a hole).
        let overlapEvenOdd = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <rect x="0" y="0" width="60" height="60" clip-rule="evenodd"/>
                    <rect x="30" y="0" width="60" height="60" clip-rule="evenodd"/>
                  </clipPath>
                </defs>
                """
        )
        #expect(contains(overlapEvenOdd, x: 25, y: 50))
        #expect(contains(overlapEvenOdd, x: 55, y: 50))
        #expect(contains(overlapEvenOdd, x: 85, y: 50))
        #expect(!contains(overlapEvenOdd, x: 115, y: 50))

        // Mixed clip-rules:
        // Child 1: concentric squares (same winding) with clip-rule="evenodd" -> outer [0..60] with hole [15..45].
        // Child 2: concentric squares (same winding) with clip-rule="nonzero" -> solid [80..140] (no hole).
        // Child 3: nonzero bar [25..35, 0..60] crossing through Child 1's hole -> fills center strip of hole!
        let mixed = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <path d="M0 0 H60 V60 H0 Z M15 15 H45 V45 H15 Z" clip-rule="evenodd"/>
                    <path d="M80 0 H140 V60 H80 Z M95 15 H125 V45 H95 Z" clip-rule="nonzero"/>
                    <rect x="25" y="0" width="10" height="60" clip-rule="nonzero"/>
                  </clipPath>
                </defs>
                """
        )
        // Child 1 outer ring (frame offset +10, +20): (15, 25) inside ring, (30, 50) in hole left of bar -> outside!
        #expect(contains(mixed, x: 15, y: 25))
        #expect(!contains(mixed, x: 30, y: 50))
        // Child 3 bar bridging Child 1's hole at local x=30, y=30 -> frame (40, 50): inside!
        #expect(contains(mixed, x: 40, y: 50))
        // Child 1 hole right of bar at local x=40, y=30 -> frame (50, 50): outside!
        #expect(!contains(mixed, x: 50, y: 50))
        // Child 2 nonzero inner square at local x=110, y=30 -> frame (120, 50): MUST stay filled (not turned evenodd)!
        #expect(contains(mixed, x: 120, y: 50))

        // Opposite-winding overlapping paths both with default nonzero must still union without cutting a hole.
        let oppositeWinding = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <path d="M0 0 H60 V60 H0 Z"/>
                    <path d="M30 0 V60 H90 V0 Z"/>
                  </clipPath>
                </defs>
                """
        )
        #expect(contains(oppositeWinding, x: 25, y: 50))
        #expect(contains(oppositeWinding, x: 55, y: 50))
        #expect(contains(oppositeWinding, x: 85, y: 50))
    }

    @Test(
        "<text> and <tspan> children produce glyph outline clips honoring x, y, dx, dy, typography, and text-anchor"
    )
    func textAndTspanGlyphOutlines() throws {
        // Basic <text> at local (10, 70) with font-size 60 -> frame offset (10, 20) puts baseline at y=90, ink roughly y in [40..90].
        let basic = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="10" y="70" font-family="Helvetica" font-size="60" font-weight="bold">H</text>
                  </clipPath>
                </defs>
                """
        )
        #expect(!basic.bounds.isEmpty)
        #expect(basic.bounds.minX >= 18 && basic.bounds.minX < 35)
        #expect(basic.bounds.maxY <= 95 && basic.bounds.minY >= 30)
        #expect(filledSampleCount(basic, in: basic.bounds) > 20)
        // Far outside the glyph bounds must not be inside the clip.
        #expect(!contains(basic, x: 180, y: 50))

        // text-anchor="middle" centers around x=100 -> frame x=110; text-anchor="end" ends near x=100 -> frame x=110.
        let startAnchor = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="100" y="70" font-family="Helvetica" font-size="50" text-anchor="start">MM</text>
                  </clipPath>
                </defs>
                """
        )
        let middleAnchor = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="100" y="70" font-family="Helvetica" font-size="50" text-anchor="middle">MM</text>
                  </clipPath>
                </defs>
                """
        )
        let endAnchor = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="100" y="70" font-family="Helvetica" font-size="50" text-anchor="end">MM</text>
                  </clipPath>
                </defs>
                """
        )
        #expect(startAnchor.bounds.minX > middleAnchor.bounds.minX)
        #expect(middleAnchor.bounds.minX > endAnchor.bounds.minX)
        #expect(abs(middleAnchor.bounds.midX - 110) < 6)
        #expect(endAnchor.bounds.maxX <= 112)

        // <tspan> with dx/dy and explicit x/y shifts the second glyph to a new region.
        let tspanShifted = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="5" y="45" font-family="Helvetica" font-size="35">I<tspan dx="60" dy="35" font-style="italic" font-weight="700">M</tspan></text>
                  </clipPath>
                </defs>
                """
        )
        // First glyph near x in [10..40], y in [30..70]; second glyph shifted +60 right and +35 down -> x > 70, y > 65.
        #expect(filledSampleCount(tspanShifted, in: CGRect(x: 10, y: 30, width: 30, height: 40)) > 0)
        #expect(filledSampleCount(tspanShifted, in: CGRect(x: 70, y: 65, width: 55, height: 45)) > 0)
        // Gap between the two glyphs should be empty.
        #expect(filledSampleCount(tspanShifted, in: CGRect(x: 42, y: 30, width: 20, height: 35)) == 0)
    }

    @Test("font-weight and font-size visibly change glyph clip area")
    func typographyAffectsClipGeometry() throws {
        let regular = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="10" y="70" font-family="Helvetica" font-size="40" font-weight="normal">H</text>
                  </clipPath>
                </defs>
                """
        )
        let boldLarge = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="10" y="70" font-family="Helvetica" font-size="70" font-weight="bold">H</text>
                  </clipPath>
                </defs>
                """
        )
        #expect(boldLarge.bounds.height > regular.bounds.height * 1.4)
        #expect(boldLarge.bounds.width > regular.bounds.width * 1.4)
    }

    @Test(
        "<text> inside <clipPath> honors transform, clipPathUnits='objectBoundingBox', and <use> referencing <text>"
    )
    func textTransformObjectBoundingBoxAndUse() throws {
        // Transform on <text>: translate(80, 0) moves clip right by 80px.
        let untransformed = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="10" y="70" font-family="Helvetica" font-size="50">M</text>
                  </clipPath>
                </defs>
                """
        )
        let translated = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="10" y="70" font-family="Helvetica" font-size="50" transform="translate(80, 0)">M</text>
                  </clipPath>
                </defs>
                """
        )
        #expect(abs((translated.bounds.minX - untransformed.bounds.minX) - 80) < 1)

        // clipPathUnits="objectBoundingBox" scales small text coordinates into frame [10..210, 20..120].
        let obb = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c" clipPathUnits="objectBoundingBox">
                    <text x="0.1" y="0.8" font-family="Helvetica" font-size="0.6" font-weight="bold">H</text>
                  </clipPath>
                </defs>
                """
        )
        #expect(!obb.bounds.isEmpty)
        #expect(obb.bounds.minX >= 25 && obb.bounds.minX < 55)
        #expect(obb.bounds.height > 25 && obb.bounds.height < 85)
        #expect(filledSampleCount(obb, in: obb.bounds) > 20)

        // <use> referencing <text> in <defs> applies <use x, y> and target transform.
        let used = try resolveClip(
            svg: """
                <defs>
                  <text id="glyph" x="10" y="50" font-family="Helvetica" font-size="50" transform="translate(15, 5)">M</text>
                  <clipPath id="c">
                    <use href="#glyph" x="25" y="15"/>
                  </clipPath>
                </defs>
                """
        )
        // Compared to untransformed at (10, 70): x shifted by +15+25=+40, y baseline = 50+5+15=70 (same y).
        #expect(abs((used.bounds.minX - untransformed.bounds.minX) - 40) < 1)
        #expect(abs(used.bounds.maxY - untransformed.bounds.maxY) < 1)
    }

    @Test("hidden <tspan> respects display:none vs visibility:hidden and <text> unions with sibling shapes")
    func tspanVisibilityAndSiblingUnion() throws {
        // Sibling <rect> overlapping <text> must union cleanly with <text>.
        let withSibling = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <rect x="0" y="0" width="40" height="40"/>
                    <text x="20" y="70" font-family="Helvetica" font-size="60" font-weight="bold">H</text>
                  </clipPath>
                </defs>
                """
        )
        // Inside rect only: frame (20, 30)
        #expect(contains(withSibling, x: 20, y: 30))
        // Glyph extends below rect (y > 60)
        #expect(filledSampleCount(withSibling, in: CGRect(x: 30, y: 65, width: 50, height: 30)) > 10)

        // visibility: hidden hides a <tspan> while keeping its advance; display: none removes it from layout.
        let visHidden = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="10" y="70" font-family="Helvetica" font-size="50"><tspan visibility="hidden">WW</tspan><tspan>I</tspan></text>
                  </clipPath>
                </defs>
                """
        )
        let dispNone = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <text x="10" y="70" font-family="Helvetica" font-size="50"><tspan display="none">WW</tspan><tspan>I</tspan></text>
                  </clipPath>
                </defs>
                """
        )
        #expect(!visHidden.bounds.isEmpty)
        #expect(!dispNone.bounds.isEmpty)
        #expect(visHidden.bounds.minX > dispNone.bounds.minX + 40)
    }
}
