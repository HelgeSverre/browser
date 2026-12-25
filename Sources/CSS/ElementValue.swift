import Foundation

/// A declared value in the form that the cascade stores.
struct CSSCascadedValue {
    let text: String
    /// Whether the computed value also needs the element, see `CSSElementContext`.
    let needsElement: Bool

    /// Nil if a calculation is malformed or ill-typed. The value has no pending substitution.
    init?(_ value: String, for property: String) {
        var text = value
        var needsElement = false
        if !property.hasPrefix("--") {
            if CSSMathReduction.containsMathFunction(value) {
                guard let result = CSSMathReduction.reduce(value, for: property) else { return nil }
                text = result.text
                needsElement = result.isRelative
            }
            if !needsElement {
                needsElement =
                    text.containsFunction { $0 == "light-dark" }
                    || property == "color" && text.utf8.count >= 12
                        && text.asciiLowercased.contains("currentcolor")
            }
        }
        self.text = text
        self.needsElement = needsElement
    }
}

/// What an element supplies to its computed values.
struct CSSElementContext {
    /// Relative units inside of numbers.
    var lengths: CSSLength
    /// The color scheme that the element uses.
    var isDark: Bool
    /// The color that `currentcolor` refers to in the `color` property.
    var inheritedColor: String?

    /// Computes one property of the style.
    func compute(_ property: String, in style: inout ComputedStyle) {
        guard let value = style[property] else { return }
        let text = resolved(value, for: property)
        if property == "color", Self.isDependentColor(text) {
            style.dependentColor = text
            style[property] = Self.color(text, inheriting: inheritedColor)
        } else {
            style[property] = text
        }
        if CSSMathReduction.containsMathFunction(value), CSSLength.dependsOnViewport(value) {
            style.hasViewportNumbers = true
        }
    }

    /// Nil if the property takes the initial value.
    func computed(_ value: String, for property: String) -> String? {
        let text = resolved(value, for: property)
        guard property == "color", Self.isDependentColor(text) else { return text }
        return Self.color(text, inheriting: inheritedColor)
    }

    private func resolved(_ value: String, for property: String) -> String {
        let text = CSSMathReduction.reduce(value, for: property, lengths: lengths)?.text ?? value
        return Self.replacingLightDark(in: text, isDark: isDark)
    }

    private static func isDependentColor(_ value: String) -> Bool {
        value.asciiLowercased.contains("currentcolor")
    }

    /// CSS Color 4 §9.2. In the `color` property `currentcolor` refers to the inherited color.
    static func color(_ value: String, inheriting parent: String?) -> String? {
        if value.asciiLowercased == "currentcolor" { return parent }
        let inherited = parent.flatMap(parseColor) ?? SIMD4(0, 0, 0, 1)
        guard let color = parseColor(value, currentColor: inherited) else { return parent }
        // Descendants inherit the resulting color. This form keeps its precision.
        return "color(srgb \(color.x) \(color.y) \(color.z) / \(color.w))"
    }

    /// CSS Color 5 §6. Each function computes to the side for the used color scheme.
    static func replacingLightDark(in value: String, isDark: Bool) -> String {
        var result = ""
        var rest = value[...]
        while let next = rest.firstIndex(where: { "lL\"'".contains($0) }) {
            result += rest[..<next]
            rest = rest[next...]
            if value[next] == "\"" || value[next] == "'" {
                let end = endOfString(rest)
                result += rest[..<end]
                rest = rest[end...]
            } else if let name = rest.range(
                of: "light-dark(",
                options: [.caseInsensitive, .literal, .anchored]
            ),
                let close = matchingParen(in: value, from: value.index(before: name.upperBound))
            {
                let arguments = String(value[name.upperBound..<close])
                let sides = CSSComponentScanner.splitTopLevel(arguments, separator: ",", keepEmptyLast: true)
                guard sides.count == 2 else { return value }
                result += replacingLightDark(in: sides[isDark ? 1 : 0], isDark: isDark)
                rest = rest[value.index(after: close)...]
            } else {
                result.append(rest.removeFirst())
            }
        }
        return result + rest
    }

    private static func endOfString(_ text: Substring) -> String.Index {
        var isEscaped = false
        for index in text.indices.dropFirst() {
            if isEscaped {
                isEscaped = false
            } else if text[index] == "\\" {
                isEscaped = true
            } else if text[index] == text.first {
                return text.index(after: index)
            }
        }
        return text.endIndex
    }

    /// CSS Color Adjustment 1 §2.2. An element uses the preferred scheme if it supports that one.
    static func usesDarkScheme(_ colorScheme: String?, prefersDark: Bool) -> Bool {
        let schemes = splitWhitespace(colorScheme?.asciiLowercased ?? "")
        return schemes.contains("dark") && (prefersDark || !schemes.contains("light"))
    }
}

extension CSSPropertyValue {
    /// Whether one of the colors in a value is malformed. Other grammars than that of a single color
    /// are not checked.
    static func containsInvalidColor(_ value: String) -> Bool {
        let functions = ["rgb", "rgba", "hsl", "hsla", "hwb", "oklab", "oklch", "light-dark"]
        guard value.containsFunction(functions.contains) else { return false }
        return CSSComponentScanner.splitTopLevel(value, separator: ",").contains { layer in
            splitWhitespace(layer).contains { token in
                guard token.utf8.last == UInt8(ascii: ")"), let open = token.firstIndex(of: "(") else {
                    return false
                }
                return functions.contains(token[..<open].lowercased()) && !isCSSColor(token)
            }
        }
    }
}
