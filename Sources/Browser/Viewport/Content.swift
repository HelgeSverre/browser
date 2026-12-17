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
    var revision: UInt64 = 0
    var selectionPalette: SelectionPalette = .fallback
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
    let hasTextSelection: Bool
    let focus: FocusChange?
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

    func navigate(to url: URL, action: NavigationAction = .direct, viewportWidth: Double = 0) async throws
        -> (url: URL, title: String)
    {
        if action != .userReload, action != .scriptReload, let page,
            page.url.fragment != nil || url.fragment != nil,
            page.url.hasSameDocumentURL(as: url)
        {
            textSelection.endDrag()
            pendingFragment = url.fragment
            page.updateFragment(to: url)
            return (url, page.title)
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
            networkLog: networkLog
        )
        try Task.checkCancellation()
        page?.close()
        page = loaded
        layout = nil
        paintedLayout = nil
        textSelection = ViewportSelection()
        pendingFragment = loaded.url.fragment
        return (loaded.url, loaded.title)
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
        page?.observeTasks(wake) ?? (nil, false)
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

    /// Drop the layout a task made stale, and note a change that only the layout can see.
    private func invalidateLayout(for update: inout Page.TaskUpdate) {
        if update.needsLayout {
            layout = nil
        } else if let layout, layout.updateUserActions(update.userActions) {
            update.needsLayout = true
        }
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
        invalidateLayout(for: &update)
        return update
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
        invalidateLayout(for: &update)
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

    func scrollInlineDocument(_ documentID: ObjectIdentifier, by delta: Double) -> Bool {
        page?.scrollInlineDocument(documentID, by: delta) ?? false
    }

    func frame(for request: FrameRequest, target: WindowTarget?) throws -> Frame? {
        try Task.checkCancellation()
        guard let page else { return nil }
        if page.viewportDidResize(to: request.size.width) {
            layout = nil
        }
        if let layout {
            layout.resize(to: request.size, scale: request.scale)
        } else {
            layout = page.makeLayout(viewport: request.size, scale: request.scale)
        }
        guard let layout else { return nil }
        try Task.checkCancellation()
        let range = ScrollRange(viewportHeight: request.size.height, contentHeight: layout.contentHeight)
        let desired = pendingFragment.map { layout.scrollOffset(forFragment: $0) } ?? request.scroll
        let offset = range.clamped(desired)
        pendingFragment = nil
        let result = layout.paint(
            scroll: offset,
            selection: textSelection.range,
            palette: request.selectionPalette
        )
        let focusTargets = page.compositedFocusTargets(in: result)
        let focusDocuments = Dictionary(
            uniqueKeysWithValues: focusTargets.programmatic.compactMap { target in
                page.documentID(forFocusTarget: target.id).map { (target.id, $0) }
            }
        )
        let image: CGImage?
        if let target {
            let gpu = try renderer ?? MetalRenderer(displaying: target)
            renderer = gpu
            try gpu.render(result.displayList, scale: request.scale, into: target)
            image = nil
        } else {
            image = try SoftwareRenderer.render(result.displayList, scale: request.scale)
        }
        paintedLayout = layout
        var completed = request
        completed.scroll = offset
        return Frame(
            image: image,
            links: result.links,
            focusTargets: focusTargets.focus,
            programmaticFocusTargets: focusTargets.programmatic,
            focusDocuments: focusDocuments,
            overridesNativeFocus: result.overridesNativeFocus,
            hitRegions: result.hitRegions,
            inputRegions: page.inputRegions(in: result),
            documentViewports: page.documentViewports(in: result),
            documentID: ObjectIdentifier(page.document),
            hasScripts: page.hasScripts,
            hasTextSelection: textSelection.range != nil,
            focus: page.takeFocusChange(),
            height: result.contentHeight,
            request: completed
        )
    }
}
