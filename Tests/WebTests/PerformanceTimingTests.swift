import Foundation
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
                snapshot.navigationStart === timing.navigationStart && timingBrand)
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
                  if (Object.isFrozen(supported) && supported.join() === "mark,measure,navigation,paint,resource,visibility-state")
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
