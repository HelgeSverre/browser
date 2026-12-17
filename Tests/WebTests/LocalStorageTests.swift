import Foundation
import Networking
import Testing

@testable import Web

@Suite struct LocalStorageTests {
    private let origin = URL(string: "https://a.example.test/")!

    @Test func storagePropertiesAndMethodsUseTheSameOrderedStrings() async throws {
        let page = Page(
            html: #"""
                <script>
                  const s = localStorage;
                  s.setItem(null, 3);
                  s.b = false;
                  s.setItem("null", "first");
                  s.setItem("length", "hidden");
                  s.setItem("getItem", "also hidden");
                  if (window.localStorage === s && s instanceof Storage && s.length === 4 &&
                      s.getItem("length") === "hidden" && s.getItem("getItem") === "also hidden" &&
                      s.key(4294967297.5) === "b" && s.key(-1) === null && s.b === "false") {
                    document.title = Object.keys(s).join(",") + "|" + s.null;
                  }
                  delete s.b;
                  s.removeItem(null);
                  if (s.getItem("b") === null && s.null === undefined && s.length === 2) s.clear();
                  document.title += "|" + s.length;
                </script>
                """#,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "null,b|first|0")
    }

    @Test func storageConvertsArgumentsBeforeWritingAndGuardsTheReceiver() async throws {
        let page = Page(
            html: #"""
                <script>
                  const s = localStorage;
                  s.setItem("é", 1);
                  s["e\u0301"] = 2;
                  const key = {toString() { s.side = 4; return "x"; }};
                  s.setItem(key, {toString() { return s.side; }});
                  let errors = 0;
                  for (const operation of [() => s.key(), () => s.getItem(), () => s.setItem("x"),
                      () => s.removeItem(), () => s.setItem("x", Symbol()), () => s.clear.call({})]) {
                    try { operation(); } catch (e) { if (e instanceof TypeError) errors++; }
                  }
                  Storage.prototype.side = "inherited";
                  if (s.side === "inherited" && !Object.keys(s).includes("side")) {
                    document.title = [s.getItem("é"), s["e\u0301"], s.x, errors].join("/");
                  }
                </script>
                """#,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "1/2/4/6")
    }

    @Test func documentsShareLiveStorageOnlyWithinOneOriginAndSession() async throws {
        let session = BrowserSession()
        let first = Page(
            html: """
                <script>
                  localStorage.saved = "first";
                  setTimeout(() => document.title = localStorage.saved, 0);
                </script>
                """,
            url: origin
        )
        try await first.prepare(session: session)
        let next = Page(
            html: "<script>document.title = localStorage.saved; localStorage.saved = 'next';</script>",
            url: URL(string: "https://A.example.test:443/other")!
        )
        try await next.prepare(session: session)
        #expect(next.title == "first")
        _ = try await first.runDueTask(session: session)
        #expect(first.title == "next")
        for address in [
            "http://a.example.test/", "https://b.example.test/", "https://a.example.test:444/",
            origin.absoluteString,
        ] {
            let url = try #require(URL(string: address))
            let page = Page(html: "<script>document.title = String(localStorage.length)</script>", url: url)
            try await page.prepare(session: url == origin ? BrowserSession() : session)
            #expect(page.title == "0")
        }
    }

    @Test func opaqueOrSandboxedOriginsThrowOnAccess() async throws {
        for url in [origin, URL(string: "data:text/html,example")!] {
            let page = Page(
                html: """
                    <script>
                      try { localStorage; } catch (e) {
                        if (e instanceof DOMException) document.title = e.name + "/" + e.code;
                      }
                    </script>
                    """,
                url: url
            )
            try await page.prepare(
                session: BrowserSession(),
                policyHeaders: url == origin ? ["sandbox allow-scripts"] : []
            )
            #expect(page.title == "SecurityError/18")
        }
    }

    @Test func rejectedWritesLeaveAllStorageEntriesIntact() async throws {
        let page = Page(
            html: """
                <script>
                  const s = localStorage;
                  s.saved = "old";
                  const large = "a".repeat(5 * 1024 * 512);
                  let errors = 0;
                  for (const write of [() => s.setItem("saved", large), () => s.extra = large]) {
                    try { write(); } catch (e) {
                      if (e instanceof DOMException && e.name === "QuotaExceededError" && e.code === 22) errors++;
                    }
                  }
                  document.title = [errors, s.length, s.saved].join("/");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "2/1/old")
    }
}
