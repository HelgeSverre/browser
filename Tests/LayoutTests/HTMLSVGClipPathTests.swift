import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("HTML clip-path: url(#...) SVG <clipPath> transform, visibility, switch, use, and nesting")
struct HTMLSVGClipPathTests {
    private func resolveClip(
        svg: String,
        targetStyle: String = "width: 100px; height: 80px; clip-path: url(#c);"
    ) throws -> (box: Box, clip: BoxClip) {
        let html = """
            <!doctype html>
            <html><body>
            <svg width="0" height="0">\(svg)</svg>
            <div id="target" style="\(targetStyle)"></div>
            </body></html>
            """
        let doc = HTMLParser.parse(html)
        let size = CGSize(width: 200, height: 200)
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
        let target = try #require(
            root.children.first { $0.node["id"] == "target" }
        )
        let clip = try #require(target.clipPath(in: CGRect(x: 10, y: 20, width: 100, height: 80)))
        return (target, clip)
    }

    private func contains(_ clip: BoxClip, x: Double, y: Double) -> Bool {
        let shape = clip.shape
        return shape.path.contains(CGPoint(x: x, y: y), using: shape.evenOdd ? .evenOdd : .winding)
    }

    @Test("<clipPath transform> transforms clip geometry in both userSpaceOnUse and objectBoundingBox")
    func clipPathTransform() throws {
        // userSpaceOnUse: rect [0..20, 0..20] translated by (30, 10) inside frame at (10, 20) -> [40..60, 30..50].
        let (_, userClip) = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c" transform="translate(30, 10)">
                    <rect x="0" y="0" width="20" height="20"/>
                  </clipPath>
                </defs>
                """
        )
        #expect(contains(userClip, x: 50, y: 40))
        #expect(!contains(userClip, x: 20, y: 30))

        // objectBoundingBox: rect [0..0.5, 0..1] translated by (0.5, 0) maps to right half [60..110, 20..100].
        let (_, obbClip) = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c" clipPathUnits="objectBoundingBox" transform="translate(0.5, 0)">
                    <rect x="0" y="0" width="0.5" height="1"/>
                  </clipPath>
                </defs>
                """
        )
        #expect(!contains(obbClip, x: 30, y: 60))
        #expect(contains(obbClip, x: 85, y: 60))
    }

    @Test(
        "display: none, visibility: hidden, and conditional processing (<switch>/requiredExtensions) are honored"
    )
    func clipPathHiddenAndConditionalChildren() throws {
        let (_, clip) = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="c">
                    <rect x="0" y="0" width="20" height="20" display="none"/>
                    <rect x="20" y="0" width="20" height="20" style="display: none"/>
                    <rect x="40" y="0" width="20" height="20" visibility="hidden"/>
                    <rect x="60" y="0" width="20" height="20" requiredExtensions="http://example.invalid/ext"/>
                    <switch>
                      <rect x="0" y="30" width="20" height="20" requiredExtensions="http://example.invalid/ext"/>
                      <rect x="20" y="30" width="20" height="20"/>
                      <rect x="40" y="30" width="20" height="20"/>
                    </switch>
                  </clipPath>
                </defs>
                """
        )
        // Frame origin is (10, 20). All four hidden/failing rects at y=0..20 must be excluded.
        #expect(!contains(clip, x: 20, y: 30))
        #expect(!contains(clip, x: 40, y: 30))
        #expect(!contains(clip, x: 60, y: 30))
        #expect(!contains(clip, x: 80, y: 30))
        // Inside <switch>, only the second rect [20..40, 30..50] -> [30..50, 50..70] passes.
        #expect(!contains(clip, x: 20, y: 60))
        #expect(contains(clip, x: 40, y: 60))
        #expect(!contains(clip, x: 60, y: 60))
    }

    @Test("nested <use> chains and target transforms resolve cleanly and break cycles")
    func nestedUseChainsAndTargetTransforms() throws {
        let (_, clip) = try resolveClip(
            svg: """
                <defs>
                  <rect id="leaf" x="0" y="0" width="20" height="20" transform="translate(5, 0)"/>
                  <use id="mid" href="#leaf" x="10" y="0" transform="translate(0, 5)"/>
                  <use id="cycle" href="#cycle"/>
                  <clipPath id="c">
                    <use href="#mid" x="15" y="10"/>
                    <use href="#cycle"/>
                  </clipPath>
                </defs>
                """
        )
        // Total translation relative to frame (10, 20): x = 5 + 10 + 15 = 30 -> [40..60]; y = 0 + 5 + 10 = 15 -> [35..55].
        #expect(contains(clip, x: 50, y: 45))
        #expect(!contains(clip, x: 20, y: 30))
        #expect(!contains(clip, x: 70, y: 45))
    }

    @Test("nested clip-path='url(#...)' on <clipPath> intersects regions and guards cycles")
    func nestedClipPathIntersectionAndCycles() throws {
        // #outer = [0..60, 0..60], #c = [30..90, 20..80] -> intersection = [30..60, 20..60]
        // In frame (10, 20): [40..70, 40..80].
        let (_, intersected) = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="outer">
                    <rect x="0" y="0" width="60" height="60"/>
                  </clipPath>
                  <clipPath id="c" clip-path="url(#outer)">
                    <rect x="30" y="20" width="60" height="60"/>
                  </clipPath>
                </defs>
                """
        )
        #expect(contains(intersected, x: 55, y: 60))
        #expect(!contains(intersected, x: 25, y: 60))
        #expect(!contains(intersected, x: 80, y: 60))
        #expect(!contains(intersected, x: 55, y: 30))
        #expect(!contains(intersected, x: 55, y: 90))

        // Cyclic clip-path reference terminates safely and keeps #c's own rect [0..40, 0..40] -> [10..50, 20..60].
        let (_, cyclic) = try resolveClip(
            svg: """
                <defs>
                  <clipPath id="a" clip-path="url(#c)">
                    <rect x="0" y="0" width="80" height="80"/>
                  </clipPath>
                  <clipPath id="c" clip-path="url(#a)">
                    <rect x="0" y="0" width="40" height="40"/>
                  </clipPath>
                </defs>
                """
        )
        #expect(contains(cyclic, x: 30, y: 40))
        #expect(!contains(cyclic, x: 70, y: 40))
    }
}
