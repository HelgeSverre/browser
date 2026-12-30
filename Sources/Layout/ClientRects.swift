import CSS
import DOM
import Foundation
import Graphics

/// Logical CSS pixels and the rendering settings that affect layout at that size.
public struct LayoutViewport: Sendable, Equatable {
    public let size: CGSize
    public let scroll: Double
    public let scale: Double
    public let scrollbarStyle: ScrollbarStyle

    public let scrollLeft: Double
    package var scrollOffset: CGPoint { CGPoint(x: scrollLeft, y: scroll) }

    public init(
        size: CGSize,
        scroll: Double = 0,
        scrollLeft: Double = 0,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) {
        self.size = size
        self.scroll = scroll
        self.scrollLeft = scrollLeft
        self.scale = scale
        self.scrollbarStyle = scrollbarStyle
    }
}

package struct ClientBox {
    package var rects: [CGRect] = []
    /// The map of the page to the viewport by the transforms of the box and its ancestors.
    package var transform = Transform3D.identity
    fileprivate var untransformedRects: [CGRect]?
    package var size: CGSize = .zero
    var control: Box?
    package var offsetParent: Node?
    package var offset: CGPoint = .zero
    package var scrollOffset: CGPoint = .zero
    package var scrollSize: CGSize = .zero
    package var scrollsViewport = false
    /// Maps the content box of an outermost `svg` element to viewport coordinates.
    package var svgTransform: CGAffineTransform?
    weak var scrollContainer: Box?
    package var isScrollContainer: Bool { scrollsViewport || scrollContainer != nil }
    package var scrollRangeOrigin: CGPoint { scrollContainer?.scrollRangeOrigin ?? .zero }
    /// Nil for a box without a size of its own, such as an inline element.
    package var used: CSSUsedBox?
    package var isAbsolutelyPositioned = false
    package var isFixedToViewport = false
    /// The width of the left border and the height of the top border.
    package var borderOffset: CGPoint = .zero
    /// The border edge relative to the page, before scrolling and transforms.
    package var pageOrigin: CGPoint = .zero

    /// The rectangles before transforms.
    package var layoutRects: [CGRect] { untransformedRects ?? rects }

    /// A point of the viewport in the coordinates of `layoutRects`.
    package func layoutPoint(_ point: CGPoint) -> CGPoint { transform.unproject(point) ?? point }

    fileprivate mutating func append(_ added: [CGRect], transform: Transform3D) {
        guard !transform.isIdentity else {
            rects += added
            return
        }
        untransformedRects = layoutRects + added
        rects += added.map { transform.projectedBounds(of: $0) ?? $0 }
        self.transform = transform
    }
}

/// CSSOM View offsets use the first border edge before scrolling and transforms.
/// Carry the eligible ancestors through the existing client geometry traversal.
private struct OffsetContext {
    private typealias Reference = (node: Node, padding: CGPoint)
    private var positioned: Reference?
    private var inFlow: Reference?
    private var fixed: Reference?
    var scroll: CGPoint

    init(scroll: CGPoint) {
        self.scroll = scroll
    }

    mutating func enter(_ box: Box, origin: CGPoint, client: inout ClientBox) {
        let isBody = box.node.namespace == .html && box.node.tag == "body"
        if !isBody {
            if box.isTopLayer {
                // The viewport contains the fixed descendants again.
                fixed = nil
                client.offsetParent = nil
                client.offset = origin
            } else {
                let reference =
                    switch box.positioning {
                    case .static: inFlow
                    case .fixed: fixed
                    default: positioned
                    }
                client.offsetParent = reference?.node
                let padding = reference?.padding ?? .zero
                client.offset = CGPoint(x: origin.x - padding.x, y: origin.y - padding.y)
            }
        }
        let padding = CGPoint(x: origin.x + box.border.left, y: origin.y + box.border.top)
        let establishesFixed = box.establishesFixedContainingBlock
        if establishesFixed { fixed = (box.node, padding) }
        if box.positioning != .static || establishesFixed {
            positioned = (box.node, padding)
            inFlow = positioned
        } else if isBody {
            // A static body is reported as the parent but uses the initial containing block.
            positioned = (box.node, .zero)
            inFlow = positioned
        } else if box.node.namespace == .html && ["td", "th", "table"].contains(box.node.tag) {
            inFlow = (box.node, padding)
        }
    }
}

private struct InlineRects {
    let origin: CGPoint
    var rects: [CGRect] = []
}

extension ClientBox {
    /// Refreshes a cached border rect after a single, untransformed out-of-flow
    /// leaf changed only its origin. Geometry damage has ruled out descendants,
    /// generated fragments and transformed ancestors before reaching here.
    mutating func refreshOutOfFlowLeafRect(from box: Box, oldOrigin: CGPoint) -> Bool {
        guard box.outOfFlow, box.node.isElement, !box.isGenerated,
            !box.displayKind.isContents, box.children.isEmpty, box.styleChildren.isEmpty,
            !box.isInlineContainer, !box.hasTransformEffect, !box.preserves3D,
            !box.hidesBackface, transform.isIdentity, untransformedRects == nil,
            rects.count == 1
        else { return false }

        let delta = CGVector(
            dx: box.frame.origin.x - oldOrigin.x,
            dy: box.frame.origin.y - oldOrigin.y
        )
        guard delta.dx.isFinite, delta.dy.isFinite else { return false }
        rects = rects.map { $0.offsetBy(dx: delta.dx, dy: delta.dy) }
        pageOrigin.x += delta.dx
        pageOrigin.y += delta.dy
        offset.x += delta.dx
        offset.y += delta.dy
        return true
    }

    /// Refreshes only the transformed border rect of a cached, isolated fixed
    /// leaf. The caller has already proved the same restrictions used by the
    /// direct inline-transform geometry path.
    mutating func refreshViewportFixedLeafRect(
        from box: Box,
        scale: Double,
        transforms: Bool
    ) -> Bool {
        guard box.isViewportFixed, box.node.isElement, !box.isGenerated,
            !box.displayKind.isContents, box.children.isEmpty, box.styleChildren.isEmpty,
            !box.isInlineContainer, box.transformEffect == nil, !box.preserves3D, !box.hidesBackface,
            layoutRects.count == 1
        else { return false }

        // A viewport-fixed leaf begins in viewport space with no ancestor
        // transform. Its border frame remains stable across transform writes.
        let bounds = PaintSpace(scale: scale).translated(by: box).map(box.frame)
        let transform = transforms ? box.resolvedTransform(in: bounds, parentPerspective: nil) : .identity
        rects = []
        untransformedRects = nil
        self.transform = .identity
        append([bounds], transform: transform)
        return true
    }
}

extension Box {
    func positionedFrame(at point: CGPoint, containingBlockSize: @autoclosure () -> CGSize) -> CGRect {
        var local = frame.offsetBy(dx: point.x, dy: point.y)
        if positioning == .relative {
            let size = containingBlockSize()
            let offset =
                isInlineContainer ? inlineOffset : relativeOffset(width: size.width, height: size.height)
            local.origin.x += offset.x
            local.origin.y += offset.y
        } else if positioning == .sticky {
            local.origin.x += stickyOffset.x
            local.origin.y += stickyOffset.y
        }
        return local
    }

    func forEachInlineAncestor(of target: Node, _ visit: (ObjectIdentifier) -> Void) {
        var element: Node? = target
        while let inline = element, inline !== node {
            let id = ObjectIdentifier(inline)
            if inline === target || !decoratedInlines.contains(id) { visit(id) }
            element = inline.parent
        }
    }

    /// CSSOM View uses unsnapped, unclipped border boxes, even for invisible content.
    /// Walk the formatting tree in content order without painting or entering child pages.
    func clientBoxes(
        scroll: CGPoint,
        scale: Double,
        viewport: CGSize,
        transforms: Bool,
        sticky: StickyLayout?,
        at time: ContinuousClock.Instant = .now,
        path: ArraySlice<Box>? = nil
    ) -> [ObjectIdentifier: ClientBox] {
        var boxes: [ObjectIdentifier: ClientBox] = [:]
        let root = node.nodeDocument?.firstElementChild
        let initial = OffsetContext(scroll: scroll)
        var rootScrollable = false
        let viewportElement =
            node.nodeDocument?.quirksMode == true
            ? root?.children.first { $0.namespace == .html && $0.tag == "body" } : root
        var lines: [ObjectIdentifier: InlineRects] = [:]
        let viewportSpace = PaintSpace(scale: scale)
        func visit(
            _ box: Box,
            at point: CGPoint,
            in parent: PaintSpace,
            transform: Transform3D,
            parentPerspective: Transform3D?,
            parentSize: CGSize,
            offsets: OffsetContext,
            path: ArraySlice<Box>?
        ) {
            guard !box.isGenerated, box.node.tag != "#text" else { return }
            let space = parent.translated(by: box)
            let local = box.positionedFrame(at: point, containingBlockSize: parentSize)
            // An inline containing block without a line box still has a place.
            let place =
                box.isInlineContainer
                ? box.inlineFragments?.first.map { $0.offsetBy(dx: local.minX, dy: local.minY) } : nil
            let border = place ?? local
            let pageBounds = space.map(border)
            let boxTransform: Transform3D
            if let live = box.resolvedTransformEffect(in: pageBounds, parentPerspective: parentPerspective) {
                let sampled = live.sample(time).transform
                boxTransform = sampled.isIdentity ? transform : transform.concatenating(sampled)
            } else {
                let own =
                    transforms
                    ? box.resolvedTransform(in: pageBounds, parentPerspective: parentPerspective) : .identity
                boxTransform = own.isIdentity ? transform : transform.concatenating(own)
            }
            var offsets = offsets
            if box.isViewportFixed || box.isTopLayer { offsets.scroll = .zero }
            let layout = border.offsetBy(dx: offsets.scroll.x, dy: offsets.scroll.y)
            if box.node.isElement, !box.displayKind.isContents {
                let id = ObjectIdentifier(box.node)
                let usesFragments =
                    box.isInlineContainer || box.displayKind == .ruby || box.displayKind == .rubyText
                let fragments = usesFragments ? lines[id] : nil
                if let fragments {
                    var client = ClientBox()
                    client.append(fragments.rects, transform: boxTransform)
                    boxes[id] = client
                } else {
                    boxes[id, default: ClientBox()].append([pageBounds], transform: boxTransform)
                    boxes[id]?.isFixedToViewport = box.isViewportFixed
                    if box.usesTextControl || box.node.isRangeInput { boxes[id]?.control = box }
                    if box.node.tag == "svg" {
                        let origin = space.map(box.contentBox(in: local)).origin
                        boxes[id]?.svgTransform = boxTransform.affine(from: origin)
                    }
                    if !box.isInlineContainer {
                        // CSSOM View measures the padding edge before transforms.
                        let gutters = box.scrollbarGutters
                        let padding = local.inset(by: box.border).inset(by: gutters).size
                        boxes[id]?.used = box.used
                        boxes[id]?.isAbsolutelyPositioned = box.outOfFlow
                        boxes[id]?.borderOffset = CGPoint(
                            x: box.border.left + gutters.left,
                            y: box.border.top + gutters.top
                        )
                        boxes[id]?.size = box.node === viewportElement ? viewport : padding
                        boxes[id]?.scrollSize = CGSize(
                            width: padding.width + box.scrollableExtent.width,
                            height: padding.height + box.scrollableExtent.height
                        )
                    }
                }
                if box.positioning == .relative {
                    // CSS Position 3 §3.4. The translation already includes resolution
                    // of auto against the opposite side. Keep both specified values
                    // when the pair is over-constrained. Transforms follow this step.
                    let x = local.origin.x - (point.x + box.frame.origin.x)
                    let y = local.origin.y - (point.y + box.frame.origin.y)
                    if box.isInlineContainer { boxes[id]?.used = CSSUsedBox() }
                    boxes[id]?.used?.inset = (
                        top: y,
                        right: box.value(.right, parentSize.width) ?? -x,
                        bottom: box.value(.bottom, parentSize.height) ?? -y,
                        left: x
                    )
                }
                // In quirks mode the body exposes the viewport's scroll position
                // unless both it and its parent have scrollable overflow.
                if box.node === root { rootScrollable = box.overflow.scrollable }
                if box.node === viewportElement,
                    box.node === root || !(rootScrollable && box.overflow.scrollable)
                {
                    boxes[id]?.scrollsViewport = true
                    boxes[id]?.scrollOffset = initial.scroll
                    boxes[id]?.scrollSize = CGSize(
                        width: max(viewport.width, frame.width + scrollableExtent.width),
                        height: max(viewport.height, frame.height + scrollableExtent.height)
                    )
                } else if box.node !== root, box.isScrollContainer {
                    boxes[id]?.scrollOffset = box.scrollOffset
                    boxes[id]?.scrollContainer = box
                }
                offsets.enter(
                    box,
                    origin: fragments?.origin ?? layout.origin,
                    client: &boxes[id, default: ClientBox()]
                )
                boxes[id]?.pageOrigin = fragments?.origin ?? layout.origin
            }
            if path?.isEmpty == true { return }
            let content = box.scrolledContent(in: local)
            let origin = space.map(content).origin
            offsets.scroll.x += box.scrollOffset.x
            offsets.scroll.y += box.scrollOffset.y
            for (fragment, target) in box.interactionFragments {
                let shift = sticky?.lineOffset(of: target) ?? .zero
                let fragment = fragment.offsetBy(dx: shift.x, dy: shift.y)
                let rect = fragment.offsetBy(dx: origin.x, dy: origin.y)
                let start = CGPoint(
                    x: fragment.minX + content.minX + offsets.scroll.x,
                    y: fragment.minY + content.minY + offsets.scroll.y
                )
                box.forEachInlineAncestor(of: target) { id in
                    lines[id, default: InlineRects(origin: start)].rects.appendFragment(rect)
                }
            }
            let childPerspective = box.childPerspective(in: pageBounds)
            let contentTransform =
                boxTransform.isIdentity || box.preserves3D ? boxTransform : boxTransform.flatteningContents
            for child in path?.prefix(1) ?? box.children[...] {
                let fixed = child.isViewportFixed || child.isTopLayer
                var offsets = offsets
                for case let scroller? in child.bypassedScrollers.lazy.map(\.box) {
                    offsets.scroll.x -= scroller.scrollOffset.x
                    offsets.scroll.y -= scroller.scrollOffset.y
                }
                visit(
                    child,
                    at: fixed ? .zero : child.attachmentOrigin(content.origin),
                    in: fixed ? viewportSpace : space,
                    transform: fixed ? .identity : contentTransform,
                    parentPerspective: fixed ? nil : childPerspective,
                    parentSize: box.isInlineContainer ? parentSize : content.size,
                    offsets: offsets,
                    path: path?.dropFirst()
                )
            }
        }
        visit(
            self,
            at: CGPoint(x: -scroll.x, y: -scroll.y),
            in: viewportSpace,
            transform: .identity,
            parentPerspective: nil,
            parentSize: viewport,
            offsets: initial,
            path: path
        )
        return boxes
    }
}

extension Transform3D {
    /// The map from coordinates relative to `origin`. Perspective has no affine equivalent, so
    /// it contributes the scale and direction at the origin itself.
    fileprivate func affine(from origin: CGPoint) -> CGAffineTransform? {
        guard let start = project(origin),
            let x = project(CGPoint(x: origin.x + 1, y: origin.y)),
            let y = project(CGPoint(x: origin.x, y: origin.y + 1))
        else { return nil }
        return CGAffineTransform(
            a: x.x - start.x,
            b: x.y - start.y,
            c: y.x - start.x,
            d: y.y - start.y,
            tx: start.x,
            ty: start.y
        )
    }
}
