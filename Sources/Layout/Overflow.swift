import CSS
import DOM
import Foundation
import Graphics

/// A document keeps positions across layout tree replacements without retaining removed nodes.
package final class ElementScrollOffsets {
    private let revealedRows = NSMapTable<Node, Node>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .weakMemory
    )

    /// A new cursor or script selection should come into view. Reflowing
    /// an unchanged list must preserve a user's wheel position.
    func revealRow(in box: Box, viewport: CGRect) -> Double {
        let row =
            box.children.first { $0.node.userActionState.contains(.listBoxCursor) }
            ?? box.children.first { $0.node.optionSelected }
        guard row?.node !== revealedRows.object(forKey: box.node) else { return 0 }
        revealedRows.setObject(row?.node, forKey: box.node)
        return row?.frame.verticalRevealOffset(in: viewport) ?? 0
    }

    package var didScroll: ((Node) -> Void)?
    package weak var caretToReveal: Node?
    private let positions = NSMapTable<Node, NSValue>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    package init() {}

    subscript(node: Node) -> CGPoint {
        get { positions.object(forKey: node)?.pointValue ?? .zero }
        set {
            if newValue == .zero {
                positions.removeObject(forKey: node)
            } else {
                positions.setObject(NSValue(point: newValue), forKey: node)
            }
            didScroll?(node)
        }
    }
}

struct Overflow {
    let clipsX: Bool
    let clipsY: Bool
    let scrollable: Bool
    let allowsWheelX: Bool
    let allowsWheelY: Bool

    init(style: ComputedStyle, node: Node) {
        let x = style["overflow-x"] ?? "visible"
        let y = style["overflow-y"] ?? "visible"
        // The private editor clips and scrolls even with visible outer overflow.
        let editor = node.isTextEntryControl
        let multiline = editor && node.tag == "textarea"
        clipsX = editor || x != "visible"
        clipsY = editor || y != "visible"
        allowsWheelX = x == "auto" || x == "scroll" || multiline && x == "visible"
        allowsWheelY = y == "auto" || y == "scroll" || multiline && y == "visible"
        // The cascade computes both axes as scrollable when either one is.
        scrollable = editor || allowsWheelX || allowsWheelY || x == "hidden" || y == "hidden"
    }

    func clip(_ padding: CGRect) -> CGRect {
        if clipsX && clipsY { return padding }
        return CGRect(
            x: clipsX ? padding.minX : CGRect.infinite.minX,
            y: clipsY ? padding.minY : CGRect.infinite.minY,
            width: clipsX ? padding.width : CGRect.infinite.width,
            height: clipsY ? padding.height : CGRect.infinite.height
        )
    }
}

extension Box {
    var clipsContents: Bool { overflow.clipsX || overflow.clipsY }
    var isScrollContainer: Bool {
        overflow.scrollable && !propagatesOverflowToViewport && !isReplaced && !isGenerated
            && !isInlineContainer
    }

    /// CSS Overflow §3.2 propagates overflow from the root, or from the body
    /// if both root axes are visible. The viewport owns any resulting scroll.
    func propagateOverflowToViewport(offsets: ElementScrollOffsets) {
        guard let html = children.first(where: { $0.node.tag == "html" }) else { return }
        let body = html.children.first { $0.node.tag == "body" }
        html.propagatesOverflowToViewport = html.clipsContents
        if let body {
            body.propagatesOverflowToViewport = !html.clipsContents && body.clipsContents
        }
        guard let source = html.clipsContents ? html : body, source.clipsContents else { return }
        source.scrollOffset = .zero
        source.wheelOffset = .zero
        if offsets[source.node] != .zero { offsets[source.node] = .zero }
    }

    func resolveOverflow(offsets: ElementScrollOffsets) {
        // Line advances and child frames start at the content edge. Comparing
        // with the content size preserves the trailing padding at the far edge.
        let used = contentBox(in: frame).size
        for child in children {
            child.resolveOverflow(offsets: offsets)
            if child.positioning == .fixed { continue }
            let right =
                child.overflow.clipsX && !(child.propagatesOverflowToViewport && child.overflow.allowsWheelX)
                ? 0 : max(0, child.overflowExtent.width - child.padding.right - child.border.right)
            let below =
                !child.overflow.clipsY
                    || ((node.tag == "#document" || child.propagatesOverflowToViewport)
                        && child.overflow.allowsWheelY)
                ? child.overflowExtent.height : 0
            if child.startOverflow > 0, !child.overflow.clipsX {
                let edge = child.frame.minX + child.border.left + child.padding.left
                startOverflow = max(startOverflow, child.startOverflow - edge)
            }
            overflowExtent.width = max(overflowExtent.width, child.frame.maxX + right - used.width)
            overflowExtent.height = max(overflowExtent.height, child.frame.maxY + below - used.height)
        }
        guard isScrollContainer else { return }
        if usesTextControl {
            let field = TextControlGeometry(self, size: used)
            textGeometry = field
            overflowExtent = field.overflowExtent
        }
        let previous = offsets[node]
        var desired = previous
        if select != nil, node.isListBox {
            desired.y += offsets.revealRow(in: self, viewport: CGRect(origin: previous, size: used))
        }
        setScrollOffset(desired)
        if offsets.caretToReveal === node, let field = textGeometry, let selection = node.textSelection {
            offsets.caretToReveal = nil
            let active =
                selection.direction == .backward ? selection.range.lowerBound : selection.range.upperBound
            let caret = field.caret(from: active, origin: scrolledContent(in: frame).origin)
            let delta = caret.rect.revealOffset(in: contentBox(in: frame))
            setScrollOffset(CGPoint(x: scrollOffset.x + delta.dx, y: scrollOffset.y + delta.dy))
        }
        if scrollOffset != previous { offsets[node] = scrollOffset }
    }

    /// Content past the left edge scrolls into view only where lines start at the right one.
    /// The viewport takes its direction from the root element.
    private var reachableStartOverflow: Double {
        guard startOverflow > 0 else { return 0 }
        let source = node.tag == "#document" ? children.first { $0.node.tag == "html" } : self
        return source?["direction"].lowercased() == "rtl" ? startOverflow : 0
    }

    var scrollableExtent: CGSize {
        CGSize(width: overflowExtent.width + reachableStartOverflow, height: overflowExtent.height)
    }

    // CSSOM offsets start at zero even when an axis starts at the far edge.
    // Keep them signed in the document store and translate only when positioning content.
    private var scrollOrigin: CGPoint {
        guard overflowExtent != .zero, isScrollContainer else { return .zero }
        let rtl = self["direction"].lowercased() == "rtl"
        let mode = self["writing-mode"].lowercased()
        let vertical = mode.hasPrefix("vertical-") || mode.hasPrefix("sideways-")
        let fromRight = vertical ? mode.hasSuffix("-rl") : rtl
        let fromBottom = vertical && (rtl != (mode == "sideways-lr"))
        return CGPoint(x: fromRight ? overflowExtent.width : 0, y: fromBottom ? overflowExtent.height : 0)
    }

    /// The far edge of each signed scroll range. Fractional overflow may
    /// leave no movement at all after snapping to the backing pixel grid.
    fileprivate var scrollLimit: CGPoint {
        guard scrollableExtent != .zero else { return .zero }
        var origin = scrollOrigin
        origin.x += reachableStartOverflow
        let port = frame.inset(by: border).size
        // Scrollable area and padding box snap independently to backing
        // pixels. On a reversed axis, keep the fractional layout origin
        // while restricting negative offsets to whole pixels inside it.
        func limit(origin: CGFloat, extent: CGFloat, size: CGFloat) -> CGFloat {
            if origin > 0 { return -floor(origin * scale) / scale }
            return (size + extent).snapped(to: scale) - size.snapped(to: scale)
        }
        return CGPoint(
            x: limit(origin: origin.x, extent: overflowExtent.width, size: port.width),
            y: limit(origin: origin.y, extent: overflowExtent.height, size: port.height)
        )
    }

    func setScrollOffset(_ point: CGPoint, wheel: Bool = false) {
        let limit = scrollLimit
        func clamp(_ value: CGFloat, to edge: CGFloat) -> CGFloat {
            edge < 0 ? min(0, max(edge, value)) : min(edge, max(0, value))
        }
        let position = CGPoint(x: clamp(point.x, to: limit.x), y: clamp(point.y, to: limit.y))
        scrollOffset = CGPoint(x: position.x.snapped(to: scale), y: position.y.snapped(to: scale))
        wheelOffset = wheel ? position : scrollOffset
    }

    func flowContent(in frame: CGRect) -> CGRect {
        contentBox(in: frame).offsetBy(dx: 0, dy: flowOffsetY)
    }

    func scrolledContent(in frame: CGRect) -> CGRect {
        // The line formatter already positions descendants of flattened inlines
        // in the containing block, including any start padding and border.
        if isInlineContainer, frame.size == .zero { return frame }
        let origin = scrollOrigin
        return flowContent(in: frame).offsetBy(dx: -origin.x - scrollOffset.x, dy: -origin.y - scrollOffset.y)
    }
}

/// Shared only by hits and focus targets in the same painted subtree.
final class ScrollPort {
    let box: Box
    let bounds: CGRect
    let parent: ScrollPort?
    let clip: CGRect
    let hasScrollableOverflow: Bool
    let acceptsWheel: Bool

    init(box: Box, bounds: CGRect, parent: ScrollPort?) {
        self.box = box
        self.bounds = bounds
        self.parent = parent
        let limit = box.scrollLimit
        hasScrollableOverflow =
            box.overflow.allowsWheelX && limit.x != 0
            || box.overflow.allowsWheelY && limit.y != 0
        acceptsWheel = hasScrollableOverflow || parent?.acceptsWheel == true
        clip = parent?.clip.intersection(bounds) ?? bounds
    }

    func ancestor(of id: ObjectIdentifier) -> ScrollPort? {
        id == ObjectIdentifier(box.node) ? parent : self
    }
}

extension CGRect {
    package func verticalRevealOffset(in viewport: CGRect) -> Double {
        revealOffset(in: viewport).dy
    }

    package func revealOffset(in viewport: CGRect) -> CGVector {
        guard !isNull, !viewport.isNull else { return .zero }
        func nearest(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
            if start < 0, end < 0 { return max(start, end) }
            if start > 0, end > 0 { return min(start, end) }
            return 0
        }
        return CGVector(
            dx: nearest(minX - viewport.minX, maxX - viewport.maxX),
            dy: nearest(minY - viewport.minY, maxY - viewport.maxY)
        )
    }
}
