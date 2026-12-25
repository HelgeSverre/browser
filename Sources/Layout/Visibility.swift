import CSS
import CoreGraphics
import DOM
import Graphics

extension Box {
    /// CSS 2 §17.5.5. A collapsed row or column shows none of its content.
    var isCollapsedTrack: Bool {
        style["visibility"]?.lowercased() == "collapse" && isTableTrack
    }

    /// CSS 2.2 §17.6.1.1. In the separated-borders model, empty cells with `empty-cells: hide`
    /// suppress their borders and backgrounds (including track backgrounds).
    var hidesEmptyTableCell: Bool {
        isTableCell && collapsedBorder == nil
            && style["empty-cells"]?.lowercased() == "hide"
            && isEmptyTableCell
    }

    private var isEmptyTableCell: Bool {
        guard !isHidden else { return true }
        for child in children where !child.isCollapsibleWhitespace {
            if child.positioning == .absolute || child.positioning == .fixed { continue }
            if child.node.tag == "#text" {
                if !child.isHidden { return false }
                continue
            }
            return false
        }
        return true
    }

    /// The bitmap and the shapes of an `svg` element depend on the styles of its descendants.
    func discardSVGImage() {
        image = nil
        visibleShapes = nil
    }
}

/// CSS Display 4 §4. A hidden box paints nothing and receives no clicks, but it keeps its place
/// in the layout and its descendants can be visible.
extension Engine {
    func hasVisibleDescendant(_ box: Box) -> Bool {
        if box.node.tag == "svg" { return !visibleShapes(in: box).isEmpty }
        return box.children.contains { child in
            !child.isCollapsedTrack
                && (child.style["visibility"].map { !Box.isVisibilityHidden($0) } == true
                    || hasVisibleDescendant(child))
        }
    }

    /// The visible shapes of a hidden `svg` element in the coordinate system of its content box.
    /// A click in a visible `svg` element has that element as its target.
    func visibleShapes(in box: Box) -> [(node: Node, path: CGPath)] {
        let size = box.contentBox(in: box.frame).size
        if let cached = box.visibleShapes, cached.size == size { return cached.shapes }
        let root = SVGBounds(box, in: nil, engine: self)
        var shapes: [(node: Node, path: CGPath)] = []
        /// A copy that a `use` element shows is part of that element.
        func visit(
            _ node: Node,
            _ style: ComputedStyle,
            in fragment: SVGBounds,
            of use: Node?,
            placement: CGAffineTransform
        ) {
            guard style["display"] != "none" else { return }
            let isVisible = !Box.isVisibilityHidden(style["visibility"])
            let place = fragment.transform(from: node, toOutermost: true).concatenating(placement)
            func add(_ path: CGPath?) {
                var place = place
                if let shape = path?.copy(using: &place), !shape.isEmpty {
                    shapes.append((use ?? node, shape))
                }
            }
            func visitChildren() {
                for child in node.renderedSVGChildren {
                    let style = fragment.style(of: child, inheriting: style)
                    visit(child, style, in: fragment, of: use, placement: placement)
                }
            }
            switch node.tag {
            case "svg", "g", "a", "switch",
                "symbol" where fragment.instance?.target === node:
                visitChildren()
            case "use":
                let lengths = fragment.lengths(of: node, style: style)
                guard let shown = fragment.instance(of: node, style: style, lengths: lengths),
                    let target = shown.instance?.target
                else { return }
                visit(
                    target,
                    shown.style(of: target, inheriting: style),
                    in: shown,
                    of: use ?? node,
                    placement: fragment.offset(style, lengths).concatenating(place)
                )
            case "text", "tspan", "textPath", "textpath":
                if isVisible {
                    add(fragment.box(of: node, style: style).map { CGPath(rect: $0, transform: nil) })
                } else {
                    visitChildren()
                }
            case "image":
                if isVisible {
                    add(fragment.box(of: node, style: style).map { CGPath(rect: $0, transform: nil) })
                }
            case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
                let lengths = fragment.lengths(of: node, style: style)
                if isVisible { add(SVGImage.path(for: node, style: style, lengths: lengths)) }
            default: break
            }
        }
        visit(box.node, box.style, in: root, of: nil, placement: .identity)
        box.visibleShapes = (size, shapes)
        return shapes
    }
}
