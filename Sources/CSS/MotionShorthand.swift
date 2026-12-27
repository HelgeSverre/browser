/// CSS Animations §3.10 and CSS Transitions §2.5. Match other components
/// before a name that could also be a keyword. The first time is always
/// the duration, so a negative time is only valid after the duration.
struct MotionShorthand {
    private let components: [(property: String, initial: String)]
    var longhands: [String] { components.map(\.property) }

    static let animation = MotionShorthand(components: [
        ("animation-duration", "0s"), ("animation-delay", "0s"),
        ("animation-timing-function", "ease"), ("animation-iteration-count", "1"),
        ("animation-direction", "normal"), ("animation-fill-mode", "none"),
        ("animation-play-state", "running"), ("animation-name", "none"),
    ])
    static let transition = MotionShorthand(components: [
        ("transition-duration", "0s"), ("transition-delay", "0s"),
        ("transition-timing-function", "ease"), ("transition-behavior", "normal"),
        ("transition-property", "all"),
    ])

    func expand(_ value: String, make: (String, String) -> Declaration) -> [Declaration] {
        let items = CSSComponentScanner.splitTopLevel(value, separator: ",", keepEmptyLast: true)
        var lists: [String: [String]] = [:]
        for item in items {
            guard !item.isEmpty else { return [] }
            var values: [String: String] = [:]
            for token in splitWhitespace(item) {
                guard
                    let component = components.first(where: {
                        values[$0.property] == nil && Self.accepts(token, for: $0.property)
                    })
                else { return [] }
                let property = component.property
                if property.hasSuffix("-delay"), values[components[0].property] == nil { return [] }
                values[property] = token
            }
            if items.count > 1 && values["transition-property"]?.lowercased() == "none" { return [] }
            for (property, initial) in components {
                let raw = values[property] ?? initial
                let normalized = Self.normalizedToken(raw, for: property) ?? raw
                lists[property, default: []].append(normalized)
            }
        }
        return components.map { make($0.property, lists[$0.property, default: []].joined(separator: ", ")) }
    }

    static func validList(_ input: String, for property: String) -> Bool {
        normalizedList(input, for: property) != nil
    }

    static func normalizedList(_ input: String, for property: String) -> String? {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var normalized: [String] = []
        normalized.reserveCapacity(items.count)
        for item in items {
            let trimmed = item.trimmingCSSWhitespace()
            if property == "transition-property", items.count > 1, trimmed.asciiLowercased == "none" {
                return nil
            }
            guard let token = normalizedToken(trimmed, for: property) else { return nil }
            normalized.append(token)
        }
        return normalized.joined(separator: ", ")
    }

    /// CSSOM §6.7.2 shorthand serialization for `transition` and `animation`.
    /// Omits initial values and follows standard component order. Returns `""` if
    /// the longhands have mismatched layer counts and cannot be combined.
    static func serialize(shorthand: String, value: (String) -> String) -> String {
        let parts: [(property: String, initial: String)]
        let empty: String
        if shorthand == "transition" {
            parts = [
                ("transition-property", "all"),
                ("transition-duration", "0s"),
                ("transition-timing-function", "ease"),
                ("transition-delay", "0s"),
                ("transition-behavior", "normal"),
            ]
            empty = "all"
        } else {
            parts = [
                ("animation-duration", "0s"),
                ("animation-timing-function", "ease"),
                ("animation-delay", "0s"),
                ("animation-iteration-count", "1"),
                ("animation-direction", "normal"),
                ("animation-fill-mode", "none"),
                ("animation-play-state", "running"),
                ("animation-name", "none"),
            ]
            empty = "none"
        }
        let lists = parts.map {
            CSSComponentScanner.splitTopLevel(value($0.property), separator: ",", keepEmptyLast: true)
                .map { $0.trimmingCSSWhitespace() }
        }
        guard let count = lists.first?.count, count > 0, lists.allSatisfy({ $0.count == count }) else {
            return ""
        }
        let durationIndex = parts.firstIndex { $0.property.hasSuffix("-duration") }!
        let delayIndex = parts.firstIndex { $0.property.hasSuffix("-delay") }!
        return (0..<count).map { layer in
            var values = parts.indices.map { lists[$0][layer] }
            let delayIsInitial = isInitial(values[delayIndex], for: parts[delayIndex].property)
            for index in values.indices where isInitial(values[index], for: parts[index].property) {
                if index == durationIndex, !delayIsInitial { continue }
                values[index] = ""
            }
            let text = values.filter { !$0.isEmpty }.joined(separator: " ")
            return text.isEmpty ? empty : text
        }.joined(separator: ", ")
    }

    private static func isInitial(_ value: String, for property: String) -> Bool {
        switch property {
        case "transition-duration", "transition-delay", "animation-duration", "animation-delay":
            return seconds(value) == 0
        case "transition-property":
            return value.asciiLowercased == "all"
        case "transition-timing-function", "animation-timing-function":
            return value.asciiLowercased == "ease"
        case "transition-behavior", "animation-direction":
            return value.asciiLowercased == "normal"
        case "animation-iteration-count":
            return cssNumber(value) == 1
        case "animation-fill-mode", "animation-name":
            return value.asciiLowercased == "none"
        case "animation-play-state":
            return value.asciiLowercased == "running"
        default:
            return false
        }
    }

    private static func normalizedToken(_ token: String, for property: String) -> String? {
        guard accepts(token, for: property) else { return nil }
        switch property {
        case "animation-duration", "transition-duration", "animation-delay", "transition-delay":
            guard let primitive = CSSPropertyValue.primitive(token) else { return token }
            return CSSPropertyValue.serialize(primitive.number) + primitive.unit
        case "animation-iteration-count":
            if token.asciiLowercased == "infinite" { return "infinite" }
            return cssNumber(token).map(CSSPropertyValue.serialize) ?? token
        case "animation-direction", "animation-fill-mode", "animation-play-state",
            "animation-composition", "transition-behavior":
            return token.asciiLowercased
        case "animation-timing-function", "transition-timing-function":
            return token.contains("(") ? token : token.asciiLowercased
        case "animation-name":
            if token.asciiLowercased == "none" { return "none" }
            if token.first == "\"" || token.first == "'" {
                return quotedString(in: token, from: token.startIndex).map { serializedCSSString($0.value) }
                    ?? token
            }
            return token
        case "transition-property":
            return token.hasPrefix("--") ? token : token.asciiLowercased
        default:
            return token
        }
    }

    private static func accepts(_ token: String, for property: String) -> Bool {
        switch property {
        case "animation-duration", "transition-duration":
            return seconds(token).map { $0 >= 0 } ?? false
        case "animation-delay", "transition-delay":
            return seconds(token) != nil
        case "animation-timing-function", "transition-timing-function":
            return TimingFunction.parse(token) != nil
        case "animation-iteration-count":
            return iterationCount(token) != nil
        case "animation-direction":
            return AnimationDirection(rawValue: token.lowercased()) != nil
        case "animation-fill-mode":
            return AnimationFill(rawValue: token.lowercased()) != nil
        case "animation-play-state":
            return ["running", "paused"].contains(token.lowercased())
        case "animation-composition":
            return AnimationComposition(rawValue: token.lowercased()) != nil
        case "animation-name":
            return token.lowercased() == "none" || keyframesName(token) != nil
        case "transition-behavior":
            return ["normal", "allow-discrete"].contains(token.lowercased())
        case "transition-property":
            return customIdentifier(token) != nil
        default:
            return false
        }
    }
}

func seconds(_ token: String) -> Double? {
    guard let value = CSSPropertyValue.primitive(token) else { return nil }
    switch value.unit {
    case "s": return value.number
    case "ms": return value.number / 1000
    default: return nil
    }
}

func iterationCount(_ token: String) -> Double? {
    if token.lowercased() == "infinite" { return .infinity }
    guard let count = cssNumber(token), count >= 0 else { return nil }
    return count
}

private func customIdentifier(_ token: String) -> String? {
    guard let name = cssIdentifier(token), name.lowercased() != "default",
        !CSSPropertyValue.cssWideKeywords.contains(name.lowercased())
    else { return nil }
    return name
}

func keyframesName(_ token: String) -> String? {
    if token.first == "\"" || token.first == "'" {
        guard let string = quotedString(in: token, from: token.startIndex), string.end == token.endIndex
        else { return nil }
        return string.value
    }
    guard let name = customIdentifier(token), name.lowercased() != "none" else { return nil }
    return name
}
