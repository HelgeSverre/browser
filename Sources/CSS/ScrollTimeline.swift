import Foundation

/// Physical or logical scroll axis for CSS Scroll-driven Animations 1 (`scroll-timeline-axis`, `scroll()`).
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

/// Parsed CSS `animation-timeline` entry.
package enum AnimationTimeline: Sendable, Equatable {
    case auto
    case none
    case scroll(scroller: ScrollTimelineScroller, axis: ScrollTimelineAxis)
    case named(String)
}

/// Parsed boundary for `animation-range-start` / `animation-range-end`.
package enum AnimationRangeEdge: Sendable, Equatable {
    case normal
    case percentage(Double)
    case length(Double, String)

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
        }
    }
}

/// Scroll-timeline active range (`animation-range-start` ..< `animation-range-end`).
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
        guard startOffset.isFinite, endOffset.isFinite, scrollOffset.isFinite else { return 0 }
        let span = endOffset - startOffset
        guard span > 0 else {
            return scrollOffset >= startOffset ? 1 : 0
        }
        let raw = (scrollOffset - startOffset) / span
        guard raw.isFinite else { return 0 }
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

/// Parsers, validators, and serializers for CSS Scroll-driven Animations Phase 1 properties.
package enum ScrollTimeline {
    static let scrollTimelineLonghands = ["scroll-timeline-name", "scroll-timeline-axis"]
    static let animationRangeLonghands = ["animation-range-start", "animation-range-end"]

    package static func parseTimelineName(_ token: String) -> String? {
        let trimmed = token.trimmingCSSWhitespace()
        if trimmed.asciiLowercased == "none" { return "none" }
        guard isDashedIdent(trimmed) else { return nil }
        return trimmed
    }

    package static func parseAxis(_ token: String) -> ScrollTimelineAxis? {
        ScrollTimelineAxis(rawValue: token.trimmingCSSWhitespace().asciiLowercased)
    }

    package static func parseAnimationTimeline(_ token: String) -> AnimationTimeline? {
        let trimmed = token.trimmingCSSWhitespace()
        let lower = trimmed.asciiLowercased
        if lower == "auto" { return .auto }
        if lower == "none" { return Optional.some(AnimationTimeline.none) }
        if isDashedIdent(trimmed) { return .named(trimmed) }
        guard lower.hasPrefix("scroll("), trimmed.hasSuffix(")") else { return nil }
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

    package static func parseRangeEdge(_ token: String) -> AnimationRangeEdge? {
        let trimmed = token.trimmingCSSWhitespace()
        if trimmed.asciiLowercased == "normal" { return .normal }
        guard let primitive = CSSPropertyValue.primitive(trimmed), primitive.number.isFinite else {
            return nil
        }
        if primitive.unit == "%" {
            return .percentage(primitive.number / 100)
        }
        guard isLengthUnit(primitive.unit) else { return nil }
        return .length(primitive.number, primitive.unit)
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
        }
    }

    package static func serialize(_ edge: AnimationRangeEdge) -> String {
        switch edge {
        case .normal: return "normal"
        case .percentage(let ratio): return "\(CSSPropertyValue.serialize(ratio * 100))%"
        case .length(let number, let unit): return "\(CSSPropertyValue.serialize(number))\(unit)"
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
            case "scroll-timeline-name":
                guard let name = parseTimelineName(trimmed) else { return nil }
                output.append(name)
            case "scroll-timeline-axis":
                guard let axis = parseAxis(trimmed) else { return nil }
                output.append(axis.rawValue)
            case "animation-timeline":
                guard let timeline = parseAnimationTimeline(trimmed) else { return nil }
                output.append(serialize(timeline))
            case "animation-range-start", "animation-range-end":
                guard let edge = parseRangeEdge(trimmed) else { return nil }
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

    static func expandAnimationRange(_ input: String) -> (starts: String, ends: String)? {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var starts: [String] = []
        var ends: [String] = []
        for item in items {
            let tokens = splitWhitespace(item)
            guard (1...2).contains(tokens.count) else { return nil }
            guard let start = parseRangeEdge(tokens[0]) else { return nil }
            let end: AnimationRangeEdge
            if tokens.count == 2 {
                guard let parsed = parseRangeEdge(tokens[1]) else { return nil }
                end = parsed
            } else {
                end = .normal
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
