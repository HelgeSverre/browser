import CSS
import CoreGraphics
import DOM
import Graphics

/// CSS Scroll Snap 1 §4 and §5. Scrolling an element into view brings its scroll margins into the
/// part of the scroll port that is inside the scroll padding.
extension Box {
    var scrollMargin: Edges { edges { value("scroll-margin-\($0)", 0) ?? 0 } }

    func scrollPadding(in size: CGSize) -> Edges {
        edges { side in
            let basis = side == "top" || side == "bottom" ? size.height : size.width
            return max(0, value("scroll-padding-\(side)", basis) ?? 0)
        }
    }

    private func edges(_ value: (String) -> Double) -> Edges {
        Edges(top: value("top"), right: value("right"), bottom: value("bottom"), left: value("left"))
    }

    /// The axes on which scrolling stops at this container.
    /// CSS Overscroll Behavior 1 §4 includes containers without overflow.
    var containsOverscroll: (x: Bool, y: Bool) {
        func contains(_ value: String) -> Bool { value == "contain" || value == "none" }
        return (contains(self["overscroll-behavior-x"]), contains(self["overscroll-behavior-y"]))
    }

    /// CSSOM View §4. Whether scrolling transitions smoothly when `behavior` is `auto`.
    package var isSmoothScroll: Bool { self["scroll-behavior"] == "smooth" }

    /// CSS Scroll Anchoring 1 §2.1. Whether this box and its descendants may be selected as
    /// scroll anchors (`overflow-anchor: auto`).
    var allowsScrollAnchoring: Bool {
        self["overflow-anchor"].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none"
    }

    var scrollSnapType: ScrollSnapType { ScrollSnapType(self["scroll-snap-type"]) }
    var scrollSnapAlign: ScrollSnapAlign { ScrollSnapAlign(self["scroll-snap-align"]) }
    var scrollSnapStop: ScrollSnapStop { ScrollSnapStop(self["scroll-snap-stop"]) }

    /// The box of an element, and whether scrolling the viewport leaves it in place.
    fileprivate func descendant(for id: ObjectIdentifier) -> (box: Box, isFixed: Bool)? {
        var pending = [(box: self, isFixed: false)]
        while let (box, isInFixed) = pending.popLast() {
            let isFixed = isInFixed || box.isViewportFixed || box.isTopLayer
            if ObjectIdentifier(box.node) == id, !box.isGenerated { return (box, isFixed) }
            for child in box.children { pending.append((child, isFixed)) }
        }
        return nil
    }
}

extension CGRect {
    func outset(by edges: Edges) -> CGRect {
        inset(by: Edges(top: -edges.top, right: -edges.right, bottom: -edges.bottom, left: -edges.left))
    }
}

extension ClientBox {
    /// The visible contents of a scroll container without its scroll padding, before transforms.
    package var scrollArea: CGRect? {
        guard let scrollContainer, let border = layoutRects.first else { return nil }
        let origin = CGPoint(x: border.minX + borderOffset.x, y: border.minY + borderOffset.y)
        return CGRect(origin: origin, size: size).inset(by: scrollContainer.scrollPadding(in: size))
    }
}

/// An element that scrolls into view, in the coordinates of the container that scrolls next.
package struct RevealedElement {
    private var border: CGRect
    private var transform: Transform3D
    private let margin: Edges

    /// Returns nil for an element without a box.
    init?(_ client: ClientBox, margin: Edges) {
        let painted = client.layoutRects.reduce(CGRect.null) { $1.isEmpty ? $0 : $0.union($1) }
        guard let border = painted.isNull ? client.layoutRects.first : painted else { return nil }
        self.border = border
        transform = client.transform
        self.margin = margin
    }

    /// The element with its scroll margins inside a container, or in the viewport.
    package mutating func area(in container: ClientBox?) -> CGRect {
        let next = container?.transform ?? .identity
        if next != transform {
            border = next.converting(border, from: transform) ?? border
            transform = next
        }
        return border.outset(by: margin)
    }

    /// Follow the contents of the container that scrolled.
    package mutating func scroll(by delta: CGVector) {
        border = border.offsetBy(dx: -delta.dx, dy: -delta.dy)
    }
}

/// Where a focused element is in a document's viewport, after its scroll containers revealed it.
package struct RevealedArea {
    package let rect: CGRect
    /// Scrolling the viewport cannot bring the element closer.
    package let isFixed: Bool

    package init(rect: CGRect, isFixed: Bool) {
        self.rect = rect
        self.isFixed = isFixed
    }

    /// How far the viewport scrolls down to show the element in the given part of it.
    package func scrollDistance(in area: CGRect) -> Double {
        isFixed ? 0 : rect.verticalRevealOffset(in: area)
    }
}

extension LayoutEngine {
    package func revealedElement(_ node: Node, client: ClientBox) -> RevealedElement? {
        RevealedElement(
            client,
            margin: root.descendant(for: ObjectIdentifier(node))?.box.scrollMargin ?? Edges()
        )
    }

    /// The element's rectangle with its scroll margins.
    package func area(of id: ObjectIdentifier, rect: CGRect) -> CGRect {
        root.descendant(for: id).map { rect.outset(by: $0.box.scrollMargin) } ?? rect
    }

    /// Whether the element is in a box that stays in place when the viewport scrolls.
    package func isFixedToViewport(_ id: ObjectIdentifier) -> Bool {
        root.descendant(for: id)?.isFixed == true
    }

    /// The part of the viewport that shows an element scrolled into view. The scroll padding of the
    /// root element applies to the viewport.
    package func scrollArea(of viewport: CGSize) -> CGRect {
        let bounds = CGRect(origin: .zero, size: viewport)
        guard let rootElement else { return bounds }
        return bounds.inset(by: rootElement.scrollPadding(in: viewport))
    }

    /// The axes on which the document's viewport passes no scrolling on.
    package var containsOverscroll: (x: Bool, y: Bool) {
        rootElement?.containsOverscroll ?? (x: false, y: false)
    }

    /// CSSOM View §4. The viewport's `scroll-behavior` propagates from the root element.
    package var isSmoothScroll: Bool {
        rootElement?.isSmoothScroll ?? false
    }

    /// Whether scrolling the box associated with `node` defaults to smooth behavior.
    package func isSmoothScroll(for node: Node) -> Bool {
        root.descendant(for: ObjectIdentifier(node))?.box.isSmoothScroll ?? false
    }

    /// CSS Scroll Anchoring 1 §2.1. Viewport scroll anchoring is suppressed when `overflow-anchor`
    /// is `none` on the root element or `<body>`.
    package var allowsScrollAnchoring: Bool {
        guard let rootElement else { return true }
        if !rootElement.allowsScrollAnchoring { return false }
        if let body = rootElement.children.first(where: {
            $0.node.tag.lowercased() == "body" && !$0.isGenerated
        }),
            !body.allowsScrollAnchoring
        {
            return false
        }
        return true
    }

    /// CSS Scroll Snap 1 §5.1. The viewport's `scroll-snap-type`, propagated from the
    /// root element (or `<body>` when the root element is `none`).
    package var viewportScrollSnapType: ScrollSnapType {
        if let rootElement, rootElement.scrollSnapType.isActive {
            return rootElement.scrollSnapType
        }
        if let bodyElement, bodyElement.scrollSnapType.isActive {
            return bodyElement.scrollSnapType
        }
        return .none
    }

    /// Snaps a proposed scroll offset for an element scroll container according to its
    /// `scroll-snap-type`, descendants' `scroll-snap-align`/`scroll-snap-stop`,
    /// `scroll-padding`, and `scroll-margin`.
    package func snappedScrollOffset(
        for node: Node,
        from: CGPoint,
        proposed: CGPoint,
        maxOffset: CGPoint,
        portSize: CGSize
    ) -> CGPoint {
        guard let box = root.descendant(for: ObjectIdentifier(node))?.box else { return proposed }
        let snapType = box.scrollSnapType
        guard snapType.isActive else { return proposed }
        let writingMode = box["writing-mode"]
        let paddingOrigin = CGPoint(x: -box.border.left, y: -box.border.top)
        let targets = ScrollSnap.collectTargets(
            in: box,
            paddingBoxOrigin: paddingOrigin,
            containerFrame: CGRect(origin: paddingOrigin, size: box.frame.size),
            portSize: portSize,
            scrollPadding: box.scrollPadding(in: portSize),
            writingMode: writingMode,
            snapType: snapType,
            isViewport: false
        )
        let x =
            snapType.snapsX(writingMode: writingMode)
            ? ScrollSnap.snapAxis(
                targets: targets.x,
                from: Double(from.x),
                proposed: Double(proposed.x),
                maxOffset: Double(maxOffset.x),
                portSize: Double(portSize.width),
                strictness: snapType.strictness
            )
            : Double(proposed.x)
        let y =
            snapType.snapsY(writingMode: writingMode)
            ? ScrollSnap.snapAxis(
                targets: targets.y,
                from: Double(from.y),
                proposed: Double(proposed.y),
                maxOffset: Double(maxOffset.y),
                portSize: Double(portSize.height),
                strictness: snapType.strictness
            )
            : Double(proposed.y)
        return CGPoint(x: x, y: y)
    }

    /// Snaps a proposed vertical viewport scroll offset when the root element or `<body>`
    /// establishes an active `scroll-snap-type`.
    package func snappedViewportScrollOffset(
        from: Double,
        proposed: Double,
        viewportSize: CGSize
    ) -> Double {
        let snapContainer: Box?
        let snapType: ScrollSnapType
        if let rootElement, rootElement.scrollSnapType.isActive {
            snapContainer = rootElement
            snapType = rootElement.scrollSnapType
        } else if let bodyElement, bodyElement.scrollSnapType.isActive {
            snapContainer = bodyElement
            snapType = bodyElement.scrollSnapType
        } else {
            return proposed
        }
        guard let snapContainer else { return proposed }
        let writingMode = snapContainer["writing-mode"]
        guard snapType.snapsY(writingMode: writingMode) else { return proposed }
        let targets = ScrollSnap.collectTargets(
            in: root,
            paddingBoxOrigin: .zero,
            containerFrame: root.frame,
            portSize: viewportSize,
            scrollPadding: (rootElement ?? snapContainer).scrollPadding(in: viewportSize),
            writingMode: writingMode,
            snapType: snapType,
            isViewport: true
        )
        let maxOffset = max(0, contentHeight - viewportSize.height)
        return ScrollSnap.snapAxis(
            targets: targets.y,
            from: from,
            proposed: proposed,
            maxOffset: maxOffset,
            portSize: viewportSize.height,
            strictness: snapType.strictness
        )
    }

    private var rootElement: Box? {
        let element = root.node.firstElementChild
        return element.flatMap { element in root.children.first { $0.node === element } }
    }

    private var bodyElement: Box? {
        rootElement?.children.first { $0.node.tag.lowercased() == "body" && !$0.isGenerated }
    }
}
