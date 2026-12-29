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
                    CSSMathReduction.containsTreeCountingFunction(text)
                    || text.containsFunction { $0 == "light-dark" }
                    || property == "color" && text.utf8.count >= 12
                        && text.asciiLowercased.contains("currentcolor")
                    || (Self.mayContainSystemColor(property) && CSSSystemColor.containsKeyword(in: text))
            }
        }
        self.text = text
        self.needsElement = needsElement
    }

    static func mayContainSystemColor(_ property: String) -> Bool {
        if property == "color" || property.hasSuffix("-color") { return true }
        switch property {
        case "fill", "stroke", "background-image", "border-image-source", "box-shadow", "text-shadow",
            "filter", "backdrop-filter", "mask-image", "-webkit-mask-image", "list-style-image",
            "shape-outside":
            return true
        default:
            return false
        }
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
    /// The element's sibling index and total sibling count for `sibling-index()` / `sibling-count()`.
    var treeCount: CSSTreeCount = .root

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
        let reduced =
            CSSMathReduction.reduce(value, for: property, lengths: lengths, treeCount: treeCount)?.text
            ?? value
        let treeResolved = CSSMathReduction.replacingTreeCounting(in: reduced, with: treeCount)
        let schemeResolved = Self.replacingLightDark(in: treeResolved, isDark: isDark)
        guard CSSCascadedValue.mayContainSystemColor(property) else { return schemeResolved }
        return Self.replacingSystemColors(in: schemeResolved, isDark: isDark)
    }

    private static func isDependentColor(_ value: String) -> Bool {
        value.asciiLowercased.contains("currentcolor")
    }

    /// CSS Color 4 §9.2. In the `color` property `currentcolor` refers to the inherited color.
    static func color(_ value: String, inheriting parent: String?) -> String? {
        if value.asciiLowercased == "currentcolor" { return parent }
        // Inheritance precedes CSSOM rounding, including when the child mixes this color again.
        return computedCSSColor(value, elementColor: parent, number: CSSPropertyValue.serialize) ?? parent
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

    /// CSS Color 4 §6.2. Resolves standalone system color keywords for the element's used color scheme.
    static func replacingSystemColors(in value: String, isDark: Bool) -> String {
        guard CSSSystemColor.containsKeyword(in: value) else { return value }
        var result = ""
        result.reserveCapacity(value.count)
        var index = value.startIndex
        while index < value.endIndex {
            let character = value[index]
            if character == "\"" || character == "'" {
                let end = endOfString(value[index...])
                result += value[index..<end]
                index = end
                continue
            }
            if CSSSystemColor.isIdentByte(value.utf8[index]) {
                let start = index
                while index < value.endIndex, CSSSystemColor.isIdentByte(value.utf8[index]) {
                    index = value.index(after: index)
                }
                let token = value[start..<index]
                let lower = String(token).asciiLowercased
                if index < value.endIndex, value[index] == "(" {
                    if lower == "url", let close = matchingParen(in: value, from: index) {
                        let after = value.index(after: close)
                        result += value[start..<after]
                        index = after
                    } else {
                        result += token
                    }
                    continue
                }
                if let system = CSSSystemColor(rawValue: lower) {
                    result += serializedCSSColor(system.rgba(isDark: isDark))
                } else {
                    result += token
                }
                continue
            }
            result.append(character)
            index = value.index(after: index)
        }
        return result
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
    /// CSS Color Adjustment §2.2. The optional only keyword surrounds the list as a whole.
    static func normalizedColorScheme(_ input: String) -> String? {
        let tokens = CSSComponentScanner.splitTopLevelWhitespace(input)
        var schemes: [String] = []
        var only = false
        for (index, token) in tokens.enumerated() {
            guard let name = cssIdentifier(token)?.asciiLowercased else { return nil }
            switch name {
            case "normal":
                return tokens.count == 1 ? name : nil
            case "only":
                guard !only, index == 0 || index == tokens.count - 1 else { return nil }
                only = true
            case "dark", "light":
                schemes.append(name)
            default:
                guard name != "default", !cssWideKeywords.contains(name) else { return nil }
                schemes.append(token)
            }
        }
        guard !schemes.isEmpty else { return nil }
        if only { schemes.append("only") }
        return schemes.joined(separator: " ")
    }

    /// Whether one of the colors in a value is malformed. Other grammars than that of a single color
    /// are not checked.
    static func containsInvalidColor(_ value: String) -> Bool {
        let functions = [
            "rgb", "rgba", "hsl", "hsla", "hwb", "oklab", "oklch", "contrast-color", "light-dark",
        ]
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
