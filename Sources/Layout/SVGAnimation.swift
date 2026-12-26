import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

/// Resolved declarative SMIL animation overrides for an SVG fragment at a specific timestamp `t`.
struct SVGAnimationState {
    static let empty = SVGAnimationState(animationsByTarget: [:], time: 0)

    enum TransformOverride {
        case none
        case replace(CGAffineTransform)
        case sum(CGAffineTransform)

        mutating func apply(_ next: CGAffineTransform, additive: Bool) {
            if additive {
                switch self {
                case .none:
                    self = .sum(next)
                case .sum(let current):
                    self = .sum(next.concatenating(current))
                case .replace(let current):
                    self = .replace(next.concatenating(current))
                }
            } else {
                self = .replace(next)
            }
        }

        func resolve(against base: CGAffineTransform) -> CGAffineTransform {
            switch self {
            case .none: return base
            case .replace(let override): return override
            case .sum(let delta): return delta.concatenating(base)
            }
        }
    }

    private let animationsByTarget: [ObjectIdentifier: [SVGAnimation]]
    private let time: Double

    var isEmpty: Bool { animationsByTarget.isEmpty }

    init(fragment: SVGBounds, time: Double) {
        self.time = time
        guard time.isFinite else {
            animationsByTarget = [:]
            return
        }
        var grouped: [ObjectIdentifier: [SVGAnimation]] = [:]
        var stack: [Node] = [fragment.root]
        while let current = stack.popLast() {
            let tag = current.tag.lowercased()
            if current.namespace == .svg, tag == "set" || tag == "animate" || tag == "animatetransform" {
                if let animation = SVGAnimation(node: current, tag: tag) {
                    let target: Node?
                    if let href = svgAnimAttr(current, "href") ?? svgAnimAttr(current, "xlink:href"),
                        !href.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        target = fragment.element(href)
                    } else {
                        target = current.parent
                    }
                    if let target, target.isElement {
                        grouped[ObjectIdentifier(target), default: []].append(animation)
                    }
                }
            }
            for child in current.children.reversed() where child.isElement {
                stack.append(child)
            }
        }
        animationsByTarget = grouped
    }

    private init(animationsByTarget: [ObjectIdentifier: [SVGAnimation]], time: Double) {
        self.animationsByTarget = animationsByTarget
        self.time = time
    }

    /// Apply all active animations targeting `node` onto `style` and return any transform override.
    func apply(
        to node: Node,
        style: inout ComputedStyle,
        currentColor: Color
    ) -> TransformOverride {
        guard let animations = animationsByTarget[ObjectIdentifier(node)], !animations.isEmpty else {
            return .none
        }
        var transformOverride = TransformOverride.none
        for animation in animations {
            guard let sample = animation.sample(at: time) else { continue }
            switch animation.kind {
            case .set(let value):
                guard !animation.attributeName.isEmpty else { continue }
                style[animation.attributeName] = value
            case .animate(let spec):
                guard !animation.attributeName.isEmpty else { continue }
                let baseValue = style[animation.attributeName] ?? node[animation.attributeName]
                let ink = style["color"].flatMap(parseColor) ?? currentColor
                if let resolved = spec.evaluate(
                    at: sample,
                    base: baseValue,
                    additive: animation.additive,
                    accumulate: animation.accumulate,
                    currentColor: ink
                ) {
                    style[animation.attributeName] = resolved
                }
            case .transform(let type, let spec):
                if let matrix = spec.evaluate(
                    type: type,
                    at: sample,
                    accumulate: animation.accumulate
                ) {
                    transformOverride.apply(matrix, additive: animation.additive)
                }
            }
        }
        return transformOverride
    }
}

private func svgAnimAttr(_ node: Node, _ name: String) -> String? {
    node[name] ?? node[name.lowercased()]
}

/// Parsed SMIL declarative animation (`<set>`, `<animate>`, `<animateTransform>`).
private struct SVGAnimation {
    enum CalcMode {
        case linear
        case discrete
    }

    enum FillMode {
        case remove
        case freeze
    }

    enum TransformType: String {
        case translate
        case scale
        case rotate
        case skewX = "skewx"
        case skewY = "skewy"
    }

    struct Sample {
        /// Normalized progress within the current repeat iteration (`0...1`).
        let progress: Double
        /// Zero-based repeat iteration index.
        let iteration: Int
    }

    enum Kind {
        case set(String)
        case animate(ValueSpec)
        case transform(TransformType, TransformSpec)
    }

    struct Timing {
        let begin: Double
        let duration: Double
        let repeatCount: Double
        let end: Double?
        let fill: FillMode

        init?(node: Node) {
            if let rawBegin = svgAnimAttr(node, "begin")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawBegin.isEmpty
            {
                let parsed = rawBegin.split(separator: ";").compactMap {
                    SVGAnimation.parseClockValue(String($0))
                }
                guard let first = parsed.first else { return nil }
                begin = first
            } else {
                begin = 0
            }

            guard let rawDur = svgAnimAttr(node, "dur")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawDur.isEmpty
            else { return nil }
            if rawDur.lowercased() == "indefinite" {
                duration = .infinity
            } else if let dur = SVGAnimation.parseClockValue(rawDur), dur > 0, dur.isFinite {
                duration = dur
            } else {
                return nil
            }

            if let rawRepeat = svgAnimAttr(node, "repeatCount")?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !rawRepeat.isEmpty {
                if rawRepeat.lowercased() == "indefinite" {
                    repeatCount = .infinity
                } else if let count = Double(rawRepeat), count > 0, count.isFinite {
                    repeatCount = count
                } else {
                    return nil
                }
            } else {
                repeatCount = 1
            }

            if let rawEnd = svgAnimAttr(node, "end")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawEnd.isEmpty
            {
                if rawEnd.lowercased() == "indefinite" {
                    end = nil
                } else if let parsedEnd = SVGAnimation.parseClockValue(rawEnd), parsedEnd.isFinite {
                    end = parsedEnd
                } else {
                    return nil
                }
            } else {
                end = nil
            }

            let rawFill = svgAnimAttr(node, "fill")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            fill = rawFill == "freeze" ? .freeze : .remove
        }

        private static func clampedIteration(_ value: Double) -> Int {
            guard value.isFinite else { return Int.max / 2 }
            return Int(min(max(0, value), Double(Int.max / 2)))
        }

        func sample(at time: Double) -> Sample? {
            guard time.isFinite, time >= begin else { return nil }
            if let end, end < begin { return nil }
            if duration.isInfinite {
                if let end, time >= end, fill != .freeze { return nil }
                return Sample(progress: 0, iteration: 0)
            }
            let activeDuration = repeatCount.isInfinite ? Double.infinity : duration * repeatCount
            let rawActiveEnd = begin + activeDuration
            let activeEnd = end.map { min(rawActiveEnd, $0) } ?? rawActiveEnd
            guard activeEnd >= begin else { return nil }

            if time >= activeEnd {
                guard fill == .freeze else { return nil }
                if activeEnd == rawActiveEnd, repeatCount.isFinite {
                    if repeatCount == repeatCount.rounded(), repeatCount >= 1 {
                        return Sample(progress: 1, iteration: Self.clampedIteration(repeatCount - 1))
                    }
                    let whole = floor(repeatCount)
                    let fraction = (repeatCount - whole).isFinite ? min(1, max(0, repeatCount - whole)) : 0
                    return Sample(progress: fraction, iteration: Self.clampedIteration(whole))
                }
                let elapsed = max(0, activeEnd - begin)
                let whole = floor(elapsed / duration)
                let local = elapsed.truncatingRemainder(dividingBy: duration)
                if local == 0, elapsed > 0 {
                    return Sample(progress: 1, iteration: max(0, Self.clampedIteration(whole) - 1))
                }
                let ratio = local / duration
                let progress = ratio.isFinite ? min(1, max(0, ratio)) : 0
                return Sample(progress: progress, iteration: Self.clampedIteration(whole))
            }

            let elapsed = time - begin
            let whole = floor(elapsed / duration)
            let local = elapsed.truncatingRemainder(dividingBy: duration)
            let ratio = local / duration
            let progress = ratio.isFinite ? min(1, max(0, ratio)) : 0
            return Sample(progress: progress, iteration: Self.clampedIteration(whole))
        }
    }

    struct ValueSpec {
        let values: [String]
        let keyTimes: [Double]?
        let calcMode: CalcMode
        let isByOnly: Bool
        let hasFrom: Bool
        let hasTo: Bool
        let byValue: String?

        init?(node: Node) {
            let rawCalcMode = svgAnimAttr(node, "calcMode")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            calcMode = rawCalcMode == "discrete" ? .discrete : .linear

            if let rawValues = svgAnimAttr(node, "values") {
                let parsed = rawValues.split(separator: ";", omittingEmptySubsequences: false).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                guard !parsed.isEmpty else { return nil }
                values = parsed
                keyTimes = SVGAnimation.parseKeyTimes(svgAnimAttr(node, "keyTimes"), count: parsed.count)
                isByOnly = false
                hasFrom = false
                hasTo = false
                byValue = nil
                return
            }

            let from = svgAnimAttr(node, "from")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let to = svgAnimAttr(node, "to")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let by = svgAnimAttr(node, "by")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validFrom = from.flatMap { $0.isEmpty ? nil : $0 }
            let validTo = to.flatMap { $0.isEmpty ? nil : $0 }
            let validBy = by.flatMap { $0.isEmpty ? nil : $0 }

            hasFrom = validFrom != nil
            hasTo = validTo != nil
            byValue = validBy
            keyTimes = nil

            if let f = validFrom, let t = validTo {
                values = [f, t]
                isByOnly = false
            } else if let f = validFrom, let b = validBy {
                guard let resolvedTo = SVGAnimation.addValues(f, b) else { return nil }
                values = [f, resolvedTo]
                isByOnly = false
            } else if let t = validTo {
                values = [t]
                isByOnly = false
            } else if let b = validBy {
                values = [b]
                isByOnly = true
            } else {
                return nil
            }
        }

        func evaluate(
            at sample: Sample,
            base: String?,
            additive: Bool,
            accumulate: Bool,
            currentColor: Color
        ) -> String? {
            if isByOnly {
                guard let byValue else { return nil }
                guard let baseVal = SVGAnimation.parseLength(base ?? "0"),
                    let delta = SVGAnimation.parseLength(byValue)
                else {
                    return sample.progress >= 1 ? byValue : base
                }
                let unit = delta.unit.isEmpty ? baseVal.unit : delta.unit
                let accumulated = accumulate ? Double(sample.iteration) * delta.number : 0
                return SVGAnimation.formatLength(
                    baseVal.number + accumulated + delta.number * sample.progress,
                    unit: unit
                )
            }

            let resolvedValues: [String]
            if values.count == 1, hasTo, !hasFrom, let base, !base.isEmpty {
                resolvedValues = [base, values[0]]
            } else {
                resolvedValues = values
            }

            guard !resolvedValues.isEmpty else { return nil }
            let rawValue: String
            if resolvedValues.count == 1 {
                rawValue = resolvedValues[0]
            } else if calcMode == .discrete {
                let index = SVGAnimation.discreteIndex(
                    progress: sample.progress,
                    count: resolvedValues.count,
                    keyTimes: keyTimes
                )
                rawValue = resolvedValues[index]
            } else {
                let (index, localT) = SVGAnimation.segment(
                    progress: sample.progress,
                    count: resolvedValues.count,
                    keyTimes: keyTimes
                )
                rawValue =
                    SVGAnimation.interpolateValue(
                        from: resolvedValues[index],
                        to: resolvedValues[index + 1],
                        t: localT,
                        currentColor: currentColor
                    ) ?? resolvedValues[index]
            }

            var output = rawValue
            if accumulate, sample.iteration > 0, let endVal = resolvedValues.last,
                let endLen = SVGAnimation.parseLength(endVal),
                let curLen = SVGAnimation.parseLength(output),
                endLen.unit.isEmpty || curLen.unit.isEmpty || endLen.unit == curLen.unit
            {
                let unit = curLen.unit.isEmpty ? endLen.unit : curLen.unit
                output = SVGAnimation.formatLength(
                    curLen.number + Double(sample.iteration) * endLen.number,
                    unit: unit
                )
            }
            if additive, let base,
                let summed = SVGAnimation.addValues(base, output)
            {
                output = summed
            }
            return output
        }
    }

    struct TransformSpec {
        let frames: [[Double]]
        let keyTimes: [Double]?
        let calcMode: CalcMode
        let isByOnly: Bool

        init?(node: Node, type: TransformType) {
            let rawCalcMode = svgAnimAttr(node, "calcMode")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            calcMode = rawCalcMode == "discrete" ? .discrete : .linear

            func parseParams(_ raw: String) -> [Double]? {
                let nums = SVGNumbers(raw).values.filter(\.isFinite)
                guard !nums.isEmpty else { return nil }
                return nums
            }

            if let rawValues = svgAnimAttr(node, "values") {
                let tokens = rawValues.split(separator: ";", omittingEmptySubsequences: false).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                let parsed = tokens.compactMap(parseParams)
                guard !parsed.isEmpty, parsed.count == tokens.count else { return nil }
                frames = parsed
                keyTimes = SVGAnimation.parseKeyTimes(svgAnimAttr(node, "keyTimes"), count: parsed.count)
                isByOnly = false
                return
            }

            let from = svgAnimAttr(node, "from").flatMap(parseParams)
            let to = svgAnimAttr(node, "to").flatMap(parseParams)
            let by = svgAnimAttr(node, "by").flatMap(parseParams)
            keyTimes = nil

            if let f = from, let t = to {
                frames = [f, t]
                isByOnly = false
            } else if let f = from, let b = by {
                let paired = Self.normalizedPair(f, b, type: type)
                frames = [paired.0, zip(paired.0, paired.1).map(+)]
                isByOnly = false
            } else if let t = to {
                let identity = Self.identityParams(matching: t, type: type)
                frames = [identity, t]
                isByOnly = false
            } else if let b = by {
                let identity = Self.identityParams(matching: b, type: type)
                frames = [identity, b]
                isByOnly = true
            } else {
                return nil
            }
        }

        private static func identityParams(matching other: [Double], type: TransformType) -> [Double] {
            switch type {
            case .scale:
                return Array(repeating: 1, count: other.count)
            case .rotate:
                if other.count >= 3 { return [0, other[1], other[2]] }
                return [0]
            case .translate, .skewX, .skewY:
                return Array(repeating: 0, count: other.count)
            }
        }

        private static func normalizedPair(
            _ a: [Double],
            _ b: [Double],
            type: TransformType
        ) -> ([Double], [Double]) {
            switch type {
            case .translate:
                return ([a[0], a.count > 1 ? a[1] : 0], [b[0], b.count > 1 ? b[1] : 0])
            case .scale:
                return ([a[0], a.count > 1 ? a[1] : a[0]], [b[0], b.count > 1 ? b[1] : b[0]])
            case .rotate:
                if a.count >= 3 || b.count >= 3 {
                    let cx = a.count >= 3 ? a[1] : b[1]
                    let cy = a.count >= 3 ? a[2] : b[2]
                    return (
                        [a[0], a.count >= 3 ? a[1] : cx, a.count >= 3 ? a[2] : cy],
                        [b[0], b.count >= 3 ? b[1] : cx, b.count >= 3 ? b[2] : cy]
                    )
                }
                return ([a[0]], [b[0]])
            case .skewX, .skewY:
                return ([a[0]], [b[0]])
            }
        }

        func evaluate(
            type: TransformType,
            at sample: Sample,
            accumulate: Bool
        ) -> CGAffineTransform? {
            guard !frames.isEmpty else { return nil }
            var params: [Double]
            if frames.count == 1 {
                params = frames[0]
            } else if calcMode == .discrete {
                let index = SVGAnimation.discreteIndex(
                    progress: sample.progress,
                    count: frames.count,
                    keyTimes: keyTimes
                )
                params = frames[index]
            } else {
                let (index, localT) = SVGAnimation.segment(
                    progress: sample.progress,
                    count: frames.count,
                    keyTimes: keyTimes
                )
                let (a, b) = Self.normalizedPair(frames[index], frames[index + 1], type: type)
                params = zip(a, b).map { $0 + ($1 - $0) * localT }
            }
            if accumulate, sample.iteration > 0, let endFrame = frames.last {
                let (cur, end) = Self.normalizedPair(params, endFrame, type: type)
                let count = Double(sample.iteration)
                params = zip(cur, end).map { $0 + $1 * count }
            }
            return Self.matrix(type: type, params: params)
        }

        private static func matrix(type: TransformType, params: [Double]) -> CGAffineTransform? {
            guard !params.isEmpty, params.allSatisfy(\.isFinite) else { return nil }
            switch type {
            case .translate:
                let tx = params[0]
                let ty = params.count > 1 ? params[1] : 0
                return CGAffineTransform(translationX: tx, y: ty)
            case .scale:
                let sx = params[0]
                let sy = params.count > 1 ? params[1] : sx
                return CGAffineTransform(scaleX: sx, y: sy)
            case .rotate:
                let radians = params[0] * .pi / 180
                if params.count >= 3 {
                    let cx = params[1]
                    let cy = params[2]
                    return CGAffineTransform(translationX: -cx, y: -cy)
                        .concatenating(CGAffineTransform(rotationAngle: radians))
                        .concatenating(CGAffineTransform(translationX: cx, y: cy))
                }
                return CGAffineTransform(rotationAngle: radians)
            case .skewX:
                let radians = params[0] * .pi / 180
                return CGAffineTransform(a: 1, b: 0, c: tan(radians), d: 1, tx: 0, ty: 0)
            case .skewY:
                let radians = params[0] * .pi / 180
                return CGAffineTransform(a: 1, b: tan(radians), c: 0, d: 1, tx: 0, ty: 0)
            }
        }
    }

    let attributeName: String
    let timing: Timing
    let additive: Bool
    let accumulate: Bool
    let kind: Kind

    init?(node: Node, tag: String) {
        guard let timing = Timing(node: node) else { return nil }
        self.timing = timing
        let rawAttr = svgAnimAttr(node, "attributeName")?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let rawAdditive = svgAnimAttr(node, "additive")?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let rawAccumulate = svgAnimAttr(node, "accumulate")?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        accumulate = rawAccumulate == "sum"

        switch tag {
        case "set":
            guard let attr = rawAttr, !attr.isEmpty,
                let to = svgAnimAttr(node, "to")
            else { return nil }
            attributeName = attr
            additive = false
            kind = .set(to.trimmingCharacters(in: .whitespacesAndNewlines))
        case "animate":
            guard let attr = rawAttr, !attr.isEmpty,
                let spec = ValueSpec(node: node)
            else { return nil }
            attributeName = attr
            additive = rawAdditive == "sum" || (rawAdditive != "replace" && spec.isByOnly)
            kind = .animate(spec)
        case "animatetransform":
            let attr = rawAttr ?? "transform"
            guard attr == "transform" else { return nil }
            let rawType = svgAnimAttr(node, "type")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard let type = rawType.flatMap(TransformType.init(rawValue:)),
                let spec = TransformSpec(node: node, type: type)
            else { return nil }
            attributeName = attr
            additive = rawAdditive == "sum" || (rawAdditive != "replace" && spec.isByOnly)
            kind = .transform(type, spec)
        default:
            return nil
        }
    }

    func sample(at time: Double) -> Sample? {
        timing.sample(at: time)
    }

    // MARK: Parsing & Interpolation

    static func parseClockValue(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "indefinite" else { return nil }

        if trimmed.contains(":") {
            var sign = 1.0
            var body = trimmed[...]
            if body.hasPrefix("+") {
                body = body.dropFirst()
            } else if body.hasPrefix("-") {
                sign = -1
                body = body.dropFirst()
            }
            let parts = body.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 || parts.count == 3 else { return nil }
            let numbers = parts.compactMap { Double($0) }
            guard numbers.count == parts.count, numbers.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                return nil
            }
            let seconds: Double
            if numbers.count == 2 {
                seconds = numbers[0] * 60 + numbers[1]
            } else {
                seconds = numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
            }
            return sign * seconds
        }

        let multiplier: Double
        let numeric: Substring
        if trimmed.hasSuffix("ms") {
            multiplier = 0.001
            numeric = trimmed.dropLast(2)
        } else if trimmed.hasSuffix("min") {
            multiplier = 60
            numeric = trimmed.dropLast(3)
        } else if trimmed.hasSuffix("h") {
            multiplier = 3600
            numeric = trimmed.dropLast(1)
        } else if trimmed.hasSuffix("s") {
            multiplier = 1
            numeric = trimmed.dropLast(1)
        } else {
            multiplier = 1
            numeric = trimmed[...]
        }
        guard let value = Double(numeric), value.isFinite else { return nil }
        return value * multiplier
    }

    static func parseKeyTimes(_ raw: String?, count: Int) -> [Double]? {
        guard let raw, !raw.isEmpty, count >= 2 else { return nil }
        let parts = raw.split(separator: ";").compactMap {
            Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard parts.count == count, parts.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else {
            return nil
        }
        for i in 1..<parts.count where parts[i] < parts[i - 1] {
            return nil
        }
        return parts
    }

    static func discreteIndex(progress: Double, count: Int, keyTimes: [Double]?) -> Int {
        guard count > 1 else { return 0 }
        let times = keyTimes ?? (0..<count).map { Double($0) / Double(count) }
        var index = 0
        for i in 0..<count where progress >= times[i] {
            index = i
        }
        return index
    }

    static func segment(progress: Double, count: Int, keyTimes: [Double]?) -> (Int, Double) {
        guard count >= 2 else { return (0, 0) }
        let times = keyTimes ?? (0..<count).map { Double($0) / Double(count - 1) }
        for i in 0..<(count - 1) {
            let start = times[i]
            let end = times[i + 1]
            if progress <= end || i == count - 2 {
                let span = end - start
                let localT = span > 0 ? min(1, max(0, (progress - start) / span)) : 1
                return (i, localT)
            }
        }
        return (count - 2, 1)
    }

    struct LengthValue {
        let number: Double
        let unit: String
    }

    static func parseLength(_ raw: String) -> LengthValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var idx = trimmed.startIndex
        if trimmed[idx] == "+" || trimmed[idx] == "-" { idx = trimmed.index(after: idx) }
        var sawDigit = false
        while idx < trimmed.endIndex, trimmed[idx].isASCII && trimmed[idx].isNumber {
            sawDigit = true
            idx = trimmed.index(after: idx)
        }
        if idx < trimmed.endIndex, trimmed[idx] == "." {
            idx = trimmed.index(after: idx)
            while idx < trimmed.endIndex, trimmed[idx].isASCII && trimmed[idx].isNumber {
                sawDigit = true
                idx = trimmed.index(after: idx)
            }
        }
        guard sawDigit else { return nil }
        if idx < trimmed.endIndex, trimmed[idx] == "e" || trimmed[idx] == "E" {
            let expStart = idx
            var expIdx = trimmed.index(after: idx)
            if expIdx < trimmed.endIndex, trimmed[expIdx] == "+" || trimmed[expIdx] == "-" {
                expIdx = trimmed.index(after: expIdx)
            }
            var sawExp = false
            while expIdx < trimmed.endIndex, trimmed[expIdx].isASCII && trimmed[expIdx].isNumber {
                sawExp = true
                expIdx = trimmed.index(after: expIdx)
            }
            idx = sawExp ? expIdx : expStart
        }
        guard let number = Double(trimmed[..<idx]), number.isFinite else { return nil }
        let unit = String(trimmed[idx...]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard
            unit.isEmpty
                || ["px", "%", "em", "rem", "pt", "pc", "cm", "mm", "in", "vw", "vh", "deg"]
                    .contains(unit)
        else { return nil }
        return LengthValue(number: number, unit: unit)
    }

    static func formatLength(_ value: Double, unit: String) -> String {
        guard value.isFinite else { return "0\(unit)" }
        let normalized = value == 0 ? 0 : value
        if normalized == normalized.rounded() && abs(normalized) <= 1e15 {
            return "\(Int64(normalized))\(unit)"
        }
        var text = String(format: "%.6f", normalized)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return "\(text)\(unit)"
    }

    static func addValues(_ a: String, _ b: String) -> String? {
        guard let left = parseLength(a), let right = parseLength(b),
            left.unit.isEmpty || right.unit.isEmpty || left.unit == right.unit
        else { return nil }
        return formatLength(left.number + right.number, unit: left.unit.isEmpty ? right.unit : left.unit)
    }

    static func interpolateValue(
        from: String,
        to: String,
        t: Double,
        currentColor: Color
    ) -> String? {
        if let left = parseLength(from), let right = parseLength(to),
            left.unit.isEmpty || right.unit.isEmpty || left.unit == right.unit
        {
            let unit = left.unit.isEmpty ? right.unit : left.unit
            return formatLength(left.number + (right.number - left.number) * t, unit: unit)
        }
        if let c0 = parseColor(from, currentColor: currentColor),
            let c1 = parseColor(to, currentColor: currentColor)
        {
            let ft = Float(t)
            let r = Int((min(1, max(0, c0.x + (c1.x - c0.x) * ft)) * 255).rounded())
            let g = Int((min(1, max(0, c0.y + (c1.y - c0.y) * ft)) * 255).rounded())
            let b = Int((min(1, max(0, c0.z + (c1.z - c0.z) * ft)) * 255).rounded())
            let a = min(1, max(0, c0.w + (c1.w - c0.w) * ft))
            if a >= 0.9999 {
                return "rgb(\(r), \(g), \(b))"
            }
            var alpha = String(format: "%.4f", a)
            while alpha.hasSuffix("0") { alpha.removeLast() }
            if alpha.hasSuffix(".") { alpha.removeLast() }
            return "rgba(\(r), \(g), \(b), \(alpha))"
        }
        return t < 1 ? from : to
    }
}
