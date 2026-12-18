import ConformanceSupport
import Foundation
import Networking
import Testing

@testable import Web

@Suite("WebSocket")
struct WebSocketTests {
    @Test func validatesArgumentsBeforeConnectingAndCountsBytesAfterClose() async throws {
        let page = Page(
            html: """
                <base href="https://example.test/path/">
                <script>
                  function error(f) { try { f(); } catch (e) { return e.name; } }
                  const ws = new WebSocket("../stream?a", new Set(["one", "ONE"]));
                  const values = [
                    error(() => WebSocket("/")),
                    error(() => new WebSocket("file:///x")),
                    error(() => new WebSocket("/#")),
                    error(() => new WebSocket("/", ["a", "a"])),
                    error(() => new WebSocket("/", "a b")),
                    ws instanceof EventTarget, ws.url, ws.readyState === WebSocket.CONNECTING,
                    ws.protocol, ws.extensions, ws.binaryType,
                    error(() => ws.send("x")), error(() => ws.close(2999)),
                    error(() => ws.close(undefined, "bye")),
                    error(() => ws.close(1000, "é".repeat(62)))
                  ];
                  ws.close(3000, "é".repeat(61));
                  ws.send("é");
                  ws.send(new Uint8Array(4).subarray(1));
                  values.push(ws.readyState === ws.CLOSING, ws.bufferedAmount);
                  ws.onerror = e => values.push(e.type, ws.readyState === ws.CLOSED, e.target === ws);
                  ws.addEventListener("close", e => {
                    ws.send(new Blob(["a"]));
                    values.push(e instanceof CloseEvent, e.isTrusted, e.code, e.wasClean, ws.bufferedAmount);
                    document.title = values.join("|");
                  });
                  values.push("sync");
                </script>
                """,
            url: URL(string: "http://base.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "TypeError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|true|wss://example.test/stream?a|true|||blob|InvalidStateError|InvalidAccessError|InvalidAccessError|SyntaxError|true|5|sync|error|true|true|true|true|1006|false|6"
        )
    }

    @Test func connectionSourcesPermitSecureUpgradesOnly() throws {
        let origin = URL(string: "http://host.test/")!
        let secure = URL(string: "https://host.test/socket")!
        for source in ["http:", "http://host.test", "host.test", "'self'", "ws:", "wss:"] {
            #expect(cspSourceMatches(source, url: secure, documentURL: origin))
        }
        for source in ["https:", "wss:", "host.test", "'self'"] {
            #expect(!cspSourceMatches(source, url: origin, documentURL: secure))
        }
        #expect(!cspSourceMatches("'self'", url: URL(string: "https://host.test:8443")!, documentURL: origin))
        #expect(!matchesCSPOrigin(secure, origin))
    }

    @Test func policyFailureIsAsynchronousAndKeepsTheListenerAlive() async throws {
        try await withWebSocketEchoServer { url in
            let page = Page(
                html: """
                    <meta http-equiv="Content-Security-Policy" content="connect-src 'none'">
                    <script>
                      const log = [];
                      (() => {
                        const ws = new WebSocket("\(url.absoluteString)");
                        ws.onopen = () => { log.push("opened"); ws.close(); };
                        ws.onerror = () => log.push("error");
                        ws.onclose = e => {
                          const event = new CloseEvent("custom", {code: 3456, reason: "ok", wasClean: true});
                          document.title = [...log, e.code, e.reason, event.code, event.reason, event.wasClean].join();
                        };
                      })();
                      queueMicrotask(() => log.push("job"));
                    </script>
                    """,
                url: URL(string: "http://example.test/")!
            )
            defer { page.close() }
            let session = BrowserSession()
            try await page.prepare(session: session)
            try await drainImports(on: page, session: session)
            #expect(page.diagnostics.isEmpty)
            #expect(page.title == "job,error,1006,,3456,ok,true")
        }
    }

    @Test(arguments: [false, true])
    func exchangesMessagesInOrderAndChoosesBinaryTypeAtDispatch(worker: Bool) async throws {
        try await withWebSocketEchoServer(selectedProtocol: "chat") { url in
            let script = """
                const ws = new WebSocket("\(url.absoluteString)", ["news", "chat"]);
                const log = [];
                ws.onopen = function(event) {
                  log.push(this === ws, event.type, ws.readyState, ws.protocol);
                  const view = new Uint8Array([0, 66, 0]);
                  ws.send("é");
                  ws.send(new Blob(["A"]));
                  ws.send(new DataView(view.buffer, 1, 1));
                  view[1] = 0;
                  log.push(ws.bufferedAmount);
                  queueMicrotask(() => log.push("job"));
                };
                ws.onmessage = async e => {
                  if (typeof e.data === "string") {
                    log.push(e instanceof MessageEvent, e.origin === new URL(ws.url).origin, e.data);
                  } else if (e.data instanceof Blob) {
                    ws.binaryType = "arraybuffer";
                    ws.binaryType = "ignored";
                    log.push(await e.data.text());
                  } else {
                    log.push(e.data instanceof ArrayBuffer, new Uint8Array(e.data)[0]);
                    ws.close(1000, "bye");
                  }
                };
                ws.onclose = e => {
                  log.push(ws.readyState, e.code, e.reason, e.wasClean, ws.bufferedAmount);
                  \(worker ? "postMessage(log.join()); close();" : "document.title = log.join();")
                };
                """
            let owner = """
                const worker = new Worker("worker.js");
                worker.onmessage = e => document.title = e.data;
                """
            let page = Page(
                html: """
                    <meta http-equiv="Content-Security-Policy" content="connect-src ws://127.0.0.1:*">
                    <script>\(worker ? owner : script)</script>
                    """,
                url: URL(string: "http://example.test/")!
            )
            defer { page.close() }
            page.workerScriptLoader = { _ in script }
            let session = BrowserSession()
            try await page.prepare(session: session)
            try await drainImports(on: page, session: session)
            #expect(page.diagnostics.isEmpty)
            #expect(page.title == "true,open,1,chat,4,job,true,true,é,A,true,66,3,1000,bye,true,0")
        }
    }
}
