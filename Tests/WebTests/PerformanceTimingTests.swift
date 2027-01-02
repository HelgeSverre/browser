import DOM
import Foundation
import JavaScript
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct PerformanceTimingTests {
    let session = BrowserSession()
    let origin = URL(string: "https://example.org/")!

    @Test func navigationTimingFollowsTheDocumentAcrossRestartAndReload() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TimingProtocol.self]
        let session = BrowserSession(configuration: configuration)
        for reload in [false, true] {
            let page = try await Page.load(
                reload ? origin : origin.appending(path: "start"),
                source: reload ? .userReload(.sameSite) : .direct,
                session: session
            )
            defer { page.close() }
            try await drainImports(on: page, session: session)
            #expect(page.diagnostics.isEmpty)
            #expect(page.title == "start/dom/load/navigation")
            _ = try await page.evaluateConsole(
                """
                const snapshot = nav.toJSON();
                const restarted = 0 < nav.criticalCHRestart && nav.criticalCHRestart <= nav.redirectStart &&
                  nav.redirectCount === 1 && nav.redirectStart <= nav.redirectEnd && nav.redirectEnd <= nav.fetchStart;
                const m = performance.mark("x", { startTime: 0 });
                performance.measure("interval", "domInteractive", "loadEventEnd");
                const all = performance.getEntries().filter(e => e.entryType !== "visibility-state");
                performance.clearMarks();
                performance.clearMeasures();
                if (snapshot.name === location.href && snapshot.entryType === "navigation" &&
                    snapshot.criticalCHRestart === nav.criticalCHRestart &&
                    snapshot.loadEventEnd >= nav.loadEventStart && snapshot.duration === nav.loadEventEnd &&
                    all[0] === nav && all[1] === m && performance.getEntries().length === 2 &&
                    performance.getEntriesByName(location.href, "navigation")[0] === nav &&
                    !performance.getEntriesByName(location.href, "mark").length)
                  document.title = nav.type + "/" + (restarted ? "restart" : String(nav.criticalCHRestart));
                """,
                in: page.console,
                session: session
            )
            #expect(page.title == (reload ? "reload/0" : "navigate/restart"))
        }
    }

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
        #expect(page.console.snapshot.last?.text == "0/1")
    }

    @Test(arguments: [Duration.zero, .milliseconds(3), .milliseconds(50)])
    func frameWorkUsesTheTimeUntilTheNextOpportunity(lateness: Duration) async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(
            html: """
                <script>
                  requestAnimationFrame(() => {
                    document.title = "one";
                    work();
                    requestAnimationFrame(() => {
                      document.title = "two";
                      work(); work(); work();
                      queueMicrotask(() => requestAnimationFrame(() => document.title = "three"));
                    });
                  });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let context = try #require(try page.scriptRealm(using: session)).context
        context.setHostFunction("work") { _ in
            clock.withLock { $0 += .milliseconds(8) }
            return .undefined
        }

        let first = try #require(page.nextTaskDeadline)
        let interval = first - start
        clock.withLock { $0 = first + lateness }
        #expect(try await page.runDueTask(session: session)?.title == "one")
        #expect(try await page.runDueTask(session: session) == nil)
        let second = try #require(page.nextTaskDeadline)
        // A slightly late wake uses the remaining budget. A missed frame starts a new interval.
        let expected = lateness < interval ? first + interval : first + lateness + interval
        #expect(second == expected)
        clock.withLock { $0 = second }
        #expect(try await page.runDueTask(session: session)?.title == "two")
        // The previous callback took longer than a frame. Its microtask's
        // request is due now, without replaying missed opportunities.
        #expect(try await page.runDueTask(session: session)?.title == "three")
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func animationFramesAdoptVisibleCadenceAndRetainFallbackAndCancellation() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let page = Page(html: "<title>ready</title>", url: origin)
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })

        page.setAnimationFrameInterval(.milliseconds(8))
        _ = try await page.evaluateConsole(
            """
            const cancelled = requestAnimationFrame(() => document.title += "cancelled");
            cancelAnimationFrame(cancelled);
            requestAnimationFrame(() => document.title += "visible");
            """,
            in: page.console,
            session: session
        )
        let visible = try #require(page.nextTaskDeadline)
        #expect(visible == start + .milliseconds(8))

        // A display can increase its cadence while a callback is already queued.
        page.setAnimationFrameInterval(.milliseconds(4))
        let faster = try #require(page.nextTaskDeadline)
        #expect(faster == start + .milliseconds(4))
        clock.withLock { $0 = faster }
        #expect(try await page.runDueTask(session: session)?.title == "readyvisible")
        #expect(page.nextTaskDeadline == nil)

        page.setAnimationFrameInterval(nil)
        _ = try await page.evaluateConsole(
            "requestAnimationFrame(() => document.title = 'fallback')",
            in: page.console,
            session: session
        )
        #expect(page.nextTaskDeadline == faster + .seconds(1.0 / 60))
    }

    @Test func legacyWindowTimingHasStableEpochValues() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TimingProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = try await Page.load(origin, session: session)
        defer { page.close() }
        try await drainImports(on: page, session: session)
        _ = try await page.evaluateConsole(
            """
            const timing = performance.timing;
            const snapshot = timing.toJSON();
            let timingBrand = false;
            try { PerformanceTiming.prototype.toJSON.call({}); } catch (error) {
              timingBrand = error.name === "TypeError";
            }
            const epoch = value => Math.trunc(performance.timeOrigin + value);
            const fields = [
              "unloadEventStart", "unloadEventEnd", "redirectStart", "redirectEnd",
              "fetchStart", "domainLookupStart", "domainLookupEnd", "connectStart", "connectEnd",
              "secureConnectionStart", "requestStart", "responseStart", "responseEnd",
              "domInteractive", "domContentLoadedEventStart", "domContentLoadedEventEnd",
              "domComplete", "loadEventStart", "loadEventEnd"
            ];
            if (typeof PerformanceTiming === "function" && timing instanceof PerformanceTiming &&
                timing === performance.timing && timing.navigationStart === performance.timeOrigin &&
                timing.domLoading === 0 && timing.fetchStart >= performance.timeOrigin &&
                fields.every(name => Number.isInteger(timing[name]) &&
                  ((nav[name] === 0 && timing[name] === 0) || timing[name] === epoch(nav[name]))) &&
                fields.every(name => snapshot[name] === timing[name]) &&
                snapshot.navigationStart === timing.navigationStart && timingBrand &&
                performance.navigation instanceof PerformanceNavigation &&
                performance.navigation === performance.navigation &&
                performance.navigation.type === PerformanceNavigation.TYPE_NAVIGATE &&
                performance.navigation.toJSON().redirectCount === nav.redirectCount)
              document.title = "legacy-timing";
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "legacy-timing")

        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        #expect(
            await worker.run("typeof performance.timing + '/' + typeof PerformanceTiming")
                == .value("undefined/undefined")
        )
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
                  const all = p.getEntries().filter(e => e.entryType !== "visibility-state");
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
        #expect(page.title == "1/4")
    }

    @Test func performanceObserverDeliversBufferedAndLiveEntries() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [], p = performance;
                  const before = p.mark("before", {startTime: 3});
                  const observer = new PerformanceObserver(function(list, self, options) {
                    log.push(this === observer && self === observer, options?.droppedEntriesCount,
                      list.getEntries().map(e => e.name).join("+"),
                      list.getEntriesByType("mark")[0] === live,
                      list.getEntriesByName("before", "mark")[0] === before);
                    observer.disconnect();
                    p.mark("after");
                    document.title = log.join();
                  });
                  observer.observe({type: "mark", buffered: true});
                  const live = p.mark("live", {startTime: 1});
                  Promise.resolve().then(() => log.push("promise"));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "promise,true,0,live+before,true,true")
    }

    @Test(
        "Paint entries mark the first frame that shows anything and the first with content",
        arguments: [
            ("", []),
            ("<div style='height:9px;background:navy'></div>", ["first-paint"]),
            ("<p style='color:transparent'>a</p>", []),
            ("<p style='height:9px;background:navy;background-clip:text'></p>", []),
            (
                "<p style='background:navy;background-clip:text;color:transparent'>a</p>",
                ["first-paint", "first-contentful-paint"]
            ),
            ("<iframe srcdoc='text'></iframe>", ["first-paint"]),
            ("<p>text</p>", ["first-paint", "first-contentful-paint"]),
        ]
    )
    func paintTiming(body: String, expected: [String]) async throws {
        let page = Page(html: "<style>iframe{border:0}</style><body>\(body)<script></script>", url: origin)
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        func names() async throws -> [String] {
            _ = try await page.evaluateConsole(
                """
                document.title = performance.getEntriesByType("paint").filter(e =>
                  e instanceof PerformancePaintTiming && e.duration === 0 && e.startTime <= performance.now()
                ).map(e => e.name).join();
                """,
                in: page.console,
                session: session
            )
            return page.title.split(separator: ",").map(String.init)
        }
        #expect(try await names().isEmpty)
        _ = page.layout(viewport: CGSize(width: 200, height: 100))
        #expect(try await names() == expected)
        _ = page.layout(viewport: CGSize(width: 200, height: 100))
        #expect(try await names() == expected)
    }

    @Test func paintAndVisibilityEntriesReachBufferedAndLiveObservers() async throws {
        let page = Page(
            html: """
                <body><script>
                  const log = [];
                  function observe(type) {
                    new PerformanceObserver(list => {
                      for (const e of list.getEntries()) log.push(e.name + (e.startTime ? "" : "@0"));
                      document.title = log.join();
                    }).observe({type, buffered: true});
                  }
                  observe("visibility-state");
                  document.onvisibilitychange = () => {
                    log.push(performance.getEntriesByType("visibility-state").length);
                    document.body.textContent = "content";
                    observe("paint");
                  };
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "visible@0")
        page.updateVisibility(hidden: true)
        try await drainImports(on: page, session: session)
        #expect(page.title == "visible@0,2,hidden")
        _ = page.layout(viewport: CGSize(width: 200, height: 100))
        try await drainImports(on: page, session: session)
        #expect(page.title == "visible@0,2,hidden,first-paint,first-contentful-paint")
        #expect(page.diagnostics.isEmpty)
    }

    private func press(_ key: KeyboardEventDetails, on page: Page) async throws {
        let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: .key(key, down: true))
        _ = try await page.runDueTask(session: session, input: input)
    }

    @Test func eventEntriesLastUntilTheFrameThatShowsTheirEffect() async throws {
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <body><p>text</p><script>
                  const log = [];
                  function observe(type, durationThreshold) {
                    new PerformanceObserver(list => {
                      for (const e of list.getEntries())
                        log.push([type, e.name, e.duration, e.target === document.body, e.interactionId,
                          e instanceof PerformanceEventTiming && e.toJSON().cancelable === true &&
                          e.startTime <= e.processingStart && e.processingStart <= e.processingEnd].join());
                    }).observe({type, buffered: true, durationThreshold});
                  }
                  onkeydown = e => { if (e.key === "a") document.querySelector("p").textContent = "next"; };
                  observe("event", 1);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        _ = page.layout(viewport: CGSize(width: 200, height: 100))
        for name in ["b", "a"] {
            var key = KeyboardEventDetails(key: name, code: "Key" + name.uppercased())
            key.time = clock.withLock { $0 }
            try await press(key, on: page)
            try await drainImports(on: page, session: session)
        }
        clock.withLock { $0 += .milliseconds(120) }
        _ = page.layout(viewport: CGSize(width: 200, height: 100))
        _ = try await page.evaluateConsole(
            "observe('first-input'); observe('event'); dispatchEvent(new Event('keydown'));",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        _ = try await page.evaluateConsole(
            """
            const counts = performance.eventCounts;
            document.title = [...log, counts.get("keydown"), counts.get("click"), counts.has("scroll"),
              [...counts].length === counts.size, performance.interactionCount,
              performance.getEntriesByType("event").length].join(" ");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "event,keydown,120,true,2,true first-input,keydown,0,true,1,true event,keydown,120,true,2,true 2 0 false true 2 0"
        )
    }

    @Test func largestContentfulPaintReportsGrowingContentUntilInput() async throws {
        let page = Page(
            html: """
                <style>body, p { margin: 0; font: 10px/10px monospace } img { display: block }</style>
                <p id="first">ab</p><script>
                  const log = [];
                  function observe() {
                    new PerformanceObserver(list => {
                      for (const e of list.getEntries())
                        log.push([e.id, e.element === document.getElementById(e.id), e.url.slice(0, 5),
                          e.url ? e.size : e.size > 0, e.startTime === e.renderTime,
                          e instanceof LargestContentfulPaint].join());
                    }).observe({type: "largest-contentful-paint", buffered: true});
                  }
                  observe();
                  function add(html) { document.body.insertAdjacentHTML("beforeend", html); }
                  function image(id, size, natural) {
                    add(`<img id="${id}" width="${size}" height="${size}" src="data:image/svg+xml,` +
                      `<svg xmlns='http://www.w3.org/2000/svg' width='${natural}' height='${natural}'></svg>">`);
                  }
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        func present(_ script: String) async throws {
            _ = try await page.evaluateConsole(script, in: page.console, session: session)
            try await drainImports(on: page, session: session)
            _ = page.layout(viewport: CGSize(width: 200, height: 200))
            try await drainImports(on: page, session: session)
        }
        try await present("")
        try await present("image('enlarged', 50, 2); image('native', 40, 40); image('smaller', 30, 30)")
        try await press(KeyboardEventDetails(key: "a", code: "KeyA"), on: page)
        try await present("image('late', 60, 60)")
        try await present("observe()")
        _ = try await page.evaluateConsole(
            "document.title = [...log, performance.getEntriesByType('largest-contentful-paint').length].join(' ')",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        let entries = "first,true,,true,true,true native,true,data:,1600,true,true"
        #expect(page.title == "\(entries) \(entries) 0")
    }

    @Test func performanceObserverOptionsReplaceListsAndPreserveSingleTypeMode() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [], p = performance, supported = PerformanceObserver.supportedEntryTypes;
                  const observer = new PerformanceObserver(() => log.push("unexpected"));
                  function observe(options) {
                    try { observer.observe(options); } catch (e) { log.push(e.name); }
                  }
                  observe({});
                  observe({entryTypes: ["mark"], type: "mark"});
                  observe({entryTypes: []});
                  observe({entryTypes: ["unknown", "mark"]});
                  observe({entryTypes: ["measure"]});
                  observe({entryTypes: ["unknown"]});
                  p.mark("ignored");
                  const span = p.measure("span");
                  log.push(observer.takeRecords()[0] === span, observer.takeRecords().length);
                  observer.disconnect();
                  observe({type: "mark"});
                  const other = new PerformanceObserver(() => log.push("unexpected"));
                  try { other.observe({type: "unknown"}); } catch (e) { log.push(e.name); }
                  other.observe({type: "measure", buffered: true});
                  other.observe({type: "mark"});
                  p.mark("next");
                  log.push(other.takeRecords().map(e => e.name).join("+"));
                  other.disconnect();
                  if (Object.isFrozen(supported) && supported.join() === "event,first-input,largest-contentful-paint,mark,measure,navigation,paint,resource,visibility-state")
                    document.title = log.join();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "TypeError,TypeError,true,0,InvalidModificationError,span+next")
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
                + "DataCloneError/5"
        )
    }

    @Test func clearingMarksPreservesAllLaterEntries() async throws {
        let page = Page(
            html: """
                <script>
                  function fill() {
                    for (let i = 0; i < 600; ++i) performance.mark("tick");
                  }
                  fill();
                  performance.clearMarks();
                  fill();
                  fill();
                  document.title = String(performance.getEntriesByName("tick").length);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.title == "1200")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func workersHaveSeparateTimelinesAndNoWindowTimingNames() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            """
            const p = self.performance;
            const mark = p.mark("navigationStart");
            p.timeOrigin > 0 && mark.startTime >= 0 && mark.startTime <= p.now() &&
              typeof PerformanceNavigationTiming === "undefined" && !p.getEntriesByType("navigation").length &&
              !PerformanceObserver.supportedEntryTypes.includes("navigation")
            """
        )
        #expect(result == .value("true"))
        #expect(await worker.run("performance.getEntries()[0] === mark") == .value("true"))
        #expect(await DedicatedWorkerRuntime().run("performance.getEntries().length") == .value("0"))
    }
}

private final class TimingProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if request.url?.path == "/start" {
            let redirect = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "/"]
            )!
            client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [
                "Content-Type": "text/html",
                "Accept-CH": "Sec-CH-UA-Arch",
                "Critical-CH": "Sec-CH-UA-Arch",
            ]
        )!
        let body = """
            <script>
              const nav = performance.getEntriesByType("navigation")[0];
              new PerformanceObserver(list => {
                const [entry] = list.getEntriesByType("navigation");
                if (entry === nav && entry.loadEventEnd >= entry.loadEventStart)
                  document.title += "/navigation";
              }).observe({type: "navigation"});
              nav.criticalCHRestart = -1;
              if (nav instanceof PerformanceNavigationTiming && nav instanceof PerformanceResourceTiming &&
                  nav instanceof PerformanceEntry && nav.name === location.href && nav.startTime === 0 &&
                  nav.duration === 0 && nav.domInteractive === 0 && nav.initiatorType === "navigation" &&
                  nav.responseStatus === 200 && nav.responseEnd >= nav.responseStart &&
                  nav.responseStart >= nav.requestStart && nav.requestStart >= nav.fetchStart)
                document.title = "start";
              document.addEventListener("DOMContentLoaded", () => {
                if (nav.domInteractive >= nav.responseEnd && nav.domContentLoadedEventStart >= nav.domInteractive &&
                    nav.domContentLoadedEventEnd === 0 && nav.domComplete === 0) document.title += "/dom";
              });
              addEventListener("load", () => {
                if (nav.domContentLoadedEventEnd >= nav.domContentLoadedEventStart &&
                    nav.domComplete >= nav.domContentLoadedEventEnd && nav.loadEventStart >= nav.domComplete &&
                    nav.loadEventEnd === 0) document.title += "/load";
              });
            </script>
            """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
