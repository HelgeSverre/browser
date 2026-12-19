import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

private final class CookieStoreTestProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], String)
    static let handler = Mutex<Handler?>(nil)
    static let recordedCookieHeaders = Mutex<[String: String?]>([:])

    static func reset(handler: Handler?) {
        self.handler.withLock { $0 = handler }
        recordedCookieHeaders.withLock { $0.removeAll() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let cookieHeader = request.value(forHTTPHeaderField: "Cookie")
        if let path = request.url?.path {
            Self.recordedCookieHeaders.withLock { $0[path] = cookieHeader }
        }
        guard let url = request.url, let handler = Self.handler.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, headers, body) = handler(request)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct CookieStoreTests {
    private final class Persistence: Sendable {
        let cookies = Mutex<[Cookie]>([])
    }

    private func makeSession(
        persistence: Persistence? = nil,
        handler: CookieStoreTestProtocol.Handler? = nil
    ) -> BrowserSession {
        CookieStoreTestProtocol.reset(handler: handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CookieStoreTestProtocol.self]
        guard let persistence else { return BrowserSession(configuration: configuration) }
        return BrowserSession(
            configuration: configuration,
            savedCookies: persistence.cookies.withLock { $0 },
            writeCookies: { snapshot in
                persistence.cookies.withLock { $0 = snapshot }
                return true
            }
        )
    }

    @Test func restoringCookiesKeepsHTTPAndBothScriptAPIsInSync() async throws {
        let persisted = Persistence()
        let origin = try #require(URL(string: "https://example.org/"))
        do {
            let session = makeSession(persistence: persisted) { _ in
                (
                    200,
                    [
                        "Set-Cookie": "server=one; Max-Age=3600; Secure; HttpOnly",
                        "Content-Type": "text/html",
                    ],
                    """
                    <script>
                      document.cookie = "document=two; Max-Age=3600";
                      document.cookie = "session=temporary";
                      cookieStore.set({name: "store", value: "three", expires: Date.now() + 3600000})
                        .then(() => document.title = document.cookie);
                    </script>
                    """
                )
            }
            let page = try await Page.load(origin.appending(path: "write"), session: session)
            defer { page.close() }
            #expect(page.title == "document=two; session=temporary; store=three")
        }

        let reopened = makeSession(persistence: persisted) { _ in
            (
                200,
                ["Content-Type": "text/html"],
                """
                <script>
                  (async () => {
                    document.title = document.cookie + "|" + (await cookieStore.get("store")).value;
                    await cookieStore.delete("store");
                    document.cookie = "document=session-only";
                  })();
                </script>
                """
            )
        }
        let page = try await Page.load(origin.appending(path: "read"), session: reopened)
        defer { page.close() }
        #expect(page.title == "document=two; store=three|three")
        #expect(await reopened.documentCookie(for: origin) == "document=session-only")
        let sent = CookieStoreTestProtocol.recordedCookieHeaders.withLock { $0["/read"] ?? nil }
        #expect(sent == "server=one; document=two; store=three")
        let afterDeletion = makeSession(persistence: persisted)
        #expect(await afterDeletion.allCookies().map(\.name) == ["server"])
    }

    private func drain(
        _ page: Page,
        session: BrowserSession,
        until predicate: () -> Bool
    ) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            if page.nextTaskDeadline != nil {
                _ = try await page.runDueTask(session: session)
            } else {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    @Test func exposureInheritanceConstructorAndBrandChecks() async throws {
        let insecure = Page(
            html: """
                <script>
                  document.title = [
                    "cookieStore" in window,
                    typeof CookieStore,
                    typeof CookieChangeEvent
                  ].join(",");
                </script>
                """,
            url: URL(string: "http://example.org/")!
        )
        defer { insecure.close() }
        try await insecure.prepare(session: BrowserSession())
        #expect(insecure.title == "false,undefined,undefined")

        let secure = Page(
            html: """
                <script>
                  (async () => {
                    function throwsType(fn) {
                      try { fn(); return false; } catch (e) { return e instanceof TypeError; }
                    }
                    async function rejectsType(p) {
                      try { await p; return false; } catch (e) { return e instanceof TypeError; }
                    }
                    const cs = window.cookieStore;
                    const checks = [
                      cs instanceof CookieStore,
                      cs instanceof EventTarget,
                      cs === window.cookieStore,
                      typeof CookieChangeEvent === "function",
                      throwsType(() => new CookieStore()),
                      throwsType(() => Object.getOwnPropertyDescriptor(window, "cookieStore").get.call({})),
                      throwsType(() => Object.getOwnPropertyDescriptor(CookieStore.prototype, "onchange").get.call({})),
                      throwsType(() => Object.getOwnPropertyDescriptor(CookieStore.prototype, "onchange").set.call({}, () => {})),
                      throwsType(() => Object.getOwnPropertyDescriptor(CookieChangeEvent.prototype, "changed").get.call(new Event("change"))),
                      throwsType(() => Object.getOwnPropertyDescriptor(CookieChangeEvent.prototype, "deleted").get.call({})),
                      await rejectsType(CookieStore.prototype.get.call({}, "a")),
                      await rejectsType(CookieStore.prototype.getAll.call({})),
                      await rejectsType(CookieStore.prototype.set.call({}, "a", "1")),
                      await rejectsType(CookieStore.prototype.delete.call({}, "a"))
                    ];
                    document.title = checks.every(Boolean) ? "ok" : "fail:" + checks.join(",");
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { secure.close() }
        try await secure.prepare(session: BrowserSession())
        #expect(secure.diagnostics.isEmpty)
        #expect(secure.title == "ok")
    }

    @Test func absentInDedicatedWorker() async throws {
        let session = makeSession { request in
            if request.url?.path == "/worker.js" {
                return (
                    200,
                    ["Content-Type": "text/javascript"],
                    """
                    postMessage([
                      "cookieStore" in self,
                      typeof CookieStore,
                      typeof CookieChangeEvent
                    ].join(","));
                    """
                )
            }
            return (
                200,
                ["Content-Type": "text/html"],
                """
                <script>
                  const w = new Worker("/worker.js");
                  w.onmessage = e => { document.title = e.data; };
                </script>
                """
            )
        }
        let page = try await Page.load(URL(string: "https://example.org/")!, session: session)
        defer { page.close() }
        try await drain(page, session: session) { page.title != "https://example.org/" }
        #expect(page.title == "false,undefined,undefined")
    }

    @Test func cookieChangeEventConstructorAndGetters() async throws {
        let page = Page(
            html: """
                <script>
                  function throwsType(fn) {
                    try { fn(); return false; } catch (e) { return e instanceof TypeError; }
                  }
                  const empty = new CookieChangeEvent("change");
                  const filled = new CookieChangeEvent("change", {
                    bubbles: true,
                    cancelable: true,
                    composed: true,
                    changed: [{ name: "a", value: "1", sameSite: "lax", secure: true, partitioned: true }],
                    deleted: [{ name: "b", value: "2", domain: "example.org", path: "/sub", expires: 1700000000000 }]
                  });
                  const c = filled.changed[0];
                  const d = filled.deleted[0];
                  document.title = [
                    empty instanceof Event,
                    empty instanceof CookieChangeEvent,
                    empty.changed === empty.changed,
                    empty.deleted === empty.deleted,
                    Object.isFrozen(empty.changed),
                    Object.isFrozen(empty.deleted),
                    empty.changed.length,
                    empty.deleted.length,
                    filled.bubbles,
                    filled.cancelable,
                    filled.composed,
                    Object.isFrozen(filled.changed),
                    c.name, c.value, c.domain, c.path, c.expires, c.secure, c.sameSite, c.partitioned,
                    d.name, d.value, d.domain, d.path, d.expires, d.secure, d.sameSite, d.partitioned,
                    throwsType(() => new CookieChangeEvent()),
                    throwsType(() => new CookieChangeEvent("change", 42)),
                    throwsType(() => new CookieChangeEvent("change", { changed: [{ name: "x", sameSite: "bad" }] }))
                  ].join("|");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|true|true|true|true|0|0|true|true|true|true|a|1||/||true|lax|true|b|2|example.org|/sub|1700000000000|false|strict|false|true|true|true"
        )
    }

    @Test func setGetGetAllDeleteAndURLFiltering() async throws {
        let session = BrowserSession()
        let url = URL(string: "https://sub.example.org/app/page")!
        let page = Page(
            html: """
                <script>
                  (async () => {
                    const future = Date.now() + 60000;
                    const r1 = await cookieStore.set("plain", "one");
                    const r2 = await cookieStore.set({
                      name: "scoped",
                      value: "two",
                      path: "/app",
                      expires: future,
                      sameSite: "lax",
                      domain: "example.org",
                      partitioned: true
                    });
                    await cookieStore.set({ name: "other", value: "three", path: "/other" });
                    const plain = await cookieStore.get("plain");
                    const scoped = await cookieStore.get("scoped");
                    const missing = await cookieStore.get("nope");
                    const appAll = await cookieStore.getAll();
                    const rootAll = await cookieStore.getAll({ url: "/" });
                    const relGet = await cookieStore.get({ name: "other", url: "/other/item" });
                    const delRes = await cookieStore.delete({ name: "scoped", domain: "example.org", path: "/app" });
                    const afterDel = await cookieStore.get("scoped");
                    await cookieStore.set({ name: "plain", value: "", expires: Date.now() - 1000 });
                    const afterExpire = await cookieStore.get("plain");
                    document.title = [
                      r1 === undefined && r2 === undefined && delRes === undefined,
                      plain.name, plain.value, plain.domain === null, plain.path, plain.expires === null, plain.secure, plain.sameSite, plain.partitioned,
                      scoped.name, scoped.value, scoped.domain, scoped.path, scoped.expires === future, scoped.secure, scoped.sameSite, scoped.partitioned,
                      missing === null,
                      appAll.map(c => c.name).join(","),
                      rootAll.map(c => c.name).join(","),
                      relGet && relGet.value,
                      afterDel === null,
                      afterExpire === null
                    ].join("|");
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|plain|one|true|/|true|true|strict|false|scoped|two|example.org|/app|true|true|lax|true|true|scoped,plain|plain|three|true|true"
        )
        let persisted = await session.scriptCookies(for: url)
        #expect(persisted.isEmpty)
    }

    @Test func synchronizesWithDocumentCookieHTTPHeadersAndExcludesHttpOnly() async throws {
        let session = makeSession { request in
            if request.url?.path == "/start" {
                return (
                    200,
                    [
                        "Content-Type": "text/html",
                        "Set-Cookie": "secret=hidden; HttpOnly; Secure; Path=/",
                    ],
                    """
                    <script>
                      (async () => {
                        document.cookie = "fromDoc=d1; Path=/; Secure";
                        await cookieStore.set("fromStore", "s1");
                        const docView = document.cookie;
                        const storeItems = (await cookieStore.getAll()).map(c => c.name + "=" + c.value).join(",");
                        const hasSecret = (await cookieStore.get("secret")) !== null;
                        await cookieStore.set("secret", "overwrite");
                        await cookieStore.delete("secret");
                        document.cookie = "order=1; Path=/; Secure";
                        await cookieStore.set("order", "2");
                        document.cookie = "order=3; Path=/; Secure";
                        document.title = [docView, storeItems, hasSecret].join("|");
                      })().catch(e => { document.title = "err:" + e; });
                    </script>
                    """
                )
            }
            return (200, ["Content-Type": "text/html"], "<script></script>")
        }
        let startURL = URL(string: "https://example.org/start")!
        let page = try await Page.load(startURL, session: session)
        defer { page.close() }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "fromDoc=d1; fromStore=s1|fromDoc=d1,fromStore=s1|false")

        let checkURL = URL(string: "https://example.org/check")!
        _ = try await session.navigate(to: checkURL)
        let sent = CookieStoreTestProtocol.recordedCookieHeaders.withLock { $0["/check"] ?? nil } ?? ""
        #expect(sent.contains("secret=hidden"))
        #expect(sent.contains("fromDoc=d1"))
        #expect(sent.contains("fromStore=s1"))
        #expect(sent.contains("order=3"))
    }

    @Test func dispatchesChangeEventsToAddEventListenerAndOnchange() async throws {
        let page = Page(
            html: """
                <script>
                  (async () => {
                    const log = [];
                    cookieStore.addEventListener("change", function (e) {
                      log.push(
                        "L:" + (e instanceof CookieChangeEvent) + ":" +
                        (this === cookieStore && e.target === cookieStore && e.currentTarget === cookieStore) + ":" +
                        Object.isFrozen(e.changed) + ":" + Object.isFrozen(e.deleted) + ":" +
                        e.changed.map(c => c.name + "=" + c.value).join(",") + "/" +
                        e.deleted.map(c => c.name + "=" + c.value).join(",")
                      );
                    });
                    const handler = e => {
                      log.push("H:" + e.changed.map(c => c.name).join(",") + "/" + e.deleted.map(c => c.name).join(","));
                    };
                    cookieStore.onchange = handler;
                    const sameHandler = cookieStore.onchange === handler;
                    const p1 = cookieStore.set("a", "1");
                    const syncFired = log.length !== 0;
                    await p1;
                    await cookieStore.set("a", "1");
                    await cookieStore.set("a", "2");
                    await cookieStore.delete("missing");
                    await cookieStore.delete("a");
                    cookieStore.onchange = null;
                    const cleared = cookieStore.onchange === null;
                    await cookieStore.set("b", "3");
                    document.title = [sameHandler, cleared, !syncFired, log.join("|")].join("||");
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true||true||true||L:true:true:true:true:a=1/|H:a/|L:true:true:true:true:a=2/|H:a/|L:true:true:true:true:/a=2|H:/a|L:true:true:true:true:b=3/"
        )
    }

    @Test func rejectsInvalidInputsAndPrefixes() async throws {
        let page = Page(
            html: """
                <script>
                  (async () => {
                    async function rejectsType(fn) {
                      try { await fn(); return false; } catch (e) { return e instanceof TypeError; }
                    }
                    const cases = [
                      await rejectsType(() => cookieStore.set({ name: "__Host-bad", value: "1", path: "/sub" })),
                      await rejectsType(() => cookieStore.set({ name: "__Host-bad", value: "1", domain: "example.org" })),
                      await rejectsType(() => cookieStore.set({ name: "__http-bad", value: "1" })),
                      await rejectsType(() => cookieStore.set({ name: "__host-http-bad", value: "1" })),
                      await rejectsType(() => cookieStore.set({ name: "a", value: "1", sameSite: "invalid" })),
                      await rejectsType(() => cookieStore.set({ name: "a", value: "1", path: "relative" })),
                      await rejectsType(() => cookieStore.get({ url: "https://other.example.net/" })),
                      await rejectsType(() => cookieStore.getAll({ url: "https://other.example.net/" })),
                      await rejectsType(() => cookieStore.set({ name: "a", value: "1", domain: "other.example.net" })),
                      await rejectsType(() => cookieStore.set({ name: "a", value: "1", domain: "127.0.0.1" })),
                      await rejectsType(() => cookieStore.set({ name: "a", value: "1", domain: ".example.org" })),
                      await rejectsType(() => cookieStore.set({ name: "a", value: "1", domain: "org" })),
                      await rejectsType(() => cookieStore.set("bad=name", "1")),
                      await rejectsType(() => cookieStore.set("bad;name", "1")),
                      await rejectsType(() => cookieStore.set(" bad", "1")),
                      await rejectsType(() => cookieStore.set("bad", "1;2")),
                      await rejectsType(() => cookieStore.set("bad", "x\\ny")),
                      await rejectsType(() => cookieStore.set("", "")),
                      await rejectsType(() => cookieStore.delete(null)),
                      await rejectsType(() => cookieStore.delete(undefined)),
                      await rejectsType(() => cookieStore.delete({ name: "__Host-bad", domain: "example.org" })),
                      await rejectsType(() => cookieStore.delete({ name: "__Host-bad", path: "/sub" })),
                      Object.getOwnPropertyDescriptor(window, "cookieStore").configurable === true,
                      await rejectsType(() => cookieStore.set({ name: "a", value: "1", expires: NaN })),
                      await rejectsType(() => cookieStore.set()),
                      await rejectsType(() => cookieStore.set("only")),
                      await rejectsType(() => cookieStore.set({})),
                      await rejectsType(() => cookieStore.delete()),
                      await rejectsType(() => cookieStore.delete({}))
                    ];
                    await cookieStore.set("__Host-ok", "yes");
                    await cookieStore.set("__Secure-ok", "yes");
                    const ok = (await cookieStore.get("__Host-ok"))?.value === "yes" &&
                      (await cookieStore.get("__Secure-ok"))?.value === "yes";
                    document.title = cases.every(Boolean) && ok ? "ok" : "fail:" + cases.join(",") + ":" + ok;
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func rejectsWithSecurityErrorOnOpaqueOrigin() async throws {
        let session = makeSession { request in
            if request.url?.path == "/frame" {
                return (
                    200,
                    ["Content-Type": "text/html"],
                    """
                    <script>
                      (async () => {
                        async function isSec(fn) {
                          try { await fn(); return false; } catch (e) { return e && e.name === "SecurityError"; }
                        }
                        const results = [
                          await isSec(() => cookieStore.get("a")),
                          await isSec(() => cookieStore.getAll()),
                          await isSec(() => cookieStore.set("a", "1")),
                          await isSec(() => cookieStore.delete("a"))
                        ];
                        parent.postMessage(results.every(Boolean) ? "ok" : results.join(","), "*");
                      })();
                    </script>
                    """
                )
            }
            return (
                200,
                ["Content-Type": "text/html"],
                """
                <iframe sandbox="allow-scripts" src="/frame"></iframe>
                <script>
                  window.onmessage = e => { document.title = e.data; };
                </script>
                """
            )
        }
        let page = try await Page.load(URL(string: "https://example.org/")!, session: session)
        defer { page.close() }
        try await drain(page, session: session) { page.title != "https://example.org/" }
        #expect(page.title == "ok")
    }
}
