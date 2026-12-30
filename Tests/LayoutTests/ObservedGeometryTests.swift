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
        let rects = try #require(engine.clientBoxes(scroll: 0)[ObjectIdentifier(inner)]?.rects)
        #expect(rects.map(\.minY) == [1, 17, 33, 49])
        #expect(rects.allSatisfy { $0.height == 14 })
        #expect(innerBounds == rects.reduce(CGRect.null) { $0.union($1) })
        #expect(innerBounds.height == 62)
        let paragraph = try #require(document.descendants.first { $0.tag == "p" })
        #expect(result.frames[ObjectIdentifier(paragraph)]?.height == 64)
        #expect(result.frames[ObjectIdentifier(outer)] == innerBounds)
        #expect(result.ancestorClips[ObjectIdentifier(inner)] == CGRect(x: 0, y: 0, width: 30, height: 18))
    }

    @Test(
        "An inline spanning text and an inline-block keeps its own font edges",
        arguments: [20, 32],
        [false, true]
    )
    func observedInlineAroundAtomicChild(height: Int, shifted: Bool) throws {
        let document = HTMLParser.parse("<!doctype html><div>x<u>word<b></b></u><s>after</s></div>")
        let engine = layout(
            document,
            css: """
                body { margin:0; width:200px; font:10px/20px Menlo }
                u { \(shifted ? "position:relative; top:5px; left:25%" : "") }
                b { display:inline-block; width:30px; height:\(height)px; vertical-align:top }
                """,
            viewport: CGSize(width: 300, height: 100),
            didPaint: { _, _ in }
        )
        let result = engine.paint(scroll: 0)
        let boxes = engine.clientBoxes(scroll: 0)
        func id(_ tag: String) throws -> ObjectIdentifier {
            ObjectIdentifier(try #require(document.descendants.first { $0.tag == tag }))
        }
        let parent = try id("u")
        let child = try id("b")
        let rects = try #require(boxes[parent]?.rects)
        try #require(rects.count == 1)
        let text = rects[0]
        let block = try #require(boxes[child]?.rects.first)
        let sibling = try #require(boxes[id("s")]?.rects.first)
        #expect(text.minY == sibling.minY + (shifted ? 5 : 0))
        #expect(text.height == sibling.height)
        #expect(abs(text.maxX - block.maxX) < 0.02)
        #expect(block.minY == (shifted ? 5 : 0))
        #expect(block.size == CGSize(width: 30, height: height))
        #expect(result.frames[parent] == text)
        #expect(result.frames[child] == block)
        let point = CGPoint(x: block.midX, y: block.maxY - 1)
        #expect(result.hitRegions.last { $0.contains(point) }?.nodeID == child)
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

    @Test func lowStackStopsPaintEarlyRecordsFlagAndReportsOnce() throws {
        let document = HTMLParser.parse(
            """
            <div id="outer">
                <div id="first"></div>
                <div id="second"><div id="deep"></div></div>
            </div>
            """
        )
        let css = """
            body { margin: 0 }
            #outer { width: 100px; height: 80px }
            #first, #second, #deep { width: 40px; height: 20px }
            """
        let viewport = CGSize(width: 120, height: 100)
        let outerID = ObjectIdentifier(try #require(document.descendants.first { $0["id"] == "outer" }))
        let deepID = ObjectIdentifier(try #require(document.descendants.first { $0["id"] == "deep" }))

        let normalEngine = layout(document, css: css, viewport: viewport)
        var normalDiagnostics: [String] = []
        let normal = normalEngine.paint(
            scroll: 0,
            hasStackSpace: { true },
            reportLowStack: { normalDiagnostics.append($0) }
        )
        #expect(!normal.stoppedForLowStack)
        #expect(normalDiagnostics.isEmpty)
        #expect(normal.frames[outerID] != nil)
        #expect(normal.frames[deepID] != nil)

        let exhaustedEngine = layout(document, css: css, viewport: viewport)
        var exhaustedDiagnostics: [String] = []
        let exhausted = exhaustedEngine.paint(
            scroll: 0,
            hasStackSpace: { false },
            reportLowStack: { exhaustedDiagnostics.append($0) }
        )
        #expect(exhausted.stoppedForLowStack)
        #expect(exhaustedDiagnostics.count == 1)
        #expect(exhaustedDiagnostics[0].contains("PaintPass"))
        #expect(exhaustedDiagnostics[0].lowercased().contains("stack"))
        #expect(exhausted.frames[outerID] == nil)

        // Allow root -> html -> body -> #outer (4 visits), then exhaust stack before #deep.
        let partialEngine = layout(document, css: css, viewport: viewport)
        var remainingVisits = 4
        var partialDiagnostics: [String] = []
        let partial = partialEngine.paint(
            scroll: 0,
            hasStackSpace: {
                guard remainingVisits > 0 else { return false }
                remainingVisits -= 1
                return true
            },
            reportLowStack: { partialDiagnostics.append($0) }
        )
        #expect(partial.stoppedForLowStack)
        #expect(partialDiagnostics.count == 1)
        #expect(partial.frames[outerID] != nil)
        #expect(partial.frames[deepID] == nil)

        // Normal scroll-snapshot bailout must not set stoppedForLowStack or emit a diagnostic.
        let recording = ScrollSnapshot.Recording(size: viewport, viewport: viewport, scroll: 0)
        recording.supported = false
        var snapshotDiagnostics: [String] = []
        let unsupported = normalEngine.engine.paint(
            normalEngine.root,
            scroll: 0,
            scale: 1,
            candidates: [],
            embeddedContentProvider: nil,
            recording: recording,
            hasStackSpace: { false },
            reportLowStack: { snapshotDiagnostics.append($0) }
        )
        #expect(!unsupported.stoppedForLowStack)
        #expect(snapshotDiagnostics.isEmpty)
    }

    @Test func cssResizeEligibilityLogicalAxesAndGripGeometry() throws {
        let document = HTMLParser.parse(
            """
            <textarea id="ta"></textarea>
            <textarea id="ta-none"></textarea>
            <div id="visible"></div>
            <div id="auto"></div>
            <div id="hidden"></div>
            <div id="scroll"></div>
            <div id="block-h"></div>
            <div id="inline-h"></div>
            <div id="block-v"></div>
            <div id="inline-v"></div>
            <div id="rtl"></div>
            <div id="content-box"></div>
            """
        )
        let css = """
            body { margin: 0 }
            #ta { width: 80px; height: 40px; border: 0; padding: 0; overflow: visible }
            #ta-none { width: 80px; height: 40px; resize: none }
            #visible { width: 80px; height: 40px; overflow: visible; resize: both }
            #auto { width: 80px; height: 40px; overflow: auto; resize: both;
                    min-width: 50px; max-width: 120px; min-height: 20px; max-height: 70px }
            #hidden { width: 80px; height: 40px; overflow: hidden; resize: horizontal }
            #scroll { width: 80px; height: 40px; overflow: scroll; resize: vertical }
            #block-h { width: 80px; height: 40px; overflow: auto; resize: block }
            #inline-h { width: 80px; height: 40px; overflow: auto; resize: inline }
            #block-v { width: 80px; height: 40px; overflow: auto; writing-mode: vertical-rl; resize: block }
            #inline-v { width: 80px; height: 40px; overflow: auto; writing-mode: vertical-rl; resize: inline }
            #rtl { width: 80px; height: 40px; overflow: auto; direction: rtl; resize: both }
            #content-box { width: 80px; height: 40px; padding: 5px; border: 2px solid black;
                           box-sizing: content-box; overflow: auto; resize: both }
            """
        let viewport = CGSize(width: 240, height: 800)
        let engine = layout(document, css: css, viewport: viewport)
        let handles = engine.resizeHandles(in: viewport)
        let byID = Dictionary(
            uniqueKeysWithValues: document.descendants.compactMap { node in
                node["id"].map { (ObjectIdentifier(node), $0) }
            }
        )
        let handleByName = Dictionary(
            uniqueKeysWithValues: handles.compactMap { handle in
                byID[handle.nodeID].map { ($0, handle) }
            }
        )

        #expect(handleByName["ta"] != nil)
        #expect(handleByName["ta"]?.horizontal == true)
        #expect(handleByName["ta"]?.vertical == true)
        #expect(handleByName["ta"]?.cursor == "nwse-resize")
        #expect(handleByName["ta-none"] == nil)
        #expect(handleByName["visible"] == nil)

        let auto = try #require(handleByName["auto"])
        #expect(auto.horizontal && auto.vertical)
        #expect(auto.cursor == "nwse-resize")
        #expect(auto.rect.width == ResizeHandle.gripSize && auto.rect.height == ResizeHandle.gripSize)
        #expect(handleByName["hidden"]?.horizontal == true && handleByName["hidden"]?.vertical == false)
        #expect(handleByName["hidden"]?.cursor == "ew-resize")
        #expect(handleByName["scroll"]?.horizontal == false && handleByName["scroll"]?.vertical == true)
        #expect(handleByName["scroll"]?.cursor == "ns-resize")

        // Logical block/inline axes flip in vertical writing modes.
        #expect(handleByName["block-h"]?.horizontal == false && handleByName["block-h"]?.vertical == true)
        #expect(handleByName["inline-h"]?.horizontal == true && handleByName["inline-h"]?.vertical == false)
        #expect(handleByName["block-v"]?.horizontal == true && handleByName["block-v"]?.vertical == false)
        #expect(handleByName["inline-v"]?.horizontal == false && handleByName["inline-v"]?.vertical == true)

        // RTL places the grip at bottom-left with nesw-resize cursor and inverted horizontal drag delta.
        let rtl = try #require(handleByName["rtl"])
        #expect(rtl.isRTL)
        #expect(rtl.cursor == "nesw-resize")
        #expect(rtl.rect.minX == 0)
        let rtlGrown = rtl.resizedBorderSize(from: rtl.borderSize, delta: CGSize(width: -20, height: 15))
        #expect(rtlGrown == CGSize(width: 100, height: 55))

        // Min/max clamping and axis locking.
        #expect(
            auto.resizedBorderSize(from: auto.borderSize, delta: CGSize(width: 100, height: 100))
                == CGSize(width: 120, height: 70)
        )
        #expect(
            auto.resizedBorderSize(from: auto.borderSize, delta: CGSize(width: -100, height: -100))
                == CGSize(width: 50, height: 20)
        )

        // Content-box converts dragged border size back to content px and clamps non-negative.
        let contentBox = try #require(handleByName["content-box"])
        let contentInline = contentBox.inlineStyleSize(for: CGSize(width: 104, height: 64))
        #expect(contentInline.width == 90 && contentInline.height == 50)
        let contentClamped = contentBox.resizedBorderSize(
            from: contentBox.borderSize,
            delta: CGSize(width: -500, height: -500)
        )
        #expect(contentClamped == contentBox.extras)

        // Hit-testing matches corner grip, misses interior, and tracks scroll offset.
        let gripCenter = CGPoint(x: auto.rect.midX, y: auto.rect.midY)
        #expect(engine.resizeHandleTarget(at: gripCenter, in: viewport)?.nodeID == auto.nodeID)
        #expect(
            engine.resizeHandleTarget(
                at: CGPoint(x: auto.rect.minX - 20, y: auto.rect.minY - 10),
                in: viewport
            ) == nil
        )
        let scrolled = CGPoint(x: auto.rect.midX, y: auto.rect.midY - 30)
        #expect(engine.resizeHandleTarget(at: scrolled, in: viewport, scroll: 30)?.nodeID == auto.nodeID)

        // Paint emits diagonal grip images only for eligible boxes.
        let painted = engine.paint(scroll: 0)
        let gripImages = painted.displayList.commands.filter {
            if case .image = $0 { return true }
            return false
        }
        #expect(gripImages.count == handles.count)

        let noneDoc = HTMLParser.parse(
            "<div style='width:80px;height:40px;overflow:visible;resize:both'></div>"
        )
        let noneEngine = layout(noneDoc, css: "body { margin:0 }", viewport: viewport)
        let nonePainted = noneEngine.paint(scroll: 0)
        let noneImages = nonePainted.displayList.commands.filter {
            if case .image = $0 { return true }
            return false
        }
        #expect(noneImages.isEmpty)

        // Inline style updater preserves unrelated declarations (including semicolons in url()).
        let updated = ResizeHandle.updatingInlineStyle(
            "color: red; background: url(data:image/svg+xml;utf8,<svg/>); width: 50px; height: 25px",
            width: 120,
            height: nil
        )
        #expect(
            updated
                == "color: red; background: url(data:image/svg+xml;utf8,<svg/>); height: 25px; width: 120px"
        )

        // Fixed resizable descendants survive an offscreen/clipped ancestor, and bypassed
        // absolute boxes use their attachment origin instead of the scroller's content origin.
        let fixedDoc = HTMLParser.parse(
            """
            <div style="overflow:hidden;height:0">
              <div style="height:20px">
                <textarea id="fixed-ta" style="position:fixed;left:10px;top:10px;width:80px;height:40px;resize:both"></textarea>
              </div>
            </div>
            <section style="position:relative;width:200px;height:120px">
              <div id="scroller" style="overflow:auto;width:100px;height:40px">
                <div style="height:200px">
                  <div id="bypass" style="position:absolute;left:20px;top:30px;width:60px;height:30px;overflow:auto;resize:both"></div>
                </div>
              </div>
            </section>
            """
        )
        let fixedEngine = layout(
            fixedDoc,
            css: "body { margin:0 }",
            viewport: CGSize(width: 240, height: 200)
        )
        let scrollerID = try #require(
            fixedDoc.descendants.first { $0["id"] == "scroller" }.map(ObjectIdentifier.init)
        )
        _ = fixedEngine.paint(scroll: 0)
        _ = fixedEngine.scroll(at: scrollerID, by: CGVector(dx: 0, dy: 40))
        let fixedHandles = fixedEngine.resizeHandles(in: CGSize(width: 240, height: 200))
        let fixedID = try #require(
            fixedDoc.descendants.first { $0["id"] == "fixed-ta" }.map(ObjectIdentifier.init)
        )
        let bypassID = try #require(
            fixedDoc.descendants.first { $0["id"] == "bypass" }.map(ObjectIdentifier.init)
        )
        #expect(fixedHandles.contains { $0.nodeID == fixedID && $0.isFixed })
        let bypassHandle = try #require(fixedHandles.first { $0.nodeID == bypassID })
        // Bypassed absolute box sits at left:20, top:30 (unscrolled by #scroller), width:60, height:30.
        #expect(bypassHandle.rect.maxX == 80)
        #expect(bypassHandle.rect.maxY == 60)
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

    @Test("overflow-clip-margin updates recorded overflow clips for overflow: clip only")
    func overflowClipMarginGeometry() throws {
        let document = HTMLParser.parse(
            """
            <div id="pad"><div class="child"></div></div>
            <div id="content"><div class="child"></div></div>
            <div id="border"><div class="child"></div></div>
            <div id="neg"><div class="child"></div></div>
            <div id="hidden"><div class="child"></div></div>
            <div id="xaxis"><div class="child"></div></div>
            <div id="calc"><div class="child"></div></div>
            """
        )
        let css = """
            body { margin: 0 }
            div { position: absolute; left: 20px; top: 20px; width: 40px; height: 20px;
                  padding: 5px; border: 5px solid black; }
            #pad { overflow: clip; overflow-clip-margin: 10px }
            #content { overflow: clip; overflow-clip-margin: content-box }
            #border { overflow: clip; overflow-clip-margin: border-box 5px }
            #neg { overflow: clip; overflow-clip-margin: -10px }
            #hidden { overflow: hidden; overflow-clip-margin: 15px }
            #xaxis { overflow-x: clip; overflow-y: visible; overflow-clip-margin: 8px }
            #calc { overflow: clip; overflow-clip-margin: calc(10vw - 5px) }
            .child { position: static; width: 10px; height: 10px }
            """
        let engine = layout(document, css: css, viewport: CGSize(width: 200, height: 200))
        func clip(for id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            func find(_ box: Box) -> Box? {
                if box.node === node { return box }
                for child in box.children {
                    if let hit = find(child) { return hit }
                }
                return nil
            }
            let box = try #require(find(engine.root))
            return box.overflowClip(in: CGRect(x: 20, y: 20, width: 60, height: 40))
        }

        // Frame [20, 80) x [20, 60), border 5 -> padding [25, 75) x [25, 55), content [30, 70) x [30, 50).
        #expect(try clip(for: "pad") == CGRect(x: 15, y: 15, width: 70, height: 50))
        #expect(try clip(for: "content") == CGRect(x: 30, y: 30, width: 40, height: 20))
        #expect(try clip(for: "border") == CGRect(x: 15, y: 15, width: 70, height: 50))
        #expect(try clip(for: "neg") == CGRect(x: 25, y: 25, width: 50, height: 30))
        #expect(try clip(for: "hidden") == CGRect(x: 25, y: 25, width: 50, height: 30))
        let xAxis = try clip(for: "xaxis")
        #expect(xAxis.minX == 17 && xAxis.maxX == 83 && xAxis.minY == CGRect.infinite.minY)
        // Viewport width is 200px, so calc(10vw - 5px) resolves to 15px (must not be rejected against .zero).
        #expect(try clip(for: "calc") == CGRect(x: 10, y: 10, width: 80, height: 60))
    }
}
