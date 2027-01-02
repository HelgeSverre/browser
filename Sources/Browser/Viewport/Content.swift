import AppKit
import DOM
import Graphics
import Layout
import Metal
import Networking
import Rendering
import Web

struct FrameRequest: Sendable, Equatable {
    let size: CGSize
    let scale: Double
    var scroll: Double
    var screen: ScreenMetrics?
    var windowMetrics: WindowMetrics? = nil
    var preferences: ClientHintPreferences?
    var zoom = PageZoom()
    var revision: UInt64 = 0
    var search = PageSearch(query: "")
    var revealSearch = false
    var selectionPalette: SelectionPalette = .fallback
    var revealTarget: ObjectIdentifier?
    /// The fullscreen state for which the window finished resizing.
    /// Transitional sizes and offscreen renders have no settled state.
    var presentedFullscreen: Bool?

    var cssSize: CGSize { zoom.cssSize(for: size) }
    var rasterScale: Double { scale * zoom.factor }
}

struct Frame: Sendable {
    var image: CGImage?
    var usesDarkColorScheme = false
    private let storedLinks: [LinkRegion]
    private let storedFocusTargets: [FocusTarget]
    private let storedProgrammaticFocusTargets: [FocusTarget]
    private let storedResizeHandles: [ResizeHandleTarget]
    var previewScrollOffset: Double = 0
    let focusDocuments: [ObjectIdentifier: ObjectIdentifier]
    let overridesNativeFocus: Set<ObjectIdentifier>
    var inputRegions: [DocumentHitRegion]
    let documentViewports: [DocumentViewport]
    let documentID: ObjectIdentifier
    let hasScripts: Bool
    let isFullscreen: Bool
    var hasWheelListeners: Bool
    var hasNonPassiveWheelListeners: Bool
    let hasViewportScrollSnap: Bool
    /// A document API or navigation requested this offset while preparing the frame.
    let hasDocumentScrollRequest: Bool
    var taskDeadlineChanged: Bool
    let hasTextSelection: Bool
    var focus: FocusChange?
    let height: Double
    var emulatedViewportHeight: Double?
    var request: FrameRequest
    let searchResults: PageSearch.Results
    var listBoxes: [ListBoxSnapshot] = []
    var scrolling: ScrollContent?
    var preparedScrollWhileIdle = false
    var awaitingFirstScroll = false
    var scrollPreviewUnavailable = false
    var isScrollPreview = false
    /// Retain the visible commands only while another sample can change the image.
    var animation: WindowAnimation?

    init(
        image: CGImage?,
        links: [LinkRegion],
        focusTargets: [FocusTarget],
        programmaticFocusTargets: [FocusTarget],
        focusDocuments: [ObjectIdentifier: ObjectIdentifier],
        overridesNativeFocus: Set<ObjectIdentifier>,
        inputRegions: [DocumentHitRegion],
        documentViewports: [DocumentViewport],
        documentID: ObjectIdentifier,
        hasScripts: Bool,
        isFullscreen: Bool,
        hasWheelListeners: Bool = false,
        hasNonPassiveWheelListeners: Bool = false,
        hasViewportScrollSnap: Bool = false,
        hasDocumentScrollRequest: Bool = false,
        taskDeadlineChanged: Bool,
        hasTextSelection: Bool,
        focus: FocusChange?,
        height: Double,
        request: FrameRequest,
        searchResults: PageSearch.Results,
        listBoxes: [ListBoxSnapshot] = [],
        resizeHandles: [ResizeHandleTarget] = []
    ) {
        self.image = image
        storedLinks = links
        storedFocusTargets = focusTargets
        storedProgrammaticFocusTargets = programmaticFocusTargets
        storedResizeHandles = resizeHandles
        self.focusDocuments = focusDocuments
        self.overridesNativeFocus = overridesNativeFocus
        self.inputRegions = inputRegions
        self.documentViewports = documentViewports
        self.documentID = documentID
        self.hasScripts = hasScripts
        self.isFullscreen = isFullscreen
        self.hasWheelListeners = hasWheelListeners
        self.hasNonPassiveWheelListeners = hasNonPassiveWheelListeners
        self.hasViewportScrollSnap = hasViewportScrollSnap
        self.hasDocumentScrollRequest = hasDocumentScrollRequest
        self.taskDeadlineChanged = taskDeadlineChanged
        self.hasTextSelection = hasTextSelection
        self.focus = focus
        self.height = height
        self.request = request
        self.searchResults = searchResults
        self.listBoxes = listBoxes
    }

    var links: [LinkRegion] {
        guard previewScrollOffset != 0 else { return storedLinks }
        let fixed = scrolling?.snapshot.fixed
        var result = storedLinks
        for i in result.indices where fixed?.contains(result[i].nodeID) != true {
            result[i].rect.origin.y += previewScrollOffset
        }
        return result
    }

    var focusTargets: [FocusTarget] {
        guard previewScrollOffset != 0 else { return storedFocusTargets }
        let fixed = scrolling?.snapshot.fixed
        let shift = CGPoint(x: 0, y: previewScrollOffset)
        return storedFocusTargets.map { target in
            fixed?.contains(target.id) == true ? target : target.offset(by: shift)
        }
    }

    var programmaticFocusTargets: [FocusTarget] {
        guard previewScrollOffset != 0 else { return storedProgrammaticFocusTargets }
        let fixed = scrolling?.snapshot.fixed
        let shift = CGPoint(x: 0, y: previewScrollOffset)
        return storedProgrammaticFocusTargets.map { target in
            fixed?.contains(target.id) == true ? target : target.offset(by: shift)
        }
    }

    var resizeHandles: [ResizeHandleTarget] {
        guard previewScrollOffset != 0 else { return storedResizeHandles }
        let shift = CGPoint(x: 0, y: previewScrollOffset)
        return storedResizeHandles.map { handle in
            handle.isFixed ? handle : handle.offset(by: shift)
        }
    }

    /// Resolve a single focus target on demand, avoiding O(N) array cloning on scroll previews.
    func focusTarget(for id: ObjectIdentifier) -> FocusTarget? {
        guard let target = storedProgrammaticFocusTargets.first(where: { $0.id == id }) else {
            return nil
        }
        guard previewScrollOffset != 0, scrolling?.snapshot.fixed.contains(id) != true else {
            return target
        }
        return target.offset(by: CGPoint(x: 0, y: previewScrollOffset))
    }

    func isRangeInput(_ id: ObjectIdentifier) -> Bool {
        storedProgrammaticFocusTargets.contains { $0.id == id && $0.isRangeInput }
    }

    func nextFocusTarget(
        after current: ObjectIdentifier?,
        direction: KeyboardNavigation.FocusDirection
    ) -> FocusTarget? {
        direction.nextTarget(
            after: current,
            in: storedFocusTargets,
            tree: storedProgrammaticFocusTargets
        )
    }
}

enum NavigationAction: Sendable, Equatable {
    case direct
    case initiatedBy(URL)
    case submit(FormNavigation)
    case auxiliary(AuxiliaryNavigation)
    case userReload
    case scriptReload
}

/// Keep the mutable DOM, layout tree and device queue off the window's event loop.
actor Content {
    private let executor = DocumentExecutor.Serial()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    let session: BrowserSession
    /// The tab's request log, handed to every document it loads. It records nothing until asked.
    let networkLog: NetworkLog
    nonisolated let clipboard: ClipboardBackend
    private(set) var page: Page?
    var automationState: LiveContentAutomation?
    private var layout: LayoutEngine?
    private var paintedLayout: LayoutEngine?
    private var animationFrameInterval: Duration?
    private var textSelection = ViewportSelection()
    nonisolated let compositor = WindowCompositor()
    nonisolated let visibility = Page.Visibility()
    /// Whether a task of the document is running, and who waits for it to end.
    private var runsTask = false
    private var taskWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        session: BrowserSession = BrowserSession(),
        networkLog: NetworkLog = NetworkLog(),
        clipboard: ClipboardBackend = ClipboardBackend()
    ) {
        self.session = session
        self.networkLog = networkLog
        self.clipboard = clipboard
    }

    struct Navigation: Sendable {
        let url: URL
        let title: String
        let history: NavigationHistory
        let icons: AsyncStream<CGImage?>?
        let audio: AudioUpdates
        let console: PageConsole
        let gemini: GeminiVisit?
        let blockedRequests: BlockedRequests?

        init(_ page: Page) {
            url = page.url
            title = page.title
            history = page.history
            icons = page.iconUpdates
            audio = AudioUpdates(page: page)
            console = page.console
            gemini = page.gemini
            blockedRequests = page.blockedRequests
        }
    }

    func toggleAudioMute(for document: ObjectIdentifier) {
        guard let page, ObjectIdentifier(page.document) == document else { return }
        page.toggleAudioMute()
    }

    /// Route a native fullscreen escape through the same document path as an
    /// Escape key. The page consumes it before it can observe a key event.
    func exitFullscreenFromShell() async throws -> Page.TaskUpdate? {
        guard let page else { return nil }
        let input = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .key(KeyboardEventDetails(key: "Escape", code: "Escape"), down: true)
        )
        return try await nextTask(input: input)
    }

    func installInitialPage(
        in context: AuxiliaryContext,
        mediaCapture: any ScriptMediaCaptureProvider,
        permissions: any ScriptPermissionProvider
    ) async -> Navigation? {
        guard !Task.isCancelled, !context.isClosed, let initial = context.takeInitialPage() else {
            return nil
        }
        initial.clipboard = clipboard
        initial.updateProviders(mediaCapture: mediaCapture, permissions: permissions)
        initial.updateVisibility(hidden: visibility.hidden)
        let navigation = await install(initial)
        if let chosen = automationViewport {
            initial.automationSetViewport(size: chosen.size, scale: chosen.scale)
        }
        automationDocumentArrived()
        return navigation
    }

    func navigate(
        to url: URL,
        action: NavigationAction = .direct,
        environment: Page.HostEnvironment = Page.HostEnvironment(),
        history committed: NavigationHistory? = nil,
        context: AuxiliaryContext? = nil,
        replacing entry: NavigationHistory.Entry? = nil,
        preview: Page.LoadingPreview? = nil,
        progress: @escaping Page.ProgressHandler = { _ in }
    ) async throws -> Navigation {
        try Task.checkCancellation()
        let auxiliary: AuxiliaryNavigation? =
            if case .auxiliary(let request) = action { request } else { nil }
        // An opener can navigate again after a document commits here but before
        // the window receives its history. Use the installed page for that request.
        let history =
            if let page, auxiliary != nil || committed == nil || committed?.current == page.history.current {
                page.history
            } else {
                committed ?? NavigationHistory()
            }
        let submission: FormNavigation? = if case .submit(let form) = action { form } else { nil }
        let reload = action == .userReload || action == .scriptReload
        let target: NavigationHistory.Entry?
        if let auxiliary {
            target = auxiliary.replace ? history.current : nil
        } else {
            target = entry ?? (reload || context?.isInitialBlank == true ? history.current : nil)
        }
        let traversing = target != nil && target != history.current
        if let target, !history.contains(target) { throw CancellationError() }
        if traversing, let target, let page, history.current == page.history.current,
            page.traverse(to: target)
        {
            page.restyleTarget(in: layout)
            textSelection.endDrag()
            return Navigation(page)
        }
        if submission == nil, !traversing, !reload, let page, history.current == page.history.current,
            page.url.fragment != nil || url.fragment != nil,
            page.url.hasSameDocumentURL(as: url)
        {
            textSelection.endDrag()
            page.updateFragment(to: url, replace: target != nil)
            page.restyleTarget(in: layout)
            return Navigation(page)
        }
        let source: NavigationSource =
            switch action {
            case .direct: .direct
            case .scriptReload: .scriptReload
            case .initiatedBy(let document): .initiatedBy(document)
            case .submit(let form): .initiatedBy(form.source)
            case .auxiliary(let request): .initiatedBy(request.source)
            case .userReload: .userReload(page?.navigationContext ?? .sameSite)
            }
        guard page?.confirmUnload(session: session) != false else { throw CancellationError() }
        var hostEnvironment = environment
        hostEnvironment.visibility = visibility
        hostEnvironment.clipboard = clipboard
        automationApply(to: &hostEnvironment)
        let loaded = try await Page.load(
            url,
            source: source,
            session: session,
            environment: hostEnvironment,
            options: Page.LoadOptions(
                scripting: true,
                networkLog: networkLog,
                history: history,
                context: context,
                auxiliary: auxiliary,
                submission: submission,
                replacing: target,
                restoring: traversing || reload,
                observeIcons: true,
                replacingDocument: page != nil,
                preview: preview,
                automation: automationOptions
            ),
            isolation: self,
            progress: progress
        )
        let navigation = await install(loaded)
        automationDocumentArrived()
        return navigation
    }

    private func install(_ loaded: Page) async -> Navigation {
        page?.unload(session: session, replacingWith: loaded)
        page?.close()
        page = loaded
        loaded.setAnimationFrameInterval(animationFrameInterval)
        loaded.checkSpelling = { text, reply in
            Task { @MainActor in
                NSSpellChecker.shared.requestChecking(
                    of: text,
                    range: NSRange(location: 0, length: text.utf16.count),
                    types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                    options: nil,
                    inSpellDocumentWithTag: 0
                ) { @Sendable _, results, _, _ in
                    reply(
                        results.compactMap { result in
                            guard result.resultType == .spelling else { return nil }
                            return Range(result.range)
                        }
                    )
                }
            }
        }
        layout = nil
        paintedLayout = nil
        textSelection = ViewportSelection()
        automationState?.resetDocumentState()
        await loaded.didInstall(session: session)
        return Navigation(loaded)
    }

    func installAutomationPage(_ loaded: Page) async -> Navigation {
        await install(loaded)
    }

    func invalidateLayout() {
        layout = nil
        paintedLayout = nil
    }

    func applyResize(
        nodeID: ObjectIdentifier,
        documentID: ObjectIdentifier,
        width: Double?,
        height: Double?
    ) -> Bool {
        guard let page, ObjectIdentifier(page.document) == documentID else { return false }
        guard
            let element = (layout ?? paintedLayout)?.node(for: nodeID)
                ?? Self.findElement(withID: nodeID, in: page.document)
        else { return false }
        let updated = ResizeHandle.updatingInlineStyle(element["style"], width: width, height: height)
        guard element["style"] != updated else { return false }
        guard element.setAttribute("style", value: updated) else { return false }
        invalidateLayout()
        return true
    }

    private static func findElement(withID id: ObjectIdentifier, in root: Node) -> Node? {
        var stack = [root]
        while let current = stack.popLast() {
            if ObjectIdentifier(current) == id { return current }
            if let shadow = current.shadowRoot { stack.append(shadow) }
            for child in current.children.reversed() { stack.append(child) }
        }
        return nil
    }

    func close() {
        _ = page?.confirmUnload(session: session, prompting: false)
        closeDocument()
    }

    /// Close a document that has already had its `beforeunload` event.
    func closeDocument() {
        automationDocumentLeft()
        automationState?.close()
        page?.unload(session: session)
        page?.close()
        page = nil
        layout = nil
        paintedLayout = nil
        textSelection = ViewportSelection()
    }

    func observeTasks(_ wake: AsyncStream<Void>.Continuation)
        -> (deadline: ContinuousClock.Instant?, fetching: Bool)
    {
        page?.observeTasks(wake, waitForPaint: true) ?? (nil, false)
    }

    /// Store the current window cadence before navigation so the document that
    /// arrives next does not spend its first animation frame at the fallback rate.
    func setAnimationFrameInterval(_ interval: Duration?) {
        guard animationFrameInterval != interval else { return }
        animationFrameInterval = interval
        page?.setAnimationFrameInterval(interval)
    }

    /// The console of the document shown. Another document has another one.
    var console: PageConsole? { page?.console }

    /// Wait for a turn at the document. Its own tasks and code from the console run one at a
    /// time, since each reads what changed from state the other would reset while it is suspended.
    func beginTask() async {
        guard runsTask else {
            runsTask = true
            return
        }
        await withCheckedContinuation { taskWaiters.append($0) }
    }

    func endTask() {
        automationReportLoad()
        if taskWaiters.isEmpty { runsTask = false } else { taskWaiters.removeFirst().resume() }
    }

    /// Run code from the console in the document `console` belongs to. Nil when that document
    /// is no longer the one shown.
    func evaluateConsole(_ source: String, in console: PageConsole) async throws -> Page.TaskUpdate? {
        await beginTask()
        defer { endTask() }
        try Task.checkCancellation()
        guard let current = page,
            var update = try await current.evaluateConsole(source, in: console, session: session),
            page === current
        else { return nil }
        update.pictureInPicture = current.takePictureInPictureChange()
        applyDocumentChanges(to: &update)
        return update
    }

    private func applyDocumentChanges(to update: inout Page.TaskUpdate) {
        update.needsLayout = update.applyLayout(to: &layout)
    }

    /// One level of the properties of a value the console showed. Nil for a value of a document
    /// that is gone.
    func expandConsole(_ handle: PageConsole.Handle) -> [PageConsole.Property]? {
        page?.expandConsole(handle)
    }

    func completeConsole(_ expression: String, in console: PageConsole) -> [PageConsole.Completion] {
        page?.completeConsole(expression, in: console) ?? []
    }

    func nextTask(
        input: DocumentInput? = nil,
        selection: ViewportSelection.Pointer? = nil,
        visibilityChange: Bool? = nil
    ) async throws -> Page.TaskUpdate? {
        await beginTask()
        defer { endTask() }
        try Task.checkCancellation()
        clipboard.pollExternalChanges()
        guard let current = page else { return nil }
        if let visibilityChange { current.updateVisibility(hidden: visibilityChange) }
        var input = input
        let previousSelection = textSelection.range
        var selectionChange: ViewportSelection.Change?
        if let selection, var documentInput = input {
            if documentInput.documentID == ObjectIdentifier(current.document) {
                selectionChange = textSelection.change(
                    for: selection,
                    in: layout ?? paintedLayout,
                    input: &documentInput
                )
                input = documentInput
            } else if case .cancel = selection {
                selectionChange = .finish(nil)
            }
        }
        var ran = try await current.runDueTask(session: session, input: input)
        // A script run for a remote control client can change the picture while no task is due.
        if page === current, let change = current.takePictureInPictureChange() {
            if ran == nil { ran = current.idleUpdate() }
            ran?.pictureInPicture = change
        }
        guard var update = ran else { return nil }
        guard page === current, !Task.isCancelled else {
            update.download?.transfer.cancel()
            try Task.checkCancellation()
            return nil
        }
        if let frame = update.download?.frame {
            update.download?.automationID = automationState?.childFrameIDs[frame]
        }
        applyDocumentChanges(to: &update)
        if let selectionChange {
            textSelection.apply(selectionChange, canceled: update.canceled)
            // The viewport invalidates the rendered frame for style and selection changes.
            if textSelection.range != previousSelection { update.needsLayout = true }
        }
        return update
    }

    func selectAllText(in documentID: ObjectIdentifier) -> Bool {
        guard let page, ObjectIdentifier(page.document) == documentID else { return false }
        let previous = textSelection.range
        textSelection.endDrag()
        textSelection.range = (layout ?? paintedLayout)?.selectAllText()
        return textSelection.range != previous
    }

    func selectedText(in documentID: ObjectIdentifier) -> String? {
        guard let page, ObjectIdentifier(page.document) == documentID, let range = textSelection.range else {
            return nil
        }
        return (layout ?? paintedLayout)?.selectedText(in: range)
    }

    func scroll(at hit: DocumentHitRegion, by delta: CGVector) -> CGVector {
        page?.scroll(
            in: hit.documentID,
            at: hit.wheelTarget,
            by: delta,
            layout: paintedLayout
        ) ?? delta
    }

    func snappedViewportScroll(from: Double, proposed: Double, viewportSize: CGSize) -> Double {
        paintedLayout?.snappedViewportScrollOffset(
            from: from,
            proposed: proposed,
            viewportSize: viewportSize
        ) ?? proposed
    }

    func wheel(
        _ input: DocumentInput,
        at hit: DocumentHitRegion?,
        by delta: CGVector
    ) async throws -> (update: Page.TaskUpdate?, remaining: CGVector) {
        let update = try await nextTask(input: input)
        if update?.canceled == true {
            return (update, .zero)
        }
        let remaining = hit.map { scroll(at: $0, by: delta) } ?? delta
        return (update, remaining)
    }

    nonisolated func frame(
        for request: FrameRequest,
        target: WindowTarget?,
        scrolling: ScrollUpdate? = nil
    ) async throws -> Frame? {
        // Return to the view directly after drawing. Re-entering the document
        // actor here can hold a completed drawable behind the next script task.
        guard
            let (frame, list) = try await prepareFrame(
                for: request,
                scrolling: target == nil ? nil : scrolling
            )
        else { return nil }
        return try await compositor.draw(frame, list: list, target: target, scrolling: scrolling)
    }

    func prepareFrame(
        for request: FrameRequest,
        scrolling: ScrollUpdate?
    ) throws -> (Frame, DisplayList)? {
        try Task.checkCancellation()
        guard let page else { return nil }
        let preparationStart = ContinuousClock.now
        let previousDeadline = page.nextTaskDeadline
        // A size that a remote control client chose holds until the client clears it or leaves.
        let override = automationViewport
        if override == nil, let screen = request.screen { page.updateScreen(screen) }
        if override == nil, let windowMetrics = request.windowMetrics {
            page.updateWindowMetrics(windowMetrics)
        }
        let size = override?.size ?? request.cssSize
        let scale = override?.scale ?? request.rasterScale
        let effectivePreferences = automationState?.emulatedPreferences ?? request.preferences
        if page.viewportDidResize(to: size, scale: scale, preferences: effectivePreferences) {
            layout = nil
        }
        if let layout {
            layout.resize(to: size, scale: scale)
        } else {
            layout = page.makeLayout(viewport: size, scale: scale)
        }
        guard let layout else { return nil }
        try Task.checkCancellation()
        let range = ScrollRange(viewportHeight: size.height, contentHeight: layout.contentHeight)
        let current = scrolling?.latest ?? request.scroll
        let documentRequestedScroll = page.takeRequestedScroll(in: layout, preserving: current)
        let desired = documentRequestedScroll ?? current
        var matches = request.search.results(in: layout, scroll: desired)
        var offset =
            request.revealSearch
            ? range.revealing(matches.current, from: desired) : range.clamped(desired)
        func paint() -> LayoutResult {
            layout.paint(scroll: offset, selection: textSelection.range, palette: request.selectionPalette)
        }
        var result = paint()
        if let id = request.revealTarget,
            let target = page.reveal(id, in: result, layout: layout)
        {
            offset = range.clamped(offset + target.scrollDistance(in: layout.scrollArea(of: size)))
            result = paint()
        }
        // Matches in sticky boxes move with the scroll position.
        matches = request.search.results(in: layout, scroll: offset)
        result.highlight(matches, scroll: offset)
        let focusTargets = page.compositedFocusTargets(in: result)
        if let settled = request.presentedFullscreen {
            page.fullscreenViewportDidSettle(settled)
        }
        paintedLayout = layout
        var completed = request
        completed.scroll = offset
        completed.revealSearch = false
        completed.revealTarget = nil
        var frame = Frame(
            image: nil,
            links: result.links,
            focusTargets: focusTargets.focus,
            programmaticFocusTargets: focusTargets.programmatic,
            focusDocuments: focusTargets.documentOwners,
            overridesNativeFocus: result.overridesNativeFocus,
            inputRegions: page.inputRegions(in: result),
            documentViewports: page.documentViewports(in: result),
            documentID: ObjectIdentifier(page.document),
            hasScripts: page.hasScripts,
            isFullscreen: page.isFullscreen,
            hasWheelListeners: page.hasWheelListeners,
            hasNonPassiveWheelListeners: page.hasNonPassiveWheelListeners,
            hasViewportScrollSnap: layout.viewportScrollSnapType.isActive,
            hasDocumentScrollRequest: documentRequestedScroll != nil,
            taskDeadlineChanged: page.nextTaskDeadline != previousDeadline,
            hasTextSelection: textSelection.range != nil,
            focus: page.takeFocusChange(),
            height: result.contentHeight,
            request: completed,
            searchResults: matches,
            listBoxes: page.compositedListBoxes(in: result),
            resizeHandles: layout.resizeHandles(in: size, scroll: offset)
        )
        frame.usesDarkColorScheme = result.usesDarkColorScheme
        if override != nil, size != request.cssSize {
            // Layout and CDP screenshots use the chosen viewport. The window
            // drawable still has its native size, even while emulating a page.
            var canvas = DisplayList(size: request.cssSize)
            canvas.append(result.displayList, at: .zero, clippedTo: CGRect(origin: .zero, size: canvas.size))
            frame.emulatedViewportHeight = size.height
            frame.scrollPreviewUnavailable = true
            return (frame, canvas)
        }
        if let scrolling, !frame.hasTextSelection, request.search.query.isEmpty,
            !request.revealSearch, request.revealTarget == nil, frame.documentViewports.isEmpty
        {
            frame.awaitingFirstScroll = !scrolling.isMoving
            frame.scrolling = scrolling.retained
            frame.scrollPreviewUnavailable = scrolling.unavailable
            if !frame.scrollPreviewUnavailable,
                scrolling.isMoving
                    || scrolling.shouldPrepareReplacement(
                        frame,
                        preparationTime: preparationStart.duration(to: .now)
                    ),
                frame.scrolling?.needsRefresh(at: offset, viewportHeight: size.height) ?? true
            {
                frame.scrolling = scrollContent(
                    for: frame,
                    near: scrolling.recordingCenter(for: frame, in: range)
                )
                frame.scrollPreviewUnavailable = frame.scrolling == nil
            }
        }
        return (frame, result.displayList)
    }

    func scrollContent(for frame: Frame, near center: Double? = nil) -> ScrollContent? {
        let center = center ?? frame.request.scroll
        guard !Task.isCancelled, let page, ObjectIdentifier(page.document) == frame.documentID,
            let layout, layout === paintedLayout,
            let (snapshot, document) = layout.scrollSnapshot(
                near: center,
                palette: frame.request.selectionPalette
            )
        else { return nil }
        return ScrollContent(
            snapshot: snapshot,
            regions: page.inputRegions(in: document),
            recordedAt: center
        )
    }
}
