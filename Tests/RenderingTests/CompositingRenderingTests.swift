import CoreGraphics
import HTML
import Layout
import Metal
import Rendering
import Testing

@Suite("Stacking and visibility")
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

    private static let renderers = MTLCreateSystemDefaultDevice() == nil ? [false] : [false, true]

    @Test("Scroll recordings keep levels in place")
    func scrollRecording() throws {
        let row = """
            <section><div class=back></div><div class=hidden><p></p></div></section>
            """
        let engine = LayoutEngine(
            HTMLParser.parse(String(repeating: row, count: 40)),
            css: """
                body { margin:0; background:yellow } p { margin:0; height:20px; visibility:visible }
                section { position:relative; height:100px } div { height:20px; background:cyan }
                .back { position:absolute; z-index:-1; width:30px; height:90px; background:red }
                .hidden { visibility:hidden }
                p { background:blue }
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
