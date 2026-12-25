import CoreGraphics
import HTML
import Layout
import Rendering
import Testing

@Suite("Stacking")
struct CompositingRenderingTests {
    @Test("Scroll recordings keep levels in place")
    func scrollRecording() throws {
        let row = """
            <section><div class=back></div><p></p></section>
            """
        let engine = LayoutEngine(
            HTMLParser.parse(String(repeating: row, count: 40)),
            css: """
                body { margin:0; background:yellow } p { margin:0; height:20px; }
                section { position:relative; height:100px } div { height:20px; background:cyan }
                .back { position:absolute; z-index:-1; width:30px; height:90px; background:red }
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
}
