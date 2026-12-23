import CSS
import CoreGraphics
import DOM
import Foundation

/// SVG 2 §8.9. The viewport dimension that a percentage refers to.
package enum SVGAxis: Sendable {
    case horizontal, vertical, other
}

/// What relative SVG lengths of one element refer to: its nearest viewport and its font.
package struct SVGLengthContext {
    private let viewport: CGSize
    private let lengths: CSSLength

    init(viewport: CGSize, lengths: CSSLength) {
        self.viewport = viewport
        self.lengths = lengths
    }

    /// An element without a layout keeps the dimensions its ancestors declare in user units.
    package init(withoutLayout node: Node?) {
        let svg = node?.parent?.elementAncestors.first { $0.namespace == .svg && $0.tag == "svg" }
        viewport =
            svg.map { svg in
                SVGViewBox(svg["viewBox"]).map { CGSize(width: $0.width, height: $0.height) }
                    ?? SVGImage.intrinsicSize(svg)
            } ?? .zero
        lengths = CSSLength(fontSize: 16, viewport: viewport)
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
        switch lengths.evaluate(text, basis: basis(axis)) {
        case .number(let value), .length(let value): return value
        case nil: return nil
        }
    }
}

extension SVGImage {
    /// The path of a shape with its lengths resolved for the element. The path starts and
    /// proceeds as SVG 2 §10 defines, which decides where a distance along it falls.
    package static func measurablePath(
        for node: Node,
        lengths: @autoclosure () -> SVGLengthContext
    ) -> CGPath? {
        var context: SVGLengthContext?
        func number(_ name: String, _ axis: SVGAxis) -> Double? {
            guard let text = node[name] else { return nil }
            if let (value, unit) = svgDimension(text), unit.isEmpty || unit == "px" { return value }
            let resolved = context ?? lengths()
            context = resolved
            return resolved.value(text, axis)
        }
        guard node.tag == "rect" else { return path(for: node, number: number) }
        guard let path = path(for: node, number: number) else { return nil }
        let bounds = path.boundingBoxOfPath
        guard !path.isRect(nil), !bounds.isEmpty else { return path }
        // Core Graphics starts a rounded rectangle elsewhere on its outline.
        let rawX = number("rx", .horizontal).flatMap { $0 < 0 ? nil : $0 }
        let rawY = number("ry", .vertical).flatMap { $0 < 0 ? nil : $0 }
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
