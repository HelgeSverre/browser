import Foundation
import Graphics
import Layout

/// Limits are shared by a top-level document and every inline descendant.
final class InlineFrameBudget {
    static let maximumDepth = 8
    static let maximumDocuments = 32
    static let maximumSourceBytes = 1_048_576

    private var documents = 0
    private var sourceBytes = 0

    func reserve(bytes: Int) -> Bool {
        guard documents < Self.maximumDocuments, bytes <= Self.maximumSourceBytes - sourceBytes else {
            return false
        }
        documents += 1
        sourceBytes += bytes
        return true
    }

    func release(bytes: Int) {
        documents = max(0, documents - 1)
        sourceBytes = max(0, sourceBytes - bytes)
    }
}

struct InlineFrameContext {
    let budget: InlineFrameBudget
    let depth: Int

    static var root: Self { Self(budget: InlineFrameBudget(), depth: 0) }

    func descendant() -> Self? {
        guard depth < InlineFrameBudget.maximumDepth else { return nil }
        return Self(budget: budget, depth: depth + 1)
    }
}

final class InlineFrameDocument {
    let source: String
    let sourceBytes: Int
    let page: Page
    private let budget: InlineFrameBudget
    private var layout: LayoutEngine?
    private var painted: LayoutResult?
    private var viewport: CGSize = .zero
    private var scroll = 0.0
    private var closed = false

    init?(source: String, parent: Page, context: InlineFrameContext) {
        guard let childContext = context.descendant() else { return nil }
        let sourceBytes = source.utf8.count
        guard childContext.budget.reserve(bytes: sourceBytes) else { return nil }
        self.source = source
        self.sourceBytes = sourceBytes
        budget = childContext.budget
        page = Page(
            html: source,
            url: parent.url,
            scripting: false,
            navigationContext: parent.navigationContext,
            inlineFrameContext: childContext
        )
        page.prepareInlineFrameDocument()
    }

    func displayList(viewport: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) -> DisplayList {
        paint(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle).displayList
    }

    func paint(viewport: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) -> LayoutResult {
        if let layout {
            _ = page.viewportDidResize(to: viewport.width)
            layout.resize(to: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        } else {
            layout = page.makeLayout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        }
        self.viewport = viewport
        guard let layout else { preconditionFailure("inline frame layout was not created") }
        let contentHeight = layout.contentHeight
        scroll = min(max(0, scroll), max(0, contentHeight - viewport.height))
        let result = layout.paint(scroll: scroll)
        painted = result
        return result
    }

    func scroll(by delta: Double) -> Bool {
        guard let painted else { return false }
        let previous = scroll
        scroll = min(max(0, scroll + delta), max(0, painted.contentHeight - viewport.height))
        return scroll != previous
    }

    func close() {
        guard !closed else { return }
        closed = true
        page.close()
        layout = nil
        painted = nil
        budget.release(bytes: sourceBytes)
    }

    deinit { close() }
}

extension Page {
    package var inlineFrameCount: Int { inlineFrames.count }

    /// Inline documents deliberately activate only local style elements. They
    /// never fetch resources or run scripts before embedding policies exist.
    func prepareInlineFrameDocument() {
        let elements = document.descendants
        authorSheets.begin(elements)
        for element in elements where element.tag == "style" {
            authorSheets.activate(element)
        }
    }

    func closeInlineFrames() {
        for child in inlineFrames.values { child.close() }
        inlineFrames.removeAll()
    }

    func synchronizeInlineFrames() {
        let frames = document.descendants.filter { $0.tag == "iframe" }
        let active = Set(frames.map(ObjectIdentifier.init))
        let stale = inlineFrames.keys.filter { !active.contains($0) }
        for id in stale {
            inlineFrames.removeValue(forKey: id)?.close()
        }
        for frame in frames {
            let id = ObjectIdentifier(frame)
            // Until iframe navigation policies are implemented, srcdoc wins and
            // every other source exposes the initial empty document.
            let source = frame["srcdoc"] ?? ""
            guard inlineFrames[id]?.source != source else { continue }
            inlineFrames.removeValue(forKey: id)?.close()
            if let child = InlineFrameDocument(source: source, parent: self, context: inlineFrameContext) {
                inlineFrames[id] = child
            }
        }
    }

    package func inputRegions(in result: LayoutResult) -> [DocumentHitRegion] {
        interactionRegions(in: result, origin: .zero, clip: result.displayList.size.rect)
    }

    package func documentViewports(in result: LayoutResult) -> [DocumentViewport] {
        viewports(in: result, origin: .zero, clip: result.displayList.size.rect)
    }

    package func compositedFocusTargets(in result: LayoutResult) -> (
        focus: [FocusTarget], programmatic: [FocusTarget]
    ) {
        let targets = focusTargets(in: result, origin: .zero)
        let programmatic = targets.map(\.target)
        let focus = targets.filter(\.eligible).map(\.target).sorted { lhs, rhs in
            let lhsIndex = lhs.tabIndex ?? 0
            let rhsIndex = rhs.tabIndex ?? 0
            if lhsIndex == 0 || rhsIndex == 0 { return lhsIndex > rhsIndex }
            return lhsIndex < rhsIndex
        }
        return (focus, programmatic)
    }

    package func documentID(forFocusTarget id: ObjectIdentifier) -> ObjectIdentifier? {
        if document.descendants.contains(where: { ObjectIdentifier($0) == id }) {
            return ObjectIdentifier(document)
        }
        return inlineFrames.values.lazy.compactMap { $0.page.documentID(forFocusTarget: id) }.first
    }

    package func scrollInlineDocument(_ documentID: ObjectIdentifier, by delta: Double) -> Bool {
        for frame in inlineFrames.values {
            if ObjectIdentifier(frame.page.document) == documentID { return frame.scroll(by: delta) }
            if frame.page.scrollInlineDocument(documentID, by: delta) { return true }
        }
        return false
    }

    private func interactionRegions(
        in result: LayoutResult,
        origin: CGPoint,
        clip: CGRect
    ) -> [DocumentHitRegion] {
        var regions = result.hitRegions.compactMap { region -> DocumentHitRegion? in
            let rect = region.rect.offsetBy(dx: origin.x, dy: origin.y).intersection(clip)
            guard !rect.isEmpty else { return nil }
            return DocumentHitRegion(
                documentID: ObjectIdentifier(document),
                nodeID: region.nodeID,
                focusID: region.focusID,
                rect: rect,
                viewportOrigin: origin,
                cursor: region.cursor
            )
        }
        for id in result.embeddedViewportOrder {
            guard let viewport = result.embeddedViewports[id] else { continue }
            guard let frame = inlineFrames[id], let child = frame.paintedResult else { continue }
            let rect = viewport.offsetBy(dx: origin.x, dy: origin.y).intersection(clip)
            guard !rect.isEmpty else { continue }
            let childOrigin = viewport.origin.translated(by: origin)
            regions.append(
                DocumentHitRegion(
                    documentID: ObjectIdentifier(frame.page.document),
                    nodeID: nil,
                    focusID: nil,
                    rect: rect,
                    viewportOrigin: childOrigin,
                    cursor: "auto"
                )
            )
            regions.append(
                contentsOf: frame.page.interactionRegions(in: child, origin: childOrigin, clip: rect)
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

    private func focusTargets(in result: LayoutResult, origin: CGPoint) -> [(
        target: FocusTarget, eligible: Bool
    )] {
        let programmatic = Dictionary(
            uniqueKeysWithValues: result.programmaticFocusTargets.map { ($0.id, $0) }
        )
        let eligible = Set(result.focusTargets.map(\.id))
        var targets: [(target: FocusTarget, eligible: Bool)] = []
        for node in document.descendants {
            let id = ObjectIdentifier(node)
            if node.tag == "iframe", let frame = inlineFrames[id], let child = frame.paintedResult,
                let viewport = result.embeddedViewports[id]
            {
                targets.append(
                    contentsOf: frame.page.focusTargets(
                        in: child,
                        origin: viewport.origin.translated(by: origin)
                    )
                )
            } else if let target = programmatic[id] {
                targets.append((translated(target, by: origin), eligible.contains(id)))
            }
        }
        return targets
    }

    private func translated(_ target: FocusTarget, by origin: CGPoint) -> FocusTarget {
        FocusTarget(
            id: target.id,
            href: target.href,
            target: target.target,
            rects: target.rects.map { $0.offsetBy(dx: origin.x, dy: origin.y) },
            tabIndex: target.tabIndex
        )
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
