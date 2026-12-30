/// Find the end of the interval containing a sample in sorted keyframes or
/// easing stops. At a discontinuity the last matching stop starts the interval.
func timingIntervalEnd<Stop>(_ stops: [Stop], isAfter: (Stop) -> Bool) -> Int {
    var low = 0
    var high = stops.count
    while low < high {
        let middle = low + (high - low) / 2
        if isAfter(stops[middle]) {
            high = middle
        } else {
            low = middle + 1
        }
    }
    return low
}

/// Decimal times such as 300ms / 100ms can land one representable value
/// away from a whole iteration or step. Snap only adjacent values.
func snapTimingBoundary(_ value: Double) -> Double {
    let nearest = value.rounded()
    return nearest == value.nextUp || nearest == value.nextDown ? nearest : value
}

/// CSS Easing Functions. The caller supplies progress within a single interval.
package enum TimingFunction: Equatable, Sendable {
    case linear
    case piecewise([Point])
    case cubicBezier(Double, Double, Double, Double)
    case steps(Double, StepPosition)

    package struct Point: Equatable, Sendable {
        package var input: Double
        package let output: Double

        package init(input: Double, output: Double) {
            self.input = input
            self.output = output
        }
    }

    package enum StepPosition: Sendable {
        case start, end, both, none
    }

    package static let ease = cubicBezier(0.25, 0.1, 0.25, 1)

    package static func parse(_ value: String) -> TimingFunction? {
        let text = CSSMathReduction.reducingArguments(value).trimmingCSSWhitespace()
        let open = text.firstIndex(of: "(") ?? text.endIndex
        guard let name = cssUnescapeIdentifier(String(text[..<open]))?.lowercased() else { return nil }
        if open == text.endIndex {
            return switch name {
            case "linear": .linear
            case "ease": .ease
            case "ease-in": .cubicBezier(0.42, 0, 1, 1)
            case "ease-out": .cubicBezier(0, 0, 0.58, 1)
            case "ease-in-out": .cubicBezier(0.42, 0, 0.58, 1)
            case "step-start": .steps(1, .start)
            case "step-end": .steps(1, .end)
            default: nil
            }
        }

        guard text.last == ")" else { return nil }
        let body = String(text[open...].dropFirst().dropLast())
        let args = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        switch name {
        case "cubic-bezier":
            guard args.count == 4,
                let x1 = cssNumber(args[0]), let y1 = cssNumber(args[1]),
                let x2 = cssNumber(args[2]), let y2 = cssNumber(args[3]),
                (0...1).contains(x1), (0...1).contains(x2)
            else { return nil }
            return .cubicBezier(x1, y1, x2, y2)
        case "steps":
            guard args.count == 1 || args.count == 2,
                let count = cssNumber(args[0]), count >= 1,
                !args[0].contains(where: { $0 == "." || $0 == "e" || $0 == "E" })
            else { return nil }
            let position = args.count == 1 ? "end" : cssUnescapeIdentifier(args[1])?.lowercased()
            switch position {
            case "start", "jump-start": return .steps(count, .start)
            case "end", "jump-end": return .steps(count, .end)
            case "jump-both": return .steps(count, .both)
            case "jump-none" where count >= 2: return .steps(count, .none)
            default: return nil
            }
        case "linear":
            return parseStops(args)
        default:
            return nil
        }
    }

    /// Expand paired percentages and distribute omitted positions evenly
    /// between their nearest specified neighbors (CSS Easing 2 §2.1).
    private static func parseStops(_ args: [String]) -> TimingFunction? {
        var points: [Point] = []
        var previous = 0
        for (index, argument) in args.enumerated() {
            var tokens = CSSComponentScanner.splitWhitespace(argument)
            guard (1...3).contains(tokens.count) else { return nil }
            let outputToken = tokens.first?.last == "%" ? tokens.removeLast() : tokens.removeFirst()
            guard let output = cssNumber(outputToken) else { return nil }
            var inputs: [Double] = []
            for token in tokens {
                guard token.last == "%", let percent = cssNumber(String(token.dropLast())) else { return nil }
                inputs.append(percent / 100)
            }
            if inputs.isEmpty {
                if index == 0 {
                    inputs.append(0)
                } else if index == args.count - 1 {
                    inputs.append(1)
                } else {
                    points.append(Point(input: 0, output: output))
                    continue
                }
            }
            for input in inputs {
                let start = points.isEmpty ? input : points[previous].input
                let end = max(start, input)
                let distance = Double(points.count - previous)
                for i in points.indices.dropFirst(previous + 1) {
                    points[i].input = start + (end - start) * (Double(i - previous) / distance)
                }
                previous = points.count
                points.append(Point(input: end, output: output))
            }
        }
        return .piecewise(points)
    }

    package var cssText: String {
        switch self {
        case .linear:
            return "linear"
        case .cubicBezier(0.25, 0.1, 0.25, 1):
            return "ease"
        case .cubicBezier(0.42, 0, 1, 1):
            return "ease-in"
        case .cubicBezier(0, 0, 0.58, 1):
            return "ease-out"
        case .cubicBezier(0.42, 0, 0.58, 1):
            return "ease-in-out"
        case .cubicBezier(let x1, let y1, let x2, let y2):
            return
                "cubic-bezier(\(CSSInterpolation.formatNumber(x1)), \(CSSInterpolation.formatNumber(y1)), \(CSSInterpolation.formatNumber(x2)), \(CSSInterpolation.formatNumber(y2)))"
        case .steps(1, .start):
            return "step-start"
        case .steps(1, .end):
            return "step-end"
        case .steps(let count, let position):
            let pos: String
            switch position {
            case .start: pos = "jump-start"
            case .end: pos = "end"
            case .both: pos = "jump-both"
            case .none: pos = "jump-none"
            }
            return position == .end
                ? "steps(\(CSSInterpolation.formatNumber(count)))"
                : "steps(\(CSSInterpolation.formatNumber(count)), \(pos))"
        case .piecewise(let points):
            let parts = points.map { point in
                "\(CSSInterpolation.formatNumber(point.output)) \(CSSInterpolation.formatNumber(point.input * 100))%"
            }
            return "linear(\(parts.joined(separator: ", ")))"
        }
    }

    package func value(at progress: Double, before: Bool = false) -> Double {
        switch self {
        case .linear: return progress
        case .piecewise(let points):
            if points.count == 1 || (before && progress == points[0].input) { return points[0].output }
            let next = timingIntervalEnd(points) { $0.input > progress }
            let index = min(max(1, next), points.count - 1)
            let a = points[index - 1]
            let b = points[index]
            if b.input == a.input { return next == 0 ? a.output : b.output }
            let fraction = (progress - a.input) / (b.input - a.input)
            return a.output + fraction * (b.output - a.output)
        case .steps(let count, let position):
            let scaled = snapTimingBoundary(progress * count)
            var step = scaled.rounded(.down)
            if before && scaled == step { step -= 1 }
            if position == .start || position == .both { step += 1 }
            let jumps = count + (position == .both ? 1 : position == .none ? -1 : 0)
            // CSS Easing §2.3.1 clamps only on the side where the input is in range.
            if progress >= 0 { step = max(0, step) }
            if progress <= 1 { step = min(jumps, step) }
            return step / jumps
        case .cubicBezier(let x1, let y1, let x2, let y2):
            if progress == 0 || progress == 1 { return progress }
            // CSS Easing §2.2.1 extends the curve along its endpoint tangents.
            if progress < 0 {
                if x1 > 0 { return progress * y1 / x1 }
                if x2 > 0 { return progress * y2 / x2 }
                return 0
            }
            if progress > 1 {
                if x2 < 1 { return 1 + (progress - 1) * (1 - y2) / (1 - x2) }
                if x1 < 1 { return 1 + (progress - 1) * (1 - y1) / (1 - x1) }
                return 1
            }
            func cubic(_ t: Double, _ a: Double, _ b: Double) -> Double {
                let s = 1 - t
                return 3 * s * t * (s * a + t * b) + t * t * t
            }
            // Valid x controls make x(t) monotone. Bisect even at horizontal
            // tangents until x matches or no intermediate Double remains.
            var low = 0.0
            var high = 1.0
            while true {
                let t = (low + high) / 2
                let x = cubic(t, x1, x2)
                if x == progress || t == low || t == high { return cubic(t, y1, y2) }
                if x < progress { low = t } else { high = t }
            }
        }
    }
}
