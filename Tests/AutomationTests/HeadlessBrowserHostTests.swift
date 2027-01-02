import Automation
import CoreGraphics
import Foundation
import ImageIO
import Networking
import Synchronization
import Testing
import Web

private final class HeadlessFrameProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        ["parent.example.test", "frame.example.test", "frame.other.test"].contains(request.url?.host)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    struct PendingResponse: Sendable { let transfer: HeadlessFrameProtocol }
    static let held = Mutex<[String: PendingResponse]>([:])

    static func finishScript(_ key: String) {
        let response = held.withLock { $0.removeValue(forKey: key) }
        response?.transfer.respond(
            "sessionStorage.log += 'script ';",
            headers: ["Content-Type": "text/javascript"]
        )
    }

    override func startLoading() {
        if ["/waiting", "/delayed.js"].contains(request.url?.path), let key = request.url?.query {
            Self.held.withLock { $0[key] = PendingResponse(transfer: self) }
            return
        }
        var headers = ["Content-Type": "text/html"]
        if ["/file", "/file-pending"].contains(request.url?.path) {
            respondWithFile(isWhole: request.url?.path == "/file")
            return
        }
        if request.url?.path == "/strict" { headers["Set-Cookie"] = "strict=1; Path=/; SameSite=Strict" }
        let body: String
        if request.url?.path == "/embedding" {
            body = "<style>body{margin:0}</style><iframe src='https://frame.example.test/linked'></iframe>"
        } else if request.url?.path == "/framed-file" {
            body = "<style>body{margin:0}</style><iframe src='/file-link'></iframe>"
        } else if request.url?.path == "/strict" {
            body = "<style>body{margin:0}</style><iframe src='https://frame.other.test/up'></iframe>"
        } else if request.url?.path == "/up" {
            body = """
                <style>body{margin:0}a{display:block;height:40px}</style>
                <a href="https://parent.example.test/cookies" target="_top">Cookies</a>
                """
        } else if request.url?.path == "/cookies" {
            body = "<title>\(request.value(forHTTPHeaderField: "Cookie") ?? "missing")</title>"
        } else if request.url?.path == "/file-link" {
            body = "<style>body{margin:0}a{display:block;height:40px}</style><a href='/file'>File</a>"
        } else if request.url?.path == "/delayed" {
            body = """
                <script>
                  onpagereveal = () => { sessionStorage.log += "reveal "; };
                  requestAnimationFrame(() => {
                    sessionStorage.log += "frame ";
                    document.title = "painting";
                  });
                  onload = () => { sessionStorage.log += "load "; };
                  onpageshow = () => { document.title = sessionStorage.log + "show"; };
                  const script = document.createElement("script");
                  script.src = "/delayed.js" + location.search;
                  document.head.appendChild(script);
                </script>
                """
        } else if request.url?.path == "/schedule" {
            let method = request.url?.query == "frame" ? "requestAnimationFrame" : "setTimeout"
            let destination = request.url?.query == "slow" ? "/waiting?slow" : "/result"
            body = """
                <script>
                  localStorage.log = "";
                  onpageswap = () => { localStorage.log += "swap "; };
                  onpagehide = () => { localStorage.log += "hide "; };
                  \(method)(() => location.href = '\(destination)');
                </script>
                """
        } else if request.url?.path == "/leave" {
            body = """
                <script>
                  sessionStorage.log = "";
                  onpagereveal = () => { sessionStorage.log += "reveal "; };
                  requestAnimationFrame(() => {
                    sessionStorage.log += "frame ";
                    document.title = "painted";
                  });
                  onload = () => location.replace("/waiting" + location.search);
                  onpageswap = e => { sessionStorage.log += e.activation.navigationType + " "; };
                  onpagehide = () => {
                    sessionStorage.log += "hide";
                    requestAnimationFrame(() => { sessionStorage.log += " late"; });
                  };
                </script>
                """
        } else if request.url?.path == "/on-load" {
            body = """
                <script>
                  onpageswap = e => { sessionStorage.mode = e.activation.navigationType; };
                  onload = () => {
                    document.cookie = "visit=1;path=/";
                    location.replace("/cookies");
                  };
                </script>
                """
        } else if request.url?.path == "/result" {
            body = """
                <script>
                  onload = () => { localStorage.log += "load "; };
                  onpageshow = () => { localStorage.log += "show "; };
                  onpagereveal = () => { localStorage.log += "reveal"; };
                  requestAnimationFrame(() => setTimeout(() => { document.title = "settled"; }, 0));
                </script>
                """
        } else if request.url?.path == "/observers" {
            body = """
                <!doctype html><div style="width:40px;height:20px">x</div>
                <script>
                  const box = document.querySelector("div"), seen = [], widths = [];
                  const io = new IntersectionObserver(entries => seen.push(entries[0].isIntersecting));
                  io.observe(box);
                  new ResizeObserver(entries => widths.push(entries[0].contentRect.width)).observe(box);
                </script>
                """
        } else if request.url?.host == "parent.example.test" {
            body = """
                <script>
                window.mount = () => {
                  const frame = document.createElement('iframe');
                  frame.src = 'https://frame.example.test/child';
                  document.body.append(frame);
                };
                </script>
                """
        } else if request.url?.path == "/linked" {
            body = "<style>body{margin:0}a{display:block;height:40px}</style><a href='/child'>Next</a>"
        } else {
            body = "<title>pending</title><script>setTimeout(() => document.title = 'settled', 0)</script>"
        }
        respond(body, headers: headers)
    }

    func respond(_ body: String, headers: [String: String]) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func respondWithFile(isWhole: Bool) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/octet-stream", "Content-Length": "4"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(isWhole ? [0, 1, 127, 255] : [0]))
        if isWhole { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {
        if ["/waiting", "/delayed.js"].contains(request.url?.path), let key = request.url?.query {
            Self.held.withLock { $0[key] = nil }
        }
    }
}

@Suite("HeadlessBrowserHost automation backend")
struct HeadlessBrowserHostTests {
    @Test func aPageSeesThePermissionAnswersTheClientSetAndLosesThemOnReset() async throws {
        let host = HeadlessBrowserHost()
        defer { Task { await host.closeBrowser() } }
        // Only a secure context may ask, which a file is.
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).html")
        try Data("<title>Asks</title>".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let target = try await host.createTarget(
            url: "about:blank",
            width: 800,
            height: 600,
            userContextId: nil
        )
        _ = try await host.navigate(
            targetId: target.id,
            url: file.absoluteString,
            frameId: nil,
            waitUntil: .complete
        )
        func states() async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: """
                    Promise.all(['geolocation', 'clipboard-read'].map(
                        name => navigator.permissions.query({ name }).then(status => status.state)
                    )).then(states => states.join(' ') + ' ' + Notification.permission)
                    """,
                awaitPromise: true,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        #expect(try await states() == .string("prompt prompt default"))

        try await host.setPermission("geolocation", to: .granted, origin: nil)
        try await host.setPermission("notifications", to: .denied, origin: nil)
        // An answer for another origin leaves this page alone.
        try await host.setPermission("clipboard-read", to: .granted, origin: "https://example.test/")
        #expect(try await states() == .string("granted prompt denied"))

        try await host.resetPermissions()
        #expect(try await states() == .string("prompt prompt default"))
    }

    @Test func anUnsetOrResetMIDIRequestCannotGrantHeadlessAccess() {
        let permissions = AutomationPermissions()
        let origin = "https://page.test"
        let answers = Mutex<[ScriptPermissionState]>([])
        func ask(_ sysex: Bool, frame: String? = nil) {
            let request = ScriptPermissionRequest(
                name: "midi",
                site: origin,
                origin: frame,
                sysex: sysex,
                hasTransientActivation: true
            )
            permissions.requestPermission(request) { state in answers.withLock { $0.append(state) } }
        }
        ask(false)
        permissions.set("midi", to: .granted, origin: origin)
        ask(true)
        permissions.set(.init("midi", origin: origin, sysex: true), to: .granted)
        ask(true)
        ask(false, frame: "https://frame.test")
        permissions.set("midi", to: .denied, origin: origin)
        ask(true)
        permissions.reset()
        ask(false)
        #expect(answers.withLock { $0 } == [.prompt, .prompt, .granted, .prompt, .denied, .prompt])
    }

    @Test func midiAutomationUpdatesLiveStatusesAndResetsWithoutPrompting() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let origin = "https://parent.example.test"
        let target = try await host.createTarget(
            url: "about:blank",
            width: 640,
            height: 480,
            userContextId: nil
        )
        _ = try await host.navigate(
            targetId: target.id,
            url: origin + "/",
            frameId: nil,
            waitUntil: .complete
        )
        func evaluate(_ expression: String) async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: expression,
                awaitPromise: true,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        let initial = try await evaluate(
            """
            Promise.all([false,true].map(sysex => navigator.permissions.query({name:"midi", sysex}))).then(pair => {
              window.midiStates = () => pair.map(s => s.state).join();
              window.changes = [];
              pair.forEach(s => s.onchange = () => changes.push(s.state));
              return midiStates();
            })
            """
        )
        #expect(initial == .string("prompt,prompt"))
        func expectStates(_ pair: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while try await evaluate("midiStates()") != .string(pair) {
                try #require(ContinuousClock.now < deadline, "Expected \(pair)")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let strong = AutomationPermission("midi", origin: origin, sysex: true)
        let frame = AutomationPermission(
            "midi",
            origin: origin,
            embeddedOrigin: "https://frame.test",
            sysex: true
        )
        try await host.setPermission(frame, to: .granted)
        try await host.setPermission("midi", to: .granted, origin: origin)
        try await expectStates("granted,prompt")
        try await host.setPermission(strong, to: .denied)
        try await expectStates("granted,denied")
        try await host.setPermission(strong, to: .prompt)
        try await expectStates("granted,prompt")
        try await host.setPermission(strong, to: .granted)
        try await expectStates("granted,granted")
        try await host.setPermission("midi", to: .denied, origin: origin)
        try await expectStates("denied,denied")
        try await host.resetPermissions()
        try await expectStates("prompt,prompt")
        #expect(
            try await evaluate("changes.join()")
                == .string("granted,denied,prompt,granted,denied,denied,prompt,prompt")
        )
    }

    @Test func targetLifecycleNavigationHistoryAndDOMQueries() async throws {
        let host = HeadlessBrowserHost()
        defer { Task { await host.closeBrowser() } }

        #expect(await host.listUserContexts() == ["default"])
        let secondContext = try await host.createUserContext()
        #expect(await host.listUserContexts() == ["default", secondContext])

        let target = try await host.createTarget(
            url: "about:blank",
            width: 800,
            height: 600,
            userContextId: nil
        )
        #expect(target.browserContextId == "default")
        #expect(await host.listTargets().count == 1)

        let page1 =
            "data:text/html,<title>Page One</title><main><h1 id='title'>Hello</h1><p class='item'>First</p><p class='item'>Second</p></main>"
        let nav1 = try await host.navigate(
            targetId: target.id,
            url: page1,
            frameId: nil,
            waitUntil: .complete
        )
        #expect(nav1.frameId == target.id)
        #expect(nav1.errorText == nil)

        let doc = try await host.getDocument(targetId: target.id, depth: -1, pierce: false)
        #expect(doc.nodeType == 9)
        #expect(doc.children != nil)

        let titleId = try #require(
            try await host.querySelector(targetId: target.id, nodeId: doc.nodeId, selector: "#title")
        )
        let items = try await host.querySelectorAll(
            targetId: target.id,
            nodeId: doc.nodeId,
            selector: ".item"
        )
        #expect(items.count == 2)

        let outer = try await host.getOuterHTML(
            targetId: target.id,
            nodeId: titleId,
            backendNodeId: nil,
            objectId: nil
        )
        #expect(outer == "<h1 id=\"title\">Hello</h1>")

        try await host.setAttributeValue(
            targetId: target.id,
            nodeId: titleId,
            name: "data-role",
            value: "hero"
        )
        let attrs = try await host.getAttributes(targetId: target.id, nodeId: titleId)
        #expect(attrs.contains("data-role"))
        #expect(attrs.contains("hero"))

        try await host.removeAttribute(targetId: target.id, nodeId: titleId, name: "data-role")
        #expect(!(try await host.getAttributes(targetId: target.id, nodeId: titleId)).contains("data-role"))

        // Locate nodes via CSS, XPath, innerText, and accessibility.
        let byXPath = try await host.locateNodes(
            targetId: target.id,
            frameId: nil,
            locator: .xpath("//p[@class='item']"),
            maxNodeCount: nil,
            startNodeIds: nil
        )
        #expect(byXPath.count == 2)

        let byText = try await host.locateNodes(
            targetId: target.id,
            frameId: nil,
            locator: .innerText("Second", ignoreCase: false, matchType: "full"),
            maxNodeCount: nil,
            startNodeIds: nil
        )
        #expect(byText.count == 1)

        let byAX = try await host.locateNodes(
            targetId: target.id,
            frameId: nil,
            locator: .accessibility(name: "Hello", role: "heading"),
            maxNodeCount: nil,
            startNodeIds: nil
        )
        #expect(byAX.count == 1)

        // History navigation.
        let page2 = "data:text/html,<title>Page Two</title><div>Second Page</div>"
        _ = try await host.navigate(targetId: target.id, url: page2, frameId: nil, waitUntil: .complete)
        let history = try await host.navigationHistory(targetId: target.id)
        #expect(history.entries.count == 3)  // about:blank, page1, page2
        #expect(history.currentIndex == 2)

        try await host.traverseHistory(targetId: target.id, delta: -1)
        let backTitle = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "document.title",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(backTitle.result.value == .string("Page One"))

        try await host.closeTarget(target.id)
        #expect(await host.listTargets().isEmpty)
        try await host.removeUserContext(secondContext)
        #expect(await host.listUserContexts() == ["default"])
    }

    @Test func documentFocusFollowsTargetActivationAcrossNavigationAndClose() async throws {
        let host = HeadlessBrowserHost()
        defer { Task { await host.closeBrowser() } }

        func focus(_ target: AutomationTargetInfo) async throws -> JSONValue? {
            let reply = try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: "document.hasFocus()",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            return reply.result.value
        }

        let first = try await host.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: nil
        )
        let second = try await host.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: nil
        )
        #expect(try await focus(first) == .bool(false))
        #expect(try await focus(second) == .bool(true))

        // A background navigation must see its actual focus from the first script.
        _ = try await host.navigate(
            targetId: first.id,
            url: "data:text/html,<script>document.title=String(document.hasFocus())</script>",
            frameId: nil,
            waitUntil: .complete
        )
        let targets = await host.listTargets()
        #expect(targets.first { $0.id == first.id }?.title == "false")
        try await host.activateTarget(first.id)
        #expect(try await focus(first) == .bool(true))
        #expect(try await focus(second) == .bool(false))
        try await host.closeTarget(first.id)
        #expect(try await focus(second) == .bool(true))
    }

    @Test func evaluateCallFunctionOnAndInputInteraction() async throws {
        let host = HeadlessBrowserHost()
        defer { Task { await host.closeBrowser() } }

        let html = """
            <!doctype html>
            <html><body style="margin:0;padding:0">
            <input id="name" type="text" style="display:block;width:200px;height:40px;margin:0;border:0;padding:0">
            <button id="go" style="display:block;width:120px;height:40px;margin:0;border:0;padding:0">Go</button>
            <script>
                window.clicks = 0;
                document.getElementById('go').addEventListener('click', () => { window.clicks += 1; });
            </script>
            </body></html>
            """
        let target = try await host.createTarget(
            url: "data:text/html,\(html)",
            width: 640,
            height: 480,
            userContextId: nil
        )

        let doc = try await host.getDocument(targetId: target.id, depth: 1, pierce: false)
        let inputId = try #require(
            try await host.querySelector(targetId: target.id, nodeId: doc.nodeId, selector: "#name")
        )
        let buttonId = try #require(
            try await host.querySelector(targetId: target.id, nodeId: doc.nodeId, selector: "#go")
        )

        let inputObj = try await host.resolveNode(
            targetId: target.id,
            nodeId: inputId,
            backendNodeId: nil,
            objectGroup: "dom"
        )
        let inputObjectId = try #require(inputObj.objectId)
        #expect(try await host.requestNode(targetId: target.id, objectId: inputObjectId) == inputId)

        // Focus and type into input.
        try await host.focusNode(targetId: target.id, nodeId: inputId, backendNodeId: nil, objectId: nil)
        try await host.insertText(targetId: target.id, text: "Ada")

        let readValue = try await host.callFunctionOn(
            targetId: target.id,
            frameId: nil,
            functionDeclaration: "function(suffix) { return this.value + suffix; }",
            objectId: inputObjectId,
            arguments: [AutomationCallArgument(value: .string("!"))],
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(readValue.result.value == .string("Ada!"))

        // Query button box model and click its center.
        let box = try await host.getBoxModel(
            targetId: target.id,
            nodeId: buttonId,
            backendNodeId: nil,
            objectId: nil
        )
        let centerX = (box.border[0] + box.border[2]) / 2
        let centerY = (box.border[1] + box.border[5]) / 2

        let hit = try await host.nodeForLocation(
            targetId: target.id,
            x: Int(centerX),
            y: Int(centerY)
        )
        #expect(hit?.nodeId == buttonId)

        try await host.dispatchMouseEvent(
            targetId: target.id,
            event: AutomationMouseEvent(kind: .pressed, x: centerX, y: centerY, button: "left", buttons: 1)
        )
        try await host.dispatchMouseEvent(
            targetId: target.id,
            event: AutomationMouseEvent(kind: .released, x: centerX, y: centerY, button: "left", buttons: 0)
        )

        let clicks = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "window.clicks",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(clicks.result.value == .int(1))
    }

    @Test func clickingALinkInAFrameNavigatesTheFrame() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "about:blank",
            width: 640,
            height: 480,
            userContextId: nil
        )
        _ = try await host.navigate(
            targetId: target.id,
            url: "https://parent.example.test/embedding",
            frameId: nil,
            waitUntil: .complete
        )
        func waitForFrame(at path: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while try await host.frameTree(targetId: target.id).children.first?.url
                != "https://frame.example.test" + path
            {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await waitForFrame(at: "/linked")
        for kind in [AutomationMouseEvent.Kind.pressed, .released] {
            try await host.dispatchMouseEvent(
                targetId: target.id,
                event: AutomationMouseEvent(kind: kind, x: 20, y: 20, button: "left")
            )
        }
        #expect(try await host.frameTree(targetId: target.id).url == "https://parent.example.test/embedding")
        try await waitForFrame(at: "/child")
    }

    @Test func aFileIsSavedAndLeavesTheDocumentInPlace() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeadlessFrameProtocol.self]
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let standard = root.appending(path: "standard")
        let chosen = root.appending(path: "chosen")
        try FileManager.default.createDirectory(at: standard, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HeadlessBrowserHost(
            defaultSession: BrowserSession(configuration: configuration),
            downloadFolder: standard
        )
        var events = await host.events().makeAsyncIterator()
        func finished() async throws -> AutomationDownload {
            while let event = await events.next() {
                if case .downloadChanged(let download) = event, download.state != .inProgress {
                    return download
                }
            }
            throw CancellationError()
        }
        func files(_ folder: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path)
        }
        // A target that opens on a file shows a blank document.
        let target = try await host.createTarget(
            url: "https://parent.example.test/file",
            width: 640,
            height: 480,
            userContextId: nil
        )
        #expect(target.url == "about:blank")
        #expect(try await finished().state == .completed)
        #expect(try files(standard).count == 1)

        func open(_ path: String) async throws -> AutomationNavigateResult {
            try await host.navigate(
                targetId: target.id,
                url: "https://parent.example.test" + path,
                frameId: nil,
                waitUntil: .complete
            )
        }
        let page = try await open("/file-link")
        _ = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "window.hiddenCount = 0; onpagehide = () => { hiddenCount++; }",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        try await host.setDownloadBehavior(.allow(folder: chosen.path, namedByID: true), userContextId: nil)
        for kind in [AutomationMouseEvent.Kind.pressed, .released] {
            try await host.dispatchMouseEvent(
                targetId: target.id,
                event: AutomationMouseEvent(kind: kind, x: 20, y: 20, button: "left")
            )
        }
        let clicked = try await finished()
        let file = chosen.appending(path: clicked.id)
        #expect(
            clicked
                == AutomationDownload(
                    id: clicked.id,
                    received: 4,
                    total: 4,
                    state: .completed,
                    path: file.path
                )
        )
        #expect(try Data(contentsOf: file) == Data([0, 1, 127, 255]))

        try await host.setDownloadBehavior(.deny, userContextId: nil)
        let denied = try await open("/file")
        #expect(denied.isDownload && denied.errorText == "net::ERR_ABORTED")
        let refused = try await finished()
        #expect(refused.state == .canceled && refused.received == 0 && refused.total == 4)

        try await host.setDownloadBehavior(.allow(folder: chosen.path, namedByID: false), userContextId: nil)
        #expect(try await open("/file-pending").isDownload)
        var pending: String?
        while pending == nil, let event = await events.next() {
            if case .downloadStarted(_, _, _, let id, let url, _) = event {
                #expect(url == "https://parent.example.test/file-pending")
                pending = id
            }
        }
        let id = try #require(pending)
        await #expect(throws: AutomationError.self) { try await host.cancelDownload("missing") }
        try await host.cancelDownload(id)
        #expect(try await finished().state == .canceled)

        // The browser takes the partial file of a download that still arrives with it.
        #expect(try await open("/file-pending").isDownload)
        let frame = try await host.frameTree(targetId: target.id)
        #expect(frame.url == "https://parent.example.test/file-link")
        #expect(frame.loaderId == page.loaderId)
        let hidden = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "String(hiddenCount)",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(hidden.result.value == .string("0"))
        await host.closeBrowser()
        #expect(try files(chosen) == [clicked.id])
        #expect(try files(standard).count == 1)
    }

    /// The transfer can begin while the document runs its own tasks or while a script waits.
    @Test(arguments: [false, true])
    func aFileLinkedFromAFrameIsSavedAndLeavesTheFrameInPlace(whileAScriptWaits: Bool) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeadlessFrameProtocol.self]
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = HeadlessBrowserHost(defaultSession: BrowserSession(configuration: configuration))
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "https://parent.example.test/framed-file",
            width: 640,
            height: 480,
            userContextId: nil
        )
        try await host.setDownloadBehavior(
            .allow(folder: folder.path, namedByID: false),
            userContextId: "default"
        )
        let before = try await host.frameTree(targetId: target.id)
        let frame = try #require(before.children.first)
        #expect(frame.url == "https://parent.example.test/file-link")
        var events = await host.events().makeAsyncIterator()
        for kind in [AutomationMouseEvent.Kind.pressed, .released] {
            try await host.dispatchMouseEvent(
                targetId: target.id,
                event: AutomationMouseEvent(kind: kind, x: 20, y: 20, button: "left")
            )
        }
        if whileAScriptWaits {
            _ = try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: "new Promise(done => setTimeout(done, 300))",
                awaitPromise: true,
                returnByValue: true,
                objectGroup: nil
            )
        }
        var finished: AutomationDownload?
        while finished == nil, let event = await events.next() {
            if case .downloadStarted(let targetId, let frameId, let navigationId, _, let url, _) = event {
                #expect(targetId == target.id && frameId == frame.id && navigationId == nil)
                #expect(url == "https://parent.example.test/file")
            }
            if case .downloadChanged(let download) = event, download.state != .inProgress {
                finished = download
            }
        }
        let path = try #require(finished?.path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data([0, 1, 127, 255]))
        #expect(try await host.frameTree(targetId: target.id) == before)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false], [0, 1, 100])
    func aScriptThatWaitsDoesNotHoldUpANavigationOrAClose(closes: Bool, after delay: Int) async throws {
        let host = HeadlessBrowserHost()
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: nil
        )
        // The page always has a task that is due.
        let waits = (0..<2).map { _ in
            Task {
                try await host.evaluate(
                    targetId: target.id,
                    frameId: nil,
                    expression: """
                        (() => {
                            const { port1, port2 } = new MessageChannel();
                            port1.onmessage = () => port2.postMessage(0);
                            port2.postMessage(0);
                        })();
                        new Promise(() => {})
                        """,
                    awaitPromise: true,
                    returnByValue: true,
                    objectGroup: nil
                )
            }
        }
        try await Task.sleep(for: .milliseconds(delay))
        if closes {
            try await host.closeTarget(target.id)
        } else {
            _ = try await host.navigate(
                targetId: target.id,
                url: "data:text/html,<title>Next</title>",
                frameId: nil,
                waitUntil: .complete
            )
            #expect(await host.listTargets().first?.title == "Next")
            // A script that came after the navigation waits in the new document.
            try await host.closeTarget(target.id)
        }
        for wait in waits { await #expect(throws: AutomationError.self) { try await wait.value } }
    }

    @Test func emulatedMediaEndsWhenAClientClearsIt() async throws {
        let host = HeadlessBrowserHost()
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: nil
        )
        func isDark() async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: "matchMedia('(prefers-color-scheme: dark)').matches",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        let dark = AutomationEmulatedMedia(media: nil, features: ["prefers-color-scheme": "dark"])
        try await host.setEmulatedMedia(targetId: target.id, media: dark)
        #expect(try await isDark() == .bool(true))
        try await host.setEmulatedMedia(targetId: target.id, media: AutomationEmulatedMedia())
        #expect(try await isDark() == .bool(false))
    }

    @Test func aDownloadBehaviorHoldsForItsOwnContext() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = HeadlessBrowserHost(
            downloadFolder: root,
            sessionFactory: {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [HeadlessFrameProtocol.self]
                return BrowserSession(configuration: configuration)
            }
        )
        defer { Task { await host.closeBrowser() } }
        var events = await host.events().makeAsyncIterator()
        func download(in context: String) async throws -> AutomationDownload {
            _ = try await host.createTarget(
                url: "https://parent.example.test/file",
                width: 640,
                height: 480,
                userContextId: context
            )
            while let event = await events.next() {
                if case .downloadChanged(let download) = event, download.state != .inProgress {
                    return download
                }
            }
            throw CancellationError()
        }
        func folder(_ download: AutomationDownload) -> String? {
            download.path.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent }
        }
        let other = try await host.createUserContext()
        let shared = root.appending(path: "shared").path
        try await host.setDownloadBehavior(.allow(folder: shared, namedByID: false), userContextId: nil)
        try await host.setDownloadBehavior(.deny, userContextId: other)
        #expect(folder(try await download(in: "default")) == "shared")
        #expect(try await download(in: other).state == .canceled)
        try await host.setDownloadBehavior(nil, userContextId: other)
        #expect(folder(try await download(in: other)) == "shared")
        await #expect(throws: AutomationError.userContextNotFound("missing")) {
            try await host.setDownloadBehavior(.deny, userContextId: "missing")
        }
    }

    @Test func aLinkFromAnotherSitesFrameSendsNoStrictCookies() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "about:blank",
            width: 640,
            height: 480,
            userContextId: nil
        )
        func open(_ path: String) async throws {
            _ = try await host.navigate(
                targetId: target.id,
                url: "https://parent.example.test" + path,
                frameId: nil,
                waitUntil: .complete
            )
        }
        func title() async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: "document.title",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        try await open("/strict")
        try await open("/cookies")
        #expect(try await title() == .string("strict=1"))
        try await open("/strict")
        let deadline = ContinuousClock.now + .seconds(5)
        while try await host.frameTree(targetId: target.id).children.first?.url
            != "https://frame.other.test/up"
        {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        for kind in [AutomationMouseEvent.Kind.pressed, .released] {
            try await host.dispatchMouseEvent(
                targetId: target.id,
                event: AutomationMouseEvent(kind: kind, x: 20, y: 20, button: "left")
            )
        }
        #expect(try await title() == .string("missing"))
    }

    private func frameHost() -> HeadlessBrowserHost {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeadlessFrameProtocol.self]
        return HeadlessBrowserHost(defaultSession: BrowserSession(configuration: configuration))
    }

    @Test(arguments: ["frame", "timer"])
    func navigationFromADocumentTaskKeepsTheNextDocumentRunning(_ source: String) async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let origin = "https://frame.example.test"
        let target = try await host.createTarget(
            url: origin + "/schedule?" + source,
            width: nil,
            height: nil,
            userContextId: nil
        )
        let deadline = ContinuousClock.now + .seconds(3)
        while await host.listTargets().first?.title != "settled" {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        let history = try await host.navigationHistory(targetId: target.id)
        #expect(history.entries.map(\.url) == [origin + "/schedule?" + source, origin + "/result"])
        let order = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "localStorage.log",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(order.result.value == .string("swap hide load show reveal"))
    }

    @Test(arguments: ["complete", "stop", "replace"])
    func aDelayedScriptWaitsInTheInstalledDocument(_ action: String) async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let origin = "https://parent.example.test"
        let target = try await host.createTarget(
            url: origin + "/old",
            width: nil,
            height: nil,
            userContextId: nil
        )
        _ = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "sessionStorage.log = ''; onpagehide = () => { sessionStorage.log += 'hide '; }",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        let loading = Task {
            try await host.navigate(
                targetId: target.id,
                url: origin + "/delayed?" + action,
                frameId: nil,
                waitUntil: .complete
            )
        }
        defer {
            loading.cancel()
            HeadlessFrameProtocol.finishScript(action)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while await host.listTargets().first?.title != "painting"
            || !HeadlessFrameProtocol.held.withLock({ $0[action] != nil })
        {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        if action == "complete" {
            HeadlessFrameProtocol.finishScript(action)
            _ = try await loading.value
            let order = "hide reveal frame script load show"
            #expect(await host.listTargets().first?.title == order)
            let history = try await host.navigationHistory(targetId: target.id)
            #expect(history.entries[history.currentIndex].title == order)
        } else {
            if action == "stop" {
                try await host.stopLoading(targetId: target.id)
            } else {
                _ = try await host.navigate(
                    targetId: target.id,
                    url: origin + "/chosen",
                    frameId: nil,
                    waitUntil: .complete
                )
                #expect(await host.listTargets().first?.url == origin + "/chosen")
            }
            await #expect(throws: AutomationError.navigationFailed("Navigation canceled")) {
                try await loading.value
            }
        }
    }

    @Test func aReplacementLoadHandlerCanWriteCookiesAndNavigateAgain() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: nil
        )
        let origin = "https://parent.example.test"
        _ = try await host.navigate(
            targetId: target.id,
            url: origin + "/on-load",
            frameId: nil,
            waitUntil: .complete
        )
        let deadline = ContinuousClock.now + .seconds(3)
        while await host.listTargets().first?.url != origin + "/cookies" {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await host.listTargets().first?.title == "visit=1")
        func evaluate(_ script: String) async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: script,
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        #expect(try await evaluate("sessionStorage.mode") == .string("replace"))
        _ = try await evaluate(
            """
            onpageswap = e => {
              const a = e.activation;
              sessionStorage.mode = a ? a.navigationType + ":" + (a.entry === a.from) : "private";
            };
            """
        )
        try await host.reload(targetId: target.id, ignoreCache: false)
        #expect(try await evaluate("sessionStorage.mode") == .string("reload:true"))
        let history = try await host.navigationHistory(targetId: target.id)
        #expect(history.entries.map(\.url) == ["about:blank", origin + "/cookies"])
        _ = try await evaluate("onpageswap = e => { sessionStorage.mode = e.activation.navigationType; }")
        _ = try await host.navigate(
            targetId: target.id,
            url: origin + "/last",
            frameId: nil,
            waitUntil: .complete
        )
        #expect(try await evaluate("sessionStorage.mode") == .string("push"))
        _ = try await evaluate("onpageswap = e => { sessionStorage.mode = String(e.activation); }")
        _ = try await host.navigate(
            targetId: target.id,
            url: "https://frame.other.test/x",
            frameId: nil,
            waitUntil: .complete
        )
        _ = try await host.navigate(
            targetId: target.id,
            url: origin + "/back",
            frameId: nil,
            waitUntil: .complete
        )
        #expect(try await evaluate("sessionStorage.mode") == .string("null"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["commit", "cancel", "supersede"])
    func theCurrentPageRendersWhileAReplacementWaitsForItsResponse(_ action: String) async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let origin = "https://frame.example.test"
        let start = origin + "/leave?" + action
        let target = try await host.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: nil
        )
        _ = try await host.navigate(targetId: target.id, url: start, frameId: nil, waitUntil: .complete)
        let deadline = ContinuousClock.now + .seconds(3)
        while await host.listTargets().first?.title != "painted"
            || !HeadlessFrameProtocol.held.withLock({ $0[action] != nil })
        {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        let expected: [String]
        let log: String
        if action == "commit" {
            let reply = try #require(HeadlessFrameProtocol.held.withLock { $0.removeValue(forKey: action) })
            reply.transfer.respond("<title>arrived</title>", headers: ["Content-Type": "text/html"])
            while await host.listTargets().first?.title != "arrived" {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            expected = [origin + "/waiting?" + action]
            log = "reveal frame replace hide"
        } else if action == "cancel" {
            try await host.stopLoading(targetId: target.id)
            expected = [start]
            log = "reveal frame "
        } else {
            _ = try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: "requestAnimationFrame(() => location.href = '/chosen')",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            while await host.listTargets().first?.url != origin + "/chosen" {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            expected = [start, origin + "/chosen"]
            log = "reveal frame push hide"
        }
        let result = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "new Promise(resolve => requestAnimationFrame(() => resolve(sessionStorage.log)))",
            awaitPromise: true,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(result.result.value == .string(log))
        let history = try await host.navigationHistory(targetId: target.id)
        #expect(history.entries.map(\.url) == ["about:blank"] + expected)
    }

    @Test func explicitNavigationSupersedesASlowScriptNavigation() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let origin = "https://frame.example.test"
        let target = try await host.createTarget(
            url: origin + "/schedule?slow",
            width: nil,
            height: nil,
            userContextId: nil
        )
        let deadline = ContinuousClock.now + .seconds(3)
        while !HeadlessFrameProtocol.held.withLock({ $0["slow"] != nil }) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await host.navigate(
            targetId: target.id,
            url: origin + "/chosen",
            frameId: nil,
            waitUntil: .complete
        )
        let history = try await host.navigationHistory(targetId: target.id)
        #expect(history.entries.map(\.url) == [origin + "/schedule?slow", origin + "/chosen"])
    }

    @Test func sessionStorageFollowsOneTargetAcrossNavigationsAndReload() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let origin = "https://parent.example.test"
        let target = try await host.createTarget(
            url: origin + "/a",
            width: nil,
            height: nil,
            userContextId: nil
        )
        func read(_ target: AutomationTargetInfo, setting: Bool = false) async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: (setting ? "sessionStorage.marker = 'kept'; " : "")
                    + "sessionStorage.getItem('marker')",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        func navigate(_ url: String) async throws {
            _ = try await host.navigate(targetId: target.id, url: url, frameId: nil, waitUntil: .complete)
        }
        #expect(try await read(target, setting: true) == .string("kept"))
        try await navigate(origin + "/b")
        #expect(try await read(target) == .string("kept"))
        try await host.reload(targetId: target.id, ignoreCache: false)
        #expect(try await read(target) == .string("kept"))
        try await navigate("https://frame.other.test/c")
        #expect(try await read(target) == .null)
        try await navigate("about:blank")
        try await navigate(origin + "/d")
        #expect(try await read(target) == .string("kept"))
        let other = try await host.createTarget(
            url: origin + "/d",
            width: nil,
            height: nil,
            userContextId: nil
        )
        #expect(try await read(other) == .null)
    }

    @Test func deliversGeometryObserversWithoutCaptureOrAwaitingAPromise() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "https://parent.example.test/observers",
            width: 400,
            height: 300,
            userContextId: nil
        )
        func evaluate(_ script: String) async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: script,
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        func reports(_ expected: String) async throws -> JSONValue? {
            let deadline = ContinuousClock.now + .seconds(2)
            var last: JSONValue?
            repeat {
                last = try await evaluate("seen.join() + '/' + widths.join()")
                if last == .string(expected) { break }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            return last
        }
        try #require(try await reports("true/40") == .string("true/40"))
        _ = try await evaluate("box.style.cssText = 'width:60px;height:20px;margin-top:500px'")
        try #require(try await reports("true,false/40,60") == .string("true,false/40,60"))
        _ = try await evaluate("setTimeout(() => { box.style.marginTop = '0'; }, 0)")
        try #require(try await reports("true,false,true/40,60") == .string("true,false,true/40,60"))

        for kind in [AutomationMouseEvent.Kind.pressed, .released] {
            try await host.dispatchMouseEvent(
                targetId: target.id,
                event: AutomationMouseEvent(kind: kind, x: 12, y: 12, button: "left")
            )
        }
        _ = try await evaluate("io.disconnect(); box.style.width = '70px'")
        try #require(try await reports("true,false,true/40,60,70") == .string("true,false,true/40,60,70"))
        _ = try await evaluate(
            "setTimeout(() => { box.style.width = '80px'; box.style.marginTop = '500px' }, 0)"
        )
        try #require(
            try await reports("true,false,true/40,60,70,80") == .string("true,false,true/40,60,70,80")
        )
        _ = try await evaluate("io.observe(box)")
        #expect(
            try await reports("true,false,true,false/40,60,70,80")
                == .string("true,false,true,false/40,60,70,80")
        )
    }

    @Test func burstOfStyleChangesPreservesMicrotasksAndPresentsFinalGeometry() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }
        let target = try await host.createTarget(
            url: "https://parent.example.test/observers",
            width: 400,
            height: 300,
            userContextId: nil
        )
        func evaluate(_ script: String) async throws -> JSONValue? {
            try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: script,
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            ).result.value
        }
        _ = try await evaluate(
            """
            window.completed = 0;
            window.ordered = true;
            for (let i = 0; i < 64; ++i) {
              setTimeout(() => {
                if (window.completed !== i) window.ordered = false;
                box.style.width = (41 + i) + "px";
                Promise.resolve().then(() => ++window.completed);
              }, 0);
            }
            """
        )
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if try await evaluate("widths[widths.length - 1] === 104") == .bool(true) { break }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        #expect(
            try await evaluate("[window.ordered,window.completed,widths[widths.length-1]].join()")
                == .string("true,64,104")
        )
    }

    @Test func servicesDynamicFramesAndDescendantTimersAfterEvaluation() async throws {
        let host = frameHost()
        defer { Task { await host.closeBrowser() } }

        let target = try await host.createTarget(
            url: "about:blank",
            width: 640,
            height: 480,
            userContextId: nil
        )
        _ = try await host.navigate(
            targetId: target.id,
            url: "https://parent.example.test/root",
            frameId: nil,
            waitUntil: .complete
        )
        _ = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "mount()",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )

        let deadline = ContinuousClock.now + .seconds(2)
        var childID: String?
        while ContinuousClock.now < deadline {
            let tree = try await host.frameTree(targetId: target.id)
            if let child = tree.children.first, child.url == "https://frame.example.test/child" {
                childID = child.id
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let childFrameID = try #require(childID)

        var title: JSONValue?
        while ContinuousClock.now < deadline {
            title = try await host.evaluate(
                targetId: target.id,
                frameId: childFrameID,
                expression: "document.title",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            ).result.value
            if title == .string("settled") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(title == .string("settled"))
    }

    @Test(arguments: [true, false])
    func headlessKeepsVisibleContentAfterStickyResize(anchoring: Bool) async throws {
        let host = HeadlessBrowserHost()
        let html = """
            <style>
              html { overflow-anchor:\(anchoring ? "auto" : "none") }
              body { margin:0 } header { position:sticky; top:10px; height:60px }
            </style>
            <div style="height:160px"></div><header></header><main style="height:400px"></main>
            """
        let target = try await host.createTarget(
            url: "data:text/html;base64," + Data(html.utf8).base64EncodedString(),
            width: 240,
            height: 160,
            userContextId: nil
        )
        func paint() async throws -> Double {
            _ = try await host.captureScreenshot(
                targetId: target.id,
                options: AutomationScreenshotOptions(format: .png)
            )
            return try await host.layoutMetrics(targetId: target.id).scrollY
        }
        try await host.dispatchMouseEvent(
            targetId: target.id,
            event: AutomationMouseEvent(kind: .wheel, x: 100, y: 100, deltaY: 190)
        )
        // A scroll listener can resize the header before the next paint.
        #expect(try await host.layoutMetrics(targetId: target.id).scrollY == 190)
        _ = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "document.querySelector('header').style.height='40px'",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(try await paint() == (anchoring ? 170 : 190))
        try await host.closeTarget(target.id)
    }

    @Test func screenshotsCookiesEmulationAndEventStreaming() async throws {
        let host = HeadlessBrowserHost(dialogTimeout: .seconds(2))
        let stream = await host.events()

        let collector = Task<[AutomationEvent], Never> {
            var collected: [AutomationEvent] = []
            for await event in stream {
                collected.append(event)
                if case .dialogOpening(let targetId, _) = event {
                    try? await host.handleDialog(targetId: targetId, accept: true, promptText: "yes-user")
                }
            }
            return collected
        }

        let target = try await host.createTarget(
            url: "about:blank",
            width: 320,
            height: 240,
            userContextId: nil
        )
        _ = try await host.addPreloadScript(targetId: target.id, source: "window.__preloadRan = true;")
        _ = try await host.navigate(
            targetId: target.id,
            url:
                "data:text/html,<body style='margin:0;background:#336699'><div style='width:100px;height:100px;background:#ffffff'></div><script>console.log('ready');</script></body>",
            frameId: nil,
            waitUntil: .complete
        )

        // Screenshot PNG magic bytes and exact dimensions.
        let png = try await host.captureScreenshot(
            targetId: target.id,
            options: AutomationScreenshotOptions(format: .png)
        )
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        #expect(Array(png.prefix(8)) == pngMagic)

        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(cgImage.width == 320)
        #expect(cgImage.height == 240)

        // Clipped JPEG screenshot.
        let jpeg = try await host.captureScreenshot(
            targetId: target.id,
            options: AutomationScreenshotOptions(
                format: .jpeg,
                quality: 85,
                clip: CGRect(x: 0, y: 0, width: 100, height: 80)
            )
        )
        #expect(Array(jpeg.prefix(2)) == [0xFF, 0xD8])
        let jpegSource = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let jpegImage = try #require(CGImageSourceCreateImageAtIndex(jpegSource, 0, nil))
        #expect(jpegImage.width == 100)
        #expect(jpegImage.height == 80)

        // Emulation: viewport, UA, media.
        try await host.setViewport(
            targetId: target.id,
            override: AutomationViewportOverride(width: 500, height: 400, deviceScaleFactor: 2)
        )
        let metrics = try await host.layoutMetrics(targetId: target.id)
        #expect(metrics.viewportWidth == 500)
        #expect(metrics.viewportHeight == 400)
        #expect(metrics.scale == 2)

        try await host.setUserAgent(
            targetId: target.id,
            userAgent: "HeadlessTest/1.0",
            acceptLanguage: "en-US",
            platform: "macOS"
        )
        try await host.setEmulatedMedia(
            targetId: target.id,
            media: AutomationEmulatedMedia(media: "print", features: ["prefers-color-scheme": "dark"])
        )
        let envCheck = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression:
                "[window.__preloadRan, navigator.userAgent, matchMedia('(prefers-color-scheme: dark)').matches, matchMedia('print').matches]",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(
            envCheck.result.value
                == .array([.bool(true), .string("HeadlessTest/1.0"), .bool(true), .bool(true)])
        )

        // Dialog interception & resolution via handleDialog.
        let promptRes = try await host.evaluate(
            targetId: target.id,
            frameId: nil,
            expression: "prompt('who?', 'default')",
            awaitPromise: false,
            returnByValue: true,
            objectGroup: nil
        )
        #expect(promptRes.result.value == .string("yes-user"))

        // Cookies.
        try await host.setCookie(
            targetId: target.id,
            cookie: AutomationCookie(name: "token", value: "xyz", domain: "example.org"),
            url: "https://example.org/"
        )
        let cookies = try await host.getCookies(targetId: target.id, urls: ["https://example.org/"])
        #expect(cookies.count == 1)
        #expect(cookies[0].name == "token")
        #expect(cookies[0].value == "xyz")
        try await host.deleteCookies(
            targetId: target.id,
            name: "token",
            url: "https://example.org/",
            domain: nil,
            path: nil
        )
        #expect(try await host.getCookies(targetId: target.id, urls: nil).isEmpty)

        // Give console forwarder a brief moment to emit console.log('ready').
        try await Task.sleep(for: .milliseconds(30))
        await host.closeBrowser()

        let events = await collector.value
        #expect(events.contains(where: { if case .targetCreated = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .navigationStarted = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .frameNavigated = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .domContentLoaded = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .loadEventFired = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .executionContextCreated = $0 { true } else { false } }))
        #expect(
            events.contains(where: {
                if case .consoleMessage(_, let msg) = $0 { return msg.text == "ready" }
                return false
            })
        )
        #expect(events.contains(where: { if case .dialogOpening = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .dialogClosed = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .targetDestroyed = $0 { true } else { false } }))
    }

    @Test func pluggableAXTreeProviderOverridesFallback() async throws {
        let host = HeadlessBrowserHost(axTreeProvider: { _, _, frameId in
            [
                AutomationAXNode(
                    nodeId: "custom-1",
                    role: "RootWebArea",
                    name: "CustomAX",
                    frameId: frameId
                )
            ]
        })
        defer { Task { await host.closeBrowser() } }

        let target = try await host.createTarget(
            url: "data:text/html,<p>Hi</p>",
            width: 400,
            height: 300,
            userContextId: nil
        )
        let tree = try await host.getFullAXTree(targetId: target.id, depth: nil, frameId: nil)
        #expect(tree.count == 1)
        #expect(tree[0].nodeId == "custom-1")
        #expect(tree[0].name == "CustomAX")
    }
}
