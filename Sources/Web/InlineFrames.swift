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
        } else if let srcdoc = element["srcdoc"] {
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

    func owner(of node: Node) -> Page? {
        guard let document = node.nodeDocument else { return nil }
        return find { $0.document === document }
    }

    func resolve(_ document: WindowDocument) -> Page? {
        guard page?.windowDocument.window.resolve(document.window) === document else { return nil }
        return find { $0.windowDocument === document }
    }

    private func find(_ matches: (Page) -> Bool) -> Page? {
        guard let page else { return nil }
        if matches(page) { return page }
        var root = page
        while let parent = root.embeddingFrame?.parent { root = parent }
        var pending = [root]
        while let current = pending.popLast() {
            if matches(current) {
                return current.windowDocument.origin == page.windowDocument.origin ? current : nil
            }
            for frame in current.inlineFrames.values { pending.append(frame.page) }
        }
        return nil
    }

    func realm(for document: WindowDocument) throws -> ScriptBridge? {
        try resolve(document)?.scriptRealm(using: session)
    }
}

extension Page {
    var frameElement: Node? {
        guard let frame = embeddingFrame, frame.page === self,
            let parent = frame.parent, parent.windowDocument.origin == windowDocument.origin
        else { return nil }
        return frame.element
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

    private static func context(for element: Node, parent: Page, window: WindowIdentity?)
        -> InlineFrameContext
    {
        let sandbox = FrameSandbox.parse(element["sandbox"])
        var context = parent.inlineFrameContext.descendant(
            embeddedBy: parent.url,
            sandboxedOrigin: parent.sandboxedOrigin || !sandbox.preservesOrigin,
            allowsForms: parent.permitsForms && sandbox.allowsForms,
            name: element["name"] ?? "",
            sessionStorage: parent.sessionStorage
        )
        context.window = window ?? WindowIdentity(embedder: parent.windowDocument)
        return context
    }

    init(
        source: InlineFrameSource,
        element: Node,
        parent: Page,
        inheritedBaseURL: URL,
        window: WindowIdentity?
    ) {
        let context = Self.context(for: element, parent: parent, window: window)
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
            initialBlank: markup == nil
        )
        page.embeddingFrame = self
        page.mediaCapture = parent.mediaCapture
        page.activateWindow()
        page.updatePreferences(parent.displayPreferences)
        page.prepareInlineFrameDocument(inheriting: parent, element: element)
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
        case .reload, .traverse: return false
        }
        return true
    }

    func start(
        parent: Page,
        session: BrowserSession,
        submission: FormNavigation? = nil,
        location: URL? = nil,
        initialViewport: @autoclosure () -> LayoutViewport?
    ) {
        guard !closed, !started || submission != nil || location != nil else { return }
        started = true
        let declared = source.declaredURL(relativeTo: parent.linkBaseURL, inheriting: parent.url)
        let destinationSource: FrameNavigation.Source
        if let destination = submission?.url ?? location {
            inlineLoad = nil
            destinationSource = .network(destination)
        } else if case .external = source, canLoad(declared) {
            destinationSource = .network(declared)
        } else if case .srcdoc(let html) = source, parent.permitsScripting,
            FrameSandbox.parse(element["sandbox"]).allowsScripts,
            let policy = parent.framePolicy,
            page.document.descendants.contains(where: {
                $0.tag == "script" || $0.tag == "iframe" || ScriptBridge.hasContentHandler($0)
            })
        {
            destinationSource = .inline(
                html,
                base: parent.linkBaseURL,
                policy: policy,
                navigation: parent.navigationContext
            )
        } else {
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
            initiator: location == nil ? nil : page
        )
        navigation = FrameNavigation(
            source: destinationSource,
            declaredSource: declared,
            timingClock: element.tag == "iframe" && submission == nil && location == nil
                ? parent.scripts?.performance.clock : nil,
            isObject: element.tag == "object",
            allow: element["allow"],
            policy: policy,
            context: Self.context(for: element, parent: parent, window: page.windowDocument.window),
            session: session,
            scripting: parent.permitsScripting,
            viewport: viewport ?? initialViewport(),
            screen: parent.screenMetrics,
            visibility: parent.visibility,
            mediaCapture: parent.mediaCapture,
            now: parent.frameClock
        )
    }

    func finishNavigation(parent: Page, session: BrowserSession) throws {
        guard !closed, ready != nil else { return }
        let prepared = navigation?.takeResult()
        navigation = nil
        inlineLoad = nil
        if element.tag == "object", element.objectRepresentation == .pending {
            image = prepared?.image.flatMap { parent.decodedImage($0, width: nil, crop: true) }
            if image != nil {
                element.objectRepresentation = .image
            } else if prepared?.image != nil || prepared == nil {
                element.objectRepresentation = .fallback
            } else {
                element.objectRepresentation = .document
            }
            parent.startFrameNavigations(using: session)
        }
        if let prepared, let child = prepared.takePage() {
            if let timing = prepared.timing { parent.scripts?.performance.recordResource(timing) }
            page.close()
            page = child
            page.embeddingFrame = self
            page.clipboard = parent.clipboard
            page.activateWindow()
            if case .external = source { parent.recordFrameVisit(child.url) }
            page.updateScreen(parent.screenMetrics)
            page.updatePreferences(parent.displayPreferences)
            page.updateVisibility(hidden: parent.visibility.hidden)
            layout = nil
            painted = nil
            scroll = 0
            if let request = child.navigation, navigate(request, parent: parent, session: session) { return }
            // Commit the interactive page now so its timers and script replies
            // can run. Keep the frame load queued until the child's window load.
            if page.isLoadPending {
                inlineLoad = page.frameClock()
                return
            }
        }
        let failed = element.tag == "object" && element.objectRepresentation == .fallback
        try element.dispatchEvent(DOMEvent(type: failed ? "error" : "load"))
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

    func close() {
        guard !closed else { return }
        navigation = nil
        inlineLoad = nil
        page.close()
        layout = nil
        painted = nil
        closed = true
    }

    deinit { close() }
}

/// Frame teardown happens at removal, including the removal step of an
/// insertion. A later connectivity check would miss moves within one document.
private final class FrameRemovals: DOMMutationObserver {
    weak var page: Page?

    init(page: Page) { self.page = page }

    func registerTransientMutationNode(_ node: Node) {
        node.removeTransientMutationRegistrations(for: self)
    }

    func enqueueMutation(_ mutation: DOMMutation) {
        guard let page, !mutation.isAtomicMove, !mutation.removedNodes.isEmpty else { return }
        for (id, frame) in page.inlineFrames
        where mutation.removedNodes.contains(where: { $0.isHostIncludingInclusiveAncestor(of: frame.element) }
        ) {
            page.inlineFrames.removeValue(forKey: id)?.close()
        }
    }
}

extension Page {
    package var inlineFrameCount: Int { inlineFrames.count }

    /// The provisional document can paint local styles before embedding
    /// policies exist. Scripted srcdoc uses the navigation path once they do.
    func prepareInlineFrameDocument(inheriting parent: Page, element: Node) {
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
        policy.blobURLs = creator.blobURLs
        policy.network = creator.network?.snapshot()
        if let network = policy.network {
            let container = network.clientHints.policy?.container(allow: element["allow"], src: url)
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
        for registration in frameRemovalRegistrations.values {
            registration.target?.removeMutationRegistration(registration)
        }
        frameRemovalRegistrations.removeAll()
        plannedSubmissions.removeAll()
        for child in inlineFrames.values { child.close() }
        inlineFrames.removeAll()
        windowDocument.frames = []
    }

    /// MutationObserver subtree registrations end at shadow boundaries. Watch
    /// each containing root up to the document so moving a frame or any of
    /// its hosts retires the old browsing context before reinsertion.
    private func observeFrameRemovals(_ frames: [Node]) {
        var roots = Set<ObjectIdentifier>()
        for frame in frames {
            var node: Node? = frame
            while let root = node?.root(composed: false) {
                let id = ObjectIdentifier(root)
                guard roots.insert(id).inserted else { break }
                if frameRemovalRegistrations[id]?.target !== root {
                    frameRemovalRegistrations[id] =
                        root.observeMutations(
                            FrameRemovals(page: self),
                            options: .init(childList: true, subtree: true)
                        ).registration
                }
                node = root.documentFragmentHost
            }
        }
        for (id, registration) in frameRemovalRegistrations where !roots.contains(id) {
            registration.target?.removeMutationRegistration(registration)
            frameRemovalRegistrations.removeValue(forKey: id)
        }
    }

    func synchronizeInlineFrames(in elements: [Node]) {
        var frames: [Node] = []
        func collect(_ node: Node) {
            guard node.namespace == .html, node.tag == "iframe" || node.tag == "object" else { return }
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
        observeFrameRemovals(frames)
        let active = Set(frames.map(ObjectIdentifier.init))
        let stale = inlineFrames.keys.filter { !active.contains($0) }
        for id in stale {
            inlineFrames.removeValue(forKey: id)?.close()
        }
        lazy var inheritedBaseURL = linkBaseURL
        for frame in frames {
            let id = ObjectIdentifier(frame)
            let source = InlineFrameSource(frame)
            guard inlineFrames[id]?.source != source else { continue }
            let identity = inlineFrames[id]?.page.windowDocument.window
            inlineFrames.removeValue(forKey: id)?.close()
            inlineFrames[id] = InlineFrameDocument(
                source: source,
                element: frame,
                parent: self,
                inheritedBaseURL: inheritedBaseURL,
                window: identity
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
        interactionRegions(in: result, origin: .zero, clip: result.displayList.size.rect)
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
                return layout?.scroll(at: id, by: remaining) ?? remaining
            }
        }
        return nil
    }

    /// Unwind the embedding chain in local CSS pixels, starting in the focused document.
    package func reveal(_ id: ObjectIdentifier, in result: LayoutResult, layout: LayoutEngine) -> CGRect? {
        if let target = result.programmaticFocusTargets.first(where: { $0.id == id }) {
            return layout.reveal(id, rect: target.bounds)
        }
        for (element, viewport) in result.embeddedViewports {
            guard let frame = inlineFrames[element], let child = frame.paintedResult,
                let childLayout = frame.layout,
                var rect = frame.page.reveal(id, in: child, layout: childLayout)
            else { continue }
            let previous = frame.scroll
            _ = frame.scroll(by: rect.verticalRevealOffset(in: viewport.size.rect))
            rect = rect.offsetBy(dx: viewport.minX, dy: viewport.minY - (frame.scroll - previous))
            return layout.reveal(element, rect: rect)
        }
        return nil
    }

    private func interactionRegions(
        in result: LayoutResult,
        origin: CGPoint,
        clip: CGRect,
        containingFrameBoundaries: [DocumentHitRegion.Boundary] = []
    ) -> [DocumentHitRegion] {
        var regions: [DocumentHitRegion] = []
        lazy var base = linkBaseURL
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
                    containingFrameBoundaries: containingFrameBoundaries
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
                    nodeID: nil,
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
