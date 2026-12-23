import Automation
import CoreGraphics
import Foundation
import ImageIO
import Network
import Synchronization
import Testing

@Suite("Automation End-to-End (CDP + WebDriver BiDi)")
struct AutomationEndToEndTests {
    // MARK: - 1. CDP Full-Stack Flow

    @Test func cdpAgentBrowserFullFlow() async throws {
        let fixture = LoopbackFixtureServer(routes: [
            "/form": .html(Self.interactiveFormHTML),
            "/page-two": .html(
                "<!doctype html><html><head><title>Page Two</title></head><body><h1>Second</h1></body></html>"
            ),
        ])
        let fixturePort = try await fixture.start()
        defer { Task { await fixture.stop() } }

        let formURL = "http://127.0.0.1:\(fixturePort)/form"
        let pageTwoURL = "http://127.0.0.1:\(fixturePort)/page-two"

        let backend = HeadlessBrowserHost()
        let server = AutomationServer.makeDefault(backend: backend, port: 0)
        let serverPort = try await server.start()
        defer {
            Task {
                await backend.closeBrowser()
                await server.stop()
            }
        }

        // Discovery: GET /json/version -> webSocketDebuggerUrl
        let httpSession = URLSession(configuration: .ephemeral)
        defer { httpSession.invalidateAndCancel() }
        let versionURL = try #require(URL(string: "http://127.0.0.1:\(serverPort)/json/version"))
        let (versionData, versionResponse) = try await httpSession.data(from: versionURL)
        #expect((versionResponse as? HTTPURLResponse)?.statusCode == 200)
        let version = try JSONValue.decode(versionData)
        let wsURLString = try #require(version["webSocketDebuggerUrl"]?.stringValue)
        let wsURL = try #require(URL(string: wsURLString))

        let cdp = try await CDPWebSocketClient.connect(to: wsURL)
        defer { cdp.close() }

        // Create and attach target with flattened session multiplexing
        let created = try await cdp.send("Target.createTarget", params: ["url": "about:blank"])
        let targetId = try #require(created["targetId"]?.stringValue)

        let attached = try await cdp.send(
            "Target.attachToTarget",
            params: ["targetId": .string(targetId), "flatten": true]
        )
        let sessionId = try #require(attached["sessionId"]?.stringValue)
        let attachedEvent = try await cdp.waitForEvent("Target.attachedToTarget")
        #expect(attachedEvent["params"]?["sessionId"]?.stringValue == sessionId)
        #expect(attachedEvent["params"]?["targetInfo"]?["targetId"]?.stringValue == targetId)

        // Enable core domains on the attached flat session
        _ = try await cdp.send("Page.enable", sessionId: sessionId)
        _ = try await cdp.send("Runtime.enable", sessionId: sessionId)
        _ = try await cdp.send("DOM.enable", sessionId: sessionId)
        _ = try await cdp.send("Accessibility.enable", sessionId: sessionId)
        _ = try await cdp.send("Network.enable", sessionId: sessionId)

        // Navigate to the loopback HTTP fixture page
        _ = try await cdp.send(
            "Page.navigate",
            params: ["url": .string(formURL)],
            sessionId: sessionId
        )

        // Verify navigation lifecycle, console, and network events
        _ = try await cdp.waitForEvent("Page.domContentEventFired", sessionId: sessionId)
        _ = try await cdp.waitForEvent("Page.loadEventFired", sessionId: sessionId)
        let consoleEvent = try await cdp.waitForEvent("Runtime.consoleAPICalled", sessionId: sessionId) {
            event in
            event["params"]?["args"]?.arrayValue?.first?["value"]?.stringValue == "page-ready"
        }
        #expect(consoleEvent["params"]?["type"]?.stringValue == "log")

        let responseEvent = try await cdp.waitForEvent("Network.responseReceived", sessionId: sessionId) {
            event in
            event["params"]?["response"]?["url"]?.stringValue == formURL
        }
        #expect(responseEvent["params"]?["response"]?["status"]?.intValue == 200)

        // Inspect full accessibility tree
        let axResult = try await cdp.send("Accessibility.getFullAXTree", sessionId: sessionId)
        let axNodes = try #require(axResult["nodes"]?.arrayValue)

        let headingNode = try #require(Self.findAXNode(in: axNodes, role: "heading", name: "Registration"))
        #expect(headingNode["backendDOMNodeId"]?.intValue != nil)

        let textboxNode = try #require(Self.findAXNode(in: axNodes, role: "textbox", name: "Name"))
        let textboxBackendID = try #require(textboxNode["backendDOMNodeId"]?.intValue)

        let checkboxNode = try #require(Self.findAXNode(in: axNodes, role: "checkbox"))
        let checkboxBackendID = try #require(checkboxNode["backendDOMNodeId"]?.intValue)

        let buttonNode = try #require(Self.findAXNode(in: axNodes, role: "button", name: "Submit"))
        let buttonBackendID = try #require(buttonNode["backendDOMNodeId"]?.intValue)

        // Focus textbox and insert text via Input.insertText
        _ = try await cdp.send(
            "DOM.focus",
            params: ["backendNodeId": .int(textboxBackendID)],
            sessionId: sessionId
        )
        _ = try await cdp.send(
            "Input.insertText",
            params: ["text": "Ada"],
            sessionId: sessionId
        )

        // Verify live AX value updated to "Ada"
        let updatedAX = try await cdp.send("Accessibility.getFullAXTree", sessionId: sessionId)
        let updatedAXNodes = try #require(updatedAX["nodes"]?.arrayValue)
        let updatedTextbox = try #require(
            Self.findAXNode(in: updatedAXNodes, role: "textbox", name: "Name")
        )
        #expect(updatedTextbox["value"]?["value"]?.stringValue == "Ada")

        // Toggle checkbox via DOM.getBoxModel + Input.dispatchMouseEvent
        let checkboxBox = try await cdp.send(
            "DOM.getBoxModel",
            params: ["backendNodeId": .int(checkboxBackendID)],
            sessionId: sessionId
        )
        let checkboxCenter = try Self.boxCenter(from: checkboxBox["model"])
        try await Self.cdpClick(cdp, at: checkboxCenter, sessionId: sessionId)

        // Click submit button via DOM.getBoxModel + Input.dispatchMouseEvent
        let buttonBox = try await cdp.send(
            "DOM.getBoxModel",
            params: ["backendNodeId": .int(buttonBackendID)],
            sessionId: sessionId
        )
        let buttonCenter = try Self.boxCenter(from: buttonBox["model"])
        try await Self.cdpClick(cdp, at: buttonCenter, sessionId: sessionId)

        // Verify click handler saw "Ada" and checked state
        let resultEval = try await cdp.send(
            "Runtime.evaluate",
            params: [
                "expression": "document.getElementById('result').textContent",
                "returnByValue": true,
            ],
            sessionId: sessionId
        )
        #expect(resultEval["result"]?["value"]?.stringValue == "Submitted: Ada (yes)")

        // Verify awaitPromise evaluation
        let promiseEval = try await cdp.send(
            "Runtime.evaluate",
            params: [
                "expression": "Promise.resolve(21 * 2)",
                "awaitPromise": true,
                "returnByValue": true,
            ],
            sessionId: sessionId
        )
        #expect(promiseEval["result"]?["value"]?.intValue == 42)

        // Verify DOM.resolveNode + Runtime.callFunctionOn
        let resolved = try await cdp.send(
            "DOM.resolveNode",
            params: ["backendNodeId": .int(textboxBackendID)],
            sessionId: sessionId
        )
        let objectId = try #require(resolved["object"]?["objectId"]?.stringValue)
        let callResult = try await cdp.send(
            "Runtime.callFunctionOn",
            params: [
                "objectId": .string(objectId),
                "functionDeclaration": "function() { return this.id + ':' + this.value; }",
                "returnByValue": true,
            ],
            sessionId: sessionId
        )
        #expect(callResult["result"]?["value"]?.stringValue == "name:Ada")

        // Verify PNG screenshot
        let shot = try await cdp.send(
            "Page.captureScreenshot",
            params: ["format": "png"],
            sessionId: sessionId
        )
        let base64PNG = try #require(shot["data"]?.stringValue)
        try Self.assertValidPNG(base64: base64PNG)

        // Verify cookie round-trip on the loopback HTTP origin
        let setCookie = try await cdp.send(
            "Network.setCookie",
            params: [
                "name": "session_token",
                "value": "abc123",
                "url": .string(formURL),
            ],
            sessionId: sessionId
        )
        #expect(setCookie["success"]?.boolValue == true)

        let getCookies = try await cdp.send(
            "Network.getCookies",
            params: ["urls": .array([.string(formURL)])],
            sessionId: sessionId
        )
        let cookies = try #require(getCookies["cookies"]?.arrayValue)
        let tokenCookie = try #require(cookies.first { $0["name"]?.stringValue == "session_token" })
        #expect(tokenCookie["value"]?.stringValue == "abc123")

        // Multi-page navigation sends stored cookie and also handles data: URLs
        _ = try await cdp.send(
            "Page.navigate",
            params: ["url": .string(pageTwoURL)],
            sessionId: sessionId
        )
        let pageTwoTitle = try await cdp.send(
            "Runtime.evaluate",
            params: ["expression": "document.title", "returnByValue": true],
            sessionId: sessionId
        )
        #expect(pageTwoTitle["result"]?["value"]?.stringValue == "Page Two")
        let cookieHeader = await fixture.lastCookieHeader(for: "/page-two")
        #expect(cookieHeader?.contains("session_token=abc123") == true)

        _ = try await cdp.send(
            "Page.navigate",
            params: ["url": "data:text/html,<title>Inline</title><p>Hello</p>"],
            sessionId: sessionId
        )
        let inlineTitle = try await cdp.send(
            "Runtime.evaluate",
            params: ["expression": "document.title", "returnByValue": true],
            sessionId: sessionId
        )
        #expect(inlineTitle["result"]?["value"]?.stringValue == "Inline")

        // Verify Emulation.setDeviceMetricsOverride updates Page.getLayoutMetrics
        _ = try await cdp.send(
            "Emulation.setDeviceMetricsOverride",
            params: [
                "width": 640,
                "height": 480,
                "deviceScaleFactor": 2,
                "mobile": false,
            ],
            sessionId: sessionId
        )
        let metrics = try await cdp.send("Page.getLayoutMetrics", sessionId: sessionId)
        #expect(metrics["cssLayoutViewport"]?["clientWidth"]?.intValue == 640)
        #expect(metrics["cssLayoutViewport"]?["clientHeight"]?.intValue == 480)
        #expect(metrics["layoutViewport"]?["clientWidth"]?.intValue == 640)
        #expect(metrics["layoutViewport"]?["clientHeight"]?.intValue == 480)
    }

    // MARK: - 2. WebDriver BiDi Full-Stack Flow

    /// The exchange that every client starts with, checked down to the pixels of the picture.
    @Test(arguments: [1, 3])
    func opensLoadsReadsPicturesAndClosesPages(pages: Int) async throws {
        let colors = [(255, 0, 0), (0, 128, 0), (0, 0, 255)]
        let fixture = LoopbackFixtureServer(
            routes: Dictionary(
                uniqueKeysWithValues: colors.enumerated().map { index, color in
                    let style = "margin:0;background:rgb(\(color.0),\(color.1),\(color.2))"
                    return ("/\(index)", .html("<title>Page \(index)</title><body style='\(style)'>"))
                }
            )
        )
        let fixturePort = try await fixture.start()
        let backend = HeadlessBrowserHost()
        let server = AutomationServer.makeDefault(backend: backend, port: 0)
        let port = try await server.start()
        defer {
            Task {
                await backend.closeBrowser()
                await server.stop()
                await fixture.stop()
            }
        }
        let versionURL = try #require(URL(string: "http://127.0.0.1:\(port)/json/version"))
        let version = try JSONValue.decode(try await URLSession.shared.data(from: versionURL).0)
        let address = try #require(version["webSocketDebuggerUrl"]?.stringValue)
        let cdp = try await CDPWebSocketClient.connect(to: try #require(URL(string: address)))
        defer { cdp.close() }

        func visit(_ index: Int) async throws {
            let (width, height) = (120 + index * 10, 80)
            let created = try await cdp.send("Target.createTarget", params: ["url": "about:blank"])
            let targetId = try #require(created["targetId"]?.stringValue)
            let params: [String: JSONValue] = ["targetId": .string(targetId), "flatten": true]
            let attached = try await cdp.send("Target.attachToTarget", params: params)
            let session = try #require(attached["sessionId"]?.stringValue)
            for domain in ["Page", "Runtime"] {
                _ = try await cdp.send("\(domain).enable", sessionId: session)
            }
            _ = try await cdp.send(
                "Emulation.setDeviceMetricsOverride",
                params: [
                    "width": .int(width), "height": .int(height), "deviceScaleFactor": 1, "mobile": false,
                ],
                sessionId: session
            )
            let url = "http://127.0.0.1:\(fixturePort)/\(index)"
            let navigated = try await cdp.send(
                "Page.navigate",
                params: ["url": .string(url)],
                sessionId: session
            )
            #expect(navigated["frameId"]?.stringValue == targetId && navigated["errorText"] == nil)
            _ = try await cdp.waitForEvent("Page.loadEventFired", sessionId: session)
            let title = try await cdp.send(
                "Runtime.evaluate",
                params: ["expression": "document.title + innerWidth", "returnByValue": true],
                sessionId: session
            )
            #expect(title["result"]?["value"]?.stringValue == "Page \(index)\(width)")
            let picture = try await cdp.send(
                "Page.captureScreenshot",
                params: ["format": "png"],
                sessionId: session
            )
            let data = try #require(picture["data"]?.stringValue.flatMap { Data(base64Encoded: $0) })
            let color = colors[index]
            #expect(try pixels(of: data, width: width, height: height) == [[color.0, color.1, color.2, 255]])

            _ = try await cdp.send("Target.detachFromTarget", params: ["sessionId": .string(session)])
            await #expect(throws: (any Error).self) {
                try await cdp.send("Runtime.evaluate", params: ["expression": "1"], sessionId: session)
            }
            _ = try await cdp.send("Target.closeTarget", params: ["targetId": .string(targetId)])
            let left = try await cdp.send("Target.getTargets")
            let ids = left["targetInfos"]?.arrayValue?.compactMap { $0["targetId"]?.stringValue } ?? []
            #expect(!ids.contains(targetId))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<pages { group.addTask { try await visit(index) } }
            try await group.waitForAll()
        }
    }

    /// The distinct colors of a PNG, which must have this size.
    private func pixels(of png: Data, width: Int, height: Int) throws -> Set<[Int]> {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try #require(image.width == width && image.height == height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(
                CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Set(stride(from: 0, to: bytes.count, by: 4).map { bytes[$0..<$0 + 4].map(Int.init) })
    }

    @Test func bidiBrowseFullFlow() async throws {
        let fixture = LoopbackFixtureServer(routes: [
            "/form": .html(Self.interactiveFormHTML)
        ])
        let fixturePort = try await fixture.start()
        defer { Task { await fixture.stop() } }

        let formURL = "http://127.0.0.1:\(fixturePort)/form"

        let backend = HeadlessBrowserHost()
        let server = AutomationServer.makeDefault(backend: backend, port: 0)
        let serverPort = try await server.start()
        defer {
            Task {
                await backend.closeBrowser()
                await server.stop()
            }
        }

        let bidiURL = try #require(URL(string: "ws://127.0.0.1:\(serverPort)/session"))
        let bidi = try await BiDiWebSocketClient.connect(to: bidiURL)
        defer { bidi.close() }

        // session.status -> session.new -> session.subscribe
        let status = try await bidi.send("session.status")
        #expect(status["ready"]?.boolValue == true)

        let session = try await bidi.send("session.new", params: ["capabilities": [:]])
        #expect(session["sessionId"]?.stringValue?.isEmpty == false)
        #expect(session["capabilities"]?["browserName"]?.stringValue?.isEmpty == false)

        let sub = try await bidi.send(
            "session.subscribe",
            params: ["events": .array(["browsingContext.load", "log.entryAdded"])]
        )
        #expect(sub["subscription"]?.stringValue?.isEmpty == false)

        // browsingContext.create -> browsingContext.navigate
        let created = try await bidi.send("browsingContext.create", params: ["type": "tab"])
        let contextId = try #require(created["context"]?.stringValue)

        let nav = try await bidi.send(
            "browsingContext.navigate",
            params: [
                "context": .string(contextId),
                "url": .string(formURL),
                "wait": "complete",
            ]
        )
        #expect(nav["url"]?.stringValue == formURL)

        let loadEvent = try await bidi.waitForEvent("browsingContext.load") { event in
            event["params"]?["context"]?.stringValue == contextId
                && event["params"]?["url"]?.stringValue == formURL
        }
        #expect(loadEvent["params"]?["url"]?.stringValue == formURL)

        _ = try await bidi.waitForEvent("log.entryAdded") { event in
            event["params"]?["text"]?.stringValue == "page-ready"
        }

        // browsingContext.locateNodes via CSS and accessibility locators
        let cssLocated = try await bidi.send(
            "browsingContext.locateNodes",
            params: [
                "context": .string(contextId),
                "locator": ["type": "css", "value": "#name"],
            ]
        )
        let inputNodes = try #require(cssLocated["nodes"]?.arrayValue)
        #expect(inputNodes.count == 1)
        let inputSharedId = try #require(inputNodes[0]["sharedId"]?.stringValue)

        let axLocated = try await bidi.send(
            "browsingContext.locateNodes",
            params: [
                "context": .string(contextId),
                "locator": [
                    "type": "accessibility",
                    "value": ["role": "button", "name": "Submit"],
                ],
            ]
        )
        let buttonNodes = try #require(axLocated["nodes"]?.arrayValue)
        #expect(buttonNodes.count == 1)
        let buttonSharedId = try #require(buttonNodes[0]["sharedId"]?.stringValue)

        // script.evaluate & script.callFunction with arguments and awaitPromise: true
        let evalPromise = try await bidi.send(
            "script.evaluate",
            params: [
                "expression": "Promise.resolve(6 * 7)",
                "target": ["context": .string(contextId)],
                "awaitPromise": true,
            ]
        )
        #expect(evalPromise["type"]?.stringValue == "success")
        #expect(evalPromise["result"]?["value"]?.intValue == 42)

        let callResult = try await bidi.send(
            "script.callFunction",
            params: [
                "functionDeclaration":
                    "async (el, suffix) => { return el.tagName.toLowerCase() + ':' + el.id + ':' + suffix; }",
                "target": ["context": .string(contextId)],
                "arguments": .array([
                    ["sharedId": .string(inputSharedId)],
                    ["type": "string", "value": "ok"],
                ]),
                "awaitPromise": true,
            ]
        )
        #expect(callResult["type"]?.stringValue == "success")
        #expect(callResult["result"]?["value"]?.stringValue == "input:name:ok")

        // input.performActions: click input, type "Grace" + Enter, then click Submit
        let text = "Grace"
        var keyActions: [JSONValue] = []
        for ch in text {
            let s = String(ch)
            keyActions.append(["type": "keyDown", "value": .string(s)])
            keyActions.append(["type": "keyUp", "value": .string(s)])
        }
        // WebDriver Enter key code point (U+E007)
        keyActions.append(["type": "keyDown", "value": "\u{E007}"])
        keyActions.append(["type": "keyUp", "value": "\u{E007}"])

        _ = try await bidi.send(
            "input.performActions",
            params: [
                "context": .string(contextId),
                "actions": .array([
                    [
                        "type": "pointer",
                        "id": "mouse",
                        "actions": .array([
                            [
                                "type": "pointerMove",
                                "origin": [
                                    "type": "element",
                                    "element": ["sharedId": .string(inputSharedId)],
                                ],
                                "x": 0,
                                "y": 0,
                            ],
                            ["type": "pointerDown", "button": 0],
                            ["type": "pointerUp", "button": 0],
                        ]),
                    ],
                    [
                        "type": "key",
                        "id": "keyboard",
                        "actions": .array(keyActions),
                    ],
                    [
                        "type": "pointer",
                        "id": "mouse-submit",
                        "actions": .array([
                            [
                                "type": "pointerMove",
                                "origin": [
                                    "type": "element",
                                    "element": ["sharedId": .string(buttonSharedId)],
                                ],
                                "x": 0,
                                "y": 0,
                            ],
                            ["type": "pointerDown", "button": 0],
                            ["type": "pointerUp", "button": 0],
                        ]),
                    ],
                ]),
            ]
        )

        let domCheck = try await bidi.send(
            "script.evaluate",
            params: [
                "expression":
                    "({ value: document.getElementById('name').value, result: document.getElementById('result').textContent, enterSeen: window.__enterSeen === true })",
                "target": ["context": .string(contextId)],
                "awaitPromise": false,
            ]
        )
        let domMap = Self.bidiObjectMap(domCheck["result"])
        #expect(domMap["value"]?["value"]?.stringValue == "Grace")
        #expect(domMap["result"]?["value"]?.stringValue == "Submitted: Grace (no)")
        #expect(domMap["enterSeen"]?["value"]?.boolValue == true)

        // browsingContext.captureScreenshot -> valid base64 PNG
        let shot = try await bidi.send(
            "browsingContext.captureScreenshot",
            params: ["context": .string(contextId)]
        )
        let base64PNG = try #require(shot["data"]?.stringValue)
        try Self.assertValidPNG(base64: base64PNG)

        // storage.setCookie + storage.getCookies round-trip
        _ = try await bidi.send(
            "storage.setCookie",
            params: [
                "cookie": [
                    "name": "bidi_pref",
                    "value": ["type": "string", "value": "compact"],
                    "domain": "127.0.0.1",
                    "path": "/",
                ]
            ]
        )
        let cookieResult = try await bidi.send(
            "storage.getCookies",
            params: ["filter": ["name": "bidi_pref"]]
        )
        let cookies = try #require(cookieResult["cookies"]?.arrayValue)
        #expect(cookies.count == 1)
        #expect(cookies[0]["name"]?.stringValue == "bidi_pref")
        #expect(cookies[0]["value"]?["value"]?.stringValue == "compact")

        // Close context & end session
        _ = try await bidi.send("browsingContext.close", params: ["context": .string(contextId)])
        _ = try await bidi.send("session.end")
    }

    // MARK: - 3. Preload Scripts, Dialogs & Console Events (CDP + BiDi)

    @Test func preloadScriptsDialogsAndConsoleEvents() async throws {
        let fixture = LoopbackFixtureServer(routes: [
            "/preload": .html(Self.preloadTestHTML)
        ])
        let fixturePort = try await fixture.start()
        defer { Task { await fixture.stop() } }

        let preloadURL = "http://127.0.0.1:\(fixturePort)/preload"

        let backend = HeadlessBrowserHost()
        let server = AutomationServer.makeDefault(backend: backend, port: 0)
        let serverPort = try await server.start()
        defer {
            Task {
                await backend.closeBrowser()
                await server.stop()
            }
        }

        // --- CDP: Page.addScriptToEvaluateOnNewDocument + Console + Dialog ---
        let browserId = await server.browserId
        let cdpURL = try #require(URL(string: "ws://127.0.0.1:\(serverPort)/devtools/browser/\(browserId)"))
        let cdp = try await CDPWebSocketClient.connect(to: cdpURL)
        defer { cdp.close() }

        let cdpTarget = try await cdp.send("Target.createTarget", params: ["url": "about:blank"])
        let cdpTargetId = try #require(cdpTarget["targetId"]?.stringValue)
        let cdpAttached = try await cdp.send(
            "Target.attachToTarget",
            params: ["targetId": .string(cdpTargetId), "flatten": true]
        )
        let cdpSessionId = try #require(cdpAttached["sessionId"]?.stringValue)

        _ = try await cdp.send("Page.enable", sessionId: cdpSessionId)
        _ = try await cdp.send("Runtime.enable", sessionId: cdpSessionId)

        let preloadAdded = try await cdp.send(
            "Page.addScriptToEvaluateOnNewDocument",
            params: ["source": "window.__injected = 123;"],
            sessionId: cdpSessionId
        )
        #expect(preloadAdded["identifier"]?.stringValue?.isEmpty == false)

        _ = try await cdp.send(
            "Page.navigate",
            params: ["url": .string(preloadURL)],
            sessionId: cdpSessionId
        )
        _ = try await cdp.waitForEvent("Runtime.consoleAPICalled", sessionId: cdpSessionId) { event in
            event["params"]?["args"]?.arrayValue?.contains(where: { arg in
                arg["value"]?.stringValue == "injected:123"
            }) == true
        }
        let cdpOut = try await cdp.send(
            "Runtime.evaluate",
            params: ["expression": "document.getElementById('out').textContent", "returnByValue": true],
            sessionId: cdpSessionId
        )
        #expect(cdpOut["result"]?["value"]?.stringValue == "123")

        // Trigger a synchronous prompt asynchronously and answer via Page.handleJavaScriptDialog
        let cdpPromptTask = Task {
            try await cdp.send(
                "Runtime.evaluate",
                params: ["expression": "prompt('enter code', 'default')", "returnByValue": true],
                sessionId: cdpSessionId
            )
        }
        let cdpDialogEvent = try await cdp.waitForEvent(
            "Page.javascriptDialogOpening",
            sessionId: cdpSessionId
        )
        #expect(cdpDialogEvent["params"]?["type"]?.stringValue == "prompt")
        #expect(cdpDialogEvent["params"]?["message"]?.stringValue == "enter code")

        _ = try await cdp.send(
            "Page.handleJavaScriptDialog",
            params: ["accept": true, "promptText": "accepted-cdp"],
            sessionId: cdpSessionId
        )
        let cdpPromptResult = try await cdpPromptTask.value
        #expect(cdpPromptResult["result"]?["value"]?.stringValue == "accepted-cdp")

        // --- BiDi: script.addPreloadScript + log.entryAdded + userPrompt ---
        let bidiURL = try #require(URL(string: "ws://127.0.0.1:\(serverPort)/session"))
        let bidi = try await BiDiWebSocketClient.connect(to: bidiURL)
        defer { bidi.close() }

        _ = try await bidi.send("session.new", params: ["capabilities": [:]])
        _ = try await bidi.send(
            "session.subscribe",
            params: [
                "events": .array([
                    "browsingContext.load",
                    "log.entryAdded",
                    "browsingContext.userPromptOpened",
                ])
            ]
        )

        let bidiCreated = try await bidi.send("browsingContext.create", params: ["type": "tab"])
        let bidiContextId = try #require(bidiCreated["context"]?.stringValue)

        let bidiPreload = try await bidi.send(
            "script.addPreloadScript",
            params: [
                "functionDeclaration": "(val) => { window.__injected = val; }",
                "arguments": .array([["type": "number", "value": 123]]),
                "contexts": .array([.string(bidiContextId)]),
            ]
        )
        #expect(bidiPreload["script"]?.stringValue?.isEmpty == false)

        _ = try await bidi.send(
            "browsingContext.navigate",
            params: [
                "context": .string(bidiContextId),
                "url": .string(preloadURL),
                "wait": "complete",
            ]
        )

        let logEvent = try await bidi.waitForEvent("log.entryAdded") { event in
            event["params"]?["source"]?["context"]?.stringValue == bidiContextId
                && event["params"]?["text"]?.stringValue == "injected:123"
        }
        #expect(logEvent["params"]?["level"]?.stringValue == "info")

        let bidiOut = try await bidi.send(
            "script.evaluate",
            params: [
                "expression": "document.getElementById('out').textContent",
                "target": ["context": .string(bidiContextId)],
                "awaitPromise": false,
            ]
        )
        #expect(bidiOut["result"]?["value"]?.stringValue == "123")

        let bidiPromptTask = Task {
            try await bidi.send(
                "script.evaluate",
                params: [
                    "expression": "prompt('bidi code', 'fallback')",
                    "target": ["context": .string(bidiContextId)],
                    "awaitPromise": false,
                ]
            )
        }
        let bidiPromptEvent = try await bidi.waitForEvent("browsingContext.userPromptOpened") { event in
            event["params"]?["context"]?.stringValue == bidiContextId
        }
        #expect(bidiPromptEvent["params"]?["type"]?.stringValue == "prompt")
        #expect(bidiPromptEvent["params"]?["message"]?.stringValue == "bidi code")

        _ = try await bidi.send(
            "browsingContext.handleUserPrompt",
            params: [
                "context": .string(bidiContextId),
                "accept": true,
                "userText": "accepted-bidi",
            ]
        )
        let bidiPromptResult = try await bidiPromptTask.value
        #expect(bidiPromptResult["result"]?["value"]?.stringValue == "accepted-bidi")

        _ = try await bidi.send("browsingContext.close", params: ["context": .string(bidiContextId)])
        _ = try await bidi.send("session.end")
    }

    // MARK: - Neutral HTML Fixtures

    private static let interactiveFormHTML = """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <title>Interactive Form</title>
          <style>
            body { margin: 16px; font-family: sans-serif; }
            label { display: inline-block; margin-right: 8px; }
            input, button { margin: 4px 0; padding: 6px; }
            #result { margin-top: 8px; }
          </style>
        </head>
        <body>
          <h1>Registration</h1>
          <form onsubmit="return false;">
            <div>
              <label for="name">Name</label>
              <input id="name" type="text" value="">
            </div>
            <div>
              <input id="agree" type="checkbox">
              <label for="agree">Accept terms</label>
            </div>
            <div>
              <button id="submit" type="button">Submit</button>
            </div>
          </form>
          <div id="result"></div>
          <script>
            window.__enterSeen = false;
            var nameInput = document.getElementById('name');
            var agreeBox = document.getElementById('agree');
            var submitBtn = document.getElementById('submit');
            var resultDiv = document.getElementById('result');
            nameInput.addEventListener('keydown', function (ev) {
              if (ev.key === 'Enter') { window.__enterSeen = true; }
            });
            submitBtn.addEventListener('click', function () {
              resultDiv.textContent = 'Submitted: ' + nameInput.value + ' (' + (agreeBox.checked ? 'yes' : 'no') + ')';
            });
            console.log('page-ready');
          </script>
        </body>
        </html>
        """

    private static let preloadTestHTML = """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <title>Preload Check</title>
        </head>
        <body>
          <div id="out"></div>
          <script>
            var seen = String(window.__injected);
            document.getElementById('out').textContent = seen;
            console.log('injected:' + seen);
          </script>
        </body>
        </html>
        """

    // MARK: - Assertion & Action Helpers

    private static func findAXNode(
        in nodes: [JSONValue],
        role: String,
        name: String? = nil
    ) -> JSONValue? {
        nodes.first { node in
            guard node["role"]?["value"]?.stringValue == role else { return false }
            if let name {
                return node["name"]?["value"]?.stringValue == name
            }
            return true
        }
    }

    private static func boxCenter(from model: JSONValue?) throws -> (x: Double, y: Double) {
        let quad = try #require(
            model?["border"]?.arrayValue ?? model?["content"]?.arrayValue
        )
        #expect(quad.count == 8)
        let xs = [quad[0], quad[2], quad[4], quad[6]].compactMap(\.doubleValue)
        let ys = [quad[1], quad[3], quad[5], quad[7]].compactMap(\.doubleValue)
        let minX = try #require(xs.min())
        let maxX = try #require(xs.max())
        let minY = try #require(ys.min())
        let maxY = try #require(ys.max())
        return ((minX + maxX) / 2.0, (minY + maxY) / 2.0)
    }

    private static func cdpClick(
        _ cdp: CDPWebSocketClient,
        at point: (x: Double, y: Double),
        sessionId: String
    ) async throws {
        _ = try await cdp.send(
            "Input.dispatchMouseEvent",
            params: [
                "type": "mouseMoved",
                "x": .double(point.x),
                "y": .double(point.y),
            ],
            sessionId: sessionId
        )
        _ = try await cdp.send(
            "Input.dispatchMouseEvent",
            params: [
                "type": "mousePressed",
                "x": .double(point.x),
                "y": .double(point.y),
                "button": "left",
                "buttons": 1,
                "clickCount": 1,
            ],
            sessionId: sessionId
        )
        _ = try await cdp.send(
            "Input.dispatchMouseEvent",
            params: [
                "type": "mouseReleased",
                "x": .double(point.x),
                "y": .double(point.y),
                "button": "left",
                "buttons": 0,
                "clickCount": 1,
            ],
            sessionId: sessionId
        )
    }

    private static func assertValidPNG(base64: String) throws {
        let data = try #require(Data(base64Encoded: base64))
        let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        #expect(Array(data.prefix(8)) == magic)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width > 0)
        #expect(image.height > 0)
    }

    private static func bidiObjectMap(_ remoteValue: JSONValue?) -> [String: JSONValue] {
        guard let entries = remoteValue?["value"]?.arrayValue else { return [:] }
        var result: [String: JSONValue] = [:]
        for entry in entries {
            guard let pair = entry.arrayValue, pair.count == 2,
                let key = pair[0].stringValue
            else { continue }
            result[key] = pair[1]
        }
        return result
    }
}

// MARK: - Loopback HTTP Fixture Server

private actor LoopbackFixtureServer {
    struct FixtureResponse: Sendable {
        let status: Int
        let reason: String
        let contentType: String
        let body: Data

        static func html(_ markup: String, status: Int = 200, reason: String = "OK") -> FixtureResponse {
            FixtureResponse(
                status: status,
                reason: reason,
                contentType: "text/html; charset=utf-8",
                body: Data(markup.utf8)
            )
        }
    }

    private let routes: [String: FixtureResponse]
    private let queue = DispatchQueue(label: "browser.automation.tests.fixture")
    private var listener: NWListener?
    private var cookieHeadersByPath: [String: String] = [:]

    init(routes: [String: FixtureResponse]) {
        self.routes = routes
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: .any
        )
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task {
                await self.handleConnection(connection)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard
                        resumed.withLock({ done -> Bool in
                            guard !done else { return false }
                            done = true
                            return true
                        })
                    else { return }
                    if let port = listener.port?.rawValue {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(
                            throwing: AutomationServerError.listenerFailed("Fixture listener missing port")
                        )
                    }
                case .failed(let error):
                    guard
                        resumed.withLock({ done -> Bool in
                            guard !done else { return false }
                            done = true
                            return true
                        })
                    else { return }
                    continuation.resume(
                        throwing: AutomationServerError.listenerFailed(error.localizedDescription)
                    )
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    func lastCookieHeader(for path: String) -> String? {
        cookieHeadersByPath[path]
    }

    private func recordCookieHeader(_ value: String?, for path: String) {
        if let value {
            cookieHeadersByPath[path] = value
        }
    }

    private func handleConnection(_ connection: NWConnection) async {
        connection.start(queue: queue)
        var buffer = Data()
        var parsed: AutomationHTTPRequest?

        while parsed == nil {
            switch HTTPWireCodec.parseRequest(buffer) {
            case .complete(let request, _):
                parsed = request
            case .invalid:
                connection.cancel()
                return
            case .incomplete:
                let chunk: Data? = await withCheckedContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                        data,
                        _,
                        isComplete,
                        error in
                        if let data, !data.isEmpty {
                            continuation.resume(returning: data)
                        } else if isComplete || error != nil {
                            continuation.resume(returning: nil)
                        } else {
                            continuation.resume(returning: Data())
                        }
                    }
                }
                guard let chunk else {
                    connection.cancel()
                    return
                }
                buffer.append(chunk)
            }
        }

        guard let request = parsed else {
            connection.cancel()
            return
        }
        recordCookieHeader(request.header("Cookie"), for: request.path)

        let fixtureResponse =
            routes[request.path]
            ?? FixtureResponse(
                status: 404,
                reason: "Not Found",
                contentType: "text/plain; charset=utf-8",
                body: Data("Not Found".utf8)
            )
        let header =
            "HTTP/1.1 \(fixtureResponse.status) \(fixtureResponse.reason)\r\n"
            + "Content-Type: \(fixtureResponse.contentType)\r\n"
            + "Content-Length: \(fixtureResponse.body.count)\r\n"
            + "Connection: close\r\n"
            + "\r\n"
        var payload = Data(header.utf8)
        payload.append(fixtureResponse.body)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(
                content: payload,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in
                    continuation.resume()
                }
            )
        }
        connection.cancel()
    }
}

// MARK: - Protocol WebSocket Test Clients

private enum ProtocolClientError: Error, CustomStringConvertible {
    case remoteError(method: String, payload: String)
    case timedOut(String)
    case closed

    var description: String {
        switch self {
        case .remoteError(let method, let payload):
            return "Remote error for \(method): \(payload)"
        case .timedOut(let what):
            return "Timed out waiting for \(what)"
        case .closed:
            return "WebSocket connection closed"
        }
    }
}

private actor CDPWebSocketClient {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var nextID = 1
    private var pending: [Int: (method: String, cont: CheckedContinuation<JSONValue, Error>)] = [:]
    private var events: [JSONValue] = []
    private var eventWaiters: [EventWaiter] = []
    private var readerTask: Task<Void, Never>?
    private var closed = false

    private struct EventWaiter {
        let id: UUID
        let method: String
        let sessionId: String?
        let predicate: @Sendable (JSONValue) -> Bool
        let continuation: CheckedContinuation<JSONValue, Error>
    }

    private init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
    }

    static func connect(to url: URL) async throws -> CDPWebSocketClient {
        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: url)
        task.resume()
        let client = CDPWebSocketClient(session: session, task: task)
        await client.startReader()
        return client
    }

    nonisolated func close() {
        Task { await self.shutdown() }
    }

    private func shutdown() {
        guard !closed else { return }
        closed = true
        readerTask?.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        for entry in pending.values {
            entry.cont.resume(throwing: ProtocolClientError.closed)
        }
        pending.removeAll()
        for waiter in eventWaiters {
            waiter.continuation.resume(throwing: ProtocolClientError.closed)
        }
        eventWaiters.removeAll()
    }

    private func startReader() {
        readerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let message = try await self.task.receive()
                    if case .string(let text) = message, let json = try? JSONValue.decode(text) {
                        await self.handleIncoming(json)
                    }
                } catch {
                    await self.shutdown()
                    break
                }
            }
        }
    }

    private func handleIncoming(_ message: JSONValue) {
        if let id = message["id"]?.intValue {
            guard let entry = pending.removeValue(forKey: id) else { return }
            if let error = message["error"] {
                let encoded = (try? error.encodeString()) ?? "\(error)"
                entry.cont.resume(
                    throwing: ProtocolClientError.remoteError(method: entry.method, payload: encoded)
                )
            } else {
                entry.cont.resume(returning: message["result"] ?? .object([:]))
            }
            return
        }

        if let method = message["method"]?.stringValue {
            let sid = message["sessionId"]?.stringValue
            if let matchIndex = eventWaiters.firstIndex(where: { waiter in
                waiter.method == method
                    && (waiter.sessionId == nil || waiter.sessionId == sid)
                    && waiter.predicate(message)
            }) {
                let waiter = eventWaiters.remove(at: matchIndex)
                waiter.continuation.resume(returning: message)
            } else {
                events.append(message)
            }
        }
    }

    func send(
        _ method: String,
        params: [String: JSONValue] = [:],
        sessionId: String? = nil,
        timeout: Duration = .seconds(5)
    ) async throws -> JSONValue {
        guard !closed else { throw ProtocolClientError.closed }
        let id = nextID
        nextID += 1
        var payload: [String: JSONValue] = [
            "id": .int(id),
            "method": .string(method),
            "params": .object(params),
        ]
        if let sessionId {
            payload["sessionId"] = .string(sessionId)
        }
        let encoded = try JSONValue.object(payload).encodeString()

        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = (method, continuation)
            Task {
                do {
                    try await self.task.send(.string(encoded))
                } catch {
                    self.failPending(id: id, error: error)
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                self.failPending(id: id, error: ProtocolClientError.timedOut(method))
            }
        }
    }

    private func failPending(id: Int, error: Error) {
        if let entry = pending.removeValue(forKey: id) {
            entry.cont.resume(throwing: error)
        }
    }

    func waitForEvent(
        _ method: String,
        sessionId: String? = nil,
        timeout: Duration = .seconds(5),
        matching predicate: @escaping @Sendable (JSONValue) -> Bool = { _ in true }
    ) async throws -> JSONValue {
        if let idx = events.firstIndex(where: { event in
            event["method"]?.stringValue == method
                && (sessionId == nil || event["sessionId"]?.stringValue == sessionId)
                && predicate(event)
        }) {
            return events.remove(at: idx)
        }
        guard !closed else { throw ProtocolClientError.closed }
        let waiterID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            eventWaiters.append(
                EventWaiter(
                    id: waiterID,
                    method: method,
                    sessionId: sessionId,
                    predicate: predicate,
                    continuation: continuation
                )
            )
            Task {
                try? await Task.sleep(for: timeout)
                self.failEventWaiter(id: waiterID, description: method)
            }
        }
    }

    private func failEventWaiter(id: UUID, description: String) {
        if let idx = eventWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = eventWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: ProtocolClientError.timedOut("event \(description)"))
        }
    }
}

private actor BiDiWebSocketClient {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var nextID = 1
    private var pending: [Int: (method: String, cont: CheckedContinuation<JSONValue, Error>)] = [:]
    private var events: [JSONValue] = []
    private var eventWaiters: [EventWaiter] = []
    private var readerTask: Task<Void, Never>?
    private var closed = false

    private struct EventWaiter {
        let id: UUID
        let method: String
        let predicate: @Sendable (JSONValue) -> Bool
        let continuation: CheckedContinuation<JSONValue, Error>
    }

    private init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
    }

    static func connect(to url: URL) async throws -> BiDiWebSocketClient {
        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: url)
        task.resume()
        let client = BiDiWebSocketClient(session: session, task: task)
        await client.startReader()
        return client
    }

    nonisolated func close() {
        Task { await self.shutdown() }
    }

    private func shutdown() {
        guard !closed else { return }
        closed = true
        readerTask?.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        for entry in pending.values {
            entry.cont.resume(throwing: ProtocolClientError.closed)
        }
        pending.removeAll()
        for waiter in eventWaiters {
            waiter.continuation.resume(throwing: ProtocolClientError.closed)
        }
        eventWaiters.removeAll()
    }

    private func startReader() {
        readerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let message = try await self.task.receive()
                    if case .string(let text) = message, let json = try? JSONValue.decode(text) {
                        await self.handleIncoming(json)
                    }
                } catch {
                    await self.shutdown()
                    break
                }
            }
        }
    }

    private func handleIncoming(_ message: JSONValue) {
        let type = message["type"]?.stringValue
        if type == "event", let method = message["method"]?.stringValue {
            if let matchIndex = eventWaiters.firstIndex(where: { waiter in
                waiter.method == method && waiter.predicate(message)
            }) {
                let waiter = eventWaiters.remove(at: matchIndex)
                waiter.continuation.resume(returning: message)
            } else {
                events.append(message)
            }
            return
        }

        if let id = message["id"]?.intValue {
            guard let entry = pending.removeValue(forKey: id) else { return }
            if type == "error" {
                let encoded = (try? message.encodeString()) ?? "\(message)"
                entry.cont.resume(
                    throwing: ProtocolClientError.remoteError(method: entry.method, payload: encoded)
                )
            } else {
                entry.cont.resume(returning: message["result"] ?? .object([:]))
            }
        }
    }

    func send(
        _ method: String,
        params: [String: JSONValue] = [:],
        timeout: Duration = .seconds(5)
    ) async throws -> JSONValue {
        guard !closed else { throw ProtocolClientError.closed }
        let id = nextID
        nextID += 1
        let payload: JSONValue = .object([
            "id": .int(id),
            "method": .string(method),
            "params": .object(params),
        ])
        let encoded = try payload.encodeString()

        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = (method, continuation)
            Task {
                do {
                    try await self.task.send(.string(encoded))
                } catch {
                    self.failPending(id: id, error: error)
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                self.failPending(id: id, error: ProtocolClientError.timedOut(method))
            }
        }
    }

    private func failPending(id: Int, error: Error) {
        if let entry = pending.removeValue(forKey: id) {
            entry.cont.resume(throwing: error)
        }
    }

    func waitForEvent(
        _ method: String,
        timeout: Duration = .seconds(5),
        matching predicate: @escaping @Sendable (JSONValue) -> Bool = { _ in true }
    ) async throws -> JSONValue {
        if let idx = events.firstIndex(where: { event in
            event["method"]?.stringValue == method && predicate(event)
        }) {
            return events.remove(at: idx)
        }
        guard !closed else { throw ProtocolClientError.closed }
        let waiterID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            eventWaiters.append(
                EventWaiter(
                    id: waiterID,
                    method: method,
                    predicate: predicate,
                    continuation: continuation
                )
            )
            Task {
                try? await Task.sleep(for: timeout)
                self.failEventWaiter(id: waiterID, description: method)
            }
        }
    }

    private func failEventWaiter(id: UUID, description: String) {
        if let idx = eventWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = eventWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: ProtocolClientError.timedOut("event \(description)"))
        }
    }
}
