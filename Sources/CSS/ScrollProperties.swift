/// CSS Scroll Snap 1 §4 and §5, and CSS Overscroll Behavior 1 §4. The logical properties map to the
/// sides of a horizontal line, like the other logical properties.
enum ScrollProperty {
    /// The physical longhands that each property sets, in the order of its values.
    static let longhands: [String: [String]] = {
        var result = [
            "overscroll-behavior": ["overscroll-behavior-x", "overscroll-behavior-y"],
            "overscroll-behavior-inline": ["overscroll-behavior-x"],
            "overscroll-behavior-block": ["overscroll-behavior-y"],
            "overscroll-behavior-x": ["overscroll-behavior-x"],
            "overscroll-behavior-y": ["overscroll-behavior-y"],
            "timeline-scope": ["timeline-scope"],
            "scroll-timeline": ScrollTimeline.scrollTimelineLonghands,
            "scroll-timeline-name": ["scroll-timeline-name"],
            "scroll-timeline-axis": ["scroll-timeline-axis"],
        ]
        for prefix in ["scroll-margin", "scroll-padding"] {
            result[prefix] = ["top", "right", "bottom", "left"].map { "\(prefix)-\($0)" }
            for (axis, start, end) in [("inline", "left", "right"), ("block", "top", "bottom")] {
                result["\(prefix)-\(axis)"] = ["\(prefix)-\(start)", "\(prefix)-\(end)"]
                result["\(prefix)-\(axis)-start"] = ["\(prefix)-\(start)"]
                result["\(prefix)-\(axis)-end"] = ["\(prefix)-\(end)"]
            }
            for longhand in result[prefix]! { result[longhand] = [longhand] }
        }
        return result
    }()

    /// The properties that set other ones.
    static let shorthands = longhands.filter { $0.value != [$0.key] }

    static func applies(to name: String) -> Bool {
        name == "timeline-scope" || name.hasPrefix("scroll-") || name.hasPrefix("overscroll-")
    }

    /// Returns the specified text of a valid value. Other scrolling properties keep theirs.
    static func normalized(_ input: String, for name: String) -> String? {
        if name == "timeline-scope" { return ScrollTimeline.normalizedScope(input) }
        if name == "scroll-timeline" {
            return ScrollTimeline.expandScrollTimeline(input).map { pair in
                let names = CSSComponentScanner.splitTopLevel(pair.names, separator: ",")
                let axes = CSSComponentScanner.splitTopLevel(pair.axes, separator: ",")
                return zip(names, axes).map { name, axis in
                    let n = name.trimmingCSSWhitespace()
                    let a = axis.trimmingCSSWhitespace()
                    return a == "block" ? n : "\(n) \(a)"
                }.joined(separator: ", ")
            }
        }
        if name == "scroll-timeline-name" || name == "scroll-timeline-axis" {
            return ScrollTimeline.normalizedList(input, for: name)
        }
        if name == "scroll-snap-stop" {
            return CSSPropertyValue.keyword(input, in: ["normal", "always"])
        }
        if name == "scroll-snap-type" || name == "scroll-snap-align" {
            let tokens = splitWhitespace(input.asciiLowercased)
            guard (1...2).contains(tokens.count) else { return nil }
            if name == "scroll-snap-type" {
                if tokens == ["none"] { return "none" }
                guard ["x", "y", "block", "inline", "both", "pair"].contains(tokens[0]),
                    tokens.count == 1 || ["mandatory", "proximity"].contains(tokens[1])
                else { return nil }
                if tokens.last == "proximity" { return tokens[0] }
            } else {
                guard tokens.allSatisfy({ ["none", "start", "end", "center"].contains($0) }) else {
                    return nil
                }
                if tokens.first == tokens.last { return tokens[0] }
            }
            return tokens.joined(separator: " ")
        }
        guard longhands[name] != nil else { return input }
        return values(input, for: name).map { $0.joined(separator: " ") }
    }

    /// Returns the values for the longhands of a property.
    static func expanded(_ input: String, for name: String) -> [String]? {
        if name == "timeline-scope" { return ScrollTimeline.normalizedScope(input).map { [$0] } }
        if name == "scroll-timeline" {
            return ScrollTimeline.expandScrollTimeline(input).map { [$0.names, $0.axes] }
        }
        if name == "scroll-timeline-name" || name == "scroll-timeline-axis" {
            return ScrollTimeline.normalizedList(input, for: name).map { [$0] }
        }
        guard let count = longhands[name]?.count, let values = values(input, for: name) else { return nil }
        return Array(expandedQuad(values).prefix(count))
    }

    private static func values(_ input: String, for name: String) -> [String]? {
        guard let count = longhands[name]?.count else { return nil }
        let tokens = splitWhitespace(input)
        guard (1...count).contains(tokens.count) else { return nil }
        let values = tokens.compactMap { component($0, of: name) }
        return values.count == tokens.count ? values : nil
    }

    private static func component(_ token: String, of name: String) -> String? {
        let keyword = token.asciiLowercased
        if name.hasPrefix("overscroll-") {
            return ["auto", "contain", "none", "chain"].contains(keyword) ? keyword : nil
        }
        let isMargin = name.hasPrefix("scroll-margin")
        if keyword == "auto" { return isMargin ? nil : keyword }
        guard isLengthOrPercentage(token, allowNegative: isMargin), !isMargin || !token.contains("%") else {
            return nil
        }
        return CSSPropertyValue.normalized(token, for: isMargin ? "margin-top" : "padding-top")
    }
}
