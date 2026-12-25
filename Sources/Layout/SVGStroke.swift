import CSS
import CoreGraphics
import DOM
import Foundation

/// SVG 2 §13.5. How the outline of an element is stroked, in user units.
package struct SVGStroke {
    let width: Double
    let cap: CGLineCap
    let join: CGLineJoin
    let miterLimit: Double
    /// Alternating dashes and gaps. Empty for a solid line.
    private(set) var dashes: [CGFloat] = []
    private var offset = 0.0

    /// Returns nil when the stroke has no width.
    package init?(_ style: [String: String], lengths: @autoclosure () -> SVGLengthContext) {
        func length(_ text: String) -> Double? { svgUserUnits(text) ?? lengths().value(text, .other) }
        width = style["stroke-width"].flatMap(length) ?? 1
        guard width > 0 else { return nil }
        switch style["stroke-linecap"] {
        case "round": cap = .round
        case "square": cap = .square
        default: cap = .butt
        }
        switch style["stroke-linejoin"] {
        case "round": join = .round
        case "bevel": join = .bevel
        default: join = .miter
        }
        let limits = CSSLength(fontSize: 16, viewport: .zero)
        if let text = style["stroke-miterlimit"], case .number(let limit)? = limits.evaluate(text, basis: 0) {
            miterLimit = max(1, limit)
        } else {
            miterLimit = 4
        }
        guard let text = style["stroke-dasharray"], text != "none",
            let values = svgLengthList(text)?.compactMap(length), values.allSatisfy({ $0 >= 0 })
        else { return }
        let total = values.reduce(0, +)
        guard total > 0, total.isFinite else { return }
        dashes = (values.count.isMultiple(of: 2) ? values : values + values).map { CGFloat($0) }
        offset = style["stroke-dashoffset"].flatMap(length) ?? 0
    }

    /// SVG 2 §9.6.1. An author's path length rescales distances along the path.
    private func scale(_ node: Node?, _ path: CGPath) -> Double? {
        guard let declared = node?["pathLength"].flatMap(cssNumber), declared >= 0 else { return 1 }
        let scale = SVGPathMeasure(path).length / declared
        return scale > 0 && scale.isFinite ? scale : nil
    }

    /// The dash pattern for a path and the distance into it at the start. Nil for a solid line.
    private func pattern(on path: CGPath, of node: Node?) -> (phase: CGFloat, lengths: [CGFloat])? {
        guard !dashes.isEmpty, let scale = scale(node, path) else { return nil }
        let lengths = dashes.map { $0 * CGFloat(scale) }
        let period: CGFloat = lengths.reduce(0, +)
        guard period > 0, period.isFinite else { return nil }
        let phase = CGFloat(offset * scale).truncatingRemainder(dividingBy: period)
        return (phase < 0 ? phase + period : phase, lengths)
    }

    /// Sets the line attributes for a path of an element.
    func apply(to context: CGContext, for path: CGPath, of node: Node?) {
        context.setLineWidth(width)
        context.setLineCap(cap)
        context.setLineJoin(join)
        context.setMiterLimit(miterLimit)
        guard let (phase, lengths) = pattern(on: path, of: node) else { return }
        context.setLineDash(phase: phase, lengths: lengths)
    }

    /// The area that the stroke covers.
    package func outline(of path: CGPath, node: Node) -> CGPath {
        let line = pattern(on: path, of: node).map {
            path.copy(dashingWithPhase: $0.phase, lengths: $0.lengths)
        }
        return (line ?? path).copy(
            strokingWithWidth: width,
            lineCap: cap,
            lineJoin: join,
            miterLimit: miterLimit
        )
    }
}
