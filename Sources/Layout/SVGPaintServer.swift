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
        let length = lengths(userSpace: userSpace, in: fragment, viewport: viewport)
        let shape: SVGGradient.Shape
        if kind == .linear {
            guard stops.count > 1 else { return .color(last.color) }
            let start = CGPoint(x: length("x1", .horizontal, 0), y: length("y1", .vertical, 0))
            let end = CGPoint(x: length("x2", .horizontal, 1), y: length("y2", .vertical, 0))
            guard start != end else { return .color(last.color) }
            shape = .linear(start, end)
        } else {
            let center = CGPoint(x: length("cx", .horizontal, 0.5), y: length("cy", .vertical, 0.5))
            let radius = length("r", .other, 0.5)
            let focalRadius = length("fr", .other, 0)
            // SVG 2 §14.2.3: negative `r` or `fr` is invalid (triggers paint fallback).
            guard center.x.isFinite, center.y.isFinite,
                radius.isFinite, focalRadius.isFinite,
                radius >= 0, focalRadius >= 0
            else { return nil }
            // SVG 2 §14.2.3: `r == 0` or a single stop paints solid with the last stop color.
            guard radius > 0, stops.count > 1 else { return .color(last.color) }
            var focus = CGPoint(
                x: geometry("fx") == nil ? center.x : length("fx", .horizontal, 0),
                y: geometry("fy") == nil ? center.y : length("fy", .vertical, 0)
            )
            guard focus.x.isFinite, focus.y.isFinite else { return nil }
            let dx = focus.x - center.x
            let dy = focus.y - center.y
            let dist = hypot(dx, dy)
            // SVG 2 §14.2.3: clamp focal point onto the outer circle (pulled strictly inside by epsilon
            // so CoreGraphics does not hit degenerate tangent-cone singularities).
            let maxDist = radius * (1.0 - 1e-6)
            if dist > maxDist, dist > 0 {
                let factor = maxDist / dist
                focus = CGPoint(x: center.x + dx * factor, y: center.y + dy * factor)
            }
            // SVG 2 §14.2.3: coincident start and end circles paint solid with the last stop color.
            if hypot(focus.x - center.x, focus.y - center.y) <= 1e-12,
                abs(focalRadius - radius) <= 1e-12
            {
                return .color(last.color)
            }
            shape = .radial(
                focus: focus,
                focalRadius: focalRadius,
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
        // Periods finer than one pixel everywhere blend into their average color.
        let pixels = area.applying(context.ctm)
        if periodPixelExtent(in: context.ctm) < 1 {
            context.setFillColor(average.multiplied(by: opacity).cgColor)
            context.fill(area)
            return
        }
        let maxPeriods = max(Int(ceil(max(pixels.width, pixels.height) * 2)), 256)
        var start = max(range.lowerBound.rounded(.down), minimum)
        var end = min(range.upperBound.rounded(.up), maximum)
        guard start.isFinite, end.isFinite, end > start else {
            fill(stops, from: 0, to: 1, extending: true, in: context, opacity: opacity)
            return
        }
        var clamped = false
        if end - start > Double(maxPeriods) {
            // Keep periods around [0, 1] bounded so near-tangent focal cones never allocate unbounded stops.
            let budget = Double(maxPeriods)
            let clampedStart = max(start, min(0, end - budget))
            let clampedEnd = min(end, clampedStart + budget)
            start = clampedStart
            end = clampedEnd
            clamped = true
        }
        let firstPeriod = Int(start.rounded(.down))
        let lastPeriod = Int(end.rounded(.up))
        guard lastPeriod > firstPeriod else {
            fill(stops, from: 0, to: 1, extending: true, in: context, opacity: opacity)
            return
        }
        var repeated: [Stop] = []
        repeated.reserveCapacity((lastPeriod - firstPeriod) * (stops.count + 2))
        for period in firstPeriod..<lastPeriod {
            let isReversed = spread == .reflect && !period.isMultiple(of: 2)
            let cycle =
                [Stop(offset: 0, color: stops[0].color)] + stops
                + [Stop(offset: 1, color: stops[stops.count - 1].color)]
            for stop in isReversed ? cycle.reversed() : cycle {
                let offset = isReversed ? 1 - stop.offset : stop.offset
                repeated.append(Stop(offset: Double(period) + offset, color: stop.color))
            }
        }
        guard !repeated.isEmpty else { return }
        // A radius cannot be negative, so trim stops outside [start, end].
        if let next = repeated.firstIndex(where: { $0.offset > start }), next > 0 {
            let before = repeated[next - 1]
            let span = repeated[next].offset - before.offset
            let part = span > 0 ? (start - before.offset) / span : 0
            let color = blend(before.color, repeated[next].color, Float(part))
            repeated.replaceSubrange(..<next, with: [Stop(offset: start, color: color)])
        }
        if let prev = repeated.lastIndex(where: { $0.offset < end }), prev + 1 < repeated.count {
            let after = repeated[prev + 1]
            let span = after.offset - repeated[prev].offset
            let part = span > 0 ? (end - repeated[prev].offset) / span : 0
            let color = blend(repeated[prev].color, after.color, Float(part))
            repeated.replaceSubrange((prev + 1)..., with: [Stop(offset: end, color: color)])
        }
        fill(repeated, from: start, to: end, extending: clamped, in: context, opacity: opacity)
    }

    /// Maximum pixel span of one gradient period (`t` in `0...1`) under `ctm`.
    private func periodPixelExtent(in ctm: CGAffineTransform) -> Double {
        let scale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        switch shape {
        case .linear(let a, let b):
            let p0 = a.applying(ctm)
            let p1 = b.applying(ctm)
            return hypot(p1.x - p0.x, p1.y - p0.y)
        case .radial(let focus, let focalRadius, let center, let radius):
            let p0 = focus.applying(ctm)
            let p1 = center.applying(ctm)
            return hypot(p1.x - p0.x, p1.y - p0.y) + abs(radius - focalRadius) * scale
        }
    }

    /// The smallest distance along the gradient that has a non-negative radius.
    private var minimum: Double {
        guard case .radial(_, let focalRadius, _, let radius) = shape, radius > focalRadius else {
            return -.infinity
        }
        return -focalRadius / (radius - focalRadius)
    }

    /// The largest distance along the gradient that has a non-negative radius (finite when `fr > r`).
    private var maximum: Double {
        guard case .radial(_, let focalRadius, _, let radius) = shape, focalRadius > radius else {
            return .infinity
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

    /// The distances that the gradient has over an area, where 0 and 1 are its ends.
    private func distances(over area: CGRect) -> ClosedRange<Double>? {
        let corners = [
            CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.minY),
            CGPoint(x: area.minX, y: area.maxY), CGPoint(x: area.maxX, y: area.maxY),
        ]
        switch shape {
        case .linear(let start, let end):
            let (dx, dy) = (end.x - start.x, end.y - start.y)
            let square = dx * dx + dy * dy
            guard square > 0, square.isFinite else { return nil }
            let values = corners.map { (($0.x - start.x) * dx + ($0.y - start.y) * dy) / square }
            guard let low = values.min(), let high = values.max(), low.isFinite, high.isFinite else {
                return nil
            }
            return low...high

        case .radial(let focus, let focalRadius, let center, let radius):
            // A circle of the gradient has its center at f + t(c - f) and radius fr + t(r - fr).
            let (ex, ey, growth) = (center.x - focus.x, center.y - focus.y, radius - focalRadius)
            let a = growth * growth - ex * ex - ey * ey
            if a > 1e-12 {
                if growth > 0 {
                    let minT = -focalRadius / growth
                    let values = corners.map { corner -> Double in
                        let (px, py) = (corner.x - focus.x, corner.y - focus.y)
                        let b = px * ex + py * ey + focalRadius * growth
                        let c = px * px + py * py - focalRadius * focalRadius
                        return (max(0, b * b + a * c).squareRoot() - b) / a
                    }
                    guard let high = values.max(), minT.isFinite, high.isFinite else { return nil }
                    return min(minT, high)...max(minT, high)
                } else {
                    // Shrinking cone (`fr > r`): circles exist for `t <= -fr / growth`.
                    let maxT = -focalRadius / growth
                    let values = corners.map { corner -> Double in
                        let (px, py) = (corner.x - focus.x, corner.y - focus.y)
                        let b = px * ex + py * ey + focalRadius * growth
                        let c = px * px + py * py - focalRadius * focalRadius
                        return (-b - max(0, b * b + a * c).squareRoot()) / a
                    }
                    guard let low = values.min(), low.isFinite, maxT.isFinite else { return nil }
                    return min(low, maxT)...max(low, maxT)
                }
            } else if a < -1e-12 {
                // Off-center circles (`||E|| > |r - fr|`, including `fr == r` with `focus != center`):
                // bound the interval of `t` whose circles intersect the bounding disk of `area`.
                let mid = CGPoint(x: area.midX, y: area.midY)
                let areaRadius = hypot(area.width, area.height) / 2
                let (ux, uy) = (focus.x - mid.x, focus.y - mid.y)
                let sumR = focalRadius + areaRadius
                let capA = -a
                let capB = ux * ex + uy * ey - sumR * growth
                let capC = ux * ux + uy * uy - sumR * sumR
                let disc = capB * capB - capA * capC
                guard disc >= 0, disc.isFinite else { return nil }
                let root = disc.squareRoot()
                var low = (-capB - root) / capA
                var high = (-capB + root) / capA
                if growth > 0 {
                    low = max(low, -focalRadius / growth)
                } else if growth < 0 {
                    high = min(high, -focalRadius / growth)
                }
                guard low.isFinite, high.isFinite, high > low else { return nil }
                return low...high
            } else {
                // Tangential boundary (`||E|| ≈ |r - fr| > 0`).
                var samples: [Double] = [0, 1]
                for corner in corners {
                    let (px, py) = (corner.x - focus.x, corner.y - focus.y)
                    let b = px * ex + py * ey + focalRadius * growth
                    let c = px * px + py * py - focalRadius * focalRadius
                    if abs(b) > 1e-12 {
                        let t = c / (2 * b)
                        if t.isFinite { samples.append(t) }
                    }
                }
                guard var low = samples.min(), var high = samples.max() else { return nil }
                if growth > 0 {
                    low = max(low, -focalRadius / growth)
                } else if growth < 0 {
                    high = min(high, -focalRadius / growth)
                }
                guard low.isFinite, high.isFinite, high > low else { return nil }
                return low...high
            }
        }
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
                endRadius: max(0, focalRadius + (radius - focalRadius) * end),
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
