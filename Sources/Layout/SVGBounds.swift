import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import Platform

/// The geometry of the elements in one rendered SVG fragment. The outermost `svg` element has a
/// layout box. Its descendants have styles and coordinate systems but no boxes of their own.
struct SVGBounds {
    let sheet: StyleSheet
    let fonts: FontBook
    let viewport: CGSize
    let rootFontSize: Double
    let root: Node
    let rootStyle: [String: String]
    let rootSize: CGSize
    /// Percentages on the outermost `svg` element refer to its containing block.
    private let containerSize: CGSize
    private let stack = NativeStackLimit()

    init(_ box: Box, in container: Box?, engine: Engine) {
        sheet = engine.sheet
        fonts = engine.fonts
        viewport = engine.viewport
        rootFontSize = box.rootFontSize
        root = box.node
        var style = box.style
        style["font-size"] = "\(box.fontSize)px"
        rootStyle = style
        rootSize = box.contentBox(in: box.frame).size
        containerSize = container.map { $0.contentBox(in: $0.frame).size } ?? engine.viewport
    }

    /// Resolve the font size while descending so nested relative sizes compound once.
    func style(of node: Node, inheriting parent: [String: String]) -> [String: String] {
        var style = sheet.style(for: node, inheriting: parent)
        let inherited = pixels(parent["font-size"]) ?? 16
        let lengths = CSSLength(fontSize: inherited, viewport: viewport, rootFontSize: rootFontSize)
        style["font-size"] = "\(lengths.resolve(style["font-size"] ?? "", basis: inherited) ?? inherited)px"
        return style
    }

    /// Returns nil when an ancestor is not rendered.
    func style(of node: Node) -> [String: String]? {
        var style = rootStyle
        for ancestor in node.elementAncestors.prefix(while: { $0 !== root }).reversed() {
            guard style["display"] != "none" else { return nil }
            style = self.style(of: ancestor, inheriting: style)
        }
        return style
    }

    func fontSize(_ style: [String: String]) -> Double { pixels(style["font-size"]) ?? 16 }

    /// CSS lengths in the element's font.
    func lengths(_ style: [String: String]) -> CSSLength {
        CSSLength(fontSize: fontSize(style), viewport: viewport, rootFontSize: rootFontSize)
    }

    /// SVG attribute lengths, whose percentages refer to the element's nearest viewport.
    func lengths(of node: Node, style: [String: String]) -> SVGLengthContext {
        SVGLengthContext(viewport: enclosingViewport(of: node), lengths: lengths(style))
    }

    private func enclosingViewport(of node: Node) -> CGSize {
        guard node !== root else { return containerSize }
        guard let svg = node.parent?.elementAncestors.first(where: { $0 === root || $0.tag == "svg" })
        else { return rootSize }
        if let viewBox = SVGViewBox(svg["viewBox"]) {
            return CGSize(width: viewBox.width, height: viewBox.height)
        }
        return extent(of: svg)
    }

    /// The size of the viewport that an `svg` element establishes.
    private func extent(of svg: Node) -> CGSize {
        guard svg !== root, let style = style(of: svg) else { return rootSize }
        let lengths = lengths(of: svg, style: style)
        return CGSize(
            width: svg["width"].flatMap { lengths.value($0, .horizontal) } ?? lengths.basis(.horizontal),
            height: svg["height"].flatMap { lengths.value($0, .vertical) } ?? lengths.basis(.vertical)
        )
    }

    /// Maps the coordinate system for the contents of an element to that of its parent.
    private func transform(of node: Node) -> CGAffineTransform {
        guard node.tag == "svg" else { return SVGImage.transform(of: node) }
        let size = extent(of: node)
        let contents =
            SVGViewBox(node["viewBox"]).map {
                SVGImage.viewportTransform($0, to: size, preserveAspectRatio: node["preserveAspectRatio"])
            } ?? .identity
        guard node !== root else { return contents }
        let lengths = lengths(of: node, style: style(of: node) ?? rootStyle)
        let offset = CGAffineTransform(
            translationX: node["x"].flatMap { lengths.value($0, .horizontal) } ?? 0,
            y: node["y"].flatMap { lengths.value($0, .vertical) } ?? 0
        )
        return contents.concatenating(offset).concatenating(SVGImage.transform(of: node))
    }

    /// SVG 2 §4.6.3. Maps the element's coordinate system to its nearest ancestor viewport,
    /// or to the content box of the outermost `svg` element.
    func transform(from node: Node, toOutermost: Bool) -> CGAffineTransform {
        var matrix = CGAffineTransform.identity
        for ancestor in node.elementAncestors {
            matrix = matrix.concatenating(transform(of: ancestor))
            if ancestor === root || (!toOutermost && ancestor !== node && ancestor.tag == "svg") { break }
        }
        return matrix
    }

    /// SVG 2 §8.10. An object bounding box covers the fill geometry of an element and its
    /// descendants in the element's own user space. Strokes and clipping do not affect it.
    /// Returns nil when nothing in the subtree is rendered.
    func box(of node: Node, style: [String: String]) -> CGRect? {
        guard stack.hasSpace, style["display"] != "none" else { return nil }
        let lengths = lengths(of: node, style: style)
        func number(_ name: String, _ axis: SVGAxis) -> Double? {
            node[name].flatMap { lengths.value($0, axis) }
        }
        switch node.tag {
        case "svg", "g", "a", "switch":
            if let text = node.svgTextRoot { return textLayout(of: text)?.bounds(of: node) }
            return node.children.reduce(nil as CGRect?) { bounds, child in
                guard child.isElement, child.namespace == .svg,
                    let box = box(of: child, style: self.style(of: child, inheriting: style))
                else { return bounds }
                let mapped = box.applying(transform(of: child))
                return bounds?.union(mapped) ?? mapped
            }
        case "image", "foreignobject", "foreignObject":
            guard let width = number("width", .horizontal), let height = number("height", .vertical) else {
                return nil
            }
            return CGRect(
                x: number("x", .horizontal) ?? 0,
                y: number("y", .vertical) ?? 0,
                width: max(0, width),
                height: max(0, height)
            )
        case "text", "tspan", "textpath", "textPath":
            return node.svgTextRoot.flatMap(textLayout)?.bounds(of: node)
        default:
            guard let path = SVGImage.path(for: node, number: number), !path.isEmpty else { return nil }
            return path.boundingBoxOfPath
        }
    }

    /// Returns nil when the text element is not rendered.
    func textLayout(of text: Node) -> SVGTextLayout? {
        guard let style = style(of: text), style["display"] != "none" else { return nil }
        return SVGTextLayout(text, style: style, in: self)
    }

    private func pixels(_ value: String?) -> Double? {
        value.flatMap { $0.hasSuffix("px") ? Double($0.dropLast(2)) : nil }
    }
}

extension Node {
    /// The `text` element that lays out this element's characters, including the element itself.
    package var svgTextRoot: Node? {
        guard namespace == .svg else { return nil }
        for element in elementAncestors {
            guard element.namespace == .svg else { return nil }
            if element.tag == "text" { return element }
            guard ["tspan", "textPath", "textpath", "a"].contains(element.tag) else { return nil }
        }
        return nil
    }
}

extension LayoutEngine {
    /// Finds the outermost `svg` element around a node. Returns nil when it is not rendered.
    private func svgFragment(of node: Node) -> SVGBounds? {
        let ancestors = node.elementAncestors.prefix { $0.namespace == .svg }
        guard let outermost = ancestors.last(where: { $0.tag == "svg" }) else { return nil }
        var pending: [(box: Box, container: Box?)] = [(root, nil)]
        while let (box, container) = pending.popLast() {
            guard box.node === outermost, !box.isGenerated else {
                pending.append(contentsOf: box.children.map { ($0, box) })
                continue
            }
            return SVGBounds(box, in: container, engine: engine)
        }
        return nil
    }

    /// The object bounding box of an SVG element, or nil when it is not rendered.
    package func svgBoundingBox(of node: Node) -> CGRect? {
        guard let fragment = svgFragment(of: node), let style = fragment.style(of: node) else { return nil }
        return fragment.box(of: node, style: style)
    }

    /// Maps an element's coordinates to its nearest viewport, or to the content box of the
    /// outermost `svg` element. Returns nil when the element is not rendered.
    package func svgTransform(of node: Node, toOutermost: Bool) -> CGAffineTransform? {
        guard let fragment = svgFragment(of: node), let style = fragment.style(of: node),
            style["display"] != "none"
        else { return nil }
        return fragment.transform(from: node, toOutermost: toOutermost)
    }

    package func svgLengths(of node: Node) -> SVGLengthContext? {
        guard let fragment = svgFragment(of: node), let style = fragment.style(of: node) else { return nil }
        return fragment.lengths(of: node, style: style)
    }

    /// The laid out characters of a `text` element, or nil when it is not rendered.
    package func svgTextLayout(of text: Node) -> SVGTextLayout? {
        svgFragment(of: text)?.textLayout(of: text)
    }
}
