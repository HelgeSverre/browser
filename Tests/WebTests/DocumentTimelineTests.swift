import Foundation
import Graphics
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
                <div></div>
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

    private func opacities(_ list: DisplayList, at time: ContinuousClock.Instant) -> [Double] {
        list.sampled(at: time).list.commands.compactMap { command in
            guard case .group(_, let effects, _) = command else { return nil }
            return effects.opacity
        }
    }
}
