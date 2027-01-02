import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import ImageIO
import Layout
import Networking
import Rendering
import Synchronization
import UniformTypeIdentifiers
import Web

// MARK: - Event Bus & Dialog Coordinator

/// Thread-safe event broadcaster for `AutomationEvent` subscribers.
final class AutomationEventBus: Sendable {
    private struct State {
        var listeners: [UUID: AsyncStream<AutomationEvent>.Continuation] = [:]
        var closed = false
    }

    private let state = Mutex(State())

    var hasSubscribers: Bool {
        state.withLock { !$0.listeners.isEmpty }
    }

    func subscribe() -> AsyncStream<AutomationEvent> {
        let (stream, continuation) = AsyncStream<AutomationEvent>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
        }
        let open = state.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.listeners[id] = continuation
            return true
        }
        if !open { continuation.finish() }
        return stream
    }

    func emit(_ event: AutomationEvent) {
        let listeners = state.withLock { Array($0.listeners.values) }
        for listener in listeners {
            listener.yield(event)
        }
    }

    func close() {
        let listeners = state.withLock { state -> [AsyncStream<AutomationEvent>.Continuation] in
            state.closed = true
            let all = Array(state.listeners.values)
            state.listeners.removeAll()
            return all
        }
        for listener in listeners {
            listener.finish()
        }
    }
}

/// Coordinates synchronous JS `alert`/`confirm`/`prompt` calls with async `handleDialog`
/// commands without deadlocking when no automation listener handles the dialog.
final class DialogCoordinator: Sendable {
    private final class PendingDialog: Sendable {
        let semaphore = DispatchSemaphore(value: 0)
        private let result = Mutex<PageDialogResponse?>(nil)

        func complete(with response: PageDialogResponse) {
            let shouldSignal = result.withLock { current -> Bool in
                guard current == nil else { return false }
                current = response
                return true
            }
            if shouldSignal { semaphore.signal() }
        }

        func takeResult() -> PageDialogResponse? {
            result.withLock { $0 }
        }
    }

    private let pending = Mutex<[String: PendingDialog]>([:])
    private let timeout: Duration

    init(timeout: Duration) {
        self.timeout = timeout
    }

    func present(
        targetId: String,
        request: PageDialogRequest,
        eventBus: AutomationEventBus
    ) -> PageDialogResponse {
        let kind: AutomationDialog.Kind =
            switch request.kind {
            case .alert: .alert
            case .confirm: .confirm
            case .prompt: .prompt
            case .beforeunload: .beforeunload
            }
        let dialog = AutomationDialog(
            kind: kind,
            message: request.message,
            defaultPrompt: request.defaultPrompt,
            url: request.url
        )
        // If nobody is observing events, dismiss immediately with safe defaults so
        // headless scripts never stall waiting for a dialog handler.
        guard eventBus.hasSubscribers else {
            eventBus.emit(.dialogOpening(targetId: targetId, dialog: dialog))
            // A document that nobody answers for must not block its own navigation.
            let accepted = request.kind == .beforeunload
            let fallback = PageDialogResponse(accept: accepted, promptText: nil)
            eventBus.emit(.dialogClosed(targetId: targetId, accepted: accepted, userInput: nil))
            return fallback
        }

        let box = PendingDialog()
        let previous = pending.withLock { map -> PendingDialog? in
            let old = map[targetId]
            map[targetId] = box
            return old
        }
        previous?.complete(with: PageDialogResponse(accept: false, promptText: nil))

        // Emit after registering so clients reacting immediately with handleDialog find it.
        eventBus.emit(.dialogOpening(targetId: targetId, dialog: dialog))

        let nanos = Self.nanoseconds(from: timeout)
        _ = box.semaphore.wait(timeout: .now() + .nanoseconds(nanos))

        pending.withLock { map in
            if map[targetId] === box {
                map.removeValue(forKey: targetId)
            }
        }
        let response = box.takeResult() ?? PageDialogResponse(accept: request.kind == .beforeunload)
        eventBus.emit(
            .dialogClosed(
                targetId: targetId,
                accepted: response.accept,
                userInput: response.promptText
            )
        )
        return response
    }

    func resolve(targetId: String, accept: Bool, promptText: String?) throws {
        let box = pending.withLock { $0.removeValue(forKey: targetId) }
        guard let box else { throw AutomationError.dialogNotOpen }
        box.complete(with: PageDialogResponse(accept: accept, promptText: promptText))
    }

    func cancel(targetId: String) {
        if let box = pending.withLock({ $0.removeValue(forKey: targetId) }) {
            box.complete(with: PageDialogResponse(accept: false, promptText: nil))
        }
    }

    func cancelAll() {
        let all = pending.withLock { map -> [PendingDialog] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for box in all {
            box.complete(with: PageDialogResponse(accept: false, promptText: nil))
        }
    }

    private static func nanoseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let fromSeconds = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !fromSeconds.overflow else { return Int.max }
        let total = fromSeconds.partialValue + (attoseconds / 1_000_000_000)
        return Int(clamping: max(0, total))
    }
}

// MARK: - HeadlessBrowserHost

/// Production headless `AutomationBackend` hosting `Page`, `BrowserSession`,
/// `LayoutEngine`, `SoftwareRenderer`, and `NodeRegistry` across isolated user contexts
/// and tabs. All `Page` work executes on `DocumentExecutor.shared` via per-target
/// `DocumentExecutor.Serial` executors.
public actor HeadlessBrowserHost: AutomationBackend {
    /// Pluggable accessibility tree builder invoked on the target's `DocumentExecutor`
    /// with access to the live `Page`, its `NodeRegistry`, and the owning `frameId`.
    public typealias AXTreeProvider = @Sendable (Page, NodeRegistry, String) -> [AutomationAXNode]

    public nonisolated var browserName: String { "Browser" }
    public nonisolated var browserVersion: String { "0.1.0" }
    public nonisolated var userAgent: String { BrowserSession.userAgent }

    private let defaultViewport: CGSize
    private let sessionFactory: @Sendable () -> BrowserSession
    private let setAdBlocking: @Sendable (Bool) async -> Void
    private let mediaCaptureFactory: @Sendable () -> (any ScriptMediaCaptureProvider)?
    /// The permission answers the client set. Every page of every target asks here.
    private let permissions = AutomationPermissions()
    private let axTreeProvider: AXTreeProvider?
    private nonisolated let eventBus = AutomationEventBus()
    private nonisolated let dialogs: DialogCoordinator
    private nonisolated let downloads: HeadlessDownloads

    private var userContexts: [String: BrowserSession] = [:]
    private var userContextOrder: [String] = []
    private var nextContextID = 1

    private var targets: [String: HeadlessTarget] = [:]
    private var targetOrder: [String] = []
    private var nextTargetID = 1
    private var activeTarget: HeadlessTarget? {
        didSet {
            guard oldValue !== activeTarget else { return }
            oldValue?.visibility.focused = false
            activeTarget?.visibility.focused = true
        }
    }

    private var globalPreloadScripts: [(id: String, source: String)] = []
    private var nextPreloadID = 1

    public init(
        defaultViewport: CGSize = CGSize(width: 1280, height: 800),
        dialogTimeout: Duration = .seconds(5),
        defaultSession: BrowserSession? = nil,
        downloadFolder: URL = .downloadsDirectory,
        sessionFactory: @escaping @Sendable () -> BrowserSession = { BrowserSession() },
        setAdBlocking: @escaping @Sendable (Bool) async -> Void = { _ in },
        mediaCaptureFactory: @escaping @Sendable () -> (any ScriptMediaCaptureProvider)? = { nil },
        axTreeProvider: AXTreeProvider? = nil
    ) {
        self.defaultViewport = defaultViewport
        self.sessionFactory = sessionFactory
        self.setAdBlocking = setAdBlocking
        self.mediaCaptureFactory = mediaCaptureFactory
        self.axTreeProvider = axTreeProvider
        self.dialogs = DialogCoordinator(timeout: dialogTimeout)
        downloads = HeadlessDownloads(folder: downloadFolder, eventBus: eventBus)
        userContexts["default"] = defaultSession ?? sessionFactory()
        userContextOrder = ["default"]
    }

    public func events() async -> AsyncStream<AutomationEvent> {
        eventBus.subscribe()
    }

    // MARK: - Targets & Contexts

    public func listTargets() async -> [AutomationTargetInfo] {
        var result: [AutomationTargetInfo] = []
        result.reserveCapacity(targetOrder.count)
        for id in targetOrder {
            if let target = targets[id] {
                result.append(await target.targetInfo())
            }
        }
        return result
    }

    public func createTarget(
        url: String,
        width: Int?,
        height: Int?,
        userContextId: String?
    ) async throws -> AutomationTargetInfo {
        let contextId = userContextId ?? "default"
        guard let session = userContexts[contextId] else {
            throw AutomationError.userContextNotFound(contextId)
        }
        let targetId = "target-\(nextTargetID)"
        nextTargetID += 1

        let viewport = CGSize(
            width: width.map(Double.init) ?? defaultViewport.width,
            height: height.map(Double.init) ?? defaultViewport.height
        )
        let target = HeadlessTarget(
            targetId: targetId,
            userContextId: contextId,
            session: session,
            viewport: viewport,
            eventBus: eventBus,
            dialogs: dialogs,
            mediaCapture: mediaCaptureFactory(),
            permissions: permissions,
            downloads: downloads,
            axTreeProvider: axTreeProvider
        )
        targets[targetId] = target
        targetOrder.append(targetId)
        activeTarget = target

        let initialInfo = await target.targetInfo()
        eventBus.emit(.targetCreated(initialInfo))

        let targetURL = url.isEmpty ? "about:blank" : url
        let wait: AutomationWaitUntil = targetURL.lowercased() == "about:blank" ? .interactive : .complete
        _ = try await target.navigate(
            url: targetURL,
            frameId: nil,
            waitUntil: wait,
            globalPreloads: globalPreloadScripts.map(\.source)
        )
        return await target.targetInfo()
    }

    public func closeTarget(_ targetId: String) async throws {
        guard let target = targets.removeValue(forKey: targetId) else {
            throw AutomationError.targetNotFound(targetId)
        }
        targetOrder.removeAll { $0 == targetId }
        if activeTarget === target { activeTarget = targetOrder.last.flatMap { targets[$0] } }
        dialogs.cancel(targetId: targetId)
        await target.close()
        eventBus.emit(.targetDestroyed(targetId: targetId))
    }

    public func activateTarget(_ targetId: String) async throws {
        guard let target = targets[targetId] else {
            throw AutomationError.targetNotFound(targetId)
        }
        activeTarget = target
        await target.activate()
    }

    public func listUserContexts() async -> [String] {
        userContextOrder
    }

    public func createUserContext() async throws -> String {
        let id = "context-\(nextContextID)"
        nextContextID += 1
        userContexts[id] = sessionFactory()
        userContextOrder.append(id)
        return id
    }

    public func removeUserContext(_ id: String) async throws {
        guard id != "default" else {
            throw AutomationError.invalidParams("Cannot remove default user context")
        }
        guard userContexts.removeValue(forKey: id) != nil else {
            throw AutomationError.userContextNotFound(id)
        }
        userContextOrder.removeAll { $0 == id }
        try await downloads.setBehavior(nil, for: id)
        let ownedTargets = targetOrder.filter { targets[$0]?.userContextId == id }
        for targetId in ownedTargets {
            try? await closeTarget(targetId)
        }
    }

    public func closeBrowser() async {
        dialogs.cancelAll()
        activeTarget = nil
        let ids = targetOrder
        for id in ids {
            if let target = targets.removeValue(forKey: id) {
                await target.close()
                eventBus.emit(.targetDestroyed(targetId: id))
            }
        }
        targetOrder.removeAll()
        await downloads.close()
        eventBus.close()
    }

    // MARK: - Downloads

    public func setDownloadBehavior(
        _ behavior: AutomationDownloadBehavior?,
        userContextId: String?
    ) async throws {
        if let userContextId, behavior != nil, userContexts[userContextId] == nil {
            throw AutomationError.userContextNotFound(userContextId)
        }
        try await downloads.setBehavior(behavior, for: userContextId)
    }

    public func cancelDownload(_ id: String) async throws { try await downloads.cancel(id) }

    public func setAdBlockingEnabled(_ isEnabled: Bool) async throws { await setAdBlocking(isEnabled) }

    // MARK: - Navigation & Frames

    public func navigate(
        targetId: String,
        url: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil
    ) async throws -> AutomationNavigateResult {
        let target = try requireTarget(targetId)
        return try await target.navigate(
            url: url,
            frameId: frameId,
            waitUntil: waitUntil,
            globalPreloads: globalPreloadScripts.map(\.source)
        )
    }

    public func reload(targetId: String, ignoreCache: Bool) async throws {
        let target = try requireTarget(targetId)
        try await target.reload(
            ignoreCache: ignoreCache,
            globalPreloads: globalPreloadScripts.map(\.source)
        )
    }

    public func stopLoading(targetId: String) async throws {
        let target = try requireTarget(targetId)
        await target.stopLoading()
    }

    public func navigationHistory(targetId: String) async throws -> AutomationNavigationHistory {
        let target = try requireTarget(targetId)
        return await target.navigationHistory()
    }

    public func navigateToHistoryEntry(targetId: String, entryId: Int) async throws {
        let target = try requireTarget(targetId)
        try await target.navigateToHistoryEntry(
            entryId: entryId,
            globalPreloads: globalPreloadScripts.map(\.source)
        )
    }

    public func traverseHistory(targetId: String, delta: Int) async throws {
        let target = try requireTarget(targetId)
        try await target.traverseHistory(
            delta: delta,
            globalPreloads: globalPreloadScripts.map(\.source)
        )
    }

    public func frameTree(targetId: String) async throws -> AutomationFrameInfo {
        let target = try requireTarget(targetId)
        return await target.frameTree()
    }

    // MARK: - Layout, Screenshots & Window Bounds

    public func layoutMetrics(targetId: String) async throws -> AutomationLayoutMetrics {
        let target = try requireTarget(targetId)
        return try await target.layoutMetrics()
    }

    public func captureScreenshot(
        targetId: String,
        options: AutomationScreenshotOptions
    ) async throws -> Data {
        let target = try requireTarget(targetId)
        return try await target.captureScreenshot(options: options)
    }

    public func getWindowBounds(targetId: String) async throws -> AutomationWindowBounds {
        let target = try requireTarget(targetId)
        return await target.getWindowBounds()
    }

    public func setWindowBounds(targetId: String, bounds: AutomationWindowBounds) async throws {
        let target = try requireTarget(targetId)
        await target.setWindowBounds(bounds)
    }

    // MARK: - Runtime & Preload Scripts

    public func evaluate(
        targetId: String,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        let target = try requireTarget(targetId)
        return try await target.evaluate(
            frameId: frameId,
            expression: expression,
            awaitPromise: awaitPromise,
            returnByValue: returnByValue,
            objectGroup: objectGroup
        )
    }

    public func callFunctionOn(
        targetId: String,
        frameId: String?,
        functionDeclaration: String,
        objectId: String?,
        arguments: [AutomationCallArgument],
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        let target = try requireTarget(targetId)
        return try await target.callFunctionOn(
            frameId: frameId,
            functionDeclaration: functionDeclaration,
            objectId: objectId,
            arguments: arguments,
            awaitPromise: awaitPromise,
            returnByValue: returnByValue,
            objectGroup: objectGroup
        )
    }

    public func getProperties(
        targetId: String,
        objectId: String,
        ownProperties: Bool
    ) async throws -> [AutomationPropertyDescriptor] {
        let target = try requireTarget(targetId)
        return try await target.getProperties(objectId: objectId, ownProperties: ownProperties)
    }

    public func releaseObject(targetId: String, objectId: String) async throws {
        let target = try requireTarget(targetId)
        await target.releaseObject(objectId: objectId)
    }

    public func releaseObjectGroup(targetId: String, objectGroup: String) async throws {
        let target = try requireTarget(targetId)
        await target.releaseObjectGroup(objectGroup: objectGroup)
    }

    public func addPreloadScript(targetId: String?, source: String) async throws -> String {
        let id = "preload-\(nextPreloadID)"
        nextPreloadID += 1
        if let targetId {
            let target = try requireTarget(targetId)
            await target.addPreloadScript(id: id, source: source)
        } else {
            globalPreloadScripts.append((id: id, source: source))
        }
        return id
    }

    public func removePreloadScript(identifier: String) async throws {
        if let idx = globalPreloadScripts.firstIndex(where: { $0.id == identifier }) {
            globalPreloadScripts.remove(at: idx)
            return
        }
        for target in targets.values {
            if await target.removePreloadScript(id: identifier) {
                return
            }
        }
    }

    // MARK: - DOM

    public func getDocument(targetId: String, depth: Int, pierce: Bool) async throws -> AutomationDOMNode {
        let target = try requireTarget(targetId)
        return try await target.getDocument(depth: depth, pierce: pierce)
    }

    public func describeNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        depth: Int,
        pierce: Bool
    ) async throws -> AutomationDOMNode {
        let target = try requireTarget(targetId)
        return try await target.describeNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId,
            depth: depth,
            pierce: pierce
        )
    }

    public func querySelector(targetId: String, nodeId: Int, selector: String) async throws -> Int? {
        let target = try requireTarget(targetId)
        return try await target.querySelector(nodeId: nodeId, selector: selector)
    }

    public func querySelectorAll(targetId: String, nodeId: Int, selector: String) async throws -> [Int] {
        let target = try requireTarget(targetId)
        return try await target.querySelectorAll(nodeId: nodeId, selector: selector)
    }

    public func locateNodes(
        targetId: String,
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) async throws -> [AutomationRemoteObject] {
        let target = try requireTarget(targetId)
        return try await target.locateNodes(
            frameId: frameId,
            locator: locator,
            maxNodeCount: maxNodeCount,
            startNodeIds: startNodeIds
        )
    }

    public func getOuterHTML(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> String {
        let target = try requireTarget(targetId)
        return try await target.getOuterHTML(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    public func setOuterHTML(targetId: String, nodeId: Int, outerHTML: String) async throws {
        let target = try requireTarget(targetId)
        try await target.setOuterHTML(nodeId: nodeId, outerHTML: outerHTML)
    }

    public func getAttributes(targetId: String, nodeId: Int) async throws -> [String] {
        let target = try requireTarget(targetId)
        return try await target.getAttributes(nodeId: nodeId)
    }

    public func setAttributeValue(
        targetId: String,
        nodeId: Int,
        name: String,
        value: String
    ) async throws {
        let target = try requireTarget(targetId)
        try await target.setAttributeValue(nodeId: nodeId, name: name, value: value)
    }

    public func removeAttribute(targetId: String, nodeId: Int, name: String) async throws {
        let target = try requireTarget(targetId)
        try await target.removeAttribute(nodeId: nodeId, name: name)
    }

    public func getBoxModel(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> AutomationBoxModel {
        let target = try requireTarget(targetId)
        return try await target.getBoxModel(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    public func getContentQuads(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> [[Double]] {
        let target = try requireTarget(targetId)
        return try await target.getContentQuads(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    public func resolveNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectGroup: String?
    ) async throws -> AutomationRemoteObject {
        let target = try requireTarget(targetId)
        return try await target.resolveNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectGroup: objectGroup
        )
    }

    public func requestNode(targetId: String, objectId: String) async throws -> Int {
        let target = try requireTarget(targetId)
        return try await target.requestNode(objectId: objectId)
    }

    public func focusNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        let target = try requireTarget(targetId)
        try await target.focusNode(nodeId: nodeId, backendNodeId: backendNodeId, objectId: objectId)
    }

    public func scrollIntoViewIfNeeded(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        let target = try requireTarget(targetId)
        try await target.scrollIntoViewIfNeeded(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    public func setFileInputFiles(
        targetId: String,
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        let target = try requireTarget(targetId)
        try await target.setFileInputFiles(
            files: files,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    public func nodeForLocation(
        targetId: String,
        x: Int,
        y: Int
    ) async throws -> (backendNodeId: Int, frameId: String, nodeId: Int?)? {
        let target = try requireTarget(targetId)
        return try await target.nodeForLocation(x: x, y: y)
    }

    // MARK: - Accessibility

    public func getFullAXTree(
        targetId: String,
        depth: Int?,
        frameId: String?
    ) async throws -> [AutomationAXNode] {
        let target = try requireTarget(targetId)
        return try await target.getFullAXTree(depth: depth, frameId: frameId)
    }

    public func getPartialAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) async throws -> [AutomationAXNode] {
        let target = try requireTarget(targetId)
        return try await target.getPartialAXTree(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId,
            fetchRelatives: fetchRelatives
        )
    }

    public func queryAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) async throws -> [AutomationAXNode] {
        let target = try requireTarget(targetId)
        return try await target.queryAXTree(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId,
            accessibleName: accessibleName,
            role: role
        )
    }

    // MARK: - Input

    public func dispatchMouseEvent(targetId: String, event: AutomationMouseEvent) async throws {
        let target = try requireTarget(targetId)
        try await target.dispatchMouseEvent(
            event,
            globalPreloads: globalPreloadScripts.map(\.source)
        )
    }

    public func dispatchKeyEvent(targetId: String, event: AutomationKeyEvent) async throws {
        let target = try requireTarget(targetId)
        try await target.dispatchKeyEvent(
            event,
            globalPreloads: globalPreloadScripts.map(\.source)
        )
    }

    public func insertText(targetId: String, text: String) async throws {
        let target = try requireTarget(targetId)
        try await target.insertText(text)
    }

    // MARK: - Emulation, Network & Cookies

    public func setViewport(targetId: String, override: AutomationViewportOverride?) async throws {
        let target = try requireTarget(targetId)
        await target.setViewport(override, defaultViewport: defaultViewport)
    }

    public func setEmulatedMedia(targetId: String, media: AutomationEmulatedMedia) async throws {
        let target = try requireTarget(targetId)
        await target.setEmulatedMedia(media)
    }

    public func setUserAgent(
        targetId: String,
        userAgent: String,
        acceptLanguage: String?,
        platform: String?
    ) async throws {
        let target = try requireTarget(targetId)
        await target.setUserAgent(userAgent, acceptLanguage: acceptLanguage, platform: platform)
    }

    public func setTouchEnabled(targetId: String, enabled: Bool) async throws {
        let target = try requireTarget(targetId)
        await target.setTouchEnabled(enabled)
    }

    public func setGeolocation(targetId: String, geolocation: AutomationGeolocation?) async throws {
        let target = try requireTarget(targetId)
        await target.setGeolocation(geolocation)
    }

    public func setPermission(_ permission: AutomationPermission, to state: ScriptPermissionState)
        async throws
    {
        permissions.set(permission, to: state)
    }

    public func resetPermissions() async throws {
        permissions.reset()
    }

    public func setOffline(targetId: String, offline: Bool) async throws {
        let target = try requireTarget(targetId)
        await target.setOffline(offline)
    }

    public func setCacheDisabled(targetId: String, disabled: Bool) async throws {
        let target = try requireTarget(targetId)
        await target.setCacheDisabled(disabled)
    }

    public func setExtraHTTPHeaders(targetId: String, headers: [String: String]) async throws {
        let target = try requireTarget(targetId)
        await target.setExtraHTTPHeaders(headers)
    }

    public func setBlockedURLs(targetId: String, patterns: [String]) async throws {
        let target = try requireTarget(targetId)
        await target.setBlockedURLs(patterns)
    }

    public func getCookies(targetId: String?, urls: [String]?) async throws -> [AutomationCookie] {
        let session = try resolveSession(for: targetId)
        let parsedURLs: [URL]?
        if let urls {
            parsedURLs = urls.compactMap(URL.init(string:))
        } else {
            parsedURLs = nil
        }
        return await session.allCookies(matching: parsedURLs).map(Self.automationCookie(from:))
    }

    public func setCookie(targetId: String?, cookie: AutomationCookie, url: String?) async throws {
        let session = try resolveSession(for: targetId)
        let parsedURL = url.flatMap(URL.init(string:))
        await session.setCookie(Self.sessionCookie(from: cookie), url: parsedURL)
    }

    public func deleteCookies(
        targetId: String?,
        name: String,
        url: String?,
        domain: String?,
        path: String?
    ) async throws {
        let session = try resolveSession(for: targetId)
        let parsedURL = url.flatMap(URL.init(string:))
        await session.deleteCookies(name: name, domain: domain, path: path, url: parsedURL)
    }

    public func clearCookies(targetId: String?) async throws {
        let session = try resolveSession(for: targetId)
        await session.clearCookies()
    }

    public func getResponseBody(
        targetId: String,
        requestId: String
    ) async throws -> (body: Data, base64Encoded: Bool) {
        let target = try requireTarget(targetId)
        return try await target.getResponseBody(requestId: requestId)
    }

    // MARK: - Dialogs

    public nonisolated func handleDialog(
        targetId: String,
        accept: Bool,
        promptText: String?
    ) async throws {
        try dialogs.resolve(targetId: targetId, accept: accept, promptText: promptText)
    }

    // MARK: - Helpers

    private func requireTarget(_ targetId: String) throws -> HeadlessTarget {
        guard let target = targets[targetId] else {
            throw AutomationError.targetNotFound(targetId)
        }
        return target
    }

    private func resolveSession(for targetId: String?) throws -> BrowserSession {
        if let targetId {
            if let context = userContexts[targetId] { return context }
            return try requireTarget(targetId).session
        }
        if let defaultSession = userContexts["default"] {
            return defaultSession
        }
        throw AutomationError.internalError("Default user context missing")
    }

    private static func automationCookie(from cookie: SessionCookie) -> AutomationCookie {
        AutomationCookie(
            name: cookie.name,
            value: cookie.value,
            domain: cookie.domain,
            path: cookie.path,
            expires: cookie.expires?.timeIntervalSince1970 ?? -1,
            httpOnly: cookie.httpOnly,
            secure: cookie.secure,
            session: cookie.expires == nil,
            sameSite: cookie.sameSite
        )
    }

    private static func sessionCookie(from cookie: AutomationCookie) -> SessionCookie {
        let expiresDate: Date? =
            (!cookie.session && cookie.expires >= 0)
            ? Date(timeIntervalSince1970: cookie.expires) : nil
        return SessionCookie(
            name: cookie.name,
            value: cookie.value,
            domain: cookie.domain,
            path: cookie.path,
            expires: expiresDate,
            httpOnly: cookie.httpOnly,
            secure: cookie.secure,
            sameSite: cookie.sameSite ?? "Lax",
            hostOnly: !cookie.domain.hasPrefix(".")
        )
    }
}

// MARK: - Per-Target Document Actor

/// Owns a single tab's `Page`, `NodeRegistry`, `NetworkLog`, viewport, history, and
/// forwarding tasks. Runs exclusively on `DocumentExecutor.Serial` (backed by
/// `DocumentExecutor.shared` 8 MB stack threads) so all non-Sendable DOM/JS/Layout state
/// stays strictly isolated.
private actor HeadlessTarget {
    private let executor = DocumentExecutor.Serial()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    nonisolated let targetId: String
    nonisolated let userContextId: String
    nonisolated let session: BrowserSession
    nonisolated let visibility = Page.Visibility()
    private let networkLog = NetworkLog()
    private let eventBus: AutomationEventBus
    private let dialogs: DialogCoordinator
    private let mediaCapture: (any ScriptMediaCaptureProvider)?
    private let permissions: any ScriptPermissionProvider
    private let downloads: HeadlessDownloads
    private let axTreeProvider: HeadlessBrowserHost.AXTreeProvider?

    private var page: Page?
    private var nodeRegistry = NodeRegistry()
    private var viewport: CGSize
    private var scale: Double = 1
    private var mobile = false
    private var touchEnabled = false
    private var scrollOffset: Double = 0
    private var windowBounds: AutomationWindowBounds

    private static let standardPreferences = ClientHintPreferences(
        dark: false,
        reducedMotion: false,
        reducedTransparency: false
    )
    private var preferences = standardPreferences
    private var emulatedMediaType: String?
    private var userAgentOverride: String?
    private var acceptLanguageOverride: String?
    private var platformOverride: String?
    private var offline = false
    private var geolocation: PageGeolocationOverride?

    private var targetPreloadScripts: [(id: String, source: String)] = []
    private var historyEntries: [AutomationNavigationEntry] = []
    private var historyIndex: Int = -1
    private var nextHistoryEntryID = 1
    private var nextLoaderID = 1
    private var currentLoaderID = "loader-1"
    private var nextContextID = 1
    private var currentContextID: Int?
    private var childFrameIDs: [ObjectIdentifier: String] = [:]
    private var nextChildFrameID = 1

    private var activeLoadTask: Task<URL, Error>?
    private var waitingForResponse = false
    /// Navigations and a close that wait for their turn. A script must not hold them up with a
    /// promise that never settles.
    private var pendingReplacements = 0
    private var consoleTask: Task<Void, Never>?
    private var networkTask: Task<Void, Never>?
    // ClientGeometry refers weakly to the host's last paint. Keep it alive
    // across turns so the next script read can use the published geometry.
    private var pumpLayout: LayoutEngine?
    /// Keeps documents live after automation has committed a navigation. A
    /// document can schedule timers, fetches, and child-frame commits long
    /// after the command that created it returns.
    private var documentTaskPump: Task<Void, Never>?
    private var documentTaskPumpGeneration = 0
    private var pumpRunningPageTask = false
    private var documentTaskPreloads: [String] = []
    private var documentTaskPumpWake: AsyncStream<Void>.Continuation?
    private var runsDocumentTask = false
    private var documentTaskWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        targetId: String,
        userContextId: String,
        session: BrowserSession,
        viewport: CGSize,
        eventBus: AutomationEventBus,
        dialogs: DialogCoordinator,
        mediaCapture: (any ScriptMediaCaptureProvider)?,
        permissions: any ScriptPermissionProvider,
        downloads: HeadlessDownloads,
        axTreeProvider: HeadlessBrowserHost.AXTreeProvider?
    ) {
        self.targetId = targetId
        self.userContextId = userContextId
        self.session = session
        self.viewport = viewport
        self.windowBounds = AutomationWindowBounds(
            width: Int(viewport.width.rounded()),
            height: Int(viewport.height.rounded())
        )
        self.eventBus = eventBus
        self.dialogs = dialogs
        self.mediaCapture = mediaCapture
        self.permissions = permissions
        self.downloads = downloads
        self.axTreeProvider = axTreeProvider
        self.networkLog.isRecording = true
        self.networkTask = Self.startNetworkForwarder(
            networkLog: networkLog,
            targetId: targetId,
            eventBus: eventBus
        )
    }

    func targetInfo() -> AutomationTargetInfo {
        AutomationTargetInfo(
            id: targetId,
            type: "page",
            title: page?.title ?? "",
            url: page?.url.absoluteString ?? "about:blank",
            attached: false,
            openerId: nil,
            browserContextId: userContextId
        )
    }

    func activate() {
        page?.updateVisibility(hidden: false)
    }

    func close() async {
        await beginReplacement()
        defer { endDocumentTask() }
        activeLoadTask = nil
        consoleTask?.cancel()
        consoleTask = nil
        networkTask?.cancel()
        networkTask = nil
        if let oldContext = currentContextID {
            eventBus.emit(.executionContextDestroyed(targetId: targetId, contextId: oldContext))
            currentContextID = nil
        }
        _ = page?.confirmUnload(session: session, prompting: false)
        page?.unload(session: session)
        page?.close()
        page = nil
        nodeRegistry.reset()
        childFrameIDs.removeAll()
    }

    // MARK: - Navigation

    func navigate(
        url rawURL: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil,
        globalPreloads: [String],
        historyMode: Page.AutomationHistoryMode = .push,
        source: NavigationSource = .direct
    ) async throws -> AutomationNavigateResult {
        if let frameId, frameId != targetId {
            throw AutomationError.frameNotFound(frameId)
        }
        guard let url = Self.resolveNavigationURL(rawURL) else {
            throw AutomationError.invalidParams("Invalid URL: \(rawURL)")
        }

        await beginReplacement()
        defer {
            endDocumentTask()
            signalDocumentTaskPump()
        }
        documentTaskPreloads = globalPreloads
        let loaderId = "loader-\(nextLoaderID)"
        nextLoaderID += 1
        eventBus.emit(
            .navigationStarted(
                targetId: targetId,
                frameId: targetId,
                url: url.absoluteString,
                navigationId: loaderId
            )
        )

        guard page?.confirmUnload(session: session) != false else {
            throw AutomationError.navigationFailed("Navigation canceled")
        }
        let options = makeAutomationOptions(globalPreloads: globalPreloads)
        let completion: Page.LoadCompletion =
            switch waitUntil {
            case .none, .interactive: .interactive
            case .complete: .windowLoadAfterInstallation(timeout: .seconds(30))
            }
        let layoutViewport = LayoutViewport(size: viewport, scale: scale)

        let downloadFolder = await downloads.folder(in: userContextId)
        func load(_ url: URL) async throws -> Page {
            try await Page.loadAutomationPage(
                url,
                source: source,
                session: session,
                viewport: layoutViewport,
                previousHistory: page?.history,
                historyMode: historyMode,
                preferences: preferences,
                visibility: visibility,
                downloadFolder: downloadFolder,
                networkLog: networkLog,
                mediaCapture: mediaCapture,
                permissions: permissions,
                waitingFor: completion,
                automation: options,
                progress: { phase in await self.navigationProgress(phase) }
            )
        }
        let loadedURL: URL
        do {
            let task = Task {
                let loaded: Page
                do {
                    loaded = try await load(url)
                } catch {
                    await finishResponseWait()
                    throw error
                }
                try Task.checkCancellation()
                try await commitLoadedPage(loaded, loaderId: loaderId, historyMode: historyMode)
                return loaded.url
            }
            activeLoadTask = task
            defer { activeLoadTask = nil }
            loadedURL = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let transfer as Page.DownloadStarted {
            await downloads.add(
                transfer.download,
                from: targetId,
                in: userContextId,
                navigationId: loaderId
            )
            // A new target has no document to keep.
            if page == nil, let blank = URL(string: "about:blank") {
                try await commitLoadedPage(try await load(blank), loaderId: loaderId, historyMode: .push)
            }
            return .download(frameId: targetId, loaderId: loaderId, url: url)
        } catch is CancellationError {
            throw AutomationError.navigationFailed("Navigation canceled")
        } catch {
            throw AutomationError.navigationFailed(String(describing: error))
        }

        return AutomationNavigateResult(
            frameId: targetId,
            loaderId: loaderId,
            url: loadedURL.absoluteString,
            errorText: nil
        )
    }

    private func commitLoadedPage(
        _ newPage: Page,
        loaderId: String,
        historyMode: Page.AutomationHistoryMode
    ) async throws {
        consoleTask?.cancel()
        if let oldContext = currentContextID {
            eventBus.emit(.executionContextDestroyed(targetId: targetId, contextId: oldContext))
        }
        page?.unload(session: session, replacingWith: newPage)
        page?.close()
        page = newPage
        await newPage.didInstall(session: session)
        nodeRegistry.reset()
        childFrameIDs.removeAll()
        scrollOffset = 0

        let contextId = nextContextID
        nextContextID += 1
        currentContextID = contextId

        let entry = AutomationNavigationEntry(
            id: nextHistoryEntryID,
            url: newPage.url.absoluteString,
            title: newPage.title
        )
        currentLoaderID = loaderId
        switch historyMode {
        case .push:
            nextHistoryEntryID += 1
            if historyIndex >= 0 && historyIndex + 1 < historyEntries.count {
                historyEntries.removeSubrange((historyIndex + 1)...)
            }
            historyEntries.append(entry)
            historyIndex = historyEntries.count - 1
        case .replace, .reload:
            if historyEntries.indices.contains(historyIndex) {
                let preserved = historyEntries[historyIndex].id
                historyEntries[historyIndex] = AutomationNavigationEntry(
                    id: preserved,
                    url: newPage.url.absoluteString,
                    title: newPage.title
                )
            } else {
                nextHistoryEntryID += 1
                historyEntries.append(entry)
                historyIndex = historyEntries.count - 1
            }
        case .selectIndex(let index):
            if historyEntries.indices.contains(index) {
                historyIndex = index
                let preserved = historyEntries[index].id
                historyEntries[index] = AutomationNavigationEntry(
                    id: preserved,
                    url: newPage.url.absoluteString,
                    title: newPage.title
                )
            }
        }

        let now = Date().timeIntervalSince1970
        let frame = buildFrameTree(for: newPage, id: targetId, parentId: nil, name: "")
        eventBus.emit(.frameNavigated(targetId: targetId, frame: frame))
        eventBus.emit(
            .executionContextCreated(
                targetId: targetId,
                contextId: contextId,
                frameId: targetId,
                origin: newPage.automationSecurityOrigin,
                name: ""
            )
        )
        eventBus.emit(
            .domContentLoaded(
                targetId: targetId,
                frameId: targetId,
                url: newPage.url.absoluteString,
                timestamp: now
            )
        )
        eventBus.emit(
            .lifecycleEvent(
                targetId: targetId,
                frameId: targetId,
                loaderId: loaderId,
                name: "DOMContentLoaded",
                timestamp: now
            )
        )
        consoleTask = Self.startConsoleForwarder(
            console: newPage.console,
            targetId: targetId,
            eventBus: eventBus
        )
        try await newPage.waitForInstalledLoad(session: session)
        if historyEntries.indices.contains(historyIndex), historyEntries[historyIndex].title != newPage.title
        {
            historyEntries[historyIndex] = AutomationNavigationEntry(
                id: historyEntries[historyIndex].id,
                url: newPage.url.absoluteString,
                title: newPage.title
            )
        }
        let loadedAt = Date().timeIntervalSince1970
        eventBus.emit(
            .loadEventFired(
                targetId: targetId,
                frameId: targetId,
                url: newPage.url.absoluteString,
                timestamp: loadedAt
            )
        )
        eventBus.emit(
            .lifecycleEvent(
                targetId: targetId,
                frameId: targetId,
                loaderId: loaderId,
                name: "load",
                timestamp: loadedAt
            )
        )
        eventBus.emit(.targetInfoChanged(targetInfo()))
        startDocumentTaskPump()
    }

    private func stopDocumentTaskPump() {
        documentTaskPumpGeneration &+= 1
        pumpLayout = nil
        // Supersede a sleeping pump by finishing its stream. Only interrupt
        // in-flight page work here. A navigation returned by that work can be
        // running on this very task, and owns a separately cancellable load.
        if pumpRunningPageTask { documentTaskPump?.cancel() }
        documentTaskPump = nil
        documentTaskPumpWake?.finish()
        documentTaskPumpWake = nil
    }

    private func beginDocumentTask() async {
        guard !runsDocumentTask else {
            await withCheckedContinuation { documentTaskWaiters.append($0) }
            return
        }
        runsDocumentTask = true
    }

    /// Let the current document use its normal event loop until the replacement
    /// response arrives. Reclaim the turn before the new document runs scripts.
    private func navigationProgress(_ phase: Page.LoadProgress) async {
        switch phase {
        case .requesting where page != nil && pendingReplacements == 0 && !Task.isCancelled:
            waitingForResponse = true
            endDocumentTask()
            signalDocumentTaskPump()
        case .parsed:
            await finishResponseWait()
        default: break
        }
    }

    private func finishResponseWait() async {
        guard waitingForResponse else { return }
        waitingForResponse = false
        await beginReplacement(resuming: true)
    }

    private func beginReplacement(resuming: Bool = false) async {
        stopDocumentTaskPump()
        pendingReplacements += 1
        page?.automationEndWaits()
        if !resuming { await stopLoading() }
        await beginDocumentTask()
        pendingReplacements -= 1
        if pendingReplacements == 0 { page?.automationAllowWaits() }
    }

    /// The page that a script runs in, once it is the script's turn.
    private func beginScript(in frameId: String?) async throws -> Page {
        await beginDocumentTask()
        do {
            guard pendingReplacements == 0 else {
                throw AutomationError.evaluationFailed("Execution context was destroyed.")
            }
            return try resolveFramePage(frameId)
        } catch {
            endDocumentTask()
            signalDocumentTaskPump()
            throw error
        }
    }

    private func endDocumentTask() {
        if documentTaskWaiters.isEmpty {
            runsDocumentTask = false
        } else {
            documentTaskWaiters.removeFirst().resume()
        }
    }

    private func signalDocumentTaskPump() {
        guard pendingReplacements == 0 else { return }
        if let wake = documentTaskPumpWake {
            wake.yield()
        } else {
            startDocumentTaskPump()
        }
    }

    /// Observe before reading the deadline so a completion racing with the
    /// wait either becomes visible in this turn or wakes the stream. The page
    /// owns its queues, while this host owns the persistent event-loop task.
    private func startDocumentTaskPump() {
        guard page != nil else { return }
        guard documentTaskPump == nil else {
            documentTaskPumpWake?.yield()
            return
        }
        documentTaskPumpGeneration &+= 1
        let generation = documentTaskPumpGeneration
        documentTaskPump = Task { [weak self] in
            await self?.runDocumentTaskPump(generation: generation)
        }
    }

    private func runDocumentTaskPump(generation: Int) async {
        // A replacement may have stopped this task before it got its first turn.
        guard generation == documentTaskPumpGeneration else { return }
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        documentTaskPumpWake = wake
        defer {
            wake.finish()
            if generation == documentTaskPumpGeneration {
                pumpLayout = nil
                documentTaskPump = nil
                documentTaskPumpWake = nil
            }
        }
        var iterator = signals.makeAsyncIterator()
        var nextPresentation = ContinuousClock.now

        while !Task.isCancelled, generation == documentTaskPumpGeneration {
            guard let current = page else { return }
            // A burst of messages can mutate styles faster than layout can
            // paint them. Keep each task and its microtask checkpoint, but
            // share a rendering opportunity across already due tasks.
            var deadline: ContinuousClock.Instant?
            let fetching: Bool
            let now = ContinuousClock.now
            if !runsDocumentTask, now < nextPresentation,
                let due = current.nextTaskDeadline, due <= now
            {
                deadline = due
                fetching = false
            } else {
                let needsPresentation = !runsDocumentTask && current.automationNeedsPresentation
                let deferred = needsPresentation && now < nextPresentation
                if needsPresentation, !deferred {
                    let layout = current.makeLayout(viewport: viewport, scale: scale)
                    scrollOffset =
                        current.takeRequestedScroll(in: layout, preserving: scrollOffset) ?? scrollOffset
                    current.presentAutomationFrame(layout, scroll: scrollOffset)
                    pumpLayout = layout
                    // If a frame overruns, give queued tasks at least as much
                    // time as the frame took before starting the next one.
                    let finished = ContinuousClock.now
                    nextPresentation = finished + max(.seconds(1.0 / 60), finished - now)
                }
                (deadline, fetching) = current.observeTasks(wake)
                if deferred {
                    // A brief gap between events must neither force an early
                    // paint nor lose the last observer sample when input stops.
                    deadline = min(deadline ?? nextPresentation, nextPresentation)
                }
            }
            if let deadline, deadline <= .now {
                do {
                    await beginDocumentTask()
                    guard !Task.isCancelled, generation == documentTaskPumpGeneration else {
                        endDocumentTask()
                        return
                    }
                    let update: Page.TaskUpdate?
                    do {
                        pumpRunningPageTask = true
                        defer { pumpRunningPageTask = false }
                        update = try await current.runDueTask(session: session)
                    } catch {
                        endDocumentTask()
                        wake.yield()
                        throw error
                    }
                    endDocumentTask()
                    wake.yield()
                    // The transfer has started, so track it even if a new document replaced this one.
                    if let download = update?.download { await track([download]) }
                    guard let update, page === current, generation == documentTaskPumpGeneration else {
                        continue
                    }
                    try await handleTaskUpdateNavigation(update, globalPreloads: documentTaskPreloads)
                } catch is CancellationError {
                    return
                } catch {
                    // Page task failures are already reported to the document
                    // console where possible. Stop this generation to avoid a
                    // permanently ready task retrying without progress.
                    return
                }
                continue
            }
            guard fetching || deadline != nil else { return }

            let alarm = deadline.map { deadline in
                Task {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    wake.yield()
                }
            }
            let receivedSignal: Void? = await iterator.next()
            alarm?.cancel()
            guard receivedSignal != nil else { return }
        }
    }

    func reload(ignoreCache: Bool, globalPreloads: [String]) async throws {
        let currentURL = page?.url.absoluteString ?? "about:blank"
        let previousDisable = await session.isCacheDisabled
        if ignoreCache && !previousDisable {
            await session.setCacheDisabled(true)
        }
        defer {
            if ignoreCache && !previousDisable {
                let session = self.session
                Task { await session.setCacheDisabled(false) }
            }
        }
        _ = try await navigate(
            url: currentURL,
            frameId: nil,
            waitUntil: .complete,
            globalPreloads: globalPreloads,
            historyMode: .reload
        )
    }

    func stopLoading() async {
        guard let load = activeLoadTask else { return }
        load.cancel()
        // A provisional load that yielded its turn must reclaim it before
        // the next command starts a script in the surviving document.
        if waitingForResponse { _ = await load.result }
    }

    func navigationHistory() -> AutomationNavigationHistory {
        AutomationNavigationHistory(
            currentIndex: max(0, historyIndex),
            entries: historyEntries
        )
    }

    func navigateToHistoryEntry(entryId: Int, globalPreloads: [String]) async throws {
        guard let idx = historyEntries.firstIndex(where: { $0.id == entryId }) else {
            throw AutomationError.invalidParams("Unknown history entryId: \(entryId)")
        }
        let entry = historyEntries[idx]
        _ = try await navigate(
            url: entry.url,
            frameId: nil,
            waitUntil: .complete,
            globalPreloads: globalPreloads,
            historyMode: .selectIndex(idx)
        )
    }

    func traverseHistory(delta: Int, globalPreloads: [String]) async throws {
        let nextIndex = historyIndex + delta
        guard historyEntries.indices.contains(nextIndex) else {
            throw AutomationError.invalidParams("History index out of range")
        }
        let entry = historyEntries[nextIndex]
        _ = try await navigate(
            url: entry.url,
            frameId: nil,
            waitUntil: .complete,
            globalPreloads: globalPreloads,
            historyMode: .selectIndex(nextIndex)
        )
    }

    func frameTree() -> AutomationFrameInfo {
        guard let page else {
            return AutomationFrameInfo(id: targetId, url: "about:blank")
        }
        return buildFrameTree(for: page, id: targetId, parentId: nil, name: "")
    }

    private func buildFrameTree(
        for page: Page,
        id: String,
        parentId: String?,
        name: String
    ) -> AutomationFrameInfo {
        let inlineEntries = page.automationInlineFrames()
        let children = inlineEntries.map { entry -> AutomationFrameInfo in
            let elementKey = ObjectIdentifier(entry.element)
            let childId: String
            if let existing = childFrameIDs[elementKey] {
                childId = existing
            } else {
                childId = "\(targetId)-frame-\(nextChildFrameID)"
                nextChildFrameID += 1
                childFrameIDs[elementKey] = childId
            }
            return buildFrameTree(for: entry.page, id: childId, parentId: id, name: entry.name)
        }
        return AutomationFrameInfo(
            id: id,
            parentId: parentId,
            loaderId: parentId == nil ? currentLoaderID : "loader-\(id)",
            url: page.url.absoluteString,
            name: name,
            securityOrigin: page.automationSecurityOrigin,
            children: children
        )
    }

    private func resolveFramePage(_ frameId: String?) throws -> Page {
        guard let root = page else {
            throw AutomationError.targetNotFound(targetId)
        }
        guard let frameId, frameId != targetId else { return root }
        if let found = findFramePage(in: root, targetFrameId: frameId) {
            return found
        }
        throw AutomationError.frameNotFound(frameId)
    }

    private func findFramePage(in page: Page, targetFrameId: String) -> Page? {
        for entry in page.automationInlineFrames() {
            let key = ObjectIdentifier(entry.element)
            let childId = childFrameIDs[key]
            if childId == targetFrameId { return entry.page }
            if let nested = findFramePage(in: entry.page, targetFrameId: targetFrameId) {
                return nested
            }
        }
        return nil
    }

    // MARK: - Layout & Screenshots

    func layoutMetrics() throws -> AutomationLayoutMetrics {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        let layout = page.makeLayout(viewport: viewport, scale: scale)
        let contentHeight = max(viewport.height, layout.contentHeight)
        return AutomationLayoutMetrics(
            viewportWidth: viewport.width,
            viewportHeight: viewport.height,
            contentWidth: viewport.width,
            contentHeight: contentHeight,
            scrollX: 0,
            scrollY: scrollOffset,
            scale: scale
        )
    }

    func captureScreenshot(options: AutomationScreenshotOptions) throws -> Data {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        let effectiveScale = options.scale ?? scale
        let layout = page.makeLayout(viewport: viewport, scale: effectiveScale)
        let result: LayoutResult
        if options.fullPage {
            let contentHeight = max(viewport.height, layout.contentHeight.rounded(.up))
            result = layout.paint(scroll: 0, canvasHeight: contentHeight)
        } else if let clip = options.clip {
            let neededHeight = max(viewport.height, clip.maxY.rounded(.up))
            result = layout.paint(scroll: 0, canvasHeight: neededHeight)
        } else {
            scrollOffset = page.takeRequestedScroll(in: layout, preserving: scrollOffset) ?? scrollOffset
            result = layout.paint(scroll: scrollOffset)
        }

        let rendered: CGImage
        do {
            rendered = try SoftwareRenderer.render(result.displayList, scale: effectiveScale)
        } catch {
            throw AutomationError.internalError("Screenshot render failed: \(error)")
        }

        let finalImage: CGImage
        if let clip = options.clip {
            let imageBounds = CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height)
            let scaled = CGRect(
                x: (clip.minX * effectiveScale).rounded(.down),
                y: (clip.minY * effectiveScale).rounded(.down),
                width: (clip.width * effectiveScale).rounded(.up),
                height: (clip.height * effectiveScale).rounded(.up)
            ).intersection(imageBounds)
            guard !scaled.isEmpty, let cropped = rendered.cropping(to: scaled) else {
                throw AutomationError.invalidParams("Screenshot clip rect is outside the rendered bounds")
            }
            finalImage = cropped
        } else {
            finalImage = rendered
        }

        return try Self.encodeImage(finalImage, format: options.format, quality: options.quality)
    }

    func getWindowBounds() -> AutomationWindowBounds {
        windowBounds
    }

    func setWindowBounds(_ bounds: AutomationWindowBounds) {
        windowBounds = bounds
        if bounds.width > 0 && bounds.height > 0 {
            viewport = CGSize(width: bounds.width, height: bounds.height)
            page?.automationSetViewport(size: viewport, scale: scale)
            signalDocumentTaskPump()
        }
    }

    // MARK: - Runtime & Preload Scripts

    /// Runs a script and tracks the files that began to arrive while it waited for a promise.
    private func trackingDownloads<Value>(
        of page: Page,
        _ run: () async throws -> Value
    ) async throws -> Value {
        do {
            let value = try await run()
            await track(page.takeUntrackedDownloads())
            return value
        } catch {
            await track(page.takeUntrackedDownloads())
            throw error
        }
    }

    private func track(_ files: [Page.FrameDownload]) async {
        for file in files {
            await downloads.add(
                file.transfer,
                from: targetId,
                in: userContextId,
                frameId: childFrameIDs[file.frame]
            )
        }
    }

    func evaluate(
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        let targetPage = try await beginScript(in: frameId)
        defer {
            endDocumentTask()
            signalDocumentTaskPump()
        }
        do {
            let result = try await trackingDownloads(of: targetPage) {
                try await targetPage.automationEvaluate(
                    expression: expression,
                    awaitPromise: awaitPromise,
                    returnByValue: returnByValue,
                    objectGroup: objectGroup,
                    session: session
                )
            }
            return Self.mapEvalResult(result)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    func callFunctionOn(
        frameId: String?,
        functionDeclaration: String,
        objectId: String?,
        arguments: [AutomationCallArgument],
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        let targetPage = try await beginScript(in: frameId)
        defer {
            endDocumentTask()
            signalDocumentTaskPump()
        }
        let webArgs = arguments.map(Self.mapCallArgument)
        do {
            let result = try await trackingDownloads(of: targetPage) {
                try await targetPage.automationCallFunctionOn(
                    functionDeclaration: functionDeclaration,
                    objectId: objectId,
                    arguments: webArgs,
                    awaitPromise: awaitPromise,
                    returnByValue: returnByValue,
                    objectGroup: objectGroup,
                    session: session
                )
            }
            return Self.mapEvalResult(result)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    func getProperties(objectId: String, ownProperties: Bool) throws -> [AutomationPropertyDescriptor] {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        do {
            return try page.automationGetProperties(objectId: objectId, ownProperties: ownProperties)
                .map(Self.mapPropertyDescriptor)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    func releaseObject(objectId: String) {
        page?.automationReleaseObject(objectId)
    }

    func releaseObjectGroup(objectGroup: String) {
        page?.automationReleaseObjectGroup(objectGroup)
    }

    func addPreloadScript(id: String, source: String) {
        targetPreloadScripts.append((id: id, source: source))
    }

    func removePreloadScript(id: String) -> Bool {
        guard let index = targetPreloadScripts.firstIndex(where: { $0.id == id }) else { return false }
        targetPreloadScripts.remove(at: index)
        return true
    }

    // MARK: - DOM

    func getDocument(depth: Int, pierce: Bool) throws -> AutomationDOMNode {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        return serializeNode(
            page.document,
            depth: depth,
            pierce: pierce,
            documentURL: page.url.absoluteString
        )
    }

    func describeNode(
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        depth: Int,
        pierce: Bool
    ) throws -> AutomationDOMNode {
        let (page, node) = try resolveDOMNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        return serializeNode(node, depth: depth, pierce: pierce, documentURL: page.url.absoluteString)
    }

    func querySelector(nodeId: Int, selector: String) throws -> Int? {
        guard let scope = nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        guard let parsed = ElementSelector(validating: selector) else {
            throw AutomationError.invalidParams("Invalid CSS selector: \(selector)")
        }
        guard let match = scope.descendants.first(where: { $0.isElement && parsed.matches($0, scope: scope) })
        else { return nil }
        return nodeRegistry.id(for: match)
    }

    func querySelectorAll(nodeId: Int, selector: String) throws -> [Int] {
        guard let scope = nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        guard let parsed = ElementSelector(validating: selector) else {
            throw AutomationError.invalidParams("Invalid CSS selector: \(selector)")
        }
        return scope.descendants
            .filter { $0.isElement && parsed.matches($0, scope: scope) }
            .map { nodeRegistry.id(for: $0) }
    }

    func locateNodes(
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) throws -> [AutomationRemoteObject] {
        let targetPage = try resolveFramePage(frameId)
        let roots: [Node]
        if let startNodeIds, !startNodeIds.isEmpty {
            roots = try startNodeIds.map { id in
                guard let node = nodeRegistry.node(for: id) else {
                    throw AutomationError.nodeNotFound(id)
                }
                return node
            }
        } else {
            roots = [targetPage.document]
        }

        var matches: [Node] = []
        var seen = Set<ObjectIdentifier>()
        func appendMatch(_ node: Node) {
            if seen.insert(ObjectIdentifier(node)).inserted {
                matches.append(node)
            }
        }

        switch locator {
        case .css(let selector):
            guard let parsed = ElementSelector(validating: selector) else {
                throw AutomationError.invalidParams("Invalid CSS selector: \(selector)")
            }
            for root in roots {
                for descendant in root.descendants
                where descendant.isElement && parsed.matches(descendant, scope: root) {
                    appendMatch(descendant)
                }
            }
        case .xpath(let expr):
            for root in roots {
                let found = try targetPage.automationEvaluateXPath(expr, contextNode: root, session: session)
                for node in found { appendMatch(node) }
            }
        case .innerText(let query, let ignoreCase, let matchType):
            let normalizedQuery = ignoreCase ? query.lowercased() : query
            let fullMatch = matchType.lowercased() == "full"
            func textMatches(_ node: Node) -> Bool {
                let raw = node.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate = ignoreCase ? raw.lowercased() : raw
                return fullMatch ? candidate == normalizedQuery : candidate.contains(normalizedQuery)
            }
            for root in roots {
                for descendant in root.descendants where descendant.isElement && textMatches(descendant) {
                    // Prefer deepest matching elements (WebDriver BiDi innerText locator).
                    let childMatches = descendant.children.contains { child in
                        child.isElement && textMatches(child)
                    }
                    if !childMatches { appendMatch(descendant) }
                }
            }
        case .accessibility(let name, let role):
            let axNodes = buildAXTree(for: targetPage, frameId: frameId ?? targetId)
            for ax in axNodes where !ax.ignored {
                if let role, ax.role.caseInsensitiveCompare(role) != .orderedSame { continue }
                if let name, ax.name != name { continue }
                if let backendId = ax.backendDOMNodeId, let domNode = nodeRegistry.node(for: backendId) {
                    appendMatch(domNode)
                }
            }
        }

        if let maxNodeCount, maxNodeCount >= 0, matches.count > maxNodeCount {
            matches = Array(matches.prefix(maxNodeCount))
        }
        return try matches.map { node in
            _ = nodeRegistry.id(for: node)
            let remote = try targetPage.automationResolveNode(node, objectGroup: nil, session: session)
            return Self.mapRemoteObject(remote)
        }
    }

    func getOuterHTML(nodeId: Int?, backendNodeId: Int?, objectId: String?) throws -> String {
        let (_, node) = try resolveDOMNode(nodeId: nodeId, backendNodeId: backendNodeId, objectId: objectId)
        if node.tag == "#document" {
            if let root = node.firstElementChild {
                return try HTMLSerializer.serialize(root, includingElement: true)
            }
            return ""
        }
        if node.isText { return node.data }
        if node.tag == "#comment" { return "<!--\(node.data)-->" }
        return try HTMLSerializer.serialize(node, includingElement: true)
    }

    func setOuterHTML(nodeId: Int, outerHTML: String) throws {
        guard let node = nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        guard let parent = node.parent,
            let index = parent.children.firstIndex(where: { $0 === node })
        else {
            throw AutomationError.invalidParams("Cannot set outerHTML on a node without a parent")
        }
        let fragment = HTMLParser.parseInert(outerHTML, fragmentContext: parent)
        let replacements = fragment.children
        fragment.children = []
        node.parent = nil
        for child in replacements {
            child.parent = parent
        }
        parent.children.replaceSubrange(index...index, with: replacements)
        page?.document.formControlStateChanged()
    }

    func getAttributes(nodeId: Int) throws -> [String] {
        guard let node = nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        return Self.flattenedAttributes(of: node)
    }

    func setAttributeValue(nodeId: Int, name: String, value: String) throws {
        guard let node = nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        node.setAttribute(name, value: value)
    }

    func removeAttribute(nodeId: Int, name: String) throws {
        guard let node = nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        node.removeAttribute(name)
    }

    func getBoxModel(
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) throws -> AutomationBoxModel {
        let (page, node) = try resolveDOMNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        guard
            let geometry = page.automationNodeGeometry(
                for: node,
                viewport: viewport,
                scroll: scrollOffset,
                scale: scale
            )
        else {
            throw AutomationError.invalidParams("Could not compute box model for node")
        }
        return AutomationBoxModel(
            content: Self.quad(from: geometry.contentRect),
            padding: Self.quad(from: geometry.paddingRect),
            border: Self.quad(from: geometry.borderRect),
            margin: Self.quad(from: geometry.marginRect),
            width: Int(geometry.borderRect.width.rounded()),
            height: Int(geometry.borderRect.height.rounded())
        )
    }

    func getContentQuads(
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) throws -> [[Double]] {
        let (page, node) = try resolveDOMNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        guard
            let geometry = page.automationNodeGeometry(
                for: node,
                viewport: viewport,
                scroll: scrollOffset,
                scale: scale
            )
        else {
            return []
        }
        return geometry.quads
    }

    func resolveNode(
        nodeId: Int?,
        backendNodeId: Int?,
        objectGroup: String?
    ) throws -> AutomationRemoteObject {
        let (page, node) = try resolveDOMNode(nodeId: nodeId, backendNodeId: backendNodeId, objectId: nil)
        do {
            let remote = try page.automationResolveNode(
                node,
                objectGroup: objectGroup,
                session: session
            )
            return Self.mapRemoteObject(remote)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    func requestNode(objectId: String) throws -> Int {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        guard let node = page.automationNode(forObjectId: objectId) else {
            throw AutomationError.objectNotFound(objectId)
        }
        return nodeRegistry.id(for: node)
    }

    func focusNode(nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws {
        let (page, node) = try resolveDOMNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        await beginDocumentTask()
        defer {
            endDocumentTask()
            signalDocumentTaskPump()
        }
        _ = try await page.automationFocus(node: node, session: session)
    }

    func scrollIntoViewIfNeeded(nodeId: Int?, backendNodeId: Int?, objectId: String?) throws {
        let (page, node) = try resolveDOMNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        scrollOffset = page.automationScrollIntoView(node: node, viewport: viewport, scale: scale)
        signalDocumentTaskPump()
    }

    func setFileInputFiles(
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        let (page, node) = try resolveDOMNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        await beginDocumentTask()
        defer {
            endDocumentTask()
            signalDocumentTaskPump()
        }
        do {
            try await page.automationSetFileInputFiles(files, on: node, session: session)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    func nodeForLocation(x: Int, y: Int) throws -> (backendNodeId: Int, frameId: String, nodeId: Int?)? {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        guard
            let hit = page.automationHitTest(
                at: CGPoint(x: Double(x), y: Double(y)),
                viewport: viewport,
                scroll: scrollOffset,
                scale: scale
            )
        else { return nil }
        let id = nodeRegistry.id(for: hit.node)
        let frameId = frameIdForPage(hit.page) ?? targetId
        return (backendNodeId: id, frameId: frameId, nodeId: id)
    }

    private func frameIdForPage(_ targetPage: Page) -> String? {
        guard let root = page else { return nil }
        if root === targetPage { return targetId }
        return findFrameId(in: root, matching: targetPage)
    }

    private func findFrameId(in current: Page, matching targetPage: Page) -> String? {
        for entry in current.automationInlineFrames() {
            let key = ObjectIdentifier(entry.element)
            let id = childFrameIDs[key]
            if entry.page === targetPage { return id }
            if let nested = findFrameId(in: entry.page, matching: targetPage) { return nested }
        }
        return nil
    }

    // MARK: - Accessibility

    func getFullAXTree(depth: Int?, frameId: String?) throws -> [AutomationAXNode] {
        let targetPage = try resolveFramePage(frameId)
        let nodes = buildAXTree(for: targetPage, frameId: frameId ?? targetId)
        guard let depth, depth >= 0 else { return nodes }
        return Self.pruneAXTree(nodes, maxDepth: depth)
    }

    func getPartialAXTree(
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) throws -> [AutomationAXNode] {
        let (targetPage, node) = try resolveDOMNode(
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        let targetBackendId = nodeRegistry.id(for: node)
        let all = buildAXTree(for: targetPage, frameId: targetId)
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.nodeId, $0) })
        guard let match = all.first(where: { $0.backendDOMNodeId == targetBackendId }) else {
            return []
        }
        guard fetchRelatives else { return [match] }
        var included = Set<String>([match.nodeId])
        var cursor = match.parentId
        while let pid = cursor, let parent = byID[pid] {
            included.insert(parent.nodeId)
            cursor = parent.parentId
        }
        for childId in match.childIds { included.insert(childId) }
        if let parentId = match.parentId, let parent = byID[parentId] {
            for siblingId in parent.childIds { included.insert(siblingId) }
        }
        return all.filter { included.contains($0.nodeId) }
    }

    func queryAXTree(
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) throws -> [AutomationAXNode] {
        guard let rootPage = page else { throw AutomationError.targetNotFound(targetId) }
        let all = buildAXTree(for: rootPage, frameId: targetId)
        let candidates: [AutomationAXNode]
        if nodeId != nil || backendNodeId != nil || objectId != nil {
            let (_, scopeNode) = try resolveDOMNode(
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            let scopeId = nodeRegistry.id(for: scopeNode)
            let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.nodeId, $0) })
            if let rootAX = all.first(where: { $0.backendDOMNodeId == scopeId }) {
                var subtree = Set<String>()
                var stack = [rootAX.nodeId]
                while let current = stack.popLast() {
                    guard subtree.insert(current).inserted, let ax = byID[current] else { continue }
                    stack.append(contentsOf: ax.childIds)
                }
                candidates = all.filter { subtree.contains($0.nodeId) }
            } else {
                candidates = []
            }
        } else {
            candidates = all
        }
        return candidates.filter { ax in
            guard !ax.ignored else { return false }
            if let role, ax.role.caseInsensitiveCompare(role) != .orderedSame { return false }
            if let accessibleName, ax.name != accessibleName { return false }
            return true
        }
    }

    private func buildAXTree(for page: Page, frameId: String) -> [AutomationAXNode] {
        if let provider = axTreeProvider {
            return provider(page, nodeRegistry, frameId)
        }
        return AccessibilityTreeBuilder.buildFullTree(
            document: page.document,
            frameId: frameId,
            registry: nodeRegistry,
            computedStyle: { page.automationComputedStyle(for: $0) },
            focusedNode: page.automationFocusedNode
        )
    }

    // MARK: - Input

    func dispatchMouseEvent(_ event: AutomationMouseEvent, globalPreloads: [String]) async throws {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        await beginDocumentTask()
        let modifiers = Self.domModifiers(from: event.modifiers)
        let update: Page.TaskUpdate?
        do {
            switch event.kind {
            case .wheel:
                let (result, newScroll) = try await page.automationDispatchWheel(
                    x: event.x,
                    y: event.y,
                    deltaX: event.deltaX,
                    deltaY: event.deltaY,
                    modifiers: modifiers,
                    viewport: viewport,
                    scroll: scrollOffset,
                    scale: scale,
                    session: session
                )
                scrollOffset = newScroll
                update = result
            case .moved, .pressed, .released:
                let phase: AutomationPointerPhase =
                    switch event.kind {
                    case .moved: .move
                    case .pressed: .down
                    case .released: .up
                    case .wheel: .move
                    }
                update = try await page.automationDispatchPointer(
                    phase: phase,
                    x: event.x,
                    y: event.y,
                    button: event.button,
                    buttons: event.buttons,
                    clickCount: event.clickCount,
                    modifiers: modifiers,
                    viewport: viewport,
                    scroll: scrollOffset,
                    scale: scale,
                    downloadFolder: await downloads.folder(in: userContextId),
                    session: session
                )
            }
        } catch {
            endDocumentTask()
            signalDocumentTaskPump()
            throw error
        }
        endDocumentTask()
        signalDocumentTaskPump()
        try await handleTaskUpdateNavigation(update, globalPreloads: globalPreloads)
    }

    func dispatchKeyEvent(_ event: AutomationKeyEvent, globalPreloads: [String]) async throws {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        await beginDocumentTask()
        let kind: AutomationKeyKind =
            switch event.kind {
            case .rawKeyDown: .rawKeyDown
            case .keyDown: .keyDown
            case .keyUp: .keyUp
            case .char: .char
            }
        let update: Page.TaskUpdate?
        do {
            update = try await page.automationDispatchKey(
                kind: kind,
                key: event.key,
                code: event.code,
                text: event.text,
                windowsVirtualKeyCode: event.windowsVirtualKeyCode,
                modifiers: Self.domModifiers(from: event.modifiers),
                isRepeat: event.isRepeat,
                downloadFolder: await downloads.folder(in: userContextId),
                session: session
            )
        } catch {
            endDocumentTask()
            signalDocumentTaskPump()
            throw error
        }
        endDocumentTask()
        signalDocumentTaskPump()
        try await handleTaskUpdateNavigation(update, globalPreloads: globalPreloads)
    }

    func insertText(_ text: String) async throws {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        await beginDocumentTask()
        defer {
            endDocumentTask()
            signalDocumentTaskPump()
        }
        _ = try await page.automationInsertText(text, session: session)
    }

    private func handleTaskUpdateNavigation(
        _ update: Page.TaskUpdate?,
        globalPreloads: [String]
    ) async throws {
        guard let update else { return }
        if let requested = page?.takeRequestedScroll() {
            scrollOffset = requested
        }
        if let link = update.link, let destination = link.destination {
            if let page, destination.hasSameDocumentURL(as: page.url) {
                page.updateFragment(to: destination)
                if let fragment = destination.fragment(percentEncoded: true) {
                    scrollOffset = page.scrollOffset(forFragment: fragment, viewport: viewport)
                }
            } else {
                _ = try await navigate(
                    url: destination.absoluteString,
                    frameId: nil,
                    waitUntil: .complete,
                    globalPreloads: globalPreloads,
                    source: link.source.map(NavigationSource.initiatedBy) ?? .direct
                )
            }
            return
        }
        if let nav = update.navigation {
            switch nav {
            case .navigate(let dest, let replace):
                _ = try await navigate(
                    url: dest.absoluteString,
                    frameId: nil,
                    waitUntil: .complete,
                    globalPreloads: globalPreloads,
                    historyMode: replace ? .replace : .push
                )
            case .reload:
                try await reload(ignoreCache: false, globalPreloads: globalPreloads)
            case .submit(let form):
                _ = try await navigate(
                    url: form.url.absoluteString,
                    frameId: nil,
                    waitUntil: .complete,
                    globalPreloads: globalPreloads
                )
            case .traverse:
                break
            }
        }
    }

    // MARK: - Emulation & Network Controls

    func setViewport(_ override: AutomationViewportOverride?, defaultViewport: CGSize) {
        if let override {
            viewport = CGSize(width: max(1, override.width), height: max(1, override.height))
            scale = override.deviceScaleFactor > 0 ? override.deviceScaleFactor : 1
            mobile = override.mobile
        } else {
            viewport = defaultViewport
            scale = 1
            mobile = false
        }
        windowBounds.width = Int(viewport.width.rounded())
        windowBounds.height = Int(viewport.height.rounded())
        page?.automationSetViewport(size: viewport, scale: scale)
        signalDocumentTaskPump()
    }

    func setEmulatedMedia(_ media: AutomationEmulatedMedia) {
        emulatedMediaType = media.media
        let base = Self.standardPreferences
        let dark =
            media.features["prefers-color-scheme"].map { $0.lowercased() == "dark" } ?? base.dark
        let reducedMotion =
            media.features["prefers-reduced-motion"].map { $0.lowercased() == "reduce" }
            ?? base.reducedMotion
        let reducedTransparency =
            media.features["prefers-reduced-transparency"].map { $0.lowercased() == "reduce" }
            ?? base.reducedTransparency
        let increasedContrast =
            media.features["prefers-contrast"].map { $0.lowercased() == "more" }
            ?? base.increasedContrast
        preferences = ClientHintPreferences(
            dark: dark,
            reducedMotion: reducedMotion,
            reducedTransparency: reducedTransparency,
            increasedContrast: increasedContrast
        )
        page?.automationSetEmulatedMedia(media: emulatedMediaType, preferences: preferences)
        signalDocumentTaskPump()
    }

    func setUserAgent(_ userAgent: String, acceptLanguage: String?, platform: String?) async {
        let effectiveUA = userAgent.isEmpty ? nil : userAgent
        userAgentOverride = effectiveUA
        acceptLanguageOverride = acceptLanguage
        platformOverride = platform
        await session.setUserAgentOverride(effectiveUA)
        page?.automationSetUserAgent(
            effectiveUA,
            acceptLanguage: acceptLanguage,
            platform: platform
        )
    }

    func setTouchEnabled(_ enabled: Bool) {
        touchEnabled = enabled
    }

    func setGeolocation(_ geo: AutomationGeolocation?) {
        geolocation = geo.map {
            PageGeolocationOverride(latitude: $0.latitude, longitude: $0.longitude, accuracy: $0.accuracy)
        }
        page?.automationSetGeolocation(geolocation)
    }

    func setOffline(_ offline: Bool) async {
        self.offline = offline
        await session.setOffline(offline)
        page?.automationSetOffline(offline)
    }

    func setCacheDisabled(_ disabled: Bool) async {
        networkLog.disableCache = disabled
        await session.setCacheDisabled(disabled)
    }

    func setExtraHTTPHeaders(_ headers: [String: String]) async {
        await session.setExtraHTTPHeaders(headers)
    }

    func setBlockedURLs(_ patterns: [String]) async {
        await session.setBlockedURLPatterns(patterns)
    }

    func getResponseBody(requestId: String) throws -> (body: Data, base64Encoded: Bool) {
        guard let numericId = AutomationNetworkRecord.number(requestId),
            let body = networkLog.body(for: numericId)
        else {
            throw AutomationError.invalidParams("No response body available for requestId: \(requestId)")
        }
        let isText = Self.isTextMediaType(body.mediaType)
        return (body: body.data, base64Encoded: !isText)
    }

    // MARK: - Helpers

    private func makeAutomationOptions(globalPreloads: [String]) -> PageAutomationOptions {
        let targetId = self.targetId
        let eventBus = self.eventBus
        let dialogs = self.dialogs
        return PageAutomationOptions(
            preloadScripts: globalPreloads + targetPreloadScripts.map(\.source),
            dialogHandler: { request in
                dialogs.present(targetId: targetId, request: request, eventBus: eventBus)
            },
            userAgentOverride: userAgentOverride,
            acceptLanguageOverride: acceptLanguageOverride,
            platformOverride: platformOverride,
            emulatedMediaType: emulatedMediaType,
            offline: offline,
            geolocation: geolocation
        )
    }

    private func resolveDOMNode(
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) throws -> (Page, Node) {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        if let nodeId {
            guard let node = nodeRegistry.node(for: nodeId) else {
                throw AutomationError.nodeNotFound(nodeId)
            }
            return (page, node)
        }
        if let backendNodeId {
            guard let node = nodeRegistry.node(for: backendNodeId) else {
                throw AutomationError.nodeNotFound(backendNodeId)
            }
            return (page, node)
        }
        if let objectId {
            guard let node = page.automationNode(forObjectId: objectId) else {
                throw AutomationError.objectNotFound(objectId)
            }
            _ = nodeRegistry.id(for: node)
            return (page, node)
        }
        throw AutomationError.invalidParams("Expected nodeId, backendNodeId, or objectId")
    }

    private func serializeNode(
        _ node: Node,
        depth: Int,
        pierce: Bool,
        documentURL: String?
    ) -> AutomationDOMNode {
        let id = nodeRegistry.id(for: node)
        let (nodeType, nodeName, localName, nodeValue) = Self.nodeDescriptor(node)
        var allChildren = node.children
        if pierce, let shadow = node.shadowRoot {
            allChildren.append(contentsOf: shadow.children)
        }
        let serializedChildren: [AutomationDOMNode]?
        if depth != 0 {
            let nextDepth = depth < 0 ? -1 : depth - 1
            serializedChildren = allChildren.map {
                serializeNode($0, depth: nextDepth, pierce: pierce, documentURL: nil)
            }
        } else {
            serializedChildren = nil
        }
        return AutomationDOMNode(
            nodeId: id,
            backendNodeId: id,
            nodeType: nodeType,
            nodeName: nodeName,
            localName: localName,
            nodeValue: nodeValue,
            childNodeCount: allChildren.count,
            children: serializedChildren,
            attributes: node.isElement ? Self.flattenedAttributes(of: node) : [],
            documentURL: nodeType == 9 ? documentURL : nil,
            frameId: nodeType == 9 ? targetId : nil
        )
    }

    private static func nodeDescriptor(_ node: Node) -> (
        type: Int, name: String, localName: String, value: String
    ) {
        switch node.tag {
        case "#document":
            return (9, "#document", "", "")
        case "#text":
            return (3, "#text", "", node.data)
        case "#comment":
            return (8, "#comment", "", node.data)
        case "#doctype":
            return (10, node.data.isEmpty ? "html" : node.data, "", "")
        case "#document-fragment":
            return (11, "#document-fragment", "", "")
        default:
            let name = node.namespace == .html ? node.tag.uppercased() : node.tag
            return (1, name, node.tag, "")
        }
    }

    private static func flattenedAttributes(of node: Node) -> [String] {
        var result: [String] = []
        result.reserveCapacity(node.attributeList.entries.count * 2)
        for entry in node.attributeList.entries {
            result.append(entry.name.qualified)
            result.append(entry.value)
        }
        return result
    }

    private static func resolveNavigationURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.prefix(5).lowercased() == "data:" {
            let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%,;+="))
            guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) else {
                return nil
            }
            return URL(string: encoded, encodingInvalidCharacters: false)
        }
        return URL(string: trimmed)
    }

    private static func encodeImage(
        _ image: CGImage,
        format: AutomationScreenshotOptions.Format,
        quality: Int?
    ) throws -> Data {
        guard let mutableData = CFDataCreateMutable(nil, 0) else {
            throw AutomationError.internalError("Failed to allocate image output buffer")
        }
        let typeIdentifier: CFString =
            (format == .jpeg ? UTType.jpeg : UTType.png).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(mutableData, typeIdentifier, 1, nil) else {
            throw AutomationError.internalError("Failed to create image destination")
        }
        var properties: [CFString: Any] = [:]
        if format == .jpeg {
            let clamped = max(0.0, min(1.0, Double(quality ?? 80) / 100.0))
            properties[kCGImageDestinationLossyCompressionQuality] = clamped
        }
        CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw AutomationError.internalError("Failed to encode screenshot image")
        }
        return mutableData as Data
    }

    private static func domModifiers(from modifiers: AutomationModifiers) -> DOMEventModifiers {
        var result = DOMEventModifiers()
        result.altKey = modifiers.contains(.alt)
        result.ctrlKey = modifiers.contains(.control)
        result.metaKey = modifiers.contains(.meta)
        result.shiftKey = modifiers.contains(.shift)
        return result
    }

    private static func quad(from rect: CGRect) -> [Double] {
        [
            Double(rect.minX), Double(rect.minY),
            Double(rect.maxX), Double(rect.minY),
            Double(rect.maxX), Double(rect.maxY),
            Double(rect.minX), Double(rect.maxY),
        ]
    }

    private static func isTextMediaType(_ mimeType: String?) -> Bool {
        guard let mime = mimeType?.lowercased() else { return true }
        return mime.hasPrefix("text/")
            || mime.contains("json")
            || mime.contains("xml")
            || mime.contains("javascript")
            || mime.contains("ecmascript")
    }

    // MARK: - Console & Network Event Forwarding

    private static func startConsoleForwarder(
        console: PageConsole,
        targetId: String,
        eventBus: AutomationEventBus
    ) -> Task<Void, Never> {
        Task {
            var lastSeenID: UInt64?
            for await _ in console.updates() {
                if Task.isCancelled { break }
                let entries = console.snapshot
                for entry in entries {
                    if let last = lastSeenID, entry.id <= last { continue }
                    lastSeenID = entry.id
                    let timestamp = Date().timeIntervalSince1970
                    switch entry.origin {
                    case .exception:
                        let details = AutomationExceptionDetails(
                            text: entry.message ?? entry.text,
                            lineNumber: max(0, (entry.position?.line ?? 1) - 1),
                            columnNumber: max(0, (entry.position?.column ?? 1) - 1),
                            url: entry.position?.address
                        )
                        eventBus.emit(
                            .exceptionThrown(targetId: targetId, timestamp: timestamp, details: details)
                        )
                    case .console, .diagnostic:
                        let message = AutomationConsoleMessage(
                            level: entry.level.rawValue,
                            text: entry.text,
                            timestamp: timestamp,
                            url: entry.position?.address,
                            line: max(0, (entry.position?.line ?? 1) - 1),
                            column: max(0, (entry.position?.column ?? 1) - 1),
                            args: [AutomationRemoteObject(type: "string", value: .string(entry.text))],
                            source: entry.origin == .console ? "console-api" : "other"
                        )
                        eventBus.emit(.consoleMessage(targetId: targetId, message: message))
                    case .input, .result:
                        break
                    }
                }
            }
        }
    }

    private static func startNetworkForwarder(
        networkLog: NetworkLog,
        targetId: String,
        eventBus: AutomationEventBus
    ) -> Task<Void, Never> {
        Task {
            struct Progress {
                var sentRequest = false
                var sentResponse = false
                var sentTerminal = false
            }
            var tracked: [UInt64: Progress] = [:]
            for await _ in networkLog.updates() {
                if Task.isCancelled { break }
                for record in networkLog.snapshot where record.isReadyForRequestEvent {
                    var state = tracked[record.id] ?? Progress()
                    let timestamp = Date().timeIntervalSince1970
                    let requestId = "\(targetId).\(record.id)"
                    let autoRecord = AutomationNetworkRecord(
                        requestId: requestId,
                        frameId: targetId,
                        url: record.address,
                        method: record.method,
                        resourceType: Self.resourceType(for: record.kind),
                        timestamp: timestamp,
                        requestHeaders: record.requestHeaders.mapValues { $0.joined(separator: ", ") },
                        status: record.status,
                        statusText: record.statusText,
                        responseHeaders: record.responseHeaders.mapValues { $0.joined(separator: ", ") },
                        mimeType: record.mediaType,
                        encodedDataLength: record.transferredSize,
                        errorText: Self.errorText(for: record.state)
                    )
                    if !state.sentRequest {
                        state.sentRequest = true
                        eventBus.emit(.networkRequestWillBeSent(targetId: targetId, record: autoRecord))
                    }
                    if !state.sentResponse, record.status != nil {
                        state.sentResponse = true
                        eventBus.emit(.networkResponseReceived(targetId: targetId, record: autoRecord))
                    }
                    if !state.sentTerminal {
                        switch record.state {
                        case .pending:
                            break
                        case .finished:
                            state.sentTerminal = true
                            eventBus.emit(
                                .networkLoadingFinished(
                                    targetId: targetId,
                                    requestId: requestId,
                                    timestamp: timestamp,
                                    encodedDataLength: record.transferredSize
                                )
                            )
                        case .failed(let reason), .blocked(let reason):
                            state.sentTerminal = true
                            eventBus.emit(
                                .networkLoadingFailed(
                                    targetId: targetId,
                                    requestId: requestId,
                                    timestamp: timestamp,
                                    errorText: reason
                                )
                            )
                        }
                    }
                    tracked[record.id] = state
                }
            }
        }
    }

    private static func resourceType(for kind: NetworkLog.Kind) -> String {
        switch kind {
        case .document: "Document"
        case .styleSheet: "Stylesheet"
        case .script: "Script"
        case .image: "Image"
        case .font: "Font"
        case .fetch: "Fetch"
        case .other: "Other"
        }
    }

    private static func errorText(for state: NetworkLog.State) -> String? {
        switch state {
        case .pending, .finished: nil
        case .failed(let text), .blocked(let text): text
        }
    }

    // MARK: - Fallback Accessibility Tree Builder

    private static func defaultAXTree(
        page: Page,
        registry: NodeRegistry,
        frameId: String
    ) -> [AutomationAXNode] {
        var result: [AutomationAXNode] = []
        var nextID = 1
        func allocateID() -> String {
            defer { nextID += 1 }
            return "ax-\(nextID)"
        }

        @discardableResult
        func visit(_ node: Node, parentId: String?) -> String? {
            if node.tag == "#comment" || node.tag == "#doctype" { return nil }
            if node.isElement {
                if ["script", "style", "head", "meta", "link", "title", "noscript", "template"].contains(
                    node.tag
                ) {
                    return nil
                }
                if node["hidden"] != nil || node["aria-hidden"]?.lowercased() == "true" {
                    return nil
                }
                let style = page.automationComputedStyle(for: node)
                if style["display"] == "none" || style["visibility"] == "hidden" {
                    return nil
                }
            }
            if node.isText {
                let text = node.data.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let axId = allocateID()
                let backendId = registry.id(for: node)
                result.append(
                    AutomationAXNode(
                        nodeId: axId,
                        role: "StaticText",
                        name: text,
                        parentId: parentId,
                        childIds: [],
                        backendDOMNodeId: backendId,
                        frameId: frameId
                    )
                )
                return axId
            }

            let axId = allocateID()
            let backendId = registry.id(for: node)
            let index = result.count
            result.append(
                AutomationAXNode(
                    nodeId: axId,
                    role: "generic",
                    parentId: parentId,
                    childIds: [],
                    backendDOMNodeId: backendId,
                    frameId: frameId
                )
            )
            var childIds: [String] = []
            for child in node.children {
                if let cid = visit(child, parentId: axId) {
                    childIds.append(cid)
                }
            }

            let (role, name, value) = axSemantics(for: node, in: page)
            result[index] = AutomationAXNode(
                nodeId: axId,
                ignored: false,
                role: role,
                name: name,
                value: value,
                parentId: parentId,
                childIds: childIds,
                backendDOMNodeId: backendId,
                frameId: frameId
            )
            return axId
        }

        _ = visit(page.document, parentId: nil)
        return result
    }

    private static func axSemantics(for node: Node, in page: Page) -> (
        role: String, name: String?, value: String?
    ) {
        if node.tag == "#document" {
            return ("RootWebArea", page.title, nil)
        }
        let explicitRole = node["role"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let role: String
        if let explicitRole, !explicitRole.isEmpty {
            role = explicitRole
        } else {
            switch node.tag {
            case "a": role = node["href"] != nil ? "link" : "generic"
            case "button": role = "button"
            case "input":
                switch node.inputType {
                case "button", "submit", "reset": role = "button"
                case "checkbox": role = "checkbox"
                case "radio": role = "radio"
                case "range": role = "slider"
                case "search": role = "searchbox"
                default: role = "textbox"
                }
            case "textarea": role = "textbox"
            case "select": role = "combobox"
            case "h1", "h2", "h3", "h4", "h5", "h6": role = "heading"
            case "img": role = "image"
            case "nav": role = "navigation"
            case "main": role = "main"
            case "form": role = "form"
            case "dialog": role = "dialog"
            case "ul", "ol": role = "list"
            case "li": role = "listitem"
            case "table": role = "table"
            case "p": role = "paragraph"
            default: role = "generic"
            }
        }

        let name: String?
        if let ariaLabel = node["aria-label"], !ariaLabel.isEmpty {
            name = ariaLabel
        } else if node.tag == "img", let alt = node["alt"] {
            name = alt
        } else if node.tag == "input" && node.isButtonInput {
            name = node.buttonInputLabel
        } else if ["button", "a", "h1", "h2", "h3", "h4", "h5", "h6", "label"].contains(node.tag) {
            let text = node.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
            name = text.isEmpty ? node["title"] : text
        } else {
            name = node["title"]
        }

        let value: String?
        if node.tag == "input" || node.tag == "textarea" {
            value = node.controlValue
        } else {
            value = nil
        }
        return (role, name, value)
    }

    private static func pruneAXTree(_ nodes: [AutomationAXNode], maxDepth: Int) -> [AutomationAXNode] {
        guard let root = nodes.first else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.nodeId, $0) })
        var kept: [AutomationAXNode] = []
        func walk(_ node: AutomationAXNode, depth: Int) {
            if depth >= maxDepth {
                kept.append(
                    AutomationAXNode(
                        nodeId: node.nodeId,
                        ignored: node.ignored,
                        ignoredReasons: node.ignoredReasons,
                        role: node.role,
                        name: node.name,
                        nameSource: node.nameSource,
                        description: node.description,
                        value: node.value,
                        properties: node.properties,
                        parentId: node.parentId,
                        childIds: [],
                        backendDOMNodeId: node.backendDOMNodeId,
                        frameId: node.frameId
                    )
                )
                return
            }
            kept.append(node)
            for childId in node.childIds {
                if let child = byID[childId] {
                    walk(child, depth: depth + 1)
                }
            }
        }
        walk(root, depth: 0)
        return kept
    }

    // MARK: - Type Mapping (Web ↔ Automation)

    private static func mapJSON(_ value: WebJSONValue) -> JSONValue {
        switch value {
        case .null: .null
        case .bool(let b): .bool(b)
        case .int(let i): .int(i)
        case .double(let d): .double(d)
        case .string(let s): .string(s)
        case .array(let arr): .array(arr.map(mapJSON))
        case .object(let dict): .object(dict.mapValues(mapJSON))
        }
    }

    private static func mapJSONToWeb(_ value: JSONValue) -> WebJSONValue {
        switch value {
        case .null: .null
        case .bool(let b): .bool(b)
        case .int(let i): .int(i)
        case .double(let d): .double(d)
        case .string(let s): .string(s)
        case .array(let arr): .array(arr.map(mapJSONToWeb))
        case .object(let dict): .object(dict.mapValues(mapJSONToWeb))
        }
    }

    private static func mapRemoteObject(_ remote: WebRemoteObject) -> AutomationRemoteObject {
        AutomationRemoteObject(
            type: remote.type,
            subtype: remote.subtype,
            className: remote.className,
            value: remote.value.map(mapJSON),
            unserializableValue: remote.unserializableValue,
            description: remote.description,
            objectId: remote.objectId
        )
    }

    private static func mapCallArgument(_ arg: AutomationCallArgument) -> WebCallArgument {
        WebCallArgument(
            value: arg.value.map(mapJSONToWeb),
            unserializableValue: arg.unserializableValue,
            objectId: arg.objectId
        )
    }

    private static func mapPropertyDescriptor(_ prop: WebPropertyDescriptor) -> AutomationPropertyDescriptor {
        AutomationPropertyDescriptor(
            name: prop.name,
            value: prop.value.map(mapRemoteObject),
            writable: prop.writable,
            configurable: prop.configurable,
            enumerable: prop.enumerable,
            isOwn: prop.isOwn
        )
    }

    private static func mapEvalResult(_ result: WebEvalResult) -> AutomationEvalResult {
        AutomationEvalResult(
            result: mapRemoteObject(result.result),
            exceptionDetails: result.exceptionDetails.map { details in
                AutomationExceptionDetails(
                    text: details.text,
                    lineNumber: details.lineNumber,
                    columnNumber: details.columnNumber,
                    url: details.url,
                    exception: details.exception.map(mapRemoteObject)
                )
            }
        )
    }

    private static func mapWebError(_ error: WebAutomationError) -> AutomationError {
        switch error {
        case .objectNotFound(let id): .objectNotFound(id)
        case .invalidArgument(let msg): .invalidParams(msg)
        case .evaluationFailed(let msg): .evaluationFailed(msg)
        case .fileReadFailed(let msg): .invalidParams(msg)
        case .scriptingDisabled: .evaluationFailed("Scripting is disabled")
        }
    }
}
