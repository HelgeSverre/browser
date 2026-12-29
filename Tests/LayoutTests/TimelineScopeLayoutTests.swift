import Foundation
import HTML
import Testing

@testable import CSS
@testable import DOM
@testable import Layout

struct TimelineScopeLayoutTests {
    private func opacity(_ html: String, scope: String, scroll: Double = 100) throws -> Double {
        let document = HTMLParser.parse("<main>\(html)</main><div style='height:600px'></div>")
        let target = try #require(document.descendants.first { $0["id"] == "target" })
        let offsets = ElementScrollOffsets()
        for node in document.descendants where node["class"] == "scroller" {
            offsets[node] = CGPoint(x: 0, y: 50)
        }
        let sheet = LayoutEngine.styleSheet(
            css: """
                body { margin: 0 }
                main { timeline-scope: \(scope) }
                section { timeline-scope: --track }
                .scroller { height:100px; overflow:auto; scroll-timeline: --track y }
                .scroller div { height:200px }
                .subject { position:absolute; top:150px; width:40px; height:100px; view-timeline: --track y }
                @keyframes fade { from { opacity:0 } to { opacity:1 } }
                #target { opacity:0.9; animation: fade linear; animation-timeline: --track }
                """,
            scriptingEnabled: false,
            viewportWidth: 200
        )
        let timeline = DocumentTimeline(now: { .now })
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: CGSize(width: 200, height: 200),
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: offsets
        )
        let layout = LayoutEngine(prepared, timeline: timeline)
        layout.refreshScrollTimelines(scroll: scroll)
        let style = timeline.computedStyle(for: target, pseudo: nil, base: ["opacity": "0.9"])
        return try #require(style["opacity"].flatMap(Double.init))
    }

    private let target = "<div id='target'></div>"
    private let view = "<div class='subject'></div>"
    private let scroller = "<div class='scroller'><div></div></div>"

    @Test func siblingAndCousinSources() throws {
        #expect(try opacity(target + scroller, scope: "--other, --track") == 0.5)
        // Cover starts at -50 and ends at 250, so offset 25 is one quarter.
        #expect(try opacity("<div>\(view)</div><div>\(target)</div>", scope: "all", scroll: 25) == 0.25)
        #expect(try opacity(view + target, scope: "--other") == 0.9)
        #expect(try opacity(target + scroller, scope: "none") == 0.9)
    }

    @Test func nestedAndAmbiguousScopes() throws {
        #expect(try opacity(scroller + "<section>\(target)</section>", scope: "all") == 0.9)
        #expect(try opacity("<section>\(view)</section>" + scroller + target, scope: "all") == 0.5)
        #expect(
            try opacity(scroller + "<section>\(target)\(view)</section>", scope: "all", scroll: 25) == 0.25
        )
        #expect(try opacity(scroller + target + view, scope: "--track") == 0.9)
    }
}
