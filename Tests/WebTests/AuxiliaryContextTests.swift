import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

class WindowPageProtocol: URLProtocol, @unchecked Sendable {
    class func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [self]
        return BrowserSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    func html(for url: URL) -> String { "" }

    func headers(for url: URL) -> [String: String] { [:] }

    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: headers(for: url).merging(["Content-Type": "text/html"]) { value, _ in value }
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(html(for: url).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LifecycleProtocol: WindowPageProtocol, @unchecked Sendable {
    override func headers(for url: URL) -> [String: String] {
        url.path == "/isolated" ? ["Cross-Origin-Opener-Policy": "same-origin"] : [:]
    }

    override func html(for url: URL) -> String {
        switch url.path {
        case "/listen":
            """
            <script>
            const child = open("/slow");
            const listener = () => document.title = "stale";
            child.onload = listener;
            </script>
            """
        case "/slow":
            """
            <script>
            const script = document.createElement("script");
            script.src = "/later.js";
            document.head.appendChild(script);
            </script>
            """
        case "/later.js": "void 0;"
        case "/independent":
            """
            <script>
            sessionStorage.setItem("key", "value");
            if (open("", "_blank", "noopener") === null) document.title = "detached";
            </script>
            """
        case "/creator": "<script>open()</script>"
        case "/start":
            """
            <script>
            window.name = "kept";
            open("", "panel");
            open("", "detached", "noopener");
            </script>
            """
        case "/source":
            """
            <base href="/nested/"><script>
            const child = open("discarded");
            child.onload = () => document.title += child.location.pathname;
            onmessage = e => document.title += e.data;
            Promise.resolve().then(() => child.location = "provisional");
            </script>
            """
        case "/nested/provisional":
            """
            <script>
            opener.postMessage("early", "*");
            open();
            opener.opener = null;
            opener = null;
            close();
            </script>
            <iframe srcdoc="<script>parent.opener = null;</script>"></iframe>
            """
        case "/destination":
            """
            <iframe srcdoc="<script>
            const source = parent.opener;
            source.opener = null;
            parent.opener = null;
            if (source.opener === null && parent.opener === null) document.title = 'cleared';
            </script>"></iframe>
            """
        default: "<title>Complete</title>"
        }
    }
}

struct AuxiliaryContextTests {
    private let session = LifecycleProtocol.session()
    private final class Host: Sendable { let commands = Mutex<[AuxiliaryCommand]>([]) }

    @Test(arguments: [true, false])
    func supersedingNavigationPreservesActiveOpenerAndInitialLoad(_ replaceLog: Bool) async throws {
        let host = Host()
        let root = AuxiliaryContext(allowWithoutActivation: true) { [weak host] command in
            host?.commands.withLock { $0.append(command) }
        }
        defer { root.close() }
        let creator = try await Page.load(
            URL(string: "https://example.test/creator")!,
            session: session,
            options: Page.LoadOptions(history: NavigationHistory(), context: root)
        )
        defer { creator.close() }
        guard case .open(let source) = host.commands.withLock({ $0.popLast() }) else {
            Issue.record("Expected a window with an opener")
            return
        }
        defer { source.close() }
        let blank = try #require(source.takeInitialPage())
        defer { blank.close() }
        let page = try await Page.load(
            URL(string: "https://example.test/source")!,
            session: session,
            options: Page.LoadOptions(history: blank.history, context: source)
        )
        defer { page.close() }
        #expect(page.diagnostics.isEmpty)
        let batch = host.commands.withLock {
            let events = $0
            $0.removeAll()
            return events
        }
        guard batch.count == 2, case .open(let context) = batch[0],
            case .navigate(let destination, let navigation) = batch[1]
        else {
            Issue.record("Expected one tab and its final navigation")
            return
        }
        defer { context.close() }
        #expect(destination === context)
        #expect(navigation.url.path == "/nested/provisional")
        #expect(navigation.replace)
        let initial = try #require(context.takeInitialPage())
        defer { initial.close() }
        #expect(initial.url.absoluteString == "about:blank")
        #expect(initial.linkBaseURL.absoluteString == "https://example.test/nested/")
        #expect(initial.windowDocument.origin == page.windowDocument.origin)
        let window = initial.windowDocument.window
        let (signals, wake) = AsyncStream.makeStream(of: Void.self)
        defer { wake.finish() }
        #expect(page.observeTasks(wake, waitForPaint: true).fetching)
        let log = NetworkLog()
        do {
            let discarded = try await Page.load(
                navigation.url,
                session: session,
                options: Page.LoadOptions(
                    networkLog: log,
                    history: initial.history,
                    context: context,
                    auxiliary: navigation
                ),
                progress: { phase in
                    if phase == .complete {
                        if replaceLog { _ = log.navigate() } else { context.cancelPendingNavigation() }
                    }
                }
            )
            discarded.close()
            Issue.record("Superseded page was returned")
        } catch is CancellationError {}
        #expect(!context.isClosed)
        #expect(window.active === initial.windowDocument)
        #expect(window.opener === page.windowDocument.window)
        #expect(page.windowDocument.opener === creator.windowDocument.window)
        #expect(host.commands.withLock { $0.isEmpty })
        #expect(page.nextTaskDeadline == nil)
        let loaded = try await Page.load(
            URL(string: "https://example.test/destination")!,
            session: session,
            options: Page.LoadOptions(
                history: initial.history,
                context: context,
                replacing: initial.history.current
            )
        )
        defer { loaded.close() }
        initial.close()
        #expect(loaded.history.previous == nil)
        #expect(window.active === loaded.windowDocument)
        #expect(loaded.inlineFrames.values.first?.page.title == "cleared")
        #expect(window.opener == nil)
        #expect(page.windowDocument.opener == nil)
        wake.finish()
        var iterator = signals.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "/destination")
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func leavingAnIsolatedDocumentReenablesIndependentWindows() async throws {
        let host = Host()
        let root = AuxiliaryContext(allowWithoutActivation: true) { [weak host] command in
            host?.commands.withLock { $0.append(command) }
        }
        defer { root.close() }
        let restricted = try await Page.load(
            URL(string: "https://example.test/isolated")!,
            session: session,
            options: Page.LoadOptions(history: NavigationHistory(), context: root)
        )
        defer { restricted.close() }
        let page = try await Page.load(
            URL(string: "https://example.test/independent")!,
            session: session,
            options: Page.LoadOptions(history: restricted.history, context: root)
        )
        defer { page.close() }
        #expect(page.title == "detached")
        guard case .open(let child) = host.commands.withLock({ $0.first }) else {
            Issue.record("The previous document's isolation policy blocked a fresh window")
            return
        }
        defer { child.close() }
        let initial = try #require(child.takeInitialPage())
        defer { initial.close() }
        #expect(initial.windowDocument.opener == nil)
        #expect(initial.windowDocument.origin.httpOrigin == nil)
        #expect(initial.linkBaseURL == initial.url)
        #expect(!initial.windowDocument.fetchClient.isActive)
        let storage = try #require(initial.sessionStorage.area(for: page.url, ancestors: []))
        #expect(storage.get("key") == nil)
    }

    @Test func replacingAnUnfinishedInitialNavigationDiscardsItsLoadHandler() async throws {
        let host = Host()
        let root = AuxiliaryContext(allowWithoutActivation: true) { [weak host] command in
            host?.commands.withLock { $0.append(command) }
        }
        defer { root.close() }
        let page = try await Page.load(
            URL(string: "https://example.test/listen")!,
            session: session,
            options: Page.LoadOptions(history: NavigationHistory(), context: root)
        )
        defer { page.close() }
        guard case .navigate(let context, let navigation) = host.commands.withLock({ $0.last }) else {
            Issue.record("Expected an initial navigation")
            return
        }
        defer { context.close() }
        let initial = try #require(context.takeInitialPage())
        let pending = try await Page.load(
            navigation.url,
            session: session,
            options: Page.LoadOptions(
                history: initial.history,
                context: context,
                auxiliary: navigation,
                replacing: initial.history.current
            )
        )
        initial.close()
        defer { pending.close() }
        #expect(pending.isLoadPending)
        let script = try #require(page.scripts).context
        #expect(try script.evaluate("child.onload === listener").description == "true")
        let next = try await Page.load(
            URL(string: "https://example.test/next")!,
            session: session,
            options: Page.LoadOptions(history: pending.history, context: context)
        )
        defer { next.close() }
        pending.close()
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title != "stale")
        #expect(try script.evaluate("child.onload === listener").description == "false")
    }

    @Test func windowNameFollowsTargetNameAndCrossSiteNavigation() async throws {
        let host = Host()
        let root = AuxiliaryContext(allowWithoutActivation: true) { [weak host] command in
            host?.commands.withLock { $0.append(command) }
        }
        defer { root.close() }
        let first = try await Page.load(
            URL(string: "https://a.example.test/start")!,
            session: session,
            options: Page.LoadOptions(history: NavigationHistory(), context: root)
        )
        defer { first.close() }
        let opened = host.commands.withLock {
            let batch = $0
            $0.removeAll()
            return batch
        }
        guard opened.count == 2, case .open(let namedContext) = opened[0],
            case .open(let noopenerContext) = opened[1]
        else {
            Issue.record("Expected two opened auxiliary contexts")
            return
        }
        defer {
            namedContext.close()
            noopenerContext.close()
        }
        let namedInitial = try #require(namedContext.takeInitialPage())
        defer { namedInitial.close() }
        #expect(namedInitial.windowDocument.window.name == "panel")
        let noopenerInitial = try #require(noopenerContext.takeInitialPage())
        defer { noopenerInitial.close() }
        #expect(noopenerInitial.windowDocument.window.name == "")

        // Cross-site navigation with an active opener preserves window.name.
        let crossSitePeer = try await Page.load(
            URL(string: "https://other.test/peer")!,
            session: session,
            options: Page.LoadOptions(
                history: namedInitial.history,
                context: namedContext,
                replacing: namedInitial.history.current
            )
        )
        defer { crossSitePeer.close() }
        #expect(crossSitePeer.windowDocument.window.name == "panel")

        // Close the auxiliary so the top-level window has no peers, then navigate same-site and cross-site.
        namedContext.close()
        let sameSite = try await Page.load(
            URL(string: "https://b.example.test/next")!,
            session: session,
            options: Page.LoadOptions(history: first.history, context: root)
        )
        defer { sameSite.close() }
        #expect(sameSite.windowDocument.window.name == "kept")

        let crossSite = try await Page.load(
            URL(string: "https://other.test/away")!,
            session: session,
            options: Page.LoadOptions(history: sameSite.history, context: root)
        )
        defer { crossSite.close() }
        #expect(crossSite.windowDocument.window.name == "")
    }
}
