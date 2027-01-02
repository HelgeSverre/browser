import CoreGraphics
import Foundation
import Testing
import Web

@testable import Automation

// MARK: - Test Doubles

private actor MockWebSocketClient: WebSocketClient {
    nonisolated let id: UUID
    nonisolated let path: String
    private var sentMessages: [JSONValue] = []
    private var waiters:
        [(
            id: UUID, predicate: @Sendable (JSONValue) -> Bool,
            continuation: CheckedContinuation<JSONValue, Never>
        )] = []
    private var closedCode: UInt16?

    init(path: String, id: UUID = UUID()) {
        self.id = id
        self.path = path
    }

    func send(text: String) async throws {
        let value = try JSONValue.decode(text)
        sentMessages.append(value)
        var remaining:
            [(
                id: UUID, predicate: @Sendable (JSONValue) -> Bool,
                continuation: CheckedContinuation<JSONValue, Never>
            )] = []
        for waiter in waiters {
            if waiter.predicate(value) {
                waiter.continuation.resume(returning: value)
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    func close(code: UInt16, reason: String) async {
        closedCode = code
    }

    func messages() -> [JSONValue] {
        sentMessages
    }

    func clearMessages() {
        sentMessages.removeAll()
    }

    func response(forId id: Int) -> JSONValue? {
        sentMessages.first { $0["id"]?.intValue == id }
    }

    func events(named method: String) -> [JSONValue] {
        sentMessages.filter { $0["method"]?.stringValue == method }
    }

    func waitForMessage(
        matching predicate: @escaping @Sendable (JSONValue) -> Bool
    ) async -> JSONValue {
        if let existing = sentMessages.first(where: predicate) {
            return existing
        }
        return await withCheckedContinuation { continuation in
            waiters.append((UUID(), predicate, continuation))
        }
    }
}

private actor MockAutomationBackend: AutomationBackend {
    nonisolated var browserName: String { "TestBrowser" }
    nonisolated var browserVersion: String { "1.2.3" }
    nonisolated var userAgent: String { "TestBrowser/1.2.3" }

    private var eventContinuations: [UUID: AsyncStream<AutomationEvent>.Continuation] = [:]

    var targets: [AutomationTargetInfo]
    var userContexts: [String] = ["default"]
    var nextTargetCounter = 1
    var nextContextCounter = 1
    var nextPreloadCounter = 1

    var navigatedTargets: [(targetId: String, url: String, frameId: String?)] = []
    var lastScreenshotOptions: AutomationScreenshotOptions?
    var lastViewport: (targetId: String, override: AutomationViewportOverride?)?
    var lastEmulatedMedia: (targetId: String, media: AutomationEmulatedMedia)?
    var lastUserAgent: (targetId: String, userAgent: String, acceptLanguage: String?, platform: String?)?
    var lastTouchEnabled: Bool?
    var lastGeolocation: AutomationGeolocation?
    var permissions: [String] = []
    var adBlocking: [Bool] = []
    var downloadBehaviors: [ChosenDownloadBehavior] = []
    var cancelledDownloads: [String] = []
    var navigationBecomesDownload = false
    var lastMouseEvent: (targetId: String, event: AutomationMouseEvent)?
    var lastKeyEvent: (targetId: String, event: AutomationKeyEvent)?
    var lastInsertedText: (targetId: String, text: String)?
    var lastFileInput: (targetId: String, files: [String], nodeId: Int?, backendNodeId: Int?)?
    var lastBlockedURLs: [String] = []
    var lastExtraHeaders: [String: String] = [:]
    var lastCacheDisabled: Bool?
    var lastOffline: Bool?
    var lastDialogAction: (targetId: String, accept: Bool, promptText: String?)?
    var lastEvalCall: (targetId: String, expression: String, returnByValue: Bool, awaitPromise: Bool)?
    var lastFunctionCall:
        (
            targetId: String,
            declaration: String,
            objectId: String?,
            arguments: [AutomationCallArgument]
        )?
    var windowBoundsByTarget: [String: AutomationWindowBounds] = [:]
    var cookies: [AutomationCookie] = []
    var preloadScripts: [String: String] = [:]
    var responseBodies: [String: (Data, Bool)] = [:]
    var axNodes: [AutomationAXNode] = []
    var browserClosed = false

    init(
        targets: [AutomationTargetInfo] = [
            AutomationTargetInfo(
                id: "page-1",
                type: "page",
                title: "Initial",
                url: "https://example.org/"
            )
        ]
    ) {
        self.targets = targets
        for target in targets {
            windowBoundsByTarget[target.id] = AutomationWindowBounds(
                left: 10,
                top: 20,
                width: 1280,
                height: 800
            )
        }
    }

    func events() async -> AsyncStream<AutomationEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            self.eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    func emit(_ event: AutomationEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    func setAXNodes(_ nodes: [AutomationAXNode]) {
        self.axNodes = nodes
    }

    func setResponseBody(requestId: String, data: Data, base64Encoded: Bool) {
        responseBodies[requestId] = (data, base64Encoded)
    }

    // MARK: Targets & Contexts

    func listTargets() async -> [AutomationTargetInfo] {
        targets
    }

    func createTarget(url: String, width: Int?, height: Int?, userContextId: String?) async throws
        -> AutomationTargetInfo
    {
        nextTargetCounter += 1
        let info = AutomationTargetInfo(
            id: "page-\(nextTargetCounter)",
            type: "page",
            title: "",
            url: url,
            browserContextId: userContextId ?? "default"
        )
        targets.append(info)
        windowBoundsByTarget[info.id] = AutomationWindowBounds(
            width: width ?? 1280,
            height: height ?? 800
        )
        return info
    }

    func closeTarget(_ targetId: String) async throws {
        guard let index = targets.firstIndex(where: { $0.id == targetId }) else {
            throw AutomationError.targetNotFound(targetId)
        }
        targets.remove(at: index)
    }

    func activateTarget(_ targetId: String) async throws {
        guard targets.contains(where: { $0.id == targetId }) else {
            throw AutomationError.targetNotFound(targetId)
        }
    }

    func listUserContexts() async -> [String] {
        userContexts
    }

    func createUserContext() async throws -> String {
        let id = "ctx-\(nextContextCounter)"
        nextContextCounter += 1
        userContexts.append(id)
        return id
    }

    func removeUserContext(_ id: String) async throws {
        userContexts.removeAll { $0 == id }
    }

    func closeBrowser() async {
        browserClosed = true
    }

    // MARK: Navigation & Frames

    func navigate(
        targetId: String,
        url: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil
    ) async throws -> AutomationNavigateResult {
        navigatedTargets.append((targetId, url, frameId))
        if navigationBecomesDownload {
            return AutomationNavigateResult(
                frameId: targetId,
                loaderId: "loader-2",
                url: url,
                errorText: "net::ERR_ABORTED",
                isDownload: true
            )
        }
        return AutomationNavigateResult(
            frameId: frameId ?? "frame-\(targetId)",
            loaderId: "loader-1",
            url: url
        )
    }

    func turnNavigationIntoDownload() { navigationBecomesDownload = true }

    func setAdBlockingEnabled(_ isEnabled: Bool) async throws { adBlocking.append(isEnabled) }

    func setDownloadBehavior(_ behavior: AutomationDownloadBehavior?, userContextId: String?) async throws {
        downloadBehaviors.append(ChosenDownloadBehavior(behavior: behavior, context: userContextId))
    }

    func cancelDownload(_ id: String) async throws { cancelledDownloads.append(id) }

    func reload(targetId: String, ignoreCache: Bool) async throws {}
    func stopLoading(targetId: String) async throws {}

    func navigationHistory(targetId: String) async throws -> AutomationNavigationHistory {
        AutomationNavigationHistory(
            currentIndex: 1,
            entries: [
                AutomationNavigationEntry(id: 1, url: "https://example.org/a", title: "Page A"),
                AutomationNavigationEntry(id: 2, url: "https://example.org/b", title: "Page B"),
            ]
        )
    }

    func navigateToHistoryEntry(targetId: String, entryId: Int) async throws {}
    func traverseHistory(targetId: String, delta: Int) async throws {}

    func frameTree(targetId: String) async throws -> AutomationFrameInfo {
        AutomationFrameInfo(
            id: "frame-\(targetId)",
            url: "https://example.org/",
            name: "main",
            securityOrigin: "https://example.org",
            children: [
                AutomationFrameInfo(
                    id: "subframe-1",
                    parentId: "frame-\(targetId)",
                    url: "https://example.org/sub",
                    name: "child",
                    securityOrigin: "https://example.org"
                )
            ]
        )
    }

    // MARK: Layout, Screenshots & Window Bounds

    func layoutMetrics(targetId: String) async throws -> AutomationLayoutMetrics {
        AutomationLayoutMetrics(
            viewportWidth: 1024,
            viewportHeight: 768,
            contentWidth: 1024,
            contentHeight: 2400,
            scrollX: 0,
            scrollY: 120,
            scale: 1
        )
    }

    func captureScreenshot(targetId: String, options: AutomationScreenshotOptions) async throws
        -> Data
    {
        lastScreenshotOptions = options
        return Data([0x89, 0x50, 0x4E, 0x47])
    }

    func getWindowBounds(targetId: String) async throws -> AutomationWindowBounds {
        windowBoundsByTarget[targetId] ?? AutomationWindowBounds()
    }

    func setWindowBounds(targetId: String, bounds: AutomationWindowBounds) async throws {
        windowBoundsByTarget[targetId] = bounds
    }

    // MARK: Runtime & Preload Scripts

    func evaluate(
        targetId: String,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        lastEvalCall = (targetId, expression, returnByValue, awaitPromise)
        return AutomationEvalResult(
            result: AutomationRemoteObject(
                type: "number",
                value: .int(42),
                description: "42"
            )
        )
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
        lastFunctionCall = (targetId, functionDeclaration, objectId, arguments)
        return AutomationEvalResult(
            result: AutomationRemoteObject(
                type: "string",
                value: .string("called"),
                description: "called"
            )
        )
    }

    func getProperties(targetId: String, objectId: String, ownProperties: Bool) async throws
        -> [AutomationPropertyDescriptor]
    {
        [
            AutomationPropertyDescriptor(
                name: "answer",
                value: AutomationRemoteObject(type: "number", value: .int(42), description: "42")
            )
        ]
    }

    func releaseObject(targetId: String, objectId: String) async throws {}
    func releaseObjectGroup(targetId: String, objectGroup: String) async throws {}

    func addPreloadScript(targetId: String?, source: String) async throws -> String {
        let id = "preload-\(nextPreloadCounter)"
        nextPreloadCounter += 1
        preloadScripts[id] = source
        return id
    }

    func removePreloadScript(identifier: String) async throws {
        preloadScripts.removeValue(forKey: identifier)
    }

    // MARK: DOM

    func getDocument(targetId: String, depth: Int, pierce: Bool) async throws -> AutomationDOMNode {
        AutomationDOMNode(
            nodeId: 1,
            backendNodeId: 101,
            nodeType: 9,
            nodeName: "#document",
            localName: "",
            nodeValue: "",
            childNodeCount: 1,
            children: [
                AutomationDOMNode(
                    nodeId: 2,
                    backendNodeId: 102,
                    nodeType: 1,
                    nodeName: "HTML",
                    localName: "html",
                    nodeValue: "",
                    childNodeCount: 0,
                    attributes: ["lang", "en"]
                )
            ],
            documentURL: "https://example.org/"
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
        AutomationDOMNode(
            nodeId: nodeId ?? 5,
            backendNodeId: backendNodeId ?? 105,
            nodeType: 1,
            nodeName: "BUTTON",
            localName: "button",
            nodeValue: "",
            childNodeCount: 1,
            children: [
                AutomationDOMNode(
                    nodeId: 6,
                    backendNodeId: 106,
                    nodeType: 3,
                    nodeName: "#text",
                    localName: "",
                    nodeValue: "Submit",
                    childNodeCount: 0
                )
            ],
            attributes: ["id", "submit-btn"]
        )
    }

    func querySelector(targetId: String, nodeId: Int, selector: String) async throws -> Int? {
        selector == "#submit-btn" ? 5 : nil
    }

    func querySelectorAll(targetId: String, nodeId: Int, selector: String) async throws -> [Int] {
        selector == "button" ? [5, 7] : []
    }

    func locateNodes(
        targetId: String,
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) async throws -> [AutomationRemoteObject] {
        []
    }

    func getOuterHTML(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?)
        async throws -> String
    {
        "<button id=\"submit-btn\">Submit</button>"
    }

    func setOuterHTML(targetId: String, nodeId: Int, outerHTML: String) async throws {}
    func getAttributes(targetId: String, nodeId: Int) async throws -> [String] {
        ["id", "submit-btn"]
    }
    func setAttributeValue(targetId: String, nodeId: Int, name: String, value: String) async throws {}
    func removeAttribute(targetId: String, nodeId: Int, name: String) async throws {}

    func getBoxModel(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?)
        async throws -> AutomationBoxModel
    {
        AutomationBoxModel.fromRect(CGRect(x: 10, y: 20, width: 100, height: 40))
    }

    func getContentQuads(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?)
        async throws -> [[Double]]
    {
        [[10, 20, 110, 20, 110, 60, 10, 60]]
    }

    func resolveNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectGroup: String?)
        async throws -> AutomationRemoteObject
    {
        AutomationRemoteObject(
            type: "object",
            subtype: "node",
            className: "HTMLButtonElement",
            description: "button#submit-btn",
            objectId: "obj-node-\(nodeId ?? backendNodeId ?? 0)"
        )
    }

    func requestNode(targetId: String, objectId: String) async throws -> Int {
        5
    }

    func focusNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?)
        async throws
    {}

    func scrollIntoViewIfNeeded(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {}

    func setFileInputFiles(
        targetId: String,
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        lastFileInput = (targetId, files, nodeId, backendNodeId)
    }

    func nodeForLocation(targetId: String, x: Int, y: Int) async throws -> (
        backendNodeId: Int, frameId: String, nodeId: Int?
    )? {
        (backendNodeId: 105, frameId: "frame-\(targetId)", nodeId: 5)
    }

    // MARK: Accessibility

    func getFullAXTree(targetId: String, depth: Int?, frameId: String?) async throws
        -> [AutomationAXNode]
    {
        axNodes
    }

    func getPartialAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) async throws -> [AutomationAXNode] {
        axNodes
    }

    func queryAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) async throws -> [AutomationAXNode] {
        axNodes.filter { node in
            let matchesRole = role == nil || node.role == role
            let matchesName = accessibleName == nil || node.name == accessibleName
            return matchesRole && matchesName
        }
    }

    // MARK: Input

    func dispatchMouseEvent(targetId: String, event: AutomationMouseEvent) async throws {
        lastMouseEvent = (targetId, event)
    }

    func dispatchKeyEvent(targetId: String, event: AutomationKeyEvent) async throws {
        lastKeyEvent = (targetId, event)
    }

    func insertText(targetId: String, text: String) async throws {
        lastInsertedText = (targetId, text)
    }

    // MARK: Emulation, Network & Cookies

    func setViewport(targetId: String, override: AutomationViewportOverride?) async throws {
        lastViewport = (targetId, override)
    }

    func setEmulatedMedia(targetId: String, media: AutomationEmulatedMedia) async throws {
        lastEmulatedMedia = (targetId, media)
    }

    func setUserAgent(
        targetId: String,
        userAgent: String,
        acceptLanguage: String?,
        platform: String?
    ) async throws {
        lastUserAgent = (targetId, userAgent, acceptLanguage, platform)
    }

    func setTouchEnabled(targetId: String, enabled: Bool) async throws {
        lastTouchEnabled = enabled
    }

    func setGeolocation(targetId: String, geolocation: AutomationGeolocation?) async throws {
        lastGeolocation = geolocation
    }

    func setPermission(_ permission: AutomationPermission, to state: ScriptPermissionState) async throws {
        let name = permission.name + (permission.sysex ? "+sysex" : "")
        let scope = (permission.origin ?? "*") + (permission.embeddedOrigin.map { "/" + $0 } ?? "")
        permissions.append("\(name)=\(state.rawValue)@\(scope)")
    }

    func resetPermissions() async throws {
        permissions.append("reset")
    }

    func setOffline(targetId: String, offline: Bool) async throws {
        lastOffline = offline
    }

    func setCacheDisabled(targetId: String, disabled: Bool) async throws {
        lastCacheDisabled = disabled
    }

    func setExtraHTTPHeaders(targetId: String, headers: [String: String]) async throws {
        lastExtraHeaders = headers
    }

    func setBlockedURLs(targetId: String, patterns: [String]) async throws {
        lastBlockedURLs = patterns
    }

    func getCookies(targetId: String?, urls: [String]?) async throws -> [AutomationCookie] {
        cookies
    }

    func setCookie(targetId: String?, cookie: AutomationCookie, url: String?) async throws {
        cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain }
        cookies.append(cookie)
    }

    func deleteCookies(
        targetId: String?,
        name: String,
        url: String?,
        domain: String?,
        path: String?
    ) async throws {
        cookies.removeAll { $0.name == name }
    }

    func clearCookies(targetId: String?) async throws {
        cookies.removeAll()
    }

    func getResponseBody(targetId: String, requestId: String) async throws -> (
        body: Data, base64Encoded: Bool
    ) {
        if let entry = responseBodies[requestId] {
            return entry
        }
        return (Data("hello".utf8), false)
    }

    // MARK: Dialogs

    func handleDialog(targetId: String, accept: Bool, promptText: String?) async throws {
        lastDialogAction = (targetId, accept, promptText)
    }
}

// MARK: - Helpers

private func sendCommand(
    _ router: CDPRouter,
    client: MockWebSocketClient,
    id: Int,
    method: String,
    params: [String: JSONValue] = [:],
    sessionId: String? = nil
) async throws -> JSONValue {
    var frame: [String: JSONValue] = [
        "id": .int(id),
        "method": .string(method),
        "params": .object(params),
    ]
    if let sessionId {
        frame["sessionId"] = .string(sessionId)
    }
    let text = try JSONValue.object(frame).encodeString()
    await router.client(client, didReceiveText: text)
    return try #require(await client.response(forId: id))
}

// MARK: - Tests

@Suite("CDP Protocol Router")
struct CDPProtocolTests {
    @Test func acceptsExpectedDevToolsWebSocketPaths() {
        let router = CDPRouter(backend: MockAutomationBackend())
        #expect(router.accepts(webSocketPath: "/devtools/browser"))
        #expect(router.accepts(webSocketPath: "/devtools/browser/abc-123"))
        #expect(router.accepts(webSocketPath: "/devtools/page/page-1"))
        #expect(router.accepts(webSocketPath: "/devtools/page/page-1?foo=bar"))
        #expect(!router.accepts(webSocketPath: "/devtools/page/"))
        #expect(!router.accepts(webSocketPath: "/session"))
        #expect(!router.accepts(webSocketPath: "/json/version"))
    }

    @Test func permissionCommandsSetAnswersByPermissionsAPINameAndOrigin() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/browser/default")
        await router.clientConnected(client)

        _ = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Browser.grantPermissions",
            params: [
                "permissions": [
                    "geolocation", "clipboardReadWrite", "videoCapture", "backgroundSync", "midiSysex",
                ],
                "origin": "https://example.test",
            ]
        )
        _ = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Browser.setPermission",
            params: ["permission": ["name": "notifications"], "setting": "denied"]
        )
        _ = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "Browser.setPermission",
            params: [
                "permission": ["name": "midi", "sysex": true], "setting": "denied",
                "origin": "https://example.test", "embeddedOrigin": "https://frame.test",
            ]
        )
        _ = try await sendCommand(router, client: client, id: 3, method: "Browser.resetPermissions")
        #expect(
            await backend.permissions == [
                "geolocation=granted@https://example.test", "clipboard-read=granted@https://example.test",
                "clipboard-write=granted@https://example.test", "camera=granted@https://example.test",
                "background-sync=granted@https://example.test", "midi+sysex=granted@https://example.test",
                "notifications=denied@*", "midi+sysex=denied@https://example.test/https://frame.test",
                "reset",
            ]
        )
        let invalid = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "Browser.setPermission",
            params: ["permission": ["name": "notifications"], "setting": "sometimes"]
        )
        #expect(invalid["error"] != nil)
    }

    @Test func permissionAnswersEndWithTheClientThatSetThem() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let setter = MockWebSocketClient(path: "/devtools/browser/default")
        let bystander = MockWebSocketClient(path: "/devtools/browser/default")
        for client in [setter, bystander] { await router.clientConnected(client) }
        _ = try await sendCommand(
            router,
            client: setter,
            id: 1,
            method: "Browser.grantPermissions",
            params: ["permissions": ["geolocation"]]
        )
        await router.clientDisconnected(bystander.id)
        #expect(await backend.permissions == ["geolocation=granted@*"])
        await router.clientDisconnected(setter.id)
        #expect(await backend.permissions == ["geolocation=granted@*", "reset"])
    }

    @Test(arguments: [true, false])
    func overridesAndPreloadScriptsEndWithTheirClient(byDetaching detaches: Bool) async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let setter = MockWebSocketClient(path: "/devtools/browser/default")
        let bystander = MockWebSocketClient(path: "/devtools/browser/default")
        for client in [setter, bystander] { await router.clientConnected(client) }
        let attached = try await sendCommand(
            router,
            client: setter,
            id: 1,
            method: "Target.attachToTarget",
            params: ["targetId": "page-1", "flatten": true]
        )
        let session = try #require(attached["result"]?["sessionId"]?.stringValue)
        let commands: [(String, [String: JSONValue])] = [
            (
                "Emulation.setDeviceMetricsOverride",
                ["width": 300, "height": 200, "deviceScaleFactor": 1, "mobile": false]
            ),
            ("Emulation.setEmulatedMedia", ["media": "print"]),
            ("Emulation.setUserAgentOverride", ["userAgent": "Test"]),
            ("Emulation.setTouchEmulationEnabled", ["enabled": true]),
            ("Emulation.setGeolocationOverride", ["latitude": 1, "longitude": 2]),
            ("Network.emulateNetworkConditions", ["offline": true]),
            ("Network.setCacheDisabled", ["cacheDisabled": true]),
            ("Network.setExtraHTTPHeaders", ["headers": ["X-Test": "1"]]),
            ("Network.setBlockedURLs", ["urls": ["*.png"]]),
            ("Page.addScriptToEvaluateOnNewDocument", ["source": "window.left = 1"]),
        ]
        for (index, (method, params)) in commands.enumerated() {
            let reply = try await sendCommand(
                router,
                client: setter,
                id: 10 + index,
                method: method,
                params: params,
                sessionId: session
            )
            #expect(reply["error"] == nil, "\(method)")
        }
        await router.clientDisconnected(bystander.id)
        #expect(await backend.lastUserAgent?.userAgent == "Test")
        #expect(await backend.lastViewport?.override != nil)
        if detaches {
            _ = try await sendCommand(
                router,
                client: setter,
                id: 2,
                method: "Target.detachFromTarget",
                params: ["sessionId": .string(session)]
            )
        } else {
            await router.clientDisconnected(setter.id)
        }
        #expect(await backend.lastViewport?.override == nil)
        #expect(await backend.lastEmulatedMedia?.media == AutomationEmulatedMedia())
        #expect(await backend.lastUserAgent?.userAgent == "")
        #expect(await backend.lastTouchEnabled == false)
        #expect(await backend.lastGeolocation == nil)
        #expect(await backend.lastOffline == false)
        #expect(await backend.lastCacheDisabled == false)
        #expect(await backend.lastExtraHeaders == [:])
        #expect(await backend.lastBlockedURLs == [])
        #expect(await backend.preloadScripts.isEmpty)
    }

    private func twoPages() -> MockAutomationBackend {
        MockAutomationBackend(
            targets: ["page-1", "page-2"].map {
                AutomationTargetInfo(id: $0, type: "page", title: "", url: "about:blank")
            }
        )
    }

    /// All pages of a browser context send the same headers.
    @Test func aSharedOverrideStaysWithTheClientThatSetItLast() async throws {
        let backend = twoPages()
        let router = CDPRouter(backend: backend)
        let clients = ["page-1", "page-2"].map { MockWebSocketClient(path: "/devtools/page/\($0)") }
        for (index, client) in clients.enumerated() {
            await router.clientConnected(client)
            _ = try await sendCommand(
                router,
                client: client,
                id: 1,
                method: "Network.setExtraHTTPHeaders",
                params: ["headers": ["X-Client": .string("\(index)")]]
            )
        }
        await router.clientDisconnected(clients[0].id)
        #expect(await backend.lastExtraHeaders == ["X-Client": "1"])
        await router.clientDisconnected(clients[1].id)
        #expect(await backend.lastExtraHeaders == [:])
    }

    @Test func aSharedOverrideEndsWithThePageItWasSetThrough() async throws {
        let backend = twoPages()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/browser/default")
        await router.clientConnected(client)
        let attached = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Target.attachToTarget",
            params: ["targetId": "page-1", "flatten": true]
        )
        _ = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Network.emulateNetworkConditions",
            params: ["offline": true],
            sessionId: attached["result"]?["sessionId"]?.stringValue
        )
        #expect(await backend.lastOffline == true)
        try await backend.closeTarget("page-1")
        await backend.emit(.targetDestroyed(targetId: "page-1"))
        try await waitUntil { await backend.lastOffline == false }
    }

    @Test func theSizeOfANewPageEndsWithTheClientThatChoseIt() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/browser/default")
        await router.clientConnected(client)
        let created = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Target.createTarget",
            params: ["url": "about:blank", "width": 400, "height": 300]
        )
        await router.clientDisconnected(client.id)
        let last = await backend.lastViewport
        #expect(last?.targetId == created["result"]?["targetId"]?.stringValue && last?.override == nil)
    }

    @Test func aCommandThatStartsAfterItsSessionEndedChangesNothing() async throws {
        let backend = MockAutomationBackend()
        let overrides = AutomationOverrideClients(backend)
        let owner = AutomationOverrideClients.Owner(client: UUID(), session: "ended")
        await overrides.release(owner.client, session: owner.session)
        await #expect(throws: AutomationError.self) {
            _ = try await overrides.addScript("1", to: "page-1", for: owner)
        }
        #expect(await backend.preloadScripts.isEmpty)
    }

    @Test func aNewPageEndsTheWorldsOfItsFrames() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(client)
        _ = try await sendCommand(router, client: client, id: 1, method: "Runtime.enable")
        let made = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Page.createIsolatedWorld",
            params: ["frameId": "child-frame"]
        )
        let world = try #require(made["result"]?["executionContextId"]?.intValue)
        await backend.emit(
            .executionContextCreated(
                targetId: "page-1",
                contextId: 1,
                frameId: "page-1",
                origin: "",
                name: ""
            )
        )
        try await waitUntil {
            await client.events(named: "Runtime.executionContextDestroyed").contains {
                $0["params"]?["executionContextId"]?.intValue == world
            }
        }
    }

    @Test func executionContextsBelongToOnePageAndEndWithItsDocument() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let clients = ["page-1", "page-2"].map { MockWebSocketClient(path: "/devtools/page/\($0)") }
        for client in clients {
            await router.clientConnected(client)
            _ = try await sendCommand(router, client: client, id: 1, method: "Runtime.enable")
        }
        func ids(_ client: MockWebSocketClient, _ name: String) async -> [Int] {
            await client.events(named: "Runtime.executionContext\(name)").compactMap {
                ($0["params"]?["context"]?["id"] ?? $0["params"]?["executionContextId"])?.intValue
            }
        }
        // Each page numbers its own contexts from 1.
        for page in ["page-1", "page-2"] {
            await backend.emit(
                .executionContextCreated(targetId: page, contextId: 1, frameId: page, origin: "", name: "")
            )
        }
        for client in clients {
            try await waitUntil { await ids(client, "Created").count == 2 }
        }
        let first = await ids(clients[0], "Created")
        let second = await ids(clients[1], "Created")
        #expect(Set(first + second).count == 4)
        func evaluate(in context: Int, _ client: MockWebSocketClient, id: Int) async throws -> JSONValue {
            try await sendCommand(
                router,
                client: client,
                id: id,
                method: "Runtime.evaluate",
                params: ["expression": "1", "contextId": .int(context)]
            )
        }
        #expect(try await evaluate(in: first[1], clients[0], id: 2)["error"] == nil)
        #expect(try await evaluate(in: second[1], clients[1], id: 2)["error"] == nil)
        #expect(try await evaluate(in: second[1], clients[0], id: 3)["error"] != nil)

        await backend.emit(.executionContextDestroyed(targetId: "page-1", contextId: 1))
        try await waitUntil { await ids(clients[0], "Destroyed").contains(first[1]) }
        #expect(await ids(clients[1], "Destroyed").contains(second[1]) == false)
        let stale = try await evaluate(in: first[1], clients[0], id: 4)
        #expect(stale["error"]?["message"]?.stringValue == "Cannot find context with specified id")
    }

    /// Playwright and Puppeteer wait for their own world after every navigation.
    @Test func anIsolatedWorldComesBackInEveryNewDocument() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(client)
        _ = try await sendCommand(router, client: client, id: 1, method: "Runtime.enable")
        let added = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Page.addScriptToEvaluateOnNewDocument",
            params: ["source": "", "worldName": "utility"]
        )
        func contexts() async -> [Int] {
            await client.events(named: "Runtime.executionContextCreated").compactMap {
                guard $0["params"]?["context"]?["name"]?.stringValue == "utility" else { return nil }
                return $0["params"]?["context"]?["id"]?.intValue
            }
        }
        for document in 1...2 {
            await backend.emit(
                .executionContextCreated(
                    targetId: "page-1",
                    contextId: document,
                    frameId: "page-1",
                    origin: "",
                    name: ""
                )
            )
            try await waitUntil { await contexts().count == document }
        }
        let ids = await contexts()
        let destroyed = await client.events(named: "Runtime.executionContextDestroyed").compactMap {
            $0["params"]?["executionContextId"]?.intValue
        }
        #expect(destroyed.contains(ids[0]) && !destroyed.contains(ids[1]))

        let identifier = try #require(added["result"]?["identifier"])
        _ = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "Page.removeScriptToEvaluateOnNewDocument",
            params: ["identifier": identifier]
        )
        await backend.emit(
            .executionContextCreated(
                targetId: "page-1",
                contextId: 3,
                frameId: "page-1",
                origin: "",
                name: ""
            )
        )
        try await waitUntil {
            await client.events(named: "Runtime.executionContextDestroyed").contains {
                $0["params"]?["executionContextId"]?.intValue == ids[1]
            }
        }
        #expect(await contexts().count == 2)
    }

    @Test func downloadBehaviorIsCheckedAndEndsWithTheClientThatChoseIt() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let first = MockWebSocketClient(path: "/devtools/browser/default")
        let second = MockWebSocketClient(path: "/devtools/page/page-1")
        for client in [first, second] { await router.clientConnected(client) }
        let accepted: [(MockWebSocketClient, String, [String: JSONValue])] = [
            (first, "Browser", ["behavior": "deny", "browserContextId": "default"]),
            (first, "Browser", ["behavior": "allowAndName", "downloadPath": "/files"]),
            (second, "Page", ["behavior": "allowAndName", "downloadPath": "/files"]),
        ]
        for (id, (client, domain, params)) in accepted.enumerated() {
            let method = "\(domain).setDownloadBehavior"
            let reply = try await sendCommand(router, client: client, id: id, method: method, params: params)
            #expect(reply["error"] == nil)
        }
        let named = AutomationDownloadBehavior.allow(folder: "/files", namedByID: true)
        let chosen = [.deny, named, named].map { ChosenDownloadBehavior(behavior: $0, context: "default") }
        #expect(await backend.downloadBehaviors == chosen)

        let refused: [(String, [String: JSONValue])] = [
            ("Browser", [:]), ("Browser", ["behavior": "sometimes"]), ("Browser", ["behavior": "allow"]),
            ("Browser", ["behavior": "allow", "downloadPath": "files"]),
            ("Browser", ["behavior": "deny", "browserContextId": "missing"]),
            ("Page", ["behavior": "allowAndName"]),
        ]
        for (index, (domain, params)) in refused.enumerated() {
            let method = "\(domain).setDownloadBehavior"
            let reply = try await sendCommand(
                router,
                client: first,
                id: 10 + index,
                method: method,
                params: params
            )
            #expect(reply["error"]?["code"]?.intValue == -32602)
        }
        #expect(await backend.downloadBehaviors == chosen)

        await router.clientDisconnected(first.id)
        #expect(await backend.downloadBehaviors == chosen)
        await router.clientDisconnected(second.id)
        #expect(
            await backend.downloadBehaviors
                == chosen + [ChosenDownloadBehavior(behavior: nil, context: "default")]
        )
    }

    @Test func aClientTurnsAdBlockingOnAndOff() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(client)
        let method = "Page.setAdBlockingEnabled"
        for (id, isOn) in [true, false].enumerated() {
            let reply = try await sendCommand(
                router,
                client: client,
                id: id,
                method: method,
                params: ["enabled": .bool(isOn)]
            )
            #expect(reply["error"] == nil)
        }
        let refused = try await sendCommand(router, client: client, id: 2, method: method, params: [:])
        #expect(refused["error"]?["code"]?.intValue == -32602)
        #expect(await backend.adBlocking == [true, false])
    }

    @Test func downloadEventsReachOnlyTheClientsThatAskedForThem() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let watcher = MockWebSocketClient(path: "/devtools/browser/default")
        let bystander = MockWebSocketClient(path: "/devtools/browser/default")
        for client in [watcher, bystander] { await router.clientConnected(client) }
        let attached = try await sendCommand(
            router,
            client: watcher,
            id: 1,
            method: "Target.attachToTarget",
            params: ["targetId": "page-1", "flatten": true]
        )
        let session = try #require(attached["result"]?["sessionId"]?.stringValue)
        _ = try await sendCommand(
            router,
            client: watcher,
            id: 2,
            method: "Browser.setDownloadBehavior",
            params: ["behavior": "default", "eventsEnabled": true],
            sessionId: session
        )
        await backend.emit(
            .downloadStarted(
                targetId: "page-1",
                frameId: "frame-1",
                navigationId: nil,
                id: "a",
                url: "https://example.test/f",
                filename: "f.bin"
            )
        )
        await backend.emit(
            .downloadChanged(AutomationDownload(id: "a", received: 1, total: nil, state: .inProgress))
        )
        await backend.emit(
            .downloadChanged(
                AutomationDownload(id: "a", received: 4, total: 4, state: .completed, path: "/files/f.bin")
            )
        )
        let last = await watcher.waitForMessage { $0["params"]?["state"]?.stringValue == "completed" }
        #expect(last["sessionId"]?.stringValue == session)
        #expect(
            last["params"] == [
                "guid": "a", "receivedBytes": 4, "totalBytes": 4, "state": "completed",
                "filePath": "/files/f.bin",
            ]
        )
        #expect(
            await watcher.events(named: "Browser.downloadWillBegin").map { $0["params"] } == [
                [
                    "frameId": "frame-1", "guid": "a", "url": "https://example.test/f",
                    "suggestedFilename": "f.bin",
                ]
            ]
        )
        let progress = await watcher.events(named: "Browser.downloadProgress")
        #expect(progress.first?["params"]?["totalBytes"] == 0)
        #expect(await bystander.events(named: "Browser.downloadWillBegin").isEmpty)

        _ = try await sendCommand(
            router,
            client: watcher,
            id: 3,
            method: "Browser.cancelDownload",
            params: ["guid": "a"]
        )
        #expect(await backend.cancelledDownloads == ["a"])
        await backend.turnNavigationIntoDownload()
        let navigated = try await sendCommand(
            router,
            client: watcher,
            id: 4,
            method: "Page.navigate",
            params: ["url": "https://example.test/f"]
        )
        #expect(
            navigated["result"] == [
                "frameId": "page-1", "loaderId": "loader-2", "errorText": "net::ERR_ABORTED",
                "isDownload": true,
            ]
        )
    }

    @Test func browserVersionTargetAttachAndSessionScopedPageCommands() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/browser/default")
        await router.clientConnected(client)

        let versionResp = try await sendCommand(router, client: client, id: 1, method: "Browser.getVersion")
        #expect(versionResp["result"]?["protocolVersion"]?.stringValue == "1.3")
        #expect(versionResp["result"]?["product"]?.stringValue == "TestBrowser/1.2.3")
        #expect(versionResp["result"]?["userAgent"]?.stringValue == "TestBrowser/1.2.3")
        #expect(versionResp["result"]?["jsVersion"]?.stringValue != nil)

        let createResp = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Target.createTarget",
            params: ["url": "https://example.org/new", "width": 800, "height": 600]
        )
        let targetId = try #require(createResp["result"]?["targetId"]?.stringValue)
        #expect(targetId == "page-2")

        let attachResp = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "Target.attachToTarget",
            params: ["targetId": .string(targetId), "flatten": .bool(true)]
        )
        let sessionId = try #require(attachResp["result"]?["sessionId"]?.stringValue)
        let attachedEvents = await client.events(named: "Target.attachedToTarget")
        #expect(attachedEvents.count == 1)
        #expect(attachedEvents[0]["params"]?["sessionId"]?.stringValue == sessionId)
        #expect(attachedEvents[0]["params"]?["targetInfo"]?["targetId"]?.stringValue == targetId)

        let navResp = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "Page.navigate",
            params: ["url": "https://example.org/target"],
            sessionId: sessionId
        )
        #expect(navResp["sessionId"]?.stringValue == sessionId)
        #expect(navResp["result"]?["frameId"]?.stringValue == "frame-\(targetId)")
        #expect(navResp["result"]?["loaderId"]?.stringValue == "loader-1")
        let navigated = await backend.navigatedTargets
        #expect(navigated.last?.targetId == targetId)
        #expect(navigated.last?.url == "https://example.org/target")

        let shotResp = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "Page.captureScreenshot",
            params: [
                "format": "jpeg",
                "quality": 85,
                "captureBeyondViewport": true,
                "clip": ["x": 5, "y": 10, "width": 200, "height": 150, "scale": 2],
            ],
            sessionId: sessionId
        )
        let base64 = try #require(shotResp["result"]?["data"]?.stringValue)
        #expect(Data(base64Encoded: base64) == Data([0x89, 0x50, 0x4E, 0x47]))
        let shotOpts = await backend.lastScreenshotOptions
        #expect(shotOpts?.format == .jpeg)
        #expect(shotOpts?.quality == 85)
        #expect(shotOpts?.fullPage == true)
        #expect(shotOpts?.clip == CGRect(x: 5, y: 10, width: 200, height: 150))
        #expect(shotOpts?.scale == 2)

        let metricsResp = try await sendCommand(
            router,
            client: client,
            id: 6,
            method: "Page.getLayoutMetrics",
            sessionId: sessionId
        )
        let metrics = try #require(metricsResp["result"])
        #expect(metrics["layoutViewport"]?["clientWidth"]?.intValue == 1024)
        #expect(metrics["cssLayoutViewport"]?["clientWidth"]?.intValue == 1024)
        #expect(metrics["cssVisualViewport"]?["pageY"]?.doubleValue == 120)
        #expect(metrics["contentSize"]?["height"]?.doubleValue == 2400)
        #expect(metrics["cssContentSize"]?["height"]?.doubleValue == 2400)
    }

    @Test func directPageConnectionRoutesWithoutSessionId() async throws {
        let backend = MockAutomationBackend(targets: [
            AutomationTargetInfo(id: "page-1", title: "First", url: "https://example.org/1"),
            AutomationTargetInfo(id: "page-2", title: "Second", url: "https://example.org/2"),
        ])
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-2")
        await router.clientConnected(client)

        let navResp = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Page.navigate",
            params: ["url": "https://example.org/direct"]
        )
        #expect(navResp["sessionId"] == nil)
        #expect(navResp["result"]?["frameId"]?.stringValue == "frame-page-2")
        let navigated = await backend.navigatedTargets
        #expect(navigated.count == 1)
        #expect(navigated[0].targetId == "page-2")
    }

    @Test func runtimeEnableEvaluateAndCallFunctionOn() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(client)

        let enableResp = try await sendCommand(router, client: client, id: 1, method: "Runtime.enable")
        #expect(enableResp["result"]?.objectValue != nil)

        let contextEvents = await client.events(named: "Runtime.executionContextCreated")
        #expect(contextEvents.count == 1)
        let contextObj = try #require(contextEvents[0]["params"]?["context"])
        let contextId = try #require(contextObj["id"]?.intValue)
        #expect(contextObj["auxData"]?["isDefault"]?.boolValue == true)
        #expect(contextObj["auxData"]?["frameId"]?.stringValue == "frame-page-1")

        let evalResp = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Runtime.evaluate",
            params: [
                "expression": "40 + 2",
                "returnByValue": true,
                "awaitPromise": true,
                "contextId": .int(contextId),
            ]
        )
        #expect(evalResp["result"]?["result"]?["type"]?.stringValue == "number")
        #expect(evalResp["result"]?["result"]?["value"]?.intValue == 42)
        let evalCall = await backend.lastEvalCall
        #expect(evalCall?.expression == "40 + 2")
        #expect(evalCall?.returnByValue == true)
        #expect(evalCall?.awaitPromise == true)

        let callResp = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "Runtime.callFunctionOn",
            params: [
                "functionDeclaration": "function(x) { return x; }",
                "objectId": "obj-1",
                "arguments": [["value": "hello"], ["objectId": "obj-2"]],
                "returnByValue": true,
            ]
        )
        #expect(callResp["result"]?["result"]?["value"]?.stringValue == "called")
        let fnCall = await backend.lastFunctionCall
        #expect(fnCall?.objectId == "obj-1")
        #expect(fnCall?.arguments.count == 2)
        #expect(fnCall?.arguments[0].value == .string("hello"))
        #expect(fnCall?.arguments[1].objectId == "obj-2")

        let propsResp = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "Runtime.getProperties",
            params: ["objectId": "obj-1", "ownProperties": true]
        )
        #expect(propsResp["result"]?["result"]?[0]?["name"]?.stringValue == "answer")
    }

    @Test func domOperationsAndFileInput() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(client)

        _ = try await sendCommand(router, client: client, id: 1, method: "DOM.enable")

        let docResp = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "DOM.getDocument",
            params: ["depth": 2]
        )
        #expect(docResp["result"]?["root"]?["nodeId"]?.intValue == 1)
        #expect(docResp["result"]?["root"]?["children"]?[0]?["localName"]?.stringValue == "html")

        let queryResp = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "DOM.querySelector",
            params: ["nodeId": 1, "selector": "#submit-btn"]
        )
        #expect(queryResp["result"]?["nodeId"]?.intValue == 5)

        let missingQueryResp = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "DOM.querySelector",
            params: ["nodeId": 1, "selector": "#missing"]
        )
        #expect(missingQueryResp["result"]?["nodeId"]?.intValue == 0)

        let boxResp = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "DOM.getBoxModel",
            params: ["nodeId": 5]
        )
        #expect(boxResp["result"]?["model"]?["width"]?.intValue == 100)
        #expect(boxResp["result"]?["model"]?["height"]?.intValue == 40)
        #expect(boxResp["result"]?["model"]?["content"]?.arrayValue?.count == 8)

        let resolveResp = try await sendCommand(
            router,
            client: client,
            id: 6,
            method: "DOM.resolveNode",
            params: ["backendNodeId": 105]
        )
        #expect(resolveResp["result"]?["object"]?["objectId"]?.stringValue == "obj-node-105")

        _ = try await sendCommand(
            router,
            client: client,
            id: 7,
            method: "DOM.setFileInputFiles",
            params: ["files": ["/tmp/sample.txt"], "nodeId": 5]
        )
        let fileInput = await backend.lastFileInput
        #expect(fileInput?.files == ["/tmp/sample.txt"])
        #expect(fileInput?.nodeId == 5)
    }

    @Test func accessibilityTreeSerializesExactCDPAXNodeShape() async throws {
        let backend = MockAutomationBackend()
        await backend.setAXNodes([
            AutomationAXNode(
                nodeId: "ax-1",
                ignored: false,
                role: "RootWebArea",
                name: "Example Page",
                nameSource: "attribute",
                properties: [
                    AutomationAXProperty(name: "focusable", type: "boolean", value: .bool(true))
                ],
                childIds: ["ax-2"],
                backendDOMNodeId: 101,
                frameId: "frame-page-1"
            ),
            AutomationAXNode(
                nodeId: "ax-2",
                ignored: false,
                role: "button",
                name: "Submit",
                nameSource: "contents",
                description: "Submits the form",
                value: "ok",
                properties: [
                    AutomationAXProperty(name: "disabled", type: "boolean", value: .bool(false))
                ],
                parentId: "ax-1",
                childIds: [],
                backendDOMNodeId: 105,
                frameId: "frame-page-1"
            ),
        ])

        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(client)

        let resp = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Accessibility.getFullAXTree"
        )
        let nodes = try #require(resp["result"]?["nodes"]?.arrayValue)
        #expect(nodes.count == 2)

        let button = nodes[1]
        #expect(button["nodeId"]?.stringValue == "ax-2")
        #expect(button["ignored"]?.boolValue == false)
        #expect(button["role"]?["type"]?.stringValue == "role")
        #expect(button["role"]?["value"]?.stringValue == "button")
        #expect(button["name"]?["type"]?.stringValue == "computedString")
        #expect(button["name"]?["value"]?.stringValue == "Submit")
        #expect(button["name"]?["sources"]?[0]?["type"]?.stringValue == "contents")
        #expect(button["description"]?["value"]?.stringValue == "Submits the form")
        #expect(button["value"]?["value"]?.stringValue == "ok")
        #expect(button["parentId"]?.stringValue == "ax-1")
        #expect(button["backendDOMNodeId"]?.intValue == 105)
        #expect(button["frameId"]?.stringValue == "frame-page-1")
        #expect(button["properties"]?[0]?["name"]?.stringValue == "disabled")
        #expect(button["properties"]?[0]?["value"]?["type"]?.stringValue == "boolean")
        #expect(button["properties"]?[0]?["value"]?["value"]?.boolValue == false)
    }

    @Test func inputEmulationNetworkAndStorageCookies() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(client)

        _ = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Input.dispatchMouseEvent",
            params: [
                "type": "mousePressed",
                "x": 50,
                "y": 75,
                "button": "left",
                "buttons": 1,
                "clickCount": 1,
                "modifiers": 8,
            ]
        )
        let mouse = await backend.lastMouseEvent
        #expect(mouse?.event.kind == .pressed)
        #expect(mouse?.event.x == 50)
        #expect(mouse?.event.y == 75)
        #expect(mouse?.event.modifiers == .shift)

        _ = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Input.dispatchKeyEvent",
            params: [
                "type": "keyDown",
                "key": "Enter",
                "code": "Enter",
                "text": "\r",
                "windowsVirtualKeyCode": 13,
                "autoRepeat": true,
            ]
        )
        let key = await backend.lastKeyEvent
        #expect(key?.event.kind == .keyDown)
        #expect(key?.event.key == "Enter")
        #expect(key?.event.isRepeat == true)

        _ = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "Input.insertText",
            params: ["text": "hello world"]
        )
        #expect(await backend.lastInsertedText?.text == "hello world")

        _ = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "Emulation.setDeviceMetricsOverride",
            params: ["width": 390, "height": 844, "deviceScaleFactor": 3, "mobile": true]
        )
        #expect(await backend.lastViewport?.override?.width == 390)
        #expect(await backend.lastViewport?.override?.mobile == true)

        _ = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "Emulation.setEmulatedMedia",
            params: [
                "media": "print",
                "features": [["name": "prefers-color-scheme", "value": "dark"]],
            ]
        )
        #expect(await backend.lastEmulatedMedia?.media.media == "print")
        #expect(await backend.lastEmulatedMedia?.media.features["prefers-color-scheme"] == "dark")

        _ = try await sendCommand(
            router,
            client: client,
            id: 6,
            method: "Emulation.setUserAgentOverride",
            params: ["userAgent": "CustomUA/1.0", "acceptLanguage": "en-US", "platform": "macOS"]
        )
        #expect(await backend.lastUserAgent?.userAgent == "CustomUA/1.0")

        _ = try await sendCommand(
            router,
            client: client,
            id: 7,
            method: "Network.setCookie",
            params: ["name": "sid", "value": "abc", "url": "https://example.org/", "secure": true]
        )
        let storageCookies = try await sendCommand(
            router,
            client: client,
            id: 8,
            method: "Storage.getCookies"
        )
        #expect(storageCookies["result"]?["cookies"]?[0]?["name"]?.stringValue == "sid")
        #expect(storageCookies["result"]?["cookies"]?[0]?["domain"]?.stringValue == "example.org")

        _ = try await sendCommand(
            router,
            client: client,
            id: 9,
            method: "Storage.setCookies",
            params: [
                "cookies": [
                    ["name": "theme", "value": "dark", "domain": "example.org"]
                ]
            ]
        )
        let networkCookies = try await sendCommand(
            router,
            client: client,
            id: 10,
            method: "Network.getCookies"
        )
        #expect(networkCookies["result"]?["cookies"]?.arrayValue?.count == 2)

        _ = try await sendCommand(
            router,
            client: client,
            id: 11,
            method: "Network.setBlockedURLs",
            params: [
                "urls": ["*.png"],
                "urlPatterns": [
                    ["urlPattern": "*tracker*", "block": true],
                    ["urlPattern": "*allowed*", "block": false],
                ],
            ]
        )
        #expect(await backend.lastBlockedURLs == ["*.png", "*tracker*"])

        _ = try await sendCommand(
            router,
            client: client,
            id: 12,
            method: "Network.emulateNetworkConditions",
            params: ["offline": true, "latency": 0, "downloadThroughput": 0, "uploadThroughput": 0]
        )
        #expect(await backend.lastOffline == true)

        _ = try await sendCommand(
            router,
            client: client,
            id: 13,
            method: "Storage.clearCookies"
        )
        let afterClear = try await sendCommand(
            router,
            client: client,
            id: 14,
            method: "Network.getAllCookies"
        )
        #expect(afterClear["result"]?["cookies"]?.arrayValue?.isEmpty == true)
    }

    @Test func eventFanoutAndAutoAttachRespectDomainSubscriptions() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/browser")
        await router.clientConnected(client)

        _ = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Target.setDiscoverTargets",
            params: ["discover": true]
        )
        _ = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Target.setAutoAttach",
            params: ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true]
        )

        let attached = await client.events(named: "Target.attachedToTarget")
        #expect(attached.count == 1)
        let sessionId = try #require(attached[0]["params"]?["sessionId"]?.stringValue)

        _ = try await sendCommand(router, client: client, id: 3, method: "Page.enable", sessionId: sessionId)
        _ = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "Runtime.enable",
            sessionId: sessionId
        )
        _ = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "Network.enable",
            sessionId: sessionId
        )
        await client.clearMessages()

        await backend.emit(
            .loadEventFired(
                targetId: "page-1",
                frameId: "frame-page-1",
                url: "https://example.org/",
                timestamp: 123.5
            )
        )
        let loadEvent = await client.waitForMessage { $0["method"]?.stringValue == "Page.loadEventFired" }
        #expect(loadEvent["sessionId"]?.stringValue == sessionId)
        #expect(loadEvent["params"]?["timestamp"]?.doubleValue == 123.5)

        await backend.emit(
            .consoleMessage(
                targetId: "page-1",
                message: AutomationConsoleMessage(level: "warn", text: "careful", timestamp: 200)
            )
        )
        let consoleEvent = await client.waitForMessage {
            $0["method"]?.stringValue == "Runtime.consoleAPICalled"
        }
        #expect(consoleEvent["sessionId"]?.stringValue == sessionId)
        #expect(consoleEvent["params"]?["type"]?.stringValue == "warning")
        #expect(consoleEvent["params"]?["args"]?[0]?["value"]?.stringValue == "careful")

        await backend.emit(
            .networkRequestWillBeSent(
                targetId: "page-1",
                record: AutomationNetworkRecord(
                    requestId: "req-1",
                    frameId: "frame-page-1",
                    url: "https://example.org/data.json",
                    method: "GET",
                    resourceType: "Fetch",
                    timestamp: 300
                )
            )
        )
        let reqEvent = await client.waitForMessage {
            $0["method"]?.stringValue == "Network.requestWillBeSent"
        }
        #expect(reqEvent["sessionId"]?.stringValue == sessionId)
        #expect(reqEvent["params"]?["requestId"]?.stringValue == "req-1")
        #expect(reqEvent["params"]?["request"]?["url"]?.stringValue == "https://example.org/data.json")

        await backend.emit(
            .dialogOpening(
                targetId: "page-1",
                dialog: AutomationDialog(
                    kind: .confirm,
                    message: "Proceed?",
                    url: "https://example.org/"
                )
            )
        )
        let dialogEvent = await client.waitForMessage {
            $0["method"]?.stringValue == "Page.javascriptDialogOpening"
        }
        #expect(dialogEvent["sessionId"]?.stringValue == sessionId)
        #expect(dialogEvent["params"]?["type"]?.stringValue == "confirm")
        #expect(dialogEvent["params"]?["message"]?.stringValue == "Proceed?")

        let newTarget = AutomationTargetInfo(
            id: "page-99",
            type: "page",
            title: "Popup",
            url: "https://example.org/popup"
        )
        await backend.emit(.targetCreated(newTarget))
        let createdEvent = await client.waitForMessage {
            $0["method"]?.stringValue == "Target.targetCreated"
                && $0["params"]?["targetInfo"]?["targetId"]?.stringValue == "page-99"
        }
        #expect(createdEvent["params"]?["targetInfo"]?["url"]?.stringValue == "https://example.org/popup")

        let autoAttachedEvent = await client.waitForMessage {
            $0["method"]?.stringValue == "Target.attachedToTarget"
                && $0["params"]?["targetInfo"]?["targetId"]?.stringValue == "page-99"
        }
        #expect(autoAttachedEvent["params"]?["sessionId"]?.stringValue != nil)
    }

    @Test func compatibilityStubsAndJsonRpcErrors() async throws {
        let backend = MockAutomationBackend()
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/browser")
        await router.clientConnected(client)

        let stubMethods = [
            "Security.enable",
            "Security.setIgnoreCertificateErrors",
            "Audits.enable",
            "Audits.disable",
            "Page.setInterceptFileChooserDialog",
            "Page.setBypassCSP",
            "Emulation.setScriptExecutionDisabled",
            "Network.setBypassServiceWorker",
            "Debugger.enable",
            "CSS.enable",
            "Overlay.enable",
            "Fetch.disable",
            "ServiceWorker.enable",
            "Inspector.enable",
        ]
        for (offset, method) in stubMethods.enumerated() {
            let resp = try await sendCommand(router, client: client, id: offset + 1, method: method)
            #expect(resp["error"] == nil)
            #expect(resp["result"]?.objectValue == [:])
        }

        let bindingResp = try await sendCommand(
            router,
            client: client,
            id: 50,
            method: "Runtime.addBinding",
            params: ["name": "__testBinding"]
        )
        #expect(bindingResp["error"] == nil)

        // Verify Page.lifecycleEvent emits 'init' before 'DOMContentLoaded'
        let pageClient = MockWebSocketClient(path: "/devtools/page/page-1")
        await router.clientConnected(pageClient)
        _ = try await sendCommand(router, client: pageClient, id: 60, method: "Page.enable")
        _ = try await sendCommand(
            router,
            client: pageClient,
            id: 61,
            method: "Page.setLifecycleEventsEnabled",
            params: ["enabled": true]
        )
        await backend.emit(
            .lifecycleEvent(
                targetId: "page-1",
                frameId: "page-1",
                loaderId: "loader-9",
                name: "DOMContentLoaded",
                timestamp: 1.5
            )
        )
        let initEvent = await pageClient.waitForMessage {
            $0["method"]?.stringValue == "Page.lifecycleEvent"
                && $0["params"]?["name"]?.stringValue == "init"
        }
        let dclEvent = await pageClient.waitForMessage {
            $0["method"]?.stringValue == "Page.lifecycleEvent"
                && $0["params"]?["name"]?.stringValue == "DOMContentLoaded"
        }
        #expect(initEvent["params"]?["loaderId"]?.stringValue == "loader-9")
        #expect(dclEvent["params"]?["loaderId"]?.stringValue == "loader-9")

        let unknownResp = try await sendCommand(
            router,
            client: client,
            id: 100,
            method: "NonExistent.command"
        )
        #expect(unknownResp["error"]?["code"]?.intValue == -32601)

        let invalidParamsResp = try await sendCommand(
            router,
            client: client,
            id: 101,
            method: "Page.navigate",
            params: ["url": 12345]
        )
        #expect(invalidParamsResp["error"]?["code"]?.intValue == -32602)

        let missingSessionResp = try await sendCommand(
            router,
            client: client,
            id: 102,
            method: "Page.reload",
            sessionId: "unknown-session"
        )
        #expect(missingSessionResp["error"]?["code"]?.intValue == -32001)
    }

    @Test func windowBoundsTargetFilteringContextsAndLifecycleHelpers() async throws {
        let backend = MockAutomationBackend(targets: [
            AutomationTargetInfo(id: "page-1", type: "page", title: "Home", url: "https://example.org/"),
            AutomationTargetInfo(
                id: "worker-1",
                type: "service_worker",
                title: "SW",
                url: "https://example.org/sw.js"
            ),
        ])
        await backend.setResponseBody(
            requestId: "req-bin",
            data: Data([0x01, 0x02, 0x03]),
            base64Encoded: true
        )
        let router = CDPRouter(backend: backend)
        let client = MockWebSocketClient(path: "/devtools/browser")
        await router.clientConnected(client)

        let filtered = try await sendCommand(
            router,
            client: client,
            id: 1,
            method: "Target.getTargets",
            params: ["filter": [["type": "page", "exclude": false]]]
        )
        #expect(filtered["result"]?["targetInfos"]?.arrayValue?.count == 1)
        #expect(filtered["result"]?["targetInfos"]?[0]?["targetId"]?.stringValue == "page-1")

        let winResp = try await sendCommand(
            router,
            client: client,
            id: 2,
            method: "Browser.getWindowForTarget",
            params: ["targetId": "page-1"]
        )
        let windowId = try #require(winResp["result"]?["windowId"]?.intValue)
        #expect(winResp["result"]?["bounds"]?["width"]?.intValue == 1280)

        _ = try await sendCommand(
            router,
            client: client,
            id: 3,
            method: "Browser.setWindowBounds",
            params: ["windowId": .int(windowId), "bounds": ["width": 1440, "height": 900]]
        )
        let updatedWin = try await sendCommand(
            router,
            client: client,
            id: 4,
            method: "Browser.getWindowBounds",
            params: ["windowId": .int(windowId)]
        )
        #expect(updatedWin["result"]?["bounds"]?["width"]?.intValue == 1440)
        #expect(updatedWin["result"]?["bounds"]?["height"]?.intValue == 900)

        let ctxCreate = try await sendCommand(
            router,
            client: client,
            id: 5,
            method: "Target.createBrowserContext"
        )
        let ctxId = try #require(ctxCreate["result"]?["browserContextId"]?.stringValue)
        let ctxList = try await sendCommand(
            router,
            client: client,
            id: 6,
            method: "Target.getBrowserContexts"
        )
        #expect(ctxList["result"]?["browserContextIds"]?.arrayValue == [.string(ctxId)])
        _ = try await sendCommand(
            router,
            client: client,
            id: 7,
            method: "Target.disposeBrowserContext",
            params: ["browserContextId": .string(ctxId)]
        )

        let frameTree = try await sendCommand(router, client: client, id: 8, method: "Page.getFrameTree")
        #expect(frameTree["result"]?["frameTree"]?["frame"]?["id"]?.stringValue == "frame-page-1")
        #expect(
            frameTree["result"]?["frameTree"]?["childFrames"]?[0]?["frame"]?["id"]?.stringValue
                == "subframe-1"
        )

        let isolated = try await sendCommand(
            router,
            client: client,
            id: 9,
            method: "Page.createIsolatedWorld",
            params: ["frameId": "frame-page-1", "worldName": "helper"]
        )
        #expect((isolated["result"]?["executionContextId"]?.intValue ?? 0) > 0)

        let history = try await sendCommand(
            router,
            client: client,
            id: 10,
            method: "Page.getNavigationHistory"
        )
        #expect(history["result"]?["currentIndex"]?.intValue == 1)
        #expect(history["result"]?["entries"]?.arrayValue?.count == 2)

        _ = try await sendCommand(
            router,
            client: client,
            id: 11,
            method: "Page.handleJavaScriptDialog",
            params: ["accept": true, "promptText": "yes"]
        )
        let dialogAction = await backend.lastDialogAction
        #expect(dialogAction?.accept == true)
        #expect(dialogAction?.promptText == "yes")

        let bodyResp = try await sendCommand(
            router,
            client: client,
            id: 12,
            method: "Network.getResponseBody",
            params: ["requestId": "req-bin"]
        )
        #expect(bodyResp["result"]?["base64Encoded"]?.boolValue == true)
        #expect(
            Data(base64Encoded: bodyResp["result"]?["body"]?.stringValue ?? "") == Data([0x01, 0x02, 0x03])
        )
    }
}
