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
        var entries: [(node: Node, target: Node, animation: SVGAnimation)] = []
        var stack: [Node] = [fragment.root]
        while let current = stack.popLast() {
            let tag = current.tag.lowercased()
            if current.namespace == .svg,
                tag == "set" || tag == "animate" || tag == "animatecolor" || tag == "animatetransform"
                    || tag == "animatemotion"
            {
                if let animation = SVGAnimation(node: current, tag: tag, fragment: fragment) {
                    let target: Node?
                    if let href = current.svgReference ?? svgAnimAttr(current, "xlink:href"),
                        !href.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        target = fragment.element(href)
                    } else {
                        target = current.parent
                    }
                    if let target, target.isElement {
                        entries.append((node: current, target: target, animation: animation))
                    }
                }
            }
            for child in current.children.reversed() where child.isElement {
                stack.append(child)
            }
        }
        SVGAnimation.resolveTimings(&entries, upTo: time)
        var grouped: [ObjectIdentifier: [SVGAnimation]] = [:]
        for entry in entries {
            grouped[ObjectIdentifier(entry.target), default: []].append(entry.animation)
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
                let baseValue = style[animation.attributeName] ?? svgAnimAttr(node, animation.attributeName)
                let ink = style["color"].flatMap(parseColor) ?? currentColor
                if let resolved = spec.evaluate(
                    at: sample,
                    base: baseValue,
                    attributeName: animation.attributeName,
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
            case .motion(let spec):
                if let matrix = spec.evaluate(at: sample, accumulate: animation.accumulate) {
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
    enum CalcMode: String {
        case linear
        case discrete
        case paced
        case spline

        init(_ raw: String?, default fallback: CalcMode = .linear) {
            guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                !normalized.isEmpty
            else {
                self = fallback
                return
            }
            self = Self(rawValue: normalized) ?? fallback
        }
    }

    /// Cubic Bezier easing segment for SMIL `calcMode="spline"` (`keySplines`).
    struct KeySpline {
        let x1: Double
        let y1: Double
        let x2: Double
        let y2: Double

        func evaluate(_ x: Double) -> Double {
            guard x.isFinite else { return 0 }
            if x <= 0 { return 0 }
            if x >= 1 { return 1 }
            if x1 == y1 && x2 == y2 { return x }

            let ax = 1.0 - 3.0 * x2 + 3.0 * x1
            let bx = 3.0 * x2 - 6.0 * x1
            let cx = 3.0 * x1
            let ay = 1.0 - 3.0 * y2 + 3.0 * y1
            let by = 3.0 * y2 - 6.0 * y1
            let cy = 3.0 * y1

            func sampleX(_ t: Double) -> Double { ((ax * t + bx) * t + cx) * t }
            func sampleDX(_ t: Double) -> Double { (3.0 * ax * t + 2.0 * bx) * t + cx }
            func sampleY(_ t: Double) -> Double { ((ay * t + by) * t + cy) * t }

            var t = x
            var lo = 0.0
            var hi = 1.0
            for _ in 0..<8 {
                let err = sampleX(t) - x
                if abs(err) < 1e-7 { return sampleY(t) }
                if err < 0 { lo = t } else { hi = t }
                let dx = sampleDX(t)
                guard abs(dx) > 1e-7 else { break }
                let next = t - err / dx
                if next > lo && next < hi {
                    t = next
                } else {
                    t = 0.5 * (lo + hi)
                }
            }
            for _ in 0..<24 {
                t = 0.5 * (lo + hi)
                let err = sampleX(t) - x
                if abs(err) < 1e-7 { break }
                if err < 0 { lo = t } else { hi = t }
            }
            let result = sampleY(t)
            return result.isFinite ? result : x
        }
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
        case motion(MotionSpec)
    }

    struct Timing {
        enum RestartMode: String {
            case always
            case whenNotActive = "whennotactive"
            case never

            init(_ raw: String?) {
                guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    !normalized.isEmpty
                else {
                    self = .always
                    return
                }
                self = Self(rawValue: normalized) ?? .always
            }
        }

        enum SyncbaseAnchor: Equatable {
            case begin
            case end
            case repeatIteration(Int)
        }

        enum TimeSpec: Equatable {
            case offset(Double)
            case syncbase(id: String, anchor: SyncbaseAnchor, offset: Double)
            case indefinite
        }

        struct Interval: Equatable {
            let begin: Double
            /// Final active end time (after `dur`, `repeat`, `end`, `min`, `max`, and any `restart="always"` cut).
            let end: Double
            /// Preliminary active duration before `min` extension (and capped by `end`, `max`, and restart).
            let contentDuration: Double
            /// True when the interval ended at its natural finite `repeatCount` boundary without truncation.
            let reachedNaturalRepeatCountEnd: Bool
        }

        let beginSpecs: [TimeSpec]
        let endSpecs: [TimeSpec]
        let hasEndAttribute: Bool
        let duration: Double
        let repeatCount: Double
        let hasRepeatCount: Bool
        let repeatDur: Double?
        let minDuration: Double
        let maxDuration: Double
        let restart: RestartMode
        let fill: FillMode
        var intervals: [Interval] = []

        init?(node: Node) {
            if let rawBegin = svgAnimAttr(node, "begin")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawBegin.isEmpty
            {
                beginSpecs = rawBegin.split(separator: ";").compactMap {
                    Timing.parseTimeSpec(String($0))
                }
            } else {
                beginSpecs = [.offset(0)]
            }

            if let rawDur = svgAnimAttr(node, "dur")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawDur.isEmpty
            {
                if rawDur.lowercased() == "indefinite" {
                    duration = .infinity
                } else if let dur = SVGAnimation.parseClockValue(rawDur), dur > 0, dur.isFinite {
                    duration = dur
                } else {
                    return nil
                }
            } else {
                // SMIL 3.0 §5.4.3 / SVG 1.1 §19.2.8: omitted `dur` defaults to `indefinite`.
                duration = .infinity
            }

            if let rawRepeat = svgAnimAttr(node, "repeatCount")?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !rawRepeat.isEmpty {
                hasRepeatCount = true
                if rawRepeat.lowercased() == "indefinite" {
                    repeatCount = .infinity
                } else if let count = Double(rawRepeat), count > 0, count.isFinite {
                    repeatCount = count
                } else {
                    return nil
                }
            } else {
                hasRepeatCount = false
                repeatCount = 1
            }

            if let rawRepeatDur = svgAnimAttr(node, "repeatDur")?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !rawRepeatDur.isEmpty {
                if rawRepeatDur.lowercased() == "indefinite" {
                    repeatDur = .infinity
                } else if let dur = SVGAnimation.parseClockValue(rawRepeatDur), dur > 0, dur.isFinite {
                    repeatDur = dur
                } else {
                    repeatDur = nil
                }
            } else {
                repeatDur = nil
            }

            if let rawEnd = svgAnimAttr(node, "end")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawEnd.isEmpty
            {
                hasEndAttribute = true
                endSpecs = rawEnd.split(separator: ";").compactMap {
                    Timing.parseTimeSpec(String($0))
                }
            } else {
                hasEndAttribute = false
                endSpecs = []
            }

            var parsedMin = 0.0
            if let rawMin = svgAnimAttr(node, "min")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawMin.isEmpty,
                rawMin.lowercased() != "media"
            {
                if let value = SVGAnimation.parseClockValue(rawMin), value >= 0, value.isFinite {
                    parsedMin = value
                }
            }

            var parsedMax = Double.infinity
            if let rawMax = svgAnimAttr(node, "max")?.trimmingCharacters(in: .whitespacesAndNewlines),
                !rawMax.isEmpty
            {
                let lower = rawMax.lowercased()
                if lower != "indefinite" && lower != "media",
                    let value = SVGAnimation.parseClockValue(rawMax), value > 0, value.isFinite
                {
                    parsedMax = value
                }
            }

            // SMIL 3.0 §5.4.3: if `max < min`, both `min` and `max` are ignored.
            if parsedMin > parsedMax {
                parsedMin = 0
                parsedMax = .infinity
            }
            minDuration = parsedMin
            maxDuration = parsedMax

            restart = RestartMode(svgAnimAttr(node, "restart"))

            let rawFill = svgAnimAttr(node, "fill")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            fill = rawFill == "freeze" ? .freeze : .remove
        }

        static func parseTimeSpec(_ raw: String) -> TimeSpec? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.lowercased() == "indefinite" {
                return .indefinite
            }
            if let clock = SVGAnimation.parseClockValue(trimmed), clock.isFinite {
                return .offset(clock)
            }
            // SMIL syncbase syntax: `<id>.begin[±<clock>]`, `<id>.end[±<clock>]`,
            // or `<id>.repeat(<int>)[±<clock>]` (SMIL 3.0 §5.4.1; count must be >= 1).
            var searchEnd = trimmed.endIndex
            while let dot = trimmed[..<searchEnd].lastIndex(of: ".") {
                let idPart = trimmed[..<dot]
                let afterDot = trimmed[trimmed.index(after: dot)...]
                if !idPart.isEmpty {
                    let anchor: SyncbaseAnchor?
                    let remainder: Substring
                    if afterDot.hasPrefix("begin") {
                        anchor = .begin
                        remainder = afterDot.dropFirst(5)
                    } else if afterDot.hasPrefix("end") {
                        anchor = .end
                        remainder = afterDot.dropFirst(3)
                    } else if afterDot.hasPrefix("repeat("),
                        let closeParen = afterDot.firstIndex(of: ")")
                    {
                        let countStart = afterDot.index(afterDot.startIndex, offsetBy: 7)
                        let countSlice = afterDot[countStart..<closeParen]
                        guard !countSlice.isEmpty,
                            countSlice.allSatisfy({ $0.isASCII && $0.isNumber }),
                            let count = Int(countSlice),
                            count >= 1
                        else { return nil }
                        anchor = .repeatIteration(count)
                        remainder = afterDot[afterDot.index(after: closeParen)...]
                    } else {
                        anchor = nil
                        remainder = afterDot
                    }
                    if let anchor {
                        let tail = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
                        if tail.isEmpty {
                            return .syncbase(id: String(idPart), anchor: anchor, offset: 0)
                        }
                        if let first = tail.first, first == "+" || first == "-" {
                            let sign = first == "-" ? -1.0 : 1.0
                            let clockText = tail.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let firstClock = clockText.first, firstClock != "+" && firstClock != "-",
                                let delta = SVGAnimation.parseClockValue(clockText),
                                delta.isFinite, delta >= 0
                            else { return nil }
                            return .syncbase(id: String(idPart), anchor: anchor, offset: sign * delta)
                        }
                    }
                }
                searchEnd = dot
            }
            return nil
        }

        private var repeatDuration: Double {
            if duration.isInfinite { return .infinity }
            let repeatCountDur = repeatCount.isInfinite ? Double.infinity : duration * repeatCount
            switch (hasRepeatCount, repeatDur) {
            case (true, let rd?):
                return min(repeatCountDur, rd)
            case (true, nil):
                return repeatCountDur
            case (false, let rd?):
                return rd
            case (false, nil):
                return duration
            }
        }

        /// Computes the resolved chronological active intervals from candidate begin/end instance times.
        /// `maxIntervals` bounds cyclic syncbase graphs so resolution always terminates.
        func computeIntervals(
            beginTimes rawBegins: [Double],
            endTimes rawEnds: [Double],
            endHasOpenTerm: Bool,
            horizon: Double,
            maxIntervals: Int
        ) -> [Interval] {
            let begins = Self.sortedUniqueFinite(rawBegins)
            guard !begins.isEmpty else { return [] }
            let ends = Self.sortedUniqueFinite(rawEnds)

            let repDur = repeatDuration
            let repeatCountDur =
                duration.isInfinite || repeatCount.isInfinite ? Double.infinity : duration * repeatCount
            let naturalMatchesRepeatCount =
                !duration.isInfinite && hasRepeatCount && repeatCount.isFinite
                && (repeatDur.map { repeatCountDur <= $0 } ?? true)

            func hasMatchingEnd(for start: Double) -> Bool {
                guard hasEndAttribute else { return true }
                return endHasOpenTerm || ends.isEmpty || ends.contains(where: { $0 >= start })
            }

            var result: [Interval] = []
            var cursor = 0

            while cursor < begins.count && result.count < maxIntervals {
                let begin = begins[cursor]
                if begin > horizon { break }

                // Match the earliest explicit `end >= begin` when `end` is authored.
                let explicitEnd: Double?
                if hasEndAttribute {
                    if let match = ends.first(where: { $0 >= begin }) {
                        explicitEnd = match
                    } else if endHasOpenTerm || ends.isEmpty {
                        explicitEnd = nil
                    } else {
                        // All explicit finite end times precede `begin`, so no interval starts here.
                        cursor += 1
                        continue
                    }
                } else {
                    explicitEnd = nil
                }

                // SMIL 3.0 §5.4.5: Preliminary Active Duration `PAD`, then clamp by `[min, max]`.
                let pad: Double
                let truncatedByEnd: Bool
                if let explicitEnd {
                    let endSpan = max(0, explicitEnd - begin)
                    if repDur.isInfinite || endSpan < repDur {
                        pad = endSpan
                        truncatedByEnd = true
                    } else {
                        pad = repDur
                        truncatedByEnd = false
                    }
                } else {
                    pad = repDur
                    truncatedByEnd = false
                }

                let clampedByMax = min(maxDuration, pad)
                let truncatedByMax = maxDuration < pad
                let activeDuration = max(minDuration, clampedByMax)
                let naturalEnd = activeDuration.isInfinite ? Double.infinity : begin + activeDuration
                var finalEnd = naturalEnd
                var contentDur = clampedByMax
                var reachedRepeatEnd =
                    naturalMatchesRepeatCount && !truncatedByEnd && !truncatedByMax

                // Advance to next candidate begin according to `restart`.
                var nextCursor = cursor + 1
                switch restart {
                case .never:
                    nextCursor = begins.count
                case .whenNotActive:
                    while nextCursor < begins.count && begins[nextCursor] < finalEnd {
                        nextCursor += 1
                    }
                case .always:
                    while nextCursor < begins.count && !hasMatchingEnd(for: begins[nextCursor]) {
                        nextCursor += 1
                    }
                    if nextCursor < begins.count {
                        let nextBegin = begins[nextCursor]
                        if nextBegin < finalEnd {
                            // Restart cuts the active interval short immediately at `nextBegin`.
                            let cutSpan = max(0, nextBegin - begin)
                            finalEnd = nextBegin
                            contentDur = min(contentDur, cutSpan)
                            reachedRepeatEnd = false
                        }
                    }
                }

                result.append(
                    Interval(
                        begin: begin,
                        end: finalEnd,
                        contentDuration: contentDur,
                        reachedNaturalRepeatCountEnd: reachedRepeatEnd
                    )
                )
                cursor = nextCursor
            }
            return result
        }

        private static func sortedUniqueFinite(_ values: [Double]) -> [Double] {
            let finite = values.filter(\.isFinite).sorted()
            var unique: [Double] = []
            unique.reserveCapacity(finite.count)
            for value in finite {
                if let last = unique.last, abs(value - last) <= 1e-12 {
                    continue
                }
                unique.append(value)
            }
            return unique
        }

        private static func clampedIteration(_ value: Double) -> Int {
            guard value.isFinite else { return Int.max / 2 }
            return Int(min(max(0, value), Double(Int.max / 2)))
        }

        private func frozenSample(for interval: Interval) -> Sample {
            if duration.isInfinite {
                return Sample(progress: 0, iteration: 0)
            }
            if interval.reachedNaturalRepeatCountEnd, hasRepeatCount, repeatCount.isFinite {
                if repeatCount == repeatCount.rounded(), repeatCount >= 1 {
                    return Sample(progress: 1, iteration: Self.clampedIteration(repeatCount - 1))
                }
                let whole = floor(repeatCount)
                let fraction = (repeatCount - whole).isFinite ? min(1, max(0, repeatCount - whole)) : 0
                return Sample(progress: fraction, iteration: Self.clampedIteration(whole))
            }
            let elapsed = interval.contentDuration
            guard elapsed.isFinite, elapsed >= 0 else {
                return Sample(progress: 0, iteration: 0)
            }
            let whole = floor(elapsed / duration)
            let local = elapsed.truncatingRemainder(dividingBy: duration)
            if local == 0, elapsed > 0 {
                return Sample(progress: 1, iteration: max(0, Self.clampedIteration(whole) - 1))
            }
            let ratio = local / duration
            let progress = ratio.isFinite ? min(1, max(0, ratio)) : 0
            return Sample(progress: progress, iteration: Self.clampedIteration(whole))
        }

        func sample(at time: Double) -> Sample? {
            guard time.isFinite, !intervals.isEmpty else { return nil }
            // Find the latest interval whose begin <= time.
            var matched: Interval?
            for interval in intervals {
                if interval.begin <= time {
                    matched = interval
                } else {
                    break
                }
            }
            guard let interval = matched else { return nil }

            if time >= interval.end {
                guard fill == .freeze else { return nil }
                return frozenSample(for: interval)
            }

            // Inside active interval `[interval.begin, interval.end)`.
            if duration.isInfinite {
                return Sample(progress: 0, iteration: 0)
            }
            let elapsed = time - interval.begin
            // SMIL 3.0 §5.4.5: if `min` extended the active duration past `contentDuration`,
            // freeze at the end of `contentDuration` for the remainder of the active interval.
            if elapsed >= interval.contentDuration {
                return frozenSample(for: interval)
            }
            let whole = floor(elapsed / duration)
            let local = elapsed.truncatingRemainder(dividingBy: duration)
            let ratio = local / duration
            let progress = ratio.isFinite ? min(1, max(0, ratio)) : 0
            return Sample(progress: progress, iteration: Self.clampedIteration(whole))
        }
    }

    enum ValueKind: Equatable {
        case general
        case color
        case lengthList(clampNonNegative: Bool)
        case pathData
        case pointList
        case viewBox

        init(attributeName: String) {
            switch attributeName {
            case "d":
                self = .pathData
            case "points":
                self = .pointList
            case "viewBox":
                self = .viewBox
            case "stroke-dasharray":
                self = .lengthList(clampNonNegative: true)
            case "fill", "stroke", "color", "stop-color", "flood-color", "lighting-color":
                self = .color
            default:
                self = .general
            }
        }

        var clampNonNegative: Bool {
            if case .lengthList(let clamp) = self { return clamp }
            return false
        }
    }

    struct ValueSpec {
        let valueKind: ValueKind
        let values: [String]
        let keyTimes: [Double]?
        let keySplines: [KeySpline]?
        let calcMode: CalcMode
        let isByOnly: Bool
        let isFromBy: Bool
        let hasFrom: Bool
        let hasTo: Bool
        let byValue: String?

        init?(node: Node, attributeName: String, forcedKind: ValueKind? = nil) {
            let valueKind = forcedKind ?? ValueKind(attributeName: attributeName)
            self.valueKind = valueKind
            let requestedMode = CalcMode(svgAnimAttr(node, "calcMode"))
            let rawKeyTimes = svgAnimAttr(node, "keyTimes")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawKeySplines = svgAnimAttr(node, "keySplines")

            if let rawValues = svgAnimAttr(node, "values") {
                let parsed = rawValues.split(separator: ";", omittingEmptySubsequences: false).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                guard !parsed.isEmpty else { return nil }
                values = parsed
                let parsedTimes = SVGAnimation.parseKeyTimes(rawKeyTimes, count: parsed.count)
                let parsedSplines =
                    requestedMode == .spline
                    ? SVGAnimation.parseKeySplines(rawKeySplines, count: parsed.count)
                    : nil
                let hasInvalidTimes = !(rawKeyTimes?.isEmpty ?? true) && parsedTimes == nil
                if requestedMode == .paced {
                    calcMode = .paced
                    keySplines = nil
                    keyTimes = nil
                } else if requestedMode == .spline, parsedSplines != nil, !hasInvalidTimes {
                    calcMode = .spline
                    keySplines = parsedSplines
                    keyTimes = parsedTimes
                } else {
                    calcMode = requestedMode == .discrete ? .discrete : .linear
                    keySplines = nil
                    keyTimes = parsedTimes
                }
                isByOnly = false
                isFromBy = false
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
                isFromBy = false
            } else if let f = validFrom, let b = validBy {
                guard SVGAnimation.addValues(f, b, kind: valueKind, currentColor: Color(0, 0, 0, 1)) != nil
                else {
                    return nil
                }
                values = [f]
                isByOnly = false
                isFromBy = true
            } else if let t = validTo {
                values = [t]
                isByOnly = false
                isFromBy = false
            } else if let b = validBy {
                values = [b]
                isByOnly = true
                isFromBy = false
            } else {
                return nil
            }

            let frameCount = isFromBy ? 2 : values.count
            if requestedMode == .paced {
                calcMode = .paced
                keySplines = nil
            } else if requestedMode == .spline,
                let parsedSplines = SVGAnimation.parseKeySplines(rawKeySplines, count: frameCount)
            {
                calcMode = .spline
                keySplines = parsedSplines
            } else {
                calcMode = requestedMode == .discrete ? .discrete : .linear
                keySplines = nil
            }
        }

        func evaluate(
            at sample: Sample,
            base: String?,
            attributeName: String,
            additive: Bool,
            accumulate: Bool,
            currentColor: Color
        ) -> String? {
            let clampNonNegative = valueKind.clampNonNegative
            if isByOnly {
                guard let byValue else { return nil }
                let factor = (accumulate ? Double(sample.iteration) : 0) + sample.progress
                if valueKind == .general || valueKind == .lengthList(clampNonNegative: true),
                    let baseVal = SVGAnimation.parseLength(base ?? "0"),
                    let delta = SVGAnimation.parseLength(byValue),
                    baseVal.unit.isEmpty || delta.unit.isEmpty || baseVal.unit == delta.unit
                {
                    let unit = delta.unit.isEmpty ? baseVal.unit : delta.unit
                    let total = baseVal.number + delta.number * factor
                    return SVGAnimation.formatLength(
                        clampNonNegative ? max(0, total) : total,
                        unit: unit
                    )
                }
                let effectiveBase =
                    base ?? (valueKind == .color ? "rgb(0, 0, 0)" : nil)
                if let effectiveBase,
                    let added = SVGAnimation.addValues(
                        effectiveBase,
                        byValue,
                        scaleB: factor,
                        kind: valueKind,
                        currentColor: currentColor
                    )
                {
                    return added
                }
                return sample.progress >= 1 ? byValue : base
            }

            let resolvedValues: [String]
            if isFromBy {
                guard let f = values.first, let b = byValue,
                    let resolvedTo = SVGAnimation.addValues(
                        f,
                        b,
                        kind: valueKind,
                        currentColor: currentColor
                    )
                else { return nil }
                resolvedValues = [f, resolvedTo]
            } else if values.count == 1, hasTo, !hasFrom, let base, !base.isEmpty {
                resolvedValues = [base, values[0]]
            } else if values.count == 1, hasTo, !hasFrom, valueKind == .color, attributeName == "fill" {
                resolvedValues = ["rgb(0, 0, 0)", values[0]]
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
                let effectiveKeyTimes: [Double]?
                if calcMode == .paced {
                    // SMIL ignores authored keyTimes for paced mode and spaces segments by distance.
                    effectiveKeyTimes = SVGAnimation.pacedKeyTimes(count: resolvedValues.count) { i in
                        SVGAnimation.valueDistance(
                            from: resolvedValues[i],
                            to: resolvedValues[i + 1],
                            kind: valueKind,
                            currentColor: currentColor
                        )
                    }
                } else {
                    effectiveKeyTimes = keyTimes
                }
                let (index, localT) = SVGAnimation.segment(
                    progress: sample.progress,
                    count: resolvedValues.count,
                    keyTimes: effectiveKeyTimes,
                    keySplines: calcMode == .spline ? keySplines : nil
                )
                rawValue =
                    SVGAnimation.interpolateValue(
                        from: resolvedValues[index],
                        to: resolvedValues[index + 1],
                        t: localT,
                        kind: valueKind,
                        currentColor: currentColor
                    ) ?? resolvedValues[index]
            }

            var output = rawValue
            if accumulate, sample.iteration > 0, let endVal = resolvedValues.last,
                let accumulated = SVGAnimation.addValues(
                    output,
                    endVal,
                    scaleB: Double(sample.iteration),
                    kind: valueKind,
                    currentColor: currentColor
                )
            {
                output = accumulated
            }
            if additive {
                let effectiveBase =
                    base ?? (valueKind == .color ? "rgb(0, 0, 0)" : nil)
                if let effectiveBase,
                    let summed = SVGAnimation.addValues(
                        effectiveBase,
                        output,
                        kind: valueKind,
                        currentColor: currentColor
                    )
                {
                    output = summed
                }
            }
            return output
        }
    }

    struct TransformSpec {
        let frames: [[Double]]
        let keyTimes: [Double]?
        let keySplines: [KeySpline]?
        let calcMode: CalcMode
        let isByOnly: Bool

        init?(node: Node, type: TransformType) {
            let requestedMode = CalcMode(svgAnimAttr(node, "calcMode"))
            let rawKeyTimes = svgAnimAttr(node, "keyTimes")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawKeySplines = svgAnimAttr(node, "keySplines")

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
                let parsedTimes = SVGAnimation.parseKeyTimes(rawKeyTimes, count: parsed.count)
                let parsedSplines =
                    requestedMode == .spline
                    ? SVGAnimation.parseKeySplines(rawKeySplines, count: parsed.count)
                    : nil
                let hasInvalidTimes = !(rawKeyTimes?.isEmpty ?? true) && parsedTimes == nil
                if requestedMode == .paced {
                    calcMode = .paced
                    keySplines = nil
                    keyTimes = nil
                } else if requestedMode == .spline, parsedSplines != nil, !hasInvalidTimes {
                    calcMode = .spline
                    keySplines = parsedSplines
                    keyTimes = parsedTimes
                } else {
                    calcMode = requestedMode == .discrete ? .discrete : .linear
                    keySplines = nil
                    keyTimes = parsedTimes
                }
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
                frames = [paired.0, Self.addParams(paired.0, paired.1, type: type)]
                isByOnly = false
            } else if let t = to {
                let identity = Self.identityParams(matching: t, type: type)
                frames = [identity, t]
                isByOnly = false
            } else if let b = by {
                let identity = Self.identityParams(matching: b, type: type)
                let paired = Self.normalizedPair(identity, b, type: type)
                frames = [paired.0, Self.addParams(paired.0, paired.1, type: type)]
                isByOnly = true
            } else {
                return nil
            }

            if requestedMode == .paced {
                calcMode = .paced
                keySplines = nil
            } else if requestedMode == .spline,
                let parsedSplines = SVGAnimation.parseKeySplines(rawKeySplines, count: frames.count)
            {
                calcMode = .spline
                keySplines = parsedSplines
            } else {
                calcMode = requestedMode == .discrete ? .discrete : .linear
                keySplines = nil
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

        private static func addParams(
            _ base: [Double],
            _ delta: [Double],
            type: TransformType
        ) -> [Double] {
            let (a, b) = normalizedPair(base, delta, type: type)
            switch type {
            case .rotate:
                // Preserve pivot coordinates (cx, cy) instead of summing them.
                if a.count >= 3 {
                    return [a[0] + b[0], a[1], a[2]]
                }
                return [a[0] + b[0]]
            case .translate, .scale, .skewX, .skewY:
                return zip(a, b).map(+)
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
                let effectiveKeyTimes: [Double]?
                if calcMode == .paced {
                    effectiveKeyTimes = SVGAnimation.pacedKeyTimes(count: frames.count) { i in
                        let (a, b) = Self.normalizedPair(frames[i], frames[i + 1], type: type)
                        let distance: Double
                        switch type {
                        case .translate, .scale:
                            distance = hypot(b[0] - a[0], b[1] - a[1])
                        case .rotate, .skewX, .skewY:
                            distance = abs(b[0] - a[0])
                        }
                        return distance.isFinite ? distance : nil
                    }
                } else {
                    effectiveKeyTimes = keyTimes
                }
                let (index, localT) = SVGAnimation.segment(
                    progress: sample.progress,
                    count: frames.count,
                    keyTimes: effectiveKeyTimes,
                    keySplines: calcMode == .spline ? keySplines : nil
                )
                let (a, b) = Self.normalizedPair(frames[index], frames[index + 1], type: type)
                params = zip(a, b).map { $0 + ($1 - $0) * localT }
            }
            if accumulate, sample.iteration > 0, let endFrame = frames.last {
                let (cur, end) = Self.normalizedPair(params, endFrame, type: type)
                let count = Double(sample.iteration)
                switch type {
                case .rotate:
                    // Preserve pivot coordinates (cx, cy); accumulate only the rotation angle.
                    if cur.count >= 3 {
                        params = [cur[0] + end[0] * count, cur[1], cur[2]]
                    } else {
                        params = [cur[0] + end[0] * count]
                    }
                case .scale where isByOnly:
                    // `by` scale animates [1, 1 + by], so each accumulated iteration adds `by` (= end - 1).
                    params = zip(cur, end).map { $0 + ($1 - 1) * count }
                case .translate, .scale, .skewX, .skewY:
                    params = zip(cur, end).map { $0 + $1 * count }
                }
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

    struct MotionSpec {
        enum Rotate {
            case auto
            case autoReverse
            case fixed(Double)
        }

        let measure: SVGPathMeasure
        let keyPoints: [Double]?
        let keyTimes: [Double]?
        let keySplines: [KeySpline]?
        let calcMode: CalcMode
        let rotate: Rotate
        let isByOnly: Bool

        init?(node: Node, fragment: SVGBounds) {
            // Path source precedence per SVG 2 / SMIL: <mpath> > path > values > from/to/by.
            var builtPath: CGPath?
            var valueFractions: [Double]?
            var byOnly = false

            if let mpath = node.children.first(where: { $0.isElement && $0.tag.lowercased() == "mpath" }) {
                let href = (mpath.svgReference ?? svgAnimAttr(mpath, "xlink:href"))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let href, !href.isEmpty,
                    let target = fragment.element(href),
                    target.tag.lowercased() == "path",
                    let d = target["d"],
                    let parsed = svgPathData(d)
                else { return nil }
                builtPath = parsed
            } else if let rawPath = svgAnimAttr(node, "path")?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !rawPath.isEmpty {
                guard let parsed = svgPathData(rawPath) else { return nil }
                builtPath = parsed
            } else {
                func parsePoint(_ raw: String) -> CGPoint? {
                    let nums = SVGNumbers(raw).values
                    guard !nums.isEmpty, nums.allSatisfy(\.isFinite) else { return nil }
                    return CGPoint(x: nums[0], y: nums.count > 1 ? nums[1] : 0)
                }

                let points: [CGPoint]
                if let rawValues = svgAnimAttr(node, "values") {
                    let tokens = rawValues.split(separator: ";", omittingEmptySubsequences: false).map {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    }.filter { !$0.isEmpty }
                    let parsed = tokens.compactMap(parsePoint)
                    guard parsed.count >= 2, parsed.count == tokens.count else { return nil }
                    points = parsed
                } else {
                    let from = svgAnimAttr(node, "from").flatMap(parsePoint)
                    let to = svgAnimAttr(node, "to").flatMap(parsePoint)
                    let by = svgAnimAttr(node, "by").flatMap(parsePoint)
                    if let f = from, let t = to {
                        points = [f, t]
                    } else if let f = from, let b = by {
                        points = [f, CGPoint(x: f.x + b.x, y: f.y + b.y)]
                    } else if let t = to {
                        points = [.zero, t]
                    } else if let b = by {
                        points = [.zero, b]
                        byOnly = true
                    } else {
                        return nil
                    }
                }
                guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
                let mutable = CGMutablePath()
                mutable.move(to: points[0])
                var cumulative: [Double] = [0]
                var total = 0.0
                for index in 1..<points.count {
                    let prev = points[index - 1]
                    let next = points[index]
                    mutable.addLine(to: next)
                    total += hypot(next.x - prev.x, next.y - prev.y)
                    cumulative.append(total)
                }
                guard total > 0, total.isFinite else { return nil }
                valueFractions = cumulative.map { $0 / total }
                builtPath = mutable
            }

            guard let builtPath else { return nil }
            let measured = SVGPathMeasure(builtPath)
            guard measured.length > 0, measured.length.isFinite else { return nil }
            self.measure = measured
            self.isByOnly = byOnly

            let rawCalcMode = svgAnimAttr(node, "calcMode")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let rawKeyPoints = svgAnimAttr(node, "keyPoints")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawKeyTimes = svgAnimAttr(node, "keyTimes")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawKeySplines = svgAnimAttr(node, "keySplines")

            let parsedKeyPoints: [Double]?
            if let rawKeyPoints, !rawKeyPoints.isEmpty {
                let tokens = rawKeyPoints.split(separator: ";").map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                let nums = tokens.compactMap(Double.init)
                guard nums.count >= 2, nums.count == tokens.count,
                    nums.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 })
                else { return nil }
                parsedKeyPoints = nums
            } else {
                parsedKeyPoints = nil
            }

            let requestedMode = CalcMode(
                rawCalcMode,
                default: (parsedKeyPoints != nil || rawKeyTimes != nil) ? .linear : .paced
            )
            let effectivePoints =
                parsedKeyPoints ?? valueFractions ?? (requestedMode == .spline ? [0, 1] : nil)
            let parsedKeyTimes: [Double]?
            if let rawKeyTimes, !rawKeyTimes.isEmpty {
                if let effectivePoints {
                    guard let times = SVGAnimation.parseKeyTimes(rawKeyTimes, count: effectivePoints.count)
                    else { return nil }
                    parsedKeyTimes = times
                } else {
                    parsedKeyTimes = nil
                }
            } else {
                parsedKeyTimes = nil
            }

            if requestedMode == .spline, let effectivePoints,
                let splines = SVGAnimation.parseKeySplines(rawKeySplines, count: effectivePoints.count)
            {
                calcMode = .spline
                keySplines = splines
            } else if requestedMode == .spline {
                calcMode = .linear
                keySplines = nil
            } else {
                calcMode = requestedMode
                keySplines = nil
            }

            self.keyPoints = effectivePoints
            self.keyTimes = parsedKeyTimes

            let rawRotate = svgAnimAttr(node, "rotate")?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            switch rawRotate {
            case "auto":
                rotate = .auto
            case "auto-reverse":
                rotate = .autoReverse
            case let value? where !value.isEmpty:
                let numeric = value.hasSuffix("deg") ? value.dropLast(3) : value[...]
                if let degrees = Double(numeric.trimmingCharacters(in: .whitespacesAndNewlines)),
                    degrees.isFinite
                {
                    rotate = .fixed(degrees * .pi / 180)
                } else {
                    rotate = .fixed(0)
                }
            default:
                rotate = .fixed(0)
            }
        }

        func evaluate(at sample: Sample, accumulate: Bool) -> CGAffineTransform? {
            let fraction: Double
            if calcMode == .paced || keyPoints == nil {
                if calcMode == .discrete {
                    fraction = sample.progress >= 1 ? 1 : 0
                } else {
                    fraction = sample.progress
                }
            } else if let points = keyPoints, points.count >= 2 {
                if calcMode == .discrete {
                    let index = SVGAnimation.discreteIndex(
                        progress: sample.progress,
                        count: points.count,
                        keyTimes: keyTimes
                    )
                    fraction = points[index]
                } else {
                    let (index, localT) = SVGAnimation.segment(
                        progress: sample.progress,
                        count: points.count,
                        keyTimes: keyTimes,
                        keySplines: calcMode == .spline ? keySplines : nil
                    )
                    fraction = points[index] + (points[index + 1] - points[index]) * localT
                }
            } else {
                fraction = sample.progress
            }

            let clamped = min(max(fraction, 0), 1)
            guard clamped.isFinite, let sampled = measure.point(at: clamped * measure.length),
                sampled.point.x.isFinite, sampled.point.y.isFinite, sampled.angle.isFinite
            else { return nil }

            var tx = sampled.point.x
            var ty = sampled.point.y
            if accumulate, sample.iteration > 0, let endSample = measure.point(at: measure.length),
                endSample.point.x.isFinite, endSample.point.y.isFinite
            {
                tx += endSample.point.x * Double(sample.iteration)
                ty += endSample.point.y * Double(sample.iteration)
            }

            let angle: Double =
                switch rotate {
                case .auto: sampled.angle
                case .autoReverse: sampled.angle + .pi
                case .fixed(let radians): radians
                }
            guard tx.isFinite, ty.isFinite, angle.isFinite else { return nil }
            if angle == 0 {
                return CGAffineTransform(translationX: tx, y: ty)
            }
            return CGAffineTransform(rotationAngle: angle)
                .concatenating(CGAffineTransform(translationX: tx, y: ty))
        }
    }

    let attributeName: String
    var timing: Timing
    let additive: Bool
    let accumulate: Bool
    let kind: Kind

    init?(node: Node, tag: String, fragment: SVGBounds) {
        guard let timing = Timing(node: node) else { return nil }
        self.timing = timing
        let rawAttr = svgAnimAttr(node, "attributeName")?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let canonicalAttr = rawAttr == "viewbox" ? "viewBox" : rawAttr
        let rawAdditive = svgAnimAttr(node, "additive")?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let rawAccumulate = svgAnimAttr(node, "accumulate")?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        accumulate = rawAccumulate == "sum"

        switch tag {
        case "set":
            guard let attr = canonicalAttr, !attr.isEmpty,
                let to = svgAnimAttr(node, "to")
            else { return nil }
            attributeName = attr
            additive = false
            kind = .set(to.trimmingCharacters(in: .whitespacesAndNewlines))
        case "animate", "animatecolor":
            guard let attr = canonicalAttr, !attr.isEmpty,
                let spec = ValueSpec(
                    node: node,
                    attributeName: attr,
                    forcedKind: tag == "animatecolor" ? .color : nil
                )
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
        case "animatemotion":
            guard let spec = MotionSpec(node: node, fragment: fragment) else { return nil }
            attributeName = "transform"
            additive = rawAdditive == "sum" || (rawAdditive != "replace" && spec.isByOnly)
            kind = .motion(spec)
        default:
            return nil
        }
    }

    func sample(at time: Double) -> Sample? {
        timing.sample(at: time)
    }

    /// Resolves multi-interval `begin`/`end` lists and cross-element syncbase dependencies
    /// (`id.begin[±offset]`, `id.end[±offset]`) via a bounded fixed-point pass so cyclic
    /// references terminate safely while acyclic chains and ping-pong cycles resolve up to `time`.
    static func resolveTimings(
        _ entries: inout [(node: Node, target: Node, animation: SVGAnimation)],
        upTo time: Double
    ) {
        guard !entries.isEmpty else { return }

        var indexByID: [String: Int] = [:]
        var negativeSlack = 0.0
        for (idx, entry) in entries.enumerated() {
            if let id = (entry.node["id"] ?? entry.node["xml:id"])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !id.isEmpty,
                indexByID[id] == nil
            {
                indexByID[id] = idx
            }
            for spec in entry.animation.timing.beginSpecs + entry.animation.timing.endSpecs {
                if case .syncbase(_, _, let offset) = spec, offset < 0, offset.isFinite {
                    let next = negativeSlack + abs(offset)
                    if next.isFinite { negativeSlack = next }
                }
            }
        }

        // Horizon extends past `time` by cumulative negative syncbase offsets so a future anchor
        // with a negative offset (`future.end - 5s`) still activates before `time`.
        let baseHorizon = max(time, 0)
        let horizon = (baseHorizon + negativeSlack).isFinite ? baseHorizon + negativeSlack : baseHorizon

        // Cycle-termination bounds: prevent non-converging or negative-offset syncbase cycles
        // from generating unbounded intervals or spinning indefinitely.
        let maxIntervalsPerAnimation = 256
        let maxPasses = min(max(entries.count * 2 + 16, 64), 512)

        func resolveSpecs(
            _ specs: [Timing.TimeSpec],
            from current: [(node: Node, target: Node, animation: SVGAnimation)]
        ) -> (times: [Double], hasOpenTerm: Bool) {
            var times: [Double] = []
            var hasOpenTerm = false
            for spec in specs {
                switch spec {
                case .offset(let value):
                    if value.isFinite { times.append(value) }
                case .indefinite:
                    hasOpenTerm = true
                case .syncbase(let id, let anchor, let offset):
                    guard let targetIndex = indexByID[id] else {
                        hasOpenTerm = true
                        continue
                    }
                    let targetTiming = current[targetIndex].animation.timing
                    let targetIntervals = targetTiming.intervals
                    if targetIntervals.isEmpty {
                        hasOpenTerm = true
                        continue
                    }
                    switch anchor {
                    case .begin, .end:
                        for interval in targetIntervals {
                            let base = anchor == .begin ? interval.begin : interval.end
                            if base.isFinite {
                                let resolved = base + offset
                                if resolved.isFinite {
                                    times.append(resolved)
                                }
                            } else {
                                hasOpenTerm = true
                            }
                        }
                    case .repeatIteration(let repeatIndex):
                        let dur = targetTiming.duration
                        guard repeatIndex >= 1, dur.isFinite, dur > 0 else {
                            hasOpenTerm = true
                            continue
                        }
                        let repeatOffset = Double(repeatIndex) * dur
                        guard repeatOffset.isFinite else {
                            hasOpenTerm = true
                            continue
                        }
                        var emittedAny = false
                        for interval in targetIntervals {
                            guard interval.begin.isFinite else { continue }
                            if interval.contentDuration.isInfinite
                                || repeatOffset < interval.contentDuration - 1e-12
                            {
                                let resolved = interval.begin + repeatOffset + offset
                                if resolved.isFinite {
                                    times.append(resolved)
                                    emittedAny = true
                                }
                            }
                        }
                        if !emittedAny {
                            hasOpenTerm = true
                        }
                    }
                }
            }
            return (times, hasOpenTerm)
        }

        for _ in 0..<maxPasses {
            var changed = false
            for i in entries.indices {
                let timing = entries[i].animation.timing
                let resolvedBegins = resolveSpecs(timing.beginSpecs, from: entries).times
                let resolvedEnds = resolveSpecs(timing.endSpecs, from: entries)
                let updated = timing.computeIntervals(
                    beginTimes: resolvedBegins,
                    endTimes: resolvedEnds.times,
                    endHasOpenTerm: resolvedEnds.hasOpenTerm,
                    horizon: horizon,
                    maxIntervals: maxIntervalsPerAnimation
                )
                if updated != timing.intervals {
                    entries[i].animation.timing.intervals = updated
                    changed = true
                }
            }
            if !changed { break }
        }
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

    static func parseKeySplines(_ raw: String?, count: Int) -> [KeySpline]? {
        guard let raw, !raw.isEmpty, count >= 2 else { return nil }
        let segments = raw.split(separator: ";").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard segments.count == count - 1 else { return nil }
        var splines: [KeySpline] = []
        splines.reserveCapacity(segments.count)
        for segment in segments {
            let nums = SVGNumbers(segment).values
            guard nums.count == 4, nums.allSatisfy(\.isFinite),
                nums[0] >= 0, nums[0] <= 1,
                nums[2] >= 0, nums[2] <= 1
            else { return nil }
            splines.append(KeySpline(x1: nums[0], y1: nums[1], x2: nums[2], y2: nums[3]))
        }
        return splines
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

    /// Computes cumulative normalized keyTimes weighted by segment distance for SMIL `calcMode="paced"`.
    /// Returns `nil` when distances cannot be measured or sum to zero so callers fall back to evenly spaced linear.
    static func pacedKeyTimes(count: Int, segmentDistance: (Int) -> Double?) -> [Double]? {
        guard count >= 2 else { return nil }
        var cumulative: [Double] = [0]
        cumulative.reserveCapacity(count)
        var total: Double = 0
        for i in 0..<(count - 1) {
            guard let distance = segmentDistance(i), distance.isFinite, distance >= 0 else { return nil }
            total += distance
            guard total.isFinite else { return nil }
            cumulative.append(total)
        }
        guard total > 0 else { return nil }
        return cumulative.map { $0 / total }
    }

    static func valueDistance(
        from: String,
        to: String,
        kind: ValueKind = .general,
        currentColor: Color
    ) -> Double? {
        switch kind {
        case .pathData:
            guard let left = AnimatedPath.parse(from), let right = AnimatedPath.parse(to) else {
                return nil
            }
            return AnimatedPath.distance(from: left, to: right)
        case .pointList:
            guard let left = parsePointList(from), let right = parsePointList(to),
                left.count == right.count
            else { return nil }
            return euclideanDistance(left, right)
        case .viewBox:
            guard let left = parseViewBoxNumbers(from), let right = parseViewBoxNumbers(to) else {
                return nil
            }
            return euclideanDistance(left, right)
        case .color:
            guard let c0 = parseColor(from, currentColor: currentColor),
                let c1 = parseColor(to, currentColor: currentColor)
            else { return nil }
            let dr = Double(c1.x - c0.x)
            let dg = Double(c1.y - c0.y)
            let db = Double(c1.z - c0.z)
            let da = Double(c1.w - c0.w)
            let distance = (dr * dr + dg * dg + db * db + da * da).squareRoot()
            return distance.isFinite ? distance : nil
        case .lengthList, .general:
            break
        }
        if let left = parseLength(from), let right = parseLength(to),
            left.unit.isEmpty || right.unit.isEmpty || left.unit == right.unit
        {
            let distance = abs(right.number - left.number)
            return distance.isFinite ? distance : nil
        }
        if let c0 = parseColor(from, currentColor: currentColor),
            let c1 = parseColor(to, currentColor: currentColor)
        {
            let dr = Double(c1.x - c0.x)
            let dg = Double(c1.y - c0.y)
            let db = Double(c1.z - c0.z)
            let da = Double(c1.w - c0.w)
            let distance = (dr * dr + dg * dg + db * db + da * da).squareRoot()
            return distance.isFinite ? distance : nil
        }
        if let leftList = parseLengthList(from), let rightList = parseLengthList(to),
            let pairs = alignedLengthLists(leftList, rightList)
        {
            var sumSq = 0.0
            for (l, r, _) in pairs {
                let d = r.number - l.number
                sumSq += d * d
                guard sumSq.isFinite else { return nil }
            }
            let distance = sumSq.squareRoot()
            return distance.isFinite ? distance : nil
        }
        return nil
    }

    private static func euclideanDistance(_ a: [Double], _ b: [Double]) -> Double? {
        guard a.count == b.count else { return nil }
        var sumSq = 0.0
        for i in 0..<a.count {
            let d = b[i] - a[i]
            sumSq += d * d
            guard sumSq.isFinite else { return nil }
        }
        let distance = sumSq.squareRoot()
        return distance.isFinite ? distance : nil
    }

    static func parsePointList(_ raw: String) -> [Double]? {
        let values = SVGNumbers(raw).values
        guard values.count >= 2, values.count.isMultiple(of: 2), values.allSatisfy(\.isFinite) else {
            return nil
        }
        return values
    }

    static func formatPointList(_ values: [Double]) -> String {
        var pairs: [String] = []
        pairs.reserveCapacity(values.count / 2)
        for index in stride(from: 0, to: values.count - 1, by: 2) {
            pairs.append(
                "\(formatLength(values[index], unit: "")),\(formatLength(values[index + 1], unit: ""))"
            )
        }
        return pairs.joined(separator: " ")
    }

    static func parseViewBoxNumbers(_ raw: String) -> [Double]? {
        let values = SVGNumbers(raw).values
        guard values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
        return values
    }

    static func formatViewBoxNumbers(_ values: [Double]) -> String {
        values.map { formatLength($0, unit: "") }.joined(separator: " ")
    }

    /// Structured SVG path representation for SMIL `<animate attributeName="d">`.
    struct AnimatedPath {
        enum Command: Character, Equatable {
            case moveAbs = "M"
            case moveRel = "m"
            case lineAbs = "L"
            case lineRel = "l"
            case horizAbs = "H"
            case horizRel = "h"
            case vertAbs = "V"
            case vertRel = "v"
            case cubicAbs = "C"
            case cubicRel = "c"
            case smoothCubicAbs = "S"
            case smoothCubicRel = "s"
            case quadAbs = "Q"
            case quadRel = "q"
            case smoothQuadAbs = "T"
            case smoothQuadRel = "t"
            case arcAbs = "A"
            case arcRel = "a"
            case closeAbs = "Z"
            case closeRel = "z"

            var isRelative: Bool { rawValue.isLowercase }

            var canonicalType: Character {
                Character(String(rawValue).uppercased())
            }

            var absoluteCommand: Command {
                switch self {
                case .moveRel: .moveAbs
                case .lineRel: .lineAbs
                case .horizRel: .horizAbs
                case .vertRel: .vertAbs
                case .cubicRel: .cubicAbs
                case .smoothCubicRel: .smoothCubicAbs
                case .quadRel: .quadAbs
                case .smoothQuadRel: .smoothQuadAbs
                case .arcRel: .arcAbs
                case .closeRel: .closeAbs
                default: self
                }
            }
        }

        struct Segment: Equatable {
            let command: Command
            /// Numeric parameters (for arcs: `[rx, ry, rotation, largeFlag, sweepFlag, x, y]`).
            let values: [Double]
        }

        let segments: [Segment]

        static func parse(_ raw: String) -> AnimatedPath? {
            let source = cssPathData(raw) ?? raw
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("none") != .orderedSame else {
                return nil
            }

            var scanner = PathScanner(trimmed)
            var segments: [Segment] = []
            var activeCommand: Command?

            while scanner.more() {
                if let letter = scanner.command() {
                    guard let parsed = Command(rawValue: letter) else { return nil }
                    activeCommand = parsed
                }
                guard let command = activeCommand else { return nil }
                if segments.isEmpty && command != .moveAbs && command != .moveRel {
                    return nil
                }

                switch command {
                case .moveAbs, .moveRel:
                    guard let x = scanner.number(), let y = scanner.number() else { return nil }
                    segments.append(Segment(command: command, values: [x, y]))
                    // SVG 2 §9.3.2: subsequent coordinate pairs after M/m are implicit L/l.
                    activeCommand = command == .moveRel ? .lineRel : .lineAbs
                case .lineAbs, .lineRel, .smoothQuadAbs, .smoothQuadRel:
                    guard let x = scanner.number(), let y = scanner.number() else { return nil }
                    segments.append(Segment(command: command, values: [x, y]))
                case .horizAbs, .horizRel, .vertAbs, .vertRel:
                    guard let coord = scanner.number() else { return nil }
                    segments.append(Segment(command: command, values: [coord]))
                case .cubicAbs, .cubicRel:
                    guard let x1 = scanner.number(), let y1 = scanner.number(),
                        let x2 = scanner.number(), let y2 = scanner.number(),
                        let x = scanner.number(), let y = scanner.number()
                    else { return nil }
                    segments.append(Segment(command: command, values: [x1, y1, x2, y2, x, y]))
                case .smoothCubicAbs, .smoothCubicRel, .quadAbs, .quadRel:
                    guard let x1 = scanner.number(), let y1 = scanner.number(),
                        let x = scanner.number(), let y = scanner.number()
                    else { return nil }
                    segments.append(Segment(command: command, values: [x1, y1, x, y]))
                case .arcAbs, .arcRel:
                    guard let rx = scanner.number(), let ry = scanner.number(),
                        let rotation = scanner.number(),
                        let large = scanner.flag(), let sweep = scanner.flag(),
                        let x = scanner.number(), let y = scanner.number()
                    else { return nil }
                    segments.append(
                        Segment(
                            command: command,
                            values: [rx, ry, rotation, large ? 1 : 0, sweep ? 1 : 0, x, y]
                        )
                    )
                case .closeAbs, .closeRel:
                    segments.append(Segment(command: command, values: []))
                    activeCommand = nil
                }
            }

            guard !segments.isEmpty, !scanner.invalid else { return nil }
            return AnimatedPath(segments: segments)
        }

        /// Converts every relative segment into its absolute equivalent so paths differing only
        /// in relative vs absolute command casing can be interpolated and measured smoothly.
        func normalizedAbsolute() -> AnimatedPath {
            var current = CGPoint.zero
            var subpathStart = CGPoint.zero
            var out: [Segment] = []
            out.reserveCapacity(segments.count)

            for segment in segments {
                let cmd = segment.command
                let v = segment.values
                if !cmd.isRelative {
                    switch cmd {
                    case .moveAbs:
                        current = CGPoint(x: v[0], y: v[1])
                        subpathStart = current
                    case .lineAbs, .smoothQuadAbs:
                        current = CGPoint(x: v[0], y: v[1])
                    case .horizAbs:
                        current.x = v[0]
                    case .vertAbs:
                        current.y = v[0]
                    case .cubicAbs:
                        current = CGPoint(x: v[4], y: v[5])
                    case .smoothCubicAbs, .quadAbs:
                        current = CGPoint(x: v[2], y: v[3])
                    case .arcAbs:
                        current = CGPoint(x: v[5], y: v[6])
                    case .closeAbs:
                        current = subpathStart
                    default:
                        break
                    }
                    out.append(segment)
                    continue
                }

                let absCmd = cmd.absoluteCommand
                switch cmd {
                case .moveRel:
                    let next = CGPoint(x: current.x + v[0], y: current.y + v[1])
                    out.append(Segment(command: absCmd, values: [next.x, next.y]))
                    current = next
                    subpathStart = next
                case .lineRel, .smoothQuadRel:
                    let next = CGPoint(x: current.x + v[0], y: current.y + v[1])
                    out.append(Segment(command: absCmd, values: [next.x, next.y]))
                    current = next
                case .horizRel:
                    let nextX = current.x + v[0]
                    out.append(Segment(command: absCmd, values: [nextX]))
                    current.x = nextX
                case .vertRel:
                    let nextY = current.y + v[0]
                    out.append(Segment(command: absCmd, values: [nextY]))
                    current.y = nextY
                case .cubicRel:
                    let next = CGPoint(x: current.x + v[4], y: current.y + v[5])
                    out.append(
                        Segment(
                            command: absCmd,
                            values: [
                                current.x + v[0], current.y + v[1],
                                current.x + v[2], current.y + v[3],
                                next.x, next.y,
                            ]
                        )
                    )
                    current = next
                case .smoothCubicRel, .quadRel:
                    let next = CGPoint(x: current.x + v[2], y: current.y + v[3])
                    out.append(
                        Segment(
                            command: absCmd,
                            values: [current.x + v[0], current.y + v[1], next.x, next.y]
                        )
                    )
                    current = next
                case .arcRel:
                    let next = CGPoint(x: current.x + v[5], y: current.y + v[6])
                    out.append(
                        Segment(
                            command: absCmd,
                            values: [v[0], v[1], v[2], v[3], v[4], next.x, next.y]
                        )
                    )
                    current = next
                case .closeRel:
                    out.append(Segment(command: .closeAbs, values: []))
                    current = subpathStart
                default:
                    out.append(segment)
                }
            }
            return AnimatedPath(segments: out)
        }

        private static func alignedPair(
            _ left: AnimatedPath,
            _ right: AnimatedPath
        ) -> ([Segment], [Segment])? {
            guard left.segments.count == right.segments.count else { return nil }
            var exactMatch = true
            for i in 0..<left.segments.count {
                let lc = left.segments[i].command
                let rc = right.segments[i].command
                guard lc.canonicalType == rc.canonicalType else { return nil }
                if lc != rc && lc.canonicalType != "Z" {
                    exactMatch = false
                }
            }
            if exactMatch {
                return (left.segments, right.segments)
            }
            return (left.normalizedAbsolute().segments, right.normalizedAbsolute().segments)
        }

        static func interpolate(from left: AnimatedPath, to right: AnimatedPath, t: Double) -> String? {
            guard let (a, b) = alignedPair(left, right) else { return nil }
            var out: [Segment] = []
            out.reserveCapacity(a.count)
            for i in 0..<a.count {
                let cmd = a[i].command
                let av = a[i].values
                let bv = b[i].values
                guard av.count == bv.count else { return nil }
                var values: [Double] = []
                values.reserveCapacity(av.count)
                for j in 0..<av.count {
                    if (cmd == .arcAbs || cmd == .arcRel) && (j == 3 || j == 4) {
                        values.append(t < 0.5 ? av[j] : bv[j])
                    } else {
                        let v = av[j] + (bv[j] - av[j]) * t
                        guard v.isFinite else { return nil }
                        values.append(v)
                    }
                }
                out.append(Segment(command: cmd, values: values))
            }
            return AnimatedPath(segments: out).formatted()
        }

        static func add(_ left: AnimatedPath, _ right: AnimatedPath, scaleB: Double) -> String? {
            guard scaleB.isFinite, let (a, b) = alignedPair(left, right) else { return nil }
            var out: [Segment] = []
            out.reserveCapacity(a.count)
            for i in 0..<a.count {
                let cmd = a[i].command
                let av = a[i].values
                let bv = b[i].values
                guard av.count == bv.count else { return nil }
                var values: [Double] = []
                values.reserveCapacity(av.count)
                for j in 0..<av.count {
                    if (cmd == .arcAbs || cmd == .arcRel) && (j == 3 || j == 4) {
                        let flag = (av[j] + bv[j] * scaleB) >= 0.5 ? 1.0 : 0.0
                        values.append(flag)
                    } else {
                        let v = av[j] + bv[j] * scaleB
                        guard v.isFinite else { return nil }
                        values.append(v)
                    }
                }
                out.append(Segment(command: cmd, values: values))
            }
            return AnimatedPath(segments: out).formatted()
        }

        static func distance(from left: AnimatedPath, to right: AnimatedPath) -> Double? {
            guard let (a, b) = alignedPair(left, right) else { return nil }
            var sumSq = 0.0
            for i in 0..<a.count {
                let cmd = a[i].command
                let av = a[i].values
                let bv = b[i].values
                guard av.count == bv.count else { return nil }
                for j in 0..<av.count {
                    if (cmd == .arcAbs || cmd == .arcRel) && (j == 3 || j == 4) {
                        continue
                    }
                    let d = bv[j] - av[j]
                    sumSq += d * d
                    guard sumSq.isFinite else { return nil }
                }
            }
            let dist = sumSq.squareRoot()
            return dist.isFinite ? dist : nil
        }

        func formatted() -> String {
            segments.map { segment in
                let letter = String(segment.command.rawValue)
                if segment.values.isEmpty { return letter }
                let isArc = segment.command == .arcAbs || segment.command == .arcRel
                let params = segment.values.enumerated().map { index, value in
                    if isArc && (index == 3 || index == 4) {
                        return value >= 0.5 ? "1" : "0"
                    }
                    return SVGAnimation.formatLength(value, unit: "")
                }.joined(separator: " ")
                return "\(letter) \(params)"
            }.joined(separator: " ")
        }

        private struct PathScanner {
            let characters: [Character]
            var index = 0
            var invalid = false

            init(_ source: String) {
                characters = Array(source)
            }

            mutating func more() -> Bool {
                skip()
                return index < characters.count
            }

            mutating func command() -> Character? {
                skip()
                guard index < characters.count, characters[index].isLetter else { return nil }
                defer { index += 1 }
                return characters[index]
            }

            mutating func flag() -> Bool? {
                skip()
                guard index < characters.count, characters[index] == "0" || characters[index] == "1" else {
                    invalid = true
                    return nil
                }
                defer { index += 1 }
                return characters[index] == "1"
            }

            mutating func number() -> Double? {
                skip()
                guard index < characters.count else { return nil }
                let start = index
                if characters[index] == "+" || characters[index] == "-" {
                    index += 1
                }
                var digits = 0
                while index < characters.count, characters[index].isASCII && characters[index].isNumber {
                    index += 1
                    digits += 1
                }
                if index < characters.count, characters[index] == "." {
                    index += 1
                    while index < characters.count, characters[index].isASCII && characters[index].isNumber {
                        index += 1
                        digits += 1
                    }
                }
                guard digits > 0 else {
                    invalid = true
                    return nil
                }
                if index < characters.count, characters[index] == "e" || characters[index] == "E" {
                    let expStart = index
                    index += 1
                    if index < characters.count, characters[index] == "+" || characters[index] == "-" {
                        index += 1
                    }
                    var expDigits = 0
                    while index < characters.count, characters[index].isASCII && characters[index].isNumber {
                        index += 1
                        expDigits += 1
                    }
                    if expDigits == 0 {
                        index = expStart
                    }
                }
                guard let value = Double(String(characters[start..<index])), value.isFinite else {
                    invalid = true
                    return nil
                }
                return value
            }

            private mutating func skip() {
                while index < characters.count,
                    characters[index].isWhitespace || characters[index] == ","
                {
                    index += 1
                }
            }
        }
    }

    static func segment(
        progress: Double,
        count: Int,
        keyTimes: [Double]?,
        keySplines: [KeySpline]? = nil
    ) -> (Int, Double) {
        guard count >= 2 else { return (0, 0) }
        let times = keyTimes ?? (0..<count).map { Double($0) / Double(count - 1) }
        for i in 0..<(count - 1) {
            let start = times[i]
            let end = times[i + 1]
            if progress <= end || i == count - 2 {
                let span = end - start
                let linearT = span > 0 ? min(1, max(0, (progress - start) / span)) : 1
                let easedT: Double
                if let keySplines, i < keySplines.count {
                    easedT = keySplines[i].evaluate(linearT)
                } else {
                    easedT = linearT
                }
                return (i, easedT)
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

    private static let colorAttributes: Set<String> = [
        "fill", "stroke", "color", "stop-color", "flood-color", "lighting-color",
    ]

    static func isColorAttribute(_ name: String) -> Bool {
        colorAttributes.contains(name)
    }

    static func formatColor(_ color: Color) -> String {
        let r = Int((min(1, max(0, color.x.isFinite ? color.x : 0)) * 255).rounded())
        let g = Int((min(1, max(0, color.y.isFinite ? color.y : 0)) * 255).rounded())
        let b = Int((min(1, max(0, color.z.isFinite ? color.z : 0)) * 255).rounded())
        let a = min(1, max(0, color.w.isFinite ? color.w : 0))
        if a >= 0.9999 {
            return "rgb(\(r), \(g), \(b))"
        }
        var alpha = String(format: "%.4f", a)
        while alpha.hasSuffix("0") { alpha.removeLast() }
        if alpha.hasSuffix(".") { alpha.removeLast() }
        return "rgba(\(r), \(g), \(b), \(alpha))"
    }

    static func parseLengthList(_ raw: String) -> [LengthValue]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("none") != .orderedSame else { return nil }
        let tokens = trimmed.split(whereSeparator: { $0 == "," || $0.isWhitespace })
        guard !tokens.isEmpty else { return nil }
        var list: [LengthValue] = []
        list.reserveCapacity(tokens.count)
        for token in tokens {
            guard let length = parseLength(String(token)) else { return nil }
            list.append(length)
        }
        return list
    }

    /// Repeats two length lists to their least common multiple length (CSS Values / SVG repeatable list).
    static func alignedLengthLists(
        _ left: [LengthValue],
        _ right: [LengthValue]
    ) -> [(LengthValue, LengthValue, String)]? {
        guard !left.isEmpty, !right.isEmpty else { return nil }
        var a = left.count
        var b = right.count
        while b != 0 {
            let r = a % b
            a = b
            b = r
        }
        let (lcmCount, overflow) = (left.count / a).multipliedReportingOverflow(by: right.count)
        // Technical memory-safety cap against coprime huge untrusted dash lists.
        guard !overflow, lcmCount > 0, lcmCount <= 65536 else { return nil }
        var pairs: [(LengthValue, LengthValue, String)] = []
        pairs.reserveCapacity(lcmCount)
        for i in 0..<lcmCount {
            let l = left[i % left.count]
            let r = right[i % right.count]
            guard l.unit.isEmpty || r.unit.isEmpty || l.unit == r.unit else { return nil }
            pairs.append((l, r, l.unit.isEmpty ? r.unit : l.unit))
        }
        return pairs
    }

    static func formatLengthList(
        _ values: [(number: Double, unit: String)],
        clampNonNegative: Bool
    ) -> String {
        values.map { item in
            formatLength(clampNonNegative ? max(0, item.number) : item.number, unit: item.unit)
        }.joined(separator: " ")
    }

    static func addValues(
        _ a: String,
        _ b: String,
        scaleB: Double = 1,
        kind: ValueKind = .general,
        currentColor: Color = Color(0, 0, 0, 1)
    ) -> String? {
        guard scaleB.isFinite else { return nil }
        let clampNonNegative = kind.clampNonNegative
        switch kind {
        case .pathData:
            guard let left = AnimatedPath.parse(a), let right = AnimatedPath.parse(b) else { return nil }
            return AnimatedPath.add(left, right, scaleB: scaleB)
        case .pointList:
            guard let left = parsePointList(a), let right = parsePointList(b),
                left.count == right.count
            else { return nil }
            var summed: [Double] = []
            summed.reserveCapacity(left.count)
            for i in 0..<left.count {
                let total = left[i] + right[i] * scaleB
                guard total.isFinite else { return nil }
                summed.append(total)
            }
            return formatPointList(summed)
        case .viewBox:
            guard let left = parseViewBoxNumbers(a), let right = parseViewBoxNumbers(b) else { return nil }
            var summed: [Double] = []
            summed.reserveCapacity(4)
            for i in 0..<4 {
                let total = left[i] + right[i] * scaleB
                guard total.isFinite else { return nil }
                summed.append(total)
            }
            return formatViewBoxNumbers(summed)
        case .color:
            guard let c0 = parseColor(a, currentColor: currentColor),
                let c1 = parseColor(b, currentColor: currentColor)
            else { return nil }
            let s = Float(scaleB)
            guard s.isFinite else { return nil }
            return formatColor(
                Color(
                    min(1, max(0, c0.x + c1.x * s)),
                    min(1, max(0, c0.y + c1.y * s)),
                    min(1, max(0, c0.z + c1.z * s)),
                    min(1, max(0, c0.w + c1.w * s))
                )
            )
        case .lengthList, .general:
            break
        }
        if let left = parseLength(a), let right = parseLength(b),
            left.unit.isEmpty || right.unit.isEmpty || left.unit == right.unit
        {
            let total = left.number + right.number * scaleB
            guard total.isFinite else { return nil }
            return formatLength(
                clampNonNegative ? max(0, total) : total,
                unit: left.unit.isEmpty ? right.unit : left.unit
            )
        }
        if let c0 = parseColor(a, currentColor: currentColor),
            let c1 = parseColor(b, currentColor: currentColor)
        {
            let s = Float(scaleB)
            guard s.isFinite else { return nil }
            return formatColor(
                Color(
                    min(1, max(0, c0.x + c1.x * s)),
                    min(1, max(0, c0.y + c1.y * s)),
                    min(1, max(0, c0.z + c1.z * s)),
                    min(1, max(0, c0.w + c1.w * s))
                )
            )
        }
        if let leftList = parseLengthList(a), let rightList = parseLengthList(b),
            let pairs = alignedLengthLists(leftList, rightList)
        {
            var summed: [(number: Double, unit: String)] = []
            summed.reserveCapacity(pairs.count)
            for (l, r, unit) in pairs {
                let total = l.number + r.number * scaleB
                guard total.isFinite else { return nil }
                summed.append((number: total, unit: unit))
            }
            return formatLengthList(summed, clampNonNegative: clampNonNegative)
        }
        return nil
    }

    static func interpolateValue(
        from: String,
        to: String,
        t: Double,
        kind: ValueKind = .general,
        currentColor: Color
    ) -> String? {
        let clampNonNegative = kind.clampNonNegative
        switch kind {
        case .pathData:
            if let left = AnimatedPath.parse(from), let right = AnimatedPath.parse(to),
                let interpolated = AnimatedPath.interpolate(from: left, to: right, t: t)
            {
                return interpolated
            }
            return t < 1 ? from : to
        case .pointList:
            if let left = parsePointList(from), let right = parsePointList(to),
                left.count == right.count
            {
                let interpolated = zip(left, right).map { $0 + ($1 - $0) * t }
                if interpolated.allSatisfy(\.isFinite) {
                    return formatPointList(interpolated)
                }
            }
            return t < 1 ? from : to
        case .viewBox:
            if let left = parseViewBoxNumbers(from), let right = parseViewBoxNumbers(to) {
                let interpolated = zip(left, right).map { $0 + ($1 - $0) * t }
                if interpolated.allSatisfy(\.isFinite) {
                    return formatViewBoxNumbers(interpolated)
                }
            }
            return t < 1 ? from : to
        case .color:
            guard let c0 = parseColor(from, currentColor: currentColor),
                let c1 = parseColor(to, currentColor: currentColor)
            else { return t < 1 ? from : to }
            let ft = Float(t)
            return formatColor(
                Color(
                    c0.x + (c1.x - c0.x) * ft,
                    c0.y + (c1.y - c0.y) * ft,
                    c0.z + (c1.z - c0.z) * ft,
                    c0.w + (c1.w - c0.w) * ft
                )
            )
        case .lengthList, .general:
            break
        }
        if let left = parseLength(from), let right = parseLength(to),
            left.unit.isEmpty || right.unit.isEmpty || left.unit == right.unit
        {
            let unit = left.unit.isEmpty ? right.unit : left.unit
            let value = left.number + (right.number - left.number) * t
            return formatLength(clampNonNegative ? max(0, value) : value, unit: unit)
        }
        if let c0 = parseColor(from, currentColor: currentColor),
            let c1 = parseColor(to, currentColor: currentColor)
        {
            let ft = Float(t)
            return formatColor(
                Color(
                    c0.x + (c1.x - c0.x) * ft,
                    c0.y + (c1.y - c0.y) * ft,
                    c0.z + (c1.z - c0.z) * ft,
                    c0.w + (c1.w - c0.w) * ft
                )
            )
        }
        if let leftList = parseLengthList(from), let rightList = parseLengthList(to),
            let pairs = alignedLengthLists(leftList, rightList)
        {
            let interpolated = pairs.map { (l, r, unit) in
                (number: l.number + (r.number - l.number) * t, unit: unit)
            }
            return formatLengthList(interpolated, clampNonNegative: clampNonNegative)
        }
        return t < 1 ? from : to
    }
}
