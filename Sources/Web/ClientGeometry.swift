import CSS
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
    /// The document changed since the last frame it presented.
    private(set) var awaitsPresentation = true

    func ensureLayout() {
        _ = currentLayout()
    }
    func usesStyleAttribute(_ name: String) -> Bool {
        (layout ?? measurement)?.usesStyleAttribute(name) ?? true
    }
    private var measurement: LayoutEngine?
    private var textChange: (parent: Node, previous: [Node])?
    private(set) var viewport: LayoutViewport?
    /// A script can measure a frame before the embedding page first paints it.
    var measureInitialViewport: (() -> Void)?
    private var boxes: [ObjectIdentifier: ClientBox]? {
        didSet { if boxes == nil { svgText = nil } }
    }
    private var svgText: (element: Node, layout: SVGTextLayout)?
    private var cachedHitRegions: [HitRegion]?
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
        awaitsPresentation = false
        self.viewport = viewport
        boxes = nil
        cachedHitRegions = nil
        if let previous, previous != viewport.scroll { didScroll?(nil) }
        resizeObservers?.presented(layout)
    }

    func invalidate(changingChildrenOf parent: Node? = nil, previous: [Node]? = nil) {
        layout = nil
        awaitsPresentation = true
        boxes = nil
        cachedHitRegions = nil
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
            cachedHitRegions = nil
            resizeObservers?.invalidated = true
        }
        return ObjectIdentifier(layout)
    }

    func resizeBoxes(for targets: Set<ObjectIdentifier>) -> [ObjectIdentifier: ResizeBox] {
        currentLayout()?.resizeBoxes(for: targets) ?? [:]
    }

    /// The used values of an element's box, or of its generated box.
    func usedBox(for node: Node, pseudoElement: String?) -> CSSUsedBox? {
        if let pseudoElement {
            return currentLayout()?.generatedBox(for: node, pseudoElement: pseudoElement)
        }
        guard let client = box(for: node), var used = client.used else { return nil }
        if client.isAbsolutelyPositioned,
            let container = client.offsetParent.flatMap({ box(for: $0)?.size }) ?? viewport?.size
        {
            let (left, top) = (client.offset.x - used.margin.left, client.offset.y - used.margin.top)
            used.inset = (
                top: top,
                right: container.width - client.offset.x - used.borderSize.width - used.margin.right,
                bottom: container.height - client.offset.y - used.borderSize.height - used.margin.bottom,
                left: left
            )
        }
        return used
    }

    func svgBoundingBox(of node: Node) -> CGRect? {
        currentLayout()?.svgBoundingBox(of: node)
    }

    func svgLengths(of node: Node) -> SVGLengthContext? {
        currentLayout()?.svgLengths(of: node)
    }

    /// Maps an element's coordinates to its nearest viewport, or to viewport coordinates.
    func svgTransform(of node: Node, toScreen: Bool) -> CGAffineTransform? {
        guard let transform = currentLayout()?.svgTransform(of: node, toOutermost: toScreen) else {
            return nil
        }
        guard toScreen else { return transform }
        let outermost = node.elementAncestors.prefix { $0.namespace == .svg }.last { $0.tag == "svg" }
        return outermost.flatMap { box(for: $0)?.svgTransform }.map(transform.concatenating)
    }

    /// Scripts measure one text element repeatedly, so keep its characters until layout changes.
    func svgTextLayout(of text: Node) -> SVGTextLayout? {
        guard let layout = currentLayout() else { return nil }
        if let svgText, svgText.element === text { return svgText.layout }
        guard let characters = layout.svgTextLayout(of: text) else { return nil }
        svgText = (text, characters)
        return characters
    }

    func frameViewports() -> [ObjectIdentifier: LayoutViewport] {
        currentLayout()?.embeddedViewports() ?? [:]
    }

    func resolveViewport() -> LayoutViewport? {
        guard viewport == nil, let measure = measureInitialViewport else { return viewport }
        measureInitialViewport = nil
        measure()
        // A frame without a box can get one later.
        if viewport == nil { measureInitialViewport = measure }
        return viewport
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
        guard let viewport = resolveViewport() else { return nil }
        // Consecutive script reads and writes can share a synchronous measurement
        // until a style change, resize or real paint replaces it.
        measurement = rebuild(viewport)
        boxes = nil
        cachedHitRegions = nil
        return measurement
    }

    func measureText<Result>(_ measure: (LayoutEngine, Double) -> Result?) -> Result? {
        guard let viewport, let current = layout ?? rebuild(viewport) else { return nil }
        return measure(current, viewport.scroll)
    }

    func box(for node: Node) -> ClientBox? {
        guard let viewport = resolveViewport(), let layout = currentLayout() else { return nil }
        if boxes == nil {
            boxes = layout.clientBoxes(scroll: viewport.scroll)
        }
        return boxes?[ObjectIdentifier(node)]
    }

    func elementDidScroll(_ node: Node) {
        boxes = nil
        cachedHitRegions = nil
        didScroll?(node)
    }

    func scroll(_ node: Node, axis: WritableKeyPath<CGPoint, CGFloat>, to value: Double) -> Bool {
        if axis == \.x { return scroll(node, toLeft: value, top: nil) }
        return scroll(node, toLeft: nil, top: value)
    }

    func scroll(_ node: Node, toLeft left: Double?, top: Double?, relative: Bool = false) -> Bool {
        guard left != nil || top != nil, let box = box(for: node), let layout = currentLayout() else {
            return false
        }
        var point = box.scrollOffset
        if let left {
            let value = left.isFinite ? left : 0
            point.x = relative ? point.x + value : value
        }
        if let top {
            let value = top.isFinite ? top : 0
            point.y = relative ? point.y + value : value
        }
        if box.scrollsViewport {
            guard top != nil else { return false }
            return scrollViewport(to: point.y)
        }
        let changed = layout.scroll(box, to: point)
        if changed {
            boxes = nil
            cachedHitRegions = nil
        }
        return changed
    }

    func interactionLayout() -> LayoutResult? {
        guard let viewport, let layout = currentLayout() else { return nil }
        let savedPresent = layout.didPresent
        let savedObserver = layout.paintObserver
        layout.didPresent = nil
        layout.paintObserver = nil
        defer {
            layout.didPresent = savedPresent
            layout.paintObserver = savedObserver
        }
        let result = layout.paint(scroll: viewport.scroll)
        cachedHitRegions = result.hitRegions
        return result
    }

    private func hitRegions() -> [HitRegion]? {
        if hasCurrentLayout, let cachedHitRegions { return cachedHitRegions }
        return interactionLayout()?.hitRegions
    }

    /// CSSOM View §5 hit-testing in viewport CSS coordinates, retargeted to `scope`.
    func elements(at point: CGPoint, in document: Node, retargetTo scope: Node) -> [Node] {
        guard let viewport,
            point.x.isFinite, point.y.isFinite,
            point.x >= 0, point.y >= 0,
            point.x < viewport.size.width, point.y < viewport.size.height,
            let regions = hitRegions()
        else { return [] }

        var nodesByID: [ObjectIdentifier: Node] = [:]
        for node in document.flatTreeDescendants where node.isElement {
            nodesByID[ObjectIdentifier(node)] = node
        }

        var result: [Node] = []
        var seen = Set<ObjectIdentifier>()
        for region in regions.reversed() where region.contains(point) {
            guard let node = nodesByID[region.nodeID] else { continue }
            let target = node.retargeted(against: scope)
            if seen.insert(ObjectIdentifier(target)).inserted {
                result.append(target)
            }
        }
        if let rootElement = document.firstElementChild,
            seen.insert(ObjectIdentifier(rootElement)).inserted
        {
            result.append(rootElement)
        }
        return result
    }

    func element(at point: CGPoint, in document: Node, retargetTo scope: Node) -> Node? {
        elements(at: point, in: document, retargetTo: scope).first
    }

    enum ScrollLogicalPosition: String {
        case start, center, end, nearest
    }

    /// CSSOM View §6 scroll an element into view across scrollable ancestors and the viewport.
    @discardableResult
    func scrollIntoView(
        _ node: Node,
        block: ScrollLogicalPosition,
        inline: ScrollLogicalPosition,
        computedStyle: (Node, String?) -> ComputedStyle
    ) -> Bool {
        guard let viewport, let targetBox = box(for: node) else { return false }
        let nonEmpty = targetBox.rects.reduce(CGRect.null) { $1.isEmpty ? $0 : $0.union($1) }
        guard let initialRect = nonEmpty.isNull ? targetBox.rects.first : nonEmpty else { return false }

        var targetRect = initialRect
        var scrolled = false
        var stoppedByFixed = computedStyle(node, nil)["position"] == "fixed"

        var ancestor = node.flatTreeParent
        while !stoppedByFixed, let current = ancestor {
            if current.isElement, let ancestorBox = box(for: current) {
                if !ancestorBox.scrollsViewport,
                    let outerRect = ancestorBox.rects.first
                {
                    let canScrollX = ancestorBox.scrollSize.width > ancestorBox.size.width
                    let canScrollY = ancestorBox.scrollSize.height > ancestorBox.size.height
                    let insetX =
                        ancestorBox.size.width > 0 && ancestorBox.size.width <= outerRect.width
                        ? (outerRect.width - ancestorBox.size.width) * 0.5 : 0
                    let insetY =
                        ancestorBox.size.height > 0 && ancestorBox.size.height <= outerRect.height
                        ? (outerRect.height - ancestorBox.size.height) * 0.5 : 0
                    let containerRect = outerRect.insetBy(dx: insetX, dy: insetY)

                    let prevOffset = ancestorBox.scrollOffset
                    var appliedX: CGFloat = 0
                    var appliedY: CGFloat = 0
                    if canScrollX {
                        let dx = Self.scrollAxisDelta(
                            targetStart: targetRect.minX,
                            targetEnd: targetRect.maxX,
                            containerStart: containerRect.minX,
                            containerEnd: containerRect.maxX,
                            alignment: inline
                        )
                        if dx != 0, scroll(current, axis: \.x, to: prevOffset.x + dx) {
                            scrolled = true
                            let nextOffset = box(for: current)?.scrollOffset.x ?? prevOffset.x
                            appliedX = nextOffset - prevOffset.x
                        }
                    }
                    if canScrollY {
                        let dy = Self.scrollAxisDelta(
                            targetStart: targetRect.minY,
                            targetEnd: targetRect.maxY,
                            containerStart: containerRect.minY,
                            containerEnd: containerRect.maxY,
                            alignment: block
                        )
                        if dy != 0, scroll(current, axis: \.y, to: prevOffset.y + dy) {
                            scrolled = true
                            let nextOffset = box(for: current)?.scrollOffset.y ?? prevOffset.y
                            appliedY = nextOffset - prevOffset.y
                        }
                    }
                    if appliedX != 0 || appliedY != 0 {
                        targetRect = targetRect.offsetBy(dx: -appliedX, dy: -appliedY)
                    }
                }
                if computedStyle(current, nil)["position"] == "fixed" {
                    stoppedByFixed = true
                }
            }
            ancestor = current.flatTreeParent
        }

        if !stoppedByFixed {
            let dy = Self.scrollAxisDelta(
                targetStart: targetRect.minY,
                targetEnd: targetRect.maxY,
                containerStart: 0,
                containerEnd: viewport.size.height,
                alignment: block
            )
            if dy != 0, scrollViewport(to: viewport.scroll + dy) {
                scrolled = true
            }
        }
        return scrolled
    }

    private static func scrollAxisDelta(
        targetStart: CGFloat,
        targetEnd: CGFloat,
        containerStart: CGFloat,
        containerEnd: CGFloat,
        alignment: ScrollLogicalPosition
    ) -> CGFloat {
        switch alignment {
        case .start:
            return targetStart - containerStart
        case .end:
            return targetEnd - containerEnd
        case .center:
            return (targetStart + targetEnd) / 2 - (containerStart + containerEnd) / 2
        case .nearest:
            let startDelta = targetStart - containerStart
            let endDelta = targetEnd - containerEnd
            if (startDelta < 0 && endDelta > 0) || (startDelta > 0 && endDelta < 0) {
                return 0
            }
            let targetSize = targetEnd - targetStart
            let containerSize = containerEnd - containerStart
            if (startDelta < 0 && targetSize <= containerSize)
                || (endDelta > 0 && targetSize > containerSize)
            {
                return startDelta
            }
            if (endDelta > 0 && targetSize <= containerSize)
                || (startDelta < 0 && targetSize > containerSize)
            {
                return endDelta
            }
            return 0
        }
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
        cachedHitRegions = nil
    }

    func takeRequestedScroll() -> Double? {
        defer { requestedScroll = nil }
        return requestedScroll
    }
}
