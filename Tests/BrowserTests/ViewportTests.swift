import AppKit
import Carbon.HIToolbox
import Networking
import Synchronization
import Testing

@testable import Browser

@MainActor
@Suite("Browser viewport", .serialized)
struct ViewportTests {
    @Test func keyboardFocusRevealsLinksAndActivatesTheFocusedDestination() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 360, height: 180),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let viewport = Viewport()
        window.contentView = viewport
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <style>body{margin:0}div{height:190px}a{display:block;height:20px}</style>
        <div></div><a href="/first">First</a><div></div><div></div><a href="/second" target="_bLaNk">Second</a><div></div>
        """.write(to: file, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: file)
        var activated: [String] = []
        viewport.onLink = { href, disposition in
            #expect(disposition == .newTab)
            activated.append(href)
        }
        viewport.startPage()
        await viewport.drawing?.value
        try #require(window.makeFirstResponder(viewport))
        func press(_ key: Int, modifiers: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: repeated, keyCode: UInt16(key)))
            window.sendEvent(event)
        }
        let initial = try #require(viewport.frameData)
        let first = try #require(initial.focusTargets.first)
        let second = try #require(initial.focusTargets.last)
        try press(kVK_Tab)
        #expect(viewport.focusedTargetID == first.id)
        try press(kVK_Tab)
        await viewport.drawing?.value
        #expect(viewport.focusedTargetID == second.id)
        let revealed = try #require(viewport.frameData?.focusTargets.last?.rects.last)
        #expect(revealed.maxY == viewport.bounds.maxY)
        try press(kVK_Return)
        try press(kVK_Return, repeated: true)
        #expect(activated == ["/second"])

        var exited = false
        viewport.onFocusExit = { exited = true }
        try press(kVK_Tab)
        #expect(exited && viewport.focusedTargetID == nil)
        try press(kVK_Tab, modifiers: .shift)
        #expect(viewport.focusedTargetID == second.id)
        try press(kVK_Tab, modifiers: .shift)
        #expect(viewport.focusedTargetID == first.id)
        try press(kVK_Home)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request.scroll == 0)
        try #require(window.makeFirstResponder(nil))
        #expect(viewport.focusedTargetID == nil)
    }

    private func makeBrowser() -> Browser {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TabPages.self]
        return Browser(session: BrowserSession(configuration: configuration))
    }

    @Test func timerMutationUpdatesAnExistingFrameAndTheOwningTab() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.address.stringValue = "https://example.test/timer"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
        #expect(tab.window?.title == "Updated")
        let link = try #require(tab.viewport.frameData?.links.first)
        #expect(link.rect.minY == 140)
    }

    @Test func fetchReceivesCookiesAndConsumesBodiesOnlyOnce() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.address.stringValue = "https://example.test/fetch"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
        #expect(tab.window?.title == "404:sent=1:TypeError:SyntaxError:received=1")
        #expect(tab.viewport.frameData?.links.first?.rect.minY == 52)
    }

    @Test(arguments: ["cors", "connect", "fallback", "method", "mode"])
    func fetchRejectsDisallowedRequestsWithoutExposingBodies(reason: String) async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        tab.address.stringValue = "https://example.test/rejected?\(reason)"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        #expect(tab.window?.title == "TypeError")
    }

    @Test(arguments: [false, true])
    func aPendingReadAllowsTimersAndInputAndEndsOnReplacement(replace: Bool) async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer {
            tab.close()
            TabPages.finishRead()
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let timeout = ContinuousClock.now.advanced(by: .seconds(3))
            while !condition(), ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
            try #require(condition())
        }

        tab.address.stringValue = "https://example.test/pending"
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        await viewport.drawing?.value
        try await waitFor { TabPages.readPending && tab.window?.title == "timer" }
        let link = try #require(viewport.frameData?.links.first)
        try click(viewport, at: link.rect)
        try await waitFor { tab.window?.title == "clicked" }
        if replace {
            tab.address.stringValue = "https://example.test/start"
            tab.go()
            await tab.loading?.value
            try await waitFor { !TabPages.readPending }
            #expect(tab.window?.title == "First")
        } else {
            TabPages.finishRead()
            await viewport.pageTasks?.value
            #expect(tab.window?.title == "clicked:received")
        }
    }

    private func click(_ viewport: Viewport, at down: CGRect, releasingAt up: CGRect? = nil,
                       modifiers: NSEvent.ModifierFlags = []) throws {
        let window = try #require(viewport.window)
        func event(_ type: NSEvent.EventType, in rect: CGRect) throws -> NSEvent {
            let point = viewport.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            return try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        viewport.mouseDown(with: try event(.leftMouseDown, in: down))
        viewport.mouseUp(with: try event(.leftMouseUp, in: up ?? down))
    }

    @Test(arguments: [false, true])
    func linkActivationInterruptsWaitingAndHonorsCancellation(pendingTimer: Bool) async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        tab.address.stringValue = "https://example.test/links" + (pendingTimer ? "?pending" : "")
        tab.go()
        await tab.loading?.value
        let viewport = tab.viewport
        await viewport.drawing?.value
        if !pendingTimer { await viewport.pageTasks?.value }
        let window = try #require(tab.window)
        let first = try #require(viewport.frameData?.links.first)
        let link = try #require(viewport.frameData?.links.last)
        try click(viewport, at: first.rect, releasingAt: link.rect)
        try click(viewport, at: link.rect, modifiers: .command)
        await viewport.pageTasks?.value
        await viewport.drawing?.value
        #expect(browser.tabs == [tab])
        #expect(window.title == "clicked")
        #expect(viewport.frameData?.links.first?.rect.minY == 80)

        viewport.moveFocus(.forward)
        let enter = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\\r", charactersIgnoringModifiers: "\\r", isARepeat: false,
            keyCode: UInt16(kVK_Return)))
        viewport.keyDown(with: enter)
        await viewport.pageTasks?.value
        await tab.loading?.value
        #expect(tab.current?.path == "/next")
        #expect(window.title == "origin=key")
    }

    @Test func delayedReplacementSendsCookiesAndReplacesTheHistoryEntry() async throws {
        let browser = makeBrowser()
        let tab = browser.openTab()
        defer { tab.close() }
        for path in ["/before", "/redirect"] {
            tab.address.stringValue = "https://example.test\(path)"
            tab.go()
            await tab.loading?.value
        }
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        #expect(tab.current?.path == "/next")
        #expect(tab.window?.title == "answer=kept")
        tab.previous()
        await tab.loading?.value
        #expect(tab.current?.path == "/before")
    }

    @Test func tabsShareCookiesButKeepTheirOwnNavigationAndScroll() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        first.address.stringValue = "https://example.test/start"
        first.go()
        await first.loading?.value
        await first.viewport.drawing?.value
        let window = try #require(first.window)
        let link = try #require(first.viewport.frameData?.links.first)
        try click(first.viewport, at: link.rect, modifiers: .command)
        let second = try #require(browser.tabs.first { $0 !== first })
        let group = try #require(window.tabGroup)
        #expect(group.selectedWindow === window)
        second.address.stringValue = "editing while loading"
        await second.loading?.value
        #expect(second.address.stringValue == "editing while loading")
        #expect(second.current?.path == "/next")
        #expect(second.window?.title == "session=shared")
        first.viewport.scroll(by: 125)
        await first.viewport.drawing?.value
        first.address.stringValue = "unfinished address"
        let item = NSMenuItem()
        item.tag = 9
        first.selectTab(item)
        #expect(group.selectedWindow === second.window)
        second.previous()
        await second.loading?.value
        #expect(second.current?.path == "/next")
        item.tag = 1
        second.selectTab(item)
        #expect(group.selectedWindow === window)
        #expect(first.current?.path == "/start")
        #expect(first.address.stringValue == "unfinished address")
        #expect(first.viewport.frameData?.request.scroll == 125)
        second.address.stringValue = "https://example.test/other"
        second.go()
        let pending = second.loading
        second.close()
        await pending?.value
        #expect(second.current?.path == "/next")
        #expect(browser.tabs == [first])
        #expect(second.viewport.frameData == nil)
        #expect(window.title == "First")
    }

    @Test func sameDocumentFragmentPreservesLoadedPageUntilReload() async throws {
        let content = Content()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <title>Initial</title><style>body{margin:0} div{height:180px}</style>
        <div></div><div id="second"></div>
        <script>
          setTimeout(() => { document.title = location.hash; }, 0);
          setTimeout(() => { document.title = 'obsolete'; }, 0);
        </script>
        """.write(to: url, atomically: true, encoding: .utf8)
        let first = try await content.navigate(to: url)
        #expect(first.title == "Initial")
        try "<title>Reloaded</title>".write(to: url, atomically: true, encoding: .utf8)
        let fragment = try #require(URL(string: "#second", relativeTo: url)?.absoluteURL)
        let next = try await content.navigate(to: fragment)
        #expect(next.url == fragment)
        #expect(next.title == "Initial")
        let update = try await content.nextTask()
        #expect(update?.title == "#second")
        let request = FrameRequest(size: CGSize(width: 250, height: 100), scale: 1, scroll: 0)
        let frame = try await content.frame(for: request, target: nil)
        #expect(frame?.request.scroll == 180)
        let back = try await content.navigate(to: url)
        #expect(back.title == "#second")
        let top = try await content.frame(for: request, target: nil)
        #expect(top?.request.scroll == 0)
        let reloaded = try await content.navigate(to: fragment, action: .userReload)
        #expect(reloaded.title == "Reloaded")
        #expect(try await content.nextTask() == nil)
    }

    @Test func liveResizeReflowsAndClampsScroll() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 300),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let viewport = Viewport()
        window.contentView = viewport
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <style>
        body { margin:0 }
        div { height:50px }
        p { margin:0; font-size:18px; line-height:24px }
        @media (max-width:500px) { div { height:220px } }
        </style>
        <div></div><p>\(String(repeating: "real text with line breaks ", count: 18))</p>
        <a href="/end">Bottom</a>
        """.write(to: url, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: url)
        viewport.startPage()
        await viewport.drawing?.value
        let wide = try #require(viewport.frameData)
        #expect(wide.request.size.width == 800)
        #expect(viewport.surface.frame.size == wide.request.size)
        #expect(viewport.surface.contentsGravity == .topLeft)
        #expect(viewport.surface.contentsScale == window.backingScaleFactor)
        window.setContentSize(CGSize(width: 480, height: 300))
        window.setContentSize(wide.request.size)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request == wide.request)
        for width in stride(from: 790, through: 330, by: -10) {
            window.setContentSize(CGSize(width: width, height: 300))
        }
        // While the next paint is pending, AppKit must clip the original bitmap.
        #expect(viewport.bounds.width == 330)
        #expect(viewport.surface.frame.size == wide.request.size)
        await viewport.drawing?.value
        let narrow = try #require(viewport.frameData)
        #expect(narrow.request.size == CGSize(width: 330, height: 300))
        #expect(narrow.height > wide.height + 170)
        if let layer = viewport.surface.sublayers?.first as? CAMetalLayer {
            #expect(narrow.image == nil)
            #expect(layer.drawableSize.width == 330 * window.backingScaleFactor)
            #expect(layer.frame.size == narrow.request.size)
        } else {
            #expect(narrow.image?.width == Int(330 * window.backingScaleFactor))
        }
        #expect(viewport.surface.frame.size == narrow.request.size)
        let previous = try #require(wide.links.first)
        let moved = try #require(narrow.links.first)
        #expect(moved.rect.minY > previous.rect.minY + 170)

        viewport.scroll(by: 10_000)
        await viewport.drawing?.value
        let scrolled = try #require(viewport.frameData)
        #expect(scrolled.request.scroll == narrow.height - 300)
        #expect(scrolled.links[0].rect.minY < 300)
        window.setContentSize(CGSize(width: 800, height: 640))
        await viewport.drawing?.value
        let final = try #require(viewport.frameData)
        #expect(final.request.scroll == 0)
        #expect(final.request.size == viewport.bounds.size)
        #expect(final.height < 640)
        #expect(final.links.first?.rect.minY == previous.rect.minY)
    }
}

private final class TabPages: URLProtocol, @unchecked Sendable {
    private static let held = Mutex<(@Sendable () -> Void)?>(nil)
    static var readPending: Bool { held.withLock { $0 != nil } }
    static func finishRead() {
        let loading = held.withLock { value in
            defer { value = nil }
            return value
        }
        loading?()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/slow" {
            Self.held.withLock { $0 = { [self] in respond(body: "received") } }
            return
        }
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? "missing"
        let body: String = switch url.path {
        case "/start":
            "<title>First</title><a href='/next'>Next</a><div style='height:2400px'></div>"
        case "/redirect":
            """
            <script>setTimeout(() => {
              document.cookie = 'answer=kept; Path=/';
              location.replace('/next');
            }, 0)</script>
            """
        case "/links":
            """
            <title>Ready</title><style>body { margin:0 } .tall { height:80px }</style>
            <div id=gap></div><a href="/next">First</a> <a id=other href="/next">Second</a>
            <script>
              let ready = true;
              const pending = location.search ? setTimeout(() => { ready = false; }, 2000) : 0;
              const other = document.querySelector("#other");
              other.addEventListener("click", event => {
                event.preventDefault();
                clearTimeout(pending);
                if (ready && event.metaKey && event.button === 0 && event.target === other) {
                  setTimeout(() => {
                    document.title = "clicked";
                    document.getElementById("gap").className = "tall";
                  }, 0);
                }
              });
              document.addEventListener("click", event => {
                if (event.detail === 0) document.cookie = "origin=key; Path=/";
              });
            </script>
            """
        case "/pending":
            """
            <a href="/next">Next</a>
            <script>
              document.addEventListener("click", event => {
                event.preventDefault();
                document.title = "clicked";
              });
              setTimeout(() => { document.title = "timer"; }, 0);
              fetch("/slow").then(r => r.text()).then(value => { document.title += ":" + value; });
            </script>
            """
        case "/fetch":
            """
            <style>body { margin:0 } .updated { height:52px }</style>
            <div id="gap"></div><a href="/next">Next</a>
            <script>
              document.cookie = 'sent=1; Path=/';
              let result = '';
              fetch('/answer#hidden').then(response => {
                if (response.ok || response.url !== location.origin + '/answer' ||
                    response.headers.get('set-cookie') !== null || response.headers.get('X-Detail') !== 'shown')
                  throw new Error();
                result = response.status + ':';
                return response.text().then(value => {
                  result += value + ':';
                  if (response.bodyUsed) return response.json();
                });
              }).catch(error => {
                result += error.name + ':';
                return fetch('/invalid').then(response => response.json());
              }).catch(error => {
                result += error.name + ':';
                return window.fetch('data', {credentials:'omit'}).then(response => response.json());
              }).then(data => {
                document.getElementById('gap').className = data.style;
                document.title = result + document.cookie.split('; ')[1];
              });
            </script>
            """
        case "/answer": cookie
        case "/invalid": "{"
        case "/data":
            #"""
            {"style":"updated"}
            """#
        case "/rejected":
            """
            <script>
              const url = location.search === '?cors' || location.search === '?mode'
                ? 'https://elsewhere.test/private' : '/private';
              const options = location.search === '?method' ? {method:'POST'}
                : location.search === '?mode' ? {mode:'same-origin'} : {};
              fetch(url, options).then(response => { document.title = 'read'; },
                error => { document.title = error.name; });
            </script>
            """
        case "/private":
            "unshared"
        case "/timer":
            """
            <title>Initial</title>
            <style>body { margin:0 } .tall { height:140px } a { display:block; height:20px }</style>
            <div id="block"></div><a href="/next">Next</a>
            <script>
              setTimeout(() => {
                document.getElementById("block").className = "tall";
                document.title = "Updated";
              }, 0);
            </script>
            """
        default:
            "<title>\(cookie)</title>"
        }
        respond(body: body)
    }

    private func respond(body: String) {
        guard let url = request.url, let client else { return }
        var headers = ["Content-Type": "text/html"]
        if url.path == "/start" { headers["Set-Cookie"] = "session=shared; Path=/" }
        switch url.path {
        case "/answer":
            headers["Set-Cookie"] = "received=1; Path=/"
            headers["X-Detail"] = "shown"
        case "/data":
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        case "/rejected" where url.query == "connect":
            headers["Content-Security-Policy"] = "script-src 'unsafe-inline'; connect-src 'none'"
        case "/rejected" where url.query == "fallback":
            headers["Content-Security-Policy"] = "script-src 'unsafe-inline'; default-src 'none'"
        case "/private":
            #expect(url.host == "elsewhere.test" && request.value(forHTTPHeaderField: "Origin") == "https://example.test")
        default: break
        }
        let response = HTTPURLResponse(
            url: url, statusCode: url.path == "/answer" ? 404 : 200, httpVersion: nil, headerFields: headers)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(body.utf8))
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.path == "/slow" { Self.held.withLock { $0 = nil } }
    }
}
