import CoreGraphics
import Foundation
import simd

/// Distances along a path. Moves between subpaths have no length.
package struct SVGPathMeasure {
    private struct Segment {
        let points: (SIMD2<Double>, SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)
        let isLine: Bool
        var start = 0.0
        var length = 0.0

        func position(_ t: Double) -> SIMD2<Double> {
            if isLine { return points.0 + (points.3 - points.0) * t }
            let u = 1 - t
            return points.0 * (u * u * u) + points.1 * (3 * u * u * t) + points.2 * (3 * u * t * t)
                + points.3 * (t * t * t)
        }

        func velocity(_ t: Double) -> SIMD2<Double> {
            if isLine { return points.3 - points.0 }
            let u = 1 - t
            return (points.1 - points.0) * (3 * u * u) + (points.2 - points.1) * (6 * u * t)
                + (points.3 - points.2) * (3 * t * t)
        }

        /// Gauss-Legendre quadrature of the speed.
        private func estimate(_ from: Double, _ to: Double) -> Double {
            let half = (to - from) / 2
            let middle = (to + from) / 2
            var sum = 128.0 / 225 * simd_length(velocity(middle))
            for (node, weight) in [
                (0.5384693101056831, 0.47862867049936647), (0.906179845938664, 0.23692688505618908),
            ] {
                sum += weight * simd_length(velocity(middle - half * node))
                sum += weight * simd_length(velocity(middle + half * node))
            }
            return sum * half
        }

        func distance(from: Double = 0, to: Double) -> Double {
            if isLine { return simd_length(points.3 - points.0) * (to - from) }
            let hull =
                simd_length(points.1 - points.0) + simd_length(points.2 - points.1)
                + simd_length(points.3 - points.2)
            func refine(_ from: Double, _ to: Double, _ whole: Double) -> Double {
                // Coordinates beyond the numeric range have no length that halving could refine.
                guard whole.isFinite else { return whole }
                let middle = (from + to) / 2
                let left = estimate(from, middle)
                let right = estimate(middle, to)
                // Halving further than this no longer changes a double-precision parameter usefully.
                if abs(left + right - whole) <= hull * 1e-9 || to - from < 1e-9 { return left + right }
                return refine(from, middle, left) + refine(middle, to, right)
            }
            return refine(from, to, estimate(from, to))
        }

        /// The curve parameter at a distance from the start of this segment.
        func parameter(at distance: Double) -> Double {
            guard length > 0 else { return 0 }
            if isLine { return distance / length }
            var low = 0.0
            var high = 1.0
            var t = distance / length
            var steps = 0
            while high - low > 1e-12 {
                let error = self.distance(to: t) - distance
                if abs(error) <= length * 1e-9 { return t }
                if error > 0 { high = t } else { low = t }
                let speed = simd_length(velocity(t))
                let next = t - error / speed
                // Newton steps converge fast on smooth curves. Near a cusp only halving is reliable.
                t = steps < 8 && speed > 0 && next > low && next < high ? next : (low + high) / 2
                steps += 1
            }
            return t
        }
    }

    private var segments: [Segment] = []
    private var origin: SIMD2<Double>?
    package private(set) var length = 0.0

    let isClosed: Bool

    package init(_ path: CGPath) {
        var current = SIMD2<Double>.zero
        var start = SIMD2<Double>.zero
        var measured: [Segment] = []
        var first: SIMD2<Double>?
        var total = 0.0
        func vector(_ point: CGPoint) -> SIMD2<Double> { SIMD2(point.x, point.y) }
        func add(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ end: SIMD2<Double>, line: Bool) {
            var segment = Segment(points: (current, a, b, end), isLine: line)
            segment.start = total
            segment.length = segment.distance(to: 1)
            current = end
            guard segment.length > 0, segment.length.isFinite else { return }
            total += segment.length
            measured.append(segment)
        }
        var moves = 0
        var endsClosed = false
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            endsClosed = element.type == .closeSubpath
            switch element.type {
            case .moveToPoint:
                moves += 1
                current = vector(element.points[0])
                start = current
                if first == nil { first = current }
            case .addLineToPoint:
                let end = vector(element.points[0])
                add(current, end, end, line: true)
            case .addQuadCurveToPoint:
                let control = vector(element.points[0])
                let end = vector(element.points[1])
                add(
                    current + (control - current) * (2.0 / 3),
                    end + (control - end) * (2.0 / 3),
                    end,
                    line: false
                )
            case .addCurveToPoint:
                add(
                    vector(element.points[0]),
                    vector(element.points[1]),
                    vector(element.points[2]),
                    line: false
                )
            case .closeSubpath:
                add(current, start, start, line: true)
            @unknown default: break
            }
        }
        isClosed = moves == 1 && endsClosed
        segments = measured
        origin = first
        length = total
    }

    /// The point at a distance, clamped to the path, and the direction there in radians.
    package func point(at distance: Double) -> (point: CGPoint, angle: Double)? {
        guard let origin else { return nil }
        guard !segments.isEmpty else { return (CGPoint(x: origin.x, y: origin.y), 0) }
        let distance = min(max(distance, 0), length)
        var low = 0
        var high = segments.count - 1
        while low < high {
            let middle = (low + high) / 2
            if segments[middle].start + segments[middle].length < distance {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let segment = segments[low]
        let t = segment.parameter(at: distance - segment.start)
        let position = segment.position(t)
        var direction = segment.velocity(t)
        // A control point on an endpoint leaves no velocity there. The nearby chord has the direction.
        if simd_length_squared(direction) == 0 {
            direction = segment.position(min(1, t + 1e-4)) - segment.position(max(0, t - 1e-4))
        }
        return (CGPoint(x: position.x, y: position.y), atan2(direction.y, direction.x))
    }
}
