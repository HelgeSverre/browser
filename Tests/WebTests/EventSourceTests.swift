import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("EventSource", .serialized)
struct EventSourceTests {
    @Test func exposesInterfaceConstantsBrandChecksAndValidation() async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        let page = Page(
            html: """
                <base href="https://example.test/app/">
                <script>
                  function errorName(fn) {
                    try { fn(); return "ok"; } catch (e) { return e.name; }
                  }
                  const es = new EventSource("events?x=1", { withCredentials: 1 });
                  const esDefault = new EventSource("other");
                  const esNull = new EventSource("null-init", null);
                  const values = [
                    typeof EventSource,
                    EventSource.length,
                    es instanceof EventTarget,
                    EventSource.CONNECTING, EventSource.OPEN, EventSource.CLOSED,
                    EventSource.prototype.CONNECTING, EventSource.prototype.OPEN, EventSource.prototype.CLOSED,
                    es.CONNECTING, es.OPEN, es.CLOSED,
                    es.url,
                    es.withCredentials,
                    esDefault.withCredentials,
                    esNull.withCredentials,
                    es.readyState,
                    errorName(() => EventSource("/x")),
                    errorName(() => new EventSource()),
                    errorName(() => new EventSource("http://[::1")),
                    errorName(() => new EventSource("/x", 123)),
                    errorName(() => Object.getOwnPropertyDescriptor(EventSource.prototype, "url").get.call({})),
                    errorName(() => Object.getOwnPropertyDescriptor(EventSource.prototype, "withCredentials").get.call({})),
                    errorName(() => Object.getOwnPropertyDescriptor(EventSource.prototype, "readyState").get.call({})),
                    errorName(() => Object.getOwnPropertyDescriptor(EventSource.prototype, "onopen").get.call({})),
                    errorName(() => Object.getOwnPropertyDescriptor(EventSource.prototype, "onmessage").set.call({}, null)),
                    errorName(() => Object.getOwnPropertyDescriptor(EventSource.prototype, "onerror").get.call({})),
                    errorName(() => EventSource.prototype.close.call({})),
                    es.onopen, es.onmessage, es.onerror
                  ];
                  es.close();
                  esDefault.close();
                  esNull.close();
                  values.push(es.readyState);
                  document.title = values.map(String).join("|");
                </script>
                """,
            url: URL(string: "http://base.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        // Synchronous close() before task boundary prevents any network request.
        #expect(EventSourceMockProtocol.capturedRequests().isEmpty)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "function", "1", "true",
                    "0", "1", "2",
                    "0", "1", "2",
                    "0", "1", "2",
                    "https://example.test/app/events?x=1",
                    "true", "false", "false",
                    "0",
                    "TypeError", "TypeError", "SyntaxError", "TypeError",
                    "TypeError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError",
                    "null", "null", "null",
                    "2",
                ].joined(separator: "|")
        )

        let workerScript = """
            postMessage([
              typeof EventSource,
              EventSource.CONNECTING,
              EventSource.OPEN,
              EventSource.CLOSED,
              EventSource.prototype instanceof EventTarget
            ].join(","));
            close();
            """
        let workerPage = Page(
            html: """
                <script>
                  const worker = new Worker("worker.js");
                  worker.onmessage = e => { document.title = e.data; };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { workerPage.close() }
        workerPage.workerScriptLoader = { _ in workerScript }
        try await workerPage.prepare(session: session)
        try await drainImports(on: workerPage, session: session)
        #expect(workerPage.diagnostics.isEmpty)
        #expect(workerPage.title == "function,0,1,2,true")
    }

    @Test func parsesStreamingChunksBOMLineEndingsFieldsAndOrigin() async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        let chunks: [Data] = [
            // UTF-8 BOM split across two chunks, followed by a comment and CRLF split.
            Data([0xEF, 0xBB]),
            Data([0xBF]) + Data(": ignored comment\r".utf8),
            // Leading LF completes previous CRLF; multi-byte UTF-8 'é' split across chunks.
            Data("\nunknown: value\r\nid: 7\ndata:  two\ndata:\ttab\ndata: caf".utf8),
            Data([0xC3]),
            Data([0xA9]) + Data("\n\n".utf8),
            // Bare `data` line dispatches empty string; NUL in `id:` is ignored.
            Data("id: bad\0id\nevent: custom\ndata\n\n".utf8),
            // Event type resets to "message" after empty-data block (which still updates lastEventId).
            Data("id: 9\nevent: dropped\n\ndata: after\n\n".utf8),
            // Duplicate event listener close() mid-chunk suppresses the second event.
            Data("data: stop\n\ndata: suppressed\n\n".utf8),
        ]
        EventSourceMockProtocol.enqueue(
            path: "/stream",
            response: .stream(
                status: 200,
                headers: ["Content-Type": "TEXT/EVENT-STREAM; charset=utf-8"],
                chunks: chunks
            )
        )
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const es = new EventSource("/stream");
                  es.onopen = function(e) {
                    log.push("open:" + (this === es) + ":" + e.isTrusted + ":" + es.readyState);
                  };
                  es.addEventListener("message", e => {
                    log.push(
                      "msg:" + (e instanceof MessageEvent) + ":" + e.origin + ":" + e.lastEventId + ":"
                      + JSON.stringify(e.data)
                    );
                    if (e.data === "stop") {
                      es.close();
                      log.push("closed:" + es.readyState);
                      document.title = log.join("|");
                    }
                  });
                  es.addEventListener("custom", e => {
                    log.push("custom:" + e.lastEventId + ":" + JSON.stringify(e.data));
                  });
                </script>
                """,
            url: URL(string: "https://example.test/page")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)

        let requests = EventSourceMockProtocol.capturedRequests()
        #expect(requests.count == 1)
        #expect(requests[0].method == "GET")
        #expect(requests[0].accept == "text/event-stream")
        #expect(requests[0].cacheControl == "no-cache")
        #expect(requests[0].lastEventID == nil)

        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == [
                    "open:true:true:1",
                    #"msg:true:https://example.test:7:" two\n\ttab\ncafé""#,
                    #"custom:7:"""#,
                    #"msg:true:https://example.test:9:"after""#,
                    #"msg:true:https://example.test:9:"stop""#,
                    "closed:2",
                ].joined(separator: "|")
        )
    }

    @Test func usesFinalRedirectURLOriginOnMessageEvents() async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        EventSourceMockProtocol.enqueue(
            path: "/start",
            response: .redirect(
                status: 302,
                location: "https://other.test:8443/final"
            )
        )
        EventSourceMockProtocol.enqueue(
            path: "/final",
            response: .stream(
                status: 200,
                headers: [
                    "Content-Type": "text/event-stream",
                    "Access-Control-Allow-Origin": "*",
                ],
                chunks: [Data("data: redirected\n\n".utf8)]
            )
        )
        let page = Page(
            html: """
                <script>
                  const es = new EventSource("/start");
                  es.onmessage = e => {
                    document.title = e.origin + "|" + e.data;
                    es.close();
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "https://other.test:8443|redirected")
    }

    @Test func reconnectsAfterRetryDelaySendingLastEventID() async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        EventSourceMockProtocol.enqueue(
            path: "/reconnect",
            response: .stream(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                // First stream sets retry: 25, commits id: 42, and leaves uncommitted id: 999.
                chunks: [Data("retry: 25\nretry: invalid\nid: 42\ndata: first\n\nid: 999\n".utf8)]
            )
        )
        EventSourceMockProtocol.enqueue(
            path: "/reconnect",
            response: .stream(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("data: second\n\n".utf8)]
            )
        )
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const es = new EventSource("/reconnect");
                  es.onerror = () => log.push("error:" + es.readyState);
                  es.onmessage = e => {
                    log.push("msg:" + e.lastEventId + ":" + e.data);
                    if (e.data === "second") {
                      es.close();
                      document.title = log.join("|");
                    }
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)

        let requests = EventSourceMockProtocol.capturedRequests()
        #expect(requests.count == 2)
        #expect(requests[0].lastEventID == nil)
        #expect(requests[1].lastEventID == "42")
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "msg:42:first|error:0|msg:42:second")
    }

    @Test func errorHandlerCloseAndCloseMethodCancelPendingReconnect() async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        EventSourceMockProtocol.enqueue(
            path: "/stop-in-error",
            response: .stream(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("retry: 20\ndata: one\n\n".utf8)]
            )
        )
        EventSourceMockProtocol.enqueue(
            path: "/stop-after-error",
            response: .stream(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("retry: 120\ndata: two\n\n".utf8)]
            )
        )
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const a = new EventSource("/stop-in-error");
                  a.onerror = () => {
                    log.push("a:" + a.readyState);
                    a.close();
                  };
                  const b = new EventSource("/stop-after-error");
                  b.onerror = () => {
                    log.push("b:" + b.readyState);
                    setTimeout(() => {
                      b.close();
                      log.push("b-closed:" + b.readyState);
                      document.title = log.join("|");
                    }, 10);
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.nextTaskDeadline == nil)
        try await Task.sleep(for: .milliseconds(160))
        #expect(EventSourceMockProtocol.capturedRequests().count == 2)
        #expect(page.diagnostics.isEmpty)
        let parts = Set(page.title.split(separator: "|").map(String.init))
        #expect(parts == ["a:0", "b:0", "b-closed:2"])
    }

    @Test(
        arguments: [
            (204, Optional("text/event-stream")),
            (404, Optional("text/event-stream")),
            (200, Optional("text/plain")),
            (200, nil),
        ]
    )
    func badStatusOrContentTypeFailsPermanentlyWithoutReconnecting(
        status: Int,
        contentType: String?
    ) async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        EventSourceMockProtocol.enqueue(
            path: "/bad",
            response: .stream(status: status, headers: headers, chunks: [Data("data: ignored\n\n".utf8)])
        )
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const es = new EventSource("/bad");
                  es.onopen = () => log.push("open");
                  es.onmessage = () => log.push("message");
                  es.onerror = () => {
                    log.push("error:" + es.readyState);
                    document.title = log.join("|");
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.nextTaskDeadline == nil)
        #expect(EventSourceMockProtocol.capturedRequests().count == 1)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "error:2")
    }

    @Test func failsPermanentlyOnCrossOriginCORSRejection() async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        EventSourceMockProtocol.enqueue(
            path: "/blocked",
            response: .stream(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("data: secret\n\n".utf8)]
            )
        )
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const es = new EventSource("https://other.test/blocked");
                  es.onopen = () => log.push("open");
                  es.onmessage = () => log.push("message");
                  es.onerror = () => {
                    log.push("error:" + es.readyState);
                    document.title = log.join("|");
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.nextTaskDeadline == nil)
        #expect(EventSourceMockProtocol.capturedRequests().count == 1)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "error:2")
    }

    @Test func worksInsideDedicatedWorkerAndClosesOnTeardown() async throws {
        EventSourceMockProtocol.reset()
        let session = EventSourceMockProtocol.makeSession()
        EventSourceMockProtocol.enqueue(
            path: "/worker-events",
            response: .stream(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("id: w1\nevent: ping\ndata: from-worker\n\n".utf8)]
            )
        )
        let workerScript = """
            const es = new EventSource("/worker-events");
            es.addEventListener("ping", e => {
              postMessage([e.type, e.data, e.lastEventId, e.origin].join("|"));
              es.close();
              close();
            });
            """
        let page = Page(
            html: """
                <script>
                  const worker = new Worker("worker.js");
                  worker.onmessage = e => { document.title = e.data; };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in workerScript }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ping|from-worker|w1|https://example.test")

        // Verify page.close() cancels active EventSource without delivering further events.
        EventSourceMockProtocol.reset()
        EventSourceMockProtocol.enqueue(
            path: "/teardown",
            response: .held(status: 200, headers: ["Content-Type": "text/event-stream"])
        )
        let teardownPage = Page(
            html: """
                <script>
                  const es = new EventSource("/teardown");
                  es.onmessage = () => { document.title = "unexpected"; };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await teardownPage.prepare(session: session)
        #expect(teardownPage.scripts?.fetches.hasPending == true)
        teardownPage.close()
        #expect(teardownPage.nextTaskDeadline == nil)
    }
}

private final class EventSourceMockProtocol: URLProtocol, @unchecked Sendable {
    struct Captured: Sendable {
        let path: String
        let method: String
        let accept: String?
        let cacheControl: String?
        let lastEventID: String?
    }

    enum MockResponse: Sendable {
        case stream(status: Int, headers: [String: String], chunks: [Data])
        case redirect(status: Int, location: String)
        case held(status: Int, headers: [String: String])
    }

    private struct State {
        var queues: [String: [MockResponse]] = [:]
        var captured: [Captured] = []
    }

    private static let state = Mutex(State())
    private let loadingTask = Mutex<Task<Void, Never>?>(nil)

    private struct WeakBox: @unchecked Sendable {
        weak var owner: EventSourceMockProtocol?
    }

    static func reset() {
        state.withLock { $0 = State() }
    }

    static func enqueue(path: String, response: MockResponse) {
        state.withLock { $0.queues[path, default: []].append(response) }
    }

    static func capturedRequests() -> [Captured] {
        state.withLock { $0.captured }
    }

    static func makeSession() -> BrowserSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EventSourceMockProtocol.self]
        return BrowserSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let captured = Captured(
            path: path,
            method: request.httpMethod ?? "",
            accept: request.value(forHTTPHeaderField: "Accept"),
            cacheControl: request.value(forHTTPHeaderField: "Cache-Control"),
            lastEventID: request.value(forHTTPHeaderField: "Last-Event-ID")
        )
        let next = Self.state.withLock { state -> MockResponse? in
            state.captured.append(captured)
            guard var queue = state.queues[path], !queue.isEmpty else { return nil }
            let item = queue.removeFirst()
            state.queues[path] = queue
            return item
        }
        guard let next else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        switch next {
        case .redirect(let status, let location):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .held(let status, let headers):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        case .stream(let status, let headers, let chunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let box = WeakBox(owner: self)
            let task = Task {
                for chunk in chunks {
                    guard let owner = box.owner, !Task.isCancelled else { return }
                    owner.client?.urlProtocol(owner, didLoad: chunk)
                    try? await Task.sleep(for: .milliseconds(5))
                }
                guard let owner = box.owner, !Task.isCancelled else { return }
                owner.client?.urlProtocolDidFinishLoading(owner)
            }
            loadingTask.withLock { $0 = task }
        }
    }

    override func stopLoading() {
        loadingTask.withLock { task in
            task?.cancel()
            task = nil
        }
    }
}
