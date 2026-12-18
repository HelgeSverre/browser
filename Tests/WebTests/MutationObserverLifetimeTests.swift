import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct MutationObserverLifetimeTests {
    @Test func liveTargetAndPendingRecordsKeepAnInlineObserverReachable() throws {
        let url = URL(string: "https://example.org/")!
        let document = Page(html: "<body></body>", url: url).document
        let body = try #require(document.descendants.first { $0.tag == "body" })
        let bridge = ScriptBridge(
            document: document,
            authorSheets: DocumentStyleSheets(document: document),
            url: url,
            policy: ScriptPolicy(documentURL: url, headerValues: []),
            now: { .now },
            focus: DocumentFocus(document: document),
            computedStyle: { _, _ in [:] }
        )
        weak var delivered: AnyObject?
        bridge.context.setHostFunction("track") { arguments in
            if case .object(let object) = arguments.first { delivered = object }
            return .undefined
        }
        try autoreleasepool {
            try bridge.evaluate(
                """
                new MutationObserver(function(records, observer) {
                  document.title = this === observer ? records[1].removedNodes[0].label : "wrong receiver";
                  track(observer);
                  observer.disconnect();
                }).observe(document.body, { childList: true });
                """
            )
        }
        bridge.context.collectCycles()
        try autoreleasepool {
            try bridge.evaluate(
                """
                document.body.append("value");
                document.body.lastChild.label = "first";
                document.body.lastChild.remove();
                """
            )
        }
        bridge.context.collectCycles()
        autoreleasepool { bridge.checkpoint() }
        bridge.context.collectCycles()
        #expect(delivered == nil)
        #expect(try bridge.context.evaluate("document.title").description == "first")
        try bridge.evaluate("document.body.append('second')")
        bridge.checkpoint()
        #expect(try bridge.context.evaluate("document.title").description == "first")
        #expect(body.mutationRegistrations.isEmpty)

        try bridge.evaluate(
            """
            new MutationObserver(() => {}).observe(document.body, { childList: true });
            document.body.attributes;
            document.body.append("pending");
            """
        )
        bridge.close()
        #expect(body.mutationRegistrations.isEmpty)
    }

    @Test func thrownCallbacksDoNotBlockOtherObservers() async throws {
        let page = Page(
            html: """
                <script>
                  const target = document.body;
                  window.onerror = () => { document.title = "reported/"; };
                  const first = new MutationObserver(() => { throw new Error("failed"); });
                  const second = new MutationObserver(() => { document.title += "delivered"; });
                  first.observe(target, { childList: true });
                  second.observe(target, { childList: true });
                  target.append("value");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics == [.scriptRuntimeFailure])
        #expect(page.title == "reported/delivered")
    }

    @Test func removalQueuesTransientCleanupEvenWithoutChildListRecords() async throws {
        let page = Page(
            html: """
                <section><i></i><b></b></section><script>
                  const parent = document.querySelector("section");
                  const a = document.querySelector("i"), b = document.querySelector("b");
                  let order = "";
                  const options = { attributes: true, subtree: true };
                  const observer = new MutationObserver(() => { order += "observer"; });
                  observer.observe(parent, options);
                  a.remove();
                  Promise.resolve().then(() => {
                    order += "promise";
                    a.id = "late";
                    b.remove();
                    observer.observe(parent, options);
                    b.id = "updated";
                    document.title = order + observer.takeRecords().length;
                  });
                  a.id = "early";
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "observerpromise0")
    }
}
