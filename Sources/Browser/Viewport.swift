import AppKit
import Layout
import Metal
import Networking
import Rendering
import Web

struct FrameRequest: Sendable, Equatable {
    let size: CGSize
    let scale: Double
    var scroll: Double
    var revision: UInt64 = 0
    var scrollbarStyle: ScrollbarStyle = .overlay
}

struct Frame: Sendable {
    let image: CGImage?
    let links: [LinkRegion]
    let focusTargets: [FocusTarget]
    let activationDocumentID: ObjectIdentifier?
    let height: Double
    let request: FrameRequest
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

    func navigate(to url: URL, action: NavigationAction = .direct) async throws
        -> (url: URL, title: String, diagnostics: String?)
    {
        if action != .userReload, action != .scriptReload, let page,
            page.url.fragment != nil || url.fragment != nil,
            page.url.hasSameDocumentURL(as: url)
        {
            pendingFragment = url.fragment
            page.updateFragment(to: url)
            return (url, page.title, page.diagnosticSummary)
        }
        let source: NavigationSource = switch action {
        case .direct: .direct
        case .scriptReload: .scriptReload
        case .initiatedBy(let document): .initiatedBy(document)
        case .userReload: .userReload(page?.navigationContext ?? .sameSite)
        }
        let loaded = try await Page.load(url, source: source, session: session)
        try Task.checkCancellation()
        page?.close()
        page = loaded
        layout = nil
        pendingFragment = loaded.url.fragment
        return (loaded.url, loaded.title, loaded.diagnosticSummary)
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

    func nextTask(activation: LinkActivation? = nil) async throws -> Page.TaskUpdate? {
        try Task.checkCancellation()
        guard let current = page,
              let update = try await current.runDueTask(session: session, activation: activation),
              page === current else { return nil }
        if update.needsLayout { layout = nil }
        return update
    }

    func frame(for request: FrameRequest, target: WindowTarget?) throws -> Frame? {
        try Task.checkCancellation()
        guard let page else { return nil }
        if let layout {
            layout.resize(to: request.size, scale: request.scale, scrollbarStyle: request.scrollbarStyle)
        } else {
            layout = page.makeLayout(viewport: request.size, scale: request.scale, scrollbarStyle: request.scrollbarStyle)
        }
        guard let layout else { return nil }
        try Task.checkCancellation()
        let range = ScrollRange(viewportHeight: request.size.height, contentHeight: layout.contentHeight)
        let desired = pendingFragment.map { layout.scrollOffset(forFragment: $0) } ?? request.scroll
        let offset = range.clamped(desired)
        pendingFragment = nil
        let result = layout.paint(scroll: offset)
        let image: CGImage?
        if let target {
            let gpu = try renderer ?? MetalRenderer(displaying: target)
            renderer = gpu
            try gpu.render(result.displayList, scale: request.scale, into: target)
            image = nil
        } else {
            image = try SoftwareRenderer.render(result.displayList, scale: request.scale)
        }
        var completed = request
        completed.scroll = offset
        return Frame(
            image: image, links: result.links, focusTargets: result.focusTargets,
            activationDocumentID: page.activationDocumentID,
            height: result.contentHeight,
            request: completed)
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
    let surface = CALayer()
    private let focusOverlay = CAShapeLayer()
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
    private var activations: [(input: LinkActivation, disposition: LinkDisposition?)] = []
    private var revision: UInt64 = 0
    private var pending: FrameRequest?
    private var active: FrameRequest?
    private var scroll = 0.0
    private(set) var focusedTargetID: ObjectIdentifier?
    private var pressedLink: (nodeID: ObjectIdentifier, button: Int)?
    private var hasPage = false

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
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollerStyleChanged(_:)),
            name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    }

    @objc private func scrollerStyleChanged(_ notification: Notification) {
        requestFrame()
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
        clearFocus()
        frameData = nil
    }

    func startPage() {
        reset()
        hasPage = true
        requestFrame()
        resumePageTasks()
    }

    func pausePageTasks() {
        pressedLink = nil
        activations.removeAll()
        wake?.finish()
        wake = nil
        pageTasks?.cancel()
        pageTasks = nil
    }

    func resumePageTasks() {
        guard hasPage, pageTasks == nil else { return }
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
                    let activation = activations.isEmpty ? nil : activations.removeFirst()
                    let update = try await content.nextTask(activation: activation?.input)
                    guard !Task.isCancelled else { return }
                    guard let update else { continue }
                    if update.needsLayout {
                        revision &+= 1
                        requestFrame()
                    }
                    onDocumentUpdate(update)
                    if !Task.isCancelled, update.navigation == nil, let link = update.link {
                        followLink(link.href, target: link.target, disposition: activation?.disposition)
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
        _ signals: inout AsyncStream<Void>.Iterator, wake: AsyncStream<Void>.Continuation
    ) async -> Bool {
        while !Task.isCancelled, activations.isEmpty {
            let (deadline, fetching) = await content.observeTasks(wake)
            if Task.isCancelled || !activations.isEmpty { break }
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
        ScrollRange(viewportHeight: bounds.height, contentHeight: frameData?.height ?? 0)
    }

    func scroll(by delta: Double) {
        scroll(to: scrollRange.clamped(scroll + delta))
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        clearFocus()
        return true
    }

    override func scrollWheel(with event: NSEvent) {
        scroll(by: -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 28))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        clearFocus()
        beginLinkPress(event)
    }

    override func mouseUp(with event: NSEvent) { endLinkPress(event) }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseDown(with: event); return }
        beginLinkPress(event)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseUp(with: event); return }
        endLinkPress(event)
    }

    private func link(at event: NSEvent) -> LinkRegion? {
        let point = convert(event.locationInWindow, from: nil)
        return frameData?.links.last(where: { $0.rect.contains(point) })
    }

    private func beginLinkPress(_ event: NSEvent) {
        pressedLink = link(at: event).map { ($0.nodeID, event.buttonNumber) }
    }

    private func endLinkPress(_ event: NSEvent) {
        defer { pressedLink = nil }
        guard let pressedLink, pressedLink.button == event.buttonNumber,
              let link = link(at: event), link.nodeID == pressedLink.nodeID else { return }
        activate(link.nodeID, href: link.href, target: link.target, event: event)
    }

    private func activate(_ id: ObjectIdentifier, href: String, target: String?, event: NSEvent) {
        let flags = event.modifierFlags
        let middle = event.type == .otherMouseUp
        let disposition: LinkDisposition? = flags.contains(.command) || middle
            ? (flags.contains(.shift) ? .newTab : .backgroundTab) : nil
        guard let documentID = frameData?.activationDocumentID else {
            followLink(href, target: target, disposition: disposition)
            return
        }
        var input = LinkActivation(documentID: documentID, nodeID: id)
        input.mouse.button = middle ? 1 : 0
        input.mouse.detail = event.type == .keyDown ? 0 : event.clickCount
        input.mouse.metaKey = flags.contains(.command)
        input.mouse.shiftKey = flags.contains(.shift)
        input.mouse.ctrlKey = flags.contains(.control)
        input.mouse.altKey = flags.contains(.option)
        activations.append((input, disposition))
        wake?.yield()
        resumePageTasks()
    }

    private func followLink(_ href: String, target: String?, disposition: LinkDisposition?) {
        onLink(href, disposition ?? (target?.lowercased() == "_blank" ? .newTab : .currentTab))
    }

    override func keyDown(with event: NSEvent) {
        guard let command = KeyboardNavigation.command(for: event) else {
            super.keyDown(with: event)
            return
        }
        if event.isARepeat, command == .activate { return }
        switch command {
        case .scroll(let request):
            scroll(to: scrollRange.offset(for: request, from: scroll))
        case .focus(let direction):
            moveFocus(direction)
        case .activate: activateFocus(with: event)
        case .back: onBack()
        case .forward: onForward()
        }
    }

    override func resetCursorRects() {
        for link in frameData?.links ?? [] where link.rect.intersects(bounds) {
            addCursorRect(link.rect.intersection(bounds), cursor: .pointingHand)
        }
    }

    private func requestFrame() {
        let size = bounds.size
        guard hasPage, size.width > 0, size.height > 0 else { return }
        let request = FrameRequest(
            size: size, scale: Double(window?.backingScaleFactor ?? 1), scroll: scroll, revision: revision,
            scrollbarStyle: NSScroller.preferredScrollerStyle == .overlay ? .overlay : .classic)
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
            height: ceil(request.size.height * request.scale))
        guard pixels.width <= 16_384, pixels.height <= 16_384,
            pixels.width * pixels.height <= 67_108_864
        else { return nil }
        if gpu.drawableSize != pixels { gpu.drawableSize = pixels }
        return gpu.nextDrawable()
    }

    private func present(_ frame: Frame, on drawable: (any CAMetalDrawable)?) {
        frameData = frame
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
        window?.invalidateCursorRects(for: self)
    }

    private func scroll(to offset: Double) {
        guard offset != scroll else { return }
        scroll = offset
        requestFrame()
    }

    private func clearFocus() {
        focusedTargetID = nil
        focusOverlay.isHidden = true
    }

    func moveFocus(_ direction: KeyboardNavigation.FocusDirection) {
        guard let frame = frameData,
            let target = KeyboardNavigation.nextTarget(
                after: focusedTargetID, in: frame.focusTargets, direction: direction)
        else {
            clearFocus()
            onFocusExit()
            return
        }
        focusedTargetID = target.id
        let delta = KeyboardNavigation.revealOffset(for: target, in: bounds)
        updateFocusOverlay(in: frame)
        // Rectangles belong to the presented frame. A pending scroll may already
        // be newer when the user traverses several links before the next paint.
        scroll(to: scrollRange.clamped(frame.request.scroll + delta))
    }

    private func activateFocus(with event: NSEvent) {
        guard let id = focusedTargetID,
            let target = frameData?.focusTargets.first(where: { $0.id == id }),
            let href = target.href
        else { return }
        activate(id, href: href, target: target.target, event: event)
    }

    private func updateFocusOverlay(in frame: Frame) {
        guard let id = focusedTargetID,
            let target = frame.focusTargets.first(where: { $0.id == id })
        else {
            clearFocus()
            return
        }
        let path = CGMutablePath()
        for rect in target.rects {
            guard rect.intersects(bounds) else { continue }
            path.addRoundedRect(in: rect, cornerWidth: 3, cornerHeight: 3)
        }
        focusOverlay.path = path
        focusOverlay.frame = bounds
        focusOverlay.isHidden = path.isEmpty
    }
}
