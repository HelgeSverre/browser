import Foundation

/// Physical or logical scroll axis for CSS Scroll-driven Animations 1 (`scroll-timeline-axis`, `scroll()`, `view()`).
package enum ScrollTimelineAxis: String, Sendable, Equatable {
    case block
    case inline
    case x
    case y

    /// Whether this axis maps to horizontal scrolling under `writingMode`.
    package func isHorizontal(writingMode: String) -> Bool {
        switch self {
        case .x:
            return true
        case .y:
            return false
        case .inline:
            let mode = writingMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !(mode.hasPrefix("vertical-") || mode.hasPrefix("sideways-"))
        case .block:
            let mode = writingMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return mode.hasPrefix("vertical-") || mode.hasPrefix("sideways-")
        }
    }
}

/// Scroller reference keyword for anonymous `scroll()` timelines.
package enum ScrollTimelineScroller: String, Sendable, Equatable {
    case nearest
    case root
    case selfElement = "self"
}

/// Named timeline range keywords for CSS Scroll-driven Animations 1 §4.1.
package enum ViewTimelineRangeName: String, Sendable, Equatable {
    case cover
    case contain
    case entry
    case exit
    case entryCrossing = "entry-crossing"
    case exitCrossing = "exit-crossing"
}

/// Single side inset for `view-timeline-inset` and `view()`.
package enum ViewTimelineInsetEdge: Sendable, Equatable {
    case auto
    case percentage(Double)
    case length(Double, String)
    case calculation(CSSTypedNumber)

    package init(offset: AnimationRangeOffset) {
        switch offset {
        case .percentage(let ratio): self = .percentage(ratio)
        case .length(let value, let unit): self = .length(value, unit)
        case .calculation(let expression): self = .calculation(expression)
        }
    }

    package func resolve(scrollportSize: Double, lengths: CSSLength) -> Double {
        let clampedSize = max(0, scrollportSize.isFinite ? scrollportSize : 0)
        switch self {
        case .auto:
            return 0
        case .calculation(let expression):
            return lengths.resolve(expression.cssText, basis: clampedSize) ?? 0
        case .percentage(let ratio):
            return clampedSize * ratio
        case .length(let number, let unit):
            return lengths.resolve("\(CSSPropertyValue.serialize(number))\(unit)", basis: clampedSize) ?? 0
        }
    }
}

/// Two-edge scrollport inset shrinking or expanding the active view timeline visibility window.
package struct ViewTimelineInset: Sendable, Equatable {
    package let start: ViewTimelineInsetEdge
    package let end: ViewTimelineInsetEdge

    package static let auto = ViewTimelineInset(start: .auto, end: .auto)

    package init(start: ViewTimelineInsetEdge, end: ViewTimelineInsetEdge) {
        self.start = start
        self.end = end
    }
}

/// Parsed CSS `animation-timeline` entry.
package enum AnimationTimeline: Sendable, Equatable {
    case auto
    case none
    case scroll(scroller: ScrollTimelineScroller, axis: ScrollTimelineAxis)
    case view(axis: ScrollTimelineAxis, inset: ViewTimelineInset)
    case named(String)
}

/// Offset component paired with a named view timeline range.
package enum AnimationRangeOffset: Sendable, Equatable {
    case percentage(Double)
    case length(Double, String)
    case calculation(CSSTypedNumber)

    /// Resolve the length terms for Typed OM, retaining percentages until the
    /// attachment interval supplies their basis.
    package func computed(lengths: CSSLength) -> CSSTypedNumber {
        switch self {
        case .percentage(let ratio): return .unit(ratio * 100, "percent")
        case .length: return .unit(resolve(span: 0, lengths: lengths), "px")
        case .calculation(let expression):
            let result = expression.computed { value, unit in
                guard case .length(let px) = lengths.dimension(value, unit: unit, percentageBasis: 0)
                else { return nil }
                return px
            }
            // A negative pixel term in a computed sum serializes as subtraction.
            if case .math(.sum, let terms) = result.root, terms.count == 2,
                case .unit(let percent, "percent") = result.steps[terms[0]],
                case .unit(let pixels, "px") = result.steps[terms[1]], pixels < 0
            {
                return .math(.sum, [.unit(percent, "percent"), .math(.negate, [.unit(-pixels, "px")])])
            }
            return result
        }
    }

    package func resolve(span: Double, lengths: CSSLength) -> Double {
        switch self {
        case .calculation(let expression):
            return lengths.resolve(expression.cssText, basis: span) ?? 0
        case .percentage(let ratio):
            return span * ratio
        case .length(let number, let unit):
            return lengths.resolve("\(CSSPropertyValue.serialize(number))\(unit)", basis: span) ?? 0
        }
    }
}

/// Parsed boundary for `animation-range-start` / `animation-range-end`.
package enum AnimationRangeEdge: Sendable, Equatable {
    case normal
    case percentage(Double)
    case length(Double, String)
    case calculation(CSSTypedNumber)
    case named(ViewTimelineRangeName, offset: AnimationRangeOffset)

    package init(offset: AnimationRangeOffset) {
        switch offset {
        case .percentage(let ratio): self = .percentage(ratio)
        case .length(let value, let unit): self = .length(value, unit)
        case .calculation(let expression): self = .calculation(expression)
        }
    }

    package func resolve(maxScroll: Double, lengths: CSSLength, isEnd: Bool) -> Double {
        let clampedMax = max(0, maxScroll.isFinite ? maxScroll : 0)
        switch self {
        case .normal:
            return isEnd ? clampedMax : 0
        case .percentage(let ratio):
            return clampedMax * ratio
        case .length(let number, let unit):
            return lengths.resolve("\(CSSPropertyValue.serialize(number))\(unit)", basis: clampedMax)
                ?? (isEnd ? clampedMax : 0)
        case .calculation(let expression):
            return lengths.resolve(expression.cssText, basis: clampedMax) ?? (isEnd ? clampedMax : 0)
        case .named(_, let offset):
            return offset.resolve(span: clampedMax, lengths: lengths)
        }
    }

    package func resolve(in metrics: ViewTimelineMetrics, lengths: CSSLength, isEnd: Bool) -> Double {
        switch self {
        case .normal:
            return isEnd ? metrics.cover.end : metrics.cover.start
        case .percentage(let ratio):
            let cover = metrics.cover
            return cover.start + (cover.end - cover.start) * ratio
        case .length(let number, let unit):
            let cover = metrics.cover
            let span = cover.end - cover.start
            return cover.start
                + (lengths.resolve("\(CSSPropertyValue.serialize(number))\(unit)", basis: span) ?? 0)
        case .calculation(let expression):
            let cover = metrics.cover
            return cover.start + (lengths.resolve(expression.cssText, basis: cover.end - cover.start) ?? 0)
        case .named(let name, let offset):
            let bounds = metrics.bounds(for: name)
            let span = bounds.end - bounds.start
            return bounds.start + offset.resolve(span: span, lengths: lengths)
        }
    }
}

/// Subject box and scrollport geometry along one scroll axis for evaluating view timeline ranges.
package struct ViewTimelineMetrics: Sendable, Equatable {
    package let subjectStart: Double
    package let subjectSize: Double
    package let scrollportSize: Double
    package let insetStart: Double
    package let insetEnd: Double
    package let scrollOffset: Double

    package init(
        subjectStart: Double,
        subjectSize: Double,
        scrollportSize: Double,
        insetStart: Double = 0,
        insetEnd: Double = 0,
        scrollOffset: Double = 0
    ) {
        self.subjectStart = subjectStart.isFinite ? subjectStart : 0
        self.subjectSize = subjectSize.isFinite ? max(0, subjectSize) : 0
        self.scrollportSize = scrollportSize.isFinite ? max(0, scrollportSize) : 0
        self.insetStart = insetStart.isFinite ? insetStart : 0
        self.insetEnd = insetEnd.isFinite ? insetEnd : 0
        self.scrollOffset = scrollOffset.isFinite ? scrollOffset : 0
    }

    private var coverStart: Double { subjectStart - scrollportSize + insetEnd }
    private var coverEnd: Double { subjectStart + subjectSize - insetStart }
    private var entryEnd: Double { subjectStart + subjectSize - scrollportSize + insetEnd }
    private var exitStart: Double { subjectStart - insetStart }

    package var cover: (start: Double, end: Double) { (coverStart, coverEnd) }

    package func bounds(for name: ViewTimelineRangeName) -> (start: Double, end: Double) {
        switch name {
        case .cover:
            return (coverStart, coverEnd)
        case .contain:
            return (min(entryEnd, exitStart), max(entryEnd, exitStart))
        case .entry:
            return (coverStart, min(entryEnd, exitStart))
        case .exit:
            return (max(entryEnd, exitStart), coverEnd)
        case .entryCrossing:
            return (coverStart, entryEnd)
        case .exitCrossing:
            return (exitStart, coverEnd)
        }
    }
}

/// Scroll- or view-timeline active range (`animation-range-start` ..< `animation-range-end`).
package struct AnimationRange: Sendable, Equatable {
    package let start: AnimationRangeEdge
    package let end: AnimationRangeEdge

    package static let normal = AnimationRange(start: .normal, end: .normal)

    package init(start: AnimationRangeEdge, end: AnimationRangeEdge) {
        self.start = start
        self.end = end
    }

    /// Evaluate normalized timeline progress in `0...1` for `scrollOffset` within `0...maxScroll`.
    /// Safely clamps degenerate ranges (`end <= start`) without dividing by zero.
    package func progress(
        scrollOffset: Double,
        maxScroll: Double,
        lengths: CSSLength = CSSLength(fontSize: 16, viewport: .zero)
    ) -> Double {
        let startOffset = start.resolve(maxScroll: maxScroll, lengths: lengths, isEnd: false)
        let endOffset = end.resolve(maxScroll: maxScroll, lengths: lengths, isEnd: true)
        return Self.normalizedProgress(offset: scrollOffset, start: startOffset, end: endOffset)
    }

    /// Evaluate normalized view-timeline progress in `0...1` for subject/scrollport geometry.
    /// Safely clamps degenerate ranges (`end <= start`) without dividing by zero.
    package func viewProgress(
        metrics: ViewTimelineMetrics,
        lengths: CSSLength = CSSLength(fontSize: 16, viewport: .zero)
    ) -> Double {
        let startOffset = start.resolve(in: metrics, lengths: lengths, isEnd: false)
        let endOffset = end.resolve(in: metrics, lengths: lengths, isEnd: true)
        return Self.normalizedProgress(offset: metrics.scrollOffset, start: startOffset, end: endOffset)
    }

    /// Builds a keyframe offset mapping for a view timeline with `metrics` and `lengths`.
    package func viewKeyframeMapping(
        metrics: ViewTimelineMetrics,
        lengths: CSSLength = CSSLength(fontSize: 16, viewport: .zero)
    ) -> ViewTimelineKeyframeMapping {
        let startOffset = start.resolve(in: metrics, lengths: lengths, isEnd: false)
        let endOffset = end.resolve(in: metrics, lengths: lengths, isEnd: true)
        return ViewTimelineKeyframeMapping(
            metrics: metrics,
            activeStart: startOffset,
            activeEnd: endOffset
        )
    }

    private static func normalizedProgress(offset: Double, start: Double, end: Double) -> Double {
        guard start.isFinite, end.isFinite, offset.isFinite else { return 0 }
        let span = end - start
        guard span > 0 else {
            return offset >= start ? 1 : 0
        }
        let raw = (offset - start) / span
        guard raw.isFinite else { return 0 }
        return min(1, max(0, raw))
    }
}

/// Resolved view-timeline range geometry used to map named timeline-range keyframe stops
/// (`<timeline-range-name> <percentage>`) to normalized `[0, 1]` offsets (CSS Scroll-Driven Animations 1 §4.3).
package struct ViewTimelineKeyframeMapping: Sendable, Equatable {
    package let metrics: ViewTimelineMetrics
    package let activeStart: Double
    package let activeEnd: Double

    package init(metrics: ViewTimelineMetrics, activeStart: Double, activeEnd: Double) {
        self.metrics = ViewTimelineMetrics(
            subjectStart: metrics.subjectStart,
            subjectSize: metrics.subjectSize,
            scrollportSize: metrics.scrollportSize,
            insetStart: metrics.insetStart,
            insetEnd: metrics.insetEnd,
            scrollOffset: 0
        )
        self.activeStart = activeStart
        self.activeEnd = activeEnd
    }

    /// Resolves `(rangeName, ratio)` (with `ratio` in `0...1`) into a normalized `[0, 1]`
    /// keyframe offset against `[activeStart, activeEnd]`, or `nil` when degenerate or out of range.
    package func resolveOffset(rangeName: ViewTimelineRangeName, ratio: Double) -> Double? {
        guard activeStart.isFinite, activeEnd.isFinite, ratio.isFinite else { return nil }
        let activeSpan = activeEnd - activeStart
        guard activeSpan > 0 else { return nil }
        let bounds = metrics.bounds(for: rangeName)
        guard bounds.start.isFinite, bounds.end.isFinite else { return nil }
        let position = bounds.start + (bounds.end - bounds.start) * ratio
        let raw = (position - activeStart) / activeSpan
        guard raw.isFinite else { return nil }
        let epsilon = 1e-9
        if raw < -epsilon || raw > 1 + epsilon { return nil }
        return min(1, max(0, raw))
    }
}

/// Named scroll timeline declared on a scroll container via `scroll-timeline-*`.
package struct ScrollTimelineDefinition: Sendable, Equatable {
    package let name: String
    package let axis: ScrollTimelineAxis

    package init(name: String, axis: ScrollTimelineAxis) {
        self.name = name
        self.axis = axis
    }
}

/// Named view timeline declared on a subject element via `view-timeline-*`.
package struct ViewTimelineDefinition: Sendable, Equatable {
    package let name: String
    package let axis: ScrollTimelineAxis
    package let inset: ViewTimelineInset

    package init(name: String, axis: ScrollTimelineAxis, inset: ViewTimelineInset = .auto) {
        self.name = name
        self.axis = axis
        self.inset = inset
    }
}

/// Parsers, validators, and serializers for CSS Scroll-driven Animations Phase 1 & 2 properties.
package enum ScrollTimeline {
    static let scrollTimelineLonghands = ["scroll-timeline-name", "scroll-timeline-axis"]
    static let viewTimelineLonghands = ["view-timeline-name", "view-timeline-axis", "view-timeline-inset"]
    static let animationRangeLonghands = ["animation-range-start", "animation-range-end"]

    static func normalizedScope(_ input: String) -> String? {
        let value = input.trimmingCSSWhitespace()
        switch value.asciiLowercased {
        case "all": return "all"
        case "none": return "none"
        default: break
        }
        let names = CSSComponentScanner.splitTopLevel(value, separator: ",", keepEmptyLast: true)
        var seen = Set<String>()
        for name in names {
            guard name.hasPrefix("--"), name != "--", let identifier = cssIdentifier(name),
                seen.insert(identifier).inserted
            else { return nil }
        }
        return names.joined(separator: ", ")
    }

    package static func parseTimelineName(_ token: String) -> String? {
        let trimmed = token.trimmingCSSWhitespace()
        if trimmed.asciiLowercased == "none" { return "none" }
        guard isDashedIdent(trimmed) else { return nil }
        return trimmed
    }

    package static func parseAxis(_ token: String) -> ScrollTimelineAxis? {
        ScrollTimelineAxis(rawValue: token.trimmingCSSWhitespace().asciiLowercased)
    }

    package static func parseInsetEdge(_ token: String) -> ViewTimelineInsetEdge? {
        let trimmed = token.trimmingCSSWhitespace()
        if trimmed.asciiLowercased == "auto" { return .auto }
        return parseLengthPercentage(trimmed).map(ViewTimelineInsetEdge.init(offset:))
    }

    package static func parseInset(_ value: String) -> ViewTimelineInset? {
        let tokens = splitWhitespace(value)
        guard (1...2).contains(tokens.count) else { return nil }
        guard let start = parseInsetEdge(tokens[0]) else { return nil }
        let end: ViewTimelineInsetEdge
        if tokens.count == 2 {
            guard let parsed = parseInsetEdge(tokens[1]) else { return nil }
            end = parsed
        } else {
            end = start
        }
        return ViewTimelineInset(start: start, end: end)
    }

    package static func parseAnimationTimeline(_ token: String) -> AnimationTimeline? {
        let trimmed = token.trimmingCSSWhitespace()
        let lower = trimmed.asciiLowercased
        if lower == "auto" { return .auto }
        if lower == "none" { return Optional.some(AnimationTimeline.none) }
        if isDashedIdent(trimmed) { return .named(trimmed) }
        if lower.hasPrefix("scroll("), trimmed.hasSuffix(")") {
            let innerStart = trimmed.index(trimmed.startIndex, offsetBy: 7)
            let innerEnd = trimmed.index(before: trimmed.endIndex)
            let inner = String(trimmed[innerStart..<innerEnd]).trimmingCSSWhitespace()
            if inner.isEmpty {
                return .scroll(scroller: .nearest, axis: .block)
            }
            var scroller: ScrollTimelineScroller?
            var axis: ScrollTimelineAxis?
            for part in splitWhitespace(inner) {
                let word = part.asciiLowercased
                if let parsedScroller = ScrollTimelineScroller(rawValue: word) {
                    guard scroller == nil else { return nil }
                    scroller = parsedScroller
                } else if let parsedAxis = ScrollTimelineAxis(rawValue: word) {
                    guard axis == nil else { return nil }
                    axis = parsedAxis
                } else {
                    return nil
                }
            }
            return .scroll(scroller: scroller ?? .nearest, axis: axis ?? .block)
        }
        if lower.hasPrefix("view("), trimmed.hasSuffix(")") {
            let innerStart = trimmed.index(trimmed.startIndex, offsetBy: 5)
            let innerEnd = trimmed.index(before: trimmed.endIndex)
            let inner = String(trimmed[innerStart..<innerEnd]).trimmingCSSWhitespace()
            if inner.isEmpty {
                return .view(axis: .block, inset: .auto)
            }
            var axis: ScrollTimelineAxis?
            var insetEdges: [ViewTimelineInsetEdge] = []
            var sawAxisBetweenInsets = false
            for part in splitWhitespace(inner) {
                let word = part.asciiLowercased
                if let parsedAxis = ScrollTimelineAxis(rawValue: word) {
                    guard axis == nil else { return nil }
                    if !insetEdges.isEmpty { sawAxisBetweenInsets = true }
                    axis = parsedAxis
                } else if let edge = parseInsetEdge(part) {
                    guard !sawAxisBetweenInsets || insetEdges.isEmpty else { return nil }
                    guard insetEdges.count < 2 else { return nil }
                    insetEdges.append(edge)
                } else {
                    return nil
                }
            }
            let inset: ViewTimelineInset
            switch insetEdges.count {
            case 0: inset = .auto
            case 1: inset = ViewTimelineInset(start: insetEdges[0], end: insetEdges[0])
            default: inset = ViewTimelineInset(start: insetEdges[0], end: insetEdges[1])
            }
            return .view(axis: axis ?? .block, inset: inset)
        }
        return nil
    }

    private static func parseLengthPercentage(_ token: String) -> AnimationRangeOffset? {
        guard let primitive = CSSPropertyValue.primitive(token), primitive.number.isFinite else {
            guard CSSLength.acceptsCalculation(token), let expression = CSSTypedNumber(parsing: token)
            else { return nil }
            return .calculation(expression)
        }
        if primitive.unit == "%" {
            return .percentage(primitive.number / 100)
        }
        if primitive.unit.isEmpty && primitive.number == 0 { return .length(0, "px") }
        guard isLengthUnit(primitive.unit) else { return nil }
        return .length(primitive.number, primitive.unit)
    }

    package static func parseRangeEdge(_ token: String, isEnd: Bool = false) -> AnimationRangeEdge? {
        let tokens = splitWhitespace(token)
        guard (1...2).contains(tokens.count) else { return nil }
        let firstLower = tokens[0].asciiLowercased
        if tokens.count == 2 {
            guard let name = ViewTimelineRangeName(rawValue: firstLower),
                let offset = parseLengthPercentage(tokens[1])
            else { return nil }
            return .named(name, offset: offset)
        }
        if firstLower == "normal" { return .normal }
        if let name = ViewTimelineRangeName(rawValue: firstLower) {
            return .named(name, offset: .percentage(isEnd ? 1.0 : 0.0))
        }
        return parseLengthPercentage(tokens[0]).map(AnimationRangeEdge.init(offset:))
    }

    package static func serialize(_ edge: ViewTimelineInsetEdge) -> String {
        switch edge {
        case .calculation(let expression): return expression.cssText
        case .auto: return "auto"
        case .percentage(let ratio): return "\(CSSPropertyValue.serialize(ratio * 100))%"
        case .length(let number, let unit): return "\(CSSPropertyValue.serialize(number))\(unit)"
        }
    }

    package static func serialize(_ inset: ViewTimelineInset) -> String {
        let start = serialize(inset.start)
        if inset.start == inset.end { return start }
        return "\(start) \(serialize(inset.end))"
    }

    package static func serialize(_ offset: AnimationRangeOffset) -> String {
        switch offset {
        case .calculation(let expression): return expression.cssText
        case .percentage(let ratio): return "\(CSSPropertyValue.serialize(ratio * 100))%"
        case .length(let number, let unit): return "\(CSSPropertyValue.serialize(number))\(unit)"
        }
    }

    package static func serialize(_ timeline: AnimationTimeline) -> String {
        switch timeline {
        case .auto: return "auto"
        case .none: return "none"
        case .named(let name): return name
        case .scroll(let scroller, let axis):
            var parts: [String] = []
            if scroller != .nearest { parts.append(scroller.rawValue) }
            if axis != .block { parts.append(axis.rawValue) }
            return "scroll(\(parts.joined(separator: " ")))"
        case .view(let axis, let inset):
            var parts: [String] = []
            if axis != .block { parts.append(axis.rawValue) }
            if inset != .auto { parts.append(serialize(inset)) }
            return "view(\(parts.joined(separator: " ")))"
        }
    }

    package static func serialize(_ edge: AnimationRangeEdge) -> String {
        switch edge {
        case .calculation(let expression): return expression.cssText
        case .normal: return "normal"
        case .percentage(let ratio): return "\(CSSPropertyValue.serialize(ratio * 100))%"
        case .length(let number, let unit): return "\(CSSPropertyValue.serialize(number))\(unit)"
        case .named(let name, let offset): return "\(name.rawValue) \(serialize(offset))"
        }
    }

    static func normalizedList(_ input: String, for property: String) -> String? {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var output: [String] = []
        output.reserveCapacity(items.count)
        for item in items {
            let trimmed = item.trimmingCSSWhitespace()
            guard !trimmed.isEmpty else { return nil }
            switch property {
            case "scroll-timeline-name", "view-timeline-name":
                guard let name = parseTimelineName(trimmed) else { return nil }
                output.append(name)
            case "scroll-timeline-axis", "view-timeline-axis":
                guard let axis = parseAxis(trimmed) else { return nil }
                output.append(axis.rawValue)
            case "view-timeline-inset":
                guard let inset = parseInset(trimmed) else { return nil }
                output.append(serialize(inset))
            case "animation-timeline":
                guard let timeline = parseAnimationTimeline(trimmed) else { return nil }
                output.append(serialize(timeline))
            case "animation-range-start":
                guard let edge = parseRangeEdge(trimmed, isEnd: false) else { return nil }
                output.append(serialize(edge))
            case "animation-range-end":
                guard let edge = parseRangeEdge(trimmed, isEnd: true) else { return nil }
                output.append(serialize(edge))
            default:
                return nil
            }
        }
        return output.joined(separator: ", ")
    }

    static func expandScrollTimeline(_ input: String) -> (names: String, axes: String)? {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var names: [String] = []
        var axes: [String] = []
        for item in items {
            let tokens = splitWhitespace(item)
            guard (1...2).contains(tokens.count) else { return nil }
            guard let name = parseTimelineName(tokens[0]) else { return nil }
            let axis: ScrollTimelineAxis
            if tokens.count == 2 {
                guard let parsed = parseAxis(tokens[1]) else { return nil }
                axis = parsed
            } else {
                axis = .block
            }
            names.append(name)
            axes.append(axis.rawValue)
        }
        return (names.joined(separator: ", "), axes.joined(separator: ", "))
    }

    static func expandViewTimeline(_ input: String) -> (names: String, axes: String, insets: String)? {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var names: [String] = []
        var axes: [String] = []
        var insets: [String] = []
        for item in items {
            let tokens = splitWhitespace(item)
            guard (1...4).contains(tokens.count) else { return nil }
            guard let name = parseTimelineName(tokens[0]) else { return nil }
            var axis: ScrollTimelineAxis?
            var insetEdges: [ViewTimelineInsetEdge] = []
            var sawAxisAfterInset = false
            for token in tokens.dropFirst() {
                if let parsedAxis = parseAxis(token) {
                    guard axis == nil else { return nil }
                    if !insetEdges.isEmpty { sawAxisAfterInset = true }
                    axis = parsedAxis
                } else if let edge = parseInsetEdge(token) {
                    guard !sawAxisAfterInset || insetEdges.isEmpty else { return nil }
                    guard insetEdges.count < 2 else { return nil }
                    insetEdges.append(edge)
                } else {
                    return nil
                }
            }
            let inset: ViewTimelineInset
            switch insetEdges.count {
            case 0: inset = .auto
            case 1: inset = ViewTimelineInset(start: insetEdges[0], end: insetEdges[0])
            default: inset = ViewTimelineInset(start: insetEdges[0], end: insetEdges[1])
            }
            names.append(name)
            axes.append((axis ?? .block).rawValue)
            insets.append(serialize(inset))
        }
        return (
            names.joined(separator: ", "),
            axes.joined(separator: ", "),
            insets.joined(separator: ", ")
        )
    }

    static func expandAnimationRange(_ input: String) -> (starts: String, ends: String)? {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var starts: [String] = []
        var ends: [String] = []
        for item in items {
            let tokens = splitWhitespace(item)
            guard !tokens.isEmpty, tokens.count <= 4 else { return nil }
            let start: AnimationRangeEdge
            let end: AnimationRangeEdge
            var cursor = 0
            if let rangeName = ViewTimelineRangeName(rawValue: tokens[cursor].asciiLowercased) {
                cursor += 1
                if cursor < tokens.count, let offset = parseLengthPercentage(tokens[cursor]) {
                    start = .named(rangeName, offset: offset)
                    cursor += 1
                } else {
                    start = .named(rangeName, offset: .percentage(0))
                }
                if cursor == tokens.count {
                    end = .named(rangeName, offset: .percentage(1))
                } else {
                    let remainder = tokens[cursor...].joined(separator: " ")
                    guard let parsedEnd = parseRangeEdge(remainder, isEnd: true) else { return nil }
                    end = parsedEnd
                }
            } else {
                guard let parsedStart = parseRangeEdge(tokens[0], isEnd: false) else { return nil }
                start = parsedStart
                cursor = 1
                if cursor == tokens.count {
                    end = .normal
                } else {
                    let remainder = tokens[cursor...].joined(separator: " ")
                    guard let parsedEnd = parseRangeEdge(remainder, isEnd: true) else { return nil }
                    end = parsedEnd
                }
            }
            starts.append(serialize(start))
            ends.append(serialize(end))
        }
        return (starts.joined(separator: ", "), ends.joined(separator: ", "))
    }

    package static func definitions(in style: ComputedStyle) -> [ScrollTimelineDefinition] {
        guard let rawNames = style["scroll-timeline-name"], !rawNames.isEmpty else { return [] }
        let names = CSSComponentScanner.splitTopLevel(rawNames, separator: ",")
            .map { $0.trimmingCSSWhitespace() }
        let rawAxes = style["scroll-timeline-axis"] ?? "block"
        let axes = CSSComponentScanner.splitTopLevel(rawAxes, separator: ",")
            .compactMap { parseAxis($0) }
        var result: [ScrollTimelineDefinition] = []
        for (index, rawName) in names.enumerated() {
            guard let name = parseTimelineName(rawName), name != "none" else { continue }
            let axis = axes.isEmpty ? .block : axes[index % axes.count]
            result.append(ScrollTimelineDefinition(name: name, axis: axis))
        }
        return result
    }

    package static func viewDefinitions(in style: ComputedStyle) -> [ViewTimelineDefinition] {
        guard let rawNames = style["view-timeline-name"], !rawNames.isEmpty else { return [] }
        let names = CSSComponentScanner.splitTopLevel(rawNames, separator: ",")
            .map { $0.trimmingCSSWhitespace() }
        let rawAxes = style["view-timeline-axis"] ?? "block"
        let axes = CSSComponentScanner.splitTopLevel(rawAxes, separator: ",")
            .compactMap { parseAxis($0) }
        let rawInsets = style["view-timeline-inset"] ?? "auto"
        let insets = CSSComponentScanner.splitTopLevel(rawInsets, separator: ",")
            .compactMap { parseInset($0) }
        var result: [ViewTimelineDefinition] = []
        for (index, rawName) in names.enumerated() {
            guard let name = parseTimelineName(rawName), name != "none" else { continue }
            let axis = axes.isEmpty ? .block : axes[index % axes.count]
            let inset = insets.isEmpty ? .auto : insets[index % insets.count]
            result.append(ViewTimelineDefinition(name: name, axis: axis, inset: inset))
        }
        return result
    }

    private static func isDashedIdent(_ token: String) -> Bool {
        guard token.hasPrefix("--"), token.count > 2 else { return false }
        return cssIdentifier(token) != nil
    }

    private static func isLengthUnit(_ unit: String) -> Bool {
        [
            "px", "em", "rem", "ch", "ex", "cap", "ic", "lh", "rlh", "pt", "pc", "cm", "mm", "q", "in",
            "vw", "vh", "vi", "vb", "vmin", "vmax", "svw", "svh", "lvw", "lvh", "dvw", "dvh",
        ].contains(unit)
    }
}
