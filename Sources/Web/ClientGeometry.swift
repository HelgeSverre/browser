import DOM
import Foundation
import Graphics
import Layout

/// Keep the viewport, but don't prolong the lifetime of a paint tree. A document
/// that never reads geometry never indexes boxes or triggers a reflow here.
final class ClientGeometry {
    private weak var layout: LayoutEngine?
    var hasPresentedLayout: Bool { layout != nil }
    var hasCurrentLayout: Bool { layout != nil || measurement != nil }

    func ensureLayout() {
        _ = currentLayout()
    }
    func usesStyleAttribute(_ name: String) -> Bool {
        layout?.usesStyleAttribute(name) ?? true
    }
    private var measurement: LayoutEngine?
    private var textChange: (parent: Node, previous: [Node])?
    private(set) var viewport: LayoutViewport?
    private var boxes: [ObjectIdentifier: ClientBox]?
    var didScroll: ((Node?) -> Void)?
    private var requestedScroll: Double?
    weak var resizeObservers: ResizeObservers?
    private let rebuild: (LayoutViewport) -> LayoutEngine?

    init(viewport: LayoutViewport?, rebuild: @escaping (LayoutViewport) -> LayoutEngine?) {
        self.viewport = viewport
        self.rebuild = rebuild
    }

    /// Media-query listeners may synchronously measure before the next paint.
    func resize(to size: CGSize, scale: Double, scrollbarStyle: ScrollbarStyle) {
        let next = LayoutViewport(
            size: size,
            scroll: viewport?.scroll ?? 0,
            scale: scale,
            scrollbarStyle: scrollbarStyle
        )
        guard viewport != next else { return }
        viewport = next
        invalidate()
    }

    func didPresent(_ layout: LayoutEngine, viewport: LayoutViewport) {
        let previous = self.viewport?.scroll
        measurement = nil
        textChange = nil
        self.layout = layout
        self.viewport = viewport
        boxes = nil
        if let previous, previous != viewport.scroll { didScroll?(nil) }
        resizeObservers?.presented(layout)
    }

    func invalidate(changingChildrenOf parent: Node? = nil, previous: [Node]? = nil) {
        layout = nil
        boxes = nil
        resizeObservers?.invalidated = true
        // Only a provisional layout can be reflowed in place. Remember the
        // original children across textContent writes and detached insertions.
        if let parent, measurement != nil {
            if textChange?.parent === parent { return }
            if textChange == nil, let previous, parent.isElement,
                parent.root(composed: false).tag == "#document",
                parent.elementAncestors.allSatisfy(Self.isOrdinaryContent),
                previous.allSatisfy({ child in
                    child.tag == "#text"
                        || (Self.isOrdinaryContent(child)
                            && child.children.allSatisfy { $0.tag == "#text" })
                })
            {
                textChange = (parent, previous)
                return
            }
        }
        textChange = nil
        measurement = nil
    }

    private static func isOrdinaryContent(_ node: Node) -> Bool {
        node.namespace == .html && node.shadowRoot == nil && !node.isListedControl
            && !node.isStyleSheetOwner && !["script", "slot", "option"].contains(node.tag)
    }

    /// Publish fresh measurements to image load handlers even if the next
    /// paint has not run yet. Never update a provisional script measurement.
    func refreshImages(_ images: [String: DecodedImage], provider: @escaping LayoutEngine.ImageProvider)
        -> ObjectIdentifier?
    {
        guard let layout else { return nil }
        if layout.refreshImages(images, provider: provider) {
            boxes = nil
            resizeObservers?.invalidated = true
        }
        return ObjectIdentifier(layout)
    }

    func resizeBoxes(for targets: Set<ObjectIdentifier>) -> [ObjectIdentifier: ResizeBox] {
        currentLayout()?.resizeBoxes(for: targets) ?? [:]
    }

    func generatedSize(for node: Node, pseudoElement: String) -> CGSize? {
        currentLayout()?.generatedSize(for: node, pseudoElement: pseudoElement)
    }

    func frameViewports() -> [ObjectIdentifier: LayoutViewport] {
        currentLayout()?.embeddedViewports() ?? [:]
    }

    private func currentLayout() -> LayoutEngine? {
        if let layout { return layout }
        if let measurement {
            guard let change = textChange else { return measurement }
            textChange = nil
            // A different text slot, element order or identity could change
            // :empty, sibling and ancestor selector matches anywhere in the tree.
            let children = change.parent.children
            if children.count == change.previous.count,
                zip(children, change.previous).allSatisfy({ current, old in
                    current === old || (current.tag == "#text" && old.tag == "#text")
                })
            {
                measurement.reflowText(in: change.parent)
                return measurement
            }
            self.measurement = nil
        }
        guard let viewport else { return nil }
        // Consecutive script reads and writes can share a synchronous measurement
        // until a style change, resize or real paint replaces it.
        measurement = rebuild(viewport)
        boxes = nil
        return measurement
    }

    func measureText<Result>(_ measure: (LayoutEngine, Double) -> Result?) -> Result? {
        guard let viewport, let current = layout ?? rebuild(viewport) else { return nil }
        return measure(current, viewport.scroll)
    }

    func box(for node: Node) -> ClientBox? {
        guard let viewport, let layout = currentLayout() else { return nil }
        if boxes == nil {
            boxes = layout.clientBoxes(scroll: viewport.scroll)
        }
        return boxes?[ObjectIdentifier(node)]
    }

    func elementDidScroll(_ node: Node) {
        boxes = nil
        didScroll?(node)
    }

    func scroll(_ node: Node, axis: WritableKeyPath<CGPoint, CGFloat>, to value: Double) -> Bool {
        guard let box = box(for: node), let layout = currentLayout() else { return false }
        var point = box.scrollOffset
        point[keyPath: axis] = value
        if box.scrollsViewport { return scrollViewport(to: point.y) }
        if !value.isFinite { point[keyPath: axis] = 0 }
        return layout.scroll(box, to: point)
    }

    func scrollViewport(to value: Double) -> Bool {
        guard let viewport, let layout = currentLayout() else { return false }
        let offset = min(
            max(0, value.isFinite ? value : 0),
            max(0, layout.contentHeight - viewport.size.height)
        )
        guard offset != viewport.scroll else { return false }
        requestedScroll = offset
        setViewportScroll(offset)
        didScroll?(nil)
        return true
    }

    /// A queued pointer may have been hit-tested at a different scroll position.
    /// Use it for event handlers and caret placement without dispatching a scroll
    /// or undoing a newer paint. A script's own scroll request still takes effect.
    func withPresentedScroll<Result>(_ offset: Double, _ operation: () throws -> Result) rethrows -> Result {
        guard let viewport, offset != viewport.scroll else { return try operation() }
        setViewportScroll(offset)
        defer { setViewportScroll(requestedScroll ?? viewport.scroll) }
        return try operation()
    }

    private func setViewportScroll(_ offset: Double) {
        guard let viewport, offset != viewport.scroll else { return }
        self.viewport = LayoutViewport(
            size: viewport.size,
            scroll: offset,
            scale: viewport.scale,
            scrollbarStyle: viewport.scrollbarStyle
        )
        boxes = nil
    }

    func takeRequestedScroll() -> Double? {
        defer { requestedScroll = nil }
        return requestedScroll
    }
}
