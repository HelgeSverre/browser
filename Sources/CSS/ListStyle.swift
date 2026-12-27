import DOM
import Foundation

/// The computed value of `list-style-type` (CSS Lists 3 §3.4).
package enum ListStyleType: Equatable {
    case none
    case string(String)
    case counter(String)
    case symbols(CSSSymbolsFunction)

    package init(_ value: String) {
        if value.isEmpty {
            self = .counter("disc")
        } else if value.asciiLowercased == "none" {
            self = .none
        } else if let symbols = CSSSymbolsFunction(rawValue: value) {
            self = .symbols(symbols)
        } else if let string = cssStrings(in: value).first {
            self = .string(string)
        } else {
            self = .counter(counterStyleName(value) ?? "decimal")
        }
    }
}

/// One counter in `counter-reset`, `counter-increment` or `counter-set` (CSS Lists 3 §4).
package struct CounterChange: Equatable {
    package let name: String
    /// Nil only for a reversed counter that counts its items.
    package let value: Int?
    package let isReversed: Bool

    /// Reads the value of a `counter-*` property. An invalid value is nil, and `none` has no changes.
    package static func list(_ value: String, for property: String) -> [CounterChange]? {
        parse(value, for: property)?.map(\.change)
    }

    /// The value with an explicit integer for every counter that has one.
    static func normalized(_ value: String, for property: String) -> String? {
        guard let changes = parse(value, for: property) else { return nil }
        if changes.isEmpty { return "none" }
        return changes.map { token, change in
            change.value.map { "\(token) \($0)" } ?? token
        }.joined(separator: " ")
    }

    private static func parse(_ value: String, for property: String) -> [(token: String, change: Self)]? {
        if value.asciiLowercased == "none" { return [] }
        var tokens = splitWhitespace(value)[...]
        var result: [(token: String, change: Self)] = []
        while let token = tokens.popFirst() {
            var token = token
            var name = token
            var isReversed = false
            if property == "counter-reset", token.asciiLowercased.hasPrefix("reversed("), token.last == ")" {
                name = String(token.dropFirst("reversed(".count).dropLast()).trimmingASCIIWhitespace()
                token = "reversed(\(name))"
                isReversed = true
            }
            guard let identifier = counterIdentifier(name) else { return nil }
            var number: Int?
            if let next = tokens.first, let integer = cssInteger(next) {
                number = integer
                tokens.removeFirst()
            } else if !isReversed {
                number = property == "counter-increment" ? 1 : 0
            }
            result.append((token, Self(name: identifier, value: number, isReversed: isReversed)))
        }
        return result.isEmpty ? nil : result
    }
}

/// A custom identifier other than `none`, without its escapes.
package func counterIdentifier(_ token: String) -> String? {
    guard let name = cssIdentifier(token) else { return nil }
    let lower = name.asciiLowercased
    guard lower != "none", lower != "default", !CSSPropertyValue.cssWideKeywords.contains(lower) else {
        return nil
    }
    return name
}

/// The name of a counter style. Only the predefined names ignore case (CSS Counter Styles 3 §3).
package func counterStyleName(_ token: String) -> String? {
    guard let name = counterIdentifier(token) else { return nil }
    let lower = name.asciiLowercased
    return CounterStyle.named(lower) == nil ? name : lower
}

/// An integer, clamped to the range that counters have.
private func cssInteger(_ token: String) -> Int? {
    let number: Double
    if CSSPropertyValue.mathFunction(token) != nil {
        // CSS Values 4 §10.11: a calculation rounds to the nearest integer.
        guard case .number(let result) = CSSLength(fontSize: 16, viewport: .zero).evaluate(token, basis: 0)
        else { return nil }
        number = (result + 0.5).rounded(.down)
    } else {
        guard CSSPropertyValue.isASCIIInteger(token), let value = cssNumber(token) else { return nil }
        number = value
    }
    guard !number.isNaN else { return nil }
    return Int(max(Double(Int32.min), min(number, Double(Int32.max))))
}

let listStyleLonghands = ["list-style-position", "list-style-image", "list-style-type"]

func normalizedListStyle(_ value: String, for name: String) -> String? {
    let lower = value.asciiLowercased
    switch name {
    case "list-style-position":
        return lower == "inside" || lower == "outside" ? lower : nil
    case "list-style-image":
        return normalizedBackgroundImage(value)
    default:
        if lower == "none" { return lower }
        if let symbols = CSSSymbolsFunction(rawValue: value) {
            return symbols.serialized
        }
        if let first = value.first, first == "\"" || first == "'" {
            guard let string = quotedString(in: value, from: value.startIndex), string.end == value.endIndex
            else { return nil }
            return serializedCSSString(string.value)
        }
        guard let name = counterStyleName(value) else { return nil }
        return CounterStyle.named(name) == nil ? value : name
    }
}

/// CSS Lists 3 §3.6. Returns the values of `listStyleLonghands`. A `none` belongs to whichever of the
/// image and the type has no other value.
func listStyleValues(_ value: String) -> [String]? {
    let tokens = splitWhitespace(value)
    guard !tokens.isEmpty else { return nil }
    var values: [String: String] = [:]
    var nones = 0
    for token in tokens {
        if token.asciiLowercased == "none" {
            nones += 1
            continue
        }
        guard
            let match = listStyleLonghands.lazy.compactMap({ name in
                normalizedListStyle(token, for: name).map { (name, $0) }
            }).first, values.updateValue(match.1, forKey: match.0) == nil
        else { return nil }
    }
    let open = ["list-style-image", "list-style-type"].filter { values[$0] == nil }
    guard nones <= open.count else { return nil }
    return [
        values["list-style-position"] ?? "outside",
        values["list-style-image"] ?? "none",
        values["list-style-type"] ?? (nones > 0 ? "none" : "disc"),
    ]
}

/// The style of a list item with the changes that HTML §15.3.8 makes on every `::marker`, below the
/// rules of the page.
package func styleInheritedByMarker(from item: ComputedStyle) -> ComputedStyle {
    var style = item
    style["white-space-collapse"] = "preserve"
    style["text-wrap-mode"] = "nowrap"
    style["text-transform"] = "none"
    return style
}

/// The attributes of a list that map to CSS (HTML §15.3.8 and §4.4.5).
func listPresentation(_ node: Node) -> [Declaration] {
    guard ["ol", "ul", "li"].contains(node.tag) else { return [] }
    var result: [Declaration] = []
    func add(_ name: String, _ value: String) {
        result.append(Declaration(name: name, value: value, important: false))
    }
    // Leave room to count from the start in either direction.
    func integer(_ name: String) -> Int? {
        node.htmlInteger(name).map { max(-Int(Int32.max), min($0, Int(Int32.max) - 1)) }
    }
    switch node.tag {
    case "ol":
        let start = integer("start")
        if node["reversed"] != nil {
            add("counter-reset", "reversed(list-item)" + (start.map { " \($0 + 1)" } ?? ""))
        } else if let start {
            add("counter-reset", "list-item \(start - 1)")
        }
    case "li":
        if let value = integer("value") { add("counter-set", "list-item \(value)") }
    default: break
    }
    if let type = node["type"] {
        let ordered = [
            "1": "decimal", "a": "lower-alpha", "A": "upper-alpha", "i": "lower-roman", "I": "upper-roman",
        ]
        let unordered = type.asciiLowercased
        if node.tag != "ul", let style = ordered[type] {
            add("list-style-type", style)
        } else if node.tag != "ol", ["none", "disc", "circle", "square"].contains(unordered) {
            add("list-style-type", unordered)
        }
    }
    return result
}
