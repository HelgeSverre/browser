import CoreGraphics
import Foundation

/// A `@property` or `CSS.registerProperty()` custom property registration
/// (CSS Properties and Values API Level 1).
package struct PropertyRegistration: Sendable, Equatable {
    let syntax: PropertySyntax
    let inherits: Bool
    let initialValue: String?

    init?(syntax rawSyntax: String, inherits: Bool, initialValue rawInitial: String?) {
        guard let syntax = PropertySyntax(quoted: rawSyntax) else { return nil }
        self.init(parsedSyntax: syntax, inherits: inherits, initialValue: rawInitial)
    }

    package init?(unquotedSyntax rawSyntax: String, inherits: Bool, initialValue rawInitial: String?) {
        guard let syntax = PropertySyntax(unquoted: rawSyntax) else { return nil }
        self.init(parsedSyntax: syntax, inherits: inherits, initialValue: rawInitial)
    }

    private init?(parsedSyntax syntax: PropertySyntax, inherits: Bool, initialValue rawInitial: String?) {
        self.syntax = syntax
        self.inherits = inherits
        switch syntax {
        case .universal:
            if let rawInitial, !Self.hasValidUniversalValue(rawInitial) { return nil }
            initialValue = rawInitial
        case .typed:
            guard let rawInitial,
                let normalized = syntax.normalizedValue(rawInitial, computationallyIndependent: true)
            else { return nil }
            initialValue = normalized
        }
    }

    /// Validates a `<custom-property-name>` for `CSS.registerProperty()`.
    package static func isValidCustomPropertyName(_ name: String) -> Bool {
        guard name.hasPrefix("--"), name.count > 2 else { return false }
        return name.unicodeScalars.dropFirst(2).allSatisfy {
            $0 == "-" || $0 == "_" || $0.properties.isAlphabetic || ($0 >= "0" && $0 <= "9")
                || $0.value >= 0x80
        }
    }

    /// Validates that a universal (`"*"`) `initialValue` has balanced blocks
    /// and valid strings (no bad-string tokens or unmatched delimiters).
    package static func hasValidUniversalValue(_ raw: String) -> Bool {
        var brackets: [Character] = []
        var quote: Character?
        var inComment = false
        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inComment {
                if c == "*", i + 1 < chars.count, chars[i + 1] == "/" {
                    inComment = false
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if let q = quote {
                if c == "\\" {
                    i += 2
                    continue
                }
                if c == "\n" || c == "\r" || c == "\u{000C}" {
                    return false
                }
                if c == q { quote = nil }
                i += 1
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                inComment = true
                i += 2
                continue
            }
            if c == "\\" {
                i += 2
                continue
            }
            switch c {
            case "\"", "'":
                quote = c
            case "(": brackets.append(")")
            case "[": brackets.append("]")
            case "{": brackets.append("}")
            case ")", "]", "}":
                guard brackets.popLast() == c else { return false }
            default:
                break
            }
            i += 1
        }
        return quote == nil && brackets.isEmpty
    }

    func normalizedValue(_ raw: String, computationallyIndependent: Bool = false) -> String? {
        syntax.normalizedValue(raw, computationallyIndependent: computationallyIndependent)
    }

    /// Whether the computed value also needs the declaring element. Descendants and other properties
    /// then get the result. A value of the universal syntax keeps its tokens.
    func needsElement(_ value: String?) -> Bool {
        guard syntax != .universal, let value else { return false }
        return true
    }

    /// Computes a validated registered custom property value in the declaring element's context
    /// (CSS Properties and Values API Level 1 §4.2).
    func computedValue(_ raw: String, using element: CSSElementContext, elementColor: String?) -> String {
        syntax.computedValue(raw, using: element, elementColor: elementColor) ?? raw
    }
}

package enum PropertySyntax: Sendable, Equatable {
    case universal
    case typed([Component])

    package struct Component: Sendable, Equatable {
        package enum Multiplier: Sendable, Equatable {
            case single
            case spaceList
            case commaList
        }

        package enum Kind: Sendable, Equatable {
            case length
            case number
            case percentage
            case lengthPercentage
            case color
            case integer
            case angle
            case time
            case resolution
            case string
            case url
            case image
            case customIdent
            case transformFunction
            case transformList
            case literal(String)
        }

        let kind: Kind
        let multiplier: Multiplier
    }

    init?(quoted raw: String) {
        guard raw.count >= 2, let quote = raw.first, quote == "\"" || quote == "'", raw.last == quote else {
            return nil
        }
        self.init(unquoted: String(raw.dropFirst().dropLast()))
    }

    package init?(unquoted raw: String) {
        let inner = raw.trimmingCharacters(in: .cssWhitespace)
        guard !inner.isEmpty else { return nil }
        if inner == "*" {
            self = .universal
            return
        }
        var components: [Component] = []
        for part in inner.split(separator: "|", omittingEmptySubsequences: false) {
            guard let component = Self.parseComponent(String(part)) else { return nil }
            components.append(component)
        }
        guard !components.isEmpty else { return nil }
        self = .typed(components)
    }

    func normalizedValue(_ raw: String, computationallyIndependent: Bool) -> String? {
        switch self {
        case .universal:
            return raw
        case .typed(let components):
            let trimmed = raw.trimmingCharacters(in: .cssWhitespace)
            guard !trimmed.isEmpty,
                !CSSPropertyValue.cssWideKeywords.contains(trimmed.lowercased()),
                !trimmed.lowercased().contains("var(")
            else { return nil }
            for component in components {
                if let normalized = component.normalizedValue(
                    trimmed,
                    computationallyIndependent: computationallyIndependent
                ) {
                    return normalized
                }
            }
            return nil
        }
    }

    func computedValue(_ raw: String, using element: CSSElementContext, elementColor: String?) -> String? {
        switch self {
        case .universal:
            return raw
        case .typed(let components):
            let trimmed = raw.trimmingCharacters(in: .cssWhitespace)
            for component in components
            where component.normalizedValue(trimmed, computationallyIndependent: false) != nil {
                return component.computedValue(trimmed, using: element, elementColor: elementColor)
            }
            return nil
        }
    }

    private static func parseComponent(_ raw: String) -> Component? {
        var text = raw.trimmingCharacters(in: .cssWhitespace)
        guard !text.isEmpty else { return nil }
        let multiplier: Component.Multiplier
        if text.hasSuffix("+") {
            multiplier = .spaceList
            text.removeLast()
        } else if text.hasSuffix("#") {
            multiplier = .commaList
            text.removeLast()
        } else {
            multiplier = .single
        }
        guard !text.isEmpty, text.rangeOfCharacter(from: .cssWhitespace) == nil else { return nil }
        let kind: Component.Kind
        if text.hasPrefix("<"), text.hasSuffix(">") {
            switch text {
            case "<length>": kind = .length
            case "<number>": kind = .number
            case "<percentage>": kind = .percentage
            case "<length-percentage>": kind = .lengthPercentage
            case "<color>": kind = .color
            case "<integer>": kind = .integer
            case "<angle>": kind = .angle
            case "<time>": kind = .time
            case "<resolution>": kind = .resolution
            case "<string>": kind = .string
            case "<url>": kind = .url
            case "<image>": kind = .image
            case "<custom-ident>": kind = .customIdent
            case "<transform-function>": kind = .transformFunction
            case "<transform-list>":
                guard multiplier == .single else { return nil }
                kind = .transformList
            default:
                return nil
            }
        } else if Self.isCustomIdent(text) {
            kind = .literal(text)
        } else {
            return nil
        }
        return Component(kind: kind, multiplier: multiplier)
    }

    static func isCustomIdent(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard !text.isEmpty,
            lower != "default",
            !CSSPropertyValue.cssWideKeywords.contains(lower),
            let first = text.unicodeScalars.first
        else { return false }
        if first == "-" {
            guard text.count > 1 else { return false }
            let second = text.unicodeScalars[text.unicodeScalars.index(after: text.unicodeScalars.startIndex)]
            guard second == "-" || second == "_" || second.properties.isAlphabetic || second.value >= 0x80
            else { return false }
        } else if first != "_" && !first.properties.isAlphabetic && first.value < 0x80 {
            return false
        }
        return text.unicodeScalars.allSatisfy {
            $0 == "-" || $0 == "_" || $0.properties.isAlphabetic || ($0 >= "0" && $0 <= "9")
                || $0.value >= 0x80
        }
    }
}

extension PropertySyntax.Component {
    func normalizedValue(_ text: String, computationallyIndependent: Bool) -> String? {
        switch multiplier {
        case .single:
            return normalizeSingle(text, computationallyIndependent: computationallyIndependent)
        case .spaceList:
            let parts = CSSComponentScanner.splitWhitespace(text)
            guard !parts.isEmpty else { return nil }
            var normalized: [String] = []
            normalized.reserveCapacity(parts.count)
            for part in parts {
                guard
                    let value = normalizeSingle(part, computationallyIndependent: computationallyIndependent)
                else { return nil }
                normalized.append(value)
            }
            return normalized.joined(separator: " ")
        case .commaList:
            let parts = CSSComponentScanner.splitTopLevel(text, separator: ",")
            guard !parts.isEmpty else { return nil }
            var normalized: [String] = []
            normalized.reserveCapacity(parts.count)
            for part in parts {
                let item = part.trimmingCharacters(in: .cssWhitespace)
                guard !item.isEmpty,
                    let value = normalizeSingle(item, computationallyIndependent: computationallyIndependent)
                else { return nil }
                normalized.append(value)
            }
            return normalized.joined(separator: ", ")
        }
    }

    private func normalizeSingle(_ text: String, computationallyIndependent: Bool) -> String? {
        if CSSPropertyValue.mathFunction(text) != nil, numericSyntax {
            return computedNumber(text, independent: computationallyIndependent)
        }
        switch kind {
        case .length:
            return normalizeLength(text, computationallyIndependent: computationallyIndependent)
        case .percentage:
            return normalizePercentage(text)
        case .lengthPercentage:
            return normalizeLength(text, computationallyIndependent: computationallyIndependent)
                ?? normalizePercentage(text)
                ?? normalizeLengthPercentageCalculation(
                    text,
                    computationallyIndependent: computationallyIndependent
                )
        case .number:
            return cssNumber(text).map { CSSPropertyValue.serialize($0) }
        case .integer:
            guard text.wholeMatch(of: /[+-]?[0-9]+/) != nil,
                let number = cssNumber(text)
            else { return nil }
            return CSSPropertyValue.serialize(number)
        case .angle:
            if computationallyIndependent, let degrees = cssRawAngle(text) {
                return CSSPropertyValue.serialize(degrees) + "deg"
            }
            guard let parsed = CSSPropertyValue.primitive(text), parsed.number.isFinite else { return nil }
            if parsed.unit.isEmpty && parsed.number == 0 { return "0deg" }
            guard ["deg", "rad", "grad", "turn"].contains(parsed.unit) else { return nil }
            return CSSPropertyValue.serialize(parsed.number) + parsed.unit
        case .time:
            guard let parsed = CSSPropertyValue.primitive(text), parsed.number.isFinite,
                ["s", "ms"].contains(parsed.unit)
            else { return nil }
            if computationallyIndependent, parsed.unit == "ms" {
                return CSSPropertyValue.serialize(parsed.number / 1000) + "s"
            }
            return CSSPropertyValue.serialize(parsed.number) + parsed.unit
        case .resolution:
            guard let parsed = CSSPropertyValue.primitive(text), parsed.number.isFinite, parsed.number >= 0,
                ["dpi", "dpcm", "dppx", "x"].contains(parsed.unit)
            else { return nil }
            return CSSPropertyValue.serialize(parsed.number) + parsed.unit
        case .color:
            if text.lowercased() == "currentcolor" { return "currentcolor" }
            guard isCSSColor(text) else { return nil }
            if computationallyIndependent,
                !CSSSystemColors.containsKeyword(in: text),
                !text.containsFunction({ $0 == "light-dark" }),
                !text.asciiLowercased.contains("currentcolor"),
                let rgba = parseColor(text)
            {
                return serializedCSSColor(rgba)
            }
            return text
        case .string:
            guard text.count >= 2, let quote = text.first, quote == "\"" || quote == "'", text.last == quote
            else { return nil }
            return text
        case .url:
            return isURLFunction(text) ? text : nil
        case .image:
            return isURLFunction(text) || isGradientFunction(text) ? text : nil
        case .customIdent:
            return PropertySyntax.isCustomIdent(text) ? text : nil
        case .literal(let keyword):
            return text == keyword ? text : nil
        case .transformFunction, .transformList:
            guard let computed = transform(text, independent: computationallyIndependent) else { return nil }
            return computationallyIndependent ? computed : text
        }
    }

    private var numericSyntax: Bool {
        switch kind {
        case .number, .integer, .angle, .time, .resolution: true
        default: false
        }
    }

    private func computedNumber(
        _ text: String,
        independent: Bool = false,
        context: CSSMathContext = CSSMathContext()
    ) -> String? {
        guard let value = context.evaluate(text) else { return nil }
        let usesTree = value.isTreeDependent || CSSMathReduction.containsTreeCountingFunction(text)
        let result: String?
        switch kind {
        case .number: result = value.value(as: nil).map { CSSPropertyValue.serialize($0) }
        case .integer: result = value.value(as: nil).map { String(CSSMathValue.integer($0)) }
        case .angle: result = value.value(as: .angle).map { CSSPropertyValue.serialize($0) + "deg" }
        case .time: result = value.value(as: .time).map { CSSPropertyValue.serialize($0) + "s" }
        case .resolution:
            result = value.value(as: .resolution).map { CSSPropertyValue.serialize(max(0, $0)) + "dppx" }
        default: return nil
        }
        guard let result else { return nil }
        if context.treeCount == nil && (value.isRelative || usesTree) {
            return independent ? nil : text
        }
        return result
    }

    private func transform(
        _ text: String,
        independent: Bool = false,
        context: CSSMathContext = CSSMathContext()
    ) -> String? {
        if independent && CSSMathReduction.containsTreeCountingFunction(text) { return nil }
        var functions: [String] = []
        let valid = CSSPropertyValue.visitTransforms(text) { name, body in
            if kind == .transformFunction && !functions.isEmpty { return false }
            var arguments: [String] = []
            for part in CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true) {
                let argument = part.trimmingCSSWhitespace()
                if name == "perspective" && argument.asciiLowercased == "none" {
                    arguments.append("none")
                    continue
                }
                if let value = context.evaluate(argument) {
                    if independent && (value.isRelative || value.isTreeDependent) { return false }
                    let unit: String
                    if value.type.matches(.length) {
                        unit = "px"
                    } else if value.type.matches(.angle) {
                        unit = "deg"
                    } else if value.type.matches(.percent) {
                        unit = "%"
                    } else if value.type.matches(nil) {
                        unit = ""
                    } else {
                        return false
                    }
                    arguments.append(CSSPropertyValue.serialize(value.number) + unit)
                } else {
                    // A translation containing both lengths and percentages still needs its reference box.
                    guard
                        normalizeLengthPercentageCalculation(
                            argument,
                            computationallyIndependent: independent
                        ) != nil
                    else { return false }
                    let resolved = CSSMathReduction.replacingTreeCounting(
                        in: argument,
                        with: context.treeCount ?? .root
                    )
                    arguments.append(
                        CSSMathReduction.simplifySpecified(
                            absolutizeLengthTokens(in: resolved, lengths: context.lengths)
                        )
                    )
                }
            }
            let function =
                ["x", "y", "z"].contains(String(name.suffix(1))) && name != "matrix"
                ? String(name.dropLast()) + name.suffix(1).uppercased() : name
            functions.append(function + "(" + arguments.joined(separator: ", ") + ")")
            return true
        }
        guard valid else { return nil }
        // Validate arity and argument types with a placeholder basis. Keep the actual percentages.
        let result = functions.joined(separator: " ")
        guard
            AbsoluteTransformList(
                result,
                length: { argument, axis in
                    if axis == .z && argument.contains("%") { return nil }
                    return context.lengths.resolve(argument, basis: 100)
                }
            ) != nil
        else { return nil }
        return result
    }

    private func normalizeLength(_ text: String, computationallyIndependent: Bool) -> String? {
        if let parsed = CSSPropertyValue.primitive(text), parsed.number.isFinite {
            if parsed.unit.isEmpty {
                return parsed.number == 0 ? "0px" : nil
            }
            if computationallyIndependent {
                guard Self.absoluteLengthUnits.contains(parsed.unit) else { return nil }
                if case .length(let px) = CSSLength.absoluteValue(text) {
                    return CSSPropertyValue.serialize(px) + "px"
                }
                return nil
            }
            guard CSSPropertyValue.lengthUnits.contains(parsed.unit) else { return nil }
            return CSSPropertyValue.serialize(parsed.number) + parsed.unit
        }
        guard CSSPropertyValue.mathFunction(text) != nil else { return nil }
        if computationallyIndependent {
            guard case .length(let px) = CSSLength.absoluteValue(text) else { return nil }
            return CSSPropertyValue.serialize(px) + "px"
        }
        return CSSMathContext().evaluate(text)?.value(as: .length) == nil ? nil : text
    }

    private func normalizePercentage(_ text: String) -> String? {
        if let parsed = CSSPropertyValue.primitive(text), parsed.number.isFinite, parsed.unit == "%" {
            return CSSPropertyValue.serialize(parsed.number) + "%"
        }
        return CSSLength.calculatedPercentage(text).map { CSSPropertyValue.serialize($0) + "%" }
    }

    private func normalizeLengthPercentageCalculation(_ text: String, computationallyIndependent: Bool)
        -> String?
    {
        guard CSSPropertyValue.mathFunction(text) != nil else { return nil }
        if computationallyIndependent {
            guard let value = CSSMathContext(percentageBasis: 100).evaluate(text), !value.isRelative else {
                return nil
            }
            return value.value(as: .length) == nil ? nil : text
        }
        return CSSLength.acceptsCalculation(text) ? text : nil
    }

    private func isURLFunction(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard lower.hasPrefix("url("), text.last == ")",
            let open = text.firstIndex(of: "("),
            matchingParen(in: text, from: open) == text.index(before: text.endIndex)
        else { return false }
        return true
    }

    private func isGradientFunction(_ text: String) -> Bool {
        guard let open = text.firstIndex(of: "("), text.last == ")",
            matchingParen(in: text, from: open) == text.index(before: text.endIndex)
        else { return false }
        let name = text[..<open].lowercased()
        return [
            "linear-gradient", "radial-gradient", "conic-gradient",
            "repeating-linear-gradient", "repeating-radial-gradient", "repeating-conic-gradient",
        ].contains(name)
    }

    private static let absoluteLengthUnits: Set<String> = ["px", "in", "cm", "mm", "q", "pt", "pc"]

    func computedValue(_ text: String, using element: CSSElementContext, elementColor: String?) -> String {
        switch multiplier {
        case .single:
            return computeSingle(text, using: element, elementColor: elementColor)
        case .spaceList:
            return CSSComponentScanner.splitWhitespace(text).map {
                computeSingle($0, using: element, elementColor: elementColor)
            }.joined(separator: " ")
        case .commaList:
            return CSSComponentScanner.splitTopLevel(text, separator: ",").map {
                computeSingle(
                    $0.trimmingCharacters(in: .cssWhitespace),
                    using: element,
                    elementColor: elementColor
                )
            }.joined(separator: ", ")
        }
    }

    private func computeSingle(
        _ text: String,
        using element: CSSElementContext,
        elementColor: String?
    ) -> String {
        switch kind {
        case .length:
            return computeLength(text, lengths: element.lengths) ?? text
        case .lengthPercentage:
            if let length = computeLength(text, lengths: element.lengths) { return length }
            if let pct = normalizePercentage(text) { return pct }
            if CSSPropertyValue.mathFunction(text) != nil {
                let absolutized = absolutizeLengthTokens(in: text, lengths: element.lengths)
                return CSSMathReduction.simplifySpecified(absolutized)
            }
            return text
        case .number, .integer, .angle, .time, .resolution:
            let context = CSSMathContext(lengths: element.lengths, treeCount: element.treeCount)
            return computedNumber(text, context: context) ?? text
        case .transformFunction, .transformList:
            let context = CSSMathContext(lengths: element.lengths, treeCount: element.treeCount)
            return transform(text, context: context) ?? text
        case .color:
            let scheme = CSSElementContext.replacingSystemColors(
                in: CSSElementContext.replacingLightDark(in: text, isDark: element.isDark),
                isDark: element.isDark
            )
            let base = elementColor.flatMap(parseColor) ?? SIMD4<Float>(0, 0, 0, 1)
            let parser = ColorParser(currentColor: base, isDark: element.isDark)
            let input = scheme.trimmingCharacters(in: .cssWhitespace).lowercased()
            guard let rgba = parser.color(input) else { return scheme }
            return serializedCSSColor(rgba)
        default:
            return text
        }
    }

    private func computeLength(_ text: String, lengths: CSSLength) -> String? {
        if let parsed = CSSPropertyValue.primitive(text), parsed.number.isFinite {
            if parsed.unit.isEmpty { return parsed.number == 0 ? "0px" : nil }
            guard CSSPropertyValue.lengthUnits.contains(parsed.unit),
                let px = lengths.resolve(text, basis: 0)
            else { return nil }
            return CSSPropertyValue.serialize(px) + "px"
        }
        guard CSSPropertyValue.mathFunction(text) != nil,
            let px = CSSMathContext(lengths: lengths, percentageBasis: nil).evaluate(text)?.value(as: .length)
        else { return nil }
        return CSSPropertyValue.serialize(px) + "px"
    }

    /// Replaces relative/physical length tokens inside mixed math functions (such as `calc(2em + 10%)`)
    /// with resolved `px` values while preserving percentages and operators.
    private func absolutizeLengthTokens(in text: String, lengths: CSSLength) -> String {
        let bytes = Array(text.utf8)
        var output = ""
        output.reserveCapacity(text.count)
        var index = 0
        func isIdentBase(_ b: UInt8) -> Bool {
            (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x30 && b <= 0x39) || b == 0x5F
        }
        while index < bytes.count {
            let byte = bytes[index]
            let prevIsIdent =
                index > 0
                && {
                    let p = bytes[index - 1]
                    if isIdentBase(p) { return true }
                    // Treat '-' as an identifier continuation only when preceded by an identifier byte or '-'.
                    return p == 0x2D && index > 1
                        && (isIdentBase(bytes[index - 2]) || bytes[index - 2] == 0x2D)
                }()
            let startsNumber =
                (byte >= 0x30 && byte <= 0x39)
                || (byte == 0x2E && index + 1 < bytes.count && bytes[index + 1] >= 0x30
                    && bytes[index + 1] <= 0x39)
            if !prevIsIdent && startsNumber {
                var numEnd = index
                var seenDot = false
                while numEnd < bytes.count {
                    let b = bytes[numEnd]
                    if b >= 0x30 && b <= 0x39 {
                        numEnd += 1
                    } else if b == 0x2E && !seenDot {
                        seenDot = true
                        numEnd += 1
                    } else {
                        break
                    }
                }
                var unitEnd = numEnd
                while unitEnd < bytes.count {
                    let b = bytes[unitEnd]
                    if (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) {
                        unitEnd += 1
                    } else {
                        break
                    }
                }
                if unitEnd > numEnd {
                    let unit = String(decoding: bytes[numEnd..<unitEnd], as: UTF8.self).asciiLowercased
                    let token = String(decoding: bytes[index..<unitEnd], as: UTF8.self)
                    if CSSPropertyValue.lengthUnits.contains(unit),
                        let px = lengths.resolve(token, basis: 0)
                    {
                        output += CSSPropertyValue.serialize(px) + "px"
                        index = unitEnd
                        continue
                    }
                }
            }
            output.unicodeScalars.append(UnicodeScalar(byte))
            index += 1
        }
        return output
    }
}
