import Foundation

/// CSS Syntax §4.3.12. Swift floating-point initializers also accept non-CSS spellings.
package func cssNumber(_ text: String) -> Double? {
    guard text.wholeMatch(of: /[+-]?(?:[0-9]*\.)?[0-9]+(?:[eE][+-]?[0-9]+)?/) != nil,
        let value = Double(text), value.isFinite
    else { return nil }
    return value
}

/// Parses and serializes primitive specified values before CSSOM exposes them.
///
/// CSS property grammars are intentionally not all centralized here.  The
/// layout parser owns its richer grammars, while this layer covers the scalar
/// values whose grammar CSSOM can validate without depending on layout.
package enum CSSPropertyValue {
    /// Returns a canonical spelling for a recognized primitive value.
    ///
    /// `nil` means that a property with a known primitive grammar rejected the
    /// value.  Values outside those grammars are preserved for the specialized
    /// parser that owns them.
    package static func normalized(_ value: String, for property: String) -> String? {
        let input = value.trimmingCharacters(in: .cssWhitespace)
        guard !input.isEmpty else { return nil }
        let name = property.hasPrefix("--") ? property : property.lowercased()
        guard !name.hasPrefix("--"), !input.lowercased().contains("var(") else { return input }
        if cssWideKeywords.contains(input.lowercased()) { return input.lowercased() }

        switch name {
        case "z-index":
            if input.lowercased() == "auto" { return "auto" }
            return normalizedInteger(input)
        case "order":
            return normalizedInteger(input)
        case "column-count":
            if input.lowercased() == "auto" { return "auto" }
            guard let count = normalizedInteger(input), count != "0", !count.hasPrefix("-") else {
                return nil
            }
            return count
        case "font-weight":
            if ["normal", "bold", "bolder", "lighter"].contains(input.lowercased()) {
                return input.lowercased()
            }
            return normalizedBoundedNumber(input, minimum: 1, maximum: 1000)
        case "opacity", "flex-grow", "flex-shrink":
            return normalizedNumberOrPercentage(input)
        case "line-height":
            if input.lowercased() == "normal" { return "normal" }
            return normalizedLengthPercentageOrNumber(input)
        case "width", "height", "min-width", "max-width", "min-height", "max-height",
            "top", "right", "bottom", "left", "margin-top", "margin-right", "margin-bottom",
            "margin-left", "padding-top", "padding-right", "padding-bottom", "padding-left",
            "inline-size", "block-size", "min-inline-size", "max-inline-size", "min-block-size",
            "max-block-size":
            if ["auto", "min-content", "max-content", "fit-content", "stretch"].contains(input.lowercased()) {
                return input.lowercased()
            }
            return normalizedLengthOrPercentage(input)
        case "color", "background-color", "border-color", "outline-color", "caret-color":
            return normalizedColor(input)
        case "transform":
            return normalizedTransform(input)
        default:
            return input
        }
    }

    private static let cssWideKeywords: Set<String> = [
        "inherit", "initial", "unset", "revert", "revert-layer",
    ]
    private static let lengthUnits: Set<String> = [
        "cap", "ch", "cm", "cqb", "cqh", "cqi", "cqmax", "cqmin", "cqw", "dvb", "dvh", "dvi",
        "dvmax", "dvmin", "dvw", "em", "ex", "ic", "in", "lh", "lvb", "lvh", "lvi", "lvmax",
        "lvmin", "lvw", "mm", "pc", "pt", "px", "qb", "qh", "qi", "q", "qmax", "qmin", "qw",
        "rcap", "rch", "rem", "rex", "ric", "rlh", "svb", "svh", "svi", "svmax", "svmin", "svw",
        "vb", "vh", "vi", "vmax", "vmin", "vw",
    ]
    private static let angleUnits: Set<String> = ["deg", "grad", "rad", "turn"]

    private static func normalizedInteger(_ input: String) -> String? {
        guard let number = cssNumber(input), number.rounded(.towardZero) == number else { return nil }
        return serialize(number)
    }

    private static func normalizedNumberOrPercentage(_ input: String) -> String? {
        if input.contains("(") { return containsMalformedDecimal(input) ? nil : input }
        guard let value = primitive(input), value.unit.isEmpty || value.unit == "%" else { return nil }
        return serialize(value.number) + value.unit
    }

    private static func normalizedLengthPercentageOrNumber(_ input: String) -> String? {
        if input.contains("(") { return containsMalformedDecimal(input) ? nil : input }
        guard let value = primitive(input) else { return nil }
        if value.unit.isEmpty || value.unit == "%" || lengthUnits.contains(value.unit) {
            return serialize(value.number) + value.unit
        }
        return nil
    }

    private static func normalizedLengthOrPercentage(_ input: String) -> String? {
        if input.contains("(") { return containsMalformedDecimal(input) ? nil : input }
        guard let value = primitive(input) else { return nil }
        if value.unit == "%" || lengthUnits.contains(value.unit) || (value.number == 0 && value.unit.isEmpty)
        {
            return serialize(value.number) + value.unit
        }
        return nil
    }

    private static func normalizedColor(_ input: String) -> String? {
        let lower = input.lowercased()
        if lower == "transparent" || lower == "currentcolor" || CSSNamedColors.rgb[lower] != nil {
            return lower
        }
        if isHexColor(lower) { return lower }

        guard let open = lower.firstIndex(of: "("), lower.last == ")", open != lower.startIndex else {
            return nil
        }
        let function = String(lower[..<open])
        let body = lower[lower.index(after: open)..<lower.index(before: lower.endIndex)]
        guard !body.contains("(") && !body.contains(")") else { return nil }
        let parts =
            body
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "/", with: " / ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        let slash = parts.firstIndex(of: "/")
        var components = slash.map { Array(parts[..<$0]) } ?? parts
        var alpha = slash.map { Array(parts[($0 + 1)...]) } ?? []
        if body.contains(",") {
            guard slash == nil, !body.contains("/") else { return nil }
            let commaSeparated = body.split(separator: ",", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: .cssWhitespace)
            }
            guard (3...4).contains(commaSeparated.count), !commaSeparated.contains(where: \.isEmpty) else {
                return nil
            }
            components = Array(commaSeparated.prefix(3))
            alpha = commaSeparated.count == 4 ? [commaSeparated[3]] : []
        }
        switch function {
        case "rgb", "rgba":
            guard components.count == 3, alpha.count <= 1,
                components.allSatisfy({ normalizedNumberOrPercentage($0) != nil }),
                alpha.allSatisfy({ normalizedNumberOrPercentage($0) != nil })
            else { return nil }
        case "hsl", "hsla", "hwb":
            guard components.count == 3, alpha.count <= 1,
                normalizedAngle(components[0]) != nil,
                components.dropFirst().allSatisfy({ normalizedPercentage($0) != nil }),
                alpha.allSatisfy({ normalizedNumberOrPercentage($0) != nil })
            else { return nil }
        default:
            return nil
        }
        return input
    }

    private static func normalizedTransform(_ input: String) -> String? {
        if input.lowercased() == "none" { return "none" }
        var index = input.startIndex
        var found = false
        while index < input.endIndex {
            while index < input.endIndex, input[index].isWhitespace { index = input.index(after: index) }
            let nameStart = index
            while index < input.endIndex, input[index].isLetter || input[index] == "-" {
                index = input.index(after: index)
            }
            guard index > nameStart, index < input.endIndex, input[index] == "(" else { return nil }
            let name = input[nameStart..<index].lowercased()
            guard transformFunctions.contains(String(name)) else { return nil }
            index = input.index(after: index)
            let bodyStart = index
            var depth = 1
            while index < input.endIndex, depth > 0 {
                if input[index] == "(" { depth += 1 }
                if input[index] == ")" { depth -= 1 }
                index = input.index(after: index)
            }
            guard depth == 0 else { return nil }
            let body = String(input[bodyStart..<input.index(before: index)])
            guard !containsMalformedDecimal(body) else { return nil }
            found = true
        }
        return found ? input : nil
    }

    private static let transformFunctions: Set<String> = [
        "matrix", "matrix3d", "perspective", "rotate", "rotate3d", "rotatex", "rotatey", "rotatez", "scale",
        "scale3d", "scalex", "scaley", "scalez", "skew", "skewx", "skewy", "translate", "translate3d",
        "translatex", "translatey", "translatez",
    ]

    private static func normalizedAngle(_ input: String) -> String? {
        guard let value = primitive(input), value.unit.isEmpty || angleUnits.contains(value.unit) else {
            return nil
        }
        return serialize(value.number) + value.unit
    }

    private static func normalizedPercentage(_ input: String) -> String? {
        guard let value = primitive(input), value.unit == "%" else { return nil }
        return serialize(value.number) + "%"
    }

    private static func normalizedBoundedNumber(_ input: String, minimum: Double, maximum: Double) -> String?
    {
        guard let number = cssNumber(input), (minimum...maximum).contains(number) else { return nil }
        return serialize(number)
    }

    private static func isHexColor(_ input: String) -> Bool {
        guard input.first == "#", [4, 5, 7, 9].contains(input.count) else { return false }
        return input.dropFirst().allSatisfy { $0.isHexDigit }
    }

    private static func containsMalformedDecimal(_ input: String) -> Bool {
        let characters = Array(input)
        var index = 0
        while index < characters.count {
            guard characters[index].isASCIIDigit else {
                index += 1
                continue
            }
            while index < characters.count, characters[index].isASCIIDigit { index += 1 }
            guard index + 1 < characters.count, characters[index] == ".", characters[index + 1].isASCII else {
                continue
            }
            if characters[index + 1].isASCIIDigit { continue }
            return true
        }
        return false
    }

    private static func primitive(_ input: String) -> (number: Double, unit: String)? {
        let characters = Array(input)
        guard !characters.isEmpty, characters.count <= 256 else { return nil }
        var index = 0
        if characters[index] == "+" || characters[index] == "-" { index += 1 }
        let integerStart = index
        while index < characters.count, characters[index].isASCIIDigit { index += 1 }
        let hasInteger = index > integerStart
        if index + 1 < characters.count, characters[index] == ".", characters[index + 1].isASCIIDigit {
            index += 1
            while index < characters.count, characters[index].isASCIIDigit { index += 1 }
        } else if !hasInteger {
            return nil
        }
        if index < characters.count, characters[index] == "e" || characters[index] == "E" {
            let exponentStart = index
            index += 1
            if index < characters.count, characters[index] == "+" || characters[index] == "-" { index += 1 }
            let digits = index
            while index < characters.count, characters[index].isASCIIDigit { index += 1 }
            if index == digits { index = exponentStart }
        }
        let number = String(characters[..<index])
        guard let value = cssNumber(number) else { return nil }
        let unit = String(characters[index...]).lowercased()
        guard unit == "%" || unit.allSatisfy(\.isASCIIAlpha) else { return nil }
        return (value, unit)
    }

    private static func serialize(_ number: Double) -> String {
        guard number != 0 else { return "0" }
        return String(format: "%.15g", locale: Locale(identifier: "en_US_POSIX"), number)
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
    fileprivate var isASCIIAlpha: Bool { isASCII && isLetter }
}

/// Return normalized degrees. Hue values also accept unitless numbers.
package func cssAngle(_ text: String, allowingUnitless: Bool = false) -> Double? {
    let lower = text.lowercased()
    let multipliers: [(String, Double)] = [("deg", 1), ("grad", 0.9), ("turn", 360), ("rad", 180 / .pi)]
    let degrees: Double
    if let (unit, multiplier) = multipliers.first(where: { lower.hasSuffix($0.0) }) {
        guard let value = cssNumber(String(lower.dropLast(unit.count))) else { return nil }
        degrees = value * multiplier
    } else {
        guard let value = cssNumber(lower), allowingUnitless || value == 0 else { return nil }
        degrees = value
    }
    guard degrees.isFinite else { return nil }
    let result = degrees.truncatingRemainder(dividingBy: 360)
    return result < 0 ? result + 360 : result
}

/// CSS Sizing 4 §4.1. A degenerate fraction is valid, but behaves like auto.
package enum CSSAspectRatio {
    case auto(fallback: Double? = nil)
    case ratio(Double)

    package init?(_ text: String) {
        var tokens = text.split(whereSeparator: \.isWhitespace)[...]
        let leadingAuto = tokens.first?.lowercased() == "auto"
        let automatic = leadingAuto || tokens.last?.lowercased() == "auto"
        if automatic {
            if leadingAuto { tokens.removeFirst() } else { tokens.removeLast() }
            if tokens.isEmpty {
                self = .auto()
                return
            }
        }
        guard !tokens.isEmpty else { return nil }
        let parts = tokens.joined(separator: " ").split(
            separator: "/",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard let width = cssNumber(parts[0].trimmingCharacters(in: .whitespaces)), width >= 0,
            let height = parts.count == 2 ? cssNumber(parts[1].trimmingCharacters(in: .whitespaces)) : 1,
            height >= 0
        else { return nil }
        let ratio = width / height
        if !ratio.isFinite || ratio <= 0 {
            self = .auto()
        } else {
            self = automatic ? .auto(fallback: ratio) : .ratio(ratio)
        }
    }
}
