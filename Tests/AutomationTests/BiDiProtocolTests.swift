import Automation
import CoreGraphics
import Foundation
import Testing
import Web

private actor MockWebSocketClient: WebSocketClient {
    let id: UUID
    let path: String
    private(set) var sentTexts: [String] = []
    private(set) var closed = false

    init(id: UUID = UUID(), path: String = "/session") {
        self.id = id
        self.path = path
    }

    func send(text: String) async throws {
        sentTexts.append(text)
    }

    func close(code: UInt16, reason: String) async {
        closed = true
    }

    func sentMessages() -> [JSONValue] {
        sentTexts.compactMap { try? JSONValue.decode($0) }
    }

    func lastMessage() -> JSONValue? {
        guard let last = sentTexts.last else { return nil }
        return try? JSONValue.decode(last)
    }

    func clearMessages() {
        sentTexts.removeAll()
    }
}

private actor MockAutomationBackend: AutomationBackend {
    let browserName = "TestBrowser"
    let browserVersion = "1.2.3"
    let userAgent = "TestBrowser/1.2.3"

    private let eventStream: AsyncStream<AutomationEvent>
    private let eventContinuation: AsyncStream<AutomationEvent>.Continuation

    var targets: [AutomationTargetInfo] = [
        AutomationTargetInfo(
            id: "ctx-1",
            title: "Example",
            url: "https://example.org/",
            attached: true,
            browserContextId: "default"
        )
    ]
    var userContexts: [String] = ["default"]
    var framesByTarget: [String: AutomationFrameInfo] = [
        "ctx-1": AutomationFrameInfo(
            id: "ctx-1",
            parentId: nil,
            url: "https://example.org/",
            children: [
                AutomationFrameInfo(
                    id: "frame-child",
                    parentId: "ctx-1",
                    url: "https://example.org/embed"
                )
            ]
        )
    ]

    var browserClosed = false
    var closedTargets: [String] = []
    var activatedTargets: [String] = []
    var lastNavigate: (targetId: String, url: String, frameId: String?, waitUntil: AutomationWaitUntil)?
    var lastReload: (targetId: String, ignoreCache: Bool)?
    var lastTraverseDelta: (targetId: String, delta: Int)?
    var lastScreenshotOptions: AutomationScreenshotOptions?
    var lastViewport: (targetId: String, override: AutomationViewportOverride?)?
    var lastDialog: (targetId: String, accept: Bool, promptText: String?)?
    var lastLocator: AutomationNodeLocator?
    var lastMaxNodeCount: Int?
    var lastStartNodeIds: [Int]?
    var lastEvaluate: (expression: String, awaitPromise: Bool, returnByValue: Bool)?
    var nextEvalResult = AutomationEvalResult(
        result: AutomationRemoteObject(type: "string", value: .string("ok"))
    )
    var lastCallFunction:
        (
            functionDeclaration: String,
            objectId: String?,
            arguments: [AutomationCallArgument],
            awaitPromise: Bool,
            returnByValue: Bool
        )?
    var preloadScripts: [String: String] = [:]
    var removedPreloadScripts: [String] = []
    var releasedObjects: [(targetId: String, objectId: String)] = []
    var mouseEvents: [AutomationMouseEvent] = []
    var keyEvents: [AutomationKeyEvent] = []
    var insertedTexts: [String] = []
    var fileInputs: [(targetId: String, files: [String], objectId: String?)] = []
    var cookies: [AutomationCookie] = []
    var deletedCookies: [(name: String, domain: String?, path: String?)] = []
    var clearedCookies = false
    var cacheDisabledByTarget: [String: Bool] = [:]
    var offlineByTarget: [String: Bool] = [:]
    var geolocationByTarget: [String: AutomationGeolocation?] = [:]
    var permissions: [String] = []
    var emulatedMediaByTarget: [String: AutomationEmulatedMedia] = [:]
    var userAgentByTarget: [String: String] = [:]
    var responseBody: (body: Data, base64Encoded: Bool) = (Data("hello body".utf8), false)
    var boxModel = AutomationBoxModel.fromRect(CGRect(x: 100, y: 50, width: 80, height: 40))

    init() {
        var continuation: AsyncStream<AutomationEvent>.Continuation!
        eventStream = AsyncStream { cont in
            continuation = cont
        }
        eventContinuation = continuation
    }

    func events() async -> AsyncStream<AutomationEvent> {
        eventStream
    }

    func emit(_ event: AutomationEvent) {
        eventContinuation.yield(event)
    }

    func listTargets() async -> [AutomationTargetInfo] { targets }

    func createTarget(url: String, width: Int?, height: Int?, userContextId: String?) async throws
        -> AutomationTargetInfo
    {
        let info = AutomationTargetInfo(
            id: "ctx-\(targets.count + 1)",
            title: "",
            url: url,
            browserContextId: userContextId ?? "default"
        )
        targets.append(info)
        return info
    }

    func closeTarget(_ targetId: String) async throws {
        closedTargets.append(targetId)
        targets.removeAll { $0.id == targetId }
    }

    func activateTarget(_ targetId: String) async throws {
        activatedTargets.append(targetId)
    }

    func listUserContexts() async -> [String] { userContexts }

    func createUserContext() async throws -> String {
        let id = "user-\(userContexts.count)"
        userContexts.append(id)
        return id
    }

    func removeUserContext(_ id: String) async throws {
        userContexts.removeAll { $0 == id }
    }

    func closeBrowser() async {
        browserClosed = true
    }

    func navigate(
        targetId: String,
        url: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil
    ) async throws -> AutomationNavigateResult {
        lastNavigate = (targetId, url, frameId, waitUntil)
        return AutomationNavigateResult(frameId: frameId ?? targetId, loaderId: "nav-1", url: url)
    }

    func reload(targetId: String, ignoreCache: Bool) async throws {
        lastReload = (targetId, ignoreCache)
    }

    func stopLoading(targetId: String) async throws {}

    func navigationHistory(targetId: String) async throws -> AutomationNavigationHistory {
        AutomationNavigationHistory(currentIndex: 0, entries: [])
    }

    func navigateToHistoryEntry(targetId: String, entryId: Int) async throws {}

    func traverseHistory(targetId: String, delta: Int) async throws {
        lastTraverseDelta = (targetId, delta)
    }

    func frameTree(targetId: String) async throws -> AutomationFrameInfo {
        guard let tree = framesByTarget[targetId] else {
            return AutomationFrameInfo(id: targetId, url: "about:blank")
        }
        return tree
    }

    func layoutMetrics(targetId: String) async throws -> AutomationLayoutMetrics {
        AutomationLayoutMetrics(
            viewportWidth: 1024,
            viewportHeight: 768,
            contentWidth: 1024,
            contentHeight: 2000
        )
    }

    func captureScreenshot(targetId: String, options: AutomationScreenshotOptions) async throws -> Data {
        lastScreenshotOptions = options
        return Data([0x89, 0x50, 0x4E, 0x47])
    }

    func evaluate(
        targetId: String,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        lastEvaluate = (expression, awaitPromise, returnByValue)
        return nextEvalResult
    }

    func callFunctionOn(
        targetId: String,
        frameId: String?,
        functionDeclaration: String,
        objectId: String?,
        arguments: [AutomationCallArgument],
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        lastCallFunction = (functionDeclaration, objectId, arguments, awaitPromise, returnByValue)
        return nextEvalResult
    }

    func getProperties(targetId: String, objectId: String, ownProperties: Bool) async throws
        -> [AutomationPropertyDescriptor]
    {
        []
    }

    func releaseObject(targetId: String, objectId: String) async throws {
        releasedObjects.append((targetId, objectId))
    }

    func releaseObjectGroup(targetId: String, objectGroup: String) async throws {}

    func addPreloadScript(targetId: String?, source: String) async throws -> String {
        let id = "preload-\(preloadScripts.count + 1)"
        preloadScripts[id] = source
        return id
    }

    func removePreloadScript(identifier: String) async throws {
        removedPreloadScripts.append(identifier)
        preloadScripts.removeValue(forKey: identifier)
    }

    func getDocument(targetId: String, depth: Int, pierce: Bool) async throws -> AutomationDOMNode {
        AutomationDOMNode(
            nodeId: 1,
            backendNodeId: 1,
            nodeType: 9,
            nodeName: "#document",
            localName: "",
            nodeValue: "",
            childNodeCount: 0
        )
    }

    func describeNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        depth: Int,
        pierce: Bool
    ) async throws -> AutomationDOMNode {
        try await getDocument(targetId: targetId, depth: depth, pierce: pierce)
    }

    func querySelector(targetId: String, nodeId: Int, selector: String) async throws -> Int? { nil }
    func querySelectorAll(targetId: String, nodeId: Int, selector: String) async throws -> [Int] { [] }

    func locateNodes(
        targetId: String,
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) async throws -> [AutomationRemoteObject] {
        lastLocator = locator
        lastMaxNodeCount = maxNodeCount
        lastStartNodeIds = startNodeIds
        return [
            AutomationRemoteObject(
                type: "object",
                subtype: "node",
                description: "BUTTON",
                objectId: "node-42"
            )
        ]
    }

    func getOuterHTML(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> String
    { "" }
    func setOuterHTML(targetId: String, nodeId: Int, outerHTML: String) async throws {}
    func getAttributes(targetId: String, nodeId: Int) async throws -> [String] { [] }
    func setAttributeValue(targetId: String, nodeId: Int, name: String, value: String) async throws {}
    func removeAttribute(targetId: String, nodeId: Int, name: String) async throws {}

    func getBoxModel(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> AutomationBoxModel
    {
        boxModel
    }

    func getContentQuads(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> [[Double]]
    { [boxModel.content] }

    func resolveNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectGroup: String?) async throws
        -> AutomationRemoteObject
    {
        AutomationRemoteObject(type: "object", subtype: "node", objectId: "node-42")
    }

    func requestNode(targetId: String, objectId: String) async throws -> Int { 42 }
    func focusNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws {}
    func scrollIntoViewIfNeeded(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?)
        async throws
    {}

    func setFileInputFiles(
        targetId: String,
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        fileInputs.append((targetId, files, objectId))
    }

    func nodeForLocation(targetId: String, x: Int, y: Int) async throws -> (
        backendNodeId: Int, frameId: String, nodeId: Int?
    )? { nil }

    func getFullAXTree(targetId: String, depth: Int?, frameId: String?) async throws -> [AutomationAXNode] {
        []
    }
    func getPartialAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) async throws -> [AutomationAXNode] { [] }
    func queryAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) async throws -> [AutomationAXNode] { [] }

    func dispatchMouseEvent(targetId: String, event: AutomationMouseEvent) async throws {
        mouseEvents.append(event)
    }

    func dispatchKeyEvent(targetId: String, event: AutomationKeyEvent) async throws {
        keyEvents.append(event)
    }

    func insertText(targetId: String, text: String) async throws {
        insertedTexts.append(text)
    }

    func setViewport(targetId: String, override: AutomationViewportOverride?) async throws {
        lastViewport = (targetId, override)
    }

    func setEmulatedMedia(targetId: String, media: AutomationEmulatedMedia) async throws {
        emulatedMediaByTarget[targetId] = media
    }

    func setUserAgent(targetId: String, userAgent: String, acceptLanguage: String?, platform: String?)
        async throws
    {
        userAgentByTarget[targetId] = userAgent
    }

    func setGeolocation(targetId: String, geolocation: AutomationGeolocation?) async throws {
        geolocationByTarget[targetId] = geolocation
    }

    func setPermission(_ permission: AutomationPermission, to state: ScriptPermissionState) async throws {
        let name = permission.name + (permission.sysex ? "+sysex" : "")
        let scope = (permission.origin ?? "*") + (permission.embeddedOrigin.map { "/" + $0 } ?? "")
        permissions.append("\(name)=\(state.rawValue)@\(scope)")
    }

    func resetPermissions() async throws { permissions.append("reset") }

    func setAdBlockingEnabled(_ isEnabled: Bool) async throws {}

    var downloadBehaviors: [ChosenDownloadBehavior] = []

    func setDownloadBehavior(_ behavior: AutomationDownloadBehavior?, userContextId: String?) async throws {
        downloadBehaviors.append(ChosenDownloadBehavior(behavior: behavior, context: userContextId))
    }

    func cancelDownload(_ id: String) async throws {}

    func setOffline(targetId: String, offline: Bool) async throws {
        offlineByTarget[targetId] = offline
    }

    func setCacheDisabled(targetId: String, disabled: Bool) async throws {
        cacheDisabledByTarget[targetId] = disabled
    }

    func setExtraHTTPHeaders(targetId: String, headers: [String: String]) async throws {}
    func setBlockedURLs(targetId: String, patterns: [String]) async throws {}

    func getCookies(targetId: String?, urls: [String]?) async throws -> [AutomationCookie] {
        cookies
    }

    func setCookie(targetId: String?, cookie: AutomationCookie, url: String?) async throws {
        cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
        cookies.append(cookie)
    }

    func deleteCookies(targetId: String?, name: String, url: String?, domain: String?, path: String?)
        async throws
    {
        deletedCookies.append((name, domain, path))
        cookies.removeAll { cookie in
            cookie.name == name && (domain == nil || cookie.domain == domain)
                && (path == nil || cookie.path == path)
        }
    }

    func clearCookies(targetId: String?) async throws {
        clearedCookies = true
        cookies.removeAll()
    }

    func getResponseBody(targetId: String, requestId: String) async throws -> (
        body: Data, base64Encoded: Bool
    ) {
        responseBody
    }

    func handleDialog(targetId: String, accept: Bool, promptText: String?) async throws {
        lastDialog = (targetId, accept, promptText)
    }

    func setNextEvalResult(_ result: AutomationEvalResult) {
        nextEvalResult = result
    }

    func setResponseBody(_ data: Data, base64Encoded: Bool) {
        responseBody = (data, base64Encoded)
    }
}

private func sendCommand(
    _ router: BiDiRouter,
    client: MockWebSocketClient,
    id: Int,
    method: String,
    params: JSONValue = [:]
) async throws -> JSONValue {
    let message: JSONValue = [
        "id": .int(id),
        "method": .string(method),
        "params": params,
    ]
    await router.client(client, didReceiveText: try message.encodeString())
    return try #require(await client.lastMessage())
}

@Suite("WebDriver BiDi protocol router")
struct BiDiProtocolTests {
    @Test func pathAcceptanceAndSessionLifecycle() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend, webSocketURL: "ws://127.0.0.1:9222/session")
        let client = MockWebSocketClient()

        #expect(router.accepts(webSocketPath: "/session"))
        #expect(router.accepts(webSocketPath: "/session/"))
        #expect(router.accepts(webSocketPath: "/session/abc?token=1"))
        #expect(!router.accepts(webSocketPath: "/devtools/browser"))
        #expect(!router.accepts(webSocketPath: "/json/version"))

        await router.clientConnected(client)

        let status = try await sendCommand(router, client: client, id: 1, method: "session.status")
        #expect(status["type"]?.stringValue == "success")
        #expect(status["result"]?["ready"]?.boolValue == true)
        #expect(status["result"]?["message"]?.stringValue == "")

        let created = try await sendCommand(router, client: client, id: 2, method: "session.new")
        #expect(created["type"]?.stringValue == "success")
        #expect(created["result"]?["sessionId"]?.stringValue?.isEmpty == false)
        let caps = created["result"]?["capabilities"]
        #expect(caps?["browserName"]?.stringValue == "TestBrowser")
        #expect(caps?["platformName"]?.stringValue == "mac")
        #expect(caps?["setWindowRect"]?.boolValue == true)
        #expect(caps?["webSocketUrl"]?.stringValue == "ws://127.0.0.1:9222/session")

        let unknown = try await sendCommand(router, client: client, id: 3, method: "nope.command")
        #expect(unknown["type"]?.stringValue == "error")
        #expect(unknown["error"]?.stringValue == "unknown command")

        _ = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "permissions.setPermission",
            params: [
                "descriptor": ["name": "geolocation"], "state": "granted", "origin": "https://example.test",
            ]
        )
        let ended = try await sendCommand(router, client: client, id: 4, method: "session.end")
        #expect(await backend.permissions.last == "reset", "A session's permission answers end with it.")
        #expect(ended["type"]?.stringValue == "success")
        #expect(ended["result"] == [:])
    }

    @Test func browserUserContextsAndClose() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient()
        await router.clientConnected(client)

        let created = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "browser.createUserContext"
        )
        let ucId = try #require(created["result"]?["userContext"]?.stringValue)

        let list = try await sendCommand(router, client: client, id: 2, method: "browser.getUserContexts")
        let ids = list["result"]?["userContexts"]?.arrayValue?.compactMap { $0["userContext"]?.stringValue }
        #expect(ids == ["default", ucId])

        _ = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "browser.removeUserContext",
            params: ["userContext": .string(ucId)]
        )
        #expect(await backend.userContexts == ["default"])

        _ = try await sendCommand(router, client: client, id: 4, method: "browser.close")
        #expect(await backend.browserClosed)
    }

    @Test func browsingContextOperations() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient()
        await router.clientConnected(client)

        let fullTree = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "browsingContext.getTree"
        )
        let rootNode = fullTree["result"]?["contexts"]?[0]
        #expect(rootNode?["context"]?.stringValue == "ctx-1")
        #expect(rootNode?["children"]?[0]?["context"]?.stringValue == "frame-child")

        let shallowTree = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "browsingContext.getTree",
            params: ["maxDepth": 0]
        )
        #expect(shallowTree["result"]?["contexts"]?[0]?["children"]?.isNull == true)

        let created = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "browsingContext.create",
            params: ["type": "tab", "userContext": "default"]
        )
        #expect(created["result"]?["context"]?.stringValue == "ctx-2")

        let nav = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "browsingContext.navigate",
            params: ["context": "ctx-1", "url": "https://example.org/next", "wait": "complete"]
        )
        #expect(nav["result"]?["navigation"]?.stringValue == "nav-1")
        #expect(nav["result"]?["url"]?.stringValue == "https://example.org/next")
        #expect(await backend.lastNavigate?.waitUntil == .complete)

        let elementShot = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "browsingContext.captureScreenshot",
            params: [
                "context": "ctx-1",
                "origin": "document",
                "format": ["type": "image/jpeg", "quality": 0.8],
                "clip": ["type": "element", "element": ["sharedId": "node-42"]],
            ]
        )
        #expect(
            elementShot["result"]?["data"]?.stringValue
                == Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
        )
        let shotOpts = await backend.lastScreenshotOptions
        #expect(shotOpts?.format == .jpeg)
        #expect(shotOpts?.quality == 80)
        #expect(shotOpts?.fullPage == true)
        #expect(shotOpts?.clip == CGRect(x: 100, y: 50, width: 80, height: 40))

        _ = try await sendCommand(
            router,
            client: client,
            id: 6,
            method: "browsingContext.setViewport",
            params: ["context": "ctx-1", "viewport": ["width": 800, "height": 600], "devicePixelRatio": 2]
        )
        #expect(
            await backend.lastViewport?.override
                == AutomationViewportOverride(width: 800, height: 600, deviceScaleFactor: 2)
        )

        _ = try await sendCommand(
            router,
            client: client,
            id: 7,
            method: "browsingContext.setViewport",
            params: ["context": "ctx-1", "viewport": nil]
        )
        #expect(await backend.lastViewport?.override == nil)

        let located = try await sendCommand(
            router,
            client: client,
            id: 8,
            method: "browsingContext.locateNodes",
            params: [
                "context": "ctx-1",
                "locator": ["type": "css", "value": "button.primary"],
                "maxNodeCount": 5,
            ]
        )
        #expect(located["result"]?["nodes"]?[0]?["type"]?.stringValue == "node")
        #expect(located["result"]?["nodes"]?[0]?["sharedId"]?.stringValue == "node-42")
        #expect(await backend.lastLocator == .css("button.primary"))
        #expect(await backend.lastMaxNodeCount == 5)

        _ = try await sendCommand(
            router,
            client: client,
            id: 9,
            method: "browsingContext.handleUserPrompt",
            params: ["context": "ctx-1", "accept": true, "userText": "answer"]
        )
        #expect(await backend.lastDialog?.accept == true)
        #expect(await backend.lastDialog?.promptText == "answer")
    }

    @Test func scriptEvaluateCallFunctionPreloadAndSerialization() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient()
        await router.clientConnected(client)

        await backend.setNextEvalResult(
            AutomationEvalResult(
                result: AutomationRemoteObject(
                    type: "object",
                    value: .object(["answer": .int(42), "label": .string("ok")]),
                    objectId: "obj-1"
                )
            )
        )
        let evalResp = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "script.evaluate",
            params: [
                "expression": "({ answer: 42, label: 'ok' })",
                "target": ["context": "ctx-1"],
                "awaitPromise": true,
                "resultOwnership": "root",
            ]
        )
        #expect(evalResp["result"]?["type"]?.stringValue == "success")
        #expect(evalResp["result"]?["result"]?["type"]?.stringValue == "object")
        #expect(evalResp["result"]?["result"]?["handle"]?.stringValue == "obj-1")

        let callResp = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "script.callFunction",
            params: [
                "functionDeclaration": "(a, b, el) => [a, b, el]",
                "target": ["context": "ctx-1"],
                "this": ["handle": "this-obj"],
                "arguments": [
                    ["type": "number", "value": 7],
                    ["type": "object", "value": [["key", ["type": "string", "value": "val"]]]],
                    ["sharedId": "node-42"],
                ],
                "awaitPromise": false,
            ]
        )
        #expect(callResp["result"]?["type"]?.stringValue == "success")
        let recordedCall = try #require(await backend.lastCallFunction)
        #expect(recordedCall.objectId == "this-obj")
        #expect(recordedCall.arguments.count == 3)
        #expect(recordedCall.arguments[0] == AutomationCallArgument(value: .int(7)))
        #expect(recordedCall.arguments[1] == AutomationCallArgument(value: .object(["key": .string("val")])))
        #expect(recordedCall.arguments[2] == AutomationCallArgument(objectId: "node-42"))

        let preloadResp = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "script.addPreloadScript",
            params: [
                "functionDeclaration": "(name, count) => { window[name] = count; }",
                "arguments": [
                    ["type": "string", "value": "flag"],
                    ["type": "number", "value": 3],
                ],
                "contexts": ["ctx-1"],
            ]
        )
        let scriptId = try #require(preloadResp["result"]?["script"]?.stringValue)
        let storedSource = await backend.preloadScripts[scriptId]
        #expect(storedSource == "((name, count) => { window[name] = count; })(\"flag\", 3);")

        _ = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "script.removePreloadScript",
            params: ["script": .string(scriptId)]
        )
        #expect(await backend.removedPreloadScripts == [scriptId])

        _ = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "script.disown",
            params: ["handles": ["obj-1"], "target": ["context": "ctx-1"]]
        )
        let released = await backend.releasedObjects
        #expect(released.count == 1)
        #expect(released[0].objectId == "obj-1")

        let realms = try await sendCommand(router, client: client, id: 6, method: "script.getRealms")
        #expect(realms["result"]?["realms"]?[0]?["realm"]?.stringValue == "ctx-1")
        #expect(realms["result"]?["realms"]?[0]?["origin"]?.stringValue == "https://example.org")

        // Check special number serialization round-trip
        let nanVal = BiDiSerializer.serializeRemoteObject(
            AutomationRemoteObject(type: "number", unserializableValue: "NaN")
        )
        #expect(nanVal == ["type": "number", "value": "NaN"])
        let negZero = BiDiSerializer.serializeRemoteObject(
            AutomationRemoteObject(type: "number", value: .double(-0.0))
        )
        #expect(negZero == ["type": "number", "value": "-0"])
    }

    @Test func inputPointerKeyWheelAndSetFiles() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient()
        await router.clientConnected(client)

        let resp = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "input.performActions",
            params: [
                "context": "ctx-1",
                "actions": [
                    [
                        "type": "pointer",
                        "id": "mouse",
                        "actions": [
                            [
                                "type": "pointerMove",
                                "x": 0,
                                "y": 0,
                                "origin": ["type": "element", "element": ["sharedId": "node-42"]],
                            ],
                            ["type": "pointerDown", "button": 0],
                            ["type": "pointerUp", "button": 0],
                        ],
                    ],
                    [
                        "type": "key",
                        "id": "keyboard",
                        "actions": [
                            ["type": "keyDown", "value": "\u{E008}"],
                            ["type": "keyDown", "value": "A"],
                            ["type": "keyUp", "value": "A"],
                            ["type": "keyUp", "value": "\u{E008}"],
                            ["type": "keyDown", "value": "\u{E007}"],
                            ["type": "keyUp", "value": "\u{E007}"],
                        ],
                    ],
                    [
                        "type": "wheel",
                        "id": "wheel",
                        "actions": [
                            ["type": "scroll", "x": 20, "y": 30, "deltaX": 0, "deltaY": 120]
                        ],
                    ],
                ],
            ]
        )
        #expect(resp["type"]?.stringValue == "success")

        let mouseEvents = await backend.mouseEvents
        #expect(mouseEvents.count == 4)
        #expect(mouseEvents[0].kind == .moved)
        #expect(mouseEvents[0].x == 140 && mouseEvents[0].y == 70)
        #expect(mouseEvents[1].kind == .pressed && mouseEvents[1].button == "left")
        #expect(mouseEvents[2].kind == .released && mouseEvents[2].button == "left")
        #expect(mouseEvents[3].kind == .wheel && mouseEvents[3].deltaY == 120)

        let keyEvents = await backend.keyEvents
        #expect(keyEvents.count == 6)
        #expect(keyEvents[0].key == "Shift" && keyEvents[0].modifiers.contains(.shift))
        #expect(keyEvents[1].key == "A" && keyEvents[1].modifiers.contains(.shift))
        #expect(keyEvents[4].key == "Enter" && keyEvents[4].windowsVirtualKeyCode == 13)
        #expect(await backend.insertedTexts == ["A"])

        _ = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "input.setFiles",
            params: [
                "context": "ctx-1",
                "element": ["sharedId": "node-42"],
                "files": ["/tmp/sample.txt"],
            ]
        )
        let files = await backend.fileInputs
        #expect(files.count == 1)
        #expect(files[0].objectId == "node-42")
        #expect(files[0].files == ["/tmp/sample.txt"])
    }

    @Test func storageNetworkAndEmulation() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient()
        await router.clientConnected(client)

        // Storage cookies
        _ = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "storage.setCookie",
            params: [
                "cookie": [
                    "name": "token",
                    "value": ["type": "base64", "value": .string(Data("abc".utf8).base64EncodedString())],
                    "domain": "example.org",
                    "path": "/",
                    "httpOnly": true,
                    "secure": true,
                    "sameSite": "lax",
                ]
            ]
        )
        let gotCookies = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "storage.getCookies",
            params: ["filter": ["name": "token"]]
        )
        #expect(gotCookies["result"]?["cookies"]?.arrayValue?.count == 1)
        #expect(gotCookies["result"]?["cookies"]?[0]?["value"]?["value"]?.stringValue == "abc")

        _ = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "storage.deleteCookies",
            params: ["filter": ["name": "token", "domain": "example.org"]]
        )
        #expect(await backend.cookies.isEmpty)

        // Network
        _ = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "network.setCacheBehavior",
            params: ["cacheBehavior": "bypass", "contexts": ["ctx-1"]]
        )
        #expect(await backend.cacheDisabledByTarget["ctx-1"] == true)

        let collectorResp = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "network.addDataCollector",
            params: ["dataTypes": ["response"], "maxEncodedDataSize": 65536]
        )
        let collectorId = try #require(collectorResp["result"]?["collector"]?.stringValue)

        let dataResp = try await sendCommand(
            router,
            client: client,
            id: 6,
            method: "network.getData",
            params: ["dataType": "response", "request": "req-1", "collector": .string(collectorId)]
        )
        #expect(dataResp["result"]?["bytes"]?["type"]?.stringValue == "string")
        #expect(dataResp["result"]?["bytes"]?["value"]?.stringValue == "hello body")

        _ = try await sendCommand(
            router,
            client: client,
            id: 7,
            method: "network.removeDataCollector",
            params: ["collector": .string(collectorId)]
        )

        // Emulation
        _ = try await sendCommand(
            router,
            client: client,
            id: 8,
            method: "emulation.setGeolocationOverride",
            params: ["coordinates": ["latitude": 59.9, "longitude": 10.7, "accuracy": 5]]
        )
        #expect(
            await backend.geolocationByTarget["ctx-1"]
                == AutomationGeolocation(latitude: 59.9, longitude: 10.7, accuracy: 5)
        )

        _ = try await sendCommand(
            router,
            client: client,
            id: 80,
            method: "permissions.setPermission",
            params: [
                "descriptor": ["name": "geolocation"], "state": "granted", "origin": "https://example.test",
            ]
        )
        _ = try await sendCommand(
            router,
            client: client,
            id: 81,
            method: "permissions.setPermission",
            params: [
                "descriptor": ["name": "midi", "sysex": true], "state": "granted",
                "origin": "https://example.test", "embeddedOrigin": "https://frame.test",
            ]
        )
        #expect(
            await backend.permissions == [
                "geolocation=granted@https://example.test",
                "midi+sysex=granted@https://example.test/https://frame.test",
            ]
        )

        _ = try await sendCommand(
            router,
            client: client,
            id: 9,
            method: "emulation.setColorSchemeOverride",
            params: ["colorScheme": "dark"]
        )
        _ = try await sendCommand(
            router,
            client: client,
            id: 10,
            method: "emulation.setReducedMotionOverride",
            params: ["reducedMotion": "reduce"]
        )
        let media = await backend.emulatedMediaByTarget["ctx-1"]
        #expect(media?.features["prefers-color-scheme"] == "dark")
        #expect(media?.features["prefers-reduced-motion"] == "reduce")

        _ = try await sendCommand(
            router,
            client: client,
            id: 11,
            method: "emulation.setNetworkConditions",
            params: ["networkConditions": ["type": "offline"]]
        )
        #expect(await backend.offlineByTarget["ctx-1"] == true)

        _ = try await sendCommand(
            router,
            client: client,
            id: 12,
            method: "emulation.setUserAgentOverride",
            params: ["userAgent": "CustomAgent/1.0"]
        )
        #expect(await backend.userAgentByTarget["ctx-1"] == "CustomAgent/1.0")
    }

    /// Two clients emulate different features of one page.
    @Test(arguments: [0, 1])
    func mediaEndWithTheClientThatChoseThem(leaving: Int) async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let clients = (0..<2).map { _ in MockWebSocketClient(path: "/session") }
        let choices: [(String, [String: JSONValue])] = [
            ("emulation.setColorSchemeOverride", ["colorScheme": "dark"]),
            ("emulation.setReducedMotionOverride", ["reducedMotion": "reduce"]),
        ]
        for (client, (method, params)) in zip(clients, choices) {
            await router.clientConnected(client)
            _ = try await sendCommand(router, client: client, id: 1, method: "session.new")
            let reply = try await sendCommand(
                router,
                client: client,
                id: 2,
                method: method,
                params: .object(params)
            )
            #expect(reply["type"]?.stringValue == "success")
        }
        await router.clientDisconnected(clients[leaving].id)
        let rest = [["prefers-reduced-motion": "reduce"], ["prefers-color-scheme": "dark"]][leaving]
        #expect(await backend.emulatedMediaByTarget["ctx-1"]?.features == rest)
        await router.clientDisconnected(clients[1 - leaving].id)
        #expect(await backend.emulatedMediaByTarget["ctx-1"] == AutomationEmulatedMedia())
    }

    @Test func downloadBehaviorIsCheckedAndEndsWithTheClientThatChoseIt() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient(path: "/session")
        await router.clientConnected(client)
        let allowed: JSONValue = ["type": "allowed", "destinationFolder": "/files"]
        func set(_ id: Int, _ params: [String: JSONValue]) async throws -> JSONValue {
            try await sendCommand(
                router,
                client: client,
                id: id,
                method: "browser.setDownloadBehavior",
                params: .object(params)
            )
        }
        let accepted: [[String: JSONValue]] = [
            ["downloadBehavior": ["type": "denied"]],
            ["downloadBehavior": allowed, "userContexts": ["default"]],
            ["downloadBehavior": .null],
        ]
        for (id, params) in accepted.enumerated() {
            #expect(try await set(id, params)["result"] == [:])
        }
        let chosen = [
            ChosenDownloadBehavior(behavior: .deny, context: nil),
            ChosenDownloadBehavior(behavior: .allow(folder: "/files", namedByID: false), context: "default"),
            ChosenDownloadBehavior(behavior: nil, context: nil),
        ]
        #expect(await backend.downloadBehaviors == chosen)

        let refused: [([String: JSONValue], String)] = [
            ([:], "invalid argument"),
            (["downloadBehavior": ["type": "sometimes"]], "invalid argument"),
            (["downloadBehavior": ["type": "allowed"]], "invalid argument"),
            (["downloadBehavior": allowed, "userContexts": []], "invalid argument"),
            (["downloadBehavior": allowed, "userContexts": ["default", "missing"]], "no such user context"),
        ]
        for (index, (params, error)) in refused.enumerated() {
            #expect(try await set(10 + index, params)["error"]?.stringValue == error)
        }
        #expect(await backend.downloadBehaviors == chosen)

        await router.clientDisconnected(client.id)
        #expect(
            await backend.downloadBehaviors
                == chosen + [ChosenDownloadBehavior(behavior: nil, context: "default")]
        )
    }

    @Test func aDownloadIsAnnouncedAndEndsOnce() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient(path: "/session")
        await router.clientConnected(client)
        _ = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "session.subscribe",
            params: ["events": ["browsingContext.downloadWillBegin", "browsingContext.downloadEnd"]]
        )
        await client.clearMessages()
        for id in ["a", "b"] {
            await backend.emit(
                .downloadStarted(
                    targetId: "ctx-1",
                    frameId: id == "a" ? "ctx-1" : "frame-1",
                    navigationId: id == "a" ? "nav-a" : nil,
                    id: id,
                    url: "https://example.org/f",
                    filename: "f.bin"
                )
            )
        }
        await backend.emit(.downloadChanged(AutomationDownload(id: "a", received: 1, total: 4)))
        await backend.emit(
            .downloadChanged(
                AutomationDownload(id: "a", received: 4, total: 4, state: .completed, path: "/files/f.bin")
            )
        )
        await backend.emit(.downloadChanged(AutomationDownload(id: "b", state: .canceled)))
        for _ in 0..<50 where await client.sentMessages().count < 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let events = await client.sentMessages()
        try #require(events.count == 4)
        #expect(events.allSatisfy { $0["params"]?["timestamp"]?.intValue != nil })
        func described(_ event: JSONValue) -> JSONValue {
            guard case .object(var params)? = event["params"] else { return .null }
            params["timestamp"] = nil
            return .array([event["method"] ?? .null, .object(params)])
        }
        let first: [String: JSONValue] = [
            "download": "a", "context": "ctx-1", "navigation": "nav-a", "url": "https://example.org/f",
        ]
        let second: [String: JSONValue] = [
            "download": "b", "context": "frame-1", "navigation": .null, "url": "https://example.org/f",
        ]
        func event(_ name: String, _ info: [String: JSONValue], _ more: [String: JSONValue]) -> JSONValue {
            .array([.string("browsingContext." + name), .object(info.merging(more) { $1 })])
        }
        #expect(
            events.map(described) == [
                event("downloadWillBegin", first, ["suggestedFilename": "f.bin"]),
                event("downloadWillBegin", second, ["suggestedFilename": "f.bin"]),
                event("downloadEnd", first, ["status": "complete", "filepath": "/files/f.bin"]),
                event("downloadEnd", second, ["status": "canceled"]),
            ]
        )
    }

    @Test func eventSubscriptionsFilteringAndFanout() async throws {
        let backend = MockAutomationBackend()
        let router = BiDiRouter(backend: backend)
        let client = MockWebSocketClient()
        await router.clientConnected(client)

        // Subscribe to whole browsingContext module for ctx-1 only, plus log.entryAdded globally, plus network module.
        let sub1 = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "session.subscribe",
            params: ["events": ["browsingContext"], "contexts": ["ctx-1"]]
        )
        let subId1 = try #require(sub1["result"]?["subscription"]?.stringValue)

        _ = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "session.subscribe",
            params: ["events": ["log.entryAdded", "network", "script.realmCreated"]]
        )
        await client.clearMessages()

        // Should match ctx-1
        await backend.emit(
            .navigationStarted(
                targetId: "ctx-1",
                frameId: "ctx-1",
                url: "https://example.org/a",
                navigationId: "nav-a"
            )
        )
        // Should be filtered out (ctx-2 not in sub1.contexts)
        await backend.emit(
            .loadEventFired(targetId: "ctx-2", frameId: "ctx-2", url: "https://example.org/b", timestamp: 100)
        )
        // Should match ctx-1
        await backend.emit(
            .loadEventFired(targetId: "ctx-1", frameId: "ctx-1", url: "https://example.org/a", timestamp: 101)
        )
        await backend.emit(
            .consoleMessage(
                targetId: "ctx-1",
                message: AutomationConsoleMessage(level: "warning", text: "heads up", timestamp: 102)
            )
        )
        let record = AutomationNetworkRecord(
            requestId: "r-1",
            frameId: "ctx-1",
            url: "https://example.org/data",
            method: "GET",
            timestamp: 103,
            status: 200,
            statusText: "OK",
            encodedDataLength: 12
        )
        await backend.emit(.networkRequestWillBeSent(targetId: "ctx-1", record: record))
        await backend.emit(.networkResponseReceived(targetId: "ctx-1", record: record))
        await backend.emit(
            .networkLoadingFinished(
                targetId: "ctx-1",
                requestId: "r-1",
                timestamp: 104,
                encodedDataLength: 12
            )
        )
        await backend.emit(
            .networkLoadingFailed(
                targetId: "ctx-1",
                requestId: "r-2",
                timestamp: 105,
                errorText: "net::ERR_FAILED"
            )
        )
        await backend.emit(
            .executionContextCreated(
                targetId: "ctx-1",
                contextId: 1,
                frameId: "ctx-1",
                origin: "https://example.org",
                name: ""
            )
        )

        // Wait briefly for the async event pump task to flush all events.
        for _ in 0..<50 {
            if await client.sentMessages().count >= 8 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let events = await client.sentMessages()
        let methods = events.compactMap { $0["method"]?.stringValue }
        #expect(
            methods == [
                "browsingContext.navigationStarted",
                "browsingContext.load",
                "log.entryAdded",
                "network.beforeRequestSent",
                "network.responseStarted",
                "network.responseCompleted",
                "network.fetchError",
                "script.realmCreated",
            ]
        )
        #expect(events[2]["params"]?["level"]?.stringValue == "warn")
        #expect(events[2]["params"]?["text"]?.stringValue == "heads up")
        #expect(events[1]["params"]?["navigation"]?.stringValue == "nav-a")

        // Unsubscribe by subscription ID and verify browsingContext events stop arriving.
        _ = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "session.unsubscribe",
            params: ["subscriptions": [.string(subId1)]]
        )
        await client.clearMessages()
        await backend.emit(
            .loadEventFired(targetId: "ctx-1", frameId: "ctx-1", url: "https://example.org/c", timestamp: 200)
        )
        await backend.emit(
            .consoleMessage(
                targetId: "ctx-1",
                message: AutomationConsoleMessage(level: "info", text: "still here", timestamp: 201)
            )
        )
        for _ in 0..<50 {
            if await client.sentMessages().count >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let afterUnsub = await client.sentMessages()
        #expect(afterUnsub.count == 1)
        #expect(afterUnsub[0]["method"]?.stringValue == "log.entryAdded")
    }
}
