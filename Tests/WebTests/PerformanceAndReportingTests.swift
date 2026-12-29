import ConformanceSupport
import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct PerformanceAndReportingTests {
    let origin = URL(string: "https://example.org/")!

    private func makeSession() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResourceAndReportingProtocol.self]
        return BrowserSession(configuration: configuration)
    }

    @Test func exposurePrototypesAndBrandChecksInWindowAndWorker() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <script>
                  const errors = [];
                  const expectTypeError = fn => {
                    try { fn(); errors.push("missing"); }
                    catch (e) { errors.push(e.name); }
                  };
                  const supported = PerformanceObserver.supportedEntryTypes;
                  const mark = performance.mark("m");
                  expectTypeError(() => performance.clearResourceTimings.call({}));
                  expectTypeError(() => performance.setResourceTimingBufferSize.call({}, 10));
                  expectTypeError(() => performance.setResourceTimingBufferSize());
                  expectTypeError(() => Object.getOwnPropertyDescriptor(Performance.prototype, "onresourcetimingbufferfull").get.call({}));
                  expectTypeError(() => Object.getOwnPropertyDescriptor(Performance.prototype, "onresourcetimingbufferfull").set.call({}, null));
                  expectTypeError(() => Object.getOwnPropertyDescriptor(PerformanceResourceTiming.prototype, "initiatorType").get.call(mark));
                  expectTypeError(() => PerformanceResourceTiming.prototype.toJSON.call(mark));
                  expectTypeError(() => new Report());
                  expectTypeError(() => new ReportBody());
                  expectTypeError(() => Report.prototype.toJSON.call({}));
                  expectTypeError(() => Object.getOwnPropertyDescriptor(Report.prototype, "type").get.call({}));
                  expectTypeError(() => Object.getOwnPropertyDescriptor(Report.prototype, "url").get.call({}));
                  expectTypeError(() => Object.getOwnPropertyDescriptor(Report.prototype, "body").get.call({}));
                  expectTypeError(() => ReportBody.prototype.toJSON.call({}));
                  expectTypeError(() => ReportingObserver(() => {}));
                  expectTypeError(() => new ReportingObserver(123));
                  expectTypeError(() => new ReportingObserver(() => {}, "bad"));
                  expectTypeError(() => new ReportingObserver(() => {}, { types: 123 }));
                  expectTypeError(() => ReportingObserver.prototype.observe.call({}));
                  expectTypeError(() => ReportingObserver.prototype.disconnect.call({}));
                  expectTypeError(() => ReportingObserver.prototype.takeRecords.call({}));
                  const ok = supported.includes("resource") &&
                    supported.includes("navigation") &&
                    typeof PerformanceResourceTiming === "function" &&
                    Object.getPrototypeOf(PerformanceNavigationTiming.prototype) === PerformanceResourceTiming.prototype &&
                    typeof performance.clearResourceTimings === "function" &&
                    typeof performance.setResourceTimingBufferSize === "function" &&
                    performance.onresourcetimingbufferfull === null &&
                    typeof ReportingObserver === "function" &&
                    typeof Report === "function" &&
                    typeof ReportBody === "function";
                  document.title = ok + "/" + errors.every(e => e === "TypeError") + "/" + errors.length;
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true/true/21")

        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let workerResult = await worker.run(
            """
            const supported = PerformanceObserver.supportedEntryTypes;
            let brandOK = true;
            for (const fn of [
              () => performance.clearResourceTimings.call({}),
              () => performance.setResourceTimingBufferSize.call({}, 1),
              () => new Report(),
              () => new ReportBody(),
              () => ReportingObserver(() => {}),
              () => new ReportingObserver(null),
              () => ReportingObserver.prototype.observe.call({}),
              () => ReportingObserver.prototype.disconnect.call({}),
              () => ReportingObserver.prototype.takeRecords.call({})
            ]) {
              try { fn(); brandOK = false; } catch (e) { if (e.name !== "TypeError") brandOK = false; }
            }
            supported.includes("resource") &&
              !supported.includes("navigation") &&
              typeof PerformanceResourceTiming === "function" &&
              typeof PerformanceNavigationTiming === "undefined" &&
              typeof performance.clearResourceTimings === "function" &&
              typeof performance.setResourceTimingBufferSize === "function" &&
              performance.onresourcetimingbufferfull === null &&
              typeof ReportingObserver === "function" &&
              typeof Report === "function" &&
              typeof ReportBody === "function" &&
              brandOK
            """
        )
        #expect(workerResult == .value("true"))
    }

    @Test func elementRequestsBelongToTheInitiatingTimeline() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <body>
                <script src="/first.js"></script>
                <iframe src="/child.html"></iframe><iframe srcdoc="local"></iframe>
                <script>
                  const other = document.createElement("script");
                  other.src = "https://other.example/second.js";
                  document.body.appendChild(other);
                  window.onload = () => {
                    const frame = document.querySelector("iframe").contentWindow;
                    function entries(w) {
                      return w.performance.getEntriesByType("resource").map(e =>
                        [e.initiatorType, new URL(e.name).pathname, e.responseStatus].join(":")
                      ).sort().join(",");
                    }
                    const remote = performance.getEntriesByName(other.src, "resource")[0];
                    document.title = [window.runs, frame.runs, entries(window), entries(frame),
                      remote?.decodedBodySize > 0 && remote.contentType === ""].join("|");
                  };
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "2|1|iframe:/child.html:200,script:/first.js:200,script:/second.js:0|script:/inside.js:200|true"
        )
    }

    @Test func imageRequestsJoinTheTimelineBeforeTheirEvents() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <style>
                  body { background: url(/sheet.png) }
                  .late { background: url(/late.png) }
                </style>
                <body>
                <img src="/shared.png"><img src="/shared.png">
                <img srcset="/small.png 1x, /large.png 2x">
                <img src="/damaged.png">
                <script>
                  const observed = [];
                  new PerformanceObserver(list => observed.push(...list.getEntries()))
                    .observe({ type: "resource", buffered: true });
                  const list = () => performance.getEntriesByType("resource");
                  const label = e => e.initiatorType + ":" + new URL(e.name).pathname.slice(1, -4);
                  const load = (image, source) => new Promise(resolve => {
                    image.onload = image.onerror = event =>
                      resolve(event.type + performance.getEntriesByName(image.src, "resource").length);
                    image.src = source;
                  });
                  window.onload = async () => {
                    const initial = list().map(label).sort().join();
                    const events = [
                      await load(new Image(), "/detached.png"),
                      await load(new Image(), "/broken.png"),
                      await load(new Image(), "/shared.png"),
                      await load(new Image(), "https://other.example/remote.png")
                    ].join();
                    const [own] = performance.getEntriesByName(location.origin + "/detached.png");
                    const [remote] = performance.getEntriesByName("https://other.example/remote.png");
                    document.body.className = "late";
                    setTimeout(function wait() {
                      if (!observed.some(e => label(e) === "css:late")) return setTimeout(wait, 5);
                      document.title = [initial, events,
                        own.responseStatus, own.decodedBodySize > 0,
                        own.startTime <= own.responseEnd,
                        remote.responseStatus, remote.decodedBodySize,
                        observed.length === list().length].join("|");
                    }, 5);
                  };
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(
            page.title
                == "css:sheet,img:damaged,img:shared,img:small|load1,error1,load1,load1|200|true|true|0|0|true"
        )
    }

    @Test func recordsFetchAndXHRResourceTimings() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <script>
                  const results = {};
                  (async () => {
                    const res = await fetch("https://example.org/data.txt");
                    const text = await res.text();
                    results.fetchLen = text.length;
                    await new Promise(resolve => {
                      const xhr = new XMLHttpRequest();
                      xhr.open("GET", "https://example.org/xhr.txt");
                      xhr.onload = () => {
                        results.xhrInLoad = performance.getEntriesByName("https://example.org/xhr.txt", "resource").length;
                        results.xhrLen = xhr.responseText.length;
                        resolve();
                      };
                      xhr.send();
                    });
                    const resources = performance.getEntriesByType("resource");
                    const f = performance.getEntriesByName("https://example.org/data.txt", "resource")[0];
                    const x = performance.getEntriesByName("https://example.org/xhr.txt", "resource")[0];
                    const navTypeError = (() => {
                      try { void Object.getOwnPropertyDescriptor(PerformanceNavigationTiming.prototype, "type").get.call(f); return false; }
                      catch (e) { return e.name === "TypeError"; }
                    })();
                    const json = f.toJSON();
                    const ok = resources.length === 2 &&
                      f instanceof PerformanceResourceTiming &&
                      f instanceof PerformanceEntry &&
                      f.entryType === "resource" &&
                      f.initiatorType === "fetch" &&
                      f.responseStatus === 200 &&
                      f.renderBlockingStatus === "non-blocking" &&
                      f.decodedBodySize === results.fetchLen &&
                      f.encodedBodySize === results.fetchLen &&
                      f.startTime >= 0 &&
                      f.duration >= 0 &&
                      f.fetchStart <= f.requestStart &&
                      f.requestStart <= f.responseStart &&
                      f.responseStart <= f.responseEnd &&
                      json.name === f.name &&
                      json.entryType === "resource" &&
                      json.initiatorType === "fetch" &&
                      json.responseStatus === 200 &&
                      json.decodedBodySize === results.fetchLen &&
                      !("detail" in json) &&
                      x instanceof PerformanceResourceTiming &&
                      x.initiatorType === "xmlhttprequest" &&
                      x.responseStatus === 200 &&
                      x.decodedBodySize === results.xhrLen &&
                      results.xhrInLoad === 1 &&
                      navTypeError;
                    document.title = ok ? "ok" : JSON.stringify({
                      count: resources.length,
                      fInitiator: f?.initiatorType,
                      fStatus: f?.responseStatus,
                      fDecoded: f?.decodedBodySize,
                      xInitiator: x?.initiatorType,
                      xhrInLoad: results.xhrInLoad,
                      navTypeError
                    });
                  })();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func clearResourceTimingsAndBufferFullManagement() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <script>
                  (async () => {
                    performance.mark("keep-mark");
                    performance.measure("keep-measure");
                    performance.setResourceTimingBufferSize(1);
                    let handlerEvents = 0;
                    let listenerEvents = 0;
                    performance.onresourcetimingbufferfull = ev => {
                      handlerEvents += 1;
                    };
                    performance.addEventListener("resourcetimingbufferfull", ev => {
                      listenerEvents += 1;
                    });
                    const r1 = await fetch("https://example.org/buf1"); await r1.text();
                    const r2 = await fetch("https://example.org/buf2"); await r2.text();
                    await new Promise(r => setTimeout(r, 0));
                    const afterDrop = performance.getEntriesByType("resource").map(e => e.name.split("/").pop()).join(",");
                    const eventsAfterDrop = handlerEvents + "/" + listenerEvents;

                    // Clearing inside buffer-full handler admits the secondary buffer entry.
                    performance.onresourcetimingbufferfull = () => {
                      handlerEvents += 1;
                      performance.clearResourceTimings();
                    };
                    const r3 = await fetch("https://example.org/buf3"); await r3.text();
                    await new Promise(r => setTimeout(r, 0));
                    const afterClear = performance.getEntriesByType("resource").map(e => e.name.split("/").pop()).join(",");

                    // Growing maxSize inside buffer-full handler keeps both primary and secondary entries.
                    performance.onresourcetimingbufferfull = () => {
                      handlerEvents += 1;
                      performance.setResourceTimingBufferSize(5);
                    };
                    const r4 = await fetch("https://example.org/buf4"); await r4.text();
                    await new Promise(r => setTimeout(r, 0));
                    const afterGrow = performance.getEntriesByType("resource").map(e => e.name.split("/").pop()).join(",");

                    // clearResourceTimings preserves marks and measures.
                    performance.clearResourceTimings();
                    const marks = performance.getEntriesByType("mark").length;
                    const measures = performance.getEntriesByType("measure").length;
                    const resources = performance.getEntriesByType("resource").length;
                    document.title = [afterDrop, eventsAfterDrop, afterClear, afterGrow, marks, measures, resources].join("|");
                  })();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "buf1|1/1|buf3|buf3,buf4|1|1|0")
    }

    @Test func crossOriginTimingAllowOriginRules() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <script>
                  (async () => {
                    const a = await fetch("https://other.example/no-tao"); await a.text();
                    const b = await fetch("https://other.example/tao-star"); await b.text();
                    const c = await fetch("https://other.example/tao-match"); await c.text();
                    const d = await fetch("https://other.example/tao-wrong"); await d.text();
                    const e1 = performance.getEntriesByName("https://other.example/no-tao", "resource")[0];
                    const e2 = performance.getEntriesByName("https://other.example/tao-star", "resource")[0];
                    const e3 = performance.getEntriesByName("https://other.example/tao-match", "resource")[0];
                    const e4 = performance.getEntriesByName("https://other.example/tao-wrong", "resource")[0];
                    const isZeroed = e =>
                      e.redirectStart === 0 && e.redirectEnd === 0 &&
                      e.domainLookupStart === 0 && e.domainLookupEnd === 0 &&
                      e.connectStart === 0 && e.secureConnectionStart === 0 && e.connectEnd === 0 &&
                      e.requestStart === 0 && e.responseStart === 0 &&
                      e.transferSize === 0 && e.encodedBodySize === 0 && e.decodedBodySize === 0 &&
                      e.nextHopProtocol === "" && e.responseStatus === 0 &&
                      Object.isFrozen(e.serverTiming) && !e.serverTiming.length &&
                      e.startTime >= 0 && e.fetchStart >= 0 && e.responseEnd >= e.fetchStart && e.duration >= 0;
                    const isExposed = e =>
                      e.responseStatus === 200 && e.decodedBodySize === 5 && e.encodedBodySize === 5 &&
                      e.serverTiming[0] instanceof PerformanceServerTiming && e.serverTiming === e.serverTiming &&
                      JSON.stringify(e.toJSON().serverTiming) === '[{"name":"cache","duration":2.5,' +
                        '"description":"warm"},{"name":"miss","duration":0,"description":""}]' &&
                      e.startTime >= 0 && e.fetchStart >= 0 && e.responseEnd >= e.fetchStart && e.duration >= 0;
                    document.title = [isZeroed(e1), isExposed(e2), isExposed(e3), isZeroed(e4)].join(",");
                  })();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true")
    }

    @Test func performanceObserverReceivesBufferedAndLiveResourcesEvenWhenFull() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <script>
                  (async () => {
                    performance.setResourceTimingBufferSize(1);
                    const r1 = await fetch("https://example.org/obs1"); await r1.text();
                    const seen = [];
                    await new Promise(resolve => {
                      const obs = new PerformanceObserver(list => {
                        for (const entry of list.getEntries()) {
                          seen.push(entry.name.split("/").pop());
                        }
                        if (seen.length === 2) {
                          obs.disconnect();
                          resolve();
                        }
                      });
                      obs.observe({ type: "resource", buffered: true });
                      fetch("https://example.org/obs2").then(r => r.text());
                    });
                    document.title = seen.join(",") + "/" + performance.getEntriesByType("resource").length;
                  })();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "obs1,obs2/1")
    }

    @Test func reportingObserverDeliversCSPViolationsBufferedAndLive() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <meta http-equiv="Content-Security-Policy" content="connect-src 'none'">
                <script>
                  const log = [];
                  // Trigger a violation before registering the buffered observer.
                  fetch("https://blocked.example/first").catch(() => {});

                  // Observer filtering out csp-violation should receive nothing.
                  const otherObs = new ReportingObserver(reports => {
                    log.push("unexpected:" + reports.length);
                  }, { types: ["deprecation"], buffered: true });
                  otherObs.observe();

                  // takeRecords synchronously drains queued live reports before async delivery.
                  const syncObs = new ReportingObserver(() => {
                    log.push("sync-callback");
                  }, { types: ["csp-violation"] });
                  syncObs.observe();
                  fetch("https://blocked.example/second").catch(() => {});
                  const taken = syncObs.takeRecords();
                  log.push("taken:" + taken.length + ":" + syncObs.takeRecords().length);
                  syncObs.disconnect();

                  // Buffered observer receives both historical reports, and a second observe() does not duplicate them.
                  const bufObs = new ReportingObserver(function(reports, self) {
                    const r = reports[0];
                    const b = r.body;
                    const json = r.toJSON();
                    const bJson = b.toJSON();
                    const bJson2 = b.toJSON();
                    bJson.blockedURL = "mutated";
                    const valid = this === bufObs &&
                      self === bufObs &&
                      reports.length === 2 &&
                      r instanceof Report &&
                      r.type === "csp-violation" &&
                      r.url === location.href &&
                      b instanceof CSPViolationReportBody && b instanceof ReportBody &&
                      Object.keys(b).length === 0 &&
                      b.documentURL === location.href &&
                      b.blockedURL === "https://blocked.example/first" &&
                      b.effectiveDirective === "connect-src" &&
                      b.originalPolicy === "connect-src 'none'" &&
                      b.disposition === "enforce" &&
                      json.type === "csp-violation" &&
                      json.url === location.href &&
                      json.body.blockedURL === "https://blocked.example/first" &&
                      bJson2.blockedURL === "https://blocked.example/first" &&
                      reports[1].body.blockedURL === "https://blocked.example/second";
                    log.push("buf:" + valid);
                    bufObs.disconnect();
                    fetch("https://blocked.example/third").catch(() => {});
                  }, { types: ["csp-violation"], buffered: true });
                  bufObs.observe();
                  bufObs.observe();

                  setTimeout(() => {
                    document.title = log.join("|");
                  }, 10);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "taken:1:0|buf:true")
    }

    @Test func failedSubresourcesRecordStatusBeforeErrorEvent() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <head>
                  <link rel="stylesheet" href="/missing-init.css">
                </head>
                <body>
                  <img src="/missing-init.png">
                  <script>
                    window.scriptErrorStatus = "unset";
                    window.dynamicResults = {};
                    const statusOf = path => {
                      const entry = performance.getEntriesByName(location.origin + path, "resource")[0];
                      return entry ? entry.initiatorType + ":" + entry.responseStatus : "none";
                    };
                  </script>
                  <script src="/missing-init.js" onerror="window.scriptErrorStatus = statusOf('/missing-init.js')"></script>
                  <script>
                    const waitError = (el, path, key) => new Promise(resolve => {
                      el.addEventListener("error", () => {
                        window.dynamicResults[key] = statusOf(path);
                        resolve();
                      });
                      el.addEventListener("load", () => {
                        window.dynamicResults[key] = "loaded";
                        resolve();
                      });
                    });
                    window.onload = async () => {
                      const img = new Image();
                      const imgDone = waitError(img, "/missing-dyn.png", "img");
                      img.src = "/missing-dyn.png";
                      const link = document.createElement("link");
                      link.rel = "stylesheet";
                      const linkDone = waitError(link, "/missing-dyn.css", "link");
                      link.href = "/missing-dyn.css";
                      document.head.appendChild(link);
                      const script = document.createElement("script");
                      const scriptDone = waitError(script, "/missing-dyn.js", "script");
                      script.src = "/missing-dyn.js";
                      document.body.appendChild(script);
                      await Promise.all([imgDone, linkDone, scriptDone]);
                      document.title = [
                        statusOf("/missing-init.css"),
                        statusOf("/missing-init.png"),
                        window.scriptErrorStatus,
                        window.dynamicResults.img,
                        window.dynamicResults.link,
                        window.dynamicResults.script,
                        window.missingScriptRan === undefined
                      ].join("|");
                    };
                  </script>
                </body>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(
            page.title
                == "link:404|img:404|script:404|img:404|link:404|script:404|true"
        )
    }

    @Test func nextHopProtocolAgreesAcrossInitiators() async throws {
        let html = """
            <head><link rel="stylesheet" href="/p.css"></head>
            <body>
              <img src="/p.svg">
              <script src="/p.js"></script>
              <script>
                window.onload = async () => {
                  const response = await fetch("/p.txt");
                  await response.text();
                  await new Promise(resolve => {
                    const xhr = new XMLHttpRequest();
                    xhr.open("GET", "/p-xhr.txt");
                    xhr.onload = resolve;
                    xhr.send();
                  });
                  const missing = new Image();
                  await new Promise(resolve => {
                    missing.onerror = () => {
                      window.missingProto = performance.getEntriesByName(location.origin + "/missing-p.png", "resource")[0];
                      resolve();
                    };
                    missing.src = "/missing-p.png";
                  });
                  const entry = path => performance.getEntriesByName(location.origin + path, "resource")[0];
                  const items = ["/p.css", "/p.svg", "/p.js", "/p.txt", "/p-xhr.txt"].map(entry);
                  const protocols = items.map(e => e ? e.nextHopProtocol : "none");
                  const missingSummary = window.missingProto
                    ? window.missingProto.responseStatus + ":" + window.missingProto.nextHopProtocol
                    : "none";
                  const navigation = performance.getEntriesByType("navigation")[0];
                  document.title = [navigation.nextHopProtocol, response.statusText, protocols.join(","), missingSummary].join("|");
                };
              </script>
            </body>
            """
        let session = BrowserSession(configuration: .ephemeral)
        try await withLoopbackServer { line, _, _ in
            let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            switch path {
            case "/":
                return ("200 OK\r\nContent-Type: text/html", html)
            case "/p.css":
                return ("200 OK\r\nContent-Type: text/css", "body { margin: 0 }")
            case "/p.svg":
                return (
                    "200 OK\r\nContent-Type: image/svg+xml",
                    "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1\" height=\"1\"/>"
                )
            case "/p.js":
                return ("200 OK\r\nContent-Type: text/javascript", "window.pLoaded = true")
            case "/p.txt", "/p-xhr.txt":
                return ("200 OK\r\nContent-Type: text/plain", "ok")
            case "/missing-p.png":
                return ("404 Not Found\r\nContent-Type: image/png", "not found")
            default:
                return ("404 Not Found\r\nContent-Type: text/plain", "")
            }
        } run: { serverURL in
            let page = try await Page.load(serverURL, session: session)
            defer { page.close() }
            try await drainImports(on: page, session: session)
            #expect(page.title == "http/1.1|OK|http/1.1,http/1.1,http/1.1,http/1.1,http/1.1|404:http/1.1")
        }
    }
}

private final class ResourceAndReportingProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        var headers: [String: String] = ["Content-Type": "text/plain"]
        headers["Server-Timing"] = "cache;desc=\"warm\";dur=2.5, miss"
        if url.host == "other.example" {
            headers["Access-Control-Allow-Origin"] = "*"
            switch url.path {
            case "/tao-star", "/second.js":
                headers["Timing-Allow-Origin"] = "*"
            case "/tao-match":
                headers["Timing-Allow-Origin"] = "https://example.org"
            case "/tao-wrong":
                headers["Timing-Allow-Origin"] = "https://unrelated.example"
            default:
                break
            }
        }
        let body: Data
        let status = url.path.hasPrefix("/missing") ? 404 : 200
        switch url.pathExtension {
        case "js":
            headers["Content-Type"] = "text/javascript"
            body =
                status == 404
                ? Data("window.missingScriptRan = true".utf8)
                : Data("window.runs = (window.runs || 0) + 1".utf8)
        case "css":
            headers["Content-Type"] = "text/css"
            body = Data("body { color: red }".utf8)
        case "png":
            headers["Content-Type"] = "image/png"
            let pixel =
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
            let damaged = url.path == "/damaged.png" || url.path == "/broken.png"
            body = damaged ? Data("hello".utf8) : Data(base64Encoded: pixel)!
        case "html":
            headers["Content-Type"] = "text/html"
            body = Data("<script src='/inside.js'></script>".utf8)
        default:
            body = Data("hello".utf8)
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
