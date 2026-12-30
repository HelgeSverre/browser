import CSS
import DOM
import Foundation
import Graphics

/// A document keeps positions across layout tree replacements without retaining removed nodes.
package final class ElementScrollOffsets {
    // The host supplies the vertical position for each frame. The horizontal
    // position belongs to the document and survives layout replacements.
    var viewportLeft = 0.0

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

    // Match the viewport scroller's 750 ms hold. Layout can clamp or restore
    // positions without interaction. Only wheel or trackpad movement reveals a bar.
    private final class Overlay {
        var deadline: ContinuousClock.Instant
        init(until deadline: ContinuousClock.Instant) { self.deadline = deadline }
    }

    private let overlays = NSMapTable<Node, Overlay>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    package var now: @Sendable () -> ContinuousClock.Instant = { .now }
    package internal(set) var nextOverlayDeadline: ContinuousClock.Instant?

    func revealOverlay(for node: Node) {
        let deadline = now() + .milliseconds(750)
        if let active = overlays.object(forKey: node) {
            active.deadline = deadline
        } else {
            overlays.setObject(Overlay(until: deadline), forKey: node)
        }
    }

    func overlayDeadline(for node: Node) -> ContinuousClock.Instant? {
        guard let active = overlays.object(forKey: node) else { return nil }
        guard active.deadline > now() else {
            overlays.removeObject(forKey: node)
            return nil
        }
        return active.deadline
    }

    package func consumeOverlayDeadline(at time: ContinuousClock.Instant) -> Bool {
        guard let deadline = nextOverlayDeadline, deadline <= time else { return false }
        // The next presentation re-arms any other visible bars.
        nextOverlayDeadline = nil
        return true
    }

    package var didScroll: ((Node) -> Void)?
    package weak var caretToReveal: Node?
    var scrollbarStyle: ScrollbarStyle = .overlay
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

extension OverflowMode {
    /// Parses an `overflow` keyword with an explicit fallback for empty or unrecognized values
    /// (such as SVG's user-agent default of `.hidden`).
    init(_ raw: String, default fallback: OverflowMode) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "visible": self = .visible
        case "hidden": self = .hidden
        case "clip": self = .clip
        case "scroll": self = .scroll
        case "auto": self = .auto
        default: self = fallback
        }
    }
}

struct Overflow {
    let x: OverflowMode
    let y: OverflowMode
    let clipsX: Bool
    let clipsY: Bool
    let scrollable: Bool
    let allowsWheelX: Bool
    let allowsWheelY: Bool

    init(style: ComputedStyle, node: Node) {
        let x = style.overflowXMode
        let y = style.overflowYMode
        self.x = x
        self.y = y
        // The private editor clips and scrolls even with visible outer overflow.
        let editor = node.isTextEntryControl
        let multiline = editor && node.tag == "textarea"
        clipsX = editor || x.clips
        clipsY = editor || y.clips
        allowsWheelX = x.scrolls || multiline && x == .visible
        allowsWheelY = y.scrolls || multiline && y == .visible
        // The cascade computes both axes as scrollable when either one is.
        scrollable = editor || allowsWheelX || allowsWheelY || x == .hidden || y == .hidden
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

/// CSS Overflow 3 §3.3 `overflow-clip-margin`: `<visual-box> || <length [0,∞]>`.
struct OverflowClipMargin: Sendable, Equatable {
    enum VisualBox: Sendable, Equatable {
        case contentBox
        case paddingBox
        case borderBox

        init?(cssKeyword raw: String) {
            switch raw.asciiLowercased {
            case "content-box": self = .contentBox
            case "padding-box": self = .paddingBox
            case "border-box": self = .borderBox
            default: return nil
            }
        }
    }

    let box: VisualBox
    let margin: Double

    static let initial = OverflowClipMargin(box: .paddingBox, margin: 0)

    static func parse(_ raw: String, using lengths: CSSLength) -> OverflowClipMargin? {
        let tokens = splitWhitespace(raw)
        guard !tokens.isEmpty, tokens.count <= 2 else { return nil }
        var box: VisualBox?
        var margin: Double?
        for token in tokens {
            if let parsedBox = VisualBox(cssKeyword: token) {
                guard box == nil else { return nil }
                box = parsedBox
            } else if !token.contains("%"), let resolved = lengths.resolve(token, basis: 0) {
                guard margin == nil, resolved.isFinite, resolved >= 0 else { return nil }
                margin = resolved
            } else {
                return nil
            }
        }
        return OverflowClipMargin(box: box ?? .paddingBox, margin: margin ?? 0)
    }
}

/// CSS Overflow 3 §2.2. A box extends the scrollable area of its containing block, not of the scroll
/// containers in between. The parent of the outermost one, which is `scroller`, takes over.
struct EscapedOverflow {
    /// The far corner relative to the content of the box that reports it.
    var corner: CGPoint
    let scroller: Box
}

extension Box {
    var clipsContents: Bool { overflow.clipsX || overflow.clipsY }

    /// Where overflow clips the contents of a box with this frame. A table clips its grid box, and
    /// its captions stay outside that. Half of a collapsed table's outer borders belong to its
    /// cells, so the table clips at the outer edge of the borders.
    func overflowClip(in frame: CGRect) -> CGRect {
        let grid = tableGridFrame(in: frame) ?? frame
        let padding = hasCollapsedBorders ? grid : grid.inset(by: border)
        let baseClip = padding.inset(by: scrollbarGutters)
        // CSS Overflow 3 §3.3: `overflow-clip-margin` applies only to `overflow: clip`.
        guard !hasCollapsedBorders,
            overflow.x == .clip || overflow.y == .clip,
            !overflow.scrollable,
            let raw = style["overflow-clip-margin"]
        else {
            return overflow.clip(baseClip)
        }
        let lengths = CSSLength(fontSize: fontSize, viewport: viewport, rootFontSize: rootFontSize)
        guard let clipMargin = OverflowClipMargin.parse(raw, using: lengths) else {
            return overflow.clip(baseClip)
        }
        let margin = clipMargin.margin
        let reference: CGRect =
            switch clipMargin.box {
            case .contentBox: padding.inset(by: self.padding)
            case .paddingBox: padding
            case .borderBox: grid
            }
        let expanded = reference.insetBy(dx: -margin, dy: -margin)
        guard expanded.minX.isFinite, expanded.minY.isFinite,
            expanded.width.isFinite, expanded.height.isFinite
        else {
            return overflow.clip(baseClip)
        }
        return overflow.clip(expanded)
    }

    /// Whether the overflow of the table around this box leaves it alone.
    var escapesTableClip: Bool { isTableCaption && !outOfFlow }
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

    /// Returns the overflow of the descendants that bypass this scroll container.
    @discardableResult
    func resolveOverflow(offsets: ElementScrollOffsets) -> [EscapedOverflow] {
        var escaped: [EscapedOverflow] = []
        // Line advances and child frames start at the content edge. Comparing
        // with the content size preserves the trailing padding at the far edge.
        let used = contentBox(in: frame).size
        var maxCornerX = 0.0
        var maxCornerY = 0.0
        func include(_ corner: CGPoint) {
            maxCornerX = max(maxCornerX, corner.x)
            maxCornerY = max(maxCornerY, corner.y)
            overflowExtent.width = max(overflowExtent.width, corner.x - used.width)
            overflowExtent.height = max(overflowExtent.height, corner.y - used.height)
        }
        /// Pass on what bypasses a child, in the coordinates of this box.
        func include(_ inner: [EscapedOverflow], from child: Box) {
            let local = child.positionedFrame(at: .zero, containingBlockSize: used)
            let origin = child.formattingContent(in: local).origin
            for var overflow in inner {
                overflow.corner.x += origin.x
                overflow.corner.y += origin.y
                if overflow.scroller === child {
                    include(overflow.corner)
                } else {
                    escaped.append(overflow)
                }
            }
        }
        for child in children {
            let inner = child.resolveOverflow(offsets: offsets)
            if child.isViewportFixed { continue }
            if !inner.isEmpty { include(inner, from: child) }
            let right =
                child.overflow.clipsX && !(child.propagatesOverflowToViewport && child.overflow.allowsWheelX)
                ? 0 : max(0, child.overflowExtent.width - child.padding.right - child.border.right)
            let below =
                !child.overflow.clipsY
                    || ((node.tag == "#document" || child.propagatesOverflowToViewport)
                        && child.overflow.allowsWheelY)
                ? child.overflowExtent.height : 0
            let overhang = captionOverhang(of: child)
            let corner = CGPoint(
                x: child.frame.maxX + right - overhang.width,
                y: child.frame.maxY + below - overhang.height
            )
            if let scroller = child.bypassedScrollers.first?.box {
                escaped.append(EscapedOverflow(corner: corner, scroller: scroller))
                continue
            }
            include(corner)
            if child.startOverflow > 0, !child.overflow.clipsX {
                let edge = child.frame.minX + child.border.left + child.padding.left
                startOverflow = max(startOverflow, child.startOverflow - edge)
            }
        }
        guard isScrollContainer else {
            setScrollbarGutters(Edges())
            return escaped
        }
        if usesTextControl {
            let field = TextControlGeometry(self, size: used)
            textGeometry = field
            overflowExtent = field.overflowExtent
        }
        let initialOverflowsX = overflowExtent.width > 0 || reachableStartOverflow > 0
        let initialOverflowsY = overflowExtent.height > 0
        func reservation(overflowsX: Bool) -> Edges {
            Scrollbar.reservedGutters(
                for: self,
                style: offsets.scrollbarStyle,
                overflowsX: overflowsX,
                overflowsY: initialOverflowsY
            )
        }
        var gutters = reservation(overflowsX: initialOverflowsX)
        // Custom vertical gutters were applied during child layout. A fixed
        // child can fit the original width but overhang the narrower port.
        if !initialOverflowsX, scrollbarState?.vertical != nil,
            maxCornerX > max(0, used.width - gutters.horizontal)
        {
            overflowExtent.width = maxCornerX - max(0, used.width - gutters.horizontal)
            gutters = reservation(overflowsX: true)
        }
        setScrollbarGutters(gutters)
        if gutters.top > 0 || gutters.right > 0 || gutters.bottom > 0 || gutters.left > 0 {
            let innerUsed = CGSize(
                width: max(0, used.width - gutters.left - gutters.right),
                height: max(0, used.height - gutters.top - gutters.bottom)
            )
            if usesTextControl {
                let field = TextControlGeometry(self, size: innerUsed)
                textGeometry = field
                overflowExtent = field.overflowExtent
            } else {
                // Native gutters are reserved after laying out auto-width children.
                // Don't create cross-axis overflow just from that reservation.
                if initialOverflowsX {
                    overflowExtent.width += used.width - innerUsed.width
                } else if overflow.x == .scroll {
                    overflowExtent.width = max(overflowExtent.width, maxCornerX - innerUsed.width)
                }
                if initialOverflowsY {
                    overflowExtent.height += used.height - innerUsed.height
                } else if overflow.y == .scroll {
                    overflowExtent.height = max(overflowExtent.height, maxCornerY - innerUsed.height)
                }
            }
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
        return escaped
    }

    /// The viewport takes its direction from the root element.
    private var scrollsFromRight: Bool {
        let source = node.tag == "#document" ? children.first { $0.node.tag == "html" } : self
        return source?.directionKind.isRTL == true
    }

    /// Content past the left edge scrolls into view only where lines start at the right one.
    var reachableStartOverflow: Double {
        startOverflow > 0 && scrollsFromRight ? startOverflow : 0
    }

    var scrollableExtent: CGSize {
        CGSize(width: overflowExtent.width + reachableStartOverflow, height: overflowExtent.height)
    }

    func clampedViewportLeft(_ value: Double, viewport: CGSize) -> Double {
        guard value.isFinite, value != 0 else { return 0 }
        // Only the end side of the viewport is reachable, even when
        // positioned descendants extend past both edges.
        if scrollsFromRight { return min(0, max(value, -startOverflow)) }
        return max(0, min(value, frame.width + overflowExtent.width - viewport.width))
    }

    // CSSOM offsets start at zero even when an axis starts at the far edge.
    // Keep them signed in the document store and translate only when positioning content.
    var scrollOrigin: CGPoint {
        guard overflowExtent != .zero, isScrollContainer else { return .zero }
        let rtl = directionKind.isRTL
        let mode = writingModeKind
        let vertical = mode.isVertical
        let fromRight = vertical ? mode.isBlockRightToLeft : rtl
        let fromBottom = vertical && (rtl != mode.isSidewaysLR)
        return CGPoint(x: fromRight ? overflowExtent.width : 0, y: fromBottom ? overflowExtent.height : 0)
    }

    /// Position of CSSOM offset zero measured from the scrollable area's top left.
    var scrollRangeOrigin: CGPoint {
        let origin = scrollOrigin
        return CGPoint(x: origin.x + reachableStartOverflow, y: origin.y)
    }

    /// The far edge of each signed scroll range. Fractional overflow may
    /// leave no movement at all after snapping to the backing pixel grid.
    var scrollLimit: CGPoint {
        guard scrollableExtent != .zero else { return .zero }
        let origin = scrollRangeOrigin
        let gutters = scrollbarGutters
        let rawPort = frame.inset(by: border).size
        let port = CGSize(
            width: max(0, rawPort.width - gutters.left - gutters.right),
            height: max(0, rawPort.height - gutters.top - gutters.bottom)
        )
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

    private func clampedScrollPosition(for point: CGPoint) -> CGPoint {
        let limit = scrollLimit
        func clamp(_ value: CGFloat, to edge: CGFloat) -> CGFloat {
            edge < 0 ? min(0, max(edge, value)) : min(edge, max(0, value))
        }
        return CGPoint(x: clamp(point.x, to: limit.x), y: clamp(point.y, to: limit.y))
    }

    func clampedScrollOffset(for point: CGPoint) -> CGPoint {
        let position = clampedScrollPosition(for: point)
        return CGPoint(x: position.x.snapped(to: scale), y: position.y.snapped(to: scale))
    }

    func setScrollOffset(_ point: CGPoint, wheel: Bool = false) {
        let position = clampedScrollPosition(for: point)
        scrollOffset = CGPoint(x: position.x.snapped(to: scale), y: position.y.snapped(to: scale))
        wheelOffset = wheel ? position : scrollOffset
    }

    func flowContent(in frame: CGRect) -> CGRect {
        contentBox(in: frame).offsetBy(dx: 0, dy: flowOffsetY)
    }

    /// The distance from the initial position of the contents to the current one.
    var contentScroll: CGPoint {
        let origin = scrollOrigin
        return CGPoint(x: origin.x + scrollOffset.x, y: origin.y + scrollOffset.y)
    }

    func scrolledContent(in frame: CGRect) -> CGRect {
        // The line formatter already positions descendants of flattened inlines
        // in the containing block, including any start padding and border.
        if isInlineContainer, frame.size == .zero { return frame }
        let scroll = contentScroll
        let gutters = scrollbarGutters
        return flowContent(in: frame).offsetBy(
            dx: gutters.left - scroll.x,
            dy: gutters.top - scroll.y
        )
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
    let containsOverscroll: (x: Bool, y: Bool)

    init(box: Box, bounds: CGRect, parent: ScrollPort?) {
        self.box = box
        self.bounds = bounds
        self.parent = parent
        let limit = box.scrollLimit
        hasScrollableOverflow =
            box.overflow.allowsWheelX && limit.x != 0
            || box.overflow.allowsWheelY && limit.y != 0
        containsOverscroll = box.containsOverscroll
        acceptsWheel =
            hasScrollableOverflow || containsOverscroll.x || containsOverscroll.y
            || parent?.acceptsWheel == true
        clip = parent?.clip.intersection(bounds) ?? bounds
    }

    func ancestor(of id: ObjectIdentifier) -> ScrollPort? {
        id == ObjectIdentifier(box.node) ? parent : self
    }
}

extension CGRect {
    /// CSSOM View nearest-edge alignment leaves a target spanning the viewport in place.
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
