import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Layout
import Synchronization
import Testing

@Suite("Dynamic selector invalidation")
struct UserActionInvalidationTests {
    @Test func layoutCreatedDuringScriptHandlesFirstAndSubsequentInput() throws {
        let document = HTMLParser.parse("<section><span>child</span></section>")
        let section = try #require(document.descendants.first { $0.tag == "section" })
        let viewport = CGSize(width: 120, height: 80)
        let sheet = LayoutEngine.styleSheet(
            css: "@media (min-width: 100px) { section:hover span::before { content: 'shown' } }",
            scriptingEnabled: true,
            viewport: viewport
        )
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: viewport,
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets()
        )
        let timeline = DocumentTimeline()
        var result: LayoutEngine?
        timeline.withScriptTime { result = LayoutEngine(prepared, timeline: timeline) }
        let engine = try #require(result)
        _ = engine.paint(scroll: 0)
        section.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        #expect(textColor(named: "shown", in: engine.paint(scroll: 0).displayList.commands) != nil)
        section.userActionState.remove(.hover)
        #expect(engine.updateUserActions(.hover))
        #expect(textColor(named: "shown", in: engine.paint(scroll: 0).displayList.commands) == nil)
    }

    @Test func paintOnlyActionStylesMatchFreshLayout() throws {
        let document = HTMLParser.parse("<button>control</button><p>copy</p>")
        let control = try #require(document.descendants.first { $0.tag == "button" })
        let engine = LayoutEngine(
            document,
            css: "button:hover { background-color: #040506 }",
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )
        let initial = engine.paint(scroll: 0)

        control.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        let updated = engine.paint(scroll: 0)
        let fresh = LayoutEngine(
            document,
            css: "button:hover { background-color: #040506 }",
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        ).paint(scroll: 0)

        #expect(updated.frames == initial.frames)
        #expect(updated.frames == fresh.frames)
        #expect(fillColor(Color(4 / 255, 5 / 255, 6 / 255, 1), in: updated.displayList.commands))
        #expect(
            fillColor(Color(4 / 255, 5 / 255, 6 / 255, 1), in: updated.displayList.commands)
                == fillColor(Color(4 / 255, 5 / 255, 6 / 255, 1), in: fresh.displayList.commands)
        )
    }

    @Test func aFilterFromAnActionMovesFixedDescendants() throws {
        let document = HTMLParser.parse("<section><i></i></section>")
        let section = try #require(document.descendants.first { $0.tag == "section" })
        let engine = LayoutEngine(
            document,
            css: """
                body { margin:0 }
                section { margin-left:30px; height:40px }
                section:hover { filter:brightness(.5) }
                i { position:fixed; left:4px; width:8px; height:8px }
                """,
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )
        let fixed = ObjectIdentifier(try #require(document.descendants.first { $0.tag == "i" }))
        #expect(engine.paint(scroll: 0).frames[fixed]?.minX == 4)
        section.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        #expect(engine.paint(scroll: 0).frames[fixed]?.minX == 34)
    }

    @Test func cachedTextCommandsRefreshWhenAnActionChangesColor() throws {
        let document = HTMLParser.parse("<button>control</button>")
        let control = try #require(document.descendants.first { $0.tag == "button" })
        let engine = LayoutEngine(
            document,
            css: "button:hover { color: #010203 }",
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )

        control.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))

        #expect(
            textColor(named: "control", in: engine.paint(scroll: 0).displayList.commands)
                == Color(1 / 255, 2 / 255, 3 / 255, 1)
        )
    }

    @Test("An action on a paint server repaints the other SVG elements that use it", arguments: ["a", "b"])
    func sharedPaintServers(id: String) throws {
        let document = HTMLParser.parse(
            """
            <svg><linearGradient id='a'><stop/></linearGradient>
              <pattern id='b' width='1' height='1'><rect width='10' height='10'/></pattern></svg>
            <p><svg><path d='M0 0h10v10h-10z' fill='url(#\(id))'/></svg></p>
            """
        )
        let engine = LayoutEngine(
            document,
            css: """
                svg { width: 10px; height: 10px } rect { fill: red } stop { stop-color: red }
                svg:hover rect { fill: blue } svg:hover stop { stop-color: blue }
                """,
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )
        func shown() throws -> [UInt8] {
            let images = engine.paint(scroll: 0).displayList.commands.compactMap { command -> CGImage? in
                guard case .image(let bitmap, _, _) = command else { return nil }
                return bitmap
            }
            try #require(images.count == 2)
            let bytes = try #require(images[1].dataProvider?.data) as Data
            return Array(bytes[..<4])
        }
        #expect(try shown() == [255, 0, 0, 255])
        let first = try #require(document.descendants.first { $0.tag == "svg" })
        first.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        #expect(try shown() == [0, 0, 255, 255])
    }

    @Test func stateChangesRebuildOnlyWhenTheyCanChangeMatchingRules() throws {
        let document = HTMLParser.parse("<main><div></div><button>control</button><p>copy</p></main>")
        let nodes = document.descendants
        let unrelated = try #require(nodes.first { $0.tag == "div" })
        let control = try #require(nodes.first { $0.tag == "button" })
        let engine = LayoutEngine(
            document,
            css: """
                body { margin: 0 }
                button:hover + p { margin-top: 9px }
                main:has(> button:focus)::before { content: '+'; display: block; height: 7px }
                """,
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )

        unrelated.userActionState.insert(.hover)
        #expect(!engine.updateUserActions(.hover))

        control.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))

        control.userActionState.remove(.hover)
        #expect(engine.updateUserActions(.hover))

        control.userActionState.insert([.focus, .focusWithin])
        #expect(engine.updateUserActions([.focus, .focusWithin]))
        let text = engine.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
            if case .text(let value, _, _, _, _) = command { return value }
            return nil
        }
        #expect(text.contains("+"))
    }

    @Test func mediaChangesRefreshTheDynamicSelectorIndex() throws {
        let document = HTMLParser.parse("<button>control</button><p>copy</p>")
        let control = try #require(document.descendants.first { $0.tag == "button" })
        let paragraph = try #require(document.descendants.first { $0.tag == "p" })
        let engine = LayoutEngine(
            document,
            css: "p { height: 8px } @media (min-width:100px) { button:hover + p { height: 24px } }",
            viewport: CGSize(width: 80, height: 80),
            images: [:],
            fonts: [:]
        )

        control.userActionState.insert(.hover)
        #expect(!engine.updateUserActions(.hover))

        engine.resize(to: CGSize(width: 120, height: 80))
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(paragraph)]?.height == 24)
        control.userActionState.remove(.hover)
        #expect(engine.updateUserActions(.hover))
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(paragraph)]?.height == 8)
    }

    @Test func attributeStylesRecascadeSiblingsAndGeneratedContent() throws {
        let document = HTMLParser.parse("<main><button>control</button><p>copy</p></main>")
        let control = try #require(document.descendants.first { $0.tag == "button" })
        let css = """
            p::before { content: 'label'; display: block; height: 4px }
            main:has(> button[data-tone]) p::before { background-color: #040506 }
            button[data-tone]:hover + p { background-color: #010203 }
            """
        let viewport = CGSize(width: 120, height: 80)
        control.userActionState.insert(.hover)
        let engine = LayoutEngine(document, css: css, viewport: viewport, images: [:], fonts: [:])
        let initial = engine.paint(scroll: 0)
        let label = Color(4 / 255, 5 / 255, 6 / 255, 1)
        let paragraph = Color(1 / 255, 2 / 255, 3 / 255, 1)

        control.setAttribute("data-tone", value: "")
        #expect(engine.updateAttributeStyles() == .paint)
        let updated = engine.paint(scroll: 0)
        let fresh = LayoutEngine.render(document, css: css, viewport: viewport)
        #expect(updated.frames == initial.frames)
        for node in [document] + document.descendants {
            let id = ObjectIdentifier(node)
            #expect(updated.frames[id] == fresh.frames[id])
        }
        for color in [label, paragraph] {
            #expect(fillColor(color, in: updated.displayList.commands))
            #expect(fillColor(color, in: fresh.displayList.commands))
        }

        control.userActionState.remove(.hover)
        #expect(engine.updateUserActions(.hover))
        let left = engine.paint(scroll: 0)
        #expect(!fillColor(paragraph, in: left.displayList.commands))
        #expect(fillColor(label, in: left.displayList.commands))
    }

    @Test(arguments: [
        "p { display: none } body:has(> main:is([data-state])) p { display: block }",
        "main[data-state] { && > p { height: 30px } }",
        "main::before { content: attr(data-state) }",
        "main[data-state] { background-image: url(sample.png) }",
        "main { font-size: 16px } main[data-state] { font-size: 10vw }",
    ])
    func dataAttributesThatChangeBoxesTextResourcesOrResizeBehaviorRequireLayout(css: String) throws {
        let document = HTMLParser.parse("<main><p>copy</p></main>")
        let main = try #require(document.descendants.first { $0.tag == "main" })
        let engine = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )

        #expect(engine.usesStyleAttribute("data-state"))
        main.setAttribute("data-state", value: "ready")
        #expect(engine.updateAttributeStyles() == .rebuild)
    }

    @Test func attributeThatOnlyChangesSelectionRepaintsHighlightedText() throws {
        let document = HTMLParser.parse("<x-note>copy</x-note>")
        let note = try #require(document.descendants.first { $0.tag == "x-note" })
        let engine = LayoutEngine(
            document,
            css: "x-note[status]::selection { background-color: lime }",
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )
        let selection = try #require(engine.selectAllText())
        let initial = engine.paint(scroll: 0, selection: selection, palette: .fallback)
        #expect(fillColor(SelectionPalette.fallback.background, in: initial.displayList.commands))

        #expect(engine.usesStyleAttribute("status"))
        note.setAttribute("status", value: "ready")
        #expect(engine.updateAttributeStyles() == .paint)
        let updated = engine.paint(scroll: 0, selection: selection, palette: .fallback)
        #expect(fillColor(Color(0, 1, 0, 1), in: updated.displayList.commands))
    }

    @Test func attributeLayoutFallbackLeavesPreviouslyPaintedStylesIntact() throws {
        let document = HTMLParser.parse("<main><i></i><b></b></main>")
        let main = try #require(document.descendants.first { $0.tag == "main" })
        let engine = LayoutEngine(
            document,
            css: """
                i, b { display: block; height: 4px }
                main[data-state] i { background-color: #123456 }
                main[data-state] b { height: 8px }
                """,
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )

        main.setAttribute("data-state", value: "ready")
        #expect(engine.updateAttributeStyles() == .rebuild)
        #expect(
            !fillColor(
                Color(18 / 255, 52 / 255, 86 / 255, 1),
                in: engine.paint(scroll: 0).displayList.commands
            )
        )
    }

    @Test func prunedActionUpdatePropagatesInheritedPaintStylesRevealsHiddenChildrenAndStartsTransitions()
        throws
    {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let document = HTMLParser.parse(
            """
            <main>
                <div class="card"><div class="child"></div></div>
                <div class="reveal"><span class="hidden">shown</span></div>
                <div class="fade"></div>
                <section class="other"><p>untouched</p></section>
            </main>
            """
        )
        let card = try #require(document.descendants.first { $0["class"] == "card" })
        let child = try #require(document.descendants.first { $0["class"] == "child" })
        let reveal = try #require(document.descendants.first { $0["class"] == "reveal" })
        let fade = try #require(document.descendants.first { $0["class"] == "fade" })
        let css = """
            body { margin: 0 }
            .card { background-color: #102030; height: 20px }
            .card:hover { background-color: #070809 }
            .child { background-color: inherit; height: 10px }
            .hidden { display: none }
            .reveal:hover .hidden { display: inline }
            .fade { height: 10px; background: #010203; opacity: 1; transition: opacity 1s linear }
            .fade:hover { opacity: 0 }
            """
        let viewport = CGSize(width: 160, height: 120)
        let sheet = LayoutEngine.styleSheet(css: css, scriptingEnabled: false, viewportWidth: viewport.width)
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: viewport,
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets()
        )
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let engine = LayoutEngine(prepared, timeline: timeline)
        _ = engine.paint(scroll: 0)

        // 1. Explicit `background-color: inherit` propagates under pruned hover update.
        card.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        let hovered = engine.paint(scroll: 0)
        let hoveredColor = Color(7 / 255, 8 / 255, 9 / 255, 1)
        let childFrame = try #require(hovered.frames[ObjectIdentifier(child)])
        #expect(!childFrame.isEmpty)
        #expect(fillColor(hoveredColor, in: hovered.displayList.commands))

        // 2. Hover transition starts and reverses in-flight via incremental timeline update.
        fade.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        let mid = start + .milliseconds(500)
        clock.withLock { $0 = mid }
        let midSample = engine.paint(scroll: 0).displayList.sampled(at: mid)
        #expect(midSample.needsFrame)
        #expect(midSample.opacities.contains { abs($0 - 0.5) < 0.01 })

        fade.userActionState.remove(.hover)
        #expect(engine.updateUserActions(.hover))
        let quarter = start + .milliseconds(750)
        clock.withLock { $0 = quarter }
        let reversedSample = engine.paint(scroll: 0).displayList.sampled(at: quarter)
        #expect(reversedSample.needsFrame)
        #expect(reversedSample.opacities.contains { abs($0 - 0.75) < 0.01 })

        // 3. A `display: none` hidden child revealed by hover still triggers rebuild.
        reveal.userActionState.insert(.hover)
        #expect(engine.updateUserActions(.hover))
        let texts = engine.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
            if case .text(let value, _, _, _, _) = command { return value }
            return nil
        }
        #expect(texts.contains("shown"))
    }

    @Test func mediaPseudoStateInvalidatesStyleAndUnsyncedMutedAttribute() throws {
        let document = HTMLParser.parse("<video></video>")
        let video = try #require(document.descendants.first { $0.tag == "video" })
        let pausedColor = Color(4 / 255, 5 / 255, 6 / 255, 1)
        let playingColor = Color(1 / 255, 2 / 255, 3 / 255, 1)
        let mutedColor = Color(7 / 255, 8 / 255, 9 / 255, 1)
        let engine = LayoutEngine(
            document,
            css: """
                video { display: block; width: 20px; height: 20px }
                video:paused { background-color: #040506 }
                video:playing { background-color: #010203 }
                video:muted { background-color: #070809 }
                """,
            viewport: CGSize(width: 120, height: 80),
            images: [:],
            fonts: [:]
        )

        #expect(fillColor(pausedColor, in: engine.paint(scroll: 0).displayList.commands))

        // Unsynced :muted reacts to the muted content attribute.
        #expect(engine.usesStyleAttribute("muted"))
        video.setAttribute("muted", value: "")
        #expect(engine.updateAttributeStyles() == .paint)
        #expect(fillColor(mutedColor, in: engine.paint(scroll: 0).displayList.commands))

        // Syncing identical effective state produces no spurious invalidation.
        video.mediaPlaybackState = [.paused, .muted]
        #expect(document.takeChangedElementStates().isEmpty)

        // Live playback/mute transitions emit .mediaState and repaint without full layout.
        video.mediaPlaybackState = [.playing]
        let changes = document.takeChangedElementStates()
        #expect(changes == .mediaState)
        #expect(engine.updateUserActions(changes))
        let updated = engine.paint(scroll: 0).displayList.commands
        #expect(fillColor(playingColor, in: updated))
        #expect(!fillColor(mutedColor, in: updated))
    }

    @Test func reflowTextReusesShapedMeasurementsAndMatchesFreshLayout() throws {
        let paragraphs = (0..<24).map { index in
            "<p id=\"p\(index)\">Paragraph \(index) with <b>bold AV</b> words, ice-cream and Zoë 山.</p>"
        }.joined()
        let document = HTMLParser.parse("<main>\(paragraphs)<p id=\"edited\">Initial text</p></main>")
        let css = """
            body { margin: 0; font: 15px/20px Helvetica; }
            p { margin: 0 0 8px 0; padding: 2px 4px; }
            """
        let viewport = CGSize(width: 260, height: 600)
        let engine = LayoutEngine(document, css: css, viewport: viewport, images: [:], fonts: [:])
        let edited = try #require(document.descendants.first { $0["id"] == "edited" })

        for step in [
            "Updated line one",
            "A longer replacement sentence that wraps across two lines here.",
        ] {
            edited.textContent = step
            engine.reflowText(in: edited)
            let reflowed = engine.paint(scroll: 0)
            let freshEngine = LayoutEngine(document, css: css, viewport: viewport, images: [:], fonts: [:])
            let fresh = freshEngine.paint(scroll: 0)
            #expect(reflowed.contentHeight == fresh.contentHeight)
            for node in document.descendants where node.isElement {
                let id = ObjectIdentifier(node)
                #expect(reflowed.frames[id] == fresh.frames[id])
            }
            #expect(
                engine.selectAllText().map(engine.selectedText)
                    == freshEngine.selectAllText().map(freshEngine.selectedText)
            )
        }
    }

    @Test("Toggling an absolute child preserves normal flow and updates scroll bounds", arguments: [12, 190])
    func absoluteChildVisibility(top: Int) throws {
        let document = HTMLParser.parse(
            "<main><div>first</div><aside><span>note</span></aside><div>last</div></main>"
        )
        let panel = try #require(document.descendants.first { $0.tag == "aside" })
        let css = """
            body { margin: 0 }
            main { position: relative; margin: 6px; padding: 3px }
            div { height: 40px }
            aside { display: none; position: absolute; top: \(top)px; left: 8px; width: 65px; height: 24px; color: teal }
            """
        func makeLayout() -> LayoutEngine {
            LayoutEngine(
                document,
                css: css,
                viewport: CGSize(width: 160, height: 140),
                images: [:],
                fonts: [:]
            )
        }
        func text(_ result: LayoutResult) -> [(String, Color, CGPoint)] {
            result.displayList.commands.compactMap {
                guard case .text(let string, _, let color, let origin, _) = $0 else { return nil }
                return (string, color, origin)
            }
        }
        let retained = makeLayout()
        let initialHeight = retained.paint(scroll: 0).contentHeight
        for show in [true, false, true] {
            panel.setAttribute("style", value: show ? "display: block" : "display: none")
            let update = retained.updateForGeometry(inlineStyleTarget: ObjectIdentifier(panel))
            #expect(update == .reflow)
            let fresh = makeLayout()
            let actual = retained.paint(scroll: 0)
            let expected = fresh.paint(scroll: 0)
            #expect(actual.frames == expected.frames)
            #expect(actual.contentHeight == expected.contentHeight)
            #expect((actual.contentHeight > initialHeight) == (show && top == 190))
            #expect(text(actual).elementsEqual(text(expected), by: ==))
            #expect(actual.hitRegions.map(\.nodeID) == expected.hitRegions.map(\.nodeID))
            #expect(actual.hitRegions.map(\.rect) == expected.hitRegions.map(\.rect))
            let boxes = retained.clientBoxes(scroll: 0)
            let reference = fresh.clientBoxes(scroll: 0)
            #expect(boxes.mapValues(\.scrollSize) == reference.mapValues(\.scrollSize))
            #expect((boxes[ObjectIdentifier(panel)] != nil) == show)
        }

        // A later auto inset needs the static position after the first block.
        panel.setAttribute("style", value: "display: block; top: auto")
        let update = retained.updateForGeometry(inlineStyleTarget: ObjectIdentifier(panel))
        let result = (update == .rebuild ? makeLayout() : retained).paint(scroll: 0)
        let frame = try #require(result.frames[ObjectIdentifier(panel)])
        let expectedY: CGFloat = 6 + 3 + 40  // margin, padding, preceding block
        #expect(frame.minY == expectedY)
    }

    @Test func geometryDamageUpdateClassifiesPaintOutOfFlowAndPreservesPaintIntegrity() throws {
        let document = HTMLParser.parse(
            """
            <main style="position:relative;width:240px;height:160px">
              <p id="copy" style="width:120px;height:24px">hello</p>
              <div id="badge" style="position:absolute;left:10px;top:12px;width:40px;height:20px"></div>
            </main>
            """
        )
        let viewport = CGSize(width: 300, height: 200)
        let engine = LayoutEngine(
            document,
            css: """
                body, p { margin: 0; }
                #badge::after { content:""; position:absolute; right:-10px; bottom:-6px; width:20px; height:12px }
                """,
            viewport: viewport,
            images: [:],
            fonts: [:]
        )
        let copy = try #require(document.descendants.first { $0["id"] == "copy" })
        let badge = try #require(document.descendants.first { $0["id"] == "badge" })

        // Background color is paint-only for both geometry and subsequent paint.
        copy.setAttribute("style", value: "width:120px;height:24px;background-color:#112233")
        #expect(engine.updateForGeometry() == .paintOnly)
        #expect(!engine.requiresPaintRebuild)
        // Subsequent Page.applyLayout must still see a pending repaint.
        #expect(engine.updateAttributeStyles() == .paint)

        // Text color is paint-only for geometry, but requires rebuild before visual paint.
        copy.setAttribute("style", value: "width:120px;height:24px;background-color:#112233;color:#ff0000")
        #expect(engine.updateForGeometry() == .paintOnly)
        #expect(engine.requiresPaintRebuild)
        #expect(engine.updateAttributeStyles() == .rebuild)

        // Overflow-invariant abspos move uses Place-only fast path and updates box frame.
        badge.setAttribute("style", value: "position:absolute;left:50px;top:40px;width:40px;height:20px")
        #expect(engine.updateForGeometry() == .repositionedOutOfFlow)
        let movedBox = try #require(engine.clientBoxes(scroll: 0)[ObjectIdentifier(badge)])
        #expect(movedBox.rects.first == CGRect(x: 50, y: 40, width: 40, height: 20))

        // The badge alone still fits at both edges, but its decoration would extend the scroll range.
        for shift in ["left:200px;top:40px", "left:50px;top:140px"] {
            badge.setAttribute("style", value: "position:absolute;width:40px;height:20px;\(shift)")
            #expect(engine.updateForGeometry() == .rebuild)
            let retained = engine.clientBoxes(scroll: 0)[ObjectIdentifier(badge)]
            #expect(retained?.rects.first == movedBox.rects.first)
        }
        badge.setAttribute("style", value: "position:absolute;left:50px;top:40px;width:40px;height:20px")

        // Width change falls back cleanly to `.rebuild` without mutating prior boxes.
        copy.setAttribute("style", value: "width:180px;height:24px;background-color:#112233;color:#ff0000")
        #expect(engine.updateForGeometry() == .rebuild)
        let unchangedCopy = try #require(engine.clientBoxes(scroll: 0)[ObjectIdentifier(copy)])
        #expect(unchangedCopy.rects.first?.width == 120)

        // Border width changes are no-ops while border-style stays none/hidden,
        // and use the stored width once border-style becomes visible.
        let borderDoc = HTMLParser.parse(
            """
            <main style="width:200px">
              <div id="box" style="margin-bottom:0px"><div id="inner" style="height:10px"></div></div>
            </main>
            """
        )
        let borderEngine = LayoutEngine(
            borderDoc,
            css: "body { margin: 0; }",
            viewport: viewport,
            images: [:],
            fonts: [:]
        )
        let boxNode = try #require(borderDoc.descendants.first { $0["id"] == "box" })
        let innerNode = try #require(borderDoc.descendants.first { $0["id"] == "inner" })
        boxNode.setAttribute("style", value: "margin-bottom:0px;border-right-width:40px")
        #expect(borderEngine.updateForGeometry(inlineStyleTarget: ObjectIdentifier(boxNode)) == .unchanged)
        #expect(borderEngine.clientBoxes(scroll: 0)[ObjectIdentifier(innerNode)]?.rects.first?.width == 200)

        boxNode.setAttribute(
            "style",
            value: "margin-bottom:0px;border-right-width:40px;border-right-style:solid"
        )
        #expect(borderEngine.updateForGeometry(inlineStyleTarget: ObjectIdentifier(boxNode)) == .rebuild)
        let freshAfterStyle = LayoutEngine(
            borderDoc,
            css: "body { margin: 0; }",
            viewport: viewport,
            images: [:],
            fonts: [:]
        )
        #expect(
            freshAfterStyle.clientBoxes(scroll: 0)[ObjectIdentifier(innerNode)]?.rects.first?.width == 160
        )

        // Finite border-width changes on a static block with visible border style reflow in place.
        boxNode.setAttribute(
            "style",
            value: "margin-bottom:0px;border-right-width:40px;border-right-style:solid"
        )
        let visibleEngine = LayoutEngine(
            borderDoc,
            css: "body { margin: 0; }",
            viewport: viewport,
            images: [:],
            fonts: [:]
        )
        boxNode.setAttribute(
            "style",
            value: "margin-bottom:0px;border-right-width:25px;border-right-style:solid"
        )
        #expect(visibleEngine.updateForGeometry(inlineStyleTarget: ObjectIdentifier(boxNode)) == .reflow)
        #expect(visibleEngine.clientBoxes(scroll: 0)[ObjectIdentifier(innerNode)]?.rects.first?.width == 175)

        // Setting a custom property whose value matches the active fallback leaves
        // every resolved property unchanged, even with non-HTML descendants.
        let varDoc = HTMLParser.parse(
            """
            <main id="host" style="display:grid;grid-template-columns:var(--col-w, 120px) 1fr">
              <div id="left">L</div>
              <svg width="10" height="10"></svg>
            </main>
            """
        )
        let varHost = try #require(varDoc.descendants.first { $0["id"] == "host" })
        let varLeft = try #require(varDoc.descendants.first { $0["id"] == "left" })
        let varEngine = LayoutEngine(
            varDoc,
            css: "body { margin: 0; }",
            viewport: viewport,
            images: [:],
            fonts: [:]
        )
        varHost.setAttribute(
            "style",
            value: "display:grid;grid-template-columns:var(--col-w, 120px) 1fr;--col-w:120px;--unused:4px"
        )
        #expect(varEngine.updateForGeometry(inlineStyleTarget: ObjectIdentifier(varHost)) == .unchanged)
        #expect(varEngine.clientBoxes(scroll: 0)[ObjectIdentifier(varLeft)]?.rects.first?.width == 120)

        // Changing a custom property that alters only a grid container's track
        // definition relayouts in place without skipping CSS relayout.
        varHost.setAttribute(
            "style",
            value: "display:grid;grid-template-columns:var(--col-w, 120px) 1fr;--col-w:160px;--unused:4px"
        )
        #expect(varEngine.updateForGeometry(inlineStyleTarget: ObjectIdentifier(varHost)) == .reflow)
        #expect(varEngine.clientBoxes(scroll: 0)[ObjectIdentifier(varLeft)]?.rects.first?.width == 160)

        // When a descendant also resolves a changed custom property into a
        // standard layout property, updateForGeometry falls back to rebuild.
        let nestedDoc = HTMLParser.parse(
            """
            <main id="host" style="display:grid;grid-template-columns:var(--col-w, 120px) 1fr">
              <div id="left" style="width:var(--col-w, 120px)">L</div>
            </main>
            """
        )
        let nestedHost = try #require(nestedDoc.descendants.first { $0["id"] == "host" })
        let nestedLeft = try #require(nestedDoc.descendants.first { $0["id"] == "left" })
        let nestedEngine = LayoutEngine(
            nestedDoc,
            css: "body { margin: 0; }",
            viewport: viewport,
            images: [:],
            fonts: [:]
        )
        nestedHost.setAttribute(
            "style",
            value: "display:grid;grid-template-columns:var(--col-w, 120px) 1fr;--col-w:150px"
        )
        #expect(nestedEngine.updateForGeometry(inlineStyleTarget: ObjectIdentifier(nestedHost)) == .rebuild)
        let freshNested = LayoutEngine(
            nestedDoc,
            css: "body { margin: 0; }",
            viewport: viewport,
            images: [:],
            fonts: [:]
        )
        #expect(freshNested.clientBoxes(scroll: 0)[ObjectIdentifier(nestedLeft)]?.rects.first?.width == 150)
    }

    private func fillColor(_ expected: Color, in commands: [DrawCommand]) -> Bool {
        for command in commands {
            switch command {
            case .fill(_, let color, _) where color == expected:
                return true
            case .group(_, _, let children):
                if fillColor(expected, in: children) { return true }
            default: break
            }
        }
        return false
    }

    private func textColor(named text: String, in commands: [DrawCommand]) -> Color? {
        for command in commands {
            switch command {
            case .text(let value, _, let color, _, _) where value == text:
                return color
            case .group(_, _, let children):
                if let color = textColor(named: text, in: children) { return color }
            default: break
            }
        }
        return nil
    }
}
