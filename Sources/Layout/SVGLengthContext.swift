import CSS
import CoreGraphics
import DOM
import Foundation

/// SVG 2 §8.9. The viewport dimension that a percentage refers to.
package enum SVGAxis: Sendable {
    case horizontal, vertical, other
}

/// What the painted fragment has needed so far from outside its `svg` element.
final class SVGDependencies {
    let owner: Node
    private(set) var usesViewport = false
    /// An element in another `svg` element, such as a gradient in a shared list of definitions.
    var usesOtherElements = false

    init(owner: Node) { self.owner = owner }

    /// Every viewport and container unit has one of these letters, and no other relative unit.
    func note(_ text: String) {
        guard !usesViewport else { return }
        usesViewport = text.utf8.contains { [0x56, 0x76, 0x51, 0x71].contains($0) }
    }
}

/// What relative SVG lengths of one element refer to: its nearest viewport and its font.
package struct SVGLengthContext {
    private let viewport: CGSize
    private let lengths: CSSLength
    private let dependencies: SVGDependencies?

    init(viewport: CGSize, lengths: CSSLength, dependencies: SVGDependencies? = nil) {
        self.viewport = viewport
        self.lengths = lengths
        self.dependencies = dependencies
    }

    /// An element without a layout keeps the dimensions its ancestors declare in user units.
    package init(withoutLayout node: Node?) {
        let svg = node?.parent?.elementAncestors.first { $0.namespace == .svg && $0.tag == "svg" }
        viewport =
            svg.map { svg in
                SVGViewBox(svg["viewBox"])?.size
                    ?? SVGNaturalSize(svg, lengths: CSSLength(fontSize: 16, viewport: .zero)).size
            } ?? .zero
        lengths = CSSLength(fontSize: 16, viewport: viewport)
        dependencies = nil
    }

    /// The size of 100% along an axis.
    package func basis(_ axis: SVGAxis) -> Double {
        switch axis {
        case .horizontal: viewport.width
        case .vertical: viewport.height
        case .other:
            ((viewport.width * viewport.width + viewport.height * viewport.height) / 2).squareRoot()
        }
    }

    /// Resolves a number, length, percentage or calculation in user units.
    package func value(_ text: String, _ axis: SVGAxis) -> Double? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        dependencies?.note(text)
        switch lengths.evaluate(text, basis: basis(axis)) {
        case .number(let value), .length(let value): return value
        case nil: return nil
        }
    }
}

/// The value of a plain number or pixel length, which needs no context.
func svgUserUnits(_ text: String) -> Double? {
    guard let first = text.utf8.first, first < 0x3A, let last = text.utf8.last else { return nil }
    // Every other number ends in a digit or a point, and so does no other length.
    if last < 0x3A, last != 0x25, last != 0x29 { return cssNumber(text) }
    return text.hasSuffix("px") ? cssNumber(String(text.dropLast(2))) : nil
}

extension SVGImage {
    /// The outline of a shape. The computed value of a geometry property comes before its attribute.
    static func path(
        for node: Node,
        style: ComputedStyle,
        lengths: @autoclosure () -> SVGLengthContext
    ) -> CGPath? {
        if node.tag == "path", let data = style["d"] {
            return svgPathData(cssPathData(data) ?? data)
        }
        if node.tag == "polyline" || node.tag == "polygon", let points = style["points"] {
            let numbers = SVGNumbers(points).values
            guard numbers.count >= 4, numbers.count.isMultiple(of: 2) else { return nil }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: numbers[0], y: numbers[1]))
            for index in stride(from: 2, to: numbers.count, by: 2) {
                path.addLine(to: CGPoint(x: numbers[index], y: numbers[index + 1]))
            }
            if node.tag == "polygon" { path.closeSubpath() }
            return path
        }
        var context: SVGLengthContext?
        return path(for: node) { name, axis in
            guard let text = style[name] ?? node[name] else { return nil }
            if let value = svgUserUnits(text) { return value }
            let resolved = context ?? lengths()
            context = resolved
            return resolved.value(text, axis)
        }
    }

    /// The path of a shape with its lengths resolved for the element. The path starts and
    /// proceeds as SVG 2 §10 defines, which decides where a distance along it falls.
    package static func measurablePath(
        for node: Node,
        style: ComputedStyle = [:],
        lengths: @autoclosure () -> SVGLengthContext
    ) -> CGPath? {
        guard let path = path(for: node, style: style, lengths: lengths()) else { return nil }
        guard node.tag == "rect" else { return path }
        let bounds = path.boundingBoxOfPath
        guard !path.isRect(nil), !bounds.isEmpty else { return path }
        // Core Graphics starts a rounded rectangle elsewhere on its outline.
        func radius(_ name: String, _ axis: SVGAxis) -> Double? {
            guard let text = style[name] ?? node[name],
                let value = svgUserUnits(text) ?? lengths().value(text, axis), value >= 0
            else { return nil }
            return value
        }
        let rawX = radius("rx", .horizontal)
        let rawY = radius("ry", .vertical)
        let rx = min(rawX ?? rawY ?? 0, bounds.width / 2)
        let ry = min(rawY ?? rawX ?? 0, bounds.height / 2)
        let outline = CGMutablePath()
        func side(to end: CGPoint, corner: CGPoint) {
            outline.addLine(to: end)
            addSVGArc(
                from: end,
                to: corner,
                rx: rx,
                ry: ry,
                rotation: 0,
                large: false,
                sweep: true,
                path: outline
            )
        }
        outline.move(to: CGPoint(x: bounds.minX + rx, y: bounds.minY))
        side(
            to: CGPoint(x: bounds.maxX - rx, y: bounds.minY),
            corner: CGPoint(x: bounds.maxX, y: bounds.minY + ry)
        )
        side(
            to: CGPoint(x: bounds.maxX, y: bounds.maxY - ry),
            corner: CGPoint(x: bounds.maxX - rx, y: bounds.maxY)
        )
        side(
            to: CGPoint(x: bounds.minX + rx, y: bounds.maxY),
            corner: CGPoint(x: bounds.minX, y: bounds.maxY - ry)
        )
        side(
            to: CGPoint(x: bounds.minX, y: bounds.minY + ry),
            corner: CGPoint(x: bounds.minX + rx, y: bounds.minY)
        )
        outline.closeSubpath()
        return outline
    }
}
