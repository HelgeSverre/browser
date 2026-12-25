import CSS
import CoreGraphics
import DOM
import Graphics

/// CSS Display 4 §4. A hidden box paints nothing and receives no clicks, but it keeps its place
/// in the layout and its descendants can be visible.
extension Engine {
    func hasVisibleDescendant(_ box: Box) -> Bool {
        if box.node.tag == "svg" { return !visibleShapes(in: box).isEmpty }
        return box.children.contains { child in
            child.style["visibility"].map { !Box.isVisibilityHidden($0) } == true
                || hasVisibleDescendant(child)
        }
    }

    /// The visible shapes of a hidden `svg` element in the coordinate system of its content box.
    /// A click in a visible `svg` element has that element as its target.
    func visibleShapes(in box: Box) -> [(node: Node, path: CGPath)] {
        let size = box.contentBox(in: box.frame).size
        if let cached = box.visibleShapes, cached.size == size { return cached.shapes }
        let fragment = SVGBounds(box, in: nil, engine: self)
        var shapes: [(node: Node, path: CGPath)] = []
        func visit(_ node: Node, _ style: ComputedStyle) {
            guard style["display"] != "none" else { return }
            if ["svg", "g", "a", "switch"].contains(node.tag) {
                for child in node.children where child.isElement {
                    visit(child, fragment.style(of: child, inheriting: style))
                }
                return
            }
            let lengths = fragment.lengths(of: node, style: style)
            guard !Box.isVisibilityHidden(style["visibility"]),
                let path = SVGImage.path(
                    for: node,
                    number: { name, axis in node[name].flatMap { lengths.value($0, axis) } }
                ),
                !path.isEmpty
            else { return }
            var transform = fragment.transform(from: node, toOutermost: true)
            if let shape = path.copy(using: &transform) { shapes.append((node, shape)) }
        }
        visit(box.node, box.style)
        box.visibleShapes = (size, shapes)
        return shapes
    }
}
