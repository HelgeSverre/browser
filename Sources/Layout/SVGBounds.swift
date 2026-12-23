import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import Platform

/// SVG 2 §8.10. An object bounding box covers the fill geometry of an element and its
/// descendants in the element's own user space. Strokes and clipping do not affect it.
struct SVGBounds {
    let sheet: StyleSheet
    let fonts: FontBook
    let viewport: CGSize
    let rootFontSize: Double
    private let stack = NativeStackLimit()

    /// Resolve the font size while descending so nested relative sizes compound once.
    func style(of node: Node, inheriting parent: [String: String]) -> [String: String] {
        var style = sheet.style(for: node, inheriting: parent)
        let inherited = pixels(parent["font-size"]) ?? 16
        let lengths = CSSLength(fontSize: inherited, viewport: viewport, rootFontSize: rootFontSize)
        style["font-size"] = "\(lengths.resolve(style["font-size"] ?? "", basis: inherited) ?? inherited)px"
        return style
    }

    /// Returns nil when nothing in the subtree is rendered.
    func box(of node: Node, style: [String: String]) -> CGRect? {
        guard stack.hasSpace, style["display"] != "none" else { return nil }
        switch node.tag {
        case "svg", "g", "a", "switch":
            return node.children.reduce(nil as CGRect?) { bounds, child in
                guard child.isElement, child.namespace == .svg,
                    let box = box(of: child, style: self.style(of: child, inheriting: style))
                else { return bounds }
                var transform = SVGImage.transform(of: child)
                if child.tag == "svg" {
                    transform = transform.translatedBy(
                        x: svgNumber(child["x"]) ?? 0,
                        y: svgNumber(child["y"]) ?? 0
                    )
                }
                let mapped = box.applying(transform)
                return bounds?.union(mapped) ?? mapped
            }
        case "image", "foreignobject", "foreignObject":
            guard let width = svgNumber(node["width"]), let height = svgNumber(node["height"]) else {
                return nil
            }
            return CGRect(
                x: svgNumber(node["x"]) ?? 0,
                y: svgNumber(node["y"]) ?? 0,
                width: max(0, width),
                height: max(0, height)
            )
        case "text", "tspan", "textpath", "textPath":
            return textBox(of: node, style: style)
        default:
            guard let path = SVGImage.path(for: node), !path.isEmpty else { return nil }
            return path.boundingBoxOfPath
        }
    }

    /// SVG 2 §11.5. A line of text is as tall as its font's ascent and descent and starts at
    /// the first position given by the element or its text ancestors.
    private func textBox(of node: Node, style: [String: String]) -> CGRect? {
        let text = node.textContent.split { " \t\n\r".contains($0) }.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let font = Box.cascade(style: style, size: pixels(style["font-size"]) ?? 16, fonts: fonts).primary
        let line = CTLineCreateWithAttributedString(attributedText(text, font: font, spacing: .init()))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        func position(_ name: String) -> Double {
            var current: Node? = node
            while let element = current, element.namespace == .svg, element.tag != "svg" {
                if let value = svgNumber(element[name]) { return value }
                current = element.parent
            }
            return 0
        }
        let anchor =
            switch style["text-anchor"] {
            case "middle": width / 2
            case "end": width
            default: 0.0
            }
        let ascent = CTFontGetAscent(font)
        return CGRect(
            x: position("x") - anchor,
            y: position("y") - ascent,
            width: width,
            height: ascent + CTFontGetDescent(font)
        )
    }

    private func pixels(_ value: String?) -> Double? {
        value.flatMap { $0.hasSuffix("px") ? Double($0.dropLast(2)) : nil }
    }
}

extension LayoutEngine {
    /// The object bounding box of an SVG element, or nil when it is not rendered.
    package func svgBoundingBox(of node: Node) -> CGRect? {
        let ancestors = node.elementAncestors.prefix { $0.namespace == .svg }
        guard let outermost = ancestors.last(where: { $0.tag == "svg" }) else { return nil }
        var pending = [root]
        while let box = pending.popLast() {
            guard box.node === outermost, !box.isGenerated else {
                pending.append(contentsOf: box.children)
                continue
            }
            let bounds = SVGBounds(
                sheet: engine.sheet,
                fonts: engine.fonts,
                viewport: engine.viewport,
                rootFontSize: box.rootFontSize
            )
            var style = box.style
            style["font-size"] = "\(box.fontSize)px"
            for ancestor in ancestors.prefix(while: { $0 !== outermost }).reversed() {
                guard style["display"] != "none" else { return nil }
                style = bounds.style(of: ancestor, inheriting: style)
            }
            return bounds.box(of: node, style: style)
        }
        return nil
    }
}
