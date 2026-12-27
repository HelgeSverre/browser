import CSS
import CoreGraphics
import DOM
import Foundation
import simd

/// SVG 2 §13.5. How the outline of an element is stroked, in user units.
package struct SVGStroke {
    /// SVG 2 §13.5.5 line join styles.
    package enum Join: Equatable {
        case miter
        case round
        case bevel
        case miterClip
        case arcs
    }

    let width: Double
    let cap: CGLineCap
    let join: Join
    let miterLimit: Double
    /// Alternating dashes and gaps. Empty for a solid line.
    private(set) var dashes: [CGFloat] = []
    private var offset = 0.0

    /// Whether CoreGraphics cannot stroke this join natively and painting must fill `outline(of:node:)`.
    var requiresCustomOutline: Bool {
        join == .miterClip || join == .arcs
    }

    /// Returns nil when the stroke has no width.
    package init?(_ style: ComputedStyle, lengths: @autoclosure () -> SVGLengthContext) {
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
        case "miter-clip": join = .miterClip
        case "arcs": join = .arcs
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

    private var cgLineJoin: CGLineJoin {
        switch join {
        case .miter: .miter
        case .round: .round
        case .bevel, .miterClip, .arcs: .bevel
        }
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
        context.setLineJoin(cgLineJoin)
        context.setMiterLimit(miterLimit)
        guard let (phase, lengths) = pattern(on: path, of: node) else { return }
        context.setLineDash(phase: phase, lengths: lengths)
    }

    /// The area that the stroke covers.
    package func outline(of path: CGPath, node: Node?) -> CGPath {
        let source =
            pattern(on: path, of: node).map {
                path.copy(dashingWithPhase: $0.phase, lengths: $0.lengths)
            } ?? path
        let base = source.copy(
            strokingWithWidth: width,
            lineCap: cap,
            lineJoin: cgLineJoin,
            miterLimit: miterLimit
        )
        guard requiresCustomOutline else { return base }
        let joins = customJoinPath(for: source)
        guard !joins.isEmpty else { return base }
        return base.union(joins, using: .winding)
    }
}

// MARK: - SVG 2 §13.5.5 custom line joins (`miter-clip` and `arcs`)

extension SVGStroke {
    private enum Segment {
        case line(SIMD2<Double>, SIMD2<Double>)
        case quad(SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)
        case cubic(SIMD2<Double>, SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)

        var start: SIMD2<Double> {
            switch self {
            case .line(let a, _), .quad(let a, _, _), .cubic(let a, _, _, _): a
            }
        }

        var end: SIMD2<Double> {
            switch self {
            case .line(_, let b), .quad(_, _, let b), .cubic(_, _, _, let b): b
            }
        }

        /// Unit tangent pointing away from `start` along the segment.
        var startTangent: SIMD2<Double>? {
            switch self {
            case .line(let p0, let p1):
                return normalizedVector(p1 - p0)
            case .quad(let p0, let p1, let p2):
                return normalizedVector(p1 - p0) ?? normalizedVector(p2 - p0)
            case .cubic(let p0, let p1, let p2, let p3):
                return normalizedVector(p1 - p0) ?? normalizedVector(p2 - p0)
                    ?? normalizedVector(p3 - p0)
            }
        }

        /// Unit tangent pointing into `end` along the segment.
        var endTangent: SIMD2<Double>? {
            switch self {
            case .line(let p0, let p1):
                return normalizedVector(p1 - p0)
            case .quad(let p0, let p1, let p2):
                return normalizedVector(p2 - p1) ?? normalizedVector(p2 - p0)
            case .cubic(let p0, let p1, let p2, let p3):
                return normalizedVector(p3 - p2) ?? normalizedVector(p3 - p1)
                    ?? normalizedVector(p3 - p0)
            }
        }

        /// Signed curvature `cross(r', r'') / |r'|^3` at `t = 0`.
        var startCurvature: Double {
            switch self {
            case .line:
                return 0
            case .quad(let p0, let p1, let p2):
                let d1 = p1 - p0
                let len = simd_length(d1)
                guard len > 1e-9 else { return 0 }
                return cross2D(d1, p2 - p1) / (2 * len * len * len)
            case .cubic(let p0, let p1, let p2, _):
                let d1 = p1 - p0
                let len = simd_length(d1)
                guard len > 1e-9 else { return 0 }
                return (2.0 / 3.0) * cross2D(d1, p2 - p1) / (len * len * len)
            }
        }

        /// Signed curvature `cross(r', r'') / |r'|^3` at `t = 1`.
        var endCurvature: Double {
            switch self {
            case .line:
                return 0
            case .quad(let p0, let p1, let p2):
                let d2 = p2 - p1
                let len = simd_length(d2)
                guard len > 1e-9 else { return 0 }
                return cross2D(p1 - p0, d2) / (2 * len * len * len)
            case .cubic(_, let p1, let p2, let p3):
                let d2 = p3 - p2
                let len = simd_length(d2)
                guard len > 1e-9 else { return 0 }
                return (2.0 / 3.0) * cross2D(p2 - p1, d2) / (len * len * len)
            }
        }
    }

    private struct Subpath {
        var segments: [Segment] = []
        var closed = false
    }

    private enum OuterCurve {
        case line(origin: SIMD2<Double>, direction: SIMD2<Double>)
        case circle(center: SIMD2<Double>, radius: Double, origin: SIMD2<Double>, clockwise: Bool)

        /// Forward distance from `origin` to `point` along the curve, or nil if behind/invalid.
        func forwardMeasure(to point: SIMD2<Double>) -> (length: Double, sweep: Double)? {
            switch self {
            case .line(let origin, let direction):
                let dist = simd_dot(point - origin, direction)
                guard dist >= -1e-7 else { return nil }
                return (max(0, dist), 0)
            case .circle(let center, let radius, let origin, let clockwise):
                let sweep = Self.forwardSweep(
                    center: center,
                    from: origin,
                    to: point,
                    clockwise: clockwise
                )
                guard sweep <= .pi + 1e-6 else { return nil }
                return (radius * sweep, sweep)
            }
        }

        static func forwardSweep(
            center: SIMD2<Double>,
            from start: SIMD2<Double>,
            to end: SIMD2<Double>,
            clockwise: Bool
        ) -> Double {
            let a0 = atan2(start.y - center.y, start.x - center.x)
            let a1 = atan2(end.y - center.y, end.x - center.x)
            var delta = clockwise ? (a0 - a1) : (a1 - a0)
            delta = delta.truncatingRemainder(dividingBy: 2 * .pi)
            if delta < 0 { delta += 2 * .pi }
            if delta > 2 * .pi - 1e-7 { delta = 0 }
            return delta
        }

        /// Appends this curve from `from` to `to` (forward if `!reversed`, backward if `reversed`).
        func append(to path: CGMutablePath, from start: SIMD2<Double>, to end: SIMD2<Double>, reversed: Bool)
        {
            switch self {
            case .line:
                path.addLine(to: cgPoint(end))
            case .circle(let center, let radius, _, let clockwise):
                let actualClockwise = reversed ? !clockwise : clockwise
                let sweep = Self.forwardSweep(
                    center: center,
                    from: start,
                    to: end,
                    clockwise: actualClockwise
                )
                if sweep <= 1e-7 {
                    path.addLine(to: cgPoint(end))
                } else {
                    let a0 = atan2(start.y - center.y, start.x - center.x)
                    let a1 = atan2(end.y - center.y, end.x - center.x)
                    path.addArc(
                        center: cgPoint(center),
                        radius: radius,
                        startAngle: a0,
                        endAngle: a1,
                        clockwise: actualClockwise
                    )
                }
            }
        }

        /// Intersects the curve segment between `origin` and `end` (forward) with the line
        /// `{ Y : dot(Y - linePoint, lineNormal) = 0 }`.
        func intersectClipLine(
            end: SIMD2<Double>,
            maxMeasure: (length: Double, sweep: Double),
            linePoint: SIMD2<Double>,
            lineNormal: SIMD2<Double>
        ) -> SIMD2<Double>? {
            switch self {
            case .line(let origin, let direction):
                let denom = simd_dot(direction, lineNormal)
                guard abs(denom) > 1e-12 else { return nil }
                let s = -simd_dot(origin - linePoint, lineNormal) / denom
                guard s >= -1e-6, s <= maxMeasure.length + 1e-6 else { return nil }
                return origin + max(0, min(s, maxMeasure.length)) * direction
            case .circle(let center, let radius, let origin, let clockwise):
                let signedDist = simd_dot(center - linePoint, lineNormal)
                guard abs(signedDist) <= radius + 1e-7 else { return nil }
                let perp = SIMD2(-lineNormal.y, lineNormal.x)
                let h = sqrt(max(0, radius * radius - signedDist * signedDist))
                let foot = center - signedDist * lineNormal
                let candidates = [foot + h * perp, foot - h * perp]
                var best: (point: SIMD2<Double>, sweep: Double)?
                for candidate in candidates {
                    let sweep = Self.forwardSweep(
                        center: center,
                        from: origin,
                        to: candidate,
                        clockwise: clockwise
                    )
                    guard sweep <= maxMeasure.sweep + 1e-5 else { continue }
                    if best == nil || sweep < best!.sweep {
                        best = (candidate, sweep)
                    }
                }
                return best?.point
            }
        }
    }

    private func customJoinPath(for path: CGPath) -> CGPath {
        let subpaths = extractSubpaths(from: path)
        let result = CGMutablePath()
        let halfWidth = width * 0.5
        for subpath in subpaths {
            let count = subpath.segments.count
            guard count >= 2 || (subpath.closed && count == 1) else { continue }
            for index in 0..<(count - 1) {
                appendJoin(
                    between: subpath.segments[index],
                    and: subpath.segments[index + 1],
                    halfWidth: halfWidth,
                    to: result
                )
            }
            if subpath.closed {
                appendJoin(
                    between: subpath.segments[count - 1],
                    and: subpath.segments[0],
                    halfWidth: halfWidth,
                    to: result
                )
            }
        }
        return result
    }

    private func extractSubpaths(from path: CGPath) -> [Subpath] {
        var subpaths: [Subpath] = []
        var currentSubpath = Subpath()
        var current = SIMD2<Double>.zero
        var start = SIMD2<Double>.zero
        var hasCurrent = false

        func flush() {
            if !currentSubpath.segments.isEmpty {
                subpaths.append(currentSubpath)
            }
            currentSubpath = Subpath()
        }

        path.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint:
                flush()
                let p = simdVector(element.points[0])
                current = p
                start = p
                hasCurrent = true
            case .addLineToPoint:
                guard hasCurrent else { return }
                let p = simdVector(element.points[0])
                if simd_length_squared(p - current) > 1e-18 {
                    currentSubpath.segments.append(.line(current, p))
                }
                current = p
            case .addQuadCurveToPoint:
                guard hasCurrent else { return }
                let c = simdVector(element.points[0])
                let p = simdVector(element.points[1])
                if simd_length_squared(c - current) > 1e-18 || simd_length_squared(p - c) > 1e-18 {
                    currentSubpath.segments.append(.quad(current, c, p))
                }
                current = p
            case .addCurveToPoint:
                guard hasCurrent else { return }
                let c1 = simdVector(element.points[0])
                let c2 = simdVector(element.points[1])
                let p = simdVector(element.points[2])
                if simd_length_squared(c1 - current) > 1e-18
                    || simd_length_squared(c2 - c1) > 1e-18
                    || simd_length_squared(p - c2) > 1e-18
                {
                    currentSubpath.segments.append(.cubic(current, c1, c2, p))
                }
                current = p
            case .closeSubpath:
                guard hasCurrent else { return }
                if simd_length_squared(start - current) > 1e-18 {
                    currentSubpath.segments.append(.line(current, start))
                }
                currentSubpath.closed = true
                current = start
                flush()
            @unknown default:
                break
            }
        }
        flush()
        return subpaths
    }

    private func appendJoin(
        between incoming: Segment,
        and outgoing: Segment,
        halfWidth w: Double,
        to result: CGMutablePath
    ) {
        guard let t1 = incoming.endTangent, let t2 = outgoing.startTangent else { return }
        let vertex = incoming.end
        let turn = cross2D(t1, t2)
        let dot = simd_dot(t1, t2)

        // Straight continuation (theta = pi): no corner join needed.
        if abs(turn) < 1e-12 && dot > 0 { return }

        // 180-degree hairpin reversal (theta = 0).
        if abs(turn) < 1e-12 && dot < 0 {
            if join == .arcs {
                let k1 = incoming.endCurvature
                let k2 = outgoing.startCurvature
                // Try both sides as the outer pairing when curves meet at a 0-degree cusp.
                for sign in [1.0, -1.0] {
                    let n1 = leftNormal(t1) * sign
                    let n2 = leftNormal(t2) * sign
                    if appendArcsJoin(
                        vertex: vertex,
                        t1: t1,
                        t2: t2,
                        n1: n1,
                        n2: n2,
                        bisector: t1,
                        k1Outer: sign * k1,
                        k2Outer: sign * k2,
                        halfWidth: w,
                        positiveOrder: sign < 0,
                        to: result
                    ) {
                        return
                    }
                }
            }
            // Fallback (and exact miter-clip): clipped rectangle extending miterLimit * w past vertex.
            let nLeft = leftNormal(t1)
            let o1 = vertex + w * nLeft
            let o2 = vertex - w * nLeft
            let clipDist = miterLimit * w
            let c1 = o1 + clipDist * t1
            let c2 = o2 + clipDist * t1
            // CCW orientation: o2 -> c2 -> c1 -> o1.
            result.move(to: cgPoint(o2))
            result.addLine(to: cgPoint(c2))
            result.addLine(to: cgPoint(c1))
            result.addLine(to: cgPoint(o1))
            result.closeSubpath()
            return
        }

        // General corner (0 < theta < pi).
        // When turn > 0 (left turn), the outer corner is on the right side (sign = -1).
        // When turn < 0 (right turn), the outer corner is on the left side (sign = +1).
        let sign = turn > 0 ? -1.0 : 1.0
        let n1 = leftNormal(t1) * sign
        let n2 = leftNormal(t2) * sign
        let rawBisector =
            simd_length_squared(t1 - t2) >= simd_length_squared(n1 + n2) ? (t1 - t2) : (n1 + n2)
        guard let bisector = normalizedVector(rawBisector) else { return }
        let positiveOrder = turn > 0

        if join == .arcs {
            let k1Outer = sign * incoming.endCurvature
            let k2Outer = sign * outgoing.startCurvature
            if appendArcsJoin(
                vertex: vertex,
                t1: t1,
                t2: t2,
                n1: n1,
                n2: n2,
                bisector: bisector,
                k1Outer: k1Outer,
                k2Outer: k2Outer,
                halfWidth: w,
                positiveOrder: positiveOrder,
                to: result
            ) {
                return
            }
        }

        appendMiterClipJoin(
            vertex: vertex,
            t1: t1,
            t2: t2,
            n1: n1,
            n2: n2,
            bisector: bisector,
            halfWidth: w,
            positiveOrder: positiveOrder,
            to: result
        )
    }

    /// SVG 2 §13.5.5 `miter-clip`: extends outer tangents to their intersection, or clips by a
    /// line perpendicular to the angle bisector at `miterLimit * strokeWidth / 2` from `vertex`.
    private func appendMiterClipJoin(
        vertex: SIMD2<Double>,
        t1: SIMD2<Double>,
        t2: SIMD2<Double>,
        n1: SIMD2<Double>,
        n2: SIMD2<Double>,
        bisector: SIMD2<Double>,
        halfWidth w: Double,
        positiveOrder: Bool,
        to result: CGMutablePath
    ) {
        let o1 = vertex + w * n1
        let o2 = vertex + w * n2
        let sinHalf = max(0, simd_dot(n1, bisector))
        let clipDist = miterLimit * w

        let polygon: [SIMD2<Double>]
        if sinHalf * miterLimit >= 1, sinHalf > 0 {
            let miterPoint = vertex + (w / sinHalf) * bisector
            polygon = positiveOrder ? [vertex, o1, miterPoint, o2] : [vertex, o2, miterPoint, o1]
        } else {
            let cosHalf = simd_dot(t1, bisector)
            guard cosHalf > 1e-12 else { return }
            let advance = max(0, (clipDist - w * sinHalf) / cosHalf)
            let c1 = o1 + advance * t1
            let c2 = o2 - advance * t2
            polygon = positiveOrder ? [vertex, o1, c1, c2, o2] : [vertex, o2, c2, c1, o1]
        }

        result.move(to: cgPoint(polygon[0]))
        for point in polygon.dropFirst() {
            result.addLine(to: cgPoint(point))
        }
        result.closeSubpath()
    }

    /// SVG 2 §13.5.5 `arcs`: extends outer stroke edges using circles matching the local
    /// curvature of each segment, clipped along the bisecting arc at `miterLimit * strokeWidth / 2`.
    /// Returns false when `arcs` falls back to `miter-clip` (both straight, invalid concave
    /// curvature, or non-intersecting outer circles).
    private func appendArcsJoin(
        vertex: SIMD2<Double>,
        t1: SIMD2<Double>,
        t2: SIMD2<Double>,
        n1: SIMD2<Double>,
        n2: SIMD2<Double>,
        bisector: SIMD2<Double>,
        k1Outer: Double,
        k2Outer: Double,
        halfWidth w: Double,
        positiveOrder: Bool,
        to result: CGMutablePath
    ) -> Bool {
        let o1 = vertex + w * n1
        let o2 = vertex + w * n2
        let d1 = t1
        let d2 = -t2

        guard
            let curve1 = makeOuterCurve(
                vertex: vertex,
                origin: o1,
                normal: n1,
                direction: d1,
                kOuter: k1Outer,
                halfWidth: w
            ),
            let curve2 = makeOuterCurve(
                vertex: vertex,
                origin: o2,
                normal: n2,
                direction: d2,
                kOuter: k2Outer,
                halfWidth: w
            )
        else { return false }

        // Both straight lines -> fall back directly to miter-clip.
        if case .line = curve1, case .line = curve2 { return false }

        let candidates = intersect(curve1, curve2)
        guard !candidates.isEmpty else { return false }

        let bevelDist = w * simd_dot(n1, bisector)
        var best:
            (
                point: SIMD2<Double>,
                m1: (length: Double, sweep: Double),
                m2: (length: Double, sweep: Double),
                score: Double
            )?
        for candidate in candidates {
            guard simd_dot(candidate - vertex, bisector) >= bevelDist - 1e-5,
                let m1 = curve1.forwardMeasure(to: candidate),
                let m2 = curve2.forwardMeasure(to: candidate)
            else { continue }
            let score = m1.length + m2.length
            if best == nil || score < best!.score {
                best = (candidate, m1, m2, score)
            }
        }
        guard let intersection = best else { return false }

        // Compute arc length along the bisecting circle tangent to `bisector` at `vertex`
        // and passing through `intersection.point`.
        let clipDist = miterLimit * w
        let clipLine = bisectingArcClipLine(
            vertex: vertex,
            bisector: bisector,
            tip: intersection.point,
            clipDist: clipDist
        )

        if let clipLine {
            guard
                let c1 = curve1.intersectClipLine(
                    end: intersection.point,
                    maxMeasure: intersection.m1,
                    linePoint: clipLine.point,
                    lineNormal: clipLine.normal
                ),
                let c2 = curve2.intersectClipLine(
                    end: intersection.point,
                    maxMeasure: intersection.m2,
                    linePoint: clipLine.point,
                    lineNormal: clipLine.normal
                )
            else { return false }

            result.move(to: cgPoint(vertex))
            if positiveOrder {
                result.addLine(to: cgPoint(o1))
                curve1.append(to: result, from: o1, to: c1, reversed: false)
                result.addLine(to: cgPoint(c2))
                curve2.append(to: result, from: c2, to: o2, reversed: true)
            } else {
                result.addLine(to: cgPoint(o2))
                curve2.append(to: result, from: o2, to: c2, reversed: false)
                result.addLine(to: cgPoint(c1))
                curve1.append(to: result, from: c1, to: o1, reversed: true)
            }
            result.closeSubpath()
            return true
        }

        // Unclipped arcs join reaching `intersection.point`.
        result.move(to: cgPoint(vertex))
        if positiveOrder {
            result.addLine(to: cgPoint(o1))
            curve1.append(to: result, from: o1, to: intersection.point, reversed: false)
            curve2.append(to: result, from: intersection.point, to: o2, reversed: true)
        } else {
            result.addLine(to: cgPoint(o2))
            curve2.append(to: result, from: o2, to: intersection.point, reversed: false)
            curve1.append(to: result, from: intersection.point, to: o1, reversed: true)
        }
        result.closeSubpath()
        return true
    }

    private func makeOuterCurve(
        vertex: SIMD2<Double>,
        origin: SIMD2<Double>,
        normal: SIMD2<Double>,
        direction: SIMD2<Double>,
        kOuter: Double,
        halfWidth w: Double
    ) -> OuterCurve? {
        if abs(kOuter) <= 1e-9 || abs(kOuter) * w < 1e-7 {
            return .line(origin: origin, direction: direction)
        }
        let centerRadius = 1.0 / abs(kOuter)
        let center: SIMD2<Double>
        let outerRadius: Double
        if kOuter < 0 {
            // Curve bends away from the outer edge (convex outer offset).
            center = vertex - centerRadius * normal
            outerRadius = centerRadius + w
        } else {
            // Curve bends toward the outer edge (concave outer offset).
            guard centerRadius > w + 1e-9 else { return nil }
            center = vertex + centerRadius * normal
            outerRadius = centerRadius - w
        }
        let radial = origin - center
        let clockwise = cross2D(radial, direction) < 0
        return .circle(center: center, radius: outerRadius, origin: origin, clockwise: clockwise)
    }

    private func intersect(_ first: OuterCurve, _ second: OuterCurve) -> [SIMD2<Double>] {
        switch (first, second) {
        case (.line, .line):
            return []
        case (.circle(let center, let radius, _, _), .line(let origin, let direction)),
            (.line(let origin, let direction), .circle(let center, let radius, _, _)):
            let v = origin - center
            let b = simd_dot(v, direction)
            let c = simd_length_squared(v) - radius * radius
            let disc = b * b - c
            guard disc >= -1e-9 else { return [] }
            let root = sqrt(max(0, disc))
            let s1 = -b - root
            let s2 = -b + root
            if abs(s1 - s2) <= 1e-9 {
                return [origin + s1 * direction]
            }
            return [origin + s1 * direction, origin + s2 * direction]
        case (.circle(let c1, let r1, _, _), .circle(let c2, let r2, _, _)):
            let delta = c2 - c1
            let d = simd_length(delta)
            guard d > 1e-9, d <= r1 + r2 + 1e-7, d >= abs(r1 - r2) - 1e-7 else { return [] }
            let a = (r1 * r1 - r2 * r2 + d * d) / (2 * d)
            let h = sqrt(max(0, r1 * r1 - a * a))
            let u = delta / d
            let uPerp = SIMD2(-u.y, u.x)
            let mid = c1 + a * u
            if h <= 1e-9 {
                return [mid]
            }
            return [mid + h * uPerp, mid - h * uPerp]
        }
    }

    /// Returns the clip line perpendicular to the bisecting arc at `clipDist` from `vertex`,
    /// or `nil` when the arc length from `vertex` to `tip` does not exceed `clipDist`.
    private func bisectingArcClipLine(
        vertex: SIMD2<Double>,
        bisector: SIMD2<Double>,
        tip: SIMD2<Double>,
        clipDist: Double
    ) -> (point: SIMD2<Double>, normal: SIMD2<Double>)? {
        let v = tip - vertex
        let along = simd_dot(v, bisector)
        let across = cross2D(bisector, v)
        if abs(across) < 1e-9 {
            guard along > clipDist + 1e-9 else { return nil }
            return (vertex + clipDist * bisector, bisector)
        }
        let bPerp = SIMD2(-bisector.y, bisector.x)
        let signedRadius = (along * along + across * across) / (2 * across)
        let radius = abs(signedRadius)
        let centralAngle = 2 * atan2(abs(across), along)
        let arcLength = radius * centralAngle
        guard arcLength > clipDist + 1e-9 else { return nil }
        let clipAngle = clipDist / radius
        let turnSign = signedRadius > 0 ? 1.0 : -1.0
        let point =
            vertex
            + radius * (sin(clipAngle) * bisector + (1 - cos(clipAngle)) * turnSign * bPerp)
        let normal = cos(clipAngle) * bisector + sin(clipAngle) * turnSign * bPerp
        return (point, normal)
    }
}

private func simdVector(_ point: CGPoint) -> SIMD2<Double> {
    SIMD2(Double(point.x), Double(point.y))
}

private func cgPoint(_ vector: SIMD2<Double>) -> CGPoint {
    CGPoint(x: vector.x, y: vector.y)
}

private func cross2D(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
    a.x * b.y - a.y * b.x
}

private func leftNormal(_ tangent: SIMD2<Double>) -> SIMD2<Double> {
    SIMD2(-tangent.y, tangent.x)
}

private func normalizedVector(_ v: SIMD2<Double>) -> SIMD2<Double>? {
    let lenSq = simd_length_squared(v)
    guard lenSq > 1e-18, lenSq.isFinite else { return nil }
    return v / sqrt(lenSq)
}
