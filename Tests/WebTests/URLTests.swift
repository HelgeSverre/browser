import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite struct URLTests {
    @Test func fetchDataURLsProduceLocalResponses() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  async function rejected(input) {
                    try { await fetch(input); return "unexpected"; }
                    catch (error) { return error.name; }
                  }
                  async function read() {
                    const plain = await fetch("data:,hello#ignored");
                    const encoded = await fetch("data:text/plain;base64,Y2Fmw6k%3D");
                    document.title = [
                      plain.status, plain.ok, plain.type, plain.url.endsWith("#ignored"),
                      plain.headers.get("content-type"), await plain.text(),
                      encoded.headers.get("content-type"), await encoded.text(),
                      await rejected("data:text/plain;base64,%%%%"),
                      await (await fetch("data:,body", {method: "POST"})).text(),
                    ].join("|");
                  }
                  read().catch(error => document.title = String(error));
                </script>
                """,
            url: URL(string: "https://example.test/path")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "200|true|basic|false|text/plain;charset=US-ASCII|hello|text/plain|café|TypeError|body"
        )
    }

    @Test func fetchDataURLsRespectConnectionPolicyAndAbort() async throws {
        let session = BrowserSession()
        let allowed = Page(
            html: """
                <script>
                  async function read() {
                    const response = await fetch("data:,allowed");
                    const controller = new AbortController();
                    const aborted = fetch("data:,aborted", {signal: controller.signal})
                      .then(() => "unexpected", error => error.name);
                    controller.abort();
                    document.title = [await response.text(), await aborted].join("|");
                  }
                  read().catch(error => document.title = String(error));
                </script>
                """,
            url: URL(string: "https://example.test/path")!
        )
        defer { allowed.close() }
        try await allowed.prepare(session: session, policyHeaders: ["connect-src data:"])
        try await drainImports(on: allowed, session: session)
        #expect(allowed.diagnostics.isEmpty)
        #expect(allowed.title == "allowed|AbortError")

        let blocked = Page(
            html: """
                <script>
                  fetch("data:,blocked").then(
                    () => document.title = "unexpected",
                    error => document.title = error.name
                  );
                </script>
                """,
            url: URL(string: "https://example.test/path")!
        )
        defer { blocked.close() }
        try await blocked.prepare(session: session, policyHeaders: ["connect-src 'none'"])
        try await drainImports(on: blocked, session: session)
        #expect(blocked.title == "TypeError")
    }

    @Test func blobRequestsCaptureBytesBeforeRevocation() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const b = new Blob(["café"], {type: "TEXT/PLAIN"});
                  const u = URL.createObjectURL(b), second = URL.createObjectURL(b);
                  const saved = new Request(u);
                  const pending = fetch(u + "#part");
                  URL.revokeObjectURL(u);
                  URL.revokeObjectURL(u);
                  function rejected(p) { return p.then(() => "unexpected success", e => e.name); }
                  async function read() {
                    const r = await pending;
                    const revoked = await rejected(fetch(u));
                    const head = await rejected(fetch(second, {method: "HEAD"}));
                    const savedResponse = await fetch(saved);
                    const part = await fetch(second, {headers: {Range: "bytes=1-2"}});
                    const body = await r.text();
                    const copy = await savedResponse.text();
                    const slice = await part.text();
                    document.title = [new URL(u).origin, u !== second, r instanceof Response, r.url === u,
                      r.type, r.status, r.statusText, r.headers.get("Content-Type"),
                      r.headers.get("Content-Length"), body, copy, revoked, head,
                      part.status, part.headers.get("Content-Range"), slice].join("|");
                  }
                  read().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://example.test:8080/path")!
        )
        defer { page.close() }
        try await page.prepare(session: session, policyHeaders: ["connect-src 'self'"])
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "https://example.test:8080|true|true|true|basic|200|OK|text/plain|5|café|café|TypeError|TypeError|206|bytes 1-2/5|af"
        )
    }

    @Test func blobURLsRequireTheCreatorsPartitionAndExpireOnClose() async throws {
        let session = BrowserSession()
        let origin = URL(string: "https://example.test/")!
        let other = URL(string: "https://elsewhere.test/")!
        let owner = Page(
            html: "<script>document.title = URL.createObjectURL(new Blob(['shared']))</script>",
            url: origin
        )
        try await owner.prepare(session: session)
        let url = owner.title
        try #require(url.hasPrefix("blob:https://example.test/"))
        func check(
            _ session: BrowserSession,
            _ address: URL,
            ancestors: [URL] = [],
            policy: [String] = [],
            allowed: Bool = false
        ) async throws {
            let reader = Page(
                html: """
                    <script>
                      const pending = fetch('\(url)');
                      if (\(!allowed && policy.isEmpty)) URL.revokeObjectURL('\(url)');
                      pending.then(r => r.text(), e => e.name).then(s => document.title = s);
                    </script>
                    """,
                url: address,
                scripting: true,
                navigationContext: .sameSite,
                inlineFrameContext: InlineFrameContext(ancestorURLs: ancestors, sandboxedOrigin: false)
            )
            defer { reader.close() }
            try await reader.prepare(session: session, policyHeaders: policy)
            try await drainImports(on: reader, session: session)
            #expect(reader.diagnostics.isEmpty)
            #expect(reader.title == (allowed ? "shared" : "TypeError"))
        }
        try await check(session, other)
        try await check(BrowserSession(), origin)
        try await check(session, origin, ancestors: [other])
        try await check(session, origin, policy: ["sandbox allow-scripts"])
        try await check(session, origin, policy: ["connect-src 'none'"])
        try await check(session, origin, allowed: true)
        owner.close()
        try await check(session, origin)
    }

    @Test func moduleResolvesRelativePathsAndKeepsOneLiveQuery() async throws {
        let page = Page(
            html: """
                <script type=module>
                  const u = new URL('../item?a=red blue~&a=2#end', import.meta.url);
                  const p = u.searchParams, initial = u.search;
                  p.append('key', 'a+b');
                  const link = u.href;
                  u.search = 'z=+&z=3';
                  const values = p.getAll('z').join(',');
                  u.href = 'https://other.test/?k=9';
                  if (p === u.searchParams) document.title = [initial, link, values, p.get('k')].join('|');
                </script>
                """,
            url: URL(string: "https://example.test/a/b/index.html")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "?a=red%20blue~&a=2|https://example.test/a/item?a=red+blue%7E&a=2&key=a%2Bb#end| ,3|9"
        )
    }

    @Test func workerURLComponentsAndInvalidInputs() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const u = new URL('https://Name:p@EXAMPLE.test:443');
            u.pathname = 'p/../a b';
            u.port = '8080';
            u.hash = 'part two';
            let errors = 0;
            for (const fail of [() => new URL('/relative'), () => { u.href = 'invalid' },
                                 () => URL.prototype.toString.call(Object.create(URL.prototype)),
                                 () => URLSearchParams.prototype.get.call(u, 'k')]) {
              try { fail(); } catch (e) { if (e instanceof TypeError) errors++; }
            }
            [u.origin, u.toJSON(), URL.canParse('https://a:99999'), URL.parse('/x') === null, errors].join('|')
            """
        )
        #expect(
            result
                == .value(
                    "https://example.test:8080|https://Name:p@example.test:8080/a%20b#part%20two|false|true|4"
                )
        )
    }

    @Test func queryIterationFollowsEditsAndPreservesDuplicateOrder() async {
        let result = await DedicatedWorkerRuntime().run(
            """
            const p = new URLSearchParams([['b','1'],['a','3'],['b','2']]);
            const it = p.entries();
            const first = it.next().value;
            p.sort();
            p.delete('b','1');
            p.append('c','%');
            const copy = new URLSearchParams(p);
            p.forEach((v,k) => { if (k === 'c') p.append('d', v); });
            [first, [...it], [...p.keys()], copy, new URLSearchParams({q:'a b'})].join('|')
            """
        )
        #expect(result == .value("b,1|b,2,c,%,d,%|a,b,c,d|a=3&b=2&c=%25|q=a+b"))
    }

    @Test func liveIterationChargesTheWorkerBudgetForNativeCallbacks() async {
        let worker = DedicatedWorkerRuntime(limits: .init(maximumSteps: 128))
        let result = await worker.run("new URLSearchParams('a=b&'.repeat(256)).forEach(String)")
        guard case .failure(.budgetExceeded) = result else {
            Issue.record("Iteration continued past the execution budget")
            return
        }
    }

    @Test func detachedParametersOutliveTheirURLAndCyclesCanBeCollected() throws {
        let context = JSContext()
        defer { context.invalidate() }
        URLBindings.install(in: context)
        weak var tracked: AnyObject?
        context.setHostFunction("track") { args in
            if case .object(let object) = args.first { tracked = object }
            return .undefined
        }
        try context.evaluate(
            """
            const parse = URL.parse;
            const saved = parse('https://example.test/?a=%2Z%FF+ok').searchParams;
            (() => {
              const u = new URL('https://example.test/');
              u.searchParams.owner = u;
              track(u);
            })();
            globalThis.URL = null;
            """
        )
        context.collectCycles()
        #expect(tracked == nil)
        #expect(try context.evaluate("saved.get('a')").description == "%2Z� ok")
        #expect(try context.evaluate("parse('https://x.test').pathname").description == "/")
    }
}
