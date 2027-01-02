import Foundation
import Web

/// Browser-agnostic automation contract implemented by both `HeadlessBrowserHost`
/// (in `Sources/Automation/Core/`) and the live AppKit `BrowserAutomationAdapter`
/// (in `Sources/Browser/Automation/`). Both CDP and WebDriver BiDi routers operate
/// solely against this protocol.
public protocol AutomationBackend: Sendable {
    var browserName: String { get }
    var browserVersion: String { get }
    var userAgent: String { get }

    /// Broadcast stream of target, lifecycle, console, network, and dialog events.
    func events() async -> AsyncStream<AutomationEvent>
    /// A client wants the requests of this page. Pages that a client navigates report them anyway.
    func observeNetwork(targetId: String) async throws

    // MARK: Targets & Contexts
    func listTargets() async -> [AutomationTargetInfo]
    func createTarget(url: String, width: Int?, height: Int?, userContextId: String?) async throws
        -> AutomationTargetInfo
    func closeTarget(_ targetId: String) async throws
    func activateTarget(_ targetId: String) async throws
    func listUserContexts() async -> [String]
    func createUserContext() async throws -> String
    func removeUserContext(_ id: String) async throws
    func closeBrowser() async

    // MARK: Navigation & Frames
    func navigate(
        targetId: String,
        url: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil
    ) async throws -> AutomationNavigateResult
    func reload(targetId: String, ignoreCache: Bool) async throws
    func stopLoading(targetId: String) async throws
    func navigationHistory(targetId: String) async throws -> AutomationNavigationHistory
    func navigateToHistoryEntry(targetId: String, entryId: Int) async throws
    func traverseHistory(targetId: String, delta: Int) async throws
    func frameTree(targetId: String) async throws -> AutomationFrameInfo

    // MARK: Downloads
    /// Turns ad blocking on or off in every tab until the browser quits.
    func setAdBlockingEnabled(_ isEnabled: Bool) async throws
    /// Without a context the behavior holds for every context that has none of its own. Without a
    /// `behavior` an earlier choice ends.
    func setDownloadBehavior(_ behavior: AutomationDownloadBehavior?, userContextId: String?) async throws
    func cancelDownload(_ id: String) async throws

    // MARK: Layout, Screenshots & Window Bounds
    func layoutMetrics(targetId: String) async throws -> AutomationLayoutMetrics
    func captureScreenshot(targetId: String, options: AutomationScreenshotOptions) async throws -> Data
    func getWindowBounds(targetId: String) async throws -> AutomationWindowBounds
    func setWindowBounds(targetId: String, bounds: AutomationWindowBounds) async throws

    // MARK: Runtime & Preload Scripts
    func evaluate(
        targetId: String,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult

    func callFunctionOn(
        targetId: String,
        frameId: String?,
        functionDeclaration: String,
        objectId: String?,
        arguments: [AutomationCallArgument],
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult

    func getProperties(targetId: String, objectId: String, ownProperties: Bool) async throws
        -> [AutomationPropertyDescriptor]
    func releaseObject(targetId: String, objectId: String) async throws
    func releaseObjectGroup(targetId: String, objectGroup: String) async throws
    func addPreloadScript(targetId: String?, source: String) async throws -> String
    func removePreloadScript(identifier: String) async throws

    // MARK: DOM
    func getDocument(targetId: String, depth: Int, pierce: Bool) async throws -> AutomationDOMNode
    func describeNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        depth: Int,
        pierce: Bool
    ) async throws -> AutomationDOMNode
    func querySelector(targetId: String, nodeId: Int, selector: String) async throws -> Int?
    func querySelectorAll(targetId: String, nodeId: Int, selector: String) async throws -> [Int]
    func locateNodes(
        targetId: String,
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) async throws -> [AutomationRemoteObject]
    func getOuterHTML(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> String
    func setOuterHTML(targetId: String, nodeId: Int, outerHTML: String) async throws
    func getAttributes(targetId: String, nodeId: Int) async throws -> [String]
    func setAttributeValue(targetId: String, nodeId: Int, name: String, value: String) async throws
    func removeAttribute(targetId: String, nodeId: Int, name: String) async throws
    func getBoxModel(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> AutomationBoxModel
    func getContentQuads(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> [[Double]]
    func resolveNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectGroup: String?) async throws
        -> AutomationRemoteObject
    func requestNode(targetId: String, objectId: String) async throws -> Int
    func focusNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
    func scrollIntoViewIfNeeded(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?)
        async throws
    func setFileInputFiles(
        targetId: String,
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws
    func nodeForLocation(targetId: String, x: Int, y: Int) async throws -> (
        backendNodeId: Int, frameId: String, nodeId: Int?
    )?

    // MARK: Accessibility
    func getFullAXTree(targetId: String, depth: Int?, frameId: String?) async throws -> [AutomationAXNode]
    func getPartialAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) async throws -> [AutomationAXNode]
    func queryAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) async throws -> [AutomationAXNode]

    // MARK: Input
    func dispatchMouseEvent(targetId: String, event: AutomationMouseEvent) async throws
    func dispatchKeyEvent(targetId: String, event: AutomationKeyEvent) async throws
    func insertText(targetId: String, text: String) async throws

    // MARK: Emulation, Network & Cookies
    func setViewport(targetId: String, override: AutomationViewportOverride?) async throws
    func setEmulatedMedia(targetId: String, media: AutomationEmulatedMedia) async throws
    func setUserAgent(targetId: String, userAgent: String, acceptLanguage: String?, platform: String?)
        async throws
    func setTouchEnabled(targetId: String, enabled: Bool) async throws
    func setGeolocation(targetId: String, geolocation: AutomationGeolocation?) async throws
    /// Answers a permission for `origin`, or for every origin when it is nil, in place of a prompt.
    func setPermission(_ permission: AutomationPermission, to state: ScriptPermissionState) async throws
    /// Forgets every answer set through `setPermission`.
    func resetPermissions() async throws
    func setOffline(targetId: String, offline: Bool) async throws
    func setCacheDisabled(targetId: String, disabled: Bool) async throws
    func setExtraHTTPHeaders(targetId: String, headers: [String: String]) async throws
    func setBlockedURLs(targetId: String, patterns: [String]) async throws
    func getCookies(targetId: String?, urls: [String]?) async throws -> [AutomationCookie]
    func setCookie(targetId: String?, cookie: AutomationCookie, url: String?) async throws
    func deleteCookies(targetId: String?, name: String, url: String?, domain: String?, path: String?)
        async throws
    func clearCookies(targetId: String?) async throws
    func getResponseBody(targetId: String, requestId: String) async throws -> (
        body: Data, base64Encoded: Bool
    )

    // MARK: Dialogs
    func handleDialog(targetId: String, accept: Bool, promptText: String?) async throws
}

// MARK: - Default implementations for optional overrides

extension AutomationBackend {
    public var browserName: String { "Browser" }
    public var browserVersion: String { "0.1.0" }

    public func observeNetwork(targetId: String) async throws {}
    public func listUserContexts() async -> [String] { ["default"] }
    public func createUserContext() async throws -> String {
        throw AutomationError.unsupported("createUserContext")
    }
    public func removeUserContext(_ id: String) async throws {
        throw AutomationError.unsupported("removeUserContext")
    }
    public func closeBrowser() async {}

    public func getWindowBounds(targetId: String) async throws -> AutomationWindowBounds {
        let metrics = try await layoutMetrics(targetId: targetId)
        return AutomationWindowBounds(
            width: Int(metrics.viewportWidth.rounded()),
            height: Int(metrics.viewportHeight.rounded())
        )
    }

    public func setWindowBounds(targetId: String, bounds: AutomationWindowBounds) async throws {
        try await setViewport(
            targetId: targetId,
            override: AutomationViewportOverride(width: bounds.width, height: bounds.height)
        )
    }

    public func setTouchEnabled(targetId: String, enabled: Bool) async throws {}
    public func setGeolocation(targetId: String, geolocation: AutomationGeolocation?) async throws {}
    public func setPermission(_ name: String, to state: ScriptPermissionState, origin: String?) async throws {
        try await setPermission(AutomationPermission(name, origin: origin), to: state)
    }
    public func setPermission(_ permission: AutomationPermission, to state: ScriptPermissionState)
        async throws
    {}
    public func resetPermissions() async throws {}
}
