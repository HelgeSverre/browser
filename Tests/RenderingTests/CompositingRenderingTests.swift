import CoreGraphics
import HTML
import Layout
import Metal
import Rendering
import Testing

@Suite("Stacking, visibility and masks")
struct CompositingRenderingTests {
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
        try expectReds(
            "mask-image:linear-gradient(to right, black 50%, transparent 50%); transform:rotate(90deg)",
            [(20, 10, 1), (20, 30, 0)]
        )
    }

    @Test("Scroll recordings keep levels and masks in place")
    func scrollRecording() throws {
        let row = """
            <section><div class=back></div><div class=mask></div><div class=hidden><p></p></div></section>
            """
        let engine = LayoutEngine(
            HTMLParser.parse(String(repeating: row, count: 40)),
            css: """
                body { margin:0; background:yellow } p { margin:0; height:20px; visibility:visible }
                section { position:relative; height:100px } div { height:20px; background:cyan }
                .back { position:absolute; z-index:-1; width:30px; height:90px; background:red }
                .hidden { visibility:hidden }
                .mask { mask-image:linear-gradient(to right, black, transparent) } p { background:blue }
                """,
            viewport: CGSize(width: 60, height: 200),
            images: [:],
            fonts: [:]
        )
        let (snapshot, _) = try #require(engine.scrollSnapshot(near: 0, palette: .fallback))
        for offset in [0.0, 30, 950, 3800] {
            let recorded = try SoftwareRenderer.render(try #require(snapshot.displayList(at: offset)))
            let fresh = try SoftwareRenderer.render(engine.paint(scroll: offset).displayList)
            #expect(rgbaBytes(recorded) == rgbaBytes(fresh))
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
}
