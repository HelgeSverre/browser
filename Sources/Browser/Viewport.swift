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

    var cssSize: CGSize { zoom.cssSize(for: size) }
    var rasterScale: Double { scale * zoom.factor }
}

struct Frame: Sendable {
    let image: CGImage?
    let links: [LinkRegion]
    let focusTargets: [FocusTarget]
    let programmaticFocusTargets: [FocusTarget]
    let overridesNativeFocus: Set<ObjectIdentifier>
    let hitRegions: [HitRegion]
    let documentID: ObjectIdentifier
    let hasScripts: Bool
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
    private let session: BrowserSession
    private var page: Page?
    private var layout: LayoutEngine?
    private var pendingFragment: String?
    private var renderer: MetalRenderer?

    init(session: BrowserSession = BrowserSession()) {
        self.session = session
    }

    struct Navigation: Sendable {
        let url: URL
        let title: String
        let diagnostics: String?
        let icon: CGImage?
        let audio: AudioUpdates

        init(_ page: Page) {
            url = page.url
            title = page.title
            diagnostics = page.diagnosticSummary
            icon = page.icon
            audio = AudioUpdates(page: page)
        }
    }

    func toggleAudioMute(for document: ObjectIdentifier) {
        guard let page, ObjectIdentifier(page.document) == document else { return }
        page.toggleAudioMute()
    }

    func navigate(
        to url: URL,
        action: NavigationAction = .direct,
        viewportWidth: Double = 0,
        downloadFolder: URL? = nil,
        progress: @escaping Page.ProgressHandler = { _ in }
    ) async throws -> Navigation {
        if action != .userReload, action != .scriptReload, let page,
            page.url.fragment != nil || url.fragment != nil,
            page.url.hasSameDocumentURL(as: url)
        {
            pendingFragment = url.fragment
            page.updateFragment(to: url)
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
            viewportWidth: viewportWidth,
            downloadFolder: downloadFolder,
            progress: progress
        )
        try Task.checkCancellation()
        page?.close()
        page = loaded
        layout = nil
        pendingFragment = loaded.url.fragment
        return Navigation(loaded)
    }

    func close() {
        page?.close()
        page = nil
        layout = nil
        pendingFragment = nil
    }

    func observeTasks(_ wake: AsyncStream<Void>.Continuation)
        -> (deadline: ContinuousClock.Instant?, fetching: Bool)
    {
        page?.observeTasks(wake) ?? (nil, false)
    }

    func nextTask(input: DocumentInput? = nil) async throws -> Page.TaskUpdate? {
        try Task.checkCancellation()
        guard let current = page else { return nil }
        guard var update = try await current.runDueTask(session: session, input: input),
            page === current
        else { return nil }
        if update.needsLayout {
            layout = nil
        } else if let layout, layout.updateUserActions(update.userActions) {
            update.needsLayout = true
        }
        return update
    }

    func frame(for request: FrameRequest, target: WindowTarget?) throws -> Frame? {
        try Task.checkCancellation()
        guard let page else { return nil }
        let size = request.cssSize
        let scale = request.rasterScale
        if page.viewportDidResize(to: size.width) {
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
        let offset =
            request.revealSearch
            ? range.revealing(matches.current, from: desired) : range.clamped(desired)
        pendingFragment = nil
        var result = layout.paint(scroll: offset)
        result.highlight(matches, scroll: offset)
        let image: CGImage?
        if let target {
            let gpu = try renderer ?? MetalRenderer(displaying: target)
            renderer = gpu
            try gpu.render(result.displayList, scale: scale, into: target)
            image = nil
        } else {
            image = try SoftwareRenderer.render(result.displayList, scale: scale)
        }
        var completed = request
        completed.scroll = offset
        completed.revealSearch = false
        return Frame(
            image: image,
            links: result.links,
            focusTargets: result.focusTargets,
            programmaticFocusTargets: result.programmaticFocusTargets,
            overridesNativeFocus: result.overridesNativeFocus,
            hitRegions: result.hitRegions,
            documentID: ObjectIdentifier(page.document),
            hasScripts: page.hasScripts,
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
final class Viewport: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    let content: Content
    var zoom = PageZoom() {
        didSet {
            if zoom != oldValue { requestFrame() }
        }
    }
    var cssSize: CGSize { zoom.cssSize(for: bounds.size) }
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
    private(set) var frameData: Frame?
    private(set) var drawing: Task<Void, Never>?
    private(set) var pageTasks: Task<Void, Never>?
    private var wake: AsyncStream<Void>.Continuation?
    private var inputPaused = false
    private var inputs: [ViewportInput] = []
    private var applyingKeyDefault = false
    private var revision: UInt64 = 0
    private var pending: FrameRequest?
    private var active: FrameRequest?
    private var scroll = 0.0
    private(set) var focusedTargetID: ObjectIdentifier?
    private var focusVisible = false
    private var focusSuspended = false
    private var revealFocus = false
    private var pointer: MouseEventDetails?
    private var hoveredTargetID: ObjectIdentifier?
    private var retargetedPointer = false
    private var hasPage = false
    var search = PageSearch(query: "") {
        didSet { if search != oldValue { requestFrame() } }
    }
    var onSearchResults: ((PageSearch.Results) -> Void)?

    init(frame: NSRect = .zero, session: BrowserSession = BrowserSession()) {
        content = Content(session: session)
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
                    let update = try await content.nextTask(input: event?.input)
                    guard !Task.isCancelled else { return }
                    guard let update else { continue }
                    if let change = update.focus, !inputs.contains(where: \.changesFocus) {
                        applyFocus(change)
                        if !update.needsLayout, let frame = frameData { updateFocusOverlay(in: frame) }
                    }
                    if update.needsLayout {
                        revision &+= 1
                        requestFrame()
                    }
                    onDocumentUpdate(update)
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

    /// Wait on input, network delivery or the earliest timer. A coalesced
    /// signal means recheck the queues, so no wake is lost between actors.
    private func waitForTask(
        _ signals: inout AsyncStream<Void>.Iterator,
        wake: AsyncStream<Void>.Continuation
    ) async -> Bool {
        while !Task.isCancelled, inputs.isEmpty {
            let (deadline, fetching) = await content.observeTasks(wake)
            if Task.isCancelled || !inputs.isEmpty { break }
            if let deadline, deadline <= .now { return true }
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
        scroll(by: -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 28) / zoom.factor)
    }

    private func enqueue(
        _ action: DocumentInput.Action,
        key: NSEvent? = nil,
        disposition: LinkDisposition? = nil
    ) {
        guard hasPage, !inputPaused, let frame = frameData else { return }
        let event = ViewportInput(
            input: frame.documentInput(for: action),
            key: key,
            disposition: disposition
        )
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
        enqueue(.pointer(.cancel, target: nil, focus: nil, mouse: mouse))
    }

    func windowDidBecomeKey() {
        guard let window, let frame = frameData else { return }
        updateFocusOverlay(in: frame)
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point), !scroller.trackEdge(at: point) else { return }
        var mouse = MouseEventDetails()
        mouse.clientX = point.x
        mouse.clientY = point.y
        pointer = mouse
        updatePointer(in: frame, previous: nil)
    }

    override func mouseExited(with event: NSEvent) {
        scroller.trackEdge(at: nil)
        let mouse = event.mouseDetails(at: convert(event.locationInWindow, from: nil))
        pointer = nil
        hoveredTargetID = nil
        enqueue(.pointer(.boundary, target: nil, focus: nil, mouse: mouse))
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if scroller.trackEdge(at: point) {
            NSCursor.arrow.set()
            return
        }
        NSCursor.forCSS(frameData?.hit(at: point)?.cursor).set()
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
        let mouse = event.mouseDetails(at: point)
        let overScroller = (phase == .move || phase == .boundary) && scroller.trackEdge(at: point)
        if overScroller { NSCursor.arrow.set() }
        pointer = bounds.contains(point) && !overScroller ? mouse : nil
        retargetedPointer = false
        guard let frame = frameData else { return }
        let hit = pointer == nil ? nil : frame.hit(at: point)
        if pointer != nil { NSCursor.forCSS(hit?.cursor).set() }
        if phase == .move, !frame.hasScripts, hoveredTargetID == hit?.nodeID { return }
        hoveredTargetID = hit?.nodeID
        let disposition: LinkDisposition? =
            mouse.modifiers.metaKey || mouse.button == 1
            ? (mouse.modifiers.shiftKey ? .newTab : .backgroundTab) : nil
        enqueue(
            .pointer(phase, target: hit?.nodeID, focus: hit?.focusID, mouse: mouse),
            disposition: disposition
        )
    }

    private func updatePointer(in frame: Frame, previous: FrameRequest?) {
        guard let pointer else { return }
        let point = CGPoint(x: pointer.clientX, y: pointer.clientY)
        let hit = bounds.contains(point) ? frame.hit(at: point) : nil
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
        enqueue(.pointer(.boundary, target: hit?.nodeID, focus: nil, mouse: pointer))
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
            scroll(to: scrollRange.offset(for: request, from: scroll))
        case .focus(let direction):
            moveFocus(direction)
        case .back: onBack()
        case .forward: onForward()
        }
    }

    private func requestFrame() {
        let size = bounds.size
        guard hasPage, size.width > 0, size.height > 0 else { return }
        let request = FrameRequest(
            size: size,
            scale: Double(window?.backingScaleFactor ?? 1),
            scroll: scroll,
            zoom: zoom,
            revision: revision,
            search: search,
            revealSearch: !search.query.isEmpty && search != frameData?.request.search
        )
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
                    let frame = try await content.frame(for: request, target: drawable.map(WindowTarget.init))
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
    }

    @objc private func scrollFromControl() {
        let range = scrollRange
        switch scroller.hitPart {
        case .decrementPage: scroll(to: range.offset(for: .pageUp, from: scroll))
        case .incrementPage: scroll(to: range.offset(for: .pageDown, from: scroll))
        default: scroll(to: range.end * scroller.doubleValue)
        }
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
        if focusedTargetID != nil { enqueue(.focus(nil)) }
        focusedTargetID = nil
        focusVisible = false
        revealFocus = false
        focusOverlay.isHidden = true
    }

    private func applyFocus(_ change: FocusChange) {
        focusedTargetID = change.id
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
        focusVisible = true
        revealFocus = true
        updateFocusOverlay(in: frame)
        enqueue(.focus(target.id))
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
            let rect = frame.request.zoom.viewRect(for: cssRect)
            guard rect.intersects(bounds) else { continue }
            path.addRoundedRect(in: rect, cornerWidth: 3, cornerHeight: 3)
        }
        focusOverlay.path = path
        focusOverlay.frame = bounds
        focusOverlay.isHidden = path.isEmpty
    }
}
