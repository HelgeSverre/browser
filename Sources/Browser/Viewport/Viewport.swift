import AppKit
import DOM
import Graphics
import Interface
import Layout
import Metal
import Networking
import Rendering
import Synchronization
import UniformTypeIdentifiers
import Web

/// Keep the last rendered bitmap at its natural point size until reflow finishes.
/// One document update runs at a time. During reflow the compositor can
/// continue to scroll the last committed frame at its natural scale.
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
        case currentTab, newTab, backgroundTab, auxiliaryTab
    }

    /// Receives the destination, its placement and the document containing the link.
    var onLink: (URL, LinkDisposition, URL?) -> Void = { _, _, _ in }
    /// Where a file linked from a frame is saved, read when the link is followed.
    var downloadFolder: () -> URL? = { nil }
    var onDownload: (Page.FrameDownload) -> Void = { $0.transfer.cancel() }
    var onDocumentUpdate: (Page.TaskUpdate) -> Void = { _ in }
    /// What the commands of a media element's context menu use outside the document.
    var mediaMenuHooks = MediaMenu.Hooks()
    /// The menu last opened for a media element. It is the target of the menu's items.
    private(set) var mediaMenu: MediaMenu?
    /// Where the last press that asks for a context menu landed.
    private var contextMenuPoint: CGPoint?
    /// Makes what shows a picture-in-picture video, with what to do when the user acts on it.
    var makePictureInPicture: (PictureInPictureActions) -> any PictureInPicturePresenting = {
        PictureInPicturePanel(actions: $0)
    }
    /// The video shown apart from the page, and what shows it.
    private(set) var pictureInPicture:
        (source: PictureInPictureSource, presenter: any PictureInPicturePresenting)?
    var onFullscreenChange: (Bool) -> Void = { _ in }
    var changingFullscreen = false {
        didSet {
            if oldValue && !changingFullscreen { requestFrame() }
        }
    }
    var onBack: () -> Void = {}
    var onForward: () -> Void = {}
    var onFocusExit: () -> Void = {}
    var onError: (Error) -> Void = { _ in }
    /// The link under the pointer changed, or the pointer moved over it. Nil when it is over none.
    var onLinkHover: (LinkHover?) -> Void = { _ in }
    private final class PasteboardSuppression: Sendable {
        private let state = Mutex(false)
        var isSuppressed: Bool {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    private let usesSystemClipboard: Bool
    private let suppressSystemPasteboard = PasteboardSuppression()
    var writeSelectionToPasteboard: ((String) -> Void)? {
        didSet { suppressSystemPasteboard.isSuppressed = writeSelectionToPasteboard != nil }
    }
    var readTextFromPasteboard: (() -> String?)?

    static func systemClipboard(isSuppressed: @escaping @Sendable () -> Bool = { false }) -> ClipboardBackend
    {
        let customPrefix = "org.w3.web-custom-format."
        let svgType = NSPasteboard.PasteboardType("public.svg-image")
        let presentationStyleType = NSPasteboard.PasteboardType("org.w3.web-clipboard-presentation-style")
        return ClipboardBackend(
            read: {
                let pasteboard = NSPasteboard.general
                guard let pbItems = pasteboard.pasteboardItems, !pbItems.isEmpty else { return [] }
                var records: [ClipboardRecord] = []
                for item in pbItems {
                    var reps: [ClipboardRepresentation] = []
                    if let text = item.string(forType: .string) {
                        reps.append(ClipboardRepresentation(type: "text/plain", data: Data(text.utf8)))
                    }
                    if let html = item.data(forType: .html) {
                        reps.append(ClipboardRepresentation(type: "text/html", data: html))
                    }
                    if let png = item.data(forType: .png) {
                        reps.append(ClipboardRepresentation(type: "image/png", data: png))
                    }
                    if let svg = item.data(forType: svgType) {
                        reps.append(ClipboardRepresentation(type: "image/svg+xml", data: svg))
                    }
                    for type in item.types where type.rawValue.hasPrefix(customPrefix) {
                        if let data = item.data(forType: type) {
                            let mime = "web " + String(type.rawValue.dropFirst(customPrefix.count))
                            reps.append(ClipboardRepresentation(type: mime, data: data))
                        }
                    }
                    if !reps.isEmpty {
                        let style = item.string(forType: presentationStyleType) ?? "unspecified"
                        let validStyle =
                            style == "inline" || style == "attachment" ? style : "unspecified"
                        records.append(ClipboardRecord(representations: reps, presentationStyle: validStyle))
                    }
                }
                return records
            },
            write: { records in
                if isSuppressed() { return }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                guard !records.isEmpty else { return }
                var items: [NSPasteboardItem] = []
                for record in records {
                    let item = NSPasteboardItem()
                    var wrote = false
                    for rep in record.representations {
                        switch rep.type {
                        case "text/plain":
                            if item.setString(String(decoding: rep.data, as: UTF8.self), forType: .string) {
                                wrote = true
                            }
                        case "text/html":
                            if item.setData(rep.data, forType: .html) { wrote = true }
                        case "image/png":
                            if item.setData(rep.data, forType: .png) { wrote = true }
                        case "image/svg+xml":
                            if item.setData(rep.data, forType: svgType) { wrote = true }
                        default:
                            if rep.type.hasPrefix("web ") {
                                let pbType = NSPasteboard.PasteboardType(
                                    customPrefix + String(rep.type.dropFirst(4))
                                )
                                if item.setData(rep.data, forType: pbType) { wrote = true }
                            }
                        }
                    }
                    if wrote {
                        if record.presentationStyle != "unspecified" {
                            item.setString(record.presentationStyle, forType: presentationStyleType)
                        }
                        items.append(item)
                    }
                }
                if !items.isEmpty { pasteboard.writeObjects(items) }
            },
            changeCount: { NSPasteboard.general.changeCount }
        )
    }
    private let accessibleLists = AccessibleListBoxes()
    private(set) var frameData: Frame? {
        didSet { accessibleLists.update(frameData, in: self) }
    }

    override func accessibilityChildren() -> [Any]? {
        (super.accessibilityChildren() ?? []) + accessibleLists.children
    }
    private(set) var drawing: Task<Void, Never>?
    private(set) var pageTasks: Task<Void, Never>?
    private var wake: AsyncStream<Void>.Continuation?
    private var inputPaused = false
    /// Counts the times the document's tasks were held, so that work begun before one can tell.
    private var pauses = 0
    private var recheckTasks = false
    private var inputs: [ViewportInput] = []
    private var defaultIndex: Int?
    private(set) var pendingText: PendingTextInput?
    private var activeMenu: SelectMenu?
    var showSelectMenu: (SelectMenu, CGRect, NSView) -> Void = { $0.show(at: $1, in: $2) }
    private var revision: UInt64 = 0
    private var pending: FrameRequest?
    private var active: FrameRequest?
    private var scrollUpdate: ScrollUpdate?
    private var scrolling: Task<Void, Never>?
    private var preparingScroll: Task<Void, Never>?
    private(set) var hasLoadingPreview = false
    private var loadingPreviewID: UUID?
    private var animation: (state: WindowAnimation, request: FrameRequest)?
    private var animationLink: CADisplayLink?
    private var animationWake: Task<Void, Never>?
    private var animating: Task<Void, Never>?
    private var selectionPalette: SelectionPalette?
    private var scroll = 0.0
    private var scrollSnap: Task<Void, Never>?
    private var scrollGeneration: UInt64 = 0

    /// A retained scroll has newer user input than a sampled visual animation.
    /// Wait for cancellation so both paths never encode into a drawable together.
    static func preemptAnimation(_ task: Task<Void, Never>?) async {
        task?.cancel()
        await task?.value
    }

    private(set) var focusedTargetID: ObjectIdentifier? {
        willSet {
            guard newValue != focusedTargetID else { return }
            if hasMarkedText() { inputContext?.discardMarkedText() }
            pendingText = nil
        }
    }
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
    private var pressedRange = false
    private var resizeDrag: ResizeDrag?
    private var retargetedPointer = false
    private var hasPage = false
    var search = PageSearch(query: "") {
        didSet { if search != oldValue { requestFrame() } }
    }
    var onSearchResults: ((PageSearch.Results) -> Void)?

    init(
        frame: NSRect = .zero,
        session: BrowserSession = BrowserSession(),
        clipboard: ClipboardBackend? = nil
    ) {
        usesSystemClipboard = clipboard == nil
        let suppression = suppressSystemPasteboard
        content = Content(
            session: session,
            networkLog: networkLog,
            clipboard: clipboard ?? Viewport.systemClipboard(isSuppressed: { suppression.isSuppressed })
        )
        super.init(frame: frame)
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(preferencesChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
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
        registerForDraggedTypes([.fileURL])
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
        scrollUpdate = nil
        scrolling?.cancel()
        scrolling = nil
        pending = nil
        scroll = 0
        scrollGeneration &+= 1
        cancelViewportSnap()
        preparingScroll?.cancel()
        preparingScroll = nil
        frameData = nil
        loadingPreviewID = nil
        hasLoadingPreview = false
        animation = nil
        updateAnimationLink()
        scroller.synchronize(in: bounds, range: scrollRange, offset: 0)
        clearFocus()
        hoveredTargetID = nil
        linkHover = nil
        pressedDocumentID = nil
        pressedViewportOrigin = .zero
        resizeDrag = nil
        if pointer != nil, window?.isKeyWindow == true { NSCursor.arrow.set() }
        pointer = nil
        retargetedPointer = false
        // The document that owned the picture is gone.
        closePictureInPicture(tellingDocument: false)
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
        if hasMarkedText() { inputContext?.discardMarkedText() }
        inputPaused = true
        pendingText = nil
        activeMenu?.menu.cancelTracking()
        pauses += 1
        inputs.removeAll()
        wake?.finish()
        wake = nil
        pageTasks?.cancel()
        pageTasks = nil
    }

    func setDocumentHidden(_ hidden: Bool) {
        guard content.visibility.hidden != hidden else { return }
        content.visibility.hidden = hidden
        enqueue(ViewportInput(action: .visibility(hidden: hidden)))
    }

    /// The eligible painted video with the most visible area. Input regions are already clipped to
    /// the viewport, and preserve the video's own region below author controls painted over it.
    var fullscreenVideoRegion: DocumentHitRegion? {
        guard hasPage, !inputPaused, let frame = frameData, !frame.isFullscreen else { return nil }
        return frame.inputRegions.lazy
            .filter { $0.isVideo && $0.nodeID != nil && !$0.rect.isEmpty }
            .max { lhs, rhs in lhs.rect.width * lhs.rect.height < rhs.rect.width * rhs.rect.height }
    }

    var canEnterFullscreenVideo: Bool { fullscreenVideoRegion != nil }

    /// Enqueue the exact document and node from the last visible frame. The document validates both
    /// opaque identities when it handles the action, so a navigation or layout replacement cannot
    /// make a stale native menu request affect another element.
    @discardableResult
    func enterFullscreenVideo() -> Bool {
        guard let region = fullscreenVideoRegion, let nodeID = region.nodeID else { return false }
        enqueue(.fullscreenVideo(nodeID), documentID: region.documentID)
        return true
    }

    /// Leave document fullscreen after the system exits native fullscreen or
    /// the shell's visible exit control is pressed. The synthetic Escape is
    /// consumed before page key listeners run.
    func exitFullscreenFromShell() {
        guard hasPage, !inputPaused else { return }
        let pauses = pauses
        Task { [weak self, content] in
            do {
                guard let self,
                    let update = try await content.exitFullscreenFromShell(),
                    !Task.isCancelled, pauses == self.pauses
                else { return }
                apply(update)
                wake?.yield()
                resumePageTasks()
            } catch {
                if !Task.isCancelled { self?.onError(error) }
            }
        }
    }

    /// Host callbacks and frame presentation can queue work even after the page went idle.
    func documentTasksChanged() {
        guard !inputPaused else { return }
        recheckTasks = true
        wake?.yield()
        resumePageTasks()
    }

    func resumePageTasks() {
        guard hasPage, pageTasks == nil else { return }
        // Navigation pauses the input queue. Reconcile the committed realm
        // with any tab or window change that happened while loading.
        if inputPaused {
            inputs.append(ViewportInput(action: .visibility(hidden: content.visibility.hidden)))
        }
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
                    var input: DocumentInput?
                    let selection: ViewportSelection.Pointer?
                    var visibilityChange: Bool?
                    switch event?.action {
                    case .visibility(let hidden):
                        visibilityChange = hidden
                        (input, selection) = (nil, nil)
                    case .key(let key):
                        // A preceding Tab or pointer event can move focus while this key waits.
                        guard let frame = frameData else { continue }
                        var request = DocumentInput(
                            documentID: focusedDocumentID ?? frame.documentID,
                            action: .key(key.keyDetails, down: key.type == .keyDown)
                        )
                        if shouldInterpret(key) { request.nativeTextTarget = focusedTargetID }
                        input = request
                        selection = nil
                    case .selection(let command, let documentID):
                        guard frameData?.documentID == documentID else { continue }
                        // Resolve the owner after any preceding pointer or Tab action.
                        if let target = selectionTarget(for: command) {
                            let edit: DocumentInput.EditingCommand =
                                command == .selectAll ? .selectAll : .clipboard(.copy)
                            input = DocumentInput(
                                documentID: focusedDocumentID ?? documentID,
                                action: .edit(edit, target: target)
                            )
                            selection = nil
                        } else if command == .copy {
                            if selectionDocumentID == documentID {
                                let fallbackText = await content.selectedText(in: documentID) ?? ""
                                input = DocumentInput(
                                    documentID: documentID,
                                    action: .copySelection(fallbackText: fallbackText)
                                )
                                selection = nil
                            } else {
                                continue
                            }
                        } else {
                            if selectionDocumentID == documentID {
                                await performSelectionCommand(command, in: documentID)
                            }
                            continue
                        }
                    case .document(let documentInput, let pointerSelection):
                        (input, selection) = (documentInput, pointerSelection)
                    case .resize(let nodeID, let documentID, let width, let height):
                        if await content.applyResize(
                            nodeID: nodeID,
                            documentID: documentID,
                            width: width,
                            height: height
                        ) {
                            revision &+= 1
                            requestFrame()
                        }
                        continue
                    case nil:
                        (input, selection) = (nil, nil)
                    }
                    input?.downloadFolder = downloadFolder()
                    let update = try await content.nextTask(
                        input: input,
                        selection: selection,
                        visibilityChange: visibilityChange
                    )
                    // The transfer has started, so hand it over even if a new load just paused these tasks.
                    if let download = update?.download { onDownload(download) }
                    guard !Task.isCancelled else { return }
                    guard let update else { continue }
                    if let text = update.clipboardText, let writeSelectionToPasteboard {
                        writeSelectionToPasteboard(text)
                    }
                    apply(update, documentID: input?.documentID)
                    if let target = update.contextMenu { openContextMenu(for: target) }
                    if update.historyDelta < 0 { onBack() } else if update.historyDelta > 0 { onForward() }
                    if case .media(.captureFrame, _) = input?.action {
                        mediaMenu?.finishFrame(update.mediaFrame)
                    }
                    guard !Task.isCancelled, update.navigation == nil else { continue }
                    if let token = event?.textUpdate, token == pendingText?.id {
                        await drawing?.value
                        guard !Task.isCancelled else { return }
                        if token == pendingText?.id {
                            let wasMarked = hasMarkedText()
                            pendingText = nil
                            if wasMarked && !hasMarkedText() { inputContext?.discardMarkedText() }
                            inputContext?.invalidateCharacterCoordinates()
                        }
                    }
                    if let picker = update.selectPicker, let input {
                        await drawing?.value
                        guard !Task.isCancelled else { return }
                        present(picker, for: input)
                    } else if let link = update.link {
                        followLink(link, disposition: event?.disposition)
                    } else if case .key(let key) = event?.action, key.type == .keyDown,
                        !update.canceled, !update.handledKeyboardActivation
                    {
                        if update.needsLayout { await drawing?.value }
                        guard !Task.isCancelled else { return }
                        defaultIndex = 0
                        if let target = input?.nativeTextTarget {
                            if focusedTargetID == target, acceptsNativeInput { interpretKeyEvents([key]) }
                        } else {
                            performKeyDefault(key)
                        }
                        defaultIndex = nil
                    }
                }
            } catch {
                if !Task.isCancelled { self?.onError(error) }
            }
        }
    }

    private func present(_ picker: SelectPicker, for input: DocumentInput) {
        let documentID = input.documentID
        var choice: Int?
        if window?.firstResponder === self, focusedTargetID == picker.selectID,
            let rect = frameData?.pickerBounds(for: picker.selectID, in: documentID)
        {
            let menu = SelectMenu(picker)
            activeMenu = menu
            showSelectMenu(menu, rect, self)
            activeMenu = nil
            guard !Task.isCancelled else { return }
            choice = menu.choice
        }

        // Tracking can consume mouse-up. Restore the release only when the
        // viewport has not already received and queued it.
        if case .pointer(.down, let target, let focus, var mouse) = input.action,
            pressedDocumentID == documentID
        {
            pressedDocumentID = nil
            pressedViewportOrigin = .zero
            mouse.buttons = 0
            enqueue(
                .pointer(choice == nil ? .cancel : .up, target: target, focus: focus, mouse: mouse),
                documentID: documentID,
                selection: .cancel
            )
        }
        defaultIndex = 0
        enqueue(.select(picker.id, index: choice), documentID: documentID)
        defaultIndex = nil
    }

    /// Show what a task of the document changed, and tell the tab.
    private func apply(_ update: Page.TaskUpdate, documentID: ObjectIdentifier? = nil) {
        frameData?.hasWheelListeners = update.hasWheelListeners
        frameData?.hasNonPassiveWheelListeners = update.hasNonPassiveWheelListeners
        if let change = update.focus, !inputs.contains(where: \.changesFocus) {
            applyFocus(change, documentID: documentID)
            if !update.needsLayout, let frame = frameData { updateFocusOverlay(in: frame) }
        }
        if update.needsLayout {
            revision &+= 1
            requestFrame()
        }
        if let change = update.pictureInPicture { apply(change) }
        onDocumentUpdate(update)
    }

    /// Shows the picture-in-picture element a document reported, or closes the picture of one that
    /// has none any more. One picture shows at a time.
    func apply(_ change: PictureInPictureChange) {
        switch change {
        case .entered(let source):
            if let shown = pictureInPicture {
                if shown.source.documentID == source.documentID, shown.source.nodeID == source.nodeID {
                    // The same element with a new source of pictures.
                    shown.presenter.show(source)
                    pictureInPicture = (source, shown.presenter)
                    return
                }
                closePictureInPicture(tellingDocument: shown.source.documentID != source.documentID)
            }
            let presenter = makePictureInPicture(
                PictureInPictureActions(
                    closed: { [weak self] in self?.closePictureInPicture(tellingDocument: true) },
                    togglePlayback: { [weak self] in self?.sendToPictureInPicture(.togglePlayback) },
                    resized: { [weak self] size in
                        self?.sendToPictureInPicture(
                            .resizePictureInPicture(width: size.width, height: size.height)
                        )
                    }
                )
            )
            pictureInPicture = (source, presenter)
            presenter.show(source)
        case .left(let documentID):
            guard pictureInPicture?.source.documentID == documentID else { return }
            closePictureInPicture(tellingDocument: false)
        }
    }

    /// Sends a command from the picture to the element it shows, as the element's menu does.
    private func sendToPictureInPicture(_ command: MediaCommand) {
        guard let source = pictureInPicture?.source else { return }
        enqueue(.media(command, target: source.nodeID), documentID: source.documentID)
    }

    /// Closes the picture. The document is told when it does not know: the user closed the picture,
    /// or another document's video took its place.
    private func closePictureInPicture(tellingDocument: Bool) {
        guard let shown = pictureInPicture else { return }
        pictureInPicture = nil
        shown.presenter.close()
        if tellingDocument {
            enqueue(
                .media(.setPictureInPicture(false), target: shown.source.nodeID),
                documentID: shown.source.documentID
            )
        }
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
            // New work can arrive while the actor returns an idle snapshot.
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

    private var screenAnimationFrameInterval: Duration? {
        guard !isHiddenOrHasHiddenAncestor,
            let interval = window?.screen?.minimumRefreshInterval,
            interval.isFinite, interval > 0
        else { return nil }
        return .seconds(interval)
    }

    /// A display move or mode change updates the visible document cadence.
    /// Headless and detached documents retain the Web fallback.
    private func updateDocumentAnimationFrameInterval() {
        let interval = screenAnimationFrameInterval
        Task { [weak self, content] in
            await content.setAnimationFrameInterval(interval)
            self?.wake?.yield()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        requestFrame()
    }

    override func layout() {
        super.layout()
        requestFrame()
    }

    private var screenMetrics: ScreenMetrics?
    var initialScreenMetrics: ScreenMetrics? { screenMetrics ?? NSScreen.main?.webMetrics }
    var initialWindowMetrics: WindowMetrics { currentWindowMetrics }
    private var webExposedScreenArea: CGRect?

    private var cachedPreferences: ClientHintPreferences?
    var clientHintPreferences: ClientHintPreferences {
        if let cachedPreferences { return cachedPreferences }
        let workspace = NSWorkspace.shared
        let snapshot = ClientHintPreferences(
            dark: Scheme(effectiveAppearance) == .dark,
            reducedMotion: workspace.accessibilityDisplayShouldReduceMotion,
            reducedTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            increasedContrast: workspace.accessibilityDisplayShouldIncreaseContrast
        )
        cachedPreferences = snapshot
        return snapshot
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        content.visibility.focused = window?.isKeyWindow == true && !isHidden
        updateAnimationLink()
        let center = NotificationCenter.default
        let changed = NSWindow.didChangeScreenNotification
        let configured = NSApplication.didChangeScreenParametersNotification
        let moved = NSWindow.didMoveNotification
        let resized = NSWindow.didResizeNotification
        center.removeObserver(self, name: changed, object: nil)
        center.removeObserver(self, name: configured, object: nil)
        center.removeObserver(self, name: moved, object: nil)
        center.removeObserver(self, name: resized, object: nil)
        guard let window else {
            screenMetrics = nil
            webExposedScreenArea = nil
            updateDocumentAnimationFrameInterval()
            return
        }
        center.addObserver(self, selector: #selector(displayChanged), name: changed, object: window)
        center.addObserver(self, selector: #selector(displayChanged), name: configured, object: nil)
        center.addObserver(self, selector: #selector(windowGeometryChanged), name: moved, object: window)
        center.addObserver(self, selector: #selector(windowGeometryChanged), name: resized, object: window)
        displayChanged()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateAnimationLink()
        updateDocumentAnimationFrameInterval()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateAnimationLink()
        updateDocumentAnimationFrameInterval()
    }

    @objc private func displayChanged() {
        screenMetrics = window?.screen?.webMetrics
        updateDocumentAnimationFrameInterval()
        updateWebExposedScreenArea()
        requestFrame()
    }

    @objc private func windowGeometryChanged() {
        requestFrame()
    }

    private func updateWebExposedScreenArea() {
        webExposedScreenArea = NSScreen.webExposedArea
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestFrame()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        selectionPalette = nil
        preferencesChanged()
    }

    @objc private func preferencesChanged() {
        cachedPreferences = nil
        requestFrame()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        requestFrame()
    }

    private var scrollRange: ScrollRange {
        ScrollRange(
            viewportHeight: frameData?.emulatedViewportHeight ?? cssSize.height,
            contentHeight: frameData?.height ?? 0
        )
    }

    var currentScrollOffset: Double { scroll }

    private func cancelViewportSnap() {
        scrollSnap?.cancel()
        scrollSnap = nil
    }

    private func settleViewportSnap(for documentID: ObjectIdentifier, from previous: Double) {
        guard frameData?.hasViewportScrollSnap == true else { return }
        cancelViewportSnap()
        let proposed = scroll
        let size = cssSize
        let generation = scrollGeneration
        scrollSnap = Task { [weak self, content] in
            let snapped = await content.snappedViewportScroll(
                from: previous,
                proposed: proposed,
                viewportSize: size
            )
            guard !Task.isCancelled, let self, scrollGeneration == generation else { return }
            scrollSnap = nil
            guard frameData?.documentID == documentID,
                abs(snapped - proposed) > 0.5,
                abs(snapped - self.scroll) > 0.5
            else { return }
            scroll(to: snapped)
        }
    }

    func scroll(by delta: Double) {
        scroll(to: scroll + delta)
    }

    func refreshAfterAutomationMutation(scrollOffset: Double? = nil) {
        if let scrollOffset {
            let clamped = scrollRange.clamped(scrollOffset)
            if clamped != scroll {
                scroll = clamped
                scrollGeneration &+= 1
                cancelViewportSnap()
            }
        }
        revision &+= 1
        requestFrame()
        if !inputPaused {
            wake?.yield()
            resumePageTasks()
        }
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
        finishNativeInput()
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
        scroll(at: point, by: delta, event: event)
    }

    func scroll(at point: CGPoint, by viewDelta: CGVector, event: NSEvent? = nil) {
        let scale = frameData?.request.zoom ?? zoom
        let delta = scale.cssDelta(for: viewDelta)
        guard let frame = frameData else {
            scroll(by: delta.dy)
            return
        }
        if let event, event.phase == .began || event.momentumPhase == .began {
            cancelViewportSnap()
        }
        let hit = frame.hit(at: point)
        let gestureEnded =
            event.map {
                $0.phase == .ended || $0.momentumPhase == .ended
                    || ($0.phase == [] && $0.momentumPhase == [] && !$0.hasPreciseScrollingDeltas)
            } ?? false
        if let event, hasPage {
            let scrollHit =
                hit.flatMap { $0.documentID != frame.documentID || $0.hasWheelTarget ? $0 : nil }
            if !frame.hasNonPassiveWheelListeners && scrollHit == nil {
                let previous = scroll
                scroll(by: delta.dy)
                if gestureEnded { settleViewportSnap(for: frame.documentID, from: previous) }
                if frame.hasWheelListeners {
                    let cssPoint = scale.cssPoint(for: point)
                    var mouse = mouseDetails(of: event, at: cssPoint)
                    if let hit { mouse = hit.mouse(mouse) }
                    let wheel = WheelEventDetails(deltaX: delta.dx, deltaY: delta.dy)
                    enqueue(
                        .wheel(target: hit?.nodeID, mouse: mouse, wheel: wheel),
                        documentID: frame.documentID
                    )
                }
                return
            }
            let cssPoint = scale.cssPoint(for: point)
            var mouse = mouseDetails(of: event, at: cssPoint)
            if let hit { mouse = hit.mouse(mouse) }
            let wheel = WheelEventDetails(deltaX: delta.dx, deltaY: delta.dy)
            let targetDoc = hit?.documentID ?? frame.documentID
            let input = DocumentInput(
                documentID: targetDoc,
                action: .wheel(target: hit?.nodeID, mouse: mouse, wheel: wheel)
            )
            let documentID = frame.documentID
            Task { [weak self, content] in
                guard let outcome = try? await content.wheel(input, at: scrollHit, by: delta),
                    let self, frameData?.documentID == documentID
                else { return }
                let canceled = outcome.update?.canceled == true
                let containerMoved = !canceled && outcome.remaining != delta
                if let update = outcome.update {
                    apply(update, documentID: targetDoc)
                }
                if containerMoved { revision &+= 1 }
                let previous = scroll
                if !canceled {
                    scroll(by: outcome.remaining.dy)
                    if gestureEnded {
                        settleViewportSnap(for: documentID, from: previous)
                    }
                }
                if containerMoved, scroll == previous { requestFrame() }
            }
            return
        }
        guard let hit, hit.documentID != frame.documentID || hit.hasWheelTarget else {
            let previous = scroll
            scroll(by: delta.dy)
            if gestureEnded { settleViewportSnap(for: frame.documentID, from: previous) }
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
            if gestureEnded {
                settleViewportSnap(for: documentID, from: previous)
            }
            if changed, scroll == previous { requestFrame() }
        }
    }

    private func enqueue(
        _ action: DocumentInput.Action,
        documentID: ObjectIdentifier? = nil,
        disposition: LinkDisposition? = nil,
        selection: ViewportSelection.Pointer? = nil
    ) {
        guard let frame = frameData else { return }
        var input = DocumentInput(documentID: documentID ?? frame.documentID, action: action)
        if case .pointer = action, input.documentID == frame.documentID {
            input.presentedScroll = frame.request.scroll
        } else if case .externalDrag = action, input.documentID == frame.documentID {
            input.presentedScroll = frame.request.scroll
        }
        enqueue(ViewportInput(action: .document(input, selection), disposition: disposition))
    }

    private func enqueue(_ event: ViewportInput) {
        guard hasPage, !inputPaused else { return }
        if let index = defaultIndex {
            // Preserve callback order if interpreting a key produces multiple
            // edits. All belong before the next queued key or pointer release.
            inputs.insert(event, at: index)
            defaultIndex = index + 1
        } else if event.isMove, inputs.last?.isMove == true {
            inputs[inputs.count - 1] = event.replacing(inputs[inputs.count - 1])
        } else if event.isResize, let last = inputs.last, event.canReplaceResize(last) {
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

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = dragFileURLs(from: sender)
        guard !urls.isEmpty else { return [] }
        let items = urls.map { url in
            let type =
                UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return DataTransfer.FileItem(name: url.lastPathComponent, type: type, data: Data())
        }
        return enqueueExternalDrag(.enter, info: sender, files: items) ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !dragFileURLs(from: sender).isEmpty else { return [] }
        return enqueueExternalDrag(.over, info: sender, files: []) ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        guard frameData != nil else { return }
        enqueue(.externalDrag(.leave, target: nil, mouse: MouseEventDetails(), files: []))
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = dragFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        let files: [DataTransfer.FileItem] = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                values.isRegularFile == true,
                let data = try? Data(contentsOf: url)
            else { return nil }
            let type =
                UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return DataTransfer.FileItem(name: url.lastPathComponent, type: type, data: data)
        }
        guard !files.isEmpty else { return false }
        return enqueueExternalDrag(.drop, info: sender, files: files)
    }

    private func dragFileURLs(from info: any NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
    }

    private func enqueueExternalDrag(
        _ phase: DocumentInput.DragPhase,
        info: any NSDraggingInfo,
        files: [DataTransfer.FileItem]
    ) -> Bool {
        guard let frame = frameData else { return false }
        let point = convert(info.draggingLocation, from: nil)
        let hit = pointerHit(at: point, in: frame)
        let cssPoint = frame.request.zoom.cssPoint(for: point)
        var mouse = MouseEventDetails()
        mouse.clientX = cssPoint.x
        mouse.clientY = cssPoint.y
        let routedMouse = hit.map { $0.mouse(mouse) } ?? mouse
        enqueue(
            .externalDrag(phase, target: hit?.nodeID, mouse: routedMouse, files: files),
            documentID: hit?.documentID ?? frame.documentID
        )
        return true
    }

    func windowDidResignKey() {
        content.visibility.focused = false
        finishNativeInput()
        activeMenu?.menu.cancelTracking()
        focusOverlay.isHidden = true
        scroller.trackEdge(at: nil)
        var mouse = pointer ?? MouseEventDetails()
        mouse.buttons = 0
        mouse.time = nil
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
        resizeDrag = nil
    }

    func windowDidBecomeKey() {
        content.visibility.focused = true
        content.clipboard.pollExternalChanges()
        if hasPage && !inputPaused {
            wake?.yield()
            resumePageTasks()
        }
        guard let window, let frame = frameData else { return }
        updateFocusOverlay(in: frame)
        let location = window.mouseLocationOutsideOfEventStream
        let point = convert(location, from: nil)
        guard bounds.contains(point) else { return }
        var mouse = MouseEventDetails()
        mouse.clientX = point.x
        mouse.clientY = point.y
        setScreenPosition(of: &mouse, from: location)
        pointer = mouse
        updatePointer(in: frame, previous: nil)
    }

    override func mouseExited(with event: NSEvent) {
        scroller.trackEdge(at: nil)
        NSCursor.arrow.set()
        let mouse = mouseDetails(of: event, at: convert(event.locationInWindow, from: nil))
        pointer = nil
        hoveredTargetID = nil
        linkHover = nil
        enqueue(.pointer(.boundary, target: nil, focus: nil, mouse: mouse))
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let drag = resizeDrag {
            NSCursor.forCSS(drag.handle.cursor).set()
            return
        }
        let inside = bounds.contains(point)
        let overScroller = scroller.trackEdge(at: inside ? point : nil)
        let hit = inside && !overScroller ? frameData?.hit(at: point) : nil
        NSCursor.forCSS(cursor(at: point, in: frameData, hit: hit, overScroller: !inside || overScroller))
            .set()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.isControlClick { contextMenuPoint = convert(event.locationInWindow, from: nil) }
        track(event, phase: .down)
    }

    override func mouseUp(with event: NSEvent) { track(event, phase: .up) }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        contextMenuPoint = convert(event.locationInWindow, from: nil)
        track(event, phase: .down)
    }

    /// Opens the menu for what the page reported under a press, once the page has let it open.
    /// Targets without commands of their own open none.
    private func openContextMenu(for target: ContextMenuTarget) {
        guard let point = contextMenuPoint else { return }
        contextMenuPoint = nil
        openContextMenu(for: target, at: point)
    }

    /// Opens the menu for a press a remote control client sent to the page, at a point in CSS
    /// pixels of the viewport.
    func openContextMenu(for target: ContextMenuTarget, atPagePoint point: CGPoint) {
        guard let frame = frameData else { return }
        let scale = bounds.width / max(1, frame.request.zoom.cssSize(for: bounds.size).width)
        openContextMenu(for: target, at: CGPoint(x: point.x * scale, y: point.y * scale))
    }

    private func openContextMenu(for target: ContextMenuTarget, at point: CGPoint) {
        let documentID = target.documentID
        switch target.kind {
        case .media(let media):
            let menu = MediaMenu(media, hooks: mediaMenuHooks) { [weak self] command in
                guard let self else { return }
                switch command {
                case .media(let command):
                    enqueue(.media(command, target: target.nodeID), documentID: documentID)
                case .fullscreen:
                    enqueue(.fullscreenVideo(target.nodeID), documentID: documentID)
                case .open(let url):
                    onLink(url, .newTab, nil)
                }
            }
            menu.window = window
            mediaMenu = menu
            KitMenu.popUp(menu.menu(), named: menu.name, at: point, in: self)
        }
    }

    override func rightMouseDragged(with event: NSEvent) { track(event, phase: .move) }
    override func rightMouseUp(with event: NSEvent) { track(event, phase: .up) }

    override func otherMouseDown(with event: NSEvent) {
        guard handlesOtherButton(event) else {
            super.otherMouseDown(with: event)
            return
        }
        track(event, phase: .down)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard handlesOtherButton(event) else {
            super.otherMouseUp(with: event)
            return
        }
        track(event, phase: .up)
    }

    /// The middle button and the two side buttons go to the page. Without a page that takes input,
    /// a side button is left for the window to act on.
    private func handlesOtherButton(_ event: NSEvent) -> Bool {
        event.buttonNumber == 2 || (3...4).contains(event.buttonNumber) && frameData != nil && !inputPaused
    }

    private func mouseDetails(of event: NSEvent, at point: CGPoint) -> MouseEventDetails {
        var mouse = event.mouseDetails(at: point)
        setScreenPosition(of: &mouse, from: event.locationInWindow)
        return mouse
    }

    /// CSSOM View. `screenX` and `screenY` count from the origin that `window.screenX` uses.
    private func setScreenPosition(of mouse: inout MouseEventDetails, from windowPoint: CGPoint) {
        guard let window, let area = webExposedScreenArea, !area.isNull else { return }
        let point = window.convertPoint(toScreen: windowPoint)
        mouse.screenX = point.x - area.minX
        mouse.screenY = area.maxY - point.y
    }

    private func track(_ event: NSEvent, phase: DocumentInput.PointerPhase) {
        let point = convert(event.locationInWindow, from: nil)
        let rawMouse = mouseDetails(of: event, at: point)
        pointer = bounds.contains(point) ? rawMouse : nil
        retargetedPointer = false
        if let drag = resizeDrag {
            guard let frame = frameData else {
                if phase == .up || phase == .cancel || (phase == .move && event.type == .mouseMoved) {
                    resizeDrag = nil
                }
                return
            }
            if phase == .move, event.type == .leftMouseDragged {
                let cssPoint = frame.request.zoom.cssPoint(for: point)
                let delta = CGSize(
                    width: cssPoint.x - drag.startPointer.x,
                    height: cssPoint.y - drag.startPointer.y
                )
                let nextBorder = drag.handle.resizedBorderSize(from: drag.handle.borderSize, delta: delta)
                let size = drag.handle.inlineStyleSize(for: nextBorder)
                NSCursor.forCSS(drag.handle.cursor).set()
                enqueue(
                    ViewportInput(
                        action: .resize(
                            nodeID: drag.handle.nodeID,
                            documentID: drag.documentID,
                            width: size.width,
                            height: size.height
                        )
                    )
                )
                return
            }
            if phase == .up && event.type == .leftMouseUp || phase == .cancel
                || (phase == .move && event.type == .mouseMoved)
            {
                resizeDrag = nil
                let inside = bounds.contains(point)
                let overScroller = scroller.trackEdge(at: inside ? point : nil)
                let hit = inside && !overScroller ? frame.hit(at: point) : nil
                NSCursor.forCSS(cursor(at: point, in: frame, hit: hit, overScroller: !inside || overScroller))
                    .set()
                return
            }
            return
        }
        let inside = bounds.contains(point)
        let overScroller = scroller.trackEdge(at: inside ? point : nil)
        let hit = inside && !overScroller ? frameData?.hit(at: point) : nil
        guard let frame = frameData else {
            NSCursor.forCSS(hit?.cursor).set()
            return
        }
        if phase == .down, event.type == .leftMouseDown, inside, !overScroller,
            let handle = frame.resizeHandle(at: point)
        {
            let cssPoint = frame.request.zoom.cssPoint(for: point)
            resizeDrag = ResizeDrag(documentID: frame.documentID, handle: handle, startPointer: cssPoint)
            NSCursor.forCSS(handle.cursor).set()
            return
        }
        NSCursor.forCSS(cursor(at: point, in: frame, hit: hit, overScroller: !inside || overScroller)).set()
        linkHover = LinkHover(over: hit, at: point)
        let mouse = frame.cssMouse(rawMouse)
        let cssPoint = CGPoint(x: mouse.clientX, y: mouse.clientY)
        let hitDocumentID = hit?.documentID ?? frame.documentID
        if phase == .down {
            pressedDocumentID = hitDocumentID
            pressedViewportOrigin = hit?.viewportOrigin ?? .zero
            pressedRange = hit?.focusID.map(frame.isRangeInput) ?? false
        }
        let documentID: ObjectIdentifier?
        switch phase {
        case .up, .cancel: documentID = pressedDocumentID ?? hitDocumentID
        case .move where pressedRange && event.type == .leftMouseDragged:
            documentID = pressedDocumentID ?? hitDocumentID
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
            mouse.opensLinkInNewTab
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

    private func cursor(
        at point: CGPoint,
        in frame: Frame?,
        hit: DocumentHitRegion?,
        overScroller: Bool
    ) -> String? {
        if !overScroller, let handle = frame?.resizeHandle(at: point) {
            return handle.cursor
        }
        return hit?.cursor
    }

    private func updatePointer(in frame: Frame, previous: FrameRequest?) {
        guard let pointer else { return }
        let point = CGPoint(x: pointer.clientX, y: pointer.clientY)
        let inside = bounds.contains(point)
        let overScroller = scroller.trackEdge(at: inside ? point : nil)
        let hit = inside && !overScroller ? frame.hit(at: point) : nil
        linkHover = LinkHover(over: hit, at: point)
        if window?.isKeyWindow == true {
            NSCursor.forCSS(
                resizeDrag?.handle.cursor
                    ?? cursor(at: point, in: frame, hit: hit, overScroller: !inside || overScroller)
            ).set()
        }
        if previous?.scroll != frame.request.scroll || previous?.size != frame.request.size
            || previous?.zoom != frame.request.zoom
        {
            retargetedPointer = false
        }
        // A hover rule can hide its own target. Do not feed the resulting
        // layout back into an unlimited series of synthetic boundary events.
        guard isCurrent(frame), !retargetedPointer, hit?.nodeID != hoveredTargetID else { return }
        hoveredTargetID = hit?.nodeID
        retargetedPointer = true
        var mouse = frame.cssMouse(pointer)
        mouse.time = nil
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

    private func followLink(_ link: DocumentLink, disposition: LinkDisposition?) {
        guard let url = link.destination else { return }
        let blank: LinkDisposition = link.opensWithOpener ? .auxiliaryTab : .newTab
        onLink(url, disposition ?? (link.opensNewTab ? blank : .currentTab), link.source)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self,
            focusedTextControl != nil,
            KeyboardNavigation.isCommandHorizontalArrow(event)
        {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard frameData?.hasScripts == true || handlesKeyboardActivation(event) else {
            performKeyDefault(event)
            return
        }
        enqueue(ViewportInput(action: .key(event)))
    }

    override func keyUp(with event: NSEvent) {
        guard frameData?.hasScripts == true || handlesKeyboardActivation(event) else {
            super.keyUp(with: event)
            return
        }
        enqueue(ViewportInput(action: .key(event)))
    }

    private var focusedControl: FocusTarget? {
        guard let focusedTargetID else { return nil }
        return frameData?.focusTarget(for: focusedTargetID)
    }

    private var focusedListBox: ListBoxSnapshot? {
        guard let focusedTargetID else { return nil }
        return frameData?.listBoxes.first { $0.id == focusedTargetID }
    }

    var focusedTextControl: FocusTarget? {
        guard let field = focusedControl, field.acceptsTextInput else { return nil }
        return field
    }

    var acceptsNativeInput: Bool {
        hasPage && !inputPaused && !focusSuspended && window?.firstResponder === self
    }

    private func shouldInterpret(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, acceptsNativeInput, focusedTextControl?.textInput?.editable == true,
            event.modifierFlags.intersection([.command, .control]).isEmpty
        else { return false }
        // Leave movement, selection and deletion with the HTML editor unless
        // the input method has an active candidate or conversion to handle.
        return hasMarkedText() || event.keyDetails.code.isEmpty || event.keyDetails.code == "Space"
    }

    func sendText(_ command: DocumentInput.EditingCommand, update: PendingTextInput) {
        guard let documentID = focusedDocumentID else { return }
        pendingText = update
        let request = DocumentInput(documentID: documentID, action: .edit(command, target: update.target))
        enqueue(ViewportInput(action: .document(request, nil), textUpdate: update.id))
    }

    private func finishNativeInput() {
        guard hasMarkedText() else { return }
        unmarkText()
        inputContext?.discardMarkedText()
    }

    override func insertNewline(_ sender: Any?) {
        if hasMarkedText() { finishNativeInput() } else { super.insertNewline(sender) }
    }

    override func cancelOperation(_ sender: Any?) {
        if hasMarkedText() {
            setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: markedRange())
            inputContext?.discardMarkedText()
        } else {
            super.cancelOperation(sender)
        }
    }

    private func selectionTarget(for command: ViewportSelection.Command) -> ObjectIdentifier? {
        if let field = focusedTextControl { return field.id }
        guard command == .selectAll, let list = focusedListBox, list.multiple else { return nil }
        return list.id
    }

    private func handlesKeyboardActivation(_ event: NSEvent) -> Bool {
        switch event.keyDetails.code {
        case "Enter", "NumpadEnter", "Space": return true
        case "ArrowUp", "ArrowDown": return focusedTargetID != nil
        case "Tab": return false
        case "ArrowLeft", "ArrowRight", "Home", "End":
            if focusedControl?.isRangeInput == true { return true }
            fallthrough
        default: return focusedControl?.acceptsTextInput == true || focusedListBox != nil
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

    @objc func cut(_ sender: Any?) {
        guard let field = focusedTextControl else { return }
        enqueue(.edit(.clipboard(.cut), target: field.id), documentID: focusedDocumentID)
    }

    @objc func paste(_ sender: Any?) {
        guard hasPage, !inputPaused else { return }
        if let field = focusedTextControl {
            guard field.textInput?.editable == true else { return }
            let entries = readClipboardEntriesForPaste()
            guard !entries.isEmpty else { return }
            let hasRich = entries.contains { entry in
                switch entry {
                case .file: true
                case .string(let type, _): type != "text/plain"
                }
            }
            let action: ClipboardAction
            if !hasRich, entries.count == 1, case .string("text/plain", let text) = entries[0] {
                action = .paste(text)
            } else {
                action = .pasteRich(entries)
            }
            enqueue(.edit(.clipboard(action), target: field.id), documentID: focusedDocumentID)
        } else if let documentID = focusedDocumentID ?? frameData?.documentID {
            let entries = readClipboardEntriesForPaste()
            guard !entries.isEmpty else { return }
            enqueue(.pasteClipboard(entries), documentID: documentID)
        }
    }

    private func readClipboardEntriesForPaste() -> [DataTransfer.Entry] {
        let overrideText = readTextFromPasteboard?()
        if readTextFromPasteboard != nil && usesSystemClipboard {
            return overrideText.map { [.string(type: "text/plain", value: $0)] } ?? []
        }
        var entries = Self.pasteEntries(from: content.clipboard.read())
        if let overrideText {
            if let index = entries.firstIndex(where: {
                if case .string("text/plain", _) = $0 { return true }
                return false
            }) {
                entries[index] = .string(type: "text/plain", value: overrideText)
            } else {
                entries.insert(.string(type: "text/plain", value: overrideText), at: 0)
            }
        }
        return entries
    }

    static func pasteEntries(from records: [ClipboardRecord]) -> [DataTransfer.Entry] {
        var entries: [DataTransfer.Entry] = []
        var seenStringTypes = Set<String>()
        for record in records {
            for rep in record.representations {
                switch rep.type {
                case "image/png":
                    entries.append(
                        .file(DataTransfer.FileItem(name: "image.png", type: "image/png", data: rep.data))
                    )
                case "image/svg+xml":
                    entries.append(
                        .file(
                            DataTransfer.FileItem(name: "image.svg", type: "image/svg+xml", data: rep.data)
                        )
                    )
                default:
                    // Async Clipboard API "web " custom formats are not exposed via legacy DataTransfer.
                    guard !rep.type.hasPrefix("web ") else { continue }
                    if seenStringTypes.insert(rep.type).inserted {
                        entries.append(
                            .string(type: rep.type, value: String(decoding: rep.data, as: UTF8.self))
                        )
                    }
                }
            }
        }
        return entries
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let editor = hasPage && !inputPaused ? focusedTextControl?.textInput : nil
        switch menuItem.action {
        case #selector(copy(_:)):
            return editor?.canCopy ?? (selectionDocumentID != nil && frameData?.hasTextSelection == true)
        case #selector(cut(_:)): return editor?.editable == true && editor?.canCopy == true
        case #selector(paste(_:)):
            guard hasPage && !inputPaused else { return false }
            if let editor { return editor.editable }
            return true
        case #selector(selectAll(_:)):
            return selectionDocumentID != nil
                || (hasPage && !inputPaused && selectionTarget(for: .selectAll) != nil)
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
        guard let documentID = frameData?.documentID else { return }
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
                if let writeSelectionToPasteboard {
                    writeSelectionToPasteboard(text)
                } else {
                    content.clipboard.writeText(text)
                }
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
            screen: screenMetrics,
            windowMetrics: currentWindowMetrics,
            preferences: clientHintPreferences,
            zoom: zoom,
            revision: revision,
            search: search,
            presentedFullscreen: changingFullscreen ? nil : (frameData?.isFullscreen ?? false)
        )
    }

    private var currentWindowMetrics: WindowMetrics {
        guard let window else { return WindowMetrics(viewport: bounds.size) }
        let area = webExposedScreenArea ?? .null
        guard !area.isNull else { return WindowMetrics(viewport: bounds.size) }
        let frame = window.frame
        return WindowMetrics(
            x: frame.minX - area.minX,
            y: area.maxY - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    private func requestFrame(revealing target: ObjectIdentifier? = nil) {
        // During a window transfer the screen and scale may be briefly
        // unavailable. Suspend the preview until its geometry matches again.
        if hasLoadingPreview, animation != nil { updateAnimationLink() }
        guard hasPage, var request = frameRequest else { return }
        let palette = selectionPalette ?? ViewportSelection.palette(in: effectiveAppearance)
        selectionPalette = palette
        request.selectionPalette = palette
        request.revealSearch = request.shouldRevealSearch(after: frameData)
        request.revealTarget = target ?? pending?.revealTarget.flatMap { $0 == focusedTargetID ? $0 : nil }
        if let active {
            pending = active == request && scrollUpdate?.latest == nil ? nil : request
            return
        }
        if changingFullscreen {
            // AppKit reports transient bounds while changing fullscreen. Keep
            // the latest document work for the settled viewport.
            pending = request
            return
        }
        if frameData?.request == request {
            pending = nil
            return
        }
        guard pending != request || drawing == nil else { return }
        preparingScroll?.cancel()
        preparingScroll = nil
        pending = request
        guard drawing == nil else { return }
        drawing = Task { [weak self] in
            guard let self else { return }
            while !changingFullscreen, let request = pending {
                pending = nil
                active = request
                let update = ScrollUpdate(from: frameData, to: request)
                scrollUpdate = update
                if frameData?.awaitingFirstScroll == true, update.retained != nil,
                    request.scroll != frameData?.request.scroll
                {
                    presentScroll()
                }
                let usesMetal = canRenderMetal(for: request)
                do {
                    // Run CPU layout and paint before acquiring a CAMetalDrawable so
                    // scroll previews and animations are never starved of drawables.
                    let prepared = try await withTaskExecutorPreference(DocumentExecutor.shared) {
                        try await content.prepareFrame(
                            for: request,
                            scrolling: usesMetal ? update : nil
                        )
                    }
                    guard !Task.isCancelled else { return }
                    let currentScale = Double(window?.backingScaleFactor ?? 1)
                    guard let (preparedFrame, list) = prepared,
                        bounds.size == request.size, currentScale == request.scale
                    else {
                        scrolling?.cancel()
                        scrolling = nil
                        scrollUpdate = nil
                        active = nil
                        continue
                    }
                    _ = update.beginRendering()
                    scrolling?.cancel()
                    await scrolling?.value
                    scrolling = nil
                    guard !Task.isCancelled else { return }
                    guard bounds.size == request.size,
                        Double(window?.backingScaleFactor ?? 1) == request.scale
                    else {
                        scrollUpdate = nil
                        active = nil
                        continue
                    }
                    let drawable = usesMetal ? drawable(for: request) : nil
                    let target = drawable.map(WindowTarget.init)
                    let frame = try await content.compositor.draw(
                        preparedFrame,
                        list: list,
                        target: target,
                        scrolling: update
                    )
                    guard !Task.isCancelled else { return }
                    if update.shouldDeferPresentation(
                        of: frame,
                        from: request,
                        after: frameData,
                        pending: pending
                    ) {
                        // Leave the newer preview visible. The pending request has the latest
                        // input and unchanged document state, so it will replace this
                        // intermediate document paint.
                        scrollUpdate = nil
                        active = nil
                        continue
                    }
                    present(frame, on: drawable, target: target)
                    if pending == nil { prepareScroll(after: frame) }
                } catch {
                    guard !Task.isCancelled else { return }
                    onError(error)
                }
                scrollUpdate = nil
                active = nil
            }
            drawing = nil
        }
    }

    /// Debounce resize and loading paints to avoid recording every intermediate layout.
    /// The first input can then move the committed frame while a page task is running.
    private func prepareScroll(after frame: Frame) {
        guard frame.awaitingFirstScroll, frame.scrolling == nil, !frame.scrollPreviewUnavailable,
            frame.height > frame.request.cssSize.height
        else { return }
        preparingScroll = Task { [weak self, content] in
            defer { if !Task.isCancelled { self?.preparingScroll = nil } }
            do { try await Task.sleep(for: ScrollUpdate.preparationDelay) } catch { return }
            let retained = await content.scrollContent(for: frame)
            guard !Task.isCancelled, let self, frameData?.documentID == frame.documentID,
                frameData?.request == frame.request, revision == frame.request.revision
            else { return }
            frameData?.scrolling = retained
            frameData?.preparedScrollWhileIdle = retained != nil
        }
    }

    /// Keep coalescing ordinary document requests for layout, observers and
    /// scroll events. Only the intermediate window presentation can bypass it.
    private func presentScroll() {
        guard let update = scrollUpdate, let active, active.size == bounds.size, active.zoom == zoom,
            active.revealTarget == nil, !active.revealSearch
        else { return }
        update.move(to: scroll)
        // A speculative snapshot must still match the request. Once motion starts,
        // keep projecting the displayed frame until its replacement commits.
        guard !update.isRendering, scrolling == nil, let frame = frameData, frame.scrolling != nil,
            !frame.awaitingFirstScroll || update.retained != nil,
            frame.request.size == active.size, frame.request.scale == active.scale,
            frame.request.zoom == active.zoom, frame.request.search == active.search
        else { return }
        // Take ownership before scheduling the preview task, so a display-link callback cannot
        // begin an obsolete sample between this scroll input and cancellation.
        let obsoleteAnimation = animating
        animating = nil
        scrolling = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { scrolling = nil } }
            // An animation sample is disposable once current scroll input arrives. It can hold
            // a drawable while the retained scroll frame is ready to present, so let scrolling
            // preempt it. `refreshAnimation` will restart from the retained animation state
            // after this preview task ends.
            await Self.preemptAnimation(obsoleteAnimation)
            var displayed = frame.request.scroll
            while !Task.isCancelled, !update.isRendering, let request = pending ?? self.active,
                request.scroll != displayed,
                !frame.awaitingFirstScroll || request.revision == frame.request.revision,
                request.size == active.size, request.scale == active.scale, request.zoom == active.zoom,
                request.search == active.search, request.revealTarget == nil, !request.revealSearch,
                let drawable = drawable(for: request)
            {
                let target = WindowTarget(drawable)
                guard
                    let preview = try? await content.compositor.scroll(
                        frame,
                        to: request.scroll,
                        target: target,
                        during: update
                    ), !Task.isCancelled, !frame.awaitingFirstScroll || revision == request.revision,
                    bounds.size == request.size, frameData?.documentID == frame.documentID,
                    zoom == request.zoom, Double(window?.backingScaleFactor ?? 1) == request.scale
                else { return }
                displayed = request.scroll
                present(preview, on: drawable, target: target)
            }
        }
    }

    private func canRenderMetal(for request: FrameRequest) -> Bool {
        guard gpu != nil else { return false }
        let pixels = CGSize(
            width: ceil(request.size.width * request.scale),
            height: ceil(request.size.height * request.scale)
        )
        return pixels.width <= RenderLimits.maximumDimension
            && pixels.height <= RenderLimits.maximumDimension
    }

    private func drawable(for request: FrameRequest) -> (any CAMetalDrawable)? {
        guard let gpu, canRenderMetal(for: request) else { return nil }
        let pixels = CGSize(
            width: ceil(request.size.width * request.scale),
            height: ceil(request.size.height * request.scale)
        )
        if gpu.drawableSize != pixels { gpu.drawableSize = pixels }
        return gpu.nextDrawable()
    }

    /// A document task may change focus or the DOM while Metal is drawing.
    /// Only a current paint can initiate another document change.
    private func isCurrent(_ frame: Frame) -> Bool {
        !frame.isScrollPreview && frame.request.revision == revision
    }

    /// A provisional paint has pixels, but no interactive document. Never
    /// cover a committed page, even if navigation finishes while drawing.
    func presentLoading(_ list: DisplayList, scale: Double) async {
        guard !Task.isCancelled, !hasPage, let request = frameRequest,
            request.cssSize == list.size, request.rasterScale == scale
        else { return }
        let id = UUID()
        loadingPreviewID = id
        let drawable = drawable(for: request)
        let target = drawable.map(WindowTarget.init)
        guard
            let result = try? await content.compositor.render(
                list,
                scale: scale,
                target: target
            ), !Task.isCancelled, id == loadingPreviewID, request == frameRequest
        else { return }
        hasLoadingPreview = true
        animation = result.animation.map { ($0, request) }
        updateAnimationLink()
        presentSurface(result.image, for: request, on: drawable, target: target)
    }

    func stopLoadingPreview() {
        loadingPreviewID = nil
        guard hasLoadingPreview else { return }
        hasLoadingPreview = false
        animation = nil
        updateAnimationLink()
        surface.contents = nil
        gpu?.isHidden = true
    }

    /// Arm either a single deadline or a display link. Detaching and hiding
    /// cancel both. On return the next sample uses the actual elapsed time.
    private func updateAnimationLink() {
        animating?.cancel()
        animating = nil
        animationWake?.cancel()
        animationWake = nil
        if window != nil, !isHiddenOrHasHiddenAncestor, let animation,
            !hasLoadingPreview || animation.request == frameRequest
        {
            if let wake = animation.state.wake, wake > .now {
                animationWake = Task { [weak self] in
                    do {
                        try await Task.sleep(until: wake, clock: .continuous)
                    } catch { return }
                    guard !Task.isCancelled else { return }
                    self?.animationWake = nil
                    self?.updateAnimationLink()
                }
            } else {
                guard animationLink == nil else { return }
                let link = displayLink(target: self, selector: #selector(refreshAnimation))
                link.add(to: .main, forMode: .common)
                animationLink = link
                return
            }
        }
        animationLink?.invalidate()
        animationLink = nil
    }

    /// Coalesce ticks while drawing. A newly presented document or scroll
    /// preview cancels an older sample before it can replace the new pixels.
    @objc private func refreshAnimation(_ link: CADisplayLink) {
        guard link === animationLink, animating == nil, scrolling == nil, scrollUpdate?.isRendering != true,
            let (state, request) = animation
        else { return }
        animating = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let next = await content.compositor.advance(state)
            guard !Task.isCancelled else { return }
            do {
                if let list = next.list {
                    let drawable = drawable(for: request)
                    let target = drawable.map(WindowTarget.init)
                    let image = try await content.compositor.renderSampled(
                        list,
                        scale: request.rasterScale,
                        target: target
                    )
                    guard !Task.isCancelled else { return }
                    presentSurface(image, for: request, on: drawable, target: target)
                }
                animating = nil
                animation = next.animation.map { ($0, request) }
                if next.animation == nil || next.animation?.wake != nil {
                    updateAnimationLink()
                }
            } catch {
                guard !Task.isCancelled else { return }
                animation = nil
                updateAnimationLink()
                onError(error)
            }
        }
    }

    private func presentSurface(
        _ image: CGImage?,
        for request: FrameRequest,
        on drawable: (any CAMetalDrawable)?,
        target: WindowTarget?,
        focus: Frame? = nil
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.contentsScale = request.scale
        surface.frame = CGRect(origin: .zero, size: request.size)
        surface.contents = image
        gpu?.isHidden = drawable == nil
        gpu?.contentsScale = request.scale
        gpu?.frame = surface.bounds
        if let focus { updateFocusOverlay(in: focus) }
        target?.presentationRequested()
        drawable?.present()
        CATransaction.commit()
    }

    private func present(_ frame: Frame, on drawable: (any CAMetalDrawable)?, target: WindowTarget?) {
        let previous = frameData?.request
        let fullscreenChanged = frameData?.isFullscreen != frame.isFullscreen
        let wasMarked = hasMarkedText()
        var frame = frame
        animation = frame.animation.map { ($0, frame.request) }
        frame.animation = nil
        frameData = frame
        if fullscreenChanged {
            onFullscreenChange(frame.isFullscreen)
            // The window may already be fullscreen and never send another resize.
            if !changingFullscreen, frame.request.presentedFullscreen != frame.isFullscreen {
                requestFrame()
            }
        }
        updateAnimationLink()
        if wasMarked && !hasMarkedText() { inputContext?.discardMarkedText() }
        if let change = frame.focus, frame.request.revision == revision { applyFocus(change) }
        let reveals = active?.revealTarget != nil
        // A later request without a scroll of its own follows the element that this one revealed.
        if reveals, pending?.scroll == active?.scroll { pending?.scroll = frame.request.scroll }
        let isScrolled = reveals && scroll != frame.request.scroll
        if pending == nil || pending?.scroll == frame.request.scroll, scroll != frame.request.scroll {
            scroll = frame.request.scroll
            scrollGeneration &+= 1
            cancelViewportSnap()
        }
        presentSurface(frame.image, for: frame.request, on: drawable, target: target, focus: frame)
        scroller.knobStyle = frame.usesDarkColorScheme ? .light : .dark
        scroller.synchronize(in: bounds, range: scrollRange, offset: scroll)
        if isScrolled { scroller.reveal() }
        updatePointer(in: frame, previous: previous)
        if focusedTextControl != nil { inputContext?.invalidateCharacterCoordinates() }
        if frame.request.search == search { onSearchResults?(frame.searchResults) }
        // Resize listeners in any document can schedule work during layout.
        if frame.taskDeadlineChanged { documentTasksChanged() }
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
        // A later scroll wins over an element that has yet to scroll into view.
        pending?.revealTarget = nil
        let offset = scrollRange.clamped(offset)
        guard offset != scroll else { return }
        scroll = offset
        scrollGeneration &+= 1
        cancelViewportSnap()
        scroller.synchronize(in: bounds, range: scrollRange, offset: offset)
        scroller.reveal()
        requestFrame()
        presentScroll()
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
        focusedDocumentID = change.id.flatMap { documentID ?? frameData?.documentID(forFocusTarget: $0) }
        focusVisible = change.visible
        revealFocus = !change.preventScroll
    }

    func moveFocus(_ direction: KeyboardNavigation.FocusDirection) {
        guard let frame = frameData,
            let target = frame.nextFocusTarget(after: focusedTargetID, direction: direction)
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
        guard let target = frame.focusTarget(for: id) else {
            if !isCurrent(frame) {
                focusOverlay.isHidden = true
                return
            }
            clearFocus()
            return
        }
        if revealFocus && isCurrent(frame) {
            revealFocus = false
            // The document knows whether scrolling moves the target, its scroll margins and the scroll
            // padding of the viewport.
            requestFrame(revealing: id)
            if let clip = target.scrollClip, clip.isNull || target.bounds.revealOffset(in: clip) != .zero {
                focusOverlay.isHidden = true
                return
            }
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
            guard !rect.isEmpty, rect.intersects(bounds) else { continue }
            // Core Graphics requires the corner diameter to fit even the
            // visible sliver of a clipped or zoomed focus target.
            let radius = min(3, rect.width / 2, rect.height / 2)
            path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
        }
        focusOverlay.path = path
        focusOverlay.frame = bounds
        focusOverlay.isHidden = path.isEmpty
    }
}

extension NSScreen {
    /// The displays together, in AppKit's global coordinates.
    fileprivate static var webExposedArea: CGRect {
        screens.map(\.frame).reduce(CGRect.null) { $0.union($1) }
    }

    fileprivate var webMetrics: ScreenMetrics {
        let area = Self.webExposedArea
        let display = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let bits = depth.bitsPerSample
        return ScreenMetrics(
            size: frame.size,
            availableSize: visibleFrame.size,
            availableOrigin: CGPoint(x: visibleFrame.minX - area.minX, y: area.maxY - visibleFrame.maxY),
            colorDepth: 3 * (bits > 0 ? bits : UInt8.bitWidth),
            // Core Graphics reports the physical rotation clockwise.
            angle: -Int(display.map(CGDisplayRotation) ?? 0)
        )
    }
}
