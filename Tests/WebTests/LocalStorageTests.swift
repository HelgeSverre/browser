import Foundation
import Networking
import Testing

@testable import Web

@Suite struct LocalStorageTests {
    private let origin = URL(string: "https://a.example.test/")!

    @Test(arguments: ["localStorage", "sessionStorage"])
    func storagePropertiesAndMethodsUseTheSameOrderedStrings(_ property: String) async throws {
        let page = Page(
            html: #"""
                <script>
                  const s = \#(property);
                  s.setItem(null, 3);
                  s.b = false;
                  s.setItem("null", "first");
                  s.setItem("length", "hidden");
                  s.setItem("getItem", "also hidden");
                  if (window.\#(property) === s && s instanceof Storage && s.length === 4 &&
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

    @Test func profilesRestoreStorageOrderAndKeepPartitionsAndReadOnlyChangesSeparate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let otherOrigin = try #require(URL(string: "https://b.example.test/"))
        let embedded = [otherOrigin]

        do {
            let session = BrowserSession(storageDirectory: directory)
            let first = try #require(session.localStorage.area(for: origin, ancestors: []))
            #expect(first.set("é", to: "first"))
            #expect(first.set("e\u{301}", to: "second"))
            let frame = try #require(session.localStorage.area(for: origin, ancestors: embedded))
            #expect(frame.set("é", to: "embedded"))
        }

        do {
            let session = BrowserSession(storageDirectory: directory, isReadOnly: true)
            let first = try #require(session.localStorage.area(for: origin, ancestors: []))
            #expect(first.keys.map { Array($0.utf8) } == ["é", "e\u{301}"].map { Array($0.utf8) })
            #expect(first.get("é") == "first")
            #expect(first.get("e\u{301}") == "second")
            first.clear()
            #expect(try #require(session.localStorage.area(for: origin, ancestors: [])).count == 0)
        }

        do {
            let session = BrowserSession(storageDirectory: directory)
            let first = try #require(session.localStorage.area(for: origin, ancestors: []))
            #expect(first.get("é") == "first")
            first.remove("é")
            let frame = try #require(session.localStorage.area(for: origin, ancestors: embedded))
            #expect(frame.get("é") == "embedded")
            frame.clear()
        }

        let session = BrowserSession(storageDirectory: directory)
        let first = try #require(session.localStorage.area(for: origin, ancestors: []))
        #expect(first.get("é") == nil)
        #expect(first.get("e\u{301}") == "second")
        #expect(try #require(session.localStorage.area(for: origin, ancestors: embedded)).count == 0)
        #expect(try #require(session.localStorage.area(for: otherOrigin, ancestors: [])).count == 0)
        let otherSession = BrowserSession(storageDirectory: directory.appending(path: "other"))
        #expect(try #require(otherSession.localStorage.area(for: origin, ancestors: [])).count == 0)
    }

    @Test(arguments: ["localStorage", "sessionStorage"])
    func opaqueOrSandboxedOriginsThrowOnAccess(_ property: String) async throws {
        for url in [origin, URL(string: "data:text/html,example")!] {
            let page = Page(
                html: """
                    <script>
                      try { \(property); } catch (e) {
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

    @Test func storageEventsUseTheRecipientsAreaAndSkipUnchangedValues() async throws {
        let session = BrowserSession()
        let peer = Page(
            html: """
                <title>events</title><script>
                const empty = new StorageEvent('storage');
                let invalid = false;
                try { new StorageEvent('storage', {storageArea:{}}) } catch (e) { invalid = e instanceof TypeError; }
                if (invalid && empty.key === null && empty.newValue === null &&
                    empty.oldValue === null && empty.storageArea === null && empty.url === '')
                  window.onstorage = e => {
                    if (e instanceof StorageEvent && e.isTrusted && !e.bubbles && !e.cancelable &&
                        e.target === window && e.storageArea === localStorage && e.url === location.href + '#writer')
                      document.title += '/' + e.key + ':' + e.oldValue + ':' + e.newValue;
                  };
                </script>
                """,
            url: origin
        )
        try await peer.prepare(session: session)
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        #expect(peer.observeTasks(wake, waitForPaint: true).fetching)
        let writer = Page(
            html: """
                <title>writer</title><script>
                onstorage = () => document.title = 'self';
                history.replaceState(null, '', '#writer');
                sessionStorage.x = 'other';
                localStorage.x = 1;
                localStorage.setItem('x','1');
                localStorage.x = 2;
                delete localStorage.x;
                localStorage.removeItem('x');
                localStorage.y = 3;
                localStorage.clear();
                localStorage.clear();
                </script>
                """,
            url: origin
        )
        try await writer.prepare(session: session)
        wake.finish()
        var iterator = signals.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        #expect(peer.title == "events")
        while try await peer.runDueTask(session: session) != nil {}
        while try await writer.runDueTask(session: session) != nil {}
        #expect(peer.title == "events/x:null:1/x:1:2/x:2:null/y:null:3/null:null:null")
        #expect(writer.title == "writer")
        #expect(peer.diagnostics.isEmpty && writer.diagnostics.isEmpty)
    }

    @Test(arguments: ["localStorage", "sessionStorage"])
    func rejectedWritesLeaveAllStorageEntriesIntact(_ property: String) async throws {
        let page = Page(
            html: """
                <script>
                  const s = \(property);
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
