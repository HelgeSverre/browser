import DOM
import Foundation
import Graphics
import JavaScript
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

struct DocumentTimelineTests {
    private let size = CGSize(width: 180, height: 90)
    private let origin = URL(string: "https://example.test/")!

    @Test func aRetainedFrameAndLiveStyleShareTheDocumentClockAcrossReflow() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes reveal { from { opacity: 0 } to { opacity: 1 } }
                  div { animation: reveal 2s linear forwards; background: green; height: 25px; opacity: 0 }
                </style>
                <div>Revealed text</div>
                <script>const style = getComputedStyle(document.querySelector('div'))</script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let layout = page.makeLayout(viewport: size)
        let first = layout.paint(scroll: 0).displayList
        let half = start + .seconds(1)
        #expect(first.sampled(at: start).needsFrame)
        clock.withLock { $0 = half }
        #expect(opacities(first, at: half) == [0.5])
        _ = try await page.evaluateConsole(
            "document.title = style.opacity",
            in: page.console,
            session: session
        )
        #expect(page.title == "0.5")
        layout.resize(to: CGSize(width: 110, height: 90))
        #expect(opacities(layout.paint(scroll: 0).displayList, at: half) == [0.5])
        let updated = page.makeLayout(viewport: size).paint(scroll: 0).displayList
        #expect(opacities(updated, at: half) == [0.5])
        #expect(opacities(updated, at: start + .seconds(2)) == [1])
        #expect(!updated.sampled(at: start + .seconds(2)).needsFrame)
        clock.withLock { $0 = start + .seconds(2) }
        #expect(layout.matches(for: "Revealed").count == 1)
        #expect(layout.selectAllText().map { layout.selectedText(in: $0) } == "Revealed text")
    }

    @Test func pausedAndHiddenAnimationsStopRequestingFrames() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <style>
                  @keyframes pulse { from {opacity: 0} to {opacity: 1} }
                  i { display:block; background:blue; height:12px; animation:pulse 1s linear infinite }
                  .hold { animation-play-state:paused }
                </style><main><i></i></main>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), scripting: false, now: { clock.withLock { $0 } })
        func frame() -> DisplayList { page.makeLayout(viewport: size).paint(scroll: 0).displayList }
        let box = try #require(page.document.descendants.first { $0.tag == "i" })
        let initial = frame()
        let quarter = start + .milliseconds(250)
        #expect(opacities(initial, at: quarter) == [0.25])
        clock.withLock { $0 = quarter }
        box.attributes["class"] = "hold"
        let paused = frame()
        let later = start + .milliseconds(750)
        #expect(opacities(paused, at: later) == [0.25])
        #expect(!paused.sampled(at: later).needsFrame)
        clock.withLock { $0 = later }
        box.attributes["class"] = nil
        let resumed = frame()
        #expect(opacities(resumed, at: start + .seconds(1)) == [0.5])
        box.parent?.attributes["style"] = "display:none"
        #expect(!frame().sampled(at: later).needsFrame)
        box.parent?.attributes["style"] = nil
        #expect(opacities(frame(), at: later) == [0])
    }

    @Test(arguments: [false, true])
    func geometryReadsPreserveClassTransitionsOnPositionedElements(inheritColor: Bool) async throws {
        let session = BrowserSession()
        let start = ContinuousClock.now
        let page = Page(
            html: """
                <!doctype html><style>
                aside { position:absolute; width:80px; opacity:0; transition:opacity 1s linear }
                aside::before { content:"label"; color:inherit }
                aside.open { opacity:1 }
                \(inheritColor ? "aside.open" : "aside") { color:green }
                </style>
                <section>first</section><aside>text</aside>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: size), now: { start })
        let context = try #require(try page.scriptRealm(using: session)).context
        let layout = page.makeLayout(viewport: size)
        _ = layout.paint(scroll: 0)
        let width = try context.evaluate(
            """
            const target = document.querySelector('aside');
            target.classList.add('open');
            target.getBoundingClientRect().width
            """
        )
        #expect(width.description == "80")
        let geometry = try #require(page.clientGeometry)
        #expect(geometry.hasPresentedLayout)
        // A color change can retain geometry but needs new text commands for paint.
        if !inheritColor { #expect(!layout.requiresPaintRebuild) }
        let displayed = try #require(geometry.interactionLayout())
        let half = start + .milliseconds(500)
        #expect(opacities(displayed.displayList, at: half) == [0.5])
        let fresh = page.makeLayout(viewport: size).paint(scroll: 0)
        #expect(opacities(fresh.displayList, at: half) == [0.5])
        #expect(displayed.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
        func text(_ result: LayoutResult) -> [(String, Color, CGPoint)] {
            result.displayList.sampled(at: half).list.commands.flatMap { command -> [DrawCommand] in
                if case .group(_, _, let children) = command { return children }
                return [command]
            }.compactMap {
                if case .text(let value, _, let color, let origin, _) = $0 { return (value, color, origin) }
                return nil
            }
        }
        let runs = text(displayed)
        #expect(runs.contains { $0.0 == "label" && $0.1.y > $0.1.x })
        #expect(runs.elementsEqual(text(fresh), by: ==))
    }

    @Test func placeholderEffectsFollowTheFieldValueAndDocumentClock() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                  @keyframes shade { from { color:red } to { color:lime } }
                  body { margin:0 }
                  input, textarea { display:block; width:120px; height:20px; color:blue }
                  ::placeholder { color:blue; opacity:1 }
                  .paused::placeholder { animation:shade 4s linear -2s paused both }
                  textarea.paused::placeholder { animation-delay:-1s }
                  .fade::placeholder, .jump::placeholder { color:red }
                  .fade::placeholder { transition:color 2s linear }
                  .changed .fade::placeholder, .changed .jump::placeholder { color:lime }
                </style>
                <input class=paused placeholder=hint value=value>
                <textarea class=paused placeholder=quarter></textarea>
                <input class=fade placeholder=fade><input class=jump placeholder=jump>
                """,
            url: origin
        )
        defer { page.close() }
        let viewport = CGSize(width: 180, height: 160)
        try await page.prepare(
            session: session,
            viewport: .init(size: viewport),
            now: { clock.withLock { $0 } }
        )
        let context = try #require(try page.scriptRealm(using: session)).context
        let layout = page.makeLayout(viewport: viewport)
        func colors(_ commands: [DrawCommand]) -> [String: Color] {
            var result = [String: Color]()
            for command in commands {
                switch command {
                case .text(let text, _, let color, _, _): result[text] = color
                case .group(_, _, let children): result.merge(colors(children)) { _, last in last }
                default: break
                }
            }
            return result
        }
        func color(_ selector: String) throws -> String {
            try context.evaluate(
                "getComputedStyle(document.querySelector('\(selector)'), '::placeholder').color"
            ).description
        }
        let first = colors(layout.paint(scroll: 0).displayList.commands)
        #expect(first["value"] == Color(0, 0, 1, 1))
        #expect(first["hint"] == nil)
        #expect(try color("input") == "rgb(0, 0, 255)")
        #expect(try color("textarea") == "rgb(191, 64, 0)")
        #expect(first["quarter"] == Color(191.0 / 255, 64.0 / 255, 0, 1))
        #expect(first["fade"] == Color(1, 0, 0, 1))

        _ = try context.evaluate("document.querySelector('input').value = ''")
        let current = page.makeLayout(viewport: viewport)
        let cleared = colors(current.paint(scroll: 0).displayList.commands)
        let halfway = Color(128.0 / 255, 128.0 / 255, 0, 1)
        #expect(try color("input") == "rgb(128, 128, 0)")
        #expect(cleared["hint"] == halfway)
        #expect(cleared["value"] == nil)

        _ = try context.evaluate("document.body.className = 'changed'")
        #expect(current.updateAttributeStyles() == .paint)
        clock.withLock { $0 = start + .seconds(1) }
        #expect(current.refreshAnimatedStyles() == .paint)
        let middle = colors(current.paint(scroll: 0).displayList.commands)
        #expect(try color(".fade") == "rgb(128, 128, 0)")
        #expect(middle["fade"] == halfway)
        #expect(middle["jump"] == Color(0, 1, 0, 1))
        #expect(middle["hint"] == halfway)

        clock.withLock { $0 = start + .seconds(2) }
        _ = current.refreshAnimatedStyles()
        #expect(try color(".fade") == "rgb(0, 255, 0)")
        #expect(colors(current.paint(scroll: 0).displayList.commands)["fade"] == Color(0, 1, 0, 1))
    }

    @Test func opacityChangesStartFromTheLastPresentedStyleAndReverseInFlight() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <style>div { background: red; height: 30px; transition:opacity 1s linear }</style><div></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), now: { clock.withLock { $0 } })
        func frame() -> DisplayList { page.makeLayout(viewport: size).paint(scroll: 0).displayList }
        let box = try #require(page.document.descendants.first { $0.tag == "div" })
        #expect(!frame().sampled(at: start).needsFrame)
        box.attributes["style"] = "opacity:0"
        let fading = frame()
        let quarter = start + .milliseconds(250)
        #expect(opacities(fading, at: quarter) == [0.75])
        clock.withLock { $0 = quarter }
        box.attributes["style"] = nil
        let restored = frame()
        #expect(opacities(restored, at: quarter + .milliseconds(125)) == [0.875])
        #expect(!restored.sampled(at: start + .milliseconds(500)).needsFrame)
        #expect(opacities(fading, at: start + .milliseconds(500)) == [0.5])
    }

    @Test func aWinningDeclarationSuppressesAnimationOutputWithoutResettingItsClock() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                @keyframes reveal { from {opacity:0} to {opacity:1} }
                main { animation:reveal 1s linear infinite; background:red; height:20px }
                </style><div><i></i><main></main></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        func frame() -> DisplayList { page.makeLayout(viewport: size).paint(scroll: 0).displayList }
        let target = try #require(page.document.descendants.first { $0.tag == "main" })
        _ = frame()
        let quarter = start + .milliseconds(250)
        clock.withLock { $0 = quarter }
        target.attributes["style"] = "opacity:.8 !important"
        let hidden = frame()
        #expect(opacities(hidden, at: quarter) == [0.8])
        #expect(!hidden.sampled(at: quarter).needsFrame)
        let later = start + .milliseconds(750)
        clock.withLock { $0 = later }
        target.attributes["style"] = nil
        #expect(opacities(frame(), at: later) == [0.75])
        _ = try await page.evaluateConsole(
            """
            const child = document.querySelector("main"), parentBox = child.parentNode;
            parentBox.style.display = "none";
            getComputedStyle(parentBox.firstElementChild).display;
            parentBox.style.display = "block";
            document.title = getComputedStyle(child).opacity;
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "0")
    }

    @Test func replacingAnimationsMaskTransitionsAndEarlierAnimationFrames() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <style>
                @keyframes pulse { from {opacity:0} to {opacity:1} }
                @keyframes hold { to {opacity:.5} }
                div { animation: pulse 1s infinite, hold 0s forwards;
                      opacity:0; transition:opacity 1s linear; height:24px; background:green }
                </style><div></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), scripting: false, now: { clock.withLock { $0 } })
        func frame() -> DisplayList { page.makeLayout(viewport: size).paint(scroll: 0).displayList }
        let target = try #require(page.document.descendants.first { $0.tag == "div" })
        #expect(!frame().sampled(at: start).needsFrame)
        clock.withLock { $0 = start + .milliseconds(200) }
        target.attributes["style"] = "opacity:1"
        let changed = frame()
        #expect(opacities(changed, at: start + .milliseconds(450)) == [0.5])
        #expect(!changed.sampled(at: start + .milliseconds(450)).needsFrame)
    }

    @Test func changingOnlyDeclarationPriorityRefreshesRetainedOpacity() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <style>
                @keyframes tint { from {opacity:0} to {opacity:1} }
                section { opacity:1; animation:tint 2s linear infinite; background:red; height:10px }
                section[data-stop] { opacity:1 !important }
                </style><section></section>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), scripting: false, now: { clock.withLock { $0 } })
        let target = try #require(page.document.descendants.first { $0.tag == "section" })
        let layout = page.makeLayout(viewport: size)
        let time = start + .seconds(1)
        clock.withLock { $0 = time }
        #expect(opacities(layout.paint(scroll: 0).displayList, at: time) == [0.5])
        target.attributes["data-stop"] = ""
        #expect(layout.updateAttributeStyles() == .paint)
        #expect(!layout.paint(scroll: 0).displayList.sampled(at: time).needsFrame)
        target.attributes["data-stop"] = nil
        #expect(layout.updateAttributeStyles() == .paint)
        #expect(opacities(layout.paint(scroll: 0).displayList, at: time) == [0.5])
    }

    @Test func reflowDoesNotRetargetATransitionToAnAdvancingAnimation() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <style>
                @keyframes reveal { from {opacity:0} to {opacity:1} }
                div { opacity:0; transition:opacity 1s linear; height:24px; background:green }
                </style><div></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession(), scripting: false, now: { clock.withLock { $0 } })
        let target = try #require(page.document.descendants.first { $0.tag == "div" })
        _ = page.makeLayout(viewport: size)
        target.attributes["style"] = "opacity:1; animation:reveal 10s linear forwards"
        let layout = page.makeLayout(viewport: size)
        let half = start + .milliseconds(500)
        let end = start + .seconds(2)
        clock.withLock { $0 = half }
        layout.resize(to: CGSize(width: 120, height: 90))
        let first = layout.paint(scroll: 0).displayList
        #expect(opacities(first, at: start + .milliseconds(750)) == [0.75])
        clock.withLock { $0 = end }
        #expect(opacities(first, at: end) == [0.2])
        layout.resize(to: size)
        #expect(opacities(layout.paint(scroll: 0).displayList, at: end) == [0.2])
    }

    @Test func unfilledAnimationWakesFromDelayAndReleasesItsStackingContext() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                @keyframes fade { to { opacity:0 } }
                div { animation:fade 1s linear 2s; background:blue; height:30px }
                div { position:relative }
                i,aside { position:absolute; width:10px; height:10px; top:220px; left:10px }
                i { z-index:2; background:red; top:2px }
                aside { z-index:1; background:blue }
                </style><section style="height:200px"></section><div><i></i></div><aside></aside>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, scripting: false, now: { clock.withLock { $0 } })
        var layout: LayoutEngine? = page.makeLayout(viewport: size)
        _ = layout?.paint(scroll: 0)
        #expect(page.nextTaskDeadline == nil)
        let frame = try #require(layout?.paint(scroll: 180).displayList)
        #expect(!frame.sampled(at: start).needsFrame)
        #expect(frame.sampled(at: start).wake == start + .seconds(2))
        #expect(opacities(frame, at: start + .milliseconds(2500)) == [0.5])
        let end = start + .seconds(3)
        #expect(page.nextTaskDeadline == end)
        #expect(layout?.updateAttributeStyles() == .unchanged)
        #expect(page.nextTaskDeadline == end)
        clock.withLock { $0 = end }
        let update = try await page.runDueTask(session: session)
        #expect(update?.applyLayout(to: &layout) == true)
        #expect(page.nextTaskDeadline == nil)
        let last = try #require(layout?.paint(scroll: 180).displayList)
        #expect(opacities(last, at: end).isEmpty)
        let fills = last.commands.compactMap { command -> Color? in
            guard case .fill(_, let color, _) = command else { return nil }
            return color
        }
        #expect(fills.suffix(2) == [Color(0, 0, 1, 1), Color(1, 0, 0, 1)])
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func inlineGeneratedContentHasAnIndependentClockAndReleasesItsGroup() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                @keyframes enter { from { opacity: 0 } to { opacity: 1 } }
                p::before { content:"a"; animation:enter 2s linear }
                </style><p>b</p>
                <script>
                const p = document.querySelector("p"), before = getComputedStyle(p, "::before");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let layout = page.makeLayout(viewport: size)
        let frame = layout.paint(scroll: 0).displayList
        let half = start + .seconds(1)
        clock.withLock { $0 = half }
        #expect(opacities(frame, at: half) == [0.5])
        _ = try await page.evaluateConsole(
            "document.title = getComputedStyle(p).opacity + '/' + before.opacity",
            in: page.console,
            session: session
        )
        #expect(page.title == "1/0.5")
        let end = start + .seconds(2)
        clock.withLock { $0 = end }
        #expect(opacities(layout.paint(scroll: 0).displayList, at: end).isEmpty)
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func mainThreadPaintAndLayoutTicksAdvanceInPlaceAndIdleWhenHiddenOrFinished() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes tint { from { background-color: rgb(255, 0, 0) } to { background-color: rgb(0, 0, 255) } }
                  @keyframes grow { from { width: 40px } to { width: 140px } }
                  #paint { animation: tint 1s linear forwards; width: 50px; height: 20px; background-color: rgb(255, 0, 0) }
                  #box { animation: grow 1s linear forwards; width: 40px; height: 20px; background-color: rgb(0, 128, 0) }
                  .stop { animation-play-state: paused }
                </style>
                <div id="paint"></div>
                <div id="box"></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        var layout: LayoutEngine? = page.makeLayout(viewport: size)
        let retained = try #require(layout)
        _ = retained.paint(scroll: 0)
        #expect(page.nextTaskDeadline != nil)

        // Advance to 500ms: layout-affecting tick refreshes in-place without replacing LayoutEngine.
        let half = start + .milliseconds(500)
        clock.withLock { $0 = half }
        let midUpdate = try #require(try await page.runDueTask(session: session))
        #expect(midUpdate.animationTickImpact == .layout)
        #expect(midUpdate.applyLayout(to: &layout) == true)
        #expect(layout === retained)

        let midFills = try #require(
            layout?.paint(scroll: 0).displayList.commands.compactMap { command -> (CGRect, Color)? in
                guard case .fill(let rect, let color, _) = command else { return nil }
                return (rect, color)
            }
        )
        let tinted = midFills.first { $0.0.width == 50 && $0.0.height == 20 }
        let grown = midFills.first { $0.0.height == 20 && abs($0.0.width - 90) < 1 }
        #expect(tinted != nil)
        #expect(grown != nil)
        if let color = tinted?.1 {
            #expect(abs(color.x - 0.5) < 0.02)
            #expect(abs(color.z - 0.5) < 0.02)
        }

        // Hiding the document idles main-thread animation ticks immediately.
        page.updateVisibility(hidden: true)
        _ = try await page.runDueTask(session: session)
        #expect(page.nextTaskDeadline == nil)

        // Restoring visibility resumes ticks, and completing at 1s idles again.
        page.updateVisibility(hidden: false)
        _ = try await page.runDueTask(session: session)
        #expect(page.nextTaskDeadline != nil)
        clock.withLock { $0 = start + .seconds(1) }
        let endUpdate = try #require(try await page.runDueTask(session: session))
        #expect(endUpdate.applyLayout(to: &layout) == true)
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func paintOnlyMainThreadAnimationTicksReportPaintWithoutLayout() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes tint { from { background-color: rgb(255, 0, 0) } to { background-color: rgb(0, 0, 255) } }
                  div { animation: tint 1s linear forwards; width: 40px; height: 20px }
                </style>
                <div></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, scripting: false, now: { clock.withLock { $0 } })
        var layout: LayoutEngine? = page.makeLayout(viewport: size)
        let retained = try #require(layout)
        _ = retained.paint(scroll: 0)
        #expect(page.nextTaskDeadline != nil)

        clock.withLock { $0 = start + .milliseconds(500) }
        let update = try #require(try await page.runDueTask(session: session))
        #expect(update.animationTickImpact == .paint)
        #expect(!update.needsLayout)
        #expect(update.applyLayout(to: &layout) == true)
        #expect(layout === retained)
    }

    @Test func unobservedLifecycleEventsDrainDuringAnimationTicksWithoutLeakingNodes() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  @keyframes tint {
                    from { background-color: rgb(255, 0, 0); }
                    to { background-color: rgb(0, 0, 255); }
                  }
                  div { animation: tint 100ms linear; width: 40px; height: 20px; }
                </style>
                <div></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, scripting: false, now: { clock.withLock { $0 } })
        weak var weakBox: Node?
        try await {
            var layout: LayoutEngine? = page.makeLayout(viewport: size)
            _ = layout?.paint(scroll: 0)
            let box = try #require(page.document.descendants.first { $0.tag == "div" })
            weakBox = box

            // Advance past completion so runAnimationTask executes and drains unobserved lifecycle events.
            clock.withLock { $0 = start + .milliseconds(100) }
            while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
                if let update = try await page.runDueTask(session: session) {
                    _ = update.applyLayout(to: &layout)
                } else {
                    break
                }
            }
            #expect(page.nextTaskDeadline == nil)

            _ = box.parent?.remove(box)
            layout = page.makeLayout(viewport: size)
            _ = layout?.paint(scroll: 0)
        }()
        #expect(weakBox == nil)
    }

    @Test func overlayScrollbarExpiresWithoutLayoutAfterTheLastMovement() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  section { width: 100px; height: 40px; overflow: auto; scrollbar-color: red transparent }
                  div { height: 200px }
                </style>
                <section><div></div></section><section><div></div></section>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let layout = page.makeLayout(viewport: size)
        let scroller = try #require(page.document.descendants.first { $0.tag == "section" })
        let id = ObjectIdentifier(scroller)
        func thumbs() -> [CGRect] {
            layout.paint(scroll: 0).displayList.commands.compactMap { command in
                guard case .fill(let rect, let color, _) = command, color == Color(1, 0, 0, 1) else {
                    return nil
                }
                return rect
            }
        }
        #expect(thumbs().isEmpty)
        #expect(layout.scroll(at: id, by: CGVector(dx: 0, dy: 30)) == .zero)
        let first = thumbs()
        #expect(first.count == 1)
        let deadline = page.nextTaskDeadline
        let initial = try #require(deadline)
        clock.withLock { $0 = start + (initial - start) / 2 }
        #expect(layout.scroll(at: id, by: CGVector(dx: 0, dy: 40)) == .zero)
        let second = thumbs()
        #expect(second.count == 1)
        #expect(second != first)
        clock.withLock { $0 = initial }
        let premature = try await page.runDueTask(session: session)
        #expect(premature == nil)
        #expect(thumbs() == second)
        let end = try #require(page.nextTaskDeadline)
        #expect(end > initial)
        clock.withLock { $0 = end }
        let update = try #require(try await page.runDueTask(session: session))
        #expect(update.needsPaint && !update.needsLayout)
        #expect(thumbs().isEmpty)
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func smoothScrollingAnimatesAcrossTicksAndCancelsOnConflict() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  .tall { height: 1000px; }
                  #scroller { width: 100px; height: 80px; overflow: auto; }
                  #inner { width: 300px; height: 500px; position: relative; }
                  #nestedTarget { position: absolute; left: 150px; top: 220px; width: 20px; height: 20px; }
                </style>
                <div id="scroller"><div id="inner"><div id="nestedTarget"></div></div></div>
                <div class="tall"></div>
                <div id="target" style="height: 20px;"></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        var layout: LayoutEngine? = page.makeLayout(viewport: size)
        _ = layout?.paint(scroll: 0)

        func runDueTicks() async throws {
            while let deadline = page.nextTaskDeadline, deadline <= clock.withLock({ $0 }) {
                guard let update = try await page.runDueTask(session: session) else { break }
                _ = update.applyLayout(to: &layout)
            }
        }

        // 1. Explicit behavior: "smooth" animates progressively across ticks.
        _ = try await page.evaluateConsole(
            "window.scrollTo({ top: 400, behavior: 'smooth' })",
            in: page.console,
            session: session
        )
        #expect(page.clientGeometry?.viewport?.scroll == 0)
        #expect(page.clientGeometry?.nextSmoothScrollDeadline != nil)

        clock.withLock { $0 = start + .milliseconds(150) }
        try await runDueTicks()
        let mid = try #require(page.clientGeometry?.viewport?.scroll)
        #expect(mid > 0 && mid < 400)

        clock.withLock { $0 = start + .milliseconds(700) }
        try await runDueTicks()
        #expect(page.clientGeometry?.viewport?.scroll == 400)
        #expect(page.clientGeometry?.nextSmoothScrollDeadline == nil)

        // 2. CSS scroll-behavior: smooth makes default behavior smooth; instant overrides & cancels.
        _ = try await page.evaluateConsole(
            "document.documentElement.style.scrollBehavior = 'smooth'",
            in: page.console,
            session: session
        )
        // Rebuild style/layout so computed scroll-behavior applies, then scroll.
        layout = page.makeLayout(viewport: size)
        _ = layout?.paint(scroll: page.clientGeometry?.viewport?.scroll ?? 0)
        _ = try await page.evaluateConsole(
            "window.scrollTo({ top: 100 })",
            in: page.console,
            session: session
        )
        #expect(page.clientGeometry?.viewport?.scroll == 400)
        #expect(page.clientGeometry?.nextSmoothScrollDeadline != nil)

        _ = try await page.evaluateConsole(
            "window.scrollTo({ top: 250, behavior: 'instant' })",
            in: page.console,
            session: session
        )
        #expect(page.clientGeometry?.viewport?.scroll == 250)
        #expect(page.clientGeometry?.nextSmoothScrollDeadline == nil)

        // 3. Conflicting smooth scroll replaces the active one.
        let t1 = clock.withLock { $0 }
        _ = try await page.evaluateConsole(
            "window.scrollTo({ top: 0, behavior: 'smooth' })",
            in: page.console,
            session: session
        )
        _ = try await page.evaluateConsole(
            "window.scrollTo({ top: 600, behavior: 'smooth' })",
            in: page.console,
            session: session
        )
        clock.withLock { $0 = t1 + .milliseconds(700) }
        try await runDueTicks()
        #expect(page.clientGeometry?.viewport?.scroll == 600)

        // 4. Element smooth scroll and user-scroll cancellation.
        let scroller = try #require(page.document.descendants.first { $0["id"] == "scroller" })
        let t2 = clock.withLock { $0 }
        _ = try await page.evaluateConsole(
            "document.getElementById('scroller').scrollTo({ top: 200, behavior: 'smooth' })",
            in: page.console,
            session: session
        )
        #expect(page.clientGeometry?.box(for: scroller)?.scrollOffset.y == 0)
        clock.withLock { $0 = t2 + .milliseconds(100) }
        try await runDueTicks()
        let elemMid = try #require(page.clientGeometry?.box(for: scroller)?.scrollOffset.y)
        #expect(elemMid > 0 && elemMid < 200)

        // Simulate user wheel/pointer scroll canceling the smooth animation.
        page.clientGeometry?.elementDidScroll(scroller)
        #expect(page.clientGeometry?.nextSmoothScrollDeadline == nil)

        // 5. 2D scrollIntoView({ behavior: "smooth" }) animates both x and y without dropping either axis.
        let t3 = clock.withLock { $0 }
        _ = try await page.evaluateConsole(
            "document.getElementById('nestedTarget').scrollIntoView({ block: 'start', inline: 'start', behavior: 'smooth' })",
            in: page.console,
            session: session
        )
        #expect(page.clientGeometry?.nextSmoothScrollDeadline != nil)
        clock.withLock { $0 = t3 + .milliseconds(700) }
        try await runDueTicks()
        let nestedOffset = try #require(page.clientGeometry?.box(for: scroller)?.scrollOffset)
        #expect(nestedOffset.x > 0)
        #expect(nestedOffset.y > 0)

        // 6. scrollIntoView({ behavior: "smooth" }) scrolls viewport cleanly to target.
        let t4 = clock.withLock { $0 }
        _ = try await page.evaluateConsole(
            "document.getElementById('target').scrollIntoView({ behavior: 'smooth' })",
            in: page.console,
            session: session
        )
        #expect(page.clientGeometry?.nextSmoothScrollDeadline != nil)
        clock.withLock { $0 = t4 + .milliseconds(700) }
        try await runDueTicks()
        #expect(try #require(page.clientGeometry?.viewport?.scroll) > 600)
        #expect(page.clientGeometry?.nextSmoothScrollDeadline == nil)

        // 7. External viewport scroll delivered via didPresent cancels an active smooth viewport scroll.
        _ = try await page.evaluateConsole(
            "window.scrollTo({ top: 100, behavior: 'smooth' })",
            in: page.console,
            session: session
        )
        #expect(page.clientGeometry?.nextSmoothScrollDeadline != nil)
        if let currentLayout = layout, let currentViewport = page.clientGeometry?.viewport {
            let external = LayoutViewport(
                size: currentViewport.size,
                scroll: currentViewport.scroll + 25,
                scale: currentViewport.scale,
                scrollbarStyle: currentViewport.scrollbarStyle
            )
            page.clientGeometry?.didPresent(currentLayout, viewport: external)
        }
        #expect(page.clientGeometry?.nextSmoothScrollDeadline == nil)
    }

    @Test func webAnimationCompositeOptionDrivesTimelineAndLiveUpdates() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>#box { width: 20px; opacity: 0.2; }</style>
                <div id="box"></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let layout = page.makeLayout(viewport: size)
        _ = layout.paint(scroll: 0)

        func run(_ script: String) async throws {
            _ = try await page.evaluateConsole(script, in: page.console, session: session)
        }
        func widthAndComposite(_ keyframeIndex: Int, name: String) async throws -> String {
            try await run(
                "document.title = getComputedStyle(document.getElementById('box')).width + '|' + \(name).effect.getKeyframes()[\(keyframeIndex)].composite"
            )
            return page.title
        }

        // Effect-level composite: "add" adds 40px onto underlying 20px -> 60px (and keeps keyframes as "auto").
        try await run(
            """
            window.anim = document.getElementById('box').animate(
              [{ width: '40px' }, { width: '40px' }],
              { duration: 1000, fill: 'forwards', composite: 'add' }
            );
            window.anim.currentTime = 500;
            window.anim.pause();
            """
        )
        #expect(try await widthAndComposite(0, name: "anim") == "60px|auto")

        // Live effect.composite setter updates timeline output immediately.
        try await run("window.anim.effect.composite = 'replace';")
        #expect(try await widthAndComposite(0, name: "anim") == "40px|auto")

        try await run("window.anim.effect.composite = 'accumulate';")
        #expect(try await widthAndComposite(0, name: "anim") == "60px|auto")

        // Per-keyframe composite overrides effect.composite ("replace").
        try await run(
            """
            window.anim.cancel();
            window.anim2 = document.getElementById('box').animate(
              [
                { width: '10px', composite: 'replace' },
                { width: '30px', composite: 'add' }
              ],
              { duration: 1000, fill: 'forwards', composite: 'replace' }
            );
            window.anim2.currentTime = 500;
            window.anim2.pause();
            """
        )
        #expect(try await widthAndComposite(1, name: "anim2") == "30px|add")
    }

    private func opacities(_ list: DisplayList, at time: ContinuousClock.Instant) -> [Double] {
        list.sampled(at: time).list.commands.compactMap { command in
            guard case .group(_, let effects, _) = command else { return nil }
            return effects.opacity
        }
    }
}
