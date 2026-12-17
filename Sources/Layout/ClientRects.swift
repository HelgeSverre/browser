import DOM
import Foundation

/// Logical CSS pixels and the rendering settings that affect layout at that size.
public struct LayoutViewport: Sendable, Equatable {
    public let size: CGSize
    public let scroll: Double
    public let scale: Double
    public let scrollbarStyle: ScrollbarStyle

    public init(
        size: CGSize,
        scroll: Double = 0,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) {
        self.size = size
        self.scroll = scroll
        self.scale = scale
        self.scrollbarStyle = scrollbarStyle
    }
}

package struct ClientBox {
    package var rects: [CGRect] = []
    package var size: CGSize = .zero
    var control: Box?
}

extension Box {
    func positionedFrame(at point: CGPoint, parentSize: @autoclosure () -> CGSize) -> CGRect {
        var local = frame.offsetBy(dx: point.x, dy: point.y)
        if positioning == .relative {
            let size = parentSize()
            local.origin.x += value("left", size.width) ?? -(value("right", size.width) ?? 0)
            local.origin.y += value("top", size.height) ?? -(value("bottom", size.height) ?? 0)
        }
        return local
    }

    func forEachInlineAncestor(of target: Node, _ visit: (ObjectIdentifier) -> Void) {
        var element: Node? = target
        while let inline = element, inline !== node {
            visit(ObjectIdentifier(inline))
            element = inline.parent
        }
    }

    /// CSSOM View uses unsnapped, unclipped border boxes, even for invisible content.
    /// Walk the formatting tree in content order without painting or entering child pages.
    func clientBoxes(scroll: Double, scale: Double, viewport: CGSize) -> [ObjectIdentifier: ClientBox] {
        var boxes: [ObjectIdentifier: ClientBox] = [:]
        let root = node.nodeDocument?.firstElementChild
        let viewportElement =
            node.nodeDocument?.quirksMode == true
            ? root?.children.first { $0.namespace == .html && $0.tag == "body" } : root
        var lines: [ObjectIdentifier: [CGRect]] = [:]
        let viewportSpace = PaintSpace(scale: scale)
        func visit(_ box: Box, at point: CGPoint, in parent: PaintSpace, parentSize: CGSize) {
            guard !box.isGenerated, box.node.tag != "#text" else { return }
            let space = parent.translated(by: box)
            let local = box.positionedFrame(at: point, parentSize: parentSize)
            if box.node.isElement, box.display != "contents" {
                let id = ObjectIdentifier(box.node)
                if box.isInlineContainer, let fragments = lines[id] {
                    boxes[id] = ClientBox(rects: fragments)
                } else {
                    boxes[id, default: ClientBox()].rects.append(space.map(local))
                    if box.usesTextControl || box.node.isRangeInput { boxes[id]?.control = box }
                    if !box.isInlineContainer {
                        // CSSOM View measures the padding edge before transforms.
                        boxes[id]?.size =
                            box.node === viewportElement ? viewport : local.inset(by: box.border).size
                    }
                }
            }
            let content = box.scrolledContent(in: local)
            let origin = space.map(content).origin
            for (fragment, target) in box.interactionFragments {
                let rect = fragment.offsetBy(dx: origin.x, dy: origin.y)
                box.forEachInlineAncestor(of: target) { id in
                    lines[id, default: []].appendFragment(rect)
                }
            }
            for child in box.children {
                let fixed = child.positioning == .fixed
                visit(
                    child,
                    at: fixed ? .zero : content.origin,
                    in: fixed ? viewportSpace : space,
                    parentSize: local.size
                )
            }
        }
        visit(self, at: CGPoint(x: 0, y: -scroll), in: viewportSpace, parentSize: viewport)
        return boxes
    }
}
