import AppKit
import DOM
import Layout
import Metal
import Networking
import Rendering
import Web

struct FrameRequest: Sendable, Equatable {
    let size: CGSize
    let scale: Double
    var scroll: Double
    var zoom = PageZoom()
    var revision: UInt64 = 0
    var search = PageSearch(query: "")
    var revealSearch = false
    var selectionPalette: SelectionPalette = .fallback
    var revealTarget: ObjectIdentifier?

    var cssSize: CGSize { zoom.cssSize(for: size) }
    var rasterScale: Double { scale * zoom.factor }
}

struct Frame: Sendable {
    let image: CGImage?
    let links: [LinkRegion]
    let focusTargets: [FocusTarget]
    let programmaticFocusTargets: [FocusTarget]
    let focusDocuments: [ObjectIdentifier: ObjectIdentifier]
    let overridesNativeFocus: Set<ObjectIdentifier>
    let hitRegions: [HitRegion]
    let inputRegions: [DocumentHitRegion]
    let documentViewports: [DocumentViewport]
    let documentID: ObjectIdentifier
    let hasScripts: Bool
    let taskDeadlineChanged: Bool
    let hasTextSelection: Bool
    let focus: FocusChange?
    let height: Double
    let request: FrameRequest
    let searchResults: PageSearch.Results
}

enum NavigationAction: Sendable, Equatable {
    case direct
    case initiatedBy(URL)
    case userReload
    case scriptReload
}

/// Keep the mutable DOM, layout tree and device queue off the window's event loop.
actor Content {
    private let executor = DocumentExecutor.Serial()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private let session: BrowserSession
    /// The tab's request log, handed to every document it loads. It records nothing until asked.
    private let networkLog: NetworkLog
    private var page: Page?
    private var layout: LayoutEngine?
    private var paintedLayout: LayoutEngine?
    private var textSelection = ViewportSelection()
    private var pendingFragment: String?
    private var renderer: MetalRenderer?
    /// Whether a task of the document is running, and who waits for it to end.
    private var runsTask = false
    private var taskWaiters: [CheckedContinuation<Void, Never>] = []

    init(session: BrowserSession = BrowserSession(), networkLog: NetworkLog = NetworkLog()) {
        self.session = session
        self.networkLog = networkLog
    }

    struct Navigation: Sendable {
        let url: URL
        let title: String
        let history: NavigationHistory
        let icon: CGImage?
        let audio: AudioUpdates
        let console: PageConsole

        init(_ page: Page) {
            url = page.url
            title = page.title
            history = page.history
            icon = page.icon
            audio = AudioUpdates(page: page)
            console = page.console
        }
    }

    func toggleAudioMute(for document: ObjectIdentifier) {
        guard let page, ObjectIdentifier(page.document) == document else { return }
        page.toggleAudioMute()
    }

    func navigate(
        to url: URL,
        action: NavigationAction = .direct,
        viewport: LayoutViewport? = nil,
        history committed: NavigationHistory? = nil,
        replacing entry: NavigationHistory.Entry? = nil,
        downloadFolder: URL? = nil,
        progress: @escaping Page.ProgressHandler = { _ in }
    ) async throws -> Navigation {
        try Task.checkCancellation()
        let history = committed ?? page?.history ?? NavigationHistory()
        let reload = action == .userReload || action == .scriptReload
        let target = entry ?? (reload ? history.current : nil)
        let traversing = target != nil && target != history.current
        if let target, !history.contains(target) { throw CancellationError() }
        if traversing, let target, let page, history.current == page.history.current,
            page.traverse(to: target)
        {
            textSelection.endDrag()
            pendingFragment = target.url.fragment
            return Navigation(page)
        }
        if !traversing, !reload, let page, history.current == page.history.current,
            page.url.fragment != nil || url.fragment != nil,
            page.url.hasSameDocumentURL(as: url)
        {
            textSelection.endDrag()
            pendingFragment = url.fragment
            page.updateFragment(to: url, replace: target != nil)
            return Navigation(page)
        }
        let source: NavigationSource =
            switch action {
            case .direct: .direct
            case .scriptReload: .scriptReload
            case .initiatedBy(let document): .initiatedBy(document)
            case .userReload: .userReload(page?.navigationContext ?? .sameSite)
            }
        let loaded = try await Page.load(
            url,
            source: source,
            session: session,
            viewport: viewport,
            downloadFolder: downloadFolder,
            networkLog: networkLog,
            history: history,
            replacing: target,
            restoring: traversing || reload,
            isolation: self,
            progress: progress
        )
        page?.close()
        page = loaded
        layout = nil
        paintedLayout = nil
        textSelection = ViewportSelection()
        pendingFragment = loaded.url.fragment
        return Navigation(loaded)
    }

    func close() {
        page?.close()
        page = nil
        layout = nil
        paintedLayout = nil
        textSelection = ViewportSelection()
        pendingFragment = nil
    }

    func observeTasks(_ wake: AsyncStream<Void>.Continuation)
        -> (deadline: ContinuousClock.Instant?, fetching: Bool)
    {
        page?.observeTasks(wake, waitForPaint: true) ?? (nil, false)
    }

    /// The console of the document shown. Another document has another one.
    var console: PageConsole? { page?.console }

    /// Wait for a turn at the document. Its own tasks and code from the console run one at a
    /// time, since each reads what changed from state the other would reset while it is suspended.
    private func beginTask() async {
        guard runsTask else {
            runsTask = true
            return
        }
        await withCheckedContinuation { taskWaiters.append($0) }
    }

    private func endTask() {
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
        applyDocumentChanges(to: &update)
        return update
    }

    private func applyDocumentChanges(to update: inout Page.TaskUpdate) {
        update.needsLayout = update.applyLayout(to: &layout)
        if let fragment = update.scrollToFragment {
            pendingFragment = fragment
            update.needsLayout = true
        }
    }

    /// One level of the properties of a value the console showed. Nil for a value of a document
    /// that is gone.
    func expandConsole(_ handle: PageConsole.Handle) -> [PageConsole.Property]? {
        page?.expandConsole(handle)
    }

    func completeConsole(_ expression: String, in console: PageConsole) -> [String] {
        page?.completeConsole(expression, in: console) ?? []
    }

    func nextTask(
        input: DocumentInput? = nil,
        selection: ViewportSelection.Pointer? = nil
    ) async throws -> Page.TaskUpdate? {
        await beginTask()
        defer { endTask() }
        try Task.checkCancellation()
        guard let current = page else { return nil }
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
        guard var update = try await current.runDueTask(session: session, input: input),
            page === current
        else { return nil }
        try Task.checkCancellation()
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
            at: hit.nodeID,
            by: delta,
            layout: paintedLayout
        ) ?? delta
    }

    func frame(for request: FrameRequest, target: WindowTarget?) throws -> Frame? {
        try Task.checkCancellation()
        guard let page else { return nil }
        let previousDeadline = page.nextTaskDeadline
        let size = request.cssSize
        let scale = request.rasterScale
        if page.viewportDidResize(to: size, scale: scale) {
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
        let desired = pendingFragment.map { layout.scrollOffset(forFragment: $0) } ?? request.scroll
        let matches = request.search.results(in: layout)
        var offset =
            request.revealSearch
            ? range.revealing(matches.current, from: desired) : range.clamped(desired)
        pendingFragment = nil
        func paint() -> LayoutResult {
            layout.paint(scroll: offset, selection: textSelection.range, palette: request.selectionPalette)
        }
        var result = paint()
        if let id = request.revealTarget,
            let rect = page.reveal(id, in: result, layout: layout)
        {
            offset = range.clamped(
                offset + rect.verticalRevealOffset(in: CGRect(origin: .zero, size: size))
            )
            result = paint()
        }
        result.highlight(matches, scroll: offset)
        let focusTargets = page.compositedFocusTargets(in: result)
        let image: CGImage?
        if let target {
            let gpu = try renderer ?? MetalRenderer(displaying: target)
            renderer = gpu
            try gpu.render(result.displayList, scale: scale, into: target)
            image = nil
        } else {
            image = try SoftwareRenderer.render(result.displayList, scale: scale)
        }
        paintedLayout = layout
        var completed = request
        completed.scroll = offset
        completed.revealSearch = false
        completed.revealTarget = nil
        return Frame(
            image: image,
            links: result.links,
            focusTargets: focusTargets.focus,
            programmaticFocusTargets: focusTargets.programmatic,
            focusDocuments: focusTargets.documentOwners,
            overridesNativeFocus: result.overridesNativeFocus,
            hitRegions: result.hitRegions,
            inputRegions: page.inputRegions(in: result),
            documentViewports: page.documentViewports(in: result),
            documentID: ObjectIdentifier(page.document),
            hasScripts: page.hasScripts,
            taskDeadlineChanged: page.nextTaskDeadline != previousDeadline,
            hasTextSelection: textSelection.range != nil,
            focus: page.takeFocusChange(),
            height: result.contentHeight,
            request: completed,
            searchResults: matches
        )
    }
}

/// Keep the last rendered bitmap at its natural point size until reflow finishes.
/// Only one paint runs at a time. During a long drag the newest geometry replaces
/// pending work, without cancelling every intermediate frame before presentation.
@MainActor
final class Viewport: NSView, NSMenuItemValidation {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    let content: Content
    var zoom = PageZoom() {
        didSet {
            if zoom != oldValue { requestFrame() }
        }
    }
    var cssSize: CGSize { zoom.cssSize(for: bounds.size) }
    /// The requests of the documents this viewport loads. It stays off until the Network tool asks.
    let networkLog = NetworkLog()
    let surface = CALayer()
    let focusOverlay = CAShapeLayer()
    let scroller = ViewportScroller()
    private let gpu: CAMetalLayer? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.presentsWithTransaction = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.contentsGravity = .topLeft
        return layer
    }()
    enum LinkDisposition {
        case currentTab, newTab, backgroundTab
    }

    var onLink: (String, LinkDisposition) -> Void = { _, _ in }
    var onDocumentUpdate: (Page.TaskUpdate) -> Void = { _ in }
    var onBack: () -> Void = {}
    var onForward: () -> Void = {}
    var onFocusExit: () -> Void = {}
    var onError: (Error) -> Void = { _ in }
    /// The link under the pointer changed, or the pointer moved over it. Nil when it is over none.
    var onLinkHover: (LinkHover?) -> Void = { _ in }
    var writeSelectionToPasteboard: (String) -> Void = { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
    private(set) var frameData: Frame?
    private(set) var drawing: Task<Void, Never>?
    private(set) var pageTasks: Task<Void, Never>?
    private var wake: AsyncStream<Void>.Continuation?
    private var inputPaused = false
    /// Counts the times the document's tasks were held, so that work begun before one can tell.
    private var pauses = 0
    private var recheckTasks = false
    private var inputs: [ViewportInput] = []
    private var applyingKeyDefault = false
    private var revision: UInt64 = 0
    private var pending: FrameRequest?
    private var active: FrameRequest?
    private var selectionPalette: SelectionPalette?
    private var scroll = 0.0
    private(set) var focusedTargetID: ObjectIdentifier?
    private var focusedDocumentID: ObjectIdentifier?
    private var focusVisible = false
    private var focusSuspended = false
    private var revealFocus = false
    private var pointer: MouseEventDetails?
    private var hoveredTargetID: ObjectIdentifier?
    private var linkHover: LinkHover? {
        didSet { if linkHover != oldValue { onLinkHover(linkHover) } }
    }
    private var pressedDocumentID: ObjectIdentifier?
    private var pressedViewportOrigin = CGPoint.zero
    private var retargetedPointer = false
    private var hasPage = false
    var search = PageSearch(query: "") {
        didSet { if search != oldValue { requestFrame() } }
    }
    var onSearchResults: ((PageSearch.Results) -> Void)?

    init(frame: NSRect = .zero, session: BrowserSession = BrowserSession()) {
        content = Content(session: session, networkLog: networkLog)
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layerContentsPlacement = .topLeft
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.masksToBounds = true
        surface.contentsGravity = .topLeft
        layer?.addSublayer(surface)
        if let gpu { surface.addSublayer(gpu) }
        focusOverlay.fillColor = NSColor.clear.cgColor
        focusOverlay.strokeColor = NSColor.keyboardFocusIndicatorColor.cgColor
        focusOverlay.lineWidth = 2
        focusOverlay.lineJoin = .round
        focusOverlay.isHidden = true
        layer?.addSublayer(focusOverlay)
        scroller.onStep = { [weak self] command in self?.scroll(command) ?? false }
        scroller.target = self
        scroller.action = #selector(scrollFromControl)
        addSubview(scroller)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [
                    .inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited,
                    .cursorUpdate, .enabledDuringMouseDrag,
                ],
                owner: self,
                userInfo: nil
            )
        )
    }

    required init?(coder: NSCoder) { nil }

    func stop() {
        reset()
        Task { [content] in await content.close() }
    }

    private func reset() {
        pausePageTasks()
        revision = 0
        hasPage = false
        drawing?.cancel()
        drawing = nil
        active = nil
        pending = nil
        scroll = 0
        frameData = nil
        scroller.synchronize(in: bounds, range: scrollRange, offset: 0)
        clearFocus()
        hoveredTargetID = nil
        linkHover = nil
        pressedDocumentID = nil
        pressedViewportOrigin = .zero
        if pointer != nil, window?.isKeyWindow == true { NSCursor.arrow.set() }
        pointer = nil
        retargetedPointer = false
    }

    func startPage() {
        let lastPointer = pointer
        reset()
        pointer = lastPointer
        hasPage = true
        requestFrame()
        resumePageTasks()
    }

    func pausePageTasks() {
        inputPaused = true
        pauses += 1
        inputs.removeAll()
        wake?.finish()
        wake = nil
        pageTasks?.cancel()
        pageTasks = nil
    }

    func resumePageTasks() {
        guard hasPage, pageTasks == nil else { return }
        inputPaused = false
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        pageTasks = Task { [weak self, content] in
            defer {
                wake.finish()
                if !Task.isCancelled {
                    self?.wake = nil
                    self?.pageTasks = nil
                }
            }
            var iterator = signals.makeAsyncIterator()
            do {
                while let self, await self.waitForTask(&iterator, wake: wake) {
                    let event = inputs.isEmpty ? nil : inputs.removeFirst()
                    let input: DocumentInput?
                    let selection: ViewportSelection.Pointer?
                    switch event?.action {
                    case .selection(let command, let documentID):
                        await performSelectionCommand(command, in: documentID)
                        continue
                    case .document(let documentInput, let pointerSelection):
                        (input, selection) = (documentInput, pointerSelection)
                    case nil:
                        (input, selection) = (nil, nil)
                    }
                    let update = try await content.nextTask(input: input, selection: selection)
                    guard !Task.isCancelled else { return }
                    guard let update else { continue }
                    apply(update, documentID: input?.documentID)
                    guard !Task.isCancelled, update.navigation == nil else { continue }
                    if let link = update.link {
                        followLink(link.href, target: link.target, disposition: event?.disposition)
                    } else if let key = event?.key, !update.canceled, !update.handledKeyboardActivation {
                        if update.needsLayout { await drawing?.value }
                        guard !Task.isCancelled else { return }
                        applyingKeyDefault = true
                        performKeyDefault(key)
                        applyingKeyDefault = false
                    }
                }
            } catch {
                if !Task.isCancelled { self?.onError(error) }
            }
        }
    }

    /// Show what a task of the document changed, and tell the tab.
    private func apply(_ update: Page.TaskUpdate, documentID: ObjectIdentifier? = nil) {
        if let change = update.focus, !inputs.contains(where: \.changesFocus) {
            applyFocus(change, documentID: documentID)
            if !update.needsLayout, let frame = frameData { updateFocusOverlay(in: frame) }
        }
        if update.needsLayout {
            revision &+= 1
            requestFrame()
        }
        onDocumentUpdate(update)
    }

    /// Run code from the console in the document `console` belongs to. What it changes is shown
    /// and reported as after any task of the document, and the timers and requests it started are
    /// waited for. Nothing runs while a navigation holds the document's tasks, and what comes back
    /// after one began is dropped, as it is for a task. Cancelling the task that waits stops the run.
    func evaluate(_ source: String, in console: PageConsole) async {
        guard hasPage, !inputPaused else { return }
        let pauses = pauses
        do {
            let update = try await content.evaluateConsole(source, in: console)
            guard let update, !Task.isCancelled, pauses == self.pauses else { return }
            apply(update)
            wake?.yield()
            resumePageTasks()
        } catch {
            if !Task.isCancelled { onError(error) }
        }
    }

    /// Wait on input, network delivery or the earliest timer. A coalesced
    /// signal means recheck the queues, so no wake is lost between actors.
    private func waitForTask(
        _ signals: inout AsyncStream<Void>.Iterator,
        wake: AsyncStream<Void>.Continuation
    ) async -> Bool {
        while !Task.isCancelled, inputs.isEmpty {
            recheckTasks = false
            let (deadline, fetching) = await content.observeTasks(wake)
            if Task.isCancelled || !inputs.isEmpty { break }
            if let deadline, deadline <= .now { return true }
            // A frame can be presented while the actor returns an idle snapshot.
            if recheckTasks { continue }
            guard deadline != nil || fetching else { return false }
            let alarm = deadline.map { time in
                Task {
                    try await Task.sleep(until: time, clock: .continuous)
                    wake.yield()
                }
            }
            let signal: Void? = await signals.next(isolation: #isolation)
            alarm?.cancel()
            if signal == nil { return false }
        }
        return !Task.isCancelled
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        requestFrame()
    }

    override func layout() {
        super.layout()
        requestFrame()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestFrame()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        selectionPalette = nil
        requestFrame()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        requestFrame()
    }

    private var scrollRange: ScrollRange {
        ScrollRange(viewportHeight: cssSize.height, contentHeight: frameData?.height ?? 0)
    }

    func scroll(by delta: Double) {
        scroll(to: scroll + delta)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        if !focusSuspended { clearFocus() }
        return true
    }

    /// Step aside for another view without telling the page. The document keeps its
    /// focused element, so no blur is dispatched; only the focus ring is hidden.
    /// Losing first responder is a real blur again after `resumeFocus()`.
    func suspendFocus() {
        focusSuspended = true
        focusOverlay.isHidden = true
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }

    /// Show the focus ring again. The caller decides who becomes first responder.
    func resumeFocus() {
        focusSuspended = false
        if let frame = frameData { updateFocusOverlay(in: frame) }
    }

    override func scrollWheel(with event: NSEvent) {
        let unit: CGFloat = event.hasPreciseScrollingDeltas ? -1 : -28
        let delta = CGVector(dx: event.scrollingDeltaX * unit, dy: event.scrollingDeltaY * unit)
        let point = convert(event.locationInWindow, from: nil)
        scroll(at: point, by: delta)
    }

    func scroll(at point: CGPoint, by viewDelta: CGVector) {
        let delta = (frameData?.request.zoom ?? zoom).cssDelta(for: viewDelta)
        guard let frame = frameData, let hit = frame.hit(at: point),
            hit.documentID != frame.documentID || hit.hasWheelTarget
        else {
            scroll(by: delta.dy)
            return
        }
        let documentID = frame.documentID
        Task { [weak self, content] in
            let remaining = await content.scroll(at: hit, by: delta)
            guard let self, frameData?.documentID == documentID else { return }
            let changed = remaining != delta
            if changed { revision &+= 1 }
            let previous = scroll
            scroll(by: remaining.dy)
            if changed, scroll == previous { requestFrame() }
        }
    }

    private func enqueue(
        _ action: DocumentInput.Action,
        documentID: ObjectIdentifier? = nil,
        key: NSEvent? = nil,
        disposition: LinkDisposition? = nil,
        selection: ViewportSelection.Pointer? = nil
    ) {
        guard hasPage, !inputPaused, let frame = frameData else { return }
        enqueue(
            ViewportInput(
                action: .document(
                    DocumentInput(documentID: documentID ?? frame.documentID, action: action),
                    selection
                ),
                key: key,
                disposition: disposition
            )
        )
    }

    private func enqueue(_ event: ViewportInput) {
        if applyingKeyDefault {
            // The default action belongs to the keydown that just finished,
            // even if keyup or another Tab is already waiting.
            inputs.insert(event, at: 0)
        } else if event.isMove, inputs.last?.isMove == true {
            inputs[inputs.count - 1] = event
        } else {
            inputs.append(event)
        }
        wake?.yield()
        resumePageTasks()
    }

    override func mouseEntered(with event: NSEvent) { track(event, phase: .boundary) }
    override func mouseMoved(with event: NSEvent) { track(event, phase: .move) }
    override func mouseDragged(with event: NSEvent) { track(event, phase: .move) }

    func windowDidResignKey() {
        focusOverlay.isHidden = true
        scroller.trackEdge(at: nil)
        var mouse = pointer ?? MouseEventDetails()
        mouse.buttons = 0
        pointer = nil
        hoveredTargetID = nil
        linkHover = nil
        enqueue(
            .pointer(
                .cancel,
                target: nil,
                focus: nil,
                mouse: translatedMouse(mouse, in: pressedViewportOrigin)
            ),
            documentID: pressedDocumentID,
            selection: .cancel
        )
        pressedDocumentID = nil
        pressedViewportOrigin = .zero
    }

    func windowDidBecomeKey() {
        guard let window, let frame = frameData else { return }
        updateFocusOverlay(in: frame)
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        var mouse = MouseEventDetails()
        mouse.clientX = point.x
        mouse.clientY = point.y
        pointer = mouse
        updatePointer(in: frame, previous: nil)
    }

    override func mouseExited(with event: NSEvent) {
        scroller.trackEdge(at: nil)
        NSCursor.arrow.set()
        let mouse = event.mouseDetails(at: convert(event.locationInWindow, from: nil))
        pointer = nil
        hoveredTargetID = nil
        linkHover = nil
        enqueue(.pointer(.boundary, target: nil, focus: nil, mouse: mouse))
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        NSCursor.forCSS(pointerHit(at: point, in: frameData)?.cursor).set()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        track(event, phase: .down)
    }

    override func mouseUp(with event: NSEvent) { track(event, phase: .up) }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        track(event, phase: .down)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseUp(with: event)
            return
        }
        track(event, phase: .up)
    }

    private func track(_ event: NSEvent, phase: DocumentInput.PointerPhase) {
        let point = convert(event.locationInWindow, from: nil)
        let rawMouse = event.mouseDetails(at: point)
        pointer = bounds.contains(point) ? rawMouse : nil
        retargetedPointer = false
        let hit = pointerHit(at: point, in: frameData)
        NSCursor.forCSS(hit?.cursor).set()
        guard let frame = frameData else { return }
        linkHover = frame.linkHover(over: hit, at: point)
        let mouse = frame.cssMouse(rawMouse)
        let cssPoint = CGPoint(x: mouse.clientX, y: mouse.clientY)
        let hitDocumentID = hit?.documentID ?? frame.documentID
        if phase == .down {
            pressedDocumentID = hitDocumentID
            pressedViewportOrigin = hit?.viewportOrigin ?? .zero
        }
        let documentID: ObjectIdentifier?
        switch phase {
        case .up, .cancel: documentID = pressedDocumentID ?? hitDocumentID
        default: documentID = hitDocumentID
        }
        let target = documentID == hitDocumentID ? hit?.nodeID : nil
        let focus = documentID == hitDocumentID ? hit?.focusID : nil
        let routedMouse =
            documentID == hitDocumentID
            ? hit.map { $0.mouse(mouse) } ?? mouse
            : translatedMouse(mouse, in: pressedViewportOrigin)
        let scroll = frame.request.scroll
        let selection: ViewportSelection.Pointer? =
            switch event.type {
            case .leftMouseDown where hitDocumentID != frame.documentID: .cancel
            case .leftMouseDown: .down(point: cssPoint, scroll: scroll)
            case .leftMouseDragged: .drag(point: cssPoint, scroll: scroll)
            case .leftMouseUp: .up(point: cssPoint, scroll: scroll)
            default: nil
            }
        if phase == .move, selection == nil, !frame.hasScripts, hoveredTargetID == hit?.nodeID { return }
        hoveredTargetID = hit?.nodeID
        let disposition: LinkDisposition? =
            mouse.modifiers.metaKey || mouse.button == 1
            ? (mouse.modifiers.shiftKey ? .newTab : .backgroundTab) : nil
        enqueue(
            .pointer(
                phase,
                target: target,
                focus: focus,
                mouse: routedMouse
            ),
            documentID: documentID,
            disposition: disposition,
            selection: selection
        )
        if phase == .up || phase == .cancel {
            pressedDocumentID = nil
            pressedViewportOrigin = .zero
        }
    }

    private func pointerHit(at point: CGPoint, in frame: Frame?) -> DocumentHitRegion? {
        let inside = bounds.contains(point)
        let overScroller = scroller.trackEdge(at: inside ? point : nil)
        return inside && !overScroller ? frame?.hit(at: point) : nil
    }

    private func updatePointer(in frame: Frame, previous: FrameRequest?) {
        guard let pointer else { return }
        let point = CGPoint(x: pointer.clientX, y: pointer.clientY)
        let hit = pointerHit(at: point, in: frame)
        linkHover = frame.linkHover(over: hit, at: point)
        if window?.isKeyWindow == true { NSCursor.forCSS(hit?.cursor).set() }
        if previous?.scroll != frame.request.scroll || previous?.size != frame.request.size
            || previous?.zoom != frame.request.zoom
        {
            retargetedPointer = false
        }
        // A hover rule can hide its own target. Do not feed the resulting
        // layout back into an unlimited series of synthetic boundary events.
        guard !retargetedPointer, hit?.nodeID != hoveredTargetID else { return }
        hoveredTargetID = hit?.nodeID
        retargetedPointer = true
        let mouse = frame.cssMouse(pointer)
        enqueue(
            .pointer(
                .boundary,
                target: hit?.nodeID,
                focus: nil,
                mouse: hit.map { $0.mouse(mouse) } ?? mouse
            ),
            documentID: hit?.documentID
        )
    }

    private func translatedMouse(_ mouse: MouseEventDetails, in viewportOrigin: CGPoint) -> MouseEventDetails
    {
        var result = mouse
        result.clientX -= viewportOrigin.x
        result.clientY -= viewportOrigin.y
        return result
    }

    private func followLink(_ href: String, target: String?, disposition: LinkDisposition?) {
        onLink(href, disposition ?? (target?.lowercased() == "_blank" ? .newTab : .currentTab))
    }

    override func keyDown(with event: NSEvent) {
        guard frameData?.hasScripts == true || handlesKeyboardActivation(event) else {
            performKeyDefault(event)
            return
        }
        enqueue(.key(event.keyDetails, down: true), key: event)
    }

    override func keyUp(with event: NSEvent) {
        guard frameData?.hasScripts == true || handlesKeyboardActivation(event) else {
            super.keyUp(with: event)
            return
        }
        enqueue(.key(event.keyDetails, down: false))
    }

    private func handlesKeyboardActivation(_ event: NSEvent) -> Bool {
        switch event.keyDetails.code {
        case "Enter", "NumpadEnter", "Space": return true
        default: return false
        }
    }

    private func performKeyDefault(_ event: NSEvent) {
        guard let command = KeyboardNavigation.command(for: event) else {
            super.keyDown(with: event)
            return
        }
        switch command {
        case .scroll(let request):
            scroll(request)
        case .focus(let direction):
            moveFocus(direction)
        case .back: onBack()
        case .forward: onForward()
        case .selectAll: selectAll(nil)
        case .copy: copy(nil)
        }
    }

    override func selectAll(_ sender: Any?) {
        enqueueSelectionCommand(.selectAll)
    }

    @objc func copy(_ sender: Any?) {
        enqueueSelectionCommand(.copy)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)): return selectionDocumentID != nil && frameData?.hasTextSelection == true
        case #selector(selectAll(_:)): return selectionDocumentID != nil
        default: return true
        }
    }

    private var selectionDocumentID: ObjectIdentifier? {
        guard hasPage, !inputPaused, let frame = frameData,
            focusedDocumentID == nil || focusedDocumentID == frame.documentID
        else { return nil }
        return frame.documentID
    }

    private func enqueueSelectionCommand(_ command: ViewportSelection.Command) {
        guard let documentID = selectionDocumentID else { return }
        enqueue(ViewportInput(action: .selection(command, documentID: documentID)))
    }

    private func performSelectionCommand(
        _ command: ViewportSelection.Command,
        in documentID: ObjectIdentifier
    ) async {
        switch command {
        case .selectAll:
            if await content.selectAllText(in: documentID), !Task.isCancelled {
                revision &+= 1
                requestFrame()
            }
        case .copy:
            if let text = await content.selectedText(in: documentID), !text.isEmpty, !Task.isCancelled {
                writeSelectionToPasteboard(text)
            }
        }
    }

    /// A tab can start navigating before its window has laid out the page area.
    var initialLayoutViewport: LayoutViewport? {
        window?.contentView?.layoutSubtreeIfNeeded()
        guard let request = frameRequest else { return nil }
        return LayoutViewport(size: request.cssSize, scale: request.rasterScale)
    }

    private var frameRequest: FrameRequest? {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        return FrameRequest(
            size: size,
            scale: Double(window?.backingScaleFactor ?? 1),
            scroll: scroll,
            zoom: zoom,
            revision: revision,
            search: search
        )
    }

    private func requestFrame(revealing target: ObjectIdentifier? = nil) {
        guard hasPage, var request = frameRequest else { return }
        let palette = selectionPalette ?? ViewportSelection.palette(in: effectiveAppearance)
        selectionPalette = palette
        request.selectionPalette = palette
        request.revealSearch = request.shouldRevealSearch(after: frameData)
        request.revealTarget = target ?? pending?.revealTarget.flatMap { $0 == focusedTargetID ? $0 : nil }
        if let active {
            pending = active == request ? nil : request
            return
        }
        if frameData?.request == request {
            pending = nil
            return
        }
        guard pending != request else { return }
        pending = request
        guard drawing == nil else { return }
        drawing = Task { [weak self] in
            guard let self else { return }
            while let request = pending {
                pending = nil
                active = request
                do {
                    let drawable = drawable(for: request)
                    let frame = try await withTaskExecutorPreference(DocumentExecutor.shared) {
                        try await content.frame(for: request, target: drawable.map(WindowTarget.init))
                    }
                    guard !Task.isCancelled else { return }
                    if let frame { present(frame, on: drawable) }
                } catch {
                    guard !Task.isCancelled else { return }
                    onError(error)
                }
                active = nil
            }
            drawing = nil
        }
    }

    private func drawable(for request: FrameRequest) -> (any CAMetalDrawable)? {
        guard let gpu else { return nil }
        let pixels = CGSize(
            width: ceil(request.size.width * request.scale),
            height: ceil(request.size.height * request.scale)
        )
        guard pixels.width <= 16_384, pixels.height <= 16_384,
            pixels.width * pixels.height <= 67_108_864
        else { return nil }
        if gpu.drawableSize != pixels { gpu.drawableSize = pixels }
        return gpu.nextDrawable()
    }

    private func present(_ frame: Frame, on drawable: (any CAMetalDrawable)?) {
        let previous = frameData?.request
        frameData = frame
        if let change = frame.focus { applyFocus(change) }
        if pending == nil { scroll = frame.request.scroll }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.contentsScale = frame.request.scale
        surface.frame = CGRect(origin: .zero, size: frame.request.size)
        surface.contents = frame.image
        gpu?.isHidden = drawable == nil
        gpu?.contentsScale = frame.request.scale
        gpu?.frame = surface.bounds
        updateFocusOverlay(in: frame)
        drawable?.present()
        CATransaction.commit()
        scroller.synchronize(in: bounds, range: scrollRange, offset: scroll)
        updatePointer(in: frame, previous: previous)
        if frame.request.search == search { onSearchResults?(frame.searchResults) }
        // Resize listeners in any document can schedule work during layout.
        if frame.taskDeadlineChanged && !inputPaused {
            recheckTasks = true
            wake?.yield()
            resumePageTasks()
        }
    }

    @objc private func scrollFromControl() {
        switch scroller.hitPart {
        case .decrementPage: scroll(.pageUp)
        case .incrementPage: scroll(.pageDown)
        default: scroll(to: scrollRange.end * scroller.doubleValue)
        }
    }

    @discardableResult
    private func scroll(_ command: KeyboardNavigation.ScrollCommand) -> Bool {
        let previous = scroll
        scroll(to: scrollRange.offset(for: command, from: scroll))
        return scroll != previous
    }

    private func scroll(to offset: Double) {
        let offset = scrollRange.clamped(offset)
        guard offset != scroll else { return }
        scroll = offset
        scroller.synchronize(in: bounds, range: scrollRange, offset: offset)
        scroller.reveal()
        requestFrame()
    }

    private func clearFocus() {
        if focusedTargetID != nil { enqueue(.focus(nil), documentID: focusedDocumentID) }
        focusedTargetID = nil
        focusedDocumentID = nil
        focusVisible = false
        revealFocus = false
        focusOverlay.isHidden = true
    }

    private func applyFocus(_ change: FocusChange, documentID: ObjectIdentifier? = nil) {
        focusedTargetID = change.id
        focusedDocumentID = documentID
        focusVisible = change.visible
        revealFocus = !change.preventScroll
    }

    func moveFocus(_ direction: KeyboardNavigation.FocusDirection) {
        guard let frame = frameData,
            let target = KeyboardNavigation.nextTarget(
                after: focusedTargetID,
                in: frame.focusTargets,
                direction: direction,
                tree: frame.programmaticFocusTargets
            )
        else {
            clearFocus()
            onFocusExit()
            return
        }
        focusedTargetID = target.id
        focusedDocumentID = frame.documentID(forFocusTarget: target.id)
        focusVisible = true
        revealFocus = true
        updateFocusOverlay(in: frame)
        enqueue(.focus(target.id), documentID: focusedDocumentID)
    }

    private func updateFocusOverlay(in frame: Frame) {
        guard let id = focusedTargetID else {
            focusOverlay.isHidden = true
            return
        }
        guard let target = frame.programmaticFocusTargets.first(where: { $0.id == id }) else {
            clearFocus()
            return
        }
        if revealFocus {
            revealFocus = false
            if let clip = target.scrollClip, clip.isNull || target.bounds.revealOffset(in: clip) != .zero {
                focusOverlay.isHidden = true
                requestFrame(revealing: id)
                return
            }
            let visible = CGRect(origin: .zero, size: frame.request.cssSize)
            let delta = KeyboardNavigation.revealOffset(for: target, in: visible)
            // Use the scroll position that produced the target's rectangles.
            scroll(to: frame.request.scroll + delta)
        }
        guard focusVisible, !focusSuspended, window?.isKeyWindow == true,
            !frame.overridesNativeFocus.contains(id)
        else {
            focusOverlay.isHidden = true
            return
        }
        let path = CGMutablePath()
        for cssRect in target.rects {
            let clipped = target.scrollClip?.intersection(cssRect) ?? cssRect
            guard !clipped.isNull else { continue }
            let rect = frame.request.zoom.viewRect(for: clipped)
            guard rect.intersects(bounds) else { continue }
            path.addRoundedRect(in: rect, cornerWidth: 3, cornerHeight: 3)
        }
        focusOverlay.path = path
        focusOverlay.frame = bounds
        focusOverlay.isHidden = path.isEmpty
    }
}
