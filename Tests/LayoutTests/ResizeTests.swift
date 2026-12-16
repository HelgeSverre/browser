import DOM
import Foundation
import Graphics
import HTML
import Layout
import Testing

@Suite struct ResizeTests {
    @Test func resizeMatchesFreshLayout() throws {
        let document = HTMLParser.parse(
            """
            <main>
                <p>Responsive <span>text</span></p>
                <div class="grid"><b>hello there</b><i>example</i></div>
                <aside>Mobile sidebar</aside>
                <a href="end">Link to end</a>
            </main>
            """
        )
        let css = """
            main { width:90vw }
            p {font-size:clamp(12px, 3vw, 28px); line-height:1.2; height:10vh}
            span { font-size:1.8em; display:inline-block; width:25vw }
            .grid { display:grid; grid-template-columns:1fr 1fr; gap:1vw }
            aside { display:none }
            @media (max-width:600px) {
                .grid { display:block }
                aside { display:block; height:12vh }
            }
            """
        let engine = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 800, height: 600),
            images: [:],
            fonts: [:]
        )
        func baselines(_ result: LayoutResult) -> [CGPoint] {
            result.displayList.commands.compactMap { command in
                if case .text(_, _, _, let origin, _) = command { return origin }
                return nil
            }
        }
        for (width, scale) in [
            (720, 1.0), (640, 1), (600, 1), (480, 1), (480, 2), (360, 2), (720, 2), (720, 1),
        ] {
            let size = CGSize(width: width, height: width - 80)
            engine.resize(to: size, scale: scale)
            let resized = engine.paint(scroll: 0)
            let fresh = LayoutEngine.render(document, css: css, viewport: size, scale: scale)
            #expect(resized.frames == fresh.frames)
            #expect(resized.contentHeight == fresh.contentHeight)
            #expect(resized.links.map(\.rect) == fresh.links.map(\.rect))
            #expect(baselines(resized) == baselines(fresh))
        }
    }
}
