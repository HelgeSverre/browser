import CoreGraphics
import DOM
import Foundation
import Graphics
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Links in frames", .serialized)
struct FrameLinkTests {
    private let session = FrameLinkPages.session()
    private let intact = "/[/menu[/inner] /content]"

    @Test func aPlainLinkNavigatesOnlyTheFrameContainingIt() async throws {
        let page = try await load(menu: "")
        defer { page.close() }
        #expect(tree(page) == intact)
        #expect(try await click("/content", in: page) == "none")
        #expect(tree(page) == "/[/menu[/inner] /next]")
        #expect(page.url.path == "/")
        #expect(page.history.previous == nil)
    }

    @Test(
        arguments: [
            ("/inner", "_SELF", "none", "/[/menu[/next] /content]"),
            ("/inner", "content", "none", "/[/menu[/inner] /next]"),
            ("/inner", "menu", "none", "/[/next /content]"),
            ("/inner", "_Parent", "none", "/[/next /content]"),
            ("/inner", "_top", "top", "/[/menu[/inner] /content]"),
            ("/menu", "inner", "none", "/[/menu[/next] /content]"),
            ("/menu", "_parent", "top", "/[/menu[/inner] /content]"),
            ("/", "inner", "none", "/[/menu[/next] /content]"),
            ("/", "", "top", "/[/menu[/inner] /content]"),
            ("/", "_parent", "top", "/[/menu[/inner] /content]"),
            // Names are case-sensitive, unlike the keywords.
            ("/content", "Menu", "new", "/[/menu[/inner] /content]"),
            ("/content", "missing", "new", "/[/menu[/inner] /content]"),
            ("/", "missing", "new", "/[/menu[/inner] /content]"),
            ("/content", "_blank", "new", "/[/menu[/inner] /content]"),
        ]
    )
    func aTargetChoosesANavigable(source: String, target: String, host: String, result: String) async throws {
        let page = try await load(menu: "")
        defer { page.close() }
        #expect(try await click(source, target: target, in: page) == host)
        #expect(tree(page) == result)
    }

    @Test func aModifierOrMiddleClickLeavesTheFrameAlone() async throws {
        var command = MouseEventDetails()
        command.modifiers.metaKey = true
        var middle = MouseEventDetails()
        middle.button = 1
        for mouse in [command, middle] {
            let page = try await load(menu: "")
            defer { page.close() }
            #expect(try await click("/content", target: "menu", mouse: mouse, in: page) == "top")
            #expect(tree(page) == intact)
        }
    }

    @Test(
        arguments: [
            ("", "/menu", "", "none", "/[/next /content]"),
            ("", "/menu", "inner", "none", "/[/menu[/next] /content]"),
            ("", "/menu", "content", "none", "/[/menu[/inner] /content]"),
            ("allow-same-origin", "/menu", "content", "none", "/[/menu[/inner] /content]"),
            ("allow-popups", "/menu", "content", "new", "/[/menu[/inner] /content]"),
            ("", "/menu", "missing", "none", "/[/menu[/inner] /content]"),
            ("allow-popups", "/menu", "_top", "none", "/[/menu[/inner] /content]"),
            ("allow-top-navigation", "/menu", "_top", "top", "/[/menu[/inner] /content]"),
            (
                "allow-top-navigation-by-user-activation", "/menu", "_top", "top",
                "/[/menu[/inner] /content]"
            ),
            // The nested frame has no sandbox attribute of its own.
            ("allow-same-origin", "/inner", "_top", "none", "/[/menu[/inner] /content]"),
            ("allow-same-origin", "/inner", "_parent", "none", "/[/menu[/inner] /content]"),
        ]
    )
    func aSandboxLimitsTheTargets(
        sandbox: String,
        source: String,
        target: String,
        host: String,
        result: String
    ) async throws {
        let page = try await load(menu: "sandbox='\(sandbox)'")
        defer { page.close() }
        #expect(try await click(source, target: target, in: page) == host)
        #expect(tree(page) == result)
    }

    @Test func aResponseSandboxAndAnUnscriptedInlineDocumentAreLimitedToo() async throws {
        for frame in ["src=/sandboxed", "sandbox srcdoc='<a href=/next>Next</a>'"] {
            let page = try await load("<iframe \(frame)></iframe>")
            defer { page.close() }
            let child = try #require(page.inlineFrames.values.first)
            #expect(try await click(child.page, target: "_top", in: page) == "none")
            #expect(child.page.url.path != "/next")
            #expect(try await click(child.page, target: "", in: page) == "none")
            #expect(tree(page) == "/[/next]")
        }
    }

    @Test func aFrameOfAnotherOriginIsOnlyReachedFromAnAncestorsOrigin() async throws {
        let page = try await load(menu: "", from: "https://other.test")
        defer { page.close() }
        #expect(try await click("/menu", target: "content", in: page) == "new")
        #expect(tree(page) == intact)
        #expect(try await click("/content", target: "inner", in: page) == "none")
        #expect(tree(page) == "/[/menu[/next] /content]")
    }

    @Test(
        arguments: [
            ("", "https://app.test", "top"),
            ("", "https://other.test", "none"),
            ("sandbox='allow-same-origin allow-top-navigation'", "https://app.test", "top"),
            (
                "sandbox='allow-same-origin allow-top-navigation-by-user-activation'", "https://app.test",
                "none"
            ),
        ]
    )
    func anExpiredActivationLimitsTheTop(attributes: String, origin: String, host: String) async throws {
        let clock = FrameLinkClock()
        let page = try await load(menu: attributes, from: origin, now: { clock.now })
        defer { page.close() }
        #expect(try await click("/menu", target: "_top", in: page) { clock.advance(by: .seconds(5)) } == host)
        #expect(tree(page) == intact)
    }

    @Test(arguments: ["/", "/home"])
    func aLinkCanLoadTheAddressOfAnEmbeddingPageInItsFrame(href: String) async throws {
        let page = try await load(menu: "")
        defer { page.close() }
        #expect(try await click("/menu", href: href, in: page) == "none")
        #expect(tree(page) == "/[/ /content]")
    }

    @Test(
        arguments: [
            ("/denied", PageDiagnostic.navigationPolicyRejected),
            ("/unreachable", .resourceLoadFailure),
        ]
    )
    func aLinkThatCannotLoadShowsAnOpaqueErrorDocument(href: String, reason: PageDiagnostic) async throws {
        let page = try await load(menu: "")
        defer { page.close() }
        let menu = try #require(document("/menu", in: page))
        let element = try #require(menu.embeddingFrame?.element)
        #expect(try await click(menu, href: href, in: page) == "none")
        let shown = try #require(page.inlineFrames[ObjectIdentifier(element)]).page
        #expect(shown !== menu)
        #expect(shown.document.textContent.contains("could not be loaded"))
        #expect(shown.windowDocument.origin != page.windowDocument.origin)
        #expect(page.diagnostics == [reason])
        // The frame stays usable.
        #expect(try await click("/", target: "menu", in: page) == "none")
        #expect(tree(page) == "/[/next /content]")
    }

    @Test(arguments: [("beforeunload", false), ("unload", true)])
    func aFrameThatItsOwnDocumentRemovesOnLeavingShowsNoOther(event: String, requested: Bool) async throws {
        let page = try await load(
            """
            <iframe src=/content></iframe><script>
              const frame = document.querySelector("iframe");
              frame.onload = () => {
                document.title += "loaded";
                frame.contentWindow.eval("on\(event) = () => frameElement.remove()");
              };
            </script>
            """
        )
        defer { page.close() }
        let frame = try #require(document("/content", in: page)?.embeddingFrame)
        #expect(try await click("/content", in: page) == "none")
        #expect(tree(page) == "/")
        #expect(frame.page.url.path == "/content")
        #expect(!frame.isLoading)
        #expect(FrameLinkPages.requests.withLock { $0.contains { $0.hasPrefix("/next") } } == requested)
        #expect(page.title == "loaded")
    }

    @Test func aFrameKeepsTheNameItWasCreatedWith() async throws {
        let page = try await load(menu: "")
        defer { page.close() }
        let frame = try #require(document("/content", in: page)?.embeddingFrame)
        frame.element.setAttribute("name", value: "preview")
        for href in ["/next", "/last"] {
            #expect(try await click("/menu", target: "content", href: href, in: page) == "none")
            #expect(tree(page) == "/[/menu[/inner] \(href)]")
            #expect(try await click("/menu", target: "preview", in: page) == "new")
        }
        frame.element.setAttribute("src", value: "/content?again")
        page.startFrameNavigations(using: session)
        try await settle(page)
        #expect(tree(page) == intact)
        #expect(try await click("/menu", target: "preview", href: "/next", in: page) == "new")
        #expect(try await click("/menu", target: "content", in: page) == "none")
        #expect(tree(page) == "/[/menu[/inner] /next]")
    }

    @Test(arguments: ["/image", "/missing"])
    func aLinkInAnObjectsDocumentShowsItsResponse(href: String) async throws {
        let page = try await load("<object data=/content></object>")
        defer { page.close() }
        #expect(tree(page) == "/[/content]")
        #expect(try await click("/content", href: href, in: page) == "none")
        #expect(tree(page) == "/[" + href + "]")
        let shown = try #require(document(href, in: page))
        #expect(shown.document.descendants.contains { $0.tag == (href == "/image" ? "img" : "a") })
        #expect(page.diagnostics.isEmpty)
    }

    @Test(
        arguments: [
            ("", "/menu", "", "download"),
            ("sandbox=allow-same-origin", "/menu", "", "none"),
            ("sandbox='allow-same-origin allow-downloads'", "/menu", "", "download"),
            // The document of the link and the frame it targets must both allow the download.
            ("sandbox=allow-same-origin", "/", "menu", "none"),
            ("sandbox=allow-same-origin", "/menu", "inner", "none"),
        ]
    )
    func aFileLeavesTheFramesDocumentInPlace(
        attributes: String,
        source: String,
        target: String,
        result: String
    ) async throws {
        let page = try await load(menu: attributes)
        defer { page.close() }
        let embedder = try #require(document(target == "inner" ? "/menu" : "/", in: page))
        #expect(try await click(source, target: target, href: "/file", in: page) == result)
        #expect(tree(page) == intact)
        #expect(embedder.diagnostics == (result == "none" ? [.navigationPolicyRejected] : []))
    }

    /// The frame's script arrives only after the file was requested. The frame is added late because a page
    /// that is loading waits for its frames.
    @Test(arguments: [("", "download"), ("allow-same-origin allow-scripts", "none")])
    func aFileKeepsThePendingLoadOfTheFramesDocument(sandbox: String, result: String) async throws {
        let page = try await load(
            "<script>document.addEventListener('load', event => event.target.title += 1, true)</script>"
        )
        defer { page.close() }
        let element = Node(tag: "iframe", attributes: ["src": "/pending"])
        if !sandbox.isEmpty { element.setAttribute("sandbox", value: sandbox) }
        try #require(page.document.descendants.first { $0.tag == "body" }).append(element)
        page.startFrameNavigations(using: session)
        let end = ContinuousClock.now + eventWaitLimit
        while document("/pending", in: page) == nil
            || !FrameLinkPages.requests.withLock({ $0.contains { $0.hasPrefix("/held") } })
        {
            try #require(ContinuousClock.now < end)
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        let frame = try #require(page.inlineFrames.values.first)
        #expect(frame.isLoading)
        #expect(frame.element["title"] == nil)
        #expect(try await click("/pending", in: page) == result)
        #expect(tree(page) == "/[/pending]")
        #expect(frame.element["title"] == "1")
    }

    @Test(arguments: ["/long", "/"])
    func aFragmentScrollsTheFrameWithoutLoadingIt(source: String) async throws {
        let page = try await load(
            """
            <style>body{margin:0}iframe{display:block;width:100px;height:50px;border:0}</style>
            <iframe name=long src=/long></iframe><a href="/long#end" target=long>End</a>
            """
        )
        defer { page.close() }
        let child = try #require(page.inlineFrames.values.first).page
        let end = ObjectIdentifier(try #require(child.document.descendants.first { $0["id"] == "end" }))
        func showsEnd() -> Bool {
            let result = page.layout(viewport: CGSize(width: 200, height: 200))
            return page.inputRegions(in: result).contains { $0.nodeID == end }
        }
        #expect(!showsEnd())
        let requests = FrameLinkPages.requests.withLock { $0 }
        #expect(try await click(source, in: page) == "none")
        #expect(showsEnd())
        #expect(page.inlineFrames.values.first?.page === child)
        #expect(child.url.absoluteString == "https://app.test/long#end")
        #expect(page.url.fragment == nil)
        #expect(FrameLinkPages.requests.withLock { $0 } == requests)
    }

    @Test func theDocumentOfTheLinkSuppliesTheReferrerAndTheDefaultTarget() async throws {
        for (rel, referrer) in [("", "https://app.test/based"), ("noreferrer", "none")] {
            let page = try await load(
                "<iframe src=/based></iframe><iframe name=content src=/content></iframe>"
            )
            defer { page.close() }
            let source = try #require(document("/based", in: page))
            source.document.descendants.first { $0.tag == "a" }?.setAttribute("rel", value: rel)
            #expect(try await click(source, in: page) == "none")
            #expect(tree(page) == "/[/based /next]")
            #expect(FrameLinkPages.requests.withLock { $0.last } == "/next from " + referrer)
        }
    }

    @Test func framesetLoadsChildDocumentsAndLaysOutTracks() async throws {
        let page = try await load(
            """
            <!doctype html>
            <frameset cols="25%,*" border="0">
              <frame name="nav" src="/long">
              <frame name="content" src="/content">
            </frameset>
            <noframes><p>fallback</p></noframes>
            """
        )
        defer { page.close() }
        #expect(tree(page) == "/[/long /content]")
        let frames = page.document.descendants.filter { $0.tag == "frame" }
        try #require(frames.count == 2)
        let navID = ObjectIdentifier(frames[0])
        let contentID = ObjectIdentifier(frames[1])

        let large = page.layout(viewport: CGSize(width: 800, height: 600), scroll: 0)
        #expect(large.embeddedViewports[navID] == CGRect(x: 0, y: 0, width: 200, height: 600))
        #expect(large.embeddedViewports[contentID] == CGRect(x: 200, y: 0, width: 600, height: 600))
        #expect(
            !large.displayList.commands.contains { command in
                if case .text(let text, _, _, _, _) = command { return text.contains("fallback") }
                return false
            }
        )

        let small = page.layout(viewport: CGSize(width: 400, height: 300), scroll: 0)
        #expect(small.embeddedViewports[navID] == CGRect(x: 0, y: 0, width: 100, height: 300))
        #expect(small.embeddedViewports[contentID] == CGRect(x: 100, y: 0, width: 300, height: 300))

        // Nested framesets allocate pixel, percentage, and proportional tracks with explicit borders.
        let nested = try await load(
            """
            <!doctype html>
            <frameset cols="100,*" border="4" bordercolor="#444444">
              <frame name="side" src="/menu">
              <frameset rows="25%,75%">
                <frame name="top" src="/content">
                <frame name="bottom" src="/next">
              </frameset>
            </frameset>
            """
        )
        defer { nested.close() }
        let nestedFrames = nested.document.descendants.filter { $0.tag == "frame" }
        try #require(nestedFrames.count == 3)
        let result = nested.layout(viewport: CGSize(width: 800, height: 400), scroll: 0)
        #expect(
            result.embeddedViewports[ObjectIdentifier(nestedFrames[0])]
                == CGRect(x: 0, y: 0, width: 100, height: 400)
        )
        #expect(
            result.embeddedViewports[ObjectIdentifier(nestedFrames[1])]
                == CGRect(x: 104, y: 0, width: 696, height: 99)
        )
        #expect(
            result.embeddedViewports[ObjectIdentifier(nestedFrames[2])]
                == CGRect(x: 104, y: 103, width: 696, height: 297)
        )
        #expect(
            result.displayList.commands.contains { command in
                if case .fill(let rect, _, _) = command {
                    return rect == CGRect(x: 100, y: 0, width: 4, height: 400)
                }
                return false
            }
        )
    }

    @Test func framesetNavigatesNamedSiblingAndPreservesScroll() async throws {
        let page = try await load(
            """
            <!doctype html>
            <frameset cols="25%,*" border="0">
              <frame name="nav" src="/long">
              <frame name="content" src="/content">
            </frameset>
            """
        )
        defer { page.close() }
        #expect(tree(page) == "/[/long /content]")
        let navPage = try #require(document("/long", in: page))
        let navFrame = try #require(navPage.embeddingFrame)
        let layout = page.makeLayout(viewport: CGSize(width: 800, height: 200))
        _ = layout.paint(scroll: 0)
        #expect(navFrame.scroll(by: 120))
        _ = layout.paint(scroll: 0)
        _ = try await navPage.evaluateConsole(
            "document.title = String(window.scrollY)",
            in: navPage.console,
            session: session
        )
        #expect(navPage.title == "120")

        #expect(try await click(navPage, target: "content", href: "/next", in: page) == "none")
        #expect(tree(page) == "/[/long /next]")
        #expect(page.url.path == "/")
        #expect(document("/long", in: page) === navPage)
        _ = layout.paint(scroll: 0)
        _ = try await navPage.evaluateConsole(
            "document.title = String(window.scrollY)",
            in: navPage.console,
            session: session
        )
        #expect(navPage.title == "120")
    }

    @Test func framesetExposesWindowFramesAndIgnoresSrcdocOnFrame() async throws {
        let page = try await load(
            """
            <!doctype html>
            <frameset cols="50%,50%" border="0">
              <frame name="first" srcdoc="<p>ignored</p>" src="/content">
              <frame name="second" src="/next">
            </frameset>
            """
        )
        defer { page.close() }
        #expect(tree(page) == "/[/content /next]")
        _ = try await page.evaluateConsole(
            "document.title = [window.length, window.first.location.pathname, window.second.location.pathname].join('|')",
            in: page.console,
            session: session
        )
        #expect(page.title == "2|/content|/next")
    }

    private func load(
        menu attributes: String,
        from origin: String = "https://app.test",
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) async throws -> Page {
        try await load(
            """
            <a href=/next>Next</a><iframe name=menu src="\(origin)/menu" \(attributes)></iframe>
            <iframe name=content src=/content></iframe>
            """,
            now: now
        )
    }

    private func load(
        _ html: String,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) async throws -> Page {
        FrameLinkPages.requests.withLock { $0.removeAll() }
        let page = Page(html: html, url: URL(string: "https://app.test/")!)
        try await page.prepare(session: session, now: now)
        try await settle(page)
        return page
    }

    /// Run document tasks until every frame has committed its document.
    @discardableResult
    private func settle(_ page: Page) async throws -> Download? {
        func isLoading(_ page: Page) -> Bool {
            page.inlineFrames.values.contains { $0.isLoading || isLoading($0.page) }
        }
        var download: Download?
        let end = ContinuousClock.now + eventWaitLimit
        while isLoading(page) {
            try #require(ContinuousClock.now < end)
            if let update = try await page.runDueTask(session: session) {
                download = update.download?.transfer ?? download
            } else {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        return download
    }

    /// The path of each document, with the documents its frames show in brackets.
    private func tree(_ page: Page) -> String {
        let frames = page.document.descendants.compactMap { page.inlineFrames[ObjectIdentifier($0)] }
        guard !frames.isEmpty else { return page.url.path }
        return page.url.path + "[" + frames.map { tree($0.page) }.joined(separator: " ") + "]"
    }

    private func document(_ path: String, in page: Page) -> Page? {
        if page.url.path == path { return page }
        return page.inlineFrames.values.lazy.compactMap { document(path, in: $0.page) }.first
    }

    private func click(
        _ path: String,
        target: String? = nil,
        href: String? = nil,
        mouse: MouseEventDetails = MouseEventDetails(),
        in page: Page,
        whilePressed: () -> Void = {}
    ) async throws -> String {
        let source = try #require(document(path, in: page))
        return try await click(
            source,
            target: target,
            href: href,
            mouse: mouse,
            in: page,
            whilePressed: whilePressed
        )
    }

    /// Click the first link of `source` and describe what is left for the host to open.
    private func click(
        _ source: Page,
        target: String? = nil,
        href: String? = nil,
        mouse: MouseEventDetails = MouseEventDetails(),
        in page: Page,
        whilePressed: () -> Void = {}
    ) async throws -> String {
        let link = try #require(source.document.descendants.first { $0.tag == "a" })
        if let target { link.setAttribute("target", value: target) }
        if let href { link.setAttribute("href", value: href) }
        func send(_ phase: DocumentInput.PointerPhase) async throws -> Page.TaskUpdate? {
            var input = DocumentInput(
                documentID: ObjectIdentifier(source.document),
                action: .pointer(phase, target: ObjectIdentifier(link), focus: nil, mouse: mouse)
            )
            input.downloadFolder = FileManager.default.temporaryDirectory
            return try await page.runDueTask(session: session, input: input)
        }
        _ = try await send(.down)
        whilePressed()
        let update = try await send(.up)
        if let download = try await settle(page) {
            #expect(update?.link == nil)
            download.cancel()
            return "download"
        }
        guard let request = update?.link else { return "none" }
        #expect(request.source == source.url)
        return request.opensNewTab ? "new" : "top"
    }
}

private final class FrameLinkClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(by duration: Duration) { instant.withLock { $0 += duration } }
}

private final class FrameLinkPages: URLProtocol, @unchecked Sendable {
    /// Each requested path with the referrer it carried.
    static let requests = Mutex<[String]>([])
    /// A request for `/held` is answered after the next one for `/file`.
    private static let held = Mutex<[@Sendable () -> Void]>([])

    static func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FrameLinkPages.self]
        return BrowserSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let referrer = request.value(forHTTPHeaderField: "Referer") ?? "none"
        Self.requests.withLock { $0.append(url.path + " from " + referrer) }
        if url.path == "/unreachable" {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        if url.path == "/held" {
            let respond: @Sendable () -> Void = { self.respond(to: url) }
            Self.held.withLock { $0.append(respond) }
            return
        }
        respond(to: url)
        if url.path == "/file" {
            let released = Self.held.withLock { held in
                let requests = held
                held.removeAll()
                return requests
            }
            for respond in released { respond() }
        }
    }

    private func respond(to url: URL) {
        var status = 200
        var headers = ["Content-Type": "text/html"]
        var body = "<a href=/next>Next</a>"
        switch url.path {
        case "/menu": body += "<iframe name=inner src=/inner></iframe>"
        case "/file": headers["Content-Disposition"] = "attachment; filename=file.html"
        case "/pending":
            body = """
                <a href=/file>File</a><script>
                document.head.append(Object.assign(document.createElement("script"), { src: "/held" }))
                </script>
                """
        case "/held":
            headers["Content-Type"] = "text/javascript"
            body = ""
        case "/image": headers["Content-Type"] = "image/png"
        case "/missing": status = 404
        case "/denied": headers["X-Frame-Options"] = "DENY"
        case "/home":
            status = 302
            headers["Location"] = "/"
        case "/based": body = "<base target=content>" + body
        case "/sandboxed": headers["Content-Security-Policy"] = "sandbox allow-same-origin"
        case "/long":
            body = """
                <style>body{margin:0}a{display:block;height:20px}div{height:400px}</style>
                <a href="#end">End</a><div></div><a id=end href=/next>Next</a>
                """
        default: break
        }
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
}
