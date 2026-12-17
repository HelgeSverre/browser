import Foundation
import Layout
import Networking
import Testing
import Web

@Suite struct IntersectionObserverTests {
    let session = BrowserSession()
    let url = URL(string: "https://example.org/")!
    let viewport = CGSize(width: 100, height: 100)

    @Test func reportsEdgesAndThresholdsAfterPaintingScrollAndResize() async throws {
        let page = Page(
            html: """
                <style>body { margin: 0 } header { height: 120px } div { width: 40px; height: 40px }</style>
                <title>initial</title><header></header><div></div>
                <script>
                  const target = document.querySelector("div");
                  const observer = new IntersectionObserver(function(entries, self) {
                    const e = entries[0];
                    if (self === this && self === observer && entries.length === 1 &&
                        e instanceof IntersectionObserverEntry && e.target === target && e.time >= 0 &&
                        e.boundingClientRect instanceof DOMRectReadOnly)
                      document.title = [e.boundingClientRect.top, e.rootBounds.bottom, e.isIntersecting,
                        e.intersectionRect.height, e.intersectionRatio].join();
                  }, { rootMargin: "0px 0px 10%", threshold: [1, 0.5, 0] });
                  observer.observe(target);
                  observer.observe(target);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        #expect(page.nextTaskDeadline == nil)
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        #expect(page.title == "initial")
        #expect(try await page.runDueTask(session: session)?.title == "120,110,false,0,0")
        _ = layout.paint(scroll: 10)
        #expect(try await page.runDueTask(session: session)?.title == "110,110,true,0,0")
        _ = layout.paint(scroll: 11)
        #expect(page.nextTaskDeadline == nil)
        _ = layout.paint(scroll: 30)
        #expect(try await page.runDueTask(session: session)?.title == "90,110,true,20,0.5")
        layout.resize(to: CGSize(width: 200, height: 110))
        _ = layout.paint(scroll: 30)
        #expect(try await page.runDueTask(session: session)?.title == "90,130,true,40,1")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func recordsKeepPaintOrderAndCanBeDrainedBeforeDelivery() async throws {
        let page = Page(
            html: """
                <style>body { margin: 0 } section { height: 20px; overflow: hidden } div { height: 40px }</style>
                <section><div id=a></div></section><div id=b></div>
                <script>
                  const a = document.getElementById('a'), b = document.getElementById('b');
                  const io = new IntersectionObserver(entries => {
                    document.title = entries.map(e => e.target.id).join();
                  }, {root: document});
                  io.observe(b);
                  io.observe(a);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        let layout = page.makeLayout(viewport: viewport)
        let (signal, wake) = AsyncStream<Void>.makeStream()
        let state = page.observeTasks(wake, waitForPaint: true)
        #expect(state.deadline == nil && state.fetching)
        _ = layout.paint(scroll: 0)
        _ = layout.paint(scroll: 45)
        wake.finish()
        var signals = signal.makeAsyncIterator()
        #expect(await signals.next() != nil)
        #expect(await signals.next() == nil)
        _ = try await page.evaluateConsole(
            """
            io.unobserve(a);
            document.title = io.takeRecords().map(e => e.target.id + e.intersectionRatio).join();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "b1,a0.5,a0")
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "b1,a0.5,a0")
        _ = layout.paint(scroll: 80)
        #expect(try await page.runDueTask(session: session)?.title == "b")
        _ = try await page.evaluateConsole("io.disconnect()", in: page.console, session: session)
        _ = layout.paint(scroll: 0)
        #expect(page.nextTaskDeadline == nil)
        _ = try await page.evaluateConsole("io.observe(a)", in: page.console, session: session)
        _ = layout.paint(scroll: 0)
        #expect(page.nextTaskDeadline != nil)
        page.close()
        #expect(try await page.runDueTask(session: session) == nil)
    }

    @Test func emptyAndDetachedTargetsDifferAndObserverExceptionsDoNotBlockDelivery() async throws {
        let page = Page(
            html: """
                <title>start</title><div style="height:0"></div><script>
                  const target = document.querySelector("div");
                  new IntersectionObserver(() => {
                    queueMicrotask(() => document.title += "A");
                    throw new Error("sample");
                  }).observe(target);
                  const second = new IntersectionObserver(entries => {
                    document.title += entries.map(e => [e.isIntersecting, e.intersectionRatio].join()).join("/");
                  });
                  second.observe(target);
                  second.observe(document.createElement("div"));
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        _ = page.layout(viewport: viewport)
        #expect(try await page.runDueTask(session: session)?.title == "startAtrue,1/false,0")
        #expect(page.diagnostics == [.scriptRuntimeFailure])
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func convertsAndValidatesObserverOptionsAndTargets() async throws {
        let page = Page(
            html: """
                <script>
                  const observe = options => new IntersectionObserver(() => {}, options);
                  const io = observe({threshold:[1, .25], rootMargin:"1px 5%"});
                  const errors = [];
                  for (const call of [
                    () => observe({threshold:-1}),
                    () => observe({threshold:NaN}),
                    () => observe({rootMargin:"1em"}),
                    () => io.observe(document),
                    () => io.disconnect.call({})
                  ]) try { call() } catch (e) { errors.push(e.name) }
                  if (io.root === null && Object.isFrozen(io.thresholds) && observe({threshold:[]}).thresholds[0] === 0)
                    document.title = [io.rootMargin, io.thresholds.join(), errors.join()].join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "1px 5% 1px 5%|0.25,1|RangeError,TypeError,SyntaxError,TypeError,TypeError")
    }
}
