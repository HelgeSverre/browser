import Foundation

/// CSS Syntax §4.3.12. Consume only the number, leaving any dimension unit intact.
func numberPrefix(_ text: String) -> (value: Double, end: String.Index)? {
    var input = text.unicodeScalars[...]
    func consumeSign() {
        if input.first == "+" || input.first == "-" { input.removeFirst() }
    }
    func consumeDigits() -> Bool {
        let start = input.startIndex
        while let digit = input.first, "0"..."9" ~= digit { input.removeFirst() }
        return input.startIndex != start
    }

    consumeSign()
    let integer = consumeDigits()
    if input.first == "." {
        let point = input
        input.removeFirst()
        if !consumeDigits() { input = point }
    } else if !integer {
        return nil
    }
    if input.first == "e" || input.first == "E" {
        let exponent = input
        input.removeFirst()
        consumeSign()
        if !consumeDigits() { input = exponent }
    }
    guard let value = Double(text[..<input.startIndex]), value.isFinite else { return nil }
    return (value, input.startIndex)
}

package func cssNumber(_ text: String) -> Double? {
    guard let number = numberPrefix(text), number.end == text.endIndex else { return nil }
    return number.value
}

/// CSS Fonts §2.3. Keywords remain specified values until the cascade has
/// substituted variables. Computed widths are always percentages.
package enum CSSFontWidth {
    package static let normal = 100.0
    static let keywords: [String: Double] = [
        "ultra-condensed": 50, "extra-condensed": 62.5, "condensed": 75, "semi-condensed": 87.5,
        "normal": normal, "semi-expanded": 112.5, "expanded": 125, "extra-expanded": 150,
        "ultra-expanded": 200,
    ]

    static func number(_ input: String) -> Double? {
        if input.contains("(") { return calculation(input).map { max(0, $0) } }
        if let width = keywords[input.lowercased()] { return width }
        guard input.last == "%", let width = cssNumber(String(input.dropLast())), width >= 0 else {
            return nil
        }
        return width
    }

    static func specified(_ input: String) -> String? {
        if input.contains("(") {
            return calculation(input).map { "calc(" + CSSPropertyValue.serialize($0) + "%)" }
        }
        if keywords[input.lowercased()] != nil { return input.lowercased() }
        return number(input).map { CSSPropertyValue.serialize($0) + "%" }
    }

    private static func calculation(_ input: String) -> Double? {
        guard CSSPropertyValue.mathFunction(input) != nil else { return nil }
        return CSSLength.calculatedPercentage(input)
    }

    /// CSS Fonts §5.2 selects width before style and weight, searching
    /// toward narrower faces first through 100% and wider ones above it.
    package static func match(_ requested: Double, in ranges: [ClosedRange<Double>]) -> Double {
        func rank(_ width: Double) -> (Int, Double) {
            let preferred = requested <= normal ? width <= requested : width >= requested
            return (preferred ? 0 : 1, abs(requested - width))
        }
        return ranges.map { min($0.upperBound, max($0.lowerBound, requested)) }
            .min { rank($0) < rank($1) } ?? requested
    }

    static func computed(_ input: String?, inheriting inherited: String?) -> String {
        guard let input, input.lowercased() != "initial" else { return "100%" }
        if input == inherited { return input }
        guard let width = number(input) else { return inherited ?? "100%" }
        return CSSPropertyValue.serialize(width) + "%"
    }
}

package enum CSSFontWeight {
    package static let normal = 400.0
    private static let bold = 700.0

    static func number(_ input: String) -> Double? {
        guard let value = cssNumber(input), (1...1000).contains(value) else { return nil }
        return value
    }

    static func absolute(_ input: String) -> Double? {
        switch input.lowercased() {
        case "normal": return normal
        case "bold": return bold
        default: return number(input)
        }
    }

    /// CSS Fonts §2.2.1 uses the parent's computed weight before face selection.
    static func computed(_ input: String?, inheriting inherited: String?) -> String {
        guard let input else { return CSSPropertyValue.serialize(normal) }
        if input == inherited { return input }
        if let weight = absolute(input) { return CSSPropertyValue.serialize(weight) }
        let parent = inherited.flatMap(absolute) ?? normal
        let weight: Double =
            switch (input.lowercased(), parent) {
            case ("bolder", ..<350): normal
            case ("bolder", ..<550): bold
            case ("bolder", _): max(900, parent)
            case ("lighter", ..<550): min(100, parent)
            case ("lighter", ..<750): normal
            case ("lighter", _): bold
            case ("initial", _): normal
            // A value invalid after var() substitution inherits like unset.
            default: parent
            }
        return CSSPropertyValue.serialize(weight)
    }
}

/// Parses and serializes primitive specified values before CSSOM exposes them.
///
/// CSS property grammars are intentionally not all centralized here.  The
/// layout parser owns its richer grammars, while this layer covers the scalar
/// values whose grammar CSSOM can validate without depending on layout.
enum CSSPropertyValue {
    /// Returns a canonical spelling for a recognized primitive value.
    ///
    /// `nil` means that a property with a known primitive grammar rejected the
    /// value.  Values outside those grammars are preserved for the specialized
    /// parser that owns them.
    static func normalized(_ input: String, for name: String) -> String? {
        guard !input.isEmpty else { return nil }
        if input.contains("("), input.lowercased().contains("var(") { return input }
        if input.utf8.count <= 12, cssWideKeywords.contains(input.lowercased()) { return input.lowercased() }
        guard !input.utf8.contains(where: { $0 < 9 || $0 == 11 || (14...31).contains($0) || $0 == 127 })
        else { return nil }

        switch name {
        case "animation-duration", "animation-delay", "animation-iteration-count", "animation-name",
            "animation-direction", "animation-fill-mode", "animation-play-state", "animation-timing-function",
            "transition-property", "transition-duration", "transition-delay", "transition-timing-function",
            "transition-behavior":
            return MotionShorthand.validList(input, for: name) ? input : nil
        case "all":
            // Only CSS-wide keywords and pending substitutions (above) are valid.
            return nil
        case "overflow", "overflow-x", "overflow-y":
            let axes = splitWhitespace(input.lowercased())
            guard (1...(name == "overflow" ? 2 : 1)).contains(axes.count),
                axes.allSatisfy({ ["visible", "clip", "hidden", "auto", "scroll", "overlay"].contains($0) })
            else { return nil }
            let values = axes.map { $0 == "overlay" ? "auto" : $0 }
            return values.first == values.last ? values.first : values.joined(separator: " ")
        case "text-overflow":
            let keyword = input.lowercased()
            return keyword == "clip" || keyword == "ellipsis" ? keyword : nil
        case "float":
            let keyword = input.lowercased()
            return ["left", "right", "none", "inline-start", "inline-end"].contains(keyword) ? keyword : nil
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
        case "font-width":
            return CSSFontWidth.specified(input)
        case "font-weight":
            if ["normal", "bold", "bolder", "lighter"].contains(input.lowercased()) {
                return input.lowercased()
            }
            return CSSFontWeight.number(input).map(serialize)
        case "opacity":
            if input.contains("(") { return mathFunction(input) }
            guard let value = primitive(input), value.unit.isEmpty || value.unit == "%" else { return nil }
            return serialize(value.unit == "%" ? value.number / 100 : value.number)
        case "flex-grow", "flex-shrink":
            if input.contains("(") { return mathFunction(input) }
            guard let number = cssNumber(input), number >= 0 else { return nil }
            return serialize(number)
        case "line-height":
            if input.lowercased() == "normal" { return "normal" }
            return normalizedLengthPercentageOrNumber(input)
        case "width", "height", "min-width", "max-width", "min-height", "max-height",
            "top", "right", "bottom", "left", "margin-top", "margin-right", "margin-bottom",
            "margin-left", "padding-top", "padding-right", "padding-bottom", "padding-left",
            "inline-size", "block-size", "min-inline-size", "max-inline-size", "min-block-size",
            "max-block-size":
            let sizing = name.hasSuffix("width") || name.hasSuffix("height") || name.hasSuffix("-size")
            let allowsNegative = !sizing && !name.hasPrefix("padding")
            let keyword = input.lowercased()
            if keyword == "auto" && !name.hasPrefix("padding") && !name.hasPrefix("max-") { return keyword }
            if keyword == "none" && name.hasPrefix("max-") { return keyword }
            if sizing, ["min-content", "max-content", "fit-content", "stretch"].contains(keyword) {
                return keyword
            }
            if sizing && keyword.hasPrefix("fit-content(") && input.last == ")" { return input }
            if input.contains("(") { return mathFunction(input) }
            guard let value = primitive(input), allowsNegative || value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "color", "background-color", "border-top-color", "border-left-color", "border-right-color",
            "border-bottom-color", "outline-color", "caret-color":
            let lower = input.lowercased()
            if lower == "transparent" || lower == "currentcolor" || CSSNamedColors.rgb[lower] != nil {
                return lower
            }
            if name == "caret-color", lower == "auto" { return lower }
            return serializedCSSColor(input)
        case "clip-path":
            if input.lowercased() == "none" { return "none" }
            return CSSInsetClipPath(input) == nil ? nil : input
        case "object-position":
            return CSSPosition(splitWhitespace(input))?.text
        case "object-fit":
            let keyword = input.lowercased()
            return ["fill", "contain", "cover", "none", "scale-down"].contains(keyword) ? keyword : nil
        case "image-rendering":
            let keyword = cssUnescapeIdentifier(input)?.lowercased()
            let supported = [
                "auto", "smooth", "high-quality", "pixelated", "crisp-edges", "optimizespeed",
                "optimizequality",
            ]
            return keyword.flatMap { supported.contains($0) ? $0 : nil }
        case "background-image":
            return normalizedBackgroundImages(input)
        case "transform":
            return normalizedTransform(input)
        default:
            return input
        }
    }

    static let cssWideKeywords: Set<String> = [
        "inherit", "initial", "unset", "revert", "revert-layer",
    ]
    static let lengthUnits: Set<String> = [
        "cap", "ch", "cm", "cqb", "cqh", "cqi", "cqmax", "cqmin", "cqw", "dvb", "dvh", "dvi",
        "dvmax", "dvmin", "dvw", "em", "ex", "ic", "in", "lh", "lvb", "lvh", "lvi", "lvmax",
        "lvmin", "lvw", "mm", "pc", "pt", "px", "q",
        "rcap", "rch", "rem", "rex", "ric", "rlh", "svb", "svh", "svi", "svmax", "svmin", "svw",
        "vb", "vh", "vi", "vmax", "vmin", "vw",
    ]

    private static func normalizedInteger(_ input: String) -> String? {
        guard input.wholeMatch(of: /[+-]?[0-9]+/) != nil, let number = cssNumber(input) else { return nil }
        return serialize(number)
    }

    static func mathFunction(_ input: String) -> String? {
        guard let open = input.firstIndex(of: "("), input.last == ")",
            [
                "calc", "min", "max", "clamp", "round", "mod", "rem", "abs", "sign", "hypot", "pow", "sqrt",
                "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "log", "exp", "env",
            ].contains(input[..<open].lowercased()),
            matchingParen(in: input, from: open) == input.index(before: input.endIndex),
            !containsMalformedDecimal(input)
        else { return nil }
        return input
    }

    private static func normalizedLengthPercentageOrNumber(_ input: String) -> String? {
        if input.contains("(") { return mathFunction(input) }
        guard let value = primitive(input), value.number >= 0 else { return nil }
        if value.unit.isEmpty || value.unit == "%" || lengthUnits.contains(value.unit) {
            return serialize(value.number) + value.unit
        }
        return nil
    }

    private static func normalizedTransform(_ input: String) -> String? {
        if input.lowercased() == "none" { return "none" }
        var index = input.startIndex
        var found = false
        while index < input.endIndex {
            while index < input.endIndex,
                CharacterSet.cssWhitespace.contains(input[index].unicodeScalars.first!)
            { index = input.index(after: index) }
            let nameStart = index
            while index < input.endIndex,
                input[index].isLetter || input[index].isNumber || input[index] == "-"
            {
                index = input.index(after: index)
            }
            guard index > nameStart, index < input.endIndex, input[index] == "(" else { return nil }
            let name = input[nameStart..<index].lowercased()
            guard transformFunctions.contains(String(name)) else { return nil }
            guard let end = matchingParen(in: input, from: index) else { return nil }
            let body = String(input[input.index(after: index)..<end])
            guard !body.isEmpty, !containsMalformedDecimal(body) else { return nil }
            index = input.index(after: end)
            found = true
        }
        return found ? input : nil
    }

    private static let transformFunctions: Set<String> = [
        "matrix", "matrix3d", "perspective", "rotate", "rotate3d", "rotatex", "rotatey", "rotatez", "scale",
        "scale3d", "scalex", "scaley", "scalez", "skew", "skewx", "skewy", "translate", "translate3d",
        "translatex", "translatey", "translatez",
    ]

    private static func containsMalformedDecimal(_ input: String) -> Bool {
        input.contains(/[0-9]\.(?![0-9])/)
    }

    static func primitive(_ input: String) -> (number: Double, unit: String)? {
        guard let number = numberPrefix(input) else { return nil }
        return (number.value, input[number.end...].lowercased())
    }

    fileprivate static func serialize(_ number: Double) -> String {
        if let integer = Int(exactly: number) { return String(integer) }
        return String(format: "%.15g", locale: Locale(identifier: "en_US_POSIX"), number)
    }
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
