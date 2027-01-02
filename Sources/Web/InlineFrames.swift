import DOM
import Foundation
import Graphics
import Layout
import Networking

enum InlineFrameSource: Equatable {
    case blank
    case srcdoc(String)
    case external(String)

    init(_ element: Node) {
        if element.tag == "object", let data = element["data"] {
            self = .external(data)
        } else if element.tag == "iframe", let srcdoc = element["srcdoc"] {
            self = .srcdoc(srcdoc)
        } else if let src = element["src"], !src.isEmpty, src.lowercased() != "about:blank" {
            self = .external(src)
        } else {
            self = .blank
        }
    }

    /// The container's declared origin follows its attributes even after a
    /// redirect or a navigation initiated by its active document.
    func declaredURL(relativeTo base: URL, inheriting document: URL) -> URL {
        guard case .external(let reference) = self else { return document }
        return URL(string: reference, relativeTo: base)?.absoluteURL ?? document
    }
}

/// The documents whose scripts have had access to each other, directly or through
/// another document. A script may keep the nodes it got, so access never ends.
final class ScriptAccess {
    private var next: ScriptAccess?

    private var representative: ScriptAccess {
        var current = self
        while let next = current.next { current = next }
        return current
    }

    func isJoined(to other: ScriptAccess) -> Bool { representative === other.representative }

    func join(_ other: ScriptAccess) {
        let (own, target) = (representative, other.representative)
        if own !== target { own.next = target }
    }
}

/// Synchronous script access is confined to pages that have committed to
/// the same frame tree. A navigation preparing on another task is invisible.
struct FrameAccess {
    weak var page: Page?
    let session: BrowserSession

    func window(of element: Node) -> WindowIdentity? {
        guard let page = owner(of: element), element.root(composed: true) === page.document else {
            return nil
        }
        let key = ObjectIdentifier(element)
        if page.inlineFrames[key] == nil { page.synchronizeDocument() }
        guard let frame = page.inlineFrames[key], frame.hasWindow else { return nil }
        return frame.page.windowDocument.window
    }

    // Only an asynchronous post can reach the parser task. Keep synchronous
    // realm access and the outgoing document's queued messages on their owner.
    func parsingChild(_ window: WindowIdentity) -> WindowDocument? {
        guard let page, window.parent === page.windowDocument.window else { return nil }
        let frame = page.inlineFrames.values.first { $0.page.windowDocument.window === window }
        return frame?.navigation?.messageDestination
    }

    func owner(of node: Node) -> Page? {
        guard let document = node.nodeDocument else { return nil }
        return find { $0.document === document }
    }

    func resolve(_ document: WindowDocument) -> Page? {
        guard page?.windowDocument.window.resolve(document.window) === document else { return nil }
        return find { $0.windowDocument === document }
    }

    /// A script can call `fetch` or `Worker` of any window it can reach. Start those
    /// requests when its task ends, since that window may not run a task of its own.
    func startPendingRequests() {
        var pendingReloads: [(InlineFrameDocument, Page)] = []
        _ = find { current in
            if let bridge = current.scripts {
                bridge.fetches.startPending(session: session, now: bridge.timers.now)
                bridge.workers?.startPending(session: session)
            }
            if current !== page, current.location.pending == .reload,
                let frame = current.embeddingFrame, let frameParent = frame.parent, frame.page === current
            {
                current.location.pending = nil
                pendingReloads.append((frame, frameParent))
            }
            return false
        }
        for (frame, frameParent) in pendingReloads {
            frame.navigate(.reload, parent: frameParent, session: session)
        }
    }

    private func find(_ matches: (Page) -> Bool) -> Page? {
        guard let page else { return nil }
        if matches(page) { return page }
        var root = page
        while let parent = root.embeddingFrame?.parent { root = parent }
        var pending = [root]
        while let current = pending.popLast() {
            if matches(current) {
                guard current.windowDocument.origin == page.windowDocument.origin else { return nil }
                page.scriptAccess.join(current.scriptAccess)
                return current
            }
            for frame in current.inlineFrames.values { pending.append(frame.page) }
        }
        return nil
    }

    func realm(for document: WindowDocument) throws -> ScriptBridge? {
        try resolve(document)?.ensureWindowRealm(using: session)
    }
}

extension Page {
    var frameElement: Node? {
        guard let frame = embeddingFrame, frame.page === self,
            let parent = frame.parent, parent.windowDocument.origin == windowDocument.origin
        else { return nil }
        scriptAccess.join(parent.scriptAccess)
        return frame.element
    }

    /// Whether a script of the frame, or of a frame inside it, can have changed this document.
    func canBeChanged(from frame: InlineFrameDocument) -> Bool {
        frame.page.scriptAccess.isJoined(to: scriptAccess)
            || frame.page.inlineFrames.values.contains(where: canBeChanged)
    }
}

/// An existing navigable that a link can address: a frame or the page holding all of them.
private enum Navigable {
    case frame(InlineFrameDocument)
    case top(Page)

    var page: Page {
        switch self {
        case .frame(let frame): frame.page
        case .top(let page): page
        }
    }

    /// This navigable and those nested inside it, in tree order.
    var inclusiveDescendants: [Navigable] {
        let children = Dictionary(
            uniqueKeysWithValues: page.inlineFrames.values.map {
                (ObjectIdentifier($0.page.windowDocument.window), $0)
            }
        )
        return [self]
            + page.windowDocument.frames.flatMap { window in
                children[ObjectIdentifier(window)].map { Navigable.frame($0).inclusiveDescendants } ?? []
            }
    }
}

extension Page {
    private enum NavigableChoice {
        case existing(Navigable)
        case new
        case blocked
    }

    /// The navigables from this document's own up to the top, or nil once the document is detached.
    private var inclusiveAncestorNavigables: [Navigable]? {
        var result: [Navigable] = []
        var page = self
        while let frame = page.embeddingFrame {
            guard frame.page === page, let parent = frame.parent,
                parent.inlineFrames[ObjectIdentifier(frame.element)] === frame
            else { return nil }
            result.append(.frame(frame))
            page = parent
        }
        guard page.inlineFrameContext.ancestorURLs.isEmpty else { return nil }
        return result + [.top(page)]
    }

    /// HTML §7.3.1.7, the rules for choosing a navigable.
    private func chooseNavigable(named name: String) -> NavigableChoice {
        guard let ancestors = inclusiveAncestorNavigables, let own = ancestors.first,
            let top = ancestors.last
        else { return .blocked }
        let chosen: Navigable
        switch name.asciiLowercased {
        case "", "_self": chosen = own
        case "_parent": chosen = ancestors.dropFirst().first ?? own
        case "_top": chosen = top
        case "_blank": return .new
        default:
            // A name inside the link's own subtree wins over the same name elsewhere.
            for subtree in [own, top] {
                let match = subtree.inclusiveDescendants.first {
                    $0.page.windowDocument.window.name == name && canNavigate($0)
                }
                if let match { return .existing(match) }
            }
            return allowedNavigation.contains(.newWindows) ? .new : .blocked
        }
        return canNavigate(chosen) ? .existing(chosen) : .blocked
    }

    /// The sandboxing checks of HTML §7.4.2.4. Like other engines, also require a user activation
    /// or the same origin for the top, and an origin shared with the target or one of its ancestors
    /// for a frame outside this document's subtree.
    private func canNavigate(_ target: Navigable) -> Bool {
        if target.page === self { return true }
        switch target {
        case .top(let page):
            let activated = windowDocument.activation.isActive(at: frameClock())
            return allowedNavigation.contains(activated ? .activatedTop : .unactivatedTop)
                && (activated || page.windowDocument.origin == windowDocument.origin)
        case .frame(let frame):
            guard let ancestors = frame.page.inclusiveAncestorNavigables else { return false }
            return ancestors.contains { $0.page === self }
                || allowedNavigation.contains(.otherFrames)
                    && ancestors.contains { $0.page.windowDocument.origin == windowDocument.origin }
        }
    }

    /// Follow an activated link within the frame tree. A link that replaces the top document
    /// or opens a new one is returned for the host, which owns both.
    func follow(
        _ link: DocumentInteraction.ActivatedLink,
        from input: DocumentInput?,
        session: BrowserSession
    ) -> (link: DocumentLink?, scrolledFrame: Bool) {
        var request = DocumentLink(
            href: link.href,
            target: link.target,
            base: linkBaseURL,
            opensWithOpener: link.opener && !sandboxedOrigin,
            source: url
        )
        // The user's choice of a new tab overrides the author's target.
        if case .pointer(_, _, _, let mouse) = input?.action, mouse.opensLinkInNewTab {
            return (request, false)
        }
        switch chooseNavigable(named: link.target) {
        case .blocked: return (nil, false)
        case .existing(.top): return (request, false)
        case .new:
            request.opensNewTab = true
            return (request, false)
        case .existing(.frame(let frame)):
            guard let destination = request.destination, let parent = frame.parent else {
                return (nil, false)
            }
            if destination.fragment != nil, destination.hasSameDocumentURL(as: frame.page.url) {
                frame.page.updateFragment(to: destination)
                frame.page.restyleTarget(in: frame.layout)
                return (nil, true)
            }
            let followed = FrameLink(
                url: destination,
                initiator: self,
                referrerPolicy: link.referrerPolicy,
                downloadFolder: input?.downloadFolder
            )
            frame.follow(followed, parent: parent, session: session)
            return (nil, false)
        }
    }
}

final class InlineFrameDocument {
    let source: InlineFrameSource
    let element: Node
    private(set) weak var parent: Page?
    private(set) var page: Page
    private var closed = false
    private(set) var image: DecodedImage?
    var hasWindow: Bool { element.tag != "object" || element.objectRepresentation == .document }
    fileprivate var layout: LayoutEngine?
    private var painted: LayoutResult?
    private var viewport: LayoutViewport?
    fileprivate private(set) var scroll = 0.0
    private var started = false
    private var inlineLoad: ContinuousClock.Instant?
    private(set) var navigation: FrameNavigation?

    var isLoading: Bool { navigation != nil || inlineLoad != nil }
    var ready: ContinuousClock.Instant? {
        // Resources delaying the old window's load cannot delay its replacement.
        if let navigation { return navigation.ready }
        return page.isLoadPending ? nil : inlineLoad
    }

    /// A window gets its name when it is created. Changing the attribute later does not rename it.
    private static func context(for element: Node, parent: Page, replacing existing: Page?)
        -> InlineFrameContext
    {
        let sandbox = FrameSandbox.parse(element["sandbox"])
        var context = parent.inlineFrameContext.descendant(
            embeddedBy: parent.url,
            sandboxedOrigin: parent.sandboxedOrigin || !sandbox.preservesOrigin,
            allowsForms: parent.permitsForms && sandbox.allowsForms,
            allowedNavigation: parent.allowedNavigation.intersection(sandbox.navigation),
            sessionStorage: parent.sessionStorage
        )
        context.window =
            existing?.windowDocument.window
            ?? WindowIdentity(embedder: parent.windowDocument, name: element["name"] ?? "")
        return context
    }

    init(
        source: InlineFrameSource,
        element: Node,
        parent: Page,
        inheritedBaseURL: URL,
        replacing existing: Page?
    ) {
        let context = Self.context(for: element, parent: parent, replacing: existing)
        let markup: String? = if case .srcdoc(let value) = source { value } else { nil }
        self.parent = parent
        self.element = element
        self.source = source
        page = Page(
            html: markup ?? "",
            url: parent.url,
            scripting: false,
            navigationContext: parent.navigationContext,
            inlineFrameContext: context,
            visibility: parent.visibility,
            clipboard: parent.clipboard,
            inheritedBaseURL: inheritedBaseURL,
            initialBlank: markup == nil,
            isSrcdoc: markup != nil
        )
        page.embeddingFrame = self
        page.checkSpelling = parent.checkSpelling
        page.mediaCapture = parent.mediaCapture
        page.permissions = parent.permissions
        page.midiDevices = parent.midiDevices
        page.setWindowMetrics(parent.windowMetrics, fromHost: parent.hasHostWindowMetrics)
        page.activateWindow()
        page.updatePreferences(parent.displayPreferences)
        page.updateFullscreenDisplayMode(parent.isFullscreenDisplayMode)
        page.prepareInlineFrameDocument(inheriting: parent, element: element)
        parent.audio.attachDescendant(page.audio)
    }

    private func canLoad(_ url: URL) -> Bool {
        url.isWebAddress && !page.inlineFrameContext.ancestorURLs.contains { $0.hasSameDocumentURL(as: url) }
    }

    /// Replace the document in this navigable, keeping the WindowProxy and
    /// leaving the iframe's src and the parent document's history alone.
    @discardableResult
    func navigate(_ request: DocumentNavigation, parent: Page, session: BrowserSession) -> Bool {
        guard !closed else { return false }
        switch request {
        case .submit(let form):
            start(parent: parent, session: session, submission: form, initialViewport: nil)
        case .navigate(let url, _):
            guard canLoad(url) else { return false }
            start(parent: parent, session: session, location: url, initialViewport: nil)
        case .reload:
            start(parent: parent, session: session, reload: true, initialViewport: nil)
        case .traverse: return false
        }
        return true
    }

    /// Unlike the frame's attributes, a link may lead to the address of an embedding page.
    fileprivate func follow(_ link: FrameLink, parent: Page, session: BrowserSession) {
        guard !closed, link.url.isWebAddress else { return }
        start(parent: parent, session: session, link: link, initialViewport: nil)
    }

    private func isNearViewport(in parent: Page) -> Bool {
        guard let geometry = parent.clientGeometry, let viewport = geometry.resolveViewport(),
            let box = geometry.box(for: element), let rect = box.rects.first,
            rect.width > 0 || rect.height > 0
        else { return false }
        return rect.intersects(CGRect(origin: .zero, size: viewport.size))
    }

    func start(
        parent: Page,
        session: BrowserSession,
        submission: FormNavigation? = nil,
        location: URL? = nil,
        link: FrameLink? = nil,
        reload: Bool = false,
        initialViewport: @autoclosure () -> LayoutViewport?
    ) {
        let destination = submission?.url ?? link?.url ?? location
        guard !closed, !started || destination != nil || reload else { return }
        guard !started || page.confirmUnload(session: session) else { return }
        // A beforeunload listener can remove the frame.
        guard !closed else { return }
        let declared = source.declaredURL(relativeTo: parent.linkBaseURL, inheriting: parent.url)
        let destinationSource: FrameNavigation.Source
        if reload {
            started = true
            let currentURL = page.location.documentURL
            if currentURL.absoluteString == "about:blank" {
                destinationSource = .inline(
                    "",
                    base: page.location.inheritedBaseURL ?? parent.linkBaseURL,
                    policy: parent.framePolicy,
                    navigation: parent.navigationContext,
                    isBlank: true
                )
            } else if currentURL.absoluteString == "about:srcdoc" {
                let html: String
                if case .srcdoc(let value) = source { html = value } else { html = "" }
                destinationSource = .inline(
                    html,
                    base: page.location.inheritedBaseURL ?? parent.linkBaseURL,
                    policy: parent.framePolicy,
                    navigation: parent.navigationContext
                )
            } else {
                destinationSource = .network(page.url)
            }
        } else if let submission, submission.url.hasScheme(.data) {
            started = true
            destinationSource = .submittedData(submission.url, policy: parent.framePolicy)
        } else if let destination {
            started = true
            destinationSource = .network(destination)
        } else if case .external = source, canLoad(declared) {
            // HTML §4.8.5: defer external loading="lazy" iframes while outside the viewport.
            if element.tag == "iframe", element["loading"]?.asciiLowercased == "lazy",
                !isNearViewport(in: parent)
            {
                return
            }
            started = true
            destinationSource = .network(declared)
        } else if case .srcdoc(let html) = source, parent.permitsScripting,
            FrameSandbox.parse(element["sandbox"]).allowsScripts,
            let policy = parent.framePolicy,
            page.document.descendants.contains(where: {
                $0.tag == "script" || $0.tag == "iframe" || ScriptBridge.hasContentHandler($0)
            })
        {
            started = true
            destinationSource = .inline(
                html,
                base: parent.linkBaseURL,
                policy: policy,
                navigation: parent.navigationContext
            )
        } else {
            started = true
            inlineLoad = parent.frameClock()
            return
        }
        let referrer = element["referrerpolicy"].flatMap {
            ReferrerPolicy(rawValue: $0.lowercased())
        }
        let policy = FramePolicy(
            embedderURL: parent.url,
            ancestorURLs: parent.inlineFrameContext.ancestorURLs,
            policy: parent.framePolicy,
            sandbox: element["sandbox"],
            isObject: element.tag == "object",
            referrerPolicy: referrer,
            submission: submission,
            initiator: location == nil && !reload ? nil : page,
            link: link,
            isReload: reload
        )
        let context = Self.context(for: element, parent: parent, replacing: page)
        navigation = FrameNavigation(
            source: destinationSource,
            declaredSource: declared,
            parentEncoding: WebTextEncoding.document(parent.document),
            timingClock: element.tag == "iframe" && destination == nil && !reload
                ? parent.scripts?.performance.clock : nil,
            // Only the element's own data can turn into an image or its fallback content.
            loadsObjectData: element.tag == "object" && destination == nil && !reload,
            allow: element.framePermissions,
            policy: policy,
            context: context,
            session: session,
            scripting: parent.permitsScripting,
            viewport: viewport ?? initialViewport(),
            screen: parent.screenMetrics,
            windowMetrics: parent.windowMetrics,
            windowMetricsFromHost: parent.hasHostWindowMetrics,
            visibility: parent.visibility,
            mediaCapture: parent.mediaCapture,
            permissions: parent.permissions,
            midiDevices: parent.midiDevices,
            now: parent.frameClock
        )
    }

    /// Returns the download when the response was a file instead of a document.
    func finishNavigation(parent: Page, session: BrowserSession) throws -> Download? {
        guard !closed, ready != nil else { return nil }
        let prepared = navigation?.takeResult()
        navigation = nil
        // A file leaves the document in place, along with the load event it still owes.
        switch prepared?.transfer {
        case .download(let download): return download
        case .blocked:
            parent.record(.navigationPolicyRejected)
            return nil
        case .filtered: _ = parent.collapse(element)
        case nil: if prepared != nil { _ = parent.collapse(element, false) }
        }
        inlineLoad = nil
        if let failure = prepared?.failure { parent.record(failure) }
        if element.tag == "object", element.objectRepresentation == .pending {
            image = prepared?.image.flatMap { parent.decodedImage($0, width: nil, crop: true) }
            if image != nil {
                element.objectRepresentation = .image
            } else if prepared?.image != nil || prepared?.transfer != nil || prepared == nil {
                element.objectRepresentation = .fallback
            } else {
                element.objectRepresentation = .document
            }
            parent.startFrameNavigations(using: session)
        }
        if let prepared, let child = prepared.takePage() {
            if let timing = prepared.timing { parent.scripts?.performance.recordResource(timing) }
            page.unload(session: session, replacingWith: child)
            // A listener can remove the frame, which leaves the new document without a place.
            guard !closed else {
                child.close()
                return nil
            }
            page.close()
            page = child
            page.embeddingFrame = self
            page.clipboard = parent.clipboard
            page.activateWindow()
            if case .external = source, prepared.failure == nil { parent.recordFrameVisit(child.url) }
            page.updateScreen(parent.screenMetrics)
            page.setWindowMetrics(parent.windowMetrics, fromHost: parent.hasHostWindowMetrics)
            page.updatePreferences(parent.displayPreferences)
            page.updateFullscreenDisplayMode(parent.isFullscreenDisplayMode)
            page.updateVisibility(hidden: parent.visibility.hidden)
            parent.audio.attachDescendant(page.audio)
            layout = nil
            painted = nil
            scroll = 0
            if let request = child.navigation, navigate(request, parent: parent, session: session) {
                return nil
            }
            // Commit the interactive page now so its timers and script replies
            // can run. Keep the frame load queued until the child's window load.
            if page.isLoadPending {
                inlineLoad = page.frameClock()
                return nil
            }
        }
        let failed = element.tag == "object" && element.objectRepresentation == .fallback
        try element.dispatchEvent(DOMEvent(type: failed ? "error" : "load"))
        return nil
    }

    func updateAfterTask(_ update: Page.TaskUpdate) -> Bool {
        // The current hit map belongs to the visible frame until the next paint.
        return update.applyLayout(to: &layout)
    }

    func resize(to viewport: LayoutViewport) {
        if page.viewportDidResize(
            to: viewport.size,
            scale: viewport.scale,
            scrollbarStyle: viewport.scrollbarStyle
        ) {
            layout = nil
        }
    }

    func updatePreferences(_ values: ClientHintPreferences) {
        if page.updatePreferences(values) { layout = nil }
    }

    func displayList(viewport: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) -> DisplayList {
        paint(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle).displayList
    }

    func paint(viewport: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) -> LayoutResult {
        // A parent script can invalidate the child's geometry without running
        // a child task. Never republish that stale tree on the next paint.
        if let layout, page.clientGeometry?.hasPresentedLayout == true {
            layout.resize(to: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        } else {
            layout = page.makeLayout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        }
        self.viewport = LayoutViewport(size: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        guard let layout else { preconditionFailure("inline frame layout was not created") }
        let contentHeight = layout.contentHeight
        scroll = min(
            max(0, page.takeRequestedScroll(in: layout) ?? scroll),
            max(0, contentHeight - viewport.height)
        )
        let result = layout.paintEmbedded(scroll: scroll)
        painted = result
        return result
    }

    func scroll(by delta: Double) -> Bool {
        guard let painted, let viewport else { return false }
        let previous = scroll
        scroll = min(max(0, scroll + delta), max(0, painted.contentHeight - viewport.size.height))
        return scroll != previous
    }

    func stopLoading() {
        navigation = nil
        inlineLoad = nil
        page.stopDocumentLoading()
    }

    func close(removed: Bool = false) {
        guard !closed else { return }
        navigation = nil
        inlineLoad = nil
        if removed { page.leaveFrameTree() } else { page.close() }
        layout = nil
        painted = nil
        closed = true
    }

    deinit { close() }
}

extension Page {
    package var inlineFrameCount: Int { inlineFrames.count }

    /// The provisional document can paint local styles before embedding
    /// policies exist. Scripted srcdoc uses the navigation path once they do.
    func prepareInlineFrameDocument(inheriting parent: Page, element: Node) {
        forcedLayoutTrace = parent.forcedLayoutTrace
        installClientGeometry(viewport: nil)
        clientGeometry?.measureInitialViewport = { [weak self, weak parent, weak element] in
            guard let self, let element,
                let viewport = parent?.clientGeometry?.frameViewports()[ObjectIdentifier(element)]
            else { return }
            _ = viewportDidResize(
                to: viewport.size,
                scale: viewport.scale,
                scrollbarStyle: viewport.scrollbarStyle
            )
        }
        let elements = document.descendants
        authorSheets.begin(elements)
        for element in elements where element.tag == "style" {
            authorSheets.activate(element)
        }
        // Initial about:blank and scriptless srcdoc may never install a bridge.
        // They still have an inherited fetch client, including container policy.
        guard let creator = parent.scripts?.policy ?? parent.framePolicy,
            !inlineFrameContext.sandboxedOrigin
        else { return }
        var policy = creator.inheritedByFrame(ancestors: inlineFrameContext.ancestorURLs)
        policy.blobURLs = creator.blobURLs.peer()
        policy.network = creator.network?.nested()
        if let network = policy.network {
            let container = network.clientHints.policy?.container(allow: element.framePermissions, src: url)
            network.clientHints.policy = ClientHintPolicy(origin: windowDocument.origin, container: container)
        }
        for node in elements where node.tag == "meta" { policy.applyParserPolicy(node) }
        baseHref = elements.firstBaseHref
        inheritFramePolicy(policy, from: parent, element: element)
    }

    func activateWindow() {
        windowDocument.activate(at: frameClock())
    }

    func closeInlineFrames() {
        document.didRemoveSubtree = nil
        plannedSubmissions.removeAll()
        for child in inlineFrames.values { child.close() }
        inlineFrames.removeAll()
        windowDocument.frames = []
    }

    /// HTML §7.3.1.6. Removing a frame ends its document, but same-origin scripts that saved its
    /// window or objects keep them.
    func leaveFrameTree() {
        for frame in inlineFrames.values { frame.close(removed: true) }
        let parent = embeddingFrame?.parent
        var root = parent
        while let next = root?.embeddingFrame?.parent { root = next }
        var pending = [root].compactMap { $0 }
        var views: [WindowProxy] = []
        while let page = pending.popLast() {
            guard page !== self else { continue }
            pending += page.inlineFrames.values.map(\.page)
            guard page.windowDocument.origin == windowDocument.origin, let realm = page.windowRealm,
                let view = realm.releaseProxy(for: windowDocument.window)
            else { continue }
            views.append(view)
            // A script can read the window for the first time after the removal.
            if windowRealm == nil, let session = realm.frames?.session {
                _ = try? ensureWindowRealm(using: session)
            }
        }
        parent?.detachedFrames.union(detachedFrames)
        guard let realm = windowRealm, !views.isEmpty || realm.hold != nil else { return close() }
        let hold = realm.shareHold()
        hold.page = self
        for view in views { view.hold = hold }
        parent?.detachedFrames.add(self)
        detach()
        parent?.windowRealm?.context.countAllocations(of: realm.context)
    }

    /// Regular moves disconnect frames, even when reinserted in the same task.
    /// Atomic moves do not run the DOM removal steps. Check shadow hosts too.
    private func retireFrames(in subtree: Node) {
        guard subtree.isElement else { return }
        inlineFrames.removeValue(forKey: ObjectIdentifier(subtree))?.close(removed: true)
        guard subtree.shadowRoot != nil || subtree.children.contains(where: { $0.isElement }) else { return }
        for (id, frame) in inlineFrames where subtree.isHostIncludingInclusiveAncestor(of: frame.element) {
            inlineFrames.removeValue(forKey: id)?.close(removed: true)
        }
    }

    func synchronizeInlineFrames(in elements: [Node]) {
        var frames: [Node] = []
        func collect(_ node: Node) {
            guard node.namespace == .html,
                node.tag == "iframe" || node.tag == "frame" || node.tag == "object"
            else { return }
            var ancestor = node.parent
            while let current = ancestor {
                if current.tag == "object", current.objectRepresentation != .fallback,
                    current.objectRepresentation != .local
                {
                    return
                }
                ancestor = current.parent
            }
            if node.tag == "object" {
                guard let data = node["data"], !data.isEmpty,
                    let url = URL(string: data, relativeTo: linkBaseURL), url.isWebAddress
                else {
                    node.objectRepresentation = .local
                    return
                }
                if inlineFrames[ObjectIdentifier(node)]?.source != InlineFrameSource(node) {
                    node.objectRepresentation = .pending
                }
            }
            frames.append(node)
        }
        for element in elements {
            collect(element)
            if let shadow = element.shadowRoot {
                Node.forEachShadowIncluding([shadow], collect)
            }
        }
        if frames.isEmpty {
            document.didRemoveSubtree = nil
        } else if document.didRemoveSubtree == nil {
            document.didRemoveSubtree = { [weak self] in self?.retireFrames(in: $0) }
        }
        let active = Set(frames.map(ObjectIdentifier.init))
        let stale = inlineFrames.keys.filter { !active.contains($0) }
        for id in stale {
            inlineFrames.removeValue(forKey: id)?.close(removed: true)
        }
        lazy var inheritedBaseURL = linkBaseURL
        for frame in frames {
            let id = ObjectIdentifier(frame)
            let source = InlineFrameSource(frame)
            guard inlineFrames[id]?.source != source else { continue }
            let existing = inlineFrames.removeValue(forKey: id)
            existing?.close()
            inlineFrames[id] = InlineFrameDocument(
                source: source,
                element: frame,
                parent: self,
                inheritedBaseURL: inheritedBaseURL,
                replacing: existing?.page
            )
        }
        windowDocument.frames = frames.compactMap {
            guard let frame = inlineFrames[ObjectIdentifier($0)], frame.hasWindow else { return nil }
            return frame.page.windowDocument.window
        }
    }

    func startFrameNavigations(using session: BrowserSession) {
        synchronizeDocument()
        let submissions = takeFrameSubmissions()
        // Only new external navigations need a measurement. Share one reflow
        // across every frame starting in this turn.
        lazy var viewports = clientGeometry?.frameViewports()
        for (id, child) in inlineFrames {
            child.start(
                parent: self,
                session: session,
                submission: submissions[id],
                initialViewport: viewports?[id]
            )
        }
    }

    package func inputRegions(in result: LayoutResult) -> [DocumentHitRegion] {
        // CSSOM View §6. The root element takes every point that no box covers.
        let viewport = result.displayList.size.rect
        let root = DocumentHitRegion(
            documentID: ObjectIdentifier(document),
            nodeID: rootElementID,
            focusID: nil,
            rect: viewport,
            viewportOrigin: .zero,
            linkBase: nil,
            boundary: nil,
            containingFrameBoundaries: []
        )
        return [root] + interactionRegions(in: result, origin: .zero, clip: viewport)
    }

    package func documentViewports(in result: LayoutResult) -> [DocumentViewport] {
        viewports(in: result, origin: .zero, clip: result.displayList.size.rect)
    }

    package func compositedListBoxes(in result: LayoutResult) -> [ListBoxSnapshot] {
        var boxes = result.listBoxes
        for element in result.embeddedViewportOrder {
            guard let viewport = result.embeddedViewports[element], let frame = inlineFrames[element],
                let child = frame.paintedResult
            else { continue }
            for var box in frame.page.compositedListBoxes(in: child) {
                box.rect = box.rect.offsetBy(dx: viewport.minX, dy: viewport.minY)
                boxes.append(box)
            }
        }
        return boxes
    }

    package func compositedFocusTargets(in result: LayoutResult) -> (
        focus: [FocusTarget], programmatic: [FocusTarget],
        documentOwners: [ObjectIdentifier: ObjectIdentifier]
    ) {
        if result.embeddedViewports.isEmpty {
            let documentID = ObjectIdentifier(document)
            var documentOwners: [ObjectIdentifier: ObjectIdentifier] = [:]
            documentOwners.reserveCapacity(result.programmaticFocusTargets.count)
            for target in result.programmaticFocusTargets {
                documentOwners[target.id] = documentID
            }
            return (result.focusTargets, result.programmaticFocusTargets, documentOwners)
        }
        var focus: [FocusTarget] = []
        var programmatic: [FocusTarget] = []
        var documentOwners: [ObjectIdentifier: ObjectIdentifier] = [:]
        visitFocusTargets(in: result, order: \.focusTargets, origin: .zero) { target, _ in
            focus.append(target)
        }
        visitFocusTargets(in: result, order: \.programmaticFocusTargets, origin: .zero) { target, owner in
            programmatic.append(target)
            documentOwners[target.id] = owner
        }
        return (focus, programmatic, documentOwners)
    }

    /// Chain a wheel event through enclosing elements and child viewports before
    /// letting the window scroll. A sibling frame must never consume the event.
    package func scroll(
        in documentID: ObjectIdentifier,
        at nodeID: ObjectIdentifier?,
        by delta: CGVector,
        layout: LayoutEngine?
    ) -> CGVector {
        scrollWithinDocument(documentID, at: nodeID, by: delta, layout: layout) ?? delta
    }

    private func scrollWithinDocument(
        _ documentID: ObjectIdentifier,
        at nodeID: ObjectIdentifier?,
        by delta: CGVector,
        layout: LayoutEngine?
    ) -> CGVector? {
        if ObjectIdentifier(document) == documentID {
            guard let nodeID else { return delta }
            return layout?.scroll(at: nodeID, by: delta) ?? delta
        }
        for (id, frame) in inlineFrames {
            if var remaining = frame.page.scrollWithinDocument(
                documentID,
                at: nodeID,
                by: delta,
                layout: frame.layout
            ) {
                if remaining.dy != 0, frame.scroll(by: remaining.dy) { remaining.dy = 0 }
                let contains = frame.layout?.containsOverscroll ?? (x: false, y: false)
                if contains.x { remaining.dx = 0 }
                if contains.y { remaining.dy = 0 }
                return layout?.scroll(at: id, by: remaining) ?? remaining
            }
        }
        return nil
    }

    /// Unwind the embedding chain in local CSS pixels, starting in the focused document.
    package func reveal(_ id: ObjectIdentifier, in result: LayoutResult, layout: LayoutEngine)
        -> RevealedArea?
    {
        if let target = result.programmaticFocusTargets.first(where: { $0.id == id }) {
            return RevealedArea(
                rect: layout.reveal(id, rect: layout.area(of: id, rect: target.bounds)),
                isFixed: layout.isFixedToViewport(id)
            )
        }
        for (element, viewport) in result.embeddedViewports {
            guard let frame = inlineFrames[element], let child = frame.paintedResult,
                let childLayout = frame.layout,
                let area = frame.page.reveal(id, in: child, layout: childLayout)
            else { continue }
            let previous = frame.scroll
            _ = frame.scroll(by: area.scrollDistance(in: childLayout.scrollArea(of: viewport.size)))
            let rect = area.rect.offsetBy(dx: viewport.minX, dy: viewport.minY - (frame.scroll - previous))
            return RevealedArea(
                rect: layout.reveal(element, rect: rect),
                isFixed: layout.isFixedToViewport(element)
            )
        }
        return nil
    }

    private var rootElementID: ObjectIdentifier? {
        guard let root = document.children.first(where: \.isElement), !root.excludedFromInteraction else {
            return nil
        }
        return ObjectIdentifier(root)
    }

    private func interactionRegions(
        in result: LayoutResult,
        origin: CGPoint,
        clip: CGRect,
        containingFrameBoundaries: [DocumentHitRegion.Boundary] = []
    ) -> [DocumentHitRegion] {
        var regions: [DocumentHitRegion] = []
        lazy var base = linkBaseURL
        lazy var videos = Dictionary(
            document.flatTreeDescendants.filter(\.hasNativeVideoControls).map { (ObjectIdentifier($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for region in result.hitRegions {
            let rect = region.rect.offsetBy(dx: origin.x, dy: origin.y).intersection(clip)
            guard !rect.isEmpty else { continue }
            let boundary = DocumentHitRegion.Boundary(region: region, origin: origin)
            regions.append(
                DocumentHitRegion(
                    documentID: ObjectIdentifier(document),
                    nodeID: region.nodeID,
                    focusID: region.focusID,
                    rect: rect,
                    viewportOrigin: origin,
                    linkBase: region.linkHref == nil ? nil : base,
                    boundary: boundary,
                    containingFrameBoundaries: containingFrameBoundaries,
                    hidesCursor: region.isVideo
                        && videos[region.nodeID].map { scripts?.video.hidesCursor(over: $0) == true } == true
                )
            )
            // Insert child hits where the child display list was painted, so a
            // later parent overlay can win the same hit test as it does in paint.
            guard region.containsEmbeddedContent, let viewport = result.embeddedViewports[region.nodeID],
                let frame = inlineFrames[region.nodeID], let child = frame.paintedResult
            else { continue }
            let childOrigin = viewport.origin.translated(by: origin)
            let childBoundaries = containingFrameBoundaries + [boundary]
            regions.append(
                DocumentHitRegion(
                    documentID: ObjectIdentifier(frame.page.document),
                    nodeID: frame.page.rootElementID,
                    focusID: nil,
                    rect: rect,
                    viewportOrigin: childOrigin,
                    linkBase: nil,
                    boundary: nil,
                    containingFrameBoundaries: childBoundaries
                )
            )
            regions.append(
                contentsOf: frame.page.interactionRegions(
                    in: child,
                    origin: childOrigin,
                    clip: rect,
                    containingFrameBoundaries: childBoundaries
                )
            )
        }
        return regions
    }

    private func viewports(in result: LayoutResult, origin: CGPoint, clip: CGRect) -> [DocumentViewport] {
        result.embeddedViewportOrder.flatMap { id -> [DocumentViewport] in
            guard let viewport = result.embeddedViewports[id] else { return [] }
            guard let frame = inlineFrames[id], let child = frame.paintedResult else { return [] }
            let rect = viewport.offsetBy(dx: origin.x, dy: origin.y).intersection(clip)
            guard !rect.isEmpty else { return [] }
            let childOrigin = viewport.origin.translated(by: origin)
            return [DocumentViewport(documentID: ObjectIdentifier(frame.page.document), rect: rect)]
                + frame.page.viewports(in: child, origin: childOrigin, clip: rect)
        }
    }

    // Layout supplies both tabindex order and tree order per document. In each
    // walk an iframe is a placeholder for its child, never an extra Tab stop.
    private func visitFocusTargets(
        in result: LayoutResult,
        order: KeyPath<LayoutResult, [FocusTarget]>,
        origin: CGPoint,
        clip: CGRect? = nil,
        _ visit: (FocusTarget, ObjectIdentifier) -> Void
    ) {
        let documentID = ObjectIdentifier(document)
        for target in result[keyPath: order] {
            if let viewport = result.embeddedViewports[target.id] {
                guard let frame = inlineFrames[target.id], let child = frame.paintedResult else { continue }
                let visible = target.scrollClip?.intersection(viewport) ?? viewport
                let bounds = visible.offsetBy(dx: origin.x, dy: origin.y)
                frame.page.visitFocusTargets(
                    in: child,
                    order: order,
                    origin: viewport.origin.translated(by: origin),
                    clip: clip?.intersection(bounds) ?? bounds,
                    visit
                )
            } else if let clip {
                visit(target.offset(by: origin, clippedTo: clip), documentID)
            } else {
                visit(target, documentID)
            }
        }
    }

}

extension InlineFrameDocument {
    fileprivate var paintedResult: LayoutResult? { painted }
}

extension CGSize {
    fileprivate var rect: CGRect { CGRect(origin: .zero, size: self) }
}

extension CGPoint {
    fileprivate func translated(by point: CGPoint) -> CGPoint { CGPoint(x: x + point.x, y: y + point.y) }
}
