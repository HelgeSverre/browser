import CoreGraphics
import DOM
import HTML
import Testing

@testable import Layout

@Suite("Scroll anchoring")
struct ScrollAnchoringTests {
    private let viewportSize = CGSize(width: 320, height: 200)

    private func makeLayout(_ document: Node, css: String) -> LayoutEngine {
        LayoutEngine(document, css: css, viewport: viewportSize, images: [:], fonts: [:])
    }

    @Test("Inserting or growing content above the viewport adjusts scroll by delta y")
    func adjustsScrollWhenContentAboveChanges() throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html><body>
              <div id="top"></div>
              <div id="anchor"></div>
              <div id="tail"></div>
            </body>
            """
        )
        let css = """
            body { margin: 0; }
            #top { height: 200px; }
            #anchor { height: 100px; }
            #tail { height: 500px; }
            """
        let before = makeLayout(document, css: css)
        let viewport = LayoutViewport(size: viewportSize, scroll: 220, scale: 1)
        let anchor = try #require(before.scrollAnchor(in: viewport))
        #expect(anchor.node?["id"] == "anchor")
        #expect(anchor.offsetY == 200)

        // Grow content above by 80px -> scroll adjusts from 220 to 300.
        let grown = makeLayout(
            document,
            css: """
                body { margin: 0; }
                #top { height: 280px; }
                #anchor { height: 100px; }
                #tail { height: 500px; }
                """
        )
        #expect(grown.anchoredScrollOffset(for: anchor, from: 220, viewportHeight: 200) == 300)

        // Shrink content above by 120px -> scroll adjusts from 220 to 100.
        let shrunk = makeLayout(
            document,
            css: """
                body { margin: 0; }
                #top { height: 80px; }
                #anchor { height: 100px; }
                #tail { height: 500px; }
                """
        )
        #expect(shrunk.anchoredScrollOffset(for: anchor, from: 220, viewportHeight: 200) == 100)

        // Clamp adjusted scroll to [0, maxScroll].
        let collapsed = makeLayout(
            document,
            css: """
                body { margin: 0; }
                #top { height: 0; }
                #anchor { height: 40px; }
                #tail { height: 0; }
                """
        )
        #expect(collapsed.anchoredScrollOffset(for: anchor, from: 220, viewportHeight: 200) == 0)
    }

    @Test("overflow-anchor: none suppresses anchoring on root, body, or ancestor subtree")
    func respectsOverflowAnchorNone() throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html><body>
              <div id="top"></div>
              <div id="excluded"><div id="inner"></div></div>
              <div id="eligible"></div>
              <div id="tail"></div>
            </body>
            """
        )
        let baseCSS = """
            body { margin: 0; }
            #top { height: 150px; }
            #excluded { overflow-anchor: none; height: 100px; }
            #inner { height: 80px; }
            #eligible { height: 80px; }
            #tail { height: 500px; }
            """
        let subtreeLayout = makeLayout(document, css: baseCSS)
        let viewport = LayoutViewport(size: viewportSize, scroll: 160, scale: 1)
        let anchor = try #require(subtreeLayout.scrollAnchor(in: viewport))
        #expect(anchor.node?["id"] == "eligible")

        let rootDisabled = makeLayout(document, css: "html { overflow-anchor: none; } \(baseCSS)")
        #expect(rootDisabled.scrollAnchor(in: viewport) == nil)
        #expect(rootDisabled.anchoredScrollOffset(for: anchor, from: 160, viewportHeight: 200) == 160)

        let bodyDisabled = makeLayout(document, css: "body { overflow-anchor: none; } \(baseCSS)")
        #expect(bodyDisabled.scrollAnchor(in: viewport) == nil)
        #expect(bodyDisabled.anchoredScrollOffset(for: anchor, from: 160, viewportHeight: 200) == 160)
    }

    @Test("scroll == 0 selects no anchor and fixed/sticky elements are skipped")
    func skipsZeroScrollAndFixedOrStickyBoxes() throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html><body>
              <div id="fixed"></div>
              <div id="sticky"></div>
              <div id="spacer"></div>
              <div id="content"></div>
              <div id="tail"></div>
            </body>
            """
        )
        let css = """
            body { margin: 0; }
            #fixed { position: fixed; top: 0; left: 0; width: 320px; height: 200px; }
            #sticky { position: sticky; top: 0; height: 200px; }
            #spacer { height: 10px; }
            #content { height: 100px; }
            #tail { height: 500px; }
            """
        let layout = makeLayout(document, css: css)
        #expect(layout.scrollAnchor(in: LayoutViewport(size: viewportSize, scroll: 0, scale: 1)) == nil)

        let anchor = try #require(
            layout.scrollAnchor(in: LayoutViewport(size: viewportSize, scroll: 220, scale: 1))
        )
        #expect(anchor.node?["id"] == "content")
        #expect(layout.anchoredScrollOffset(for: anchor, from: 0, viewportHeight: 200) == 0)
    }
}
