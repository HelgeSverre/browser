import CoreGraphics
import DOM
import HTML
import Testing

@testable import Layout

@Suite("Observed frame geometry")
struct ObservedGeometryTests {
    @Test func publishesRealFramesAndSkipsInternalGeometryQueries() throws {
        let node = HTMLParser.parse(
            "<section id='start'>Words</section><iframe style='width:8px;height:8px;display:block'></iframe>"
        )
        let viewport = CGSize(width: 90, height: 40)
        var frames: [CGSize] = []
        var embeddedPaints = 0
        let engine = layout(
            node,
            css: "body { margin:0; height:200px }",
            viewport: viewport,
            embeddedContentProvider: { _, _, _, _ in
                embeddedPaints += 1
                return nil
            },
            didPaint: { size, _ in frames.append(size) }
        )
        _ = engine.scrollOffset(forFragment: "start")
        let selection = try #require(engine.selectAllText())
        #expect(frames.isEmpty)
        #expect(embeddedPaints == 0)

        _ = engine.paint(scroll: 0)
        _ = engine.paint(scroll: 10, canvasHeight: 240)
        #expect(frames == [viewport, viewport])
        #expect(embeddedPaints == 2)

        let resized = CGSize(width: 110, height: 50)
        engine.resize(to: resized)
        _ = engine.paint(scroll: 0, selection: selection, palette: .fallback)
        #expect(frames == [viewport, viewport, resized])
    }

    @Test func ancestorClipsAreIndependentOfTheViewportAndFollowFixedPositioning() throws {
        let document = HTMLParser.parse(
            """
            <section id="outer">
                <div id="inner"><div id="regular"></div></div>
                <div id="fixed"></div>
                <div id="disjoint"><div id="empty"></div></div>
                <div id="edge"><div id="touching"></div></div>
            </section>
            """
        )
        let css = """
            body { margin:0 }
            #outer { position:absolute; left:110px; top:20px; width:40px; height:30px;
                     overflow:hidden; clip-path:inset(-5px) }
            #inner { position:relative; top:3px; width:32px; height:15px; clip-path:inset(1px) }
            #regular { width:20px; height:8px }
            #fixed { position:fixed; left:112px; top:16px; width:4px; height:4px }
            #disjoint { position:absolute; left:60px; width:10px; height:10px; overflow:hidden }
            #empty, #touching { width:5px; height:5px }
            #edge { position:absolute; left:15px; top:0; width:10px; height:10px; clip-path:inset(0 50%) }
            """
        let viewport = CGSize(width: 100, height: 65)
        let engine = layout(document, css: css, viewport: viewport, didPaint: { _, _ in })
        let result = engine.paint(scroll: 10)
        func id(_ name: String) throws -> ObjectIdentifier {
            ObjectIdentifier(try #require(document.descendants.first { $0["id"] == name }))
        }
        let outer = try id("outer")
        let inner = try id("inner")
        let regular = try id("regular")
        let fixed = try id("fixed")
        let empty = try id("empty")
        let touching = try id("touching")

        #expect(result.ancestorClips[outer] == nil)
        #expect(result.ancestorClips[inner] == CGRect(x: 110, y: 10, width: 40, height: 30))
        #expect(result.ancestorClips[regular] == CGRect(x: 111, y: 14, width: 30, height: 13))
        #expect(result.ancestorClips[fixed] == CGRect(x: 105, y: 5, width: 50, height: 40))
        #expect(result.ancestorClips[empty] == .null)
        #expect(result.ancestorClips[touching] == CGRect(x: 130, y: 10, width: 0, height: 10))
        #expect(result.frames[fixed] == CGRect(x: 112, y: 16, width: 4, height: 4))
        #expect(result.frames[regular] == CGRect(x: 110, y: 13, width: 20, height: 8))
        #expect(layout(document, css: css, viewport: viewport).paint(scroll: 10).ancestorClips.isEmpty)
    }

    @Test func overflowOfATableClipsItsCellsButNotItsCaptions() throws {
        let document = HTMLParser.parse(
            "<table><caption><p></p></caption><tr><td><div></div></table>"
        )
        let css = """
            body, p { margin:0 }
            table { width:50px; table-layout:fixed; border-spacing:0; overflow:hidden }
            p { height:10px }
            td { padding:0 }
            div { width:90px; height:20px }
            """
        let engine = layout(
            document,
            css: css,
            viewport: CGSize(width: 100, height: 100),
            didPaint: { _, _ in }
        )
        let result = engine.paint(scroll: 0)
        func clip(_ tag: String) throws -> CGRect? {
            result.ancestorClips[ObjectIdentifier(try #require(document.descendants.first { $0.tag == tag }))]
        }
        #expect(try clip("p") == nil)
        #expect(try clip("div") == CGRect(x: 0, y: 10, width: 50, height: 20))
    }

    @Test func observedInlineBoundsUnionWrappedFragmentsBeforeClipping() throws {
        let document = HTMLParser.parse(
            """
            <section><p><span id="outer"><span id="inner">ab cd ef gh</span></span></p></section>
            """
        )
        let engine = layout(
            document,
            css: """
                body { margin:0; font:12px/16px monospace }
                section { width:30px; height:18px; overflow:hidden }
                p { margin:0 }
                """,
            viewport: CGSize(width: 120, height: 100),
            didPaint: { _, _ in }
        )
        let result = engine.paint(scroll: 0)
        let outer = try #require(document.descendants.first { $0["id"] == "outer" })
        let inner = try #require(document.descendants.first { $0["id"] == "inner" })
        let innerBounds = try #require(result.frames[ObjectIdentifier(inner)])
        #expect(innerBounds.width > 0)
        #expect(innerBounds.height == 64)
        #expect(result.frames[ObjectIdentifier(outer)] == innerBounds)
        #expect(result.ancestorClips[ObjectIdentifier(inner)] == CGRect(x: 0, y: 0, width: 30, height: 18))
    }

    @Test func viewportOverflowPropagationAndAbsoluteContainingBlockClipping() throws {
        let document = HTMLParser.parse(
            """
            <div id="static-clip"><div id="escaped"></div></div>
            <div id="cb-clip"><div id="contained"></div></div>
            """
        )
        let engine = layout(
            document,
            css: """
                html, body { margin:0; overflow:hidden }
                #static-clip { width:100px; height:0; overflow:hidden }
                #escaped { position:absolute; left:10px; top:10px; width:40px; height:30px; background:green }
                #cb-clip { position:relative; width:100px; height:20px; overflow:hidden }
                #contained { position:absolute; left:0; top:0; width:40px; height:50px; background:blue }
                """,
            viewport: CGSize(width: 200, height: 150),
            didPaint: { _, _ in }
        )
        let result = engine.paint(scroll: 0)
        let escaped = try #require(document.descendants.first { $0["id"] == "escaped" })
        let contained = try #require(document.descendants.first { $0["id"] == "contained" })
        let escapedID = ObjectIdentifier(escaped)
        let containedID = ObjectIdentifier(contained)

        // Escaped absolute box is hit-testable and not clipped by the 0-height static or root/body overflow.
        #expect(result.hitRegions.last { $0.contains(CGPoint(x: 20, y: 20)) }?.nodeID == escapedID)
        // Contained absolute box is still clipped to its positioned containing block (height 20).
        #expect(result.hitRegions.last { $0.contains(CGPoint(x: 5, y: 10)) }?.nodeID == containedID)
        #expect(result.hitRegions.last { $0.contains(CGPoint(x: 5, y: 35)) }?.nodeID != containedID)
    }

    private func layout(
        _ document: Node,
        css: String,
        viewport: CGSize,
        embeddedContentProvider: LayoutEngine.EmbeddedContentProvider? = nil,
        didPaint: ((CGSize, LayoutResult) -> Void)? = nil
    ) -> LayoutEngine {
        let engine = LayoutEngine(
            document,
            sheet: LayoutEngine.styleSheet(css: css, scriptingEnabled: true, viewportWidth: viewport.width),
            viewport: viewport,
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            embeddedContentProvider: embeddedContentProvider
        )
        engine.paintObserver = { didPaint }
        return engine
    }
}
