import AppKit
import Automation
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
import Workspace

// MARK: - Event Bus & Dialog Coordinator

/// Thread-safe event broadcaster for live GUI automation subscribers.
final class LiveAutomationEventBus: Sendable {
    private struct State {
        var listeners: [UUID: AsyncStream<AutomationEvent>.Continuation] = [:]
        var closed = false
    }

    private let state = Mutex(State())
    /// The preload scripts of every page, also of one that the user opens.
    let globalPreloads = Mutex<[(id: String, source: String)]>([])
    /// Runs when the last subscriber leaves.
    private let onIdle = Mutex<(@Sendable () -> Void)?>(nil)

    func whenIdle(_ action: @escaping @Sendable () -> Void) { onIdle.withLock { $0 = action } }

    var hasSubscribers: Bool {
        state.withLock { !$0.listeners.isEmpty }
    }

    func subscribe() -> AsyncStream<AutomationEvent> {
        let (stream, continuation) = AsyncStream<AutomationEvent>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            let isIdle = state.withLock {
                $0.listeners[id] = nil
                return $0.listeners.isEmpty && !$0.closed
            }
            if isIdle { onIdle.withLock({ $0 })?() }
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

/// Coordinates synchronous JS `alert`/`confirm`/`prompt` callbacks with async `handleDialog`
/// requests on live tabs without blocking the main actor.
final class LiveDialogCoordinator: Sendable {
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

    init(timeout: Duration = .seconds(5)) {
        self.timeout = timeout
    }

    func present(
        targetId: String,
        request: PageDialogRequest,
        eventBus: LiveAutomationEventBus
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
        eventBus.emit(.dialogOpening(targetId: targetId, dialog: dialog))

        guard eventBus.hasSubscribers else {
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

// MARK: - Per-Tab Document-Isolated Automation State

/// Non-Sendable automation state confined exclusively to `Content`'s `DocumentExecutor.Serial` actor.
final class LiveContentAutomation {
    let nodeRegistry = NodeRegistry()
    var childFrameIDs: [ObjectIdentifier: String] = [:]
    var nextChildFrameID = 1

    var viewportOverride: AutomationViewportOverride?
    var emulatedMediaType: String?
    var emulatedPreferences: ClientHintPreferences?
    var userAgentOverride: String?
    var acceptLanguageOverride: String?
    var platformOverride: String?
    var touchEnabled = false
    var offline = false
    var geolocation: PageGeolocationOverride?

    var targetPreloadScripts: [(id: String, source: String)] = []
    var historyEntries: [AutomationNavigationEntry] = []
    var historyIndex = -1
    var nextHistoryEntryID = 1
    var nextLoaderID = 1
    var currentLoaderID = "loader-1"
    var nextContextID = 1
    var currentContextID: Int?

    var consoleTask: Task<Void, Never>?
    var networkTask: Task<Void, Never>?
    var networkForwarderTargetId: String?
    /// Where to report documents that no client asked for.
    var observer: (targetId: String, eventBus: LiveAutomationEventBus)?
    /// The page of the shell that a client knows is shown.
    var internalPage: InternalPage?
    /// Whether the document arrived by itself and has not fired `load` yet.
    var awaitsLoad = false

    func resetDocumentState() {
        nodeRegistry.reset()
        childFrameIDs.removeAll()
    }

    func stopForwarding() {
        consoleTask?.cancel()
        consoleTask = nil
        networkTask?.cancel()
        networkTask = nil
        networkForwarderTargetId = nil
    }

    func close() {
        stopForwarding()
        currentContextID = nil
        resetDocumentState()
    }
}

private struct LiveViewportSnapshot: Sendable {
    let targetId: String
    let tab: BrowserTab
    let content: Content
    let mediaCapture: any ScriptMediaCaptureProvider
    let permissions: any ScriptPermissionProvider
    let downloadFolder: URL
    let viewportSize: CGSize
    let scale: Double
    let scrollOffset: Double
    let preferences: ClientHintPreferences
    let tabTitle: String
    let tabURL: String
}

private typealias LiveHistoryUpdateMode = Page.AutomationHistoryMode

private enum LivePostInputAction: Sendable {
    case none
    case navigate(url: String, replace: Bool, source: NavigationSource = .direct)
    case reload
}

private struct LiveInputOutcome: Sendable {
    let action: LivePostInputAction
    let scrollOffset: Double?
    let title: String?
    /// What a press asked a context menu on, and where in the viewport, for the window to open.
    var contextMenu: (target: ContextMenuTarget, point: CGPoint)?
}

// MARK: - BrowserAutomationAdapter

/// Live AppKit `AutomationBackend` bridging CDP and WebDriver BiDi directly onto open
/// `Browser`, `BrowserWindow`, `BrowserTab`, and `Viewport` instances without modifying
/// any window chrome.
actor BrowserAutomationAdapter: AutomationBackend {
    nonisolated var browserName: String { "Browser" }
    nonisolated var browserVersion: String { "0.1.0" }
    nonisolated var userAgent: String { BrowserSession.userAgent }

    private weak var browser: Browser?
    private let onCloseBrowser: (@MainActor @Sendable () -> Void)?
    private nonisolated let eventBus = LiveAutomationEventBus()
    private nonisolated let dialogs: LiveDialogCoordinator

    private var nextPreloadID = 1
    private var tabs: LiveTabs?

    init(
        browser: Browser,
        dialogTimeout: Duration = .seconds(5),
        onCloseBrowser: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.browser = browser
        self.dialogs = LiveDialogCoordinator(timeout: dialogTimeout)
        self.onCloseBrowser = onCloseBrowser
    }

    func events() async -> AsyncStream<AutomationEvent> {
        let stream = eventBus.subscribe()
        if tabs == nil, let browser {
            let tabs = LiveTabs(browser: browser, eventBus: eventBus)
            self.tabs = tabs
            eventBus.whenIdle { [weak self] in Task { await self?.stopObserving() } }
            await MainActor.run { [weak eventBus] in
                browser.downloads.listen { eventBus?.emit(Self.event(for: $0)) }
                browser.onTabsChanged = { tabs.report() }
            }
        }
        await tabs?.observe()
        return stream
    }

    private func stopObserving() async {
        guard !eventBus.hasSubscribers, let browser else { return }
        for viewport in await MainActor.run(body: { Self.orderedTabs(in: browser).map(\.viewport) }) {
            if await viewport.content.automationStopObserving(eventBus) {
                await viewport.refreshAfterAutomationMutation()
            }
        }
    }

    func observeNetwork(targetId: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationObserveNetwork(targetId: targetId, eventBus: eventBus)
    }

    /// Reports the tabs that open, close or change, whoever does it.
    @MainActor
    private final class LiveTabs {
        private weak var browser: Browser?
        private let eventBus: LiveAutomationEventBus
        private var known: [AutomationTargetInfo]?
        private var internalPages: [String: InternalPage] = [:]

        nonisolated init(browser: Browser, eventBus: LiveAutomationEventBus) {
            self.browser = browser
            self.eventBus = eventBus
        }

        func report() {
            guard let browser, let before = known else { return }
            let tabs = BrowserAutomationAdapter.orderedTabs(in: browser)
            let now = tabs.map(BrowserAutomationAdapter.targetInfo(for:))
            known = now
            let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
            for info in before where !now.contains(where: { $0.id == info.id }) {
                eventBus.emit(.targetDestroyed(targetId: info.id))
            }
            for (tab, info) in zip(tabs, now) {
                guard let last = old[info.id] else {
                    eventBus.emit(.targetCreated(info))
                    observe(tab, info.id)
                    continue
                }
                if last != info { eventBus.emit(.targetInfoChanged(info)) }
                if let page = tab.page, page != internalPages[info.id], eventBus.hasSubscribers {
                    Task { [content = tab.viewport.content, eventBus] in
                        await content.automationInternalPageArrived(
                            page,
                            targetId: info.id,
                            eventBus: eventBus
                        )
                    }
                }
            }
            remember(tabs)
        }

        func observe() {
            guard let browser else { return }
            report()
            let tabs = BrowserAutomationAdapter.orderedTabs(in: browser)
            known = tabs.map(BrowserAutomationAdapter.targetInfo(for:))
            remember(tabs)
            for tab in tabs { observe(tab, tab.id.raw.uuidString) }
        }

        private func remember(_ tabs: [BrowserTab]) {
            internalPages = [:]
            for tab in tabs { internalPages[tab.id.raw.uuidString] = tab.page }
        }

        private func observe(_ tab: BrowserTab, _ targetId: String) {
            guard eventBus.hasSubscribers else { return }
            Task { [content = tab.viewport.content, eventBus] in
                await content.automationObserve(targetId: targetId, eventBus: eventBus)
            }
        }

        /// The browser closes and has reported its tabs.
        func end() {
            known = nil
            browser?.onTabsChanged = nil
        }
    }

    // MARK: - Targets & Contexts

    func listTargets() async -> [AutomationTargetInfo] {
        guard let browser else { return [] }
        return await MainActor.run {
            Self.orderedTabs(in: browser).map(Self.targetInfo(for:))
        }
    }

    func createTarget(
        url: String,
        width: Int?,
        height: Int?,
        userContextId: String?
    ) async throws -> AutomationTargetInfo {
        if let userContextId, userContextId != "default" {
            throw AutomationError.userContextNotFound(userContextId)
        }
        guard let browser else {
            throw AutomationError.internalError("Browser is no longer running")
        }

        let snapshot: LiveViewportSnapshot = await MainActor.run {
            let tab = browser.openTab(showing: nil)
            return Self.makeSnapshot(for: tab)
        }

        if let width, let height, width > 0, height > 0 {
            await snapshot.content.automationSetViewport(
                AutomationViewportOverride(width: width, height: height),
                snapshot: snapshot
            )
        }

        await tabs?.report()

        let targetURL = url.isEmpty ? "about:blank" : url
        let wait: AutomationWaitUntil =
            targetURL.lowercased() == "about:blank" ? .interactive : .complete
        _ = try await navigate(
            targetId: snapshot.targetId,
            url: targetURL,
            frameId: nil,
            waitUntil: wait
        )

        return await MainActor.run { Self.targetInfo(for: snapshot.tab) }
    }

    func closeTarget(_ targetId: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        dialogs.cancel(targetId: targetId)
        await snapshot.content.automationCleanup(targetId: targetId, eventBus: eventBus)
        await MainActor.run {
            snapshot.tab.close()
        }
        await tabs?.report()
    }

    func activateTarget(_ targetId: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await MainActor.run {
            if let window = snapshot.tab.host as? BrowserWindow {
                window.select(snapshot.tab)
                window.window?.makeKeyAndOrderFront(nil)
            }
            snapshot.tab.viewport.setDocumentHidden(false)
        }
    }

    func closeBrowser() async {
        dialogs.cancelAll()
        if let browser {
            await tabs?.end()
            let snapshots: [LiveViewportSnapshot] = await MainActor.run {
                Self.orderedTabs(in: browser).map(Self.makeSnapshot(for:))
            }
            for snapshot in snapshots {
                await snapshot.content.automationCleanup(
                    targetId: snapshot.targetId,
                    eventBus: eventBus
                )
                eventBus.emit(.targetDestroyed(targetId: snapshot.targetId))
            }
            let closeHook = onCloseBrowser
            await MainActor.run {
                if let closeHook {
                    closeHook()
                } else {
                    for tab in browser.tabs {
                        tab.close()
                    }
                }
            }
        }
        eventBus.close()
    }

    // MARK: - Navigation & Frames

    func navigate(
        targetId: String,
        url: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil
    ) async throws -> AutomationNavigateResult {
        try await performNavigate(
            targetId: targetId,
            rawURL: url,
            frameId: frameId,
            waitUntil: waitUntil,
            historyMode: .push
        )
    }

    private func performNavigate(
        targetId: String,
        rawURL: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil,
        historyMode: LiveHistoryUpdateMode,
        source: NavigationSource = .direct
    ) async throws -> AutomationNavigateResult {
        if let frameId, frameId != targetId {
            throw AutomationError.frameNotFound(frameId)
        }
        guard let url = Self.resolveNavigationURL(rawURL) else {
            throw AutomationError.invalidParams("Invalid URL: \(rawURL)")
        }

        let snapshot = try await resolveSnapshot(for: targetId)
        if let page = InternalPage(url: url) {
            let result = try await snapshot.content.automationShow(
                page,
                snapshot: snapshot,
                historyMode: historyMode,
                eventBus: eventBus
            )
            await tabs?.report()
            return result
        }
        let globalPreloads = eventBus.globalPreloads.withLock { $0.map(\.source) }
        let requestedAddress = url.absoluteString

        await MainActor.run {
            snapshot.tab.beginAutomationNavigation(address: requestedAddress)
        }

        do {
            let outcome = try await snapshot.content.automationNavigate(
                to: url,
                source: source,
                snapshot: snapshot,
                waitUntil: waitUntil,
                globalPreloads: globalPreloads,
                historyMode: historyMode,
                eventBus: eventBus,
                dialogs: dialogs
            )
            switch outcome {
            case .page(let navigation, let result):
                await MainActor.run {
                    snapshot.tab.commitAutomationNavigation(navigation, requested: requestedAddress)
                }
                await tabs?.report()
                return result
            case .download(let download, let result):
                await MainActor.run {
                    snapshot.tab.finishAutomationNavigation(as: download, id: result.loaderId)
                }
                return result
            }
        } catch {
            await MainActor.run {
                snapshot.tab.failAutomationNavigation(error)
            }
            if let autoError = error as? AutomationError {
                throw autoError
            }
            if error is CancellationError {
                throw AutomationError.navigationFailed("Navigation canceled")
            }
            throw AutomationError.navigationFailed(String(describing: error))
        }
    }

    func reload(targetId: String, ignoreCache: Bool) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        let currentURL = await snapshot.content.automationCurrentURL() ?? snapshot.tabURL
        let session = snapshot.content.session
        let previousDisable = await session.isCacheDisabled
        if ignoreCache && !previousDisable {
            await session.setCacheDisabled(true)
        }
        defer {
            if ignoreCache && !previousDisable {
                Task { await session.setCacheDisabled(false) }
            }
        }
        _ = try await performNavigate(
            targetId: targetId,
            rawURL: currentURL.isEmpty ? "about:blank" : currentURL,
            frameId: nil,
            waitUntil: .complete,
            historyMode: .reload
        )
    }

    func stopLoading(targetId: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await MainActor.run {
            snapshot.tab.stopLoading()
        }
    }

    func navigationHistory(targetId: String) async throws -> AutomationNavigationHistory {
        let snapshot = try await resolveSnapshot(for: targetId)
        return await snapshot.content.automationNavigationHistory(
            fallbackURL: snapshot.tabURL,
            fallbackTitle: snapshot.tabTitle
        )
    }

    func navigateToHistoryEntry(targetId: String, entryId: Int) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        let (index, url) = try await snapshot.content.automationHistoryTarget(
            entryId: entryId,
            fallbackURL: snapshot.tabURL,
            fallbackTitle: snapshot.tabTitle
        )
        _ = try await performNavigate(
            targetId: targetId,
            rawURL: url,
            frameId: nil,
            waitUntil: .complete,
            historyMode: .selectIndex(index)
        )
    }

    func traverseHistory(targetId: String, delta: Int) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        let (index, url) = try await snapshot.content.automationHistoryTarget(
            delta: delta,
            fallbackURL: snapshot.tabURL,
            fallbackTitle: snapshot.tabTitle
        )
        _ = try await performNavigate(
            targetId: targetId,
            rawURL: url,
            frameId: nil,
            waitUntil: .complete,
            historyMode: .selectIndex(index)
        )
    }

    func frameTree(targetId: String) async throws -> AutomationFrameInfo {
        let snapshot = try await resolveSnapshot(for: targetId)
        return await snapshot.content.automationFrameTree(
            targetId: targetId,
            fallbackURL: snapshot.tabURL
        )
    }

    // MARK: - Layout, Screenshots & Window Bounds

    func layoutMetrics(targetId: String) async throws -> AutomationLayoutMetrics {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationLayoutMetrics(snapshot: snapshot)
    }

    func captureScreenshot(
        targetId: String,
        options: AutomationScreenshotOptions
    ) async throws -> Data {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationCaptureScreenshot(
            snapshot: snapshot,
            options: options
        )
    }

    func getWindowBounds(targetId: String) async throws -> AutomationWindowBounds {
        let snapshot = try await resolveSnapshot(for: targetId)
        return await MainActor.run {
            guard let browserWindow = snapshot.tab.host as? BrowserWindow,
                let nsWindow = browserWindow.window
            else {
                return AutomationWindowBounds(
                    width: Int(snapshot.viewportSize.width.rounded()),
                    height: Int(snapshot.viewportSize.height.rounded())
                )
            }
            let frame = nsWindow.frame
            let state: String
            if nsWindow.isMiniaturized {
                state = "minimized"
            } else if nsWindow.styleMask.contains(.fullScreen) {
                state = "fullscreen"
            } else {
                state = "normal"
            }
            let screenHeight =
                (nsWindow.screen ?? NSScreen.main)?.frame.maxY ?? frame.maxY
            let top = Int((screenHeight - frame.maxY).rounded())
            return AutomationWindowBounds(
                left: Int(frame.minX.rounded()),
                top: max(0, top),
                width: Int(frame.width.rounded()),
                height: Int(frame.height.rounded()),
                windowState: state
            )
        }
    }

    func setWindowBounds(targetId: String, bounds: AutomationWindowBounds) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await MainActor.run {
            guard let browserWindow = snapshot.tab.host as? BrowserWindow,
                let nsWindow = browserWindow.window
            else { return }
            let width = max(1, CGFloat(bounds.width))
            let height = max(1, CGFloat(bounds.height))
            let screenHeight =
                (nsWindow.screen ?? NSScreen.main)?.frame.maxY ?? (CGFloat(bounds.top) + height)
            let originY = screenHeight - CGFloat(bounds.top) - height
            nsWindow.setFrame(
                NSRect(x: CGFloat(bounds.left), y: originY, width: width, height: height),
                display: true
            )
            nsWindow.contentView?.layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Runtime & Preload Scripts

    func evaluate(
        targetId: String,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        try await evaluate(
            targetId: targetId,
            frameId: frameId,
            expression: expression,
            awaitPromise: awaitPromise,
            returnByValue: returnByValue,
            objectGroup: objectGroup,
            timeout: nil
        )
    }

    /// - Parameter timeout: How long to await a promise. The page runs nothing else meanwhile.
    func evaluate(
        targetId: String,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?,
        timeout: Duration?
    ) async throws -> AutomationEvalResult {
        let snapshot = try await resolveSnapshot(for: targetId)
        let (result, title) = try await snapshot.content.automationEvaluate(
            snapshot: snapshot,
            frameId: frameId,
            expression: expression,
            awaitPromise: awaitPromise,
            returnByValue: returnByValue,
            objectGroup: objectGroup,
            timeout: timeout
        )
        await MainActor.run {
            if let title { snapshot.tab.syncAutomationTitle(title) }
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
        return result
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
        let snapshot = try await resolveSnapshot(for: targetId)
        let (result, title) = try await snapshot.content.automationCallFunctionOn(
            snapshot: snapshot,
            frameId: frameId,
            functionDeclaration: functionDeclaration,
            objectId: objectId,
            arguments: arguments,
            awaitPromise: awaitPromise,
            returnByValue: returnByValue,
            objectGroup: objectGroup
        )
        await MainActor.run {
            if let title { snapshot.tab.syncAutomationTitle(title) }
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
        return result
    }

    func getProperties(
        targetId: String,
        objectId: String,
        ownProperties: Bool
    ) async throws -> [AutomationPropertyDescriptor] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetProperties(
            targetId: targetId,
            objectId: objectId,
            ownProperties: ownProperties
        )
    }

    func releaseObject(targetId: String, objectId: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationReleaseObject(objectId)
    }

    func releaseObjectGroup(targetId: String, objectGroup: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationReleaseObjectGroup(objectGroup)
    }

    func addPreloadScript(targetId: String?, source: String) async throws -> String {
        let id = "preload-\(nextPreloadID)"
        nextPreloadID += 1
        if let targetId {
            let snapshot = try await resolveSnapshot(for: targetId)
            await snapshot.content.automationAddPreloadScript(id: id, source: source)
        } else {
            eventBus.globalPreloads.withLock { $0.append((id: id, source: source)) }
        }
        return id
    }

    func removePreloadScript(identifier: String) async throws {
        let isGlobal = eventBus.globalPreloads.withLock { scripts in
            guard let index = scripts.firstIndex(where: { $0.id == identifier }) else { return false }
            scripts.remove(at: index)
            return true
        }
        if isGlobal { return }
        guard let browser else { return }
        let contents: [Content] = await MainActor.run {
            Self.orderedTabs(in: browser).map(\.viewport.content)
        }
        for content in contents {
            if await content.automationRemovePreloadScript(id: identifier) {
                return
            }
        }
    }

    // MARK: - DOM

    func getDocument(targetId: String, depth: Int, pierce: Bool) async throws -> AutomationDOMNode {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetDocument(
            snapshot: snapshot,
            depth: depth,
            pierce: pierce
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
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationDescribeNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId,
            depth: depth,
            pierce: pierce
        )
    }

    func querySelector(targetId: String, nodeId: Int, selector: String) async throws -> Int? {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationQuerySelector(
            snapshot: snapshot,
            nodeId: nodeId,
            selector: selector
        )
    }

    func querySelectorAll(targetId: String, nodeId: Int, selector: String) async throws -> [Int] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationQuerySelectorAll(
            snapshot: snapshot,
            nodeId: nodeId,
            selector: selector
        )
    }

    func locateNodes(
        targetId: String,
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) async throws -> [AutomationRemoteObject] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationLocateNodes(
            snapshot: snapshot,
            frameId: frameId,
            locator: locator,
            maxNodeCount: maxNodeCount,
            startNodeIds: startNodeIds
        )
    }

    func getOuterHTML(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> String {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetOuterHTML(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    func setOuterHTML(targetId: String, nodeId: Int, outerHTML: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        try await snapshot.content.automationSetOuterHTML(nodeId: nodeId, outerHTML: outerHTML)
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    func getAttributes(targetId: String, nodeId: Int) async throws -> [String] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetAttributes(nodeId: nodeId)
    }

    func setAttributeValue(
        targetId: String,
        nodeId: Int,
        name: String,
        value: String
    ) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        try await snapshot.content.automationSetAttributeValue(
            nodeId: nodeId,
            name: name,
            value: value
        )
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    func removeAttribute(targetId: String, nodeId: Int, name: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        try await snapshot.content.automationRemoveAttribute(nodeId: nodeId, name: name)
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    func getBoxModel(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> AutomationBoxModel {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetBoxModel(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    func getContentQuads(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> [[Double]] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetContentQuads(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
    }

    func resolveNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectGroup: String?
    ) async throws -> AutomationRemoteObject {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationResolveNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectGroup: objectGroup
        )
    }

    func requestNode(targetId: String, objectId: String) async throws -> Int {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationRequestNode(
            targetId: targetId,
            objectId: objectId
        )
    }

    func focusNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        try await snapshot.content.automationFocusNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    func scrollIntoViewIfNeeded(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        let newScroll = try await snapshot.content.automationScrollIntoViewIfNeeded(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation(scrollOffset: newScroll)
        }
    }

    func setFileInputFiles(
        targetId: String,
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        try await snapshot.content.automationSetFileInputFiles(
            snapshot: snapshot,
            files: files,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    func nodeForLocation(
        targetId: String,
        x: Int,
        y: Int
    ) async throws -> (backendNodeId: Int, frameId: String, nodeId: Int?)? {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationNodeForLocation(
            snapshot: snapshot,
            x: x,
            y: y
        )
    }

    // MARK: - Accessibility

    func getFullAXTree(
        targetId: String,
        depth: Int?,
        frameId: String?
    ) async throws -> [AutomationAXNode] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetFullAXTree(
            snapshot: snapshot,
            depth: depth,
            frameId: frameId
        )
    }

    func getPartialAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) async throws -> [AutomationAXNode] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetPartialAXTree(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId,
            fetchRelatives: fetchRelatives
        )
    }

    func queryAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) async throws -> [AutomationAXNode] {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationQueryAXTree(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId,
            accessibleName: accessibleName,
            role: role
        )
    }

    // MARK: - Input

    func dispatchMouseEvent(targetId: String, event: AutomationMouseEvent) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        let outcome = try await snapshot.content.automationDispatchMouseEvent(
            snapshot: snapshot,
            event: event
        )
        try await applyInputOutcome(outcome, snapshot: snapshot)
    }

    func dispatchKeyEvent(targetId: String, event: AutomationKeyEvent) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        let outcome = try await snapshot.content.automationDispatchKeyEvent(
            snapshot: snapshot,
            event: event
        )
        try await applyInputOutcome(outcome, snapshot: snapshot)
    }

    func insertText(targetId: String, text: String) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        let title = try await snapshot.content.automationInsertText(
            snapshot: snapshot,
            text: text
        )
        await MainActor.run {
            if let title { snapshot.tab.syncAutomationTitle(title) }
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    private func applyInputOutcome(
        _ outcome: LiveInputOutcome,
        snapshot: LiveViewportSnapshot
    ) async throws {
        await MainActor.run {
            if let title = outcome.title { snapshot.tab.syncAutomationTitle(title) }
            snapshot.tab.viewport.refreshAfterAutomationMutation(scrollOffset: outcome.scrollOffset)
            // A right click from a client opens the menu the user's own would.
            if let menu = outcome.contextMenu {
                snapshot.tab.viewport.openContextMenu(for: menu.target, atPagePoint: menu.point)
            }
        }
        switch outcome.action {
        case .none:
            break
        case .navigate(let url, let replace, let source):
            // Only the client may open a page the shell draws. A document may not.
            guard Self.resolveNavigationURL(url).flatMap(InternalPage.init(url:)) == nil else { return }
            _ = try await performNavigate(
                targetId: snapshot.targetId,
                rawURL: url,
                frameId: nil,
                waitUntil: .complete,
                historyMode: replace ? .replace : .push,
                source: source
            )
        case .reload:
            try await reload(targetId: snapshot.targetId, ignoreCache: false)
        }
    }

    // MARK: - Downloads

    func setDownloadBehavior(_ behavior: AutomationDownloadBehavior?, userContextId: String?) async throws {
        if let userContextId, userContextId != "default" {
            throw AutomationError.userContextNotFound(userContextId)
        }
        try await MainActor.run { [browser] in
            try browser?.downloads.behaviors.set(behavior, for: userContextId)
        }
    }

    func setAdBlockingEnabled(_ isEnabled: Bool) async throws {
        await MainActor.run { [browser] in browser?.adBlocker.setOverride(isEnabled) }
    }

    func cancelDownload(_ id: String) async throws {
        try await MainActor.run { [browser] in
            guard let id = UUID(uuidString: id), let downloads = browser?.downloads,
                downloads.entries.contains(where: { $0.id == id })
            else { throw AutomationError.invalidParams("No download found for the given GUID") }
            downloads.cancel(id)
        }
    }

    @MainActor
    private static func event(for change: DownloadList.Change) -> AutomationEvent {
        switch change {
        case .added(let entry):
            return .downloadStarted(
                targetId: entry.tab.raw.uuidString,
                frameId: entry.frameID ?? entry.tab.raw.uuidString,
                navigationId: entry.navigationID,
                id: entry.id.uuidString,
                url: entry.url?.absoluteString ?? "",
                filename: entry.filename
            )
        case .updated(let entry):
            return .downloadChanged(entry.progress)
        }
    }

    // MARK: - Emulation, Network & Cookies

    func setViewport(targetId: String, override: AutomationViewportOverride?) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationSetViewport(override, snapshot: snapshot)
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    func setEmulatedMedia(targetId: String, media: AutomationEmulatedMedia) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationSetEmulatedMedia(
            media,
            basePreferences: snapshot.preferences
        )
        await MainActor.run {
            snapshot.tab.viewport.refreshAfterAutomationMutation()
        }
    }

    func setUserAgent(
        targetId: String,
        userAgent: String,
        acceptLanguage: String?,
        platform: String?
    ) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationSetUserAgent(
            userAgent,
            acceptLanguage: acceptLanguage,
            platform: platform
        )
    }

    func setTouchEnabled(targetId: String, enabled: Bool) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationSetTouchEnabled(enabled)
    }

    func setGeolocation(targetId: String, geolocation: AutomationGeolocation?) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationSetGeolocation(geolocation)
    }

    func setPermission(_ permission: AutomationPermission, to state: ScriptPermissionState) async throws {
        await MainActor.run { [browser] in
            guard let browser else { return }
            browser.automationPermissions.set(permission, to: state)
            for tab in browser.tabs { tab.permissions.automationChanged() }
        }
    }

    func resetPermissions() async throws {
        await MainActor.run { [browser] in
            guard let browser else { return }
            browser.automationPermissions.reset()
            for tab in browser.tabs { tab.permissions.automationChanged() }
        }
    }

    func setOffline(targetId: String, offline: Bool) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationSetOffline(offline)
    }

    func setCacheDisabled(targetId: String, disabled: Bool) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.automationSetCacheDisabled(disabled)
    }

    func setExtraHTTPHeaders(targetId: String, headers: [String: String]) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.session.setExtraHTTPHeaders(headers)
    }

    func setBlockedURLs(targetId: String, patterns: [String]) async throws {
        let snapshot = try await resolveSnapshot(for: targetId)
        await snapshot.content.session.setBlockedURLPatterns(patterns)
    }

    func getCookies(targetId: String?, urls: [String]?) async throws -> [AutomationCookie] {
        let session = try await resolveSession(for: targetId)
        let parsedURLs = urls?.compactMap(URL.init(string:))
        return await session.allCookies(matching: parsedURLs).map(Self.automationCookie(from:))
    }

    func setCookie(targetId: String?, cookie: AutomationCookie, url: String?) async throws {
        let session = try await resolveSession(for: targetId)
        let parsedURL = url.flatMap(URL.init(string:))
        await session.setCookie(Self.sessionCookie(from: cookie), url: parsedURL)
    }

    func deleteCookies(
        targetId: String?,
        name: String,
        url: String?,
        domain: String?,
        path: String?
    ) async throws {
        let session = try await resolveSession(for: targetId)
        let parsedURL = url.flatMap(URL.init(string:))
        await session.deleteCookies(name: name, domain: domain, path: path, url: parsedURL)
    }

    func clearCookies(targetId: String?) async throws {
        let session = try await resolveSession(for: targetId)
        await session.clearCookies()
    }

    func getResponseBody(
        targetId: String,
        requestId: String
    ) async throws -> (body: Data, base64Encoded: Bool) {
        let snapshot = try await resolveSnapshot(for: targetId)
        return try await snapshot.content.automationGetResponseBody(requestId: requestId)
    }

    // MARK: - Dialogs

    nonisolated func handleDialog(
        targetId: String,
        accept: Bool,
        promptText: String?
    ) async throws {
        try dialogs.resolve(targetId: targetId, accept: accept, promptText: promptText)
    }

    // MARK: - Helpers

    private func resolveSnapshot(for targetId: String) async throws -> LiveViewportSnapshot {
        guard let browser else {
            throw AutomationError.targetNotFound(targetId)
        }
        let found: LiveViewportSnapshot? = await MainActor.run {
            guard
                let tab = Self.orderedTabs(in: browser).first(where: {
                    $0.id.raw.uuidString == targetId
                })
            else { return nil }
            return Self.makeSnapshot(for: tab)
        }
        guard let found else {
            throw AutomationError.targetNotFound(targetId)
        }
        return found
    }

    private func resolveSession(for targetId: String?) async throws -> BrowserSession {
        if let targetId {
            let snapshot = try await resolveSnapshot(for: targetId)
            return snapshot.content.session
        }
        guard let browser else {
            throw AutomationError.internalError("Browser is no longer running")
        }
        return await MainActor.run { browser.browserSession }
    }

    @MainActor
    private static func orderedTabs(in browser: Browser) -> [BrowserTab] {
        var result: [BrowserTab] = []
        var seen = Set<ObjectIdentifier>()
        for window in browser.windows {
            for entry in window.strip.tabs {
                if let tab = window.tabs[entry.id],
                    seen.insert(ObjectIdentifier(tab)).inserted
                {
                    result.append(tab)
                }
            }
            for tab in window.tabs.values where seen.insert(ObjectIdentifier(tab)).inserted {
                result.append(tab)
            }
        }
        return result
    }

    @MainActor
    private static func makeSnapshot(for tab: BrowserTab) -> LiveViewportSnapshot {
        let cssSize = tab.viewport.cssSize
        let viewportSize =
            (cssSize.width > 0 && cssSize.height > 0)
            ? cssSize
            : CGSize(width: 1280, height: 800)
        let scale = max(1, Double(tab.viewport.window?.backingScaleFactor ?? 1))
        let urlString = tab.current?.absoluteString ?? "about:blank"
        return LiveViewportSnapshot(
            targetId: tab.id.raw.uuidString,
            tab: tab,
            content: tab.viewport.content,
            mediaCapture: tab.automationMediaCapture,
            permissions: tab.permissions,
            downloadFolder: tab.downloadFolder,
            viewportSize: viewportSize,
            scale: scale,
            scrollOffset: tab.viewport.currentScrollOffset,
            preferences: tab.viewport.clientHintPreferences,
            tabTitle: tab.title,
            tabURL: urlString
        )
    }

    @MainActor
    private static func targetInfo(for tab: BrowserTab) -> AutomationTargetInfo {
        AutomationTargetInfo(
            id: tab.id.raw.uuidString,
            type: "page",
            title: tab.title,
            url: tab.current?.absoluteString ?? "about:blank",
            attached: false,
            openerId: nil,
            browserContextId: "default"
        )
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

// MARK: - Content Document-Executor Automation Operations

extension Content {
    private var automation: LiveContentAutomation {
        if let existing = automationState { return existing }
        let created = LiveContentAutomation()
        automationState = created
        return created
    }

    /// The viewport that a client chose in place of the one the window has.
    var automationViewport: (size: CGSize, scale: Double)? {
        guard let override = automationState?.viewportOverride else { return nil }
        let size = CGSize(width: max(1, override.width), height: max(1, override.height))
        return (size, override.deviceScaleFactor > 0 ? override.deviceScaleFactor : 1)
    }

    private func effectiveViewport(from snapshot: LiveViewportSnapshot) -> (
        size: CGSize, scale: Double
    ) {
        automationViewport ?? (snapshot.viewportSize, snapshot.scale)
    }

    private func ensureAutomationPage(snapshot: LiveViewportSnapshot) async throws -> Page {
        if let page { return page }
        let (size, scale) = effectiveViewport(from: snapshot)
        guard let blankURL = URL(string: "about:blank") else {
            throw AutomationError.internalError("Failed to build about:blank URL")
        }
        let loaded = try await Page.loadAutomationPage(
            blankURL,
            session: session,
            viewport: LayoutViewport(size: size, scale: scale),
            preferences: automationState?.emulatedPreferences ?? snapshot.preferences,
            visibility: visibility,
            networkLog: networkLog,
            mediaCapture: snapshot.mediaCapture,
            permissions: snapshot.permissions,
            midiDevices: CoreMIDIDevices(),
            waitingFor: .interactive,
            automation: makeAutomationOptions(
                targetId: snapshot.targetId,
                globalPreloads: [],
                eventBus: nil,
                dialogs: nil
            ),
            isolation: self
        )
        _ = await installAutomationPage(loaded)
        guard let installed = page else {
            throw AutomationError.targetNotFound(snapshot.targetId)
        }
        return installed
    }

    fileprivate func automationCurrentURL() -> String? {
        page?.url.absoluteString
    }

    fileprivate func automationCleanup(targetId: String, eventBus: LiveAutomationEventBus) {
        if let oldContext = automationState?.currentContextID {
            eventBus.emit(.executionContextDestroyed(targetId: targetId, contextId: oldContext))
        }
        automationState?.close()
    }

    // MARK: Navigation & History

    fileprivate enum NavigateOutcome: Sendable {
        case page(Content.Navigation, AutomationNavigateResult)
        case download(Download, AutomationNavigateResult)
    }

    fileprivate func automationNavigate(
        to url: URL,
        source: NavigationSource,
        snapshot: LiveViewportSnapshot,
        waitUntil: AutomationWaitUntil,
        globalPreloads: [String],
        historyMode: LiveHistoryUpdateMode,
        eventBus: LiveAutomationEventBus,
        dialogs: LiveDialogCoordinator
    ) async throws -> NavigateOutcome {
        let state = automation
        ensureNetworkForwarder(targetId: snapshot.targetId, eventBus: eventBus)

        let previousLoaderID = state.currentLoaderID
        let loaderId = "loader-\(state.nextLoaderID)"
        state.nextLoaderID += 1
        state.currentLoaderID = loaderId
        eventBus.emit(
            .navigationStarted(
                targetId: snapshot.targetId,
                frameId: snapshot.targetId,
                url: url.absoluteString,
                navigationId: loaderId
            )
        )

        let (size, scale) = effectiveViewport(from: snapshot)
        let options = makeAutomationOptions(
            targetId: snapshot.targetId,
            globalPreloads: globalPreloads,
            eventBus: eventBus,
            dialogs: dialogs
        )
        let completion: Page.LoadCompletion =
            switch waitUntil {
            case .none, .interactive: .interactive
            case .complete: .windowLoad(timeout: .seconds(30))
            }

        guard page?.confirmUnload(session: session) != false else {
            state.currentLoaderID = previousLoaderID
            throw CancellationError()
        }
        let loadedPage: Page
        do {
            loadedPage = try await Page.loadAutomationPage(
                url,
                source: source,
                session: session,
                viewport: LayoutViewport(size: size, scale: scale),
                previousHistory: page?.history,
                historyMode: historyMode,
                preferences: state.emulatedPreferences ?? snapshot.preferences,
                visibility: visibility,
                downloadFolder: snapshot.downloadFolder,
                networkLog: networkLog,
                mediaCapture: snapshot.mediaCapture,
                permissions: snapshot.permissions,
                midiDevices: CoreMIDIDevices(),
                waitingFor: completion,
                automation: options,
                isolation: self
            )
        } catch let transfer as Page.DownloadStarted {
            state.currentLoaderID = previousLoaderID
            let result = AutomationNavigateResult.download(
                frameId: snapshot.targetId,
                loaderId: loaderId,
                url: url
            )
            return .download(transfer.download, result)
        }

        state.consoleTask?.cancel()
        if let oldContext = state.currentContextID {
            eventBus.emit(
                .executionContextDestroyed(targetId: snapshot.targetId, contextId: oldContext)
            )
        }

        let navigation = await installAutomationPage(loadedPage)

        let contextId = state.nextContextID
        state.nextContextID += 1
        state.currentContextID = contextId

        recordHistory(
            url: loadedPage.url.absoluteString,
            title: loadedPage.title,
            mode: historyMode,
            in: state
        )

        announce(loadedPage, contextId: contextId, targetId: snapshot.targetId, eventBus: eventBus)
        announceLoad(of: loadedPage, targetId: snapshot.targetId, eventBus: eventBus)
        state.awaitsLoad = false

        let result = AutomationNavigateResult(
            frameId: snapshot.targetId,
            loaderId: loaderId,
            url: loadedPage.url.absoluteString,
            errorText: nil
        )
        return .page(navigation, result)
    }

    /// Reports the document that the content just installed, and forwards its console.
    private func announce(
        _ page: Page,
        contextId: Int,
        targetId: String,
        eventBus: LiveAutomationEventBus
    ) {
        let state = automation
        state.internalPage = nil
        let now = Date().timeIntervalSince1970
        let frame = buildFrameTree(for: page, targetId: targetId, id: targetId, parentId: nil, name: "")
        eventBus.emit(.frameNavigated(targetId: targetId, frame: frame))
        eventBus.emit(
            .executionContextCreated(
                targetId: targetId,
                contextId: contextId,
                frameId: targetId,
                origin: page.automationSecurityOrigin,
                name: ""
            )
        )
        eventBus.emit(
            .domContentLoaded(
                targetId: targetId,
                frameId: targetId,
                url: page.url.absoluteString,
                timestamp: now
            )
        )
        eventBus.emit(
            .lifecycleEvent(
                targetId: targetId,
                frameId: targetId,
                loaderId: state.currentLoaderID,
                name: "DOMContentLoaded",
                timestamp: now
            )
        )
        state.consoleTask?.cancel()
        state.consoleTask = Self.startConsoleForwarder(
            console: page.console,
            targetId: targetId,
            eventBus: eventBus
        )
    }

    private func announceLoad(of page: Page, targetId: String, eventBus: LiveAutomationEventBus) {
        let now = Date().timeIntervalSince1970
        eventBus.emit(
            .loadEventFired(
                targetId: targetId,
                frameId: targetId,
                url: page.url.absoluteString,
                timestamp: now
            )
        )
        eventBus.emit(
            .lifecycleEvent(
                targetId: targetId,
                frameId: targetId,
                loaderId: automation.currentLoaderID,
                name: "load",
                timestamp: now
            )
        )
    }

    /// Reports what this tab shows from now on, also when the user navigates it. The page cannot tell.
    fileprivate func automationObserve(targetId: String, eventBus: LiveAutomationEventBus) {
        let state = automation
        state.observer = (targetId, eventBus)
        guard let page, state.consoleTask == nil else { return }
        state.awaitsLoad = !page.automationHasLoaded
        if state.currentContextID == nil {
            state.currentContextID = state.nextContextID
            state.nextContextID += 1
        }
        state.consoleTask = Self.startConsoleForwarder(
            console: page.console,
            targetId: targetId,
            eventBus: eventBus
        )
    }

    fileprivate func automationObserveNetwork(targetId: String, eventBus: LiveAutomationEventBus) {
        ensureNetworkForwarder(targetId: targetId, eventBus: eventBus)
    }

    /// The last client left.
    /// - Returns: Whether the page must take the size of its window again.
    fileprivate func automationStopObserving(_ eventBus: LiveAutomationEventBus) -> Bool {
        // A new client can have connected meanwhile, and observes this tab already.
        guard !eventBus.hasSubscribers, let state = automationState else { return false }
        state.observer = nil
        state.internalPage = nil
        state.stopForwarding()
        networkLog.isObserved = false
        defer { state.viewportOverride = nil }
        return state.viewportOverride != nil
    }

    /// The user, or the page itself, brought a new document.
    func automationDocumentArrived() {
        guard let page, let state = automationState, let (targetId, eventBus) = state.observer else { return }
        state.currentLoaderID = "loader-\(state.nextLoaderID)"
        state.nextLoaderID += 1
        eventBus.emit(
            .navigationStarted(
                targetId: targetId,
                frameId: targetId,
                url: page.url.absoluteString,
                navigationId: state.currentLoaderID
            )
        )
        if let oldContext = state.currentContextID {
            eventBus.emit(.executionContextDestroyed(targetId: targetId, contextId: oldContext))
        }
        let contextId = state.nextContextID
        state.nextContextID += 1
        state.currentContextID = contextId
        announce(page, contextId: contextId, targetId: targetId, eventBus: eventBus)
        if networkLog.isObserved { ensureNetworkForwarder(targetId: targetId, eventBus: eventBus) }
        state.awaitsLoad = true
        automationReportLoad()
    }

    func automationReportLoad() {
        guard let page, let state = automationState, state.awaitsLoad, page.automationHasLoaded else {
            return
        }
        state.awaitsLoad = false
        guard let (targetId, eventBus) = state.observer else { return }
        announceLoad(of: page, targetId: targetId, eventBus: eventBus)
    }

    /// Shows a page the shell draws itself. It has no document, so the client gets its address and
    /// load events but no execution context.
    fileprivate func automationShow(
        _ internalPage: InternalPage,
        snapshot: LiveViewportSnapshot,
        historyMode: LiveHistoryUpdateMode,
        eventBus: LiveAutomationEventBus
    ) async throws -> AutomationNavigateResult {
        let state = automation
        let targetId = snapshot.targetId
        let url = internalPage.url.absoluteString
        guard page?.confirmUnload(session: session) != false else {
            throw AutomationError.navigationFailed("Navigation canceled")
        }
        let loaderId = automationLeave(for: internalPage, targetId: targetId, eventBus: eventBus)
        // The tab also closes the document, in a task of its own. The document has agreed to go, so
        // close it first: the tab would ask it again.
        closeDocument()
        await MainActor.run {
            if snapshot.tab.page != internalPage { snapshot.tab.show(internalPage) }
        }
        recordHistory(url: url, title: internalPage.title, mode: historyMode, in: state)

        announceInternalPage(url, loaderId: loaderId, targetId: targetId, eventBus: eventBus)
        return AutomationNavigateResult(frameId: targetId, loaderId: loaderId, url: url)
    }

    /// Reports that the document goes away for a page of the shell.
    /// - Returns: The loader of that page.
    private func automationLeave(
        for internalPage: InternalPage,
        targetId: String,
        eventBus: LiveAutomationEventBus
    ) -> String {
        let state = automation
        state.internalPage = internalPage
        let loaderId = "loader-\(state.nextLoaderID)"
        state.nextLoaderID += 1
        state.currentLoaderID = loaderId
        eventBus.emit(
            .navigationStarted(
                targetId: targetId,
                frameId: targetId,
                url: internalPage.url.absoluteString,
                navigationId: loaderId
            )
        )
        state.consoleTask?.cancel()
        automationDocumentLeft(targetId: targetId, eventBus: eventBus)
        return loaderId
    }

    private func announceInternalPage(
        _ url: String,
        loaderId: String,
        targetId: String,
        eventBus: LiveAutomationEventBus
    ) {
        let now = Date().timeIntervalSince1970
        eventBus.emit(
            .frameNavigated(
                targetId: targetId,
                frame: AutomationFrameInfo(id: targetId, loaderId: loaderId, url: url)
            )
        )
        eventBus.emit(
            .domContentLoaded(targetId: targetId, frameId: targetId, url: url, timestamp: now)
        )
        eventBus.emit(.loadEventFired(targetId: targetId, frameId: targetId, url: url, timestamp: now))
        for name in ["DOMContentLoaded", "load"] {
            eventBus.emit(
                .lifecycleEvent(
                    targetId: targetId,
                    frameId: targetId,
                    loaderId: loaderId,
                    name: name,
                    timestamp: now
                )
            )
        }
    }

    /// The user opened a page of the shell. One that a client opened is reported already.
    fileprivate func automationInternalPageArrived(
        _ internalPage: InternalPage,
        targetId: String,
        eventBus: LiveAutomationEventBus
    ) {
        guard automation.internalPage != internalPage else { return }
        let loaderId = automationLeave(for: internalPage, targetId: targetId, eventBus: eventBus)
        let url = internalPage.url.absoluteString
        announceInternalPage(url, loaderId: loaderId, targetId: targetId, eventBus: eventBus)
    }

    /// The document closed without another one in its place.
    func automationDocumentLeft() {
        guard let (targetId, eventBus) = automationState?.observer else { return }
        automationDocumentLeft(targetId: targetId, eventBus: eventBus)
    }

    private func automationDocumentLeft(targetId: String, eventBus: LiveAutomationEventBus) {
        guard let state = automationState, let context = state.currentContextID else { return }
        state.currentContextID = nil
        eventBus.emit(.executionContextDestroyed(targetId: targetId, contextId: context))
    }

    /// What clients chose, for a document that no client asked for.
    func automationApply(to environment: inout Page.HostEnvironment) {
        if let chosen = automationViewport {
            environment.viewport = LayoutViewport(size: chosen.size, scale: chosen.scale)
            environment.screen = ScreenMetrics(size: chosen.size)
            environment.windowMetrics = WindowMetrics(viewport: chosen.size)
        }
        if let preferences = automationState?.emulatedPreferences { environment.preferences = preferences }
    }

    /// Dialogs of such a document stay with the user.
    var automationOptions: PageAutomationOptions? {
        guard let state = automationState, let (targetId, eventBus) = state.observer else { return nil }
        let preloads = eventBus.globalPreloads.withLock { $0.map(\.source) }
        let isChanged =
            !preloads.isEmpty || !state.targetPreloadScripts.isEmpty || state.userAgentOverride != nil
            || state.acceptLanguageOverride != nil || state.platformOverride != nil
            || state.emulatedMediaType != nil || state.offline || state.geolocation != nil
        guard isChanged else { return nil }
        return makeAutomationOptions(
            targetId: targetId,
            globalPreloads: preloads,
            eventBus: nil,
            dialogs: nil
        )
    }

    private func recordHistory(
        url: String,
        title: String,
        mode: LiveHistoryUpdateMode,
        in state: LiveContentAutomation
    ) {
        let entry = AutomationNavigationEntry(
            id: state.nextHistoryEntryID,
            url: url,
            title: title
        )
        switch mode {
        case .push:
            state.nextHistoryEntryID += 1
            if state.historyIndex >= 0 && state.historyIndex + 1 < state.historyEntries.count {
                state.historyEntries.removeSubrange((state.historyIndex + 1)...)
            }
            state.historyEntries.append(entry)
            state.historyIndex = state.historyEntries.count - 1
        case .replace, .reload:
            if state.historyEntries.indices.contains(state.historyIndex) {
                let preserved = state.historyEntries[state.historyIndex].id
                state.historyEntries[state.historyIndex] = AutomationNavigationEntry(
                    id: preserved,
                    url: url,
                    title: title
                )
            } else {
                state.nextHistoryEntryID += 1
                state.historyEntries.append(entry)
                state.historyIndex = state.historyEntries.count - 1
            }
        case .selectIndex(let idx):
            if state.historyEntries.indices.contains(idx) {
                state.historyIndex = idx
                let preserved = state.historyEntries[idx].id
                state.historyEntries[idx] = AutomationNavigationEntry(
                    id: preserved,
                    url: url,
                    title: title
                )
            }
        }
    }

    fileprivate func automationNavigationHistory(
        fallbackURL: String,
        fallbackTitle: String
    ) -> AutomationNavigationHistory {
        let state = automation
        seedHistoryIfEmpty(state: state, fallbackURL: fallbackURL, fallbackTitle: fallbackTitle)
        return AutomationNavigationHistory(
            currentIndex: max(0, state.historyIndex),
            entries: state.historyEntries
        )
    }

    fileprivate func automationHistoryTarget(
        entryId: Int,
        fallbackURL: String,
        fallbackTitle: String
    ) throws -> (index: Int, url: String) {
        let state = automation
        seedHistoryIfEmpty(state: state, fallbackURL: fallbackURL, fallbackTitle: fallbackTitle)
        guard let idx = state.historyEntries.firstIndex(where: { $0.id == entryId }) else {
            throw AutomationError.invalidParams("Unknown history entryId: \(entryId)")
        }
        return (idx, state.historyEntries[idx].url)
    }

    fileprivate func automationHistoryTarget(
        delta: Int,
        fallbackURL: String,
        fallbackTitle: String
    ) throws -> (index: Int, url: String) {
        let state = automation
        seedHistoryIfEmpty(state: state, fallbackURL: fallbackURL, fallbackTitle: fallbackTitle)
        let nextIndex = state.historyIndex + delta
        guard state.historyEntries.indices.contains(nextIndex) else {
            throw AutomationError.invalidParams("History index out of range")
        }
        return (nextIndex, state.historyEntries[nextIndex].url)
    }

    private func seedHistoryIfEmpty(
        state: LiveContentAutomation,
        fallbackURL: String,
        fallbackTitle: String
    ) {
        guard state.historyEntries.isEmpty else { return }
        let url = page?.url.absoluteString ?? fallbackURL
        let title = page?.title ?? fallbackTitle
        let entry = AutomationNavigationEntry(
            id: state.nextHistoryEntryID,
            url: url,
            title: title
        )
        state.nextHistoryEntryID += 1
        state.historyEntries.append(entry)
        state.historyIndex = 0
    }

    fileprivate func automationFrameTree(
        targetId: String,
        fallbackURL: String
    ) -> AutomationFrameInfo {
        guard let page else {
            return AutomationFrameInfo(id: targetId, url: fallbackURL)
        }
        return buildFrameTree(for: page, targetId: targetId, id: targetId, parentId: nil, name: "")
    }

    private func buildFrameTree(
        for page: Page,
        targetId: String,
        id: String,
        parentId: String?,
        name: String
    ) -> AutomationFrameInfo {
        let state = automation
        let inlineEntries = page.automationInlineFrames()
        let children = inlineEntries.map { entry -> AutomationFrameInfo in
            let elementKey = ObjectIdentifier(entry.element)
            let childId: String
            if let existing = state.childFrameIDs[elementKey] {
                childId = existing
            } else {
                childId = "\(targetId)-frame-\(state.nextChildFrameID)"
                state.nextChildFrameID += 1
                state.childFrameIDs[elementKey] = childId
            }
            return buildFrameTree(
                for: entry.page,
                targetId: targetId,
                id: childId,
                parentId: id,
                name: entry.name
            )
        }
        return AutomationFrameInfo(
            id: id,
            parentId: parentId,
            loaderId: parentId == nil ? state.currentLoaderID : "loader-\(id)",
            url: page.url.absoluteString,
            name: name,
            securityOrigin: page.automationSecurityOrigin,
            children: children
        )
    }

    private func resolveFramePage(
        _ frameId: String?,
        snapshot: LiveViewportSnapshot
    ) async throws -> Page {
        let root = try await ensureAutomationPage(snapshot: snapshot)
        guard let frameId, frameId != snapshot.targetId else { return root }
        if let found = findFramePage(in: root, targetFrameId: frameId) {
            return found
        }
        throw AutomationError.frameNotFound(frameId)
    }

    private func findFramePage(in page: Page, targetFrameId: String) -> Page? {
        guard let state = automationState else { return nil }
        for entry in page.automationInlineFrames() {
            let key = ObjectIdentifier(entry.element)
            if state.childFrameIDs[key] == targetFrameId { return entry.page }
            if let nested = findFramePage(in: entry.page, targetFrameId: targetFrameId) {
                return nested
            }
        }
        return nil
    }

    private func frameIdForPage(_ targetPage: Page, targetId: String) -> String? {
        guard let root = page else { return nil }
        if root === targetPage { return targetId }
        return findFrameId(in: root, matching: targetPage)
    }

    private func findFrameId(in current: Page, matching targetPage: Page) -> String? {
        guard let state = automationState else { return nil }
        for entry in current.automationInlineFrames() {
            let key = ObjectIdentifier(entry.element)
            if entry.page === targetPage { return state.childFrameIDs[key] }
            if let nested = findFrameId(in: entry.page, matching: targetPage) { return nested }
        }
        return nil
    }

    // MARK: Layout & Screenshots

    fileprivate func automationLayoutMetrics(
        snapshot: LiveViewportSnapshot
    ) async throws -> AutomationLayoutMetrics {
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let (size, scale) = effectiveViewport(from: snapshot)
        let layout = targetPage.makeLayout(viewport: size, scale: scale)
        let contentHeight = max(size.height, layout.contentHeight)
        return AutomationLayoutMetrics(
            viewportWidth: size.width,
            viewportHeight: size.height,
            contentWidth: size.width,
            contentHeight: contentHeight,
            scrollX: 0,
            scrollY: snapshot.scrollOffset,
            scale: scale
        )
    }

    fileprivate func automationCaptureScreenshot(
        snapshot: LiveViewportSnapshot,
        options: AutomationScreenshotOptions
    ) async throws -> Data {
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let (size, baseScale) = effectiveViewport(from: snapshot)
        let effectiveScale = options.scale ?? baseScale
        let layout = targetPage.makeLayout(viewport: size, scale: effectiveScale)
        let result: LayoutResult
        if options.fullPage {
            let contentHeight = max(size.height, layout.contentHeight.rounded(.up))
            result = layout.paint(scroll: 0, canvasHeight: contentHeight)
        } else if let clip = options.clip {
            let neededHeight = max(size.height, clip.maxY.rounded(.up))
            result = layout.paint(scroll: 0, canvasHeight: neededHeight)
        } else {
            result = layout.paint(scroll: snapshot.scrollOffset)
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
                throw AutomationError.invalidParams(
                    "Screenshot clip rect is outside the rendered bounds"
                )
            }
            finalImage = cropped
        } else {
            finalImage = rendered
        }

        return try Self.encodeImage(
            finalImage,
            format: options.format,
            quality: options.quality
        )
    }

    // MARK: Runtime & Preload Scripts

    /// Runs a script and tracks the files that began to arrive while it waited for a promise.
    private func trackingDownloads<Value>(
        of page: Page,
        in tab: BrowserTab,
        _ run: () async throws -> Value
    ) async throws -> Value {
        func track() async {
            for var download in page.takeUntrackedDownloads() {
                download.automationID = automation.childFrameIDs[download.frame]
                await MainActor.run { [download] in tab.viewport.onDownload(download) }
            }
        }
        do {
            let value = try await run()
            await track()
            return value
        } catch {
            await track()
            throw error
        }
    }

    fileprivate func automationEvaluate(
        snapshot: LiveViewportSnapshot,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?,
        timeout: Duration?
    ) async throws -> (result: AutomationEvalResult, title: String?) {
        await beginTask()
        defer { endTask() }
        let targetPage = try await resolveFramePage(frameId, snapshot: snapshot)
        do {
            let result = try await trackingDownloads(of: targetPage, in: snapshot.tab) {
                try await targetPage.automationEvaluate(
                    expression: expression,
                    awaitPromise: awaitPromise,
                    returnByValue: returnByValue,
                    objectGroup: objectGroup,
                    session: session,
                    timeout: timeout
                )
            }
            invalidateLayout()
            return (Self.mapEvalResult(result), page?.title)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    fileprivate func automationCallFunctionOn(
        snapshot: LiveViewportSnapshot,
        frameId: String?,
        functionDeclaration: String,
        objectId: String?,
        arguments: [AutomationCallArgument],
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> (result: AutomationEvalResult, title: String?) {
        await beginTask()
        defer { endTask() }
        let targetPage = try await resolveFramePage(frameId, snapshot: snapshot)
        let webArgs = arguments.map(Self.mapCallArgument)
        do {
            let result = try await trackingDownloads(of: targetPage, in: snapshot.tab) {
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
            invalidateLayout()
            return (Self.mapEvalResult(result), page?.title)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    fileprivate func automationGetProperties(
        targetId: String,
        objectId: String,
        ownProperties: Bool
    ) throws -> [AutomationPropertyDescriptor] {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        do {
            return try page.automationGetProperties(
                objectId: objectId,
                ownProperties: ownProperties
            ).map(Self.mapPropertyDescriptor)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    fileprivate func automationReleaseObject(_ objectId: String) {
        page?.automationReleaseObject(objectId)
    }

    fileprivate func automationReleaseObjectGroup(_ objectGroup: String) {
        page?.automationReleaseObjectGroup(objectGroup)
    }

    fileprivate func automationAddPreloadScript(id: String, source: String) {
        automation.targetPreloadScripts.append((id: id, source: source))
    }

    fileprivate func automationRemovePreloadScript(id: String) -> Bool {
        guard let state = automationState,
            let index = state.targetPreloadScripts.firstIndex(where: { $0.id == id })
        else { return false }
        state.targetPreloadScripts.remove(at: index)
        return true
    }

    // MARK: DOM

    fileprivate func automationGetDocument(
        snapshot: LiveViewportSnapshot,
        depth: Int,
        pierce: Bool
    ) async throws -> AutomationDOMNode {
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        return serializeNode(
            targetPage.document,
            targetId: snapshot.targetId,
            depth: depth,
            pierce: pierce,
            documentURL: targetPage.url.absoluteString
        )
    }

    fileprivate func automationDescribeNode(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        depth: Int,
        pierce: Bool
    ) async throws -> AutomationDOMNode {
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        return serializeNode(
            node,
            targetId: snapshot.targetId,
            depth: depth,
            pierce: pierce,
            documentURL: targetPage.url.absoluteString
        )
    }

    fileprivate func automationQuerySelector(
        snapshot: LiveViewportSnapshot,
        nodeId: Int,
        selector: String
    ) async throws -> Int? {
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let registry = automation.nodeRegistry
        guard let scope = registry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        guard let match = try await queryFirstMatchingNode(in: targetPage, scope: scope, selector: selector)
        else { return nil }
        return registry.id(for: match)
    }

    fileprivate func automationQuerySelectorAll(
        snapshot: LiveViewportSnapshot,
        nodeId: Int,
        selector: String
    ) async throws -> [Int] {
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let registry = automation.nodeRegistry
        guard let scope = registry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        let matches = try await queryAllMatchingNodes(in: targetPage, scope: scope, selector: selector)
        return matches.map { registry.id(for: $0) }
    }

    fileprivate func automationLocateNodes(
        snapshot: LiveViewportSnapshot,
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) async throws -> [AutomationRemoteObject] {
        let targetPage = try await resolveFramePage(frameId, snapshot: snapshot)
        let registry = automation.nodeRegistry
        let roots: [Node]
        if let startNodeIds, !startNodeIds.isEmpty {
            roots = try startNodeIds.map { id in
                guard let node = registry.node(for: id) else {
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
            for root in roots {
                let found = try await queryAllMatchingNodes(
                    in: targetPage,
                    scope: root,
                    selector: selector
                )
                for node in found { appendMatch(node) }
            }
        case .xpath(let expr):
            for root in roots {
                let found = try targetPage.automationEvaluateXPath(
                    expr,
                    contextNode: root,
                    session: session
                )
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
                    let childMatches = descendant.children.contains { child in
                        child.isElement && textMatches(child)
                    }
                    if !childMatches { appendMatch(descendant) }
                }
            }
        case .accessibility(let name, let role):
            let axNodes = AccessibilityTreeBuilder.buildFullTree(
                document: targetPage.document,
                frameId: frameId ?? snapshot.targetId,
                registry: registry,
                computedStyle: { targetPage.automationComputedStyle(for: $0) },
                focusedNode: targetPage.automationFocusedNode
            )
            for ax in axNodes where !ax.ignored {
                if let role, ax.role.caseInsensitiveCompare(role) != .orderedSame { continue }
                if let name, ax.name != name { continue }
                if let backendId = ax.backendDOMNodeId, let domNode = registry.node(for: backendId) {
                    appendMatch(domNode)
                }
            }
        }

        if let maxNodeCount, maxNodeCount >= 0, matches.count > maxNodeCount {
            matches = Array(matches.prefix(maxNodeCount))
        }
        return try matches.map { node in
            _ = registry.id(for: node)
            let remote = try targetPage.automationResolveNode(
                node,
                objectGroup: nil,
                session: session
            )
            return Self.mapRemoteObject(remote)
        }
    }

    private func queryFirstMatchingNode(
        in page: Page,
        scope: Node,
        selector: String
    ) async throws -> Node? {
        let group = "__live_automation_qs_\(UUID().uuidString)"
        defer { page.automationReleaseObjectGroup(group) }
        do {
            let scopeRemote = try page.automationResolveNode(
                scope,
                objectGroup: group,
                session: session
            )
            let eval = try await page.automationCallFunctionOn(
                functionDeclaration: "function(sel) { return this.querySelector(sel); }",
                objectId: scopeRemote.objectId,
                arguments: [WebCallArgument(value: .string(selector))],
                awaitPromise: false,
                returnByValue: false,
                objectGroup: group,
                session: session
            )
            if eval.exceptionDetails != nil {
                throw AutomationError.invalidParams("Invalid CSS selector: \(selector)")
            }
            guard let objectId = eval.result.objectId else { return nil }
            return page.automationNode(forObjectId: objectId)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    private func queryAllMatchingNodes(
        in page: Page,
        scope: Node,
        selector: String
    ) async throws -> [Node] {
        let group = "__live_automation_qsa_\(UUID().uuidString)"
        defer { page.automationReleaseObjectGroup(group) }
        do {
            let scopeRemote = try page.automationResolveNode(
                scope,
                objectGroup: group,
                session: session
            )
            let eval = try await page.automationCallFunctionOn(
                functionDeclaration:
                    "function(sel) { return Array.from(this.querySelectorAll(sel)); }",
                objectId: scopeRemote.objectId,
                arguments: [WebCallArgument(value: .string(selector))],
                awaitPromise: false,
                returnByValue: false,
                objectGroup: group,
                session: session
            )
            if eval.exceptionDetails != nil {
                throw AutomationError.invalidParams("Invalid CSS selector: \(selector)")
            }
            guard let arrayObjectId = eval.result.objectId else { return [] }
            let props = try page.automationGetProperties(
                objectId: arrayObjectId,
                ownProperties: true
            )
            let indexed: [(Int, Node)] = props.compactMap { prop in
                guard let idx = Int(prop.name),
                    let objectId = prop.value?.objectId,
                    let node = page.automationNode(forObjectId: objectId)
                else { return nil }
                return (idx, node)
            }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    fileprivate func automationGetOuterHTML(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> String {
        let (_, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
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

    fileprivate func automationSetOuterHTML(nodeId: Int, outerHTML: String) throws {
        guard let node = automation.nodeRegistry.node(for: nodeId) else {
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
        invalidateLayout()
    }

    fileprivate func automationGetAttributes(nodeId: Int) throws -> [String] {
        guard let node = automation.nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        return Self.flattenedAttributes(of: node)
    }

    fileprivate func automationSetAttributeValue(
        nodeId: Int,
        name: String,
        value: String
    ) throws {
        guard let node = automation.nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        node.setAttribute(name, value: value)
        invalidateLayout()
    }

    fileprivate func automationRemoveAttribute(nodeId: Int, name: String) throws {
        guard let node = automation.nodeRegistry.node(for: nodeId) else {
            throw AutomationError.nodeNotFound(nodeId)
        }
        node.removeAttribute(name)
        invalidateLayout()
    }

    fileprivate func automationGetBoxModel(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> AutomationBoxModel {
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        let (size, scale) = effectiveViewport(from: snapshot)
        guard
            let geometry = targetPage.automationNodeGeometry(
                for: node,
                viewport: size,
                scroll: snapshot.scrollOffset,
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

    fileprivate func automationGetContentQuads(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> [[Double]] {
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        let (size, scale) = effectiveViewport(from: snapshot)
        guard
            let geometry = targetPage.automationNodeGeometry(
                for: node,
                viewport: size,
                scroll: snapshot.scrollOffset,
                scale: scale
            )
        else {
            return []
        }
        return geometry.quads
    }

    fileprivate func automationResolveNode(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectGroup: String?
    ) async throws -> AutomationRemoteObject {
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: nil
        )
        do {
            let remote = try targetPage.automationResolveNode(
                node,
                objectGroup: objectGroup,
                session: session
            )
            return Self.mapRemoteObject(remote)
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    fileprivate func automationRequestNode(targetId: String, objectId: String) throws -> Int {
        guard let page else { throw AutomationError.targetNotFound(targetId) }
        guard let node = page.automationNode(forObjectId: objectId) else {
            throw AutomationError.objectNotFound(objectId)
        }
        return automation.nodeRegistry.id(for: node)
    }

    fileprivate func automationFocusNode(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        await beginTask()
        defer { endTask() }
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        _ = try await targetPage.automationFocus(node: node, session: session)
        invalidateLayout()
    }

    fileprivate func automationScrollIntoViewIfNeeded(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> Double {
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        let (size, scale) = effectiveViewport(from: snapshot)
        return targetPage.automationScrollIntoView(node: node, viewport: size, scale: scale)
    }

    fileprivate func automationSetFileInputFiles(
        snapshot: LiveViewportSnapshot,
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        await beginTask()
        defer { endTask() }
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        do {
            try await targetPage.automationSetFileInputFiles(files, on: node, session: session)
            invalidateLayout()
        } catch let error as WebAutomationError {
            throw Self.mapWebError(error)
        }
    }

    fileprivate func automationNodeForLocation(
        snapshot: LiveViewportSnapshot,
        x: Int,
        y: Int
    ) async throws -> (backendNodeId: Int, frameId: String, nodeId: Int?)? {
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let (size, scale) = effectiveViewport(from: snapshot)
        guard
            let hit = targetPage.automationHitTest(
                at: CGPoint(x: Double(x), y: Double(y)),
                viewport: size,
                scroll: snapshot.scrollOffset,
                scale: scale
            )
        else { return nil }
        let id = automation.nodeRegistry.id(for: hit.node)
        let frameId = frameIdForPage(hit.page, targetId: snapshot.targetId) ?? snapshot.targetId
        return (backendNodeId: id, frameId: frameId, nodeId: id)
    }

    // MARK: Accessibility

    fileprivate func automationGetFullAXTree(
        snapshot: LiveViewportSnapshot,
        depth: Int?,
        frameId: String?
    ) async throws -> [AutomationAXNode] {
        let targetPage = try await resolveFramePage(frameId, snapshot: snapshot)
        return AccessibilityTreeBuilder.buildFullTree(
            document: targetPage.document,
            frameId: frameId ?? snapshot.targetId,
            registry: automation.nodeRegistry,
            computedStyle: { targetPage.automationComputedStyle(for: $0) },
            focusedNode: targetPage.automationFocusedNode,
            maxDepth: depth
        )
    }

    fileprivate func automationGetPartialAXTree(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) async throws -> [AutomationAXNode] {
        let (targetPage, node) = try await resolveDOMNode(
            snapshot: snapshot,
            nodeId: nodeId,
            backendNodeId: backendNodeId,
            objectId: objectId
        )
        return AccessibilityTreeBuilder.buildPartialTree(
            for: node,
            document: targetPage.document,
            frameId: snapshot.targetId,
            registry: automation.nodeRegistry,
            computedStyle: { targetPage.automationComputedStyle(for: $0) },
            focusedNode: targetPage.automationFocusedNode,
            fetchRelatives: fetchRelatives
        )
    }

    fileprivate func automationQueryAXTree(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) async throws -> [AutomationAXNode] {
        let rootPage = try await ensureAutomationPage(snapshot: snapshot)
        let scopeNode: Node
        if nodeId != nil || backendNodeId != nil || objectId != nil {
            let (_, resolved) = try await resolveDOMNode(
                snapshot: snapshot,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            scopeNode = resolved
        } else {
            scopeNode = rootPage.document
        }
        return AccessibilityTreeBuilder.queryTree(
            root: scopeNode,
            document: rootPage.document,
            frameId: snapshot.targetId,
            registry: automation.nodeRegistry,
            accessibleName: accessibleName,
            role: role,
            computedStyle: { rootPage.automationComputedStyle(for: $0) },
            focusedNode: rootPage.automationFocusedNode
        )
    }

    // MARK: Input

    fileprivate func automationDispatchMouseEvent(
        snapshot: LiveViewportSnapshot,
        event: AutomationMouseEvent
    ) async throws -> LiveInputOutcome {
        await beginTask()
        defer { endTask() }
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let (size, scale) = effectiveViewport(from: snapshot)
        let modifiers = Self.domModifiers(from: event.modifiers)

        switch event.kind {
        case .wheel:
            let (_, newScroll) = try await targetPage.automationDispatchWheel(
                x: event.x,
                y: event.y,
                deltaX: event.deltaX,
                deltaY: event.deltaY,
                modifiers: modifiers,
                viewport: size,
                scroll: snapshot.scrollOffset,
                scale: scale,
                session: session
            )
            invalidateLayout()
            return LiveInputOutcome(action: .none, scrollOffset: newScroll, title: targetPage.title)

        case .moved, .pressed, .released:
            let phase: AutomationPointerPhase =
                switch event.kind {
                case .moved: .move
                case .pressed: .down
                case .released: .up
                case .wheel: .move
                }
            let update = try await targetPage.automationDispatchPointer(
                phase: phase,
                x: event.x,
                y: event.y,
                button: event.button,
                buttons: event.buttons,
                clickCount: event.clickCount,
                modifiers: modifiers,
                viewport: size,
                scroll: snapshot.scrollOffset,
                scale: scale,
                downloadFolder: snapshot.downloadFolder,
                session: session
            )
            invalidateLayout()
            var outcome = postInputOutcome(for: update, page: targetPage, viewport: size)
            if let target = update?.contextMenu {
                outcome.contextMenu = (target, CGPoint(x: event.x, y: event.y))
            }
            return outcome
        }
    }

    fileprivate func automationDispatchKeyEvent(
        snapshot: LiveViewportSnapshot,
        event: AutomationKeyEvent
    ) async throws -> LiveInputOutcome {
        await beginTask()
        defer { endTask() }
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let (size, _) = effectiveViewport(from: snapshot)
        let kind: AutomationKeyKind =
            switch event.kind {
            case .rawKeyDown: .rawKeyDown
            case .keyDown: .keyDown
            case .keyUp: .keyUp
            case .char: .char
            }
        let update = try await targetPage.automationDispatchKey(
            kind: kind,
            key: event.key,
            code: event.code,
            text: event.text,
            windowsVirtualKeyCode: event.windowsVirtualKeyCode,
            modifiers: Self.domModifiers(from: event.modifiers),
            isRepeat: event.isRepeat,
            downloadFolder: snapshot.downloadFolder,
            session: session
        )
        invalidateLayout()
        return postInputOutcome(for: update, page: targetPage, viewport: size)
    }

    fileprivate func automationInsertText(
        snapshot: LiveViewportSnapshot,
        text: String
    ) async throws -> String? {
        await beginTask()
        defer { endTask() }
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        _ = try await targetPage.automationInsertText(text, session: session)
        invalidateLayout()
        return targetPage.title
    }

    private func postInputOutcome(
        for update: Page.TaskUpdate?,
        page: Page,
        viewport: CGSize
    ) -> LiveInputOutcome {
        guard let update else {
            return LiveInputOutcome(action: .none, scrollOffset: nil, title: page.title)
        }
        var scroll = page.takeRequestedScroll()
        if let link = update.link, let destination = link.destination {
            if destination.hasSameDocumentURL(as: page.url) {
                page.updateFragment(to: destination)
                if let fragment = destination.fragment(percentEncoded: true) {
                    scroll = page.scrollOffset(forFragment: fragment, viewport: viewport)
                }
                return LiveInputOutcome(action: .none, scrollOffset: scroll, title: page.title)
            }
            return LiveInputOutcome(
                action: .navigate(
                    url: destination.absoluteString,
                    replace: false,
                    source: link.source.map(NavigationSource.initiatedBy) ?? .direct
                ),
                scrollOffset: scroll,
                title: page.title
            )
        }
        if let nav = update.navigation {
            switch nav {
            case .navigate(let dest, let replace):
                return LiveInputOutcome(
                    action: .navigate(url: dest.absoluteString, replace: replace),
                    scrollOffset: scroll,
                    title: page.title
                )
            case .reload:
                return LiveInputOutcome(action: .reload, scrollOffset: scroll, title: page.title)
            case .submit(let form):
                return LiveInputOutcome(
                    action: .navigate(url: form.url.absoluteString, replace: false),
                    scrollOffset: scroll,
                    title: page.title
                )
            case .traverse:
                break
            }
        }
        return LiveInputOutcome(action: .none, scrollOffset: scroll, title: page.title)
    }

    // MARK: Emulation & Network

    fileprivate func automationSetViewport(
        _ override: AutomationViewportOverride?,
        snapshot: LiveViewportSnapshot
    ) {
        guard override != nil || automationState?.viewportOverride != nil else { return }
        automation.viewportOverride = override
        let (size, scale) = effectiveViewport(from: snapshot)
        page?.automationSetViewport(size: size, scale: scale)
        invalidateLayout()
    }

    fileprivate func automationSetEmulatedMedia(
        _ media: AutomationEmulatedMedia,
        basePreferences: ClientHintPreferences
    ) {
        let state = automation
        state.emulatedMediaType = media.media
        let current = basePreferences
        let dark =
            media.features["prefers-color-scheme"].map { $0.lowercased() == "dark" } ?? current.dark
        let reducedMotion =
            media.features["prefers-reduced-motion"].map { $0.lowercased() == "reduce" }
            ?? current.reducedMotion
        let reducedTransparency =
            media.features["prefers-reduced-transparency"].map { $0.lowercased() == "reduce" }
            ?? current.reducedTransparency
        let increasedContrast =
            media.features["prefers-contrast"].map { $0.lowercased() == "more" }
            ?? current.increasedContrast
        let updated = ClientHintPreferences(
            dark: dark,
            reducedMotion: reducedMotion,
            reducedTransparency: reducedTransparency,
            increasedContrast: increasedContrast
        )
        state.emulatedPreferences = media.features.isEmpty ? nil : updated
        page?.automationSetEmulatedMedia(media: state.emulatedMediaType, preferences: updated)
        invalidateLayout()
    }

    fileprivate func automationSetUserAgent(
        _ userAgent: String,
        acceptLanguage: String?,
        platform: String?
    ) async {
        let state = automation
        let effectiveUA = userAgent.isEmpty ? nil : userAgent
        state.userAgentOverride = effectiveUA
        state.acceptLanguageOverride = acceptLanguage
        state.platformOverride = platform
        await session.setUserAgentOverride(effectiveUA)
        page?.automationSetUserAgent(
            effectiveUA,
            acceptLanguage: acceptLanguage,
            platform: platform
        )
    }

    fileprivate func automationSetTouchEnabled(_ enabled: Bool) {
        automation.touchEnabled = enabled
    }

    fileprivate func automationSetGeolocation(_ geo: AutomationGeolocation?) {
        let state = automation
        state.geolocation = geo.map {
            PageGeolocationOverride(
                latitude: $0.latitude,
                longitude: $0.longitude,
                accuracy: $0.accuracy
            )
        }
        page?.automationSetGeolocation(state.geolocation)
    }

    fileprivate func automationSetOffline(_ offline: Bool) async {
        automation.offline = offline
        await session.setOffline(offline)
        page?.automationSetOffline(offline)
    }

    fileprivate func automationSetCacheDisabled(_ disabled: Bool) async {
        networkLog.disableCache = disabled
        await session.setCacheDisabled(disabled)
    }

    fileprivate func automationGetResponseBody(
        requestId: String
    ) throws -> (body: Data, base64Encoded: Bool) {
        guard let numericId = AutomationNetworkRecord.number(requestId),
            let body = networkLog.body(for: numericId)
        else {
            throw AutomationError.invalidParams(
                "No response body available for requestId: \(requestId)"
            )
        }
        return (body: body.data, base64Encoded: !Self.isTextMediaType(body.mediaType))
    }

    // MARK: Private Helpers

    private func ensureNetworkForwarder(targetId: String, eventBus: LiveAutomationEventBus) {
        let state = automation
        networkLog.isObserved = true
        guard state.networkTask == nil || state.networkForwarderTargetId != targetId else { return }
        state.networkTask?.cancel()
        state.networkForwarderTargetId = targetId
        state.networkTask = Self.startNetworkForwarder(
            networkLog: networkLog,
            targetId: targetId,
            eventBus: eventBus
        )
    }

    private func makeAutomationOptions(
        targetId: String,
        globalPreloads: [String],
        eventBus: LiveAutomationEventBus?,
        dialogs: LiveDialogCoordinator?
    ) -> PageAutomationOptions {
        let state = automation
        let dialogHandler: PageDialogHandler?
        if let eventBus, let dialogs {
            dialogHandler = { request in
                dialogs.present(targetId: targetId, request: request, eventBus: eventBus)
            }
        } else {
            dialogHandler = nil
        }
        return PageAutomationOptions(
            preloadScripts: globalPreloads + state.targetPreloadScripts.map(\.source),
            dialogHandler: dialogHandler,
            userAgentOverride: state.userAgentOverride,
            acceptLanguageOverride: state.acceptLanguageOverride,
            platformOverride: state.platformOverride,
            emulatedMediaType: state.emulatedMediaType,
            offline: state.offline,
            geolocation: state.geolocation
        )
    }

    private func resolveDOMNode(
        snapshot: LiveViewportSnapshot,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws -> (Page, Node) {
        let targetPage = try await ensureAutomationPage(snapshot: snapshot)
        let registry = automation.nodeRegistry
        if let nodeId {
            guard let node = registry.node(for: nodeId) else {
                throw AutomationError.nodeNotFound(nodeId)
            }
            return (targetPage, node)
        }
        if let backendNodeId {
            guard let node = registry.node(for: backendNodeId) else {
                throw AutomationError.nodeNotFound(backendNodeId)
            }
            return (targetPage, node)
        }
        if let objectId {
            guard let node = targetPage.automationNode(forObjectId: objectId) else {
                throw AutomationError.objectNotFound(objectId)
            }
            _ = registry.id(for: node)
            return (targetPage, node)
        }
        throw AutomationError.invalidParams("Expected nodeId, backendNodeId, or objectId")
    }

    private func serializeNode(
        _ node: Node,
        targetId: String,
        depth: Int,
        pierce: Bool,
        documentURL: String?
    ) -> AutomationDOMNode {
        let id = automation.nodeRegistry.id(for: node)
        let (nodeType, nodeName, localName, nodeValue) = Self.nodeDescriptor(node)
        var allChildren = node.children
        if pierce, let shadow = node.shadowRoot {
            allChildren.append(contentsOf: shadow.children)
        }
        let serializedChildren: [AutomationDOMNode]?
        if depth != 0 {
            let nextDepth = depth < 0 ? -1 : depth - 1
            serializedChildren = allChildren.map {
                serializeNode(
                    $0,
                    targetId: targetId,
                    depth: nextDepth,
                    pierce: pierce,
                    documentURL: nil
                )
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
        guard let destination = CGImageDestinationCreateWithData(mutableData, typeIdentifier, 1, nil)
        else {
            throw AutomationError.internalError("Failed to create image destination")
        }
        var properties: [CFString: Any] = [:]
        if format == .jpeg {
            let clamped = max(0.0, min(1.0, Double(quality ?? 80) / 100.0))
            properties[kCGImageDestinationLossyCompressionQuality] = clamped
        }
        CGImageDestinationAddImage(
            destination,
            image,
            properties.isEmpty ? nil : properties as CFDictionary
        )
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

    private static func startConsoleForwarder(
        console: PageConsole,
        targetId: String,
        eventBus: LiveAutomationEventBus
    ) -> Task<Void, Never> {
        Task {
            var lastSeenID: UInt64?
            for await _ in console.updates() {
                if Task.isCancelled { break }
                for entry in console.snapshot {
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
                            .exceptionThrown(
                                targetId: targetId,
                                timestamp: timestamp,
                                details: details
                            )
                        )
                    case .console, .diagnostic:
                        let message = AutomationConsoleMessage(
                            level: entry.level.rawValue,
                            text: entry.text,
                            timestamp: timestamp,
                            url: entry.position?.address,
                            line: max(0, (entry.position?.line ?? 1) - 1),
                            column: max(0, (entry.position?.column ?? 1) - 1),
                            args: [
                                AutomationRemoteObject(type: "string", value: .string(entry.text))
                            ],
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
        eventBus: LiveAutomationEventBus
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
                        requestHeaders: record.requestHeaders.mapValues {
                            $0.joined(separator: ", ")
                        },
                        status: record.status,
                        statusText: record.statusText,
                        responseHeaders: record.responseHeaders.mapValues {
                            $0.joined(separator: ", ")
                        },
                        mimeType: record.mediaType,
                        encodedDataLength: record.transferredSize,
                        errorText: Self.errorText(for: record.state)
                    )
                    if !state.sentRequest {
                        state.sentRequest = true
                        eventBus.emit(
                            .networkRequestWillBeSent(targetId: targetId, record: autoRecord)
                        )
                    }
                    if !state.sentResponse, record.status != nil {
                        state.sentResponse = true
                        eventBus.emit(
                            .networkResponseReceived(targetId: targetId, record: autoRecord)
                        )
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

    private static func mapPropertyDescriptor(
        _ prop: WebPropertyDescriptor
    ) -> AutomationPropertyDescriptor {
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
