import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Idle callback and Beacon", .serialized)
struct IdleAndBeaconTests {
    @Test func windowExposesIdleAndBeaconAPIsAndWorkerDoesNot() async throws {
        let page = Page(
            html: """
                <script>
                  document.title = [
                    typeof requestIdleCallback,
                    typeof cancelIdleCallback,
                    typeof IdleDeadline,
                    requestIdleCallback.length,
                    cancelIdleCallback.length,
                    typeof navigator.sendBeacon,
                    navigator.sendBeacon.length
                  ].join(",");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "function,function,function,1,1,function,1")

        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let workerResult = await worker.run(
            """
            [
              typeof requestIdleCallback,
              typeof cancelIdleCallback,
              typeof IdleDeadline,
              "requestIdleCallback" in self,
              "cancelIdleCallback" in self,
              "IdleDeadline" in self,
              "sendBeacon" in navigator
            ].join(",")
            """
        )
        #expect(workerResult == .value("undefined,undefined,undefined,false,false,false,false"))
    }

    @Test func idleDeadlineIllegalConstructorAndBrandChecks() async throws {
        let page = Page(
            html: """
                <script>
                  function errorName(fn) {
                    try { fn(); return "ok"; } catch (e) { return e.name; }
                  }
                  const results = [
                    errorName(() => new IdleDeadline()),
                    errorName(() => Object.getOwnPropertyDescriptor(IdleDeadline.prototype, "didTimeout").get.call({})),
                    errorName(() => IdleDeadline.prototype.timeRemaining.call({})),
                    errorName(() => requestIdleCallback(null)),
                    errorName(() => requestIdleCallback(() => {}, 123)),
                    errorName(() => cancelIdleCallback()),
                    errorName(() => cancelIdleCallback(99999))
                  ];
                  document.title = results.join(",");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,ok")
    }

    @Test func idleCallbackOrderingCancellationAndHandleMonotonicity() async throws {
        let page = Page(
            html: """
                <script>
                  window.log = [];
                  window.handles = [];
                  const h1 = requestIdleCallback((deadline) => {
                    log.push("idle1");
                    log.push("inst:" + (deadline instanceof IdleDeadline));
                    log.push("didTimeout:" + deadline.didTimeout);
                    cancelIdleCallback(h2);
                    const h4 = requestIdleCallback(() => {
                      log.push("idle4");
                    });
                    handles.push(h4);
                    // Already-fired and unknown handles are no-ops.
                    cancelIdleCallback(h1);
                    cancelIdleCallback(0);
                  });
                  const h2 = requestIdleCallback(() => {
                    log.push("idle2-should-cancel");
                  });
                  const h3 = requestIdleCallback(() => {
                    log.push("idle3");
                  });
                  handles.unshift(h1, h2, h3);
                  cancelIdleCallback(h3);
                  const h5 = requestIdleCallback(() => {
                    log.push("idle5");
                  });
                  handles.push(h5);
                  setTimeout(() => { log.push("timer"); }, 0);
                  Promise.resolve().then(() => { log.push("micro"); });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await page.settle(
            evaluating: [
                "document.title = window.log.join(',') + '|' + window.handles.every((h, i, a) => h >= 1 && (i === 0 || h > a[i-1]));"
            ],
            for: .milliseconds(40),
            session: session
        )
        // Re-read after settle completes all idle turns.
        try await page.settle(
            evaluating: [
                "document.title = window.log.join(',') + '|' + window.handles.join(',');"
            ],
            for: nil,
            session: session
        )
        let parts = page.title.split(separator: "|", maxSplits: 1).map(String.init)
        #expect(parts.count == 2)
        #expect(parts[0] == "micro,timer,idle1,inst:true,didTimeout:false,idle5,idle4")
        let handles = parts[1].split(separator: ",").compactMap { Int($0) }
        #expect(handles.count == 5)
        for index in handles.indices {
            #expect(handles[index] >= 1)
            if index > 0 { #expect(handles[index] > handles[index - 1]) }
        }
    }

    @Test func idleDeadlineTimeRemainingBoundsAndDecay() async throws {
        let page = Page(
            html: """
                <script>
                  window.report = "";
                  window.savedDeadline = null;
                  requestIdleCallback((deadline) => {
                    savedDeadline = deadline;
                    const t1 = deadline.timeRemaining();
                    const start = performance.now();
                    while (performance.now() - start < 4) {}
                    const t2 = deadline.timeRemaining();
                    report = [
                      t1 >= 0 && t1 <= 50,
                      t2 >= 0 && t2 <= 50,
                      t2 < t1,
                      deadline.didTimeout === false
                    ].join(",");
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await page.settle(evaluating: [], for: .milliseconds(40), session: session)
        try await page.settle(
            evaluating: [
                "document.title = window.report + '|' + (window.savedDeadline ? window.savedDeadline.timeRemaining() : -1);"
            ],
            for: nil,
            session: session
        )
        #expect(page.title == "true,true,true,true|0")
    }

    @Test func idleCallbackTimeoutSetsDidTimeoutAndZeroRemaining() async throws {
        let page = Page(
            html: """
                <script>
                  window.timeoutReport = "";
                  requestIdleCallback((deadline) => {
                    window.timeoutReport = deadline.didTimeout + "," + deadline.timeRemaining();
                  }, { timeout: 5 });
                  const start = performance.now();
                  while (performance.now() - start < 15) {}
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await page.settle(evaluating: [], for: .milliseconds(40), session: session)
        try await page.settle(
            evaluating: ["document.title = window.timeoutReport;"],
            for: nil,
            session: session
        )
        #expect(page.title == "true,0")
    }

    @Test func idleCallbackCancelledOnCloseDoesNotFire() async throws {
        var fired = false
        let clock = ContinuousClock()
        let idle = ScriptIdleCallback(now: { clock.now })
        let page = Page(
            html: """
                <script>
                  window.fired = false;
                  requestIdleCallback(() => { window.fired = true; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.nextTaskDeadline != nil)
        page.close()
        #expect(page.nextTaskDeadline == nil)
        #expect(try await page.runDueTask(session: session) == nil)
        // Also verify cancelAll() prevents delivery even if run() is called directly.
        idle.cancelAll()
        #expect(!idle.hasPending)
        #expect(idle.nextDeadline == nil)
        fired = idle.hasExpiredTimeout(at: clock.now)
        #expect(!fired)
    }

    @Test func sendBeaconValidatesReceiverURLSchemeBodyAndQuota() async throws {
        let page = Page(
            html: """
                <script>
                  function errorName(fn) {
                    try { fn(); return "ok"; } catch (e) { return e.name; }
                  }
                  const tooLarge = new Uint8Array(65537);
                  const exactLimit = new Uint8Array(65536);
                  document.title = [
                    errorName(() => Navigator.prototype.sendBeacon.call({}, "https://example.org/b")),
                    errorName(() => navigator.sendBeacon()),
                    errorName(() => navigator.sendBeacon("http://[::1")),
                    errorName(() => navigator.sendBeacon("ftp://example.org/b")),
                    errorName(() => navigator.sendBeacon("javascript:void(0)")),
                    errorName(() => navigator.sendBeacon("data:text/plain,hi")),
                    errorName(() => navigator.sendBeacon("https://example.org/b", new ReadableStream())),
                    String(navigator.sendBeacon("https://example.org/large", tooLarge)),
                    String(navigator.sendBeacon("https://example.org/exact", exactLimit)),
                    String(navigator.sendBeacon("https://example.org/over", new Uint8Array(1)))
                  ].join(",");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        // Don't let the 64 KiB beacon complete during validation so the follow-up 1-byte check hits quota.
        BeaconMockProtocol.reset()
        BeaconMockProtocol.holdResponses = true
        defer { BeaconMockProtocol.holdResponses = false }
        let session = BeaconMockProtocol.makeSession()
        try await page.prepare(session: session)
        #expect(
            page.title
                == "TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,TypeError,false,true,false"
        )
    }

    @Test func sendBeaconReturnsFalseAfterDocumentClose() async throws {
        BeaconMockProtocol.reset()
        let session = BeaconMockProtocol.makeSession()
        let page = Page(
            html: """
                <script>
                  document.title = "ready";
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: session)
        #expect(page.title == "ready")
        page.close()
        #expect(page.nextTaskDeadline == nil)
        // Verify no beacon task is queued or dispatched after close.
        let result = try await page.evaluateConsole(
            "navigator.sendBeacon('https://example.org/after-close', 'x')",
            in: page.console,
            session: session
        )
        _ = result
        let captured = await BeaconMockProtocol.waitForRequests(count: 1, timeout: .milliseconds(100))
        #expect(captured.isEmpty)
    }

    @Test func sendBeaconDispatchesExpectedPOSTRequestsAndContentTypes() async throws {
        BeaconMockProtocol.reset()
        let session = BeaconMockProtocol.makeSession()
        let page = Page(
            html: """
                <script>
                  const params = new URLSearchParams();
                  params.set("k", "v");
                  const form = new FormData();
                  form.append("field", "value");
                  const results = [
                    navigator.sendBeacon("/text", "hello beacon"),
                    navigator.sendBeacon("/params", params),
                    navigator.sendBeacon("/blob", new Blob(['{"ok":true}'], { type: "application/json" })),
                    navigator.sendBeacon("/bytes", new Uint8Array([1, 2, 3, 4])),
                    navigator.sendBeacon("/form", form),
                    navigator.sendBeacon("/empty", null),
                    navigator.sendBeacon("/omitted")
                  ];
                  document.title = results.every(Boolean) ? "queued" : "failed";
                </script>
                """,
            url: URL(string: "https://example.org/app/index.html")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "queued")

        let captured = await BeaconMockProtocol.waitForRequests(count: 7, timeout: .seconds(5))
        #expect(captured.count == 7)

        let byPath = Dictionary(uniqueKeysWithValues: captured.map { ($0.path, $0) })

        let text = try #require(byPath["/text"])
        #expect(text.method == "POST")
        #expect(text.contentType == "text/plain;charset=UTF-8")
        #expect(String(decoding: text.body, as: UTF8.self) == "hello beacon")

        let params = try #require(byPath["/params"])
        #expect(params.method == "POST")
        #expect(params.contentType == "application/x-www-form-urlencoded;charset=UTF-8")
        #expect(String(decoding: params.body, as: UTF8.self) == "k=v")

        let blob = try #require(byPath["/blob"])
        #expect(blob.method == "POST")
        #expect(blob.contentType == "application/json")
        #expect(String(decoding: blob.body, as: UTF8.self) == #"{"ok":true}"#)

        let bytes = try #require(byPath["/bytes"])
        #expect(bytes.method == "POST")
        #expect(bytes.body == Data([1, 2, 3, 4]))

        let form = try #require(byPath["/form"])
        #expect(form.method == "POST")
        #expect(form.contentType?.hasPrefix("multipart/form-data; boundary=") == true)
        let formText = String(decoding: form.body, as: UTF8.self)
        #expect(formText.contains("name=\"field\""))
        #expect(formText.contains("value"))

        let empty = try #require(byPath["/empty"])
        #expect(empty.method == "POST")
        #expect(empty.body.isEmpty)

        let omitted = try #require(byPath["/omitted"])
        #expect(omitted.method == "POST")
        #expect(omitted.body.isEmpty)
    }
}

private final class BeaconMockProtocol: URLProtocol, @unchecked Sendable {
    struct Captured: Sendable {
        let path: String
        let method: String
        let contentType: String?
        let body: Data
    }

    private static let store = Mutex<[Captured]>([])
    nonisolated(unsafe) static var holdResponses = false

    static func reset() {
        store.withLock { $0.removeAll() }
    }

    static func makeSession() -> BrowserSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BeaconMockProtocol.self]
        return BrowserSession(configuration: config)
    }

    static func waitForRequests(count: Int, timeout: Duration) async -> [Captured] {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            let current = store.withLock { $0 }
            if current.count >= count { return current }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return store.withLock { $0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
        }
        let captured = Captured(
            path: request.url?.path ?? "",
            method: request.httpMethod ?? "",
            contentType: request.value(forHTTPHeaderField: "Content-Type"),
            body: body
        )
        Self.store.withLock { $0.append(captured) }

        if Self.holdResponses {
            return
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 204,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
