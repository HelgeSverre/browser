import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

/// SVG 2 §14. What the area of a fill or stroke is painted with.
enum SVGBrush {
    case none
    case color(Color)
    case gradient(SVGGradient)
    case pattern(SVGPattern)
}

/// SVG 2 §14.2.3. The values of `color-interpolation`, which a keyword states in any case.
private enum ColorInterpolation: String, CaseIterable {
    case auto
    case sRGB
    case linearRGB

    init(_ computed: String?) {
        let keyword = computed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self = Self.allCases.first { keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame } ?? .auto
    }
}

/// SVG 2 §14.1. A gradient or pattern element followed by the elements it takes missing
/// attributes and contents from.
final class SVGPaintServer {
    enum Kind { case linear, radial, pattern }

    let kind: Kind
    let element: Node
    let style: ComputedStyle
    fileprivate private(set) var stops: [SVGGradient.Stop] = []
    private let templates: [Node]

    /// Returns nil for an element that is not a paint server or is not rendered.
    init?(_ element: Node, in fragment: SVGBounds, currentColor: Color) {
        guard let kind = Self.kind(of: element), let style = fragment.styleOfReference(element) else {
            return nil
        }
        self.kind = kind
        self.element = element
        self.style = style
        var templates = [element]
        while let next = fragment.element(templates.last?.svgReference), let other = Self.kind(of: next),
            (other == .pattern) == (kind == .pattern), !templates.contains(where: { $0 === next })
        {
            templates.append(next)
        }
        self.templates = templates
        guard kind != .pattern,
            let owner = templates.first(where: { $0.children.contains(where: Self.isStop) }),
            let ownerStyle = owner === element ? style : fragment.styleOfReference(owner)
        else { return }
        var offset = 0.0
        for stop in owner.children where Self.isStop(stop) {
            let style = fragment.style(of: stop, inheriting: ownerStyle)
            // SVG 2 §14.2.4. An offset is at least that of the stop before it.
            offset = max(offset, min(1, stop["offset"].flatMap(normalizedComponent) ?? 0))
            var color = Color(0, 0, 0, 1)
            switch style["stop-color"].flatMap(CSSPaintValue.init) {
            case .color(let value): color = value
            case .dependentColor(let value):
                let ink = style["color"].flatMap(parseColor) ?? currentColor
                color = parseColor(value, currentColor: ink) ?? ink
            default: break
            }
            color.w *= svgOpacity(style["stop-opacity"])
            stops.append(SVGGradient.Stop(offset: offset, color: color))
        }
    }

    private static func kind(of element: Node) -> Kind? {
        guard element.namespace == .svg else { return nil }
        switch element.tag {
        case "linearGradient": return .linear
        case "radialGradient": return .radial
        case "pattern": return .pattern
        default: return nil
        }
    }

    private static func isStop(_ node: Node) -> Bool { node.tag == "stop" && node.namespace == .svg }

    /// Contents come from the first element that has any.
    var content: Node {
        templates.first { $0.children.contains { $0.isElement && $0.namespace == .svg } } ?? element
    }

    func attribute(_ name: String) -> String? {
        for template in templates { if let value = template[name] { return value } }
        return nil
    }

    /// Geometry applies only between elements of the same kind.
    private func geometry(_ name: String) -> String? {
        for template in templates where template.tag == element.tag {
            if let value = template[name] { return value }
        }
        return nil
    }

    private func transform(_ name: String) -> CGAffineTransform {
        attribute(name).flatMap(SVGTransformFunction.parse).map(SVGTransformFunction.combined) ?? .identity
    }

    /// Lengths in the units of an attribute: user units or fractions of the bounding box.
    private func lengths(
        userSpace: Bool,
        in fragment: SVGBounds,
        viewport: CGSize
    ) -> (String, SVGAxis, Double) -> Double {
        let context = fragment.lengths(style, in: userSpace ? viewport : CGSize(width: 1, height: 1))
        return { name, axis, fraction in
            self.geometry(name).flatMap { context.value($0, axis) } ?? context.basis(axis) * fraction
        }
    }

    /// Returns nil when the server cannot paint this area, for which SVG uses the fallback color.
    func brush(for bounds: CGRect, viewport: CGSize, in fragment: SVGBounds) -> SVGBrush? {
        kind == .pattern
            ? pattern(for: bounds, viewport: viewport, in: fragment)
            : gradient(for: bounds, viewport: viewport, in: fragment)
    }

    private func gradient(for bounds: CGRect, viewport: CGSize, in fragment: SVGBounds) -> SVGBrush? {
        let userSpace = attribute("gradientUnits") == "userSpaceOnUse"
        guard userSpace || (bounds.width > 0 && bounds.height > 0) else { return nil }
        guard let last = stops.last else { return SVGBrush.none }
        guard stops.count > 1 else { return .color(last.color) }
        let length = lengths(userSpace: userSpace, in: fragment, viewport: viewport)
        let shape: SVGGradient.Shape
        if kind == .linear {
            let start = CGPoint(x: length("x1", .horizontal, 0), y: length("y1", .vertical, 0))
            let end = CGPoint(x: length("x2", .horizontal, 1), y: length("y2", .vertical, 0))
            guard start != end else { return .color(last.color) }
            shape = .linear(start, end)
        } else {
            let center = CGPoint(x: length("cx", .horizontal, 0.5), y: length("cy", .vertical, 0.5))
            let radius = length("r", .other, 0.5)
            guard radius > 0 else { return .color(last.color) }
            shape = .radial(
                focus: CGPoint(
                    x: geometry("fx") == nil ? center.x : length("fx", .horizontal, 0),
                    y: geometry("fy") == nil ? center.y : length("fy", .vertical, 0)
                ),
                focalRadius: max(0, length("fr", .other, 0)),
                center: center,
                radius: radius
            )
        }
        var transform = transform("gradientTransform")
        if !userSpace { transform = transform.concatenating(CGAffineTransform(mapping: bounds)) }
        let spread = attribute("spreadMethod").flatMap(SVGGradient.Spread.init) ?? .pad
        // SVG 2 §14.2.3. `auto` is as `sRGB`; only `linearRGB` changes how the stops blend.
        return .gradient(
            SVGGradient(
                shape: shape,
                stops: stops,
                spread: spread,
                transform: transform,
                interpolatesInLinearRGB: ColorInterpolation(style["color-interpolation"]) == .linearRGB
            )
        )
    }

    private func pattern(for bounds: CGRect, viewport: CGSize, in fragment: SVGBounds) -> SVGBrush? {
        let userSpace = attribute("patternUnits") == "userSpaceOnUse"
        let hasBox = bounds.width > 0 && bounds.height > 0
        guard userSpace || hasBox else { return nil }
        let length = lengths(userSpace: userSpace, in: fragment, viewport: viewport)
        var tile = CGRect(
            x: length("x", .horizontal, 0),
            y: length("y", .vertical, 0),
            width: length("width", .horizontal, 0),
            height: length("height", .vertical, 0)
        )
        guard tile.size.width > 0, tile.size.height > 0,
            !SVGViewBox.disablesRendering(attribute("viewBox"))
        else { return nil }
        if !userSpace { tile = tile.applying(CGAffineTransform(mapping: bounds)) }
        // SVG 2 §14.3. The contents start at the corner of the tile.
        var contents = CGAffineTransform.identity
        if let viewBox = SVGViewBox(attribute("viewBox")) {
            contents = SVGImage.viewportTransform(
                viewBox,
                to: tile.size,
                preserveAspectRatio: attribute("preserveAspectRatio")
            )
        } else if attribute("patternContentUnits") == "objectBoundingBox" {
            guard hasBox else { return nil }
            contents = CGAffineTransform(scaleX: bounds.width, y: bounds.height)
        }
        return .pattern(
            SVGPattern(
                server: self,
                tile: tile,
                contents: contents,
                transform: transform("patternTransform")
            )
        )
    }
}

struct SVGPattern {
    let server: SVGPaintServer
    let tile: CGRect
    /// Maps the contents to a tile whose corner is at the origin.
    let contents: CGAffineTransform
    let transform: CGAffineTransform
}

struct SVGGradient {
    struct Stop {
        var offset: Double
        var color: Color
    }

    enum Shape {
        case linear(CGPoint, CGPoint)
        case radial(focus: CGPoint, focalRadius: Double, center: CGPoint, radius: Double)
    }

    enum Spread: String { case pad, reflect, `repeat` }

    let shape: Shape
    let stops: [Stop]
    let spread: Spread
    let transform: CGAffineTransform
    /// Whether the stops blend in linear light rather than in the encoded sRGB values.
    let interpolatesInLinearRGB: Bool

    /// Covers the clipped area.
    func draw(in context: CGContext, opacity: Float) {
        guard abs(transform.a * transform.d - transform.b * transform.c) > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform)
        let area = context.boundingBoxOfClipPath
        guard !area.isNull, !area.isEmpty else { return }
        guard spread != .pad, let range = distances(over: area) else {
            fill(stops, from: 0, to: 1, extending: true, in: context, opacity: opacity)
            return
        }
        // Periods finer than the pixels blend into their average color.
        let pixels = area.applying(context.ctm)
        guard range.upperBound - range.lowerBound <= max(pixels.width, pixels.height) else {
            context.setFillColor(average.multiplied(by: opacity).cgColor)
            context.fill(area)
            return
        }
        var repeated: [Stop] = []
        for period in Int(range.lowerBound.rounded(.down))..<Int(range.upperBound.rounded(.up)) {
            let isReversed = spread == .reflect && !period.isMultiple(of: 2)
            let cycle =
                [Stop(offset: 0, color: stops[0].color)] + stops
                + [Stop(offset: 1, color: stops[stops.count - 1].color)]
            for stop in isReversed ? cycle.reversed() : cycle {
                let offset = isReversed ? 1 - stop.offset : stop.offset
                repeated.append(Stop(offset: Double(period) + offset, color: stop.color))
            }
        }
        guard let last = repeated.last else { return }
        // A radius cannot be negative, so the range can begin inside a period.
        let start = max(range.lowerBound.rounded(.down), minimum)
        if let next = repeated.firstIndex(where: { $0.offset > start }), next > 0 {
            let before = repeated[next - 1]
            let part = (start - before.offset) / (repeated[next].offset - before.offset)
            let color = blend(before.color, repeated[next].color, Float(part))
            repeated.replaceSubrange(..<next, with: [Stop(offset: start, color: color)])
        }
        fill(repeated, from: start, to: last.offset, extending: false, in: context, opacity: opacity)
    }

    /// The smallest distance along the gradient that exists.
    private var minimum: Double {
        guard case .radial(_, let focalRadius, _, let radius) = shape, radius > focalRadius else {
            return -.infinity
        }
        return -focalRadius / (radius - focalRadius)
    }

    private var average: Color {
        let linear = stops.map { Stop(offset: $0.offset, color: working($0.color)) }
        var sum = linear[0].color * Float(linear[0].offset)
        for (from, to) in zip(linear, linear.dropFirst()) {
            sum += (from.color + to.color) * Float((to.offset - from.offset) / 2)
        }
        let last = linear[linear.count - 1]
        return encoded(sum + last.color * Float(1 - last.offset))
    }

    /// A color as the gradient blends it.
    private func working(_ color: Color) -> Color {
        guard interpolatesInLinearRGB else { return color }
        return Color(linearized(color.x), linearized(color.y), linearized(color.z), color.w)
    }

    /// The inverse of `working`.
    private func encoded(_ color: Color) -> Color {
        guard interpolatesInLinearRGB else { return color }
        return Color(delinearized(color.x), delinearized(color.y), delinearized(color.z), color.w)
    }

    private func blend(_ from: Color, _ to: Color, _ amount: Float) -> Color {
        let (a, b) = (working(from), working(to))
        return encoded(a + (b - a) * amount)
    }

    /// The distances that the gradient has over an area, where 0 and 1 are its ends. Nil for
    /// circles that do not cover the plane, which have no distance at some points.
    private func distances(over area: CGRect) -> ClosedRange<Double>? {
        let corners = [
            CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.minY),
            CGPoint(x: area.minX, y: area.maxY), CGPoint(x: area.maxX, y: area.maxY),
        ]
        let values: [Double]
        switch shape {
        case .linear(let start, let end):
            let (dx, dy) = (end.x - start.x, end.y - start.y)
            let square = dx * dx + dy * dy
            values = corners.map { (($0.x - start.x) * dx + ($0.y - start.y) * dy) / square }
        case .radial(let focus, let focalRadius, let center, let radius):
            // A circle of the gradient has its center at f + t(c - f) and the radius fr + t(r - fr).
            let (ex, ey, growth) = (center.x - focus.x, center.y - focus.y, radius - focalRadius)
            let a = growth * growth - ex * ex - ey * ey
            guard growth > 0, a > 0 else { return nil }
            values =
                [minimum]
                + corners.map { corner in
                    let (px, py) = (corner.x - focus.x, corner.y - focus.y)
                    let b = px * ex + py * ey + focalRadius * growth
                    let c = px * px + py * py - focalRadius * focalRadius
                    return (max(0, b * b + a * c).squareRoot() - b) / a
                }
        }
        guard let low = values.min(), let high = values.max(), low.isFinite, high.isFinite else { return nil }
        return low...high
    }

    private func fill(
        _ stops: [Stop],
        from start: Double,
        to end: Double,
        extending: Bool,
        in context: CGContext,
        opacity: Float
    ) {
        // Core Graphics blends in the color space of the colors and converts the result.
        let space = CGColorSpace(name: interpolatesInLinearRGB ? CGColorSpace.linearSRGB : CGColorSpace.sRGB)
        let colors =
            stops.map { stop -> CGColor in
                let color = working(stop.color.multiplied(by: opacity))
                return CGColor(
                    colorSpace: space ?? CGColorSpaceCreateDeviceRGB(),
                    components: [color.x, color.y, color.z, color.w].map { CGFloat(min(1, max(0, $0))) }
                ) ?? color.cgColor
            } as CFArray
        let locations = stops.map { CGFloat(($0.offset - start) / (end - start)) }
        guard let space,
            let gradient = CGGradient(colorsSpace: space, colors: colors, locations: locations)
        else { return }
        let options: CGGradientDrawingOptions =
            extending ? [.drawsBeforeStartLocation, .drawsAfterEndLocation] : []
        func point(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        switch shape {
        case .linear(let a, let b):
            context.drawLinearGradient(
                gradient,
                start: point(a, b, start),
                end: point(a, b, end),
                options: options
            )
        case .radial(let focus, let focalRadius, let center, let radius):
            context.drawRadialGradient(
                gradient,
                startCenter: point(focus, center, start),
                startRadius: max(0, focalRadius + (radius - focalRadius) * start),
                endCenter: point(focus, center, end),
                endRadius: focalRadius + (radius - focalRadius) * end,
                options: options
            )
        }
    }
}

/// The linear-light value of an sRGB-encoded component.
private func linearized(_ value: Float) -> Float {
    let value = min(1, max(0, value))
    return value <= 0.04045 ? value / 12.92 : powf((value + 0.055) / 1.055, 2.4)
}

/// The sRGB-encoded value of a linear-light component.
private func delinearized(_ value: Float) -> Float {
    let value = min(1, max(0, value))
    return value <= 0.0031308 ? value * 12.92 : 1.055 * powf(value, 1 / 2.4) - 0.055
}

extension CGAffineTransform {
    /// Maps the unit square to a rectangle.
    fileprivate init(mapping rect: CGRect) {
        self.init(a: rect.width, b: 0, c: 0, d: rect.height, tx: rect.minX, ty: rect.minY)
    }
}

extension SIMD4 where Scalar == Float {
    func multiplied(by opacity: Float) -> Color { Color(x, y, z, w * opacity) }
}

/// The value of an opacity property, which is 1 initially.
func svgOpacity(_ value: String?) -> Float {
    guard let value else { return 1 }
    if let number = normalizedComponent(value) { return Float(number) }
    guard case .number(let number)? = CSSLength(fontSize: 16, viewport: .zero).evaluate(value, basis: 1)
    else {
        return 1
    }
    return Float(min(max(number, 0), 1))
}
