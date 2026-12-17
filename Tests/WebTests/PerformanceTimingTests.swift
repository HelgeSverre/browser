import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct PerformanceTimingTests {
    let session = BrowserSession()
    let origin = URL(string: "https://example.org/")!

    @Test func lateScriptAndFramesUseTheDocumentClock() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(html: "<title>ready</title>", url: origin)
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        clock.withLock { $0 += .milliseconds(13) }
        _ = try await page.evaluateConsole(
            """
            const originTime = performance.timeOrigin;
            const m = performance.mark("before");
            const event = new Event("pulse");
            requestAnimationFrame(t => {
              if (originTime > 0 && Number.isInteger(originTime) && event.timeStamp === m.startTime &&
                  originTime === performance.timeOrigin && t === performance.now() && Number.isInteger(t))
                document.title = m.startTime + "/" + t;
            });
            """,
            in: page.console,
            session: session
        )
        clock.withLock { $0 += .microseconds(20_300) }
        let title = try await page.runDueTask(session: session)?.title
        #expect(title == "13/33" || title == "13/34")
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        _ = try await page.evaluateConsole(
            "performance.now() + '/' + performance.getEntries().length",
            in: page.console,
            session: session
        )
        #expect(page.console.snapshot.last?.text == "0/0")
    }

    @Test func bufferedEntriesPreserveIdentityAndSortByTime() async throws {
        let page = Page(
            html: """
                <script>
                  const p = window.performance;
                  const first = p.mark("a", {startTime: 8});
                  const data = {value: 3};
                  const last = p.mark("a", {startTime: 2, detail: data});
                  data.value = 4;
                  const end = p.mark("b", {startTime: 6});
                  const span = p.measure("a", "a", "b");
                  const detached = new PerformanceMark("a");
                  const all = p.getEntries();
                  if (p instanceof Performance && p instanceof EventTarget && p === performance &&
                    last instanceof PerformanceMark && detached instanceof PerformanceEntry &&
                    span instanceof PerformanceMeasure && span instanceof PerformanceEntry &&
                    last.detail.value === 3 && span.detail === null && span.toJSON().duration === 4 &&
                    all.length === 4 && all[0] === last && all[1] === span && all[3] === first &&
                    p.getEntriesByName("a", "mark").length === 2 && p.getEntriesByName("a").length === 3) {
                    p.clearMarks("a");
                    p.clearMeasures("b");
                    if (p.getEntriesByType("mark")[0] === end && p.getEntriesByName("a")[0] === span) {
                      p.clearMeasures();
                      p.clearMarks();
                      document.title = p.getEntries().length + "/" + all.length;
                    }
                  }
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.title == "0/4")
    }

    @Test func measureOptionsAndTimingErrors() async throws {
        let page = Page(
            html: """
                <script>
                  const p = performance;
                  const a = p.measure("from", {start: 2, duration: 4});
                  const b = p.measure("to", {duration: 5, end: 9, detail: "ok"});
                  const c = p.measure("back", {start: 6, end: 2});
                  if (a.duration === 4 && b.startTime === 4 && b.detail === "ok" && c.duration === -4 &&
                      p.measure("zero", "navigationStart").startTime === 0) {
                    const errors = [];
                    for (const run of [
                      () => p.mark("navigationStart"),
                      () => p.measure("missing", "absent"),
                      () => p.measure("private", "redirectStart"),
                      () => p.mark("negative", {startTime: -1}),
                      () => p.mark("late", {startTime: Infinity}),
                      () => p.measure("a", {duration: 1}),
                      () => p.measure("b", {start: 0, end: 1, duration: 1}),
                      () => p.measure("c", {end: 1}, "end"),
                      () => p.measure("d", {start: -1}),
                      () => p.now.call({}),
                      () => p.mark("bad", {detail: () => 1})
                    ]) {
                      try { run(); } catch (e) { errors.push(e.name); }
                    }
                    document.title = errors.join(",") + "/" + p.getEntries().length;
                  }
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(
            page.title == "SyntaxError,SyntaxError,InvalidAccessError,"
                + String(repeating: "TypeError,", count: 7)
                + "DataCloneError/4"
        )
    }

    @Test func clearingEntriesReleasesBufferCapacity() async throws {
        let page = Page(
            html: """
                <script>
                  function fill() {
                    for (let i = 0; i < 600; ++i) performance.mark("tick");
                  }
                  fill();
                  performance.clearMarks();
                  fill();
                  document.title = "cleared";
                  fill();
                  document.title = "unbounded";
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.title == "cleared")
        #expect(page.diagnostics == [.scriptResourceLimit])
    }

    @Test func workersHaveSeparateTimelinesAndNoWindowTimingNames() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            """
            const p = self.performance;
            const mark = p.mark("navigationStart");
            p.timeOrigin > 0 && mark.startTime >= 0 && mark.startTime <= p.now()
            """
        )
        #expect(result == .value("true"))
        #expect(await worker.run("performance.getEntries()[0] === mark") == .value("true"))
        #expect(await DedicatedWorkerRuntime().run("performance.getEntries().length") == .value("0"))
    }
}
