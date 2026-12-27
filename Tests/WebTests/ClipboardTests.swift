import DOM
import Foundation
import Layout
import Networking
import Testing

@testable import Web

@Suite struct ClipboardTests {
    private func clickElement(_ element: Node, on page: Page, session: BrowserSession) async throws {
        let id = ObjectIdentifier(element)
        var mouse = MouseEventDetails()
        mouse.button = 0
        mouse.buttons = 1
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(.down, target: id, focus: id, mouse: mouse)
            )
        )
        mouse.buttons = 0
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(.up, target: id, focus: id, mouse: mouse)
            )
        )
    }

    @Test func clipboardInterfacesAreSecureContextOnly() async throws {
        let insecure = Page(
            html: """
                <script>
                  document.title = [
                    "clipboard" in navigator,
                    typeof Clipboard,
                    typeof ClipboardItem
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
                  document.title = [
                    navigator.clipboard instanceof Clipboard,
                    navigator.clipboard instanceof EventTarget,
                    navigator.clipboard === navigator.clipboard,
                    typeof ClipboardItem,
                    ClipboardItem.supports("text/plain"),
                    ClipboardItem.supports("text/html"),
                    ClipboardItem.supports("image/png"),
                    ClipboardItem.supports("web application/x-custom"),
                    ClipboardItem.supports("application/octet-stream"),
                    ClipboardItem.supports("web invalid type")
                  ].join(",");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { secure.close() }
        try await secure.prepare(session: BrowserSession())
        #expect(secure.diagnostics.isEmpty)
        #expect(secure.title == "true,true,true,function,true,true,true,true,false,false")
    }

    @Test func clipboardItemValidationAndGetTypeResolution() async throws {
        let page = Page(
            html: """
                <script>
                  (async () => {
                    function rejectsSync(name, fn) {
                      try { fn(); return false; } catch (e) { return e.name === name; }
                    }
                    if (!rejectsSync("TypeError", () => new ClipboardItem({}))) throw new Error("empty");
                    if (!rejectsSync("TypeError", () => new ClipboardItem({"text/plain": "a"}, {presentationStyle: "bad"}))) {
                      throw new Error("style");
                    }
                    const item = new ClipboardItem({
                      "text/plain": "hello",
                      "text/html": Promise.resolve(new Blob(["<b>hi</b>"], {type: "text/html"}))
                    }, {presentationStyle: "inline"});
                    if (item.presentationStyle !== "inline") throw new Error("presentationStyle");
                    if (item.types !== item.types || !Object.isFrozen(item.types) ||
                        item.types.join(",") !== "text/plain,text/html") {
                      throw new Error("types");
                    }
                    const plainBlob = await item.getType("text/plain");
                    const htmlBlob = await item.getType("text/html");
                    let missingErr = "";
                    try { await item.getType("image/png"); } catch (e) { missingErr = e.name; }
                    document.title = [
                      plainBlob.type, await plainBlob.text(),
                      htmlBlob.type, await htmlBlob.text(),
                      missingErr
                    ].join("|");
                  })().catch(e => { document.title = "err:" + e; });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "text/plain|hello|text/html|<b>hi</b>|NotFoundError")
    }

    @Test func asyncWriteTextAndReadTextEnforceActivationAndRoundTrip() async throws {
        let page = Page(
            html: """
                <button id=copy>Copy</button>
                <button id=read>Read</button>
                <script>
                  navigator.clipboard.writeText("no-gesture").then(
                    () => { document.title = "unexpected"; },
                    (e) => { document.title = "gated:" + e.name; }
                  );
                  document.getElementById("copy").addEventListener("click", async () => {
                    await navigator.clipboard.writeText("copied snippet\\nsecond line");
                    document.title = "wrote";
                  });
                  document.getElementById("read").addEventListener("click", async () => {
                    const text = await navigator.clipboard.readText();
                    document.title = "read:" + JSON.stringify(text);
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "gated:NotAllowedError")
        #expect(page.clipboard.readText() == "")

        let copyButton = try #require(page.document.descendants.first { $0["id"] == "copy" })
        try await clickElement(copyButton, on: page, session: session)
        #expect(page.title == "wrote")
        #expect(page.clipboard.readText() == "copied snippet\nsecond line")

        let readButton = try #require(page.document.descendants.first { $0["id"] == "read" })
        try await clickElement(readButton, on: page, session: session)
        #expect(page.title == #"read:"copied snippet\nsecond line""#)
    }

    @Test(arguments: [
        (ScriptPermissionState.prompt, ScriptPermissionState.granted, "text:kept|items:text/plain", 1),
        (.prompt, .denied, "text:NotAllowedError|items:NotAllowedError", 1),
        (.prompt, .prompt, "text:NotAllowedError|items:NotAllowedError", 1),
        (.denied, .granted, "text:NotAllowedError|items:NotAllowedError", 0),
        (.granted, .denied, "text:kept|items:text/plain", 0),
    ])
    func clipboardReadsFollowTheHostPermission(
        initial: ScriptPermissionState,
        reply: ScriptPermissionState,
        expected: String,
        prompts: Int
    ) async throws {
        let provider = TestPermissionProvider(
            ["clipboard-read": initial],
            reply: reply,
            repliesOnBackgroundQueue: true
        )
        let page = Page(
            html: """
                <button id=read>Read</button>
                <script>
                  document.getElementById("read").addEventListener("click", async () => {
                    const text = navigator.clipboard.readText().then(value => value, e => e.name);
                    const items = navigator.clipboard.read().then(
                      list => list.map(item => item.types.join(",")).join(";"), e => e.name);
                    document.title = "text:" + await text + "|items:" + await items;
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        page.permissions = provider
        page.clipboard.writeText("kept")
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        let readButton = try #require(page.document.descendants.first { $0["id"] == "read" })
        try await clickElement(readButton, on: page, session: session)
        try await waitForResult(on: page, session: session) { $0.title.hasPrefix("text:") }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == expected)
        // Both reads were waiting on the same question, so the host is asked once.
        let requests = provider.requests
        #expect(requests.count == prompts)
        #expect(requests.allSatisfy { $0.name == "clipboard-read" && $0.site == "https://example.test" })
        #expect(requests.allSatisfy { $0.hasTransientActivation })
    }

    @Test func asyncWriteAndReadSupportMultiTypeClipboardItemsAndRejectInvalidTypes() async throws {
        let page = Page(
            html: """
                <button id=run>Run</button>
                <script>
                  document.getElementById("run").addEventListener("click", async () => {
                    try {
                      // Unsupported type rejects with NotAllowedError.
                      let unsupportedErr = "";
                      try {
                        await navigator.clipboard.write([new ClipboardItem({"application/x-bad": "x"})]);
                      } catch (e) { unsupportedErr = e.name; }

                      // Mismatched Blob type rejects with DataError.
                      let mismatchErr = "";
                      try {
                        await navigator.clipboard.write([
                          new ClipboardItem({"text/plain": new Blob(["x"], {type: "text/html"})})
                        ]);
                      } catch (e) { mismatchErr = e.name; }

                      // Valid multi-representation item with Promise values round-trips.
                      const item = new ClipboardItem({
                        "text/plain": Promise.resolve("plain text"),
                        "text/html": new Blob(["<em>rich</em>"], {type: "text/html"}),
                        "web application/x-note": "meta"
                      }, {presentationStyle: "attachment"});
                      await navigator.clipboard.write([item]);
                      const readItems = await navigator.clipboard.read();
                      const first = readItems[0];
                      const p = await (await first.getType("text/plain")).text();
                      const h = await (await first.getType("text/html")).text();
                      const w = await (await first.getType("web application/x-note")).text();
                      document.title = [
                        unsupportedErr, mismatchErr,
                        readItems.length, first.presentationStyle, p, h, w
                      ].join("|");
                    } catch (e) { document.title = "err:" + e; }
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        let runButton = try #require(page.document.descendants.first { $0["id"] == "run" })
        try await clickElement(runButton, on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "NotAllowedError|DataError|1|attachment|plain text|<em>rich</em>|meta"
        )
    }

    @Test func permissionsPolicyBlocksClipboardAccess() async throws {
        let url = URL(string: "https://example.org/")!
        let html = """
            <button id=go>Go</button>
            <script>
              document.getElementById("go").addEventListener("click", async () => {
                try {
                  await navigator.clipboard.writeText("secret");
                  document.title = "allowed";
                } catch (e) {
                  document.title = "denied:" + e.name;
                }
              });
            </script>
            """
        let page = Page(html: html, url: url)
        defer { page.close() }
        let session = BrowserSession()
        let network = DocumentNetwork(navigation: nil)
        network.clientHints.policy = ClientHintPolicy(url: url, permissionsPolicy: ["clipboard-write=()"])
        let now = ContinuousClock.now
        try await page.prepare(
            response: Response(
                data: Data(html.utf8),
                url: url,
                status: 200,
                mimeType: "text/html",
                headers: ["Permissions-Policy": ["clipboard-write=()"]]
            ),
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            screen: nil,
            network: network,
            timeOrigin: now,
            now: { now }
        )
        let button = try #require(page.document.descendants.first { $0["id"] == "go" })
        try await clickElement(button, on: page, session: session)
        #expect(page.title == "denied:NotAllowedError")
        #expect(page.clipboard.readText() == "")
    }
}
