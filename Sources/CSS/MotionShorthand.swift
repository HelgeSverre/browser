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
                lists[property, default: []].append(values[property] ?? initial)
            }
        }
        return components.map { make($0.property, lists[$0.property, default: []].joined(separator: ", ")) }
    }

    static func validList(_ input: String, for property: String) -> Bool {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        return items.allSatisfy {
            if property == "transition-property", items.count > 1, $0.lowercased() == "none" { return false }
            return accepts($0, for: property)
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
