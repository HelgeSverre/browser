import Foundation
import Layout
import Networking
import Synchronization
import Testing
import Web

@Suite struct ResizeObserverTests {
    let session = BrowserSession()
    let url = URL(string: "https://example.org/")!
    let viewport = CGSize(width: 120, height: 90)

    @Test func reportsOnlyChangesToTheObservedBox() async throws {
        let page = Page(
            html: """
                <style>div { width: 20px; height: 10px; padding: 2px }</style>
                <title>ready</title><div></div><script>
                  const item = document.querySelector('div');
                  const observer = new ResizeObserver(function(entries, self) {
                    const e = entries[0], size = e.contentBoxSize[0];
                    if (entries.length !== 1 || e.target !== item || self !== observer || this !== self ||
                        !(e instanceof ResizeObserverEntry) || !(size instanceof ResizeObserverSize) ||
                        !(e.contentRect instanceof DOMRectReadOnly) || !Object.isFrozen(e.borderBoxSize) ||
                        e.contentBoxSize !== e.contentBoxSize) throw Error("unexpected entry");
                    document.title = [e.contentRect.x, e.contentRect.y, size.inlineSize, size.blockSize,
                      e.borderBoxSize[0].inlineSize, e.devicePixelContentBoxSize[0].blockSize].join();
                  });
                  observer.observe(item);
                  observer.observe(item, {box:"border-box"});
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        let layout = page.makeLayout(viewport: viewport, scale: 2)
        _ = layout.paint(scroll: 0)
        #expect(page.title == "ready")
        #expect(try await page.runDueTask(session: session)?.title == "2,2,20,10,24,20")
        _ = layout.paint(scroll: 10)
        #expect(page.nextTaskDeadline == nil)
        _ = try await page.evaluateConsole(
            "item.style.cssText = 'width:18px;height:8px;padding:3px;translate:4px 5px'",
            in: page.console,
            session: session
        )
        _ = page.layout(viewport: viewport)
        #expect(page.nextTaskDeadline == nil)
        _ = try await page.evaluateConsole(
            "item.style.setProperty('padding', '4px')",
            in: page.console,
            session: session
        )
        _ = page.layout(viewport: viewport)
        #expect(try await page.runDueTask(session: session)?.title == "4,4,18,8,26,8")
        #expect(page.diagnostics.isEmpty)
        _ = try await page.evaluateConsole("item.style.width = '16px'", in: page.console, session: session)
        _ = page.layout(viewport: viewport)
        #expect(page.nextTaskDeadline != nil)
        page.close()
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func observerMutationKeepsRegistrationOrderAndDropsCanceledTargets() async throws {
        let page = Page(
            html: """
                <title>start</title><div></div><span>inline</span><script>
                  const a = document.querySelector('div'), b = document.querySelector('span');
                  new ResizeObserver((entries, self) => {
                    document.title += entries.map(e => e.target.tagName + e.contentRect.width).join();
                    later.unobserve(a);
                    self.disconnect();
                  }).observe(b);
                  const later = new ResizeObserver(entries => {
                    document.title += "/" + entries.map(e => e.target.tagName).join();
                    later.disconnect();
                  });
                  later.observe(a);
                  later.observe(b);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = page.layout(viewport: viewport)
        #expect(try await page.runDueTask(session: session)?.title == "startSPAN0/SPAN")
        _ = page.layout(viewport: viewport)
        #expect(page.nextTaskDeadline == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func callbackReflowDeliversDeeperChangesAndDefersLoops() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <title>start</title><section style="width:31px"><div style="width:12px"></div></section>
                <script>
                  const outer = document.querySelector("section"), inner = document.querySelector("div");
                  addEventListener("error", e => {
                    if (e.message.includes("ResizeObserver loop")) {
                      e.preventDefault();
                      document.title += "!";
                    }
                  });
                  new ResizeObserver((entries, self) => {
                    document.title += "/" + entries.map(e => e.contentRect.width).join();
                    if (entries[0].contentRect.width === 31) requestAnimationFrame(() => document.title += "F");
                    outer.style.width = "42px";
                    inner.style.width = "17px";
                  }).observe(outer);
                  new ResizeObserver(entries => document.title += ":" + entries[0].contentRect.width).observe(inner);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        _ = page.layout(viewport: viewport)
        #expect(try await page.runDueTask(session: session)?.title == "start/31:12:17!")
        _ = page.layout(viewport: viewport)
        #expect(try await page.runDueTask(session: session) == nil)
        clock.withLock { $0 += .milliseconds(50) }
        #expect(try await page.runDueTask(session: session)?.title == "start/31:12:17!F")
        #expect(try await page.runDueTask(session: session)?.title == "start/31:12:17!F/42")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func validatesCallbackReceiverAndBoxBeforeReplacingRegistration() async throws {
        let page = Page(
            html: """
                <div></div><script>
                  const target = document.querySelector("div"), errors = [];
                  const ro = new ResizeObserver(entries => document.title = errors.join());
                  ro.observe(target, null);
                  for (const call of [
                    () => new ResizeObserver(1), () => ro.observe(document), () => ro.unobserve(),
                    () => ro.disconnect.call({}), () => ro.observe(target, 1),
                    () => ro.observe(target, {box: "padding-box"}),
                    () => ro.observe(target, {get box(){throw Error()}})
                  ]) try {call()} catch(e) {errors.push(e.name)}
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = page.layout(viewport: viewport)
        #expect(
            try await page.runDueTask(session: session)?.title
                == "TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,Error"
        )
    }
}
