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
    var screen: ScreenMetrics?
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
    var listBoxes: [ListBoxSnapshot] = []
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
        let icons: AsyncStream<CGImage?>?
        let audio: AudioUpdates
        let console: PageConsole

        init(_ page: Page) {
            url = page.url
            title = page.title
            history = page.history
            icons = page.iconUpdates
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
        screen: ScreenMetrics? = nil,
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
            screen: screen,
            downloadFolder: downloadFolder,
            networkLog: networkLog,
            history: history,
            replacing: target,
            restoring: traversing || reload,
            observeIcons: true,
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

    func completeConsole(_ expression: String, in console: PageConsole) -> [PageConsole.Completion] {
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
        if let screen = request.screen { page.updateScreen(screen) }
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
        let desired: Double
        if let scroll = page.takeRequestedScroll() {
            desired = scroll
        } else if let pendingFragment {
            desired = layout.scrollOffset(forFragment: pendingFragment)
        } else {
            desired = request.scroll
        }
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
            inputRegions: page.inputRegions(in: result),
            documentViewports: page.documentViewports(in: result),
            documentID: ObjectIdentifier(page.document),
            hasScripts: page.hasScripts,
            taskDeadlineChanged: page.nextTaskDeadline != previousDeadline,
            hasTextSelection: textSelection.range != nil,
            focus: page.takeFocusChange(),
            height: result.contentHeight,
            request: completed,
            searchResults: matches,
            listBoxes: page.compositedListBoxes(in: result)
        )
    }
}
