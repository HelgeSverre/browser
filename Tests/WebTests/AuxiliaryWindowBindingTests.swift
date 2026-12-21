import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

struct AuxiliaryWindowBindingTests {
    private let url = URL(string: "https://origin.example.test/dir/page")!

    @Test func anUnsupportedHostStillConvertsWindowArgumentsInOrder() async throws {
        let page = Page(
            html: """
                <script>
                const seen = [];
                const arg = text => ({toString() { seen.push(text); return text }});
                const handle = open(arg("child"), arg("_blank"), arg("noopener"));
                let thrown = false;
                const token = {};
                try { open(arg("next"), {toString() { throw token }}, arg("unused")) }
                catch (error) { thrown = error === token; }
                try { open("http://["); } catch (error) { seen.push(error.name); }
                close();
                if (thrown && handle === null && open() === null && open.length === 0 &&
                    close.length === 0 && !closed && opener === null) document.title = seen.join("/");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "child/_blank/noopener/next/SyntaxError")
    }

    @Test func initialListenersAndSavedMethodsFollowTheWindowLifetime() async throws {
        let session = BindingProtocol.session()
        let commands = Mutex<[AuxiliaryCommand]>([])
        let root = AuxiliaryContext(allowWithoutActivation: true) { command in
            commands.withLock { $0.append(command) }
        }
        defer { root.close() }
        let page = try await Page.load(
            url,
            session: session,
            options: Page.LoadOptions(history: NavigationHistory(), context: root)
        )
        defer { page.close() }
        #expect(page.diagnostics.isEmpty)
        let batch = commands.withLock { $0 }
        guard batch.count == 2, case .open(let child) = batch[0],
            case .navigate(_, let navigation) = batch[1]
        else {
            Issue.record("Expected one auxiliary and its replacement navigation")
            return
        }
        defer { child.close() }
        #expect(navigation.url == URL(string: "https://origin.example.test/base/new?query"))
        let blank = try #require(child.takeInitialPage())
        defer { blank.close() }
        let loaded = try await Page.load(
            navigation.url,
            session: session,
            options: Page.LoadOptions(
                history: blank.history,
                context: child,
                auxiliary: navigation,
                replacing: blank.history.current
            )
        )
        defer { loaded.close() }
        #expect(loaded.diagnostics.isEmpty)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ready:handled:listened")

        loaded.updateFragment(to: URL(string: "#part", relativeTo: navigation.url)!.absoluteURL)
        let script = try #require(page.scripts).context
        #expect(try script.evaluate("String(here)").description == navigation.url.absoluteString + "#part")
        _ = try await page.evaluateConsole(
            "closePeer(); document.title = String(peer.closed)",
            in: page.console,
            session: session
        )
        #expect(page.title == "true")
        #expect(child.isClosed)
        #expect(try script.evaluate("checkClosed()").description == "true")
    }
}

private final class BindingProtocol: WindowPageProtocol, @unchecked Sendable {
    override func html(for url: URL) -> String {
        guard url.path == "/dir/page" else {
            return "<script>if (!closed && opener === window.opener) opener.postMessage('ready')</script>"
        }
        return """
            <base href="/base/"><script>
            const peer = open("about:blank?key#anchor", undefined, null);
            const add = peer.addEventListener, closePeer = peer.close;
            let here, replace;
            onmessage = e => { if (e.source === peer) document.title = e.data; };
            peer.onload = function(e) {
              if (this === peer && e.target === peer && peer.opener === window) {
                here = peer.location;
                replace = here.replace;
                document.title += ":handled";
              }
            };
            const removed = () => document.title += ":removed";
            add("load", removed);
            peer.removeEventListener("load", removed);
            add("load", () => document.title += ":listened", {once: true});
            if (String(peer.location) === "about:blank?key#anchor" &&
                peer.location.search === "?key" && peer.location.hash === "#anchor")
              peer.location.href = {toString() { return "new?query" }};
            function checkClosed() {
              closePeer();
              if (!peer.closed) return false;
              for (const use of [() => add("load", removed), () => replace("late"), () => here.href]) {
                try { use(); return false; } catch (e) { if (e.name !== "SecurityError") return false; }
              }
              return true;
            }
            </script>
            """
    }
}
