import CSS
import CoreGraphics
import Foundation
import Graphics

/// HTML's dimension microsyntax consumes an initial unsigned decimal. A
/// percent sign immediately after that number changes its unit.
enum DimensionHint {
    case length(Double)
    case percentage(Double)

    init?(html text: String) {
        guard let match = text.prefixMatch(of: /[\x09\x0A\x0C\x0D\x20]*([0-9]+(?:\.[0-9]*)?)(%?)/),
            let value = Double(match.1), value.isFinite
        else { return nil }
        self = match.2.isEmpty ? .length(value) : .percentage(value)
    }

    func resolved(against basis: Double, percentagesAreAuto: Bool = false) -> Double? {
        let result: Double
        switch self {
        case .length(let value): result = value
        case .percentage(let percent):
            guard !percentagesAreAuto else { return nil }
            result = basis * percent / 100
        }
        return min(33_554_431, result).layoutUnit()
    }
}

/// Resolves the CSS `<length-percentage>` values used during layout.
///
/// The parser deliberately produces `nil` for a value whose type cannot be
/// used as a length. This keeps invalid declarations out of the layout code.
struct CSSLength {
    let fontSize: Double
    let viewport: CGSize
    var rootFontSize: Double = 16
    var zeroAdvance: Double? = nil

    enum Value: Equatable {
        case number(Double)
        case length(Double)

        var rawValue: Double {
            switch self {
            case .number(let value), .length(let value): return value
            }
        }
    }

    func resolve(_ value: String, basis: Double) -> Double? {
        switch evaluate(value, basis: basis) {
        case .length(let length): return min(33_554_431, max(-33_554_431, length))
        case .number(0): return 0
        default: return nil
        }
    }

    /// Preserve a number-valued calculation for properties such as line-height.
    func evaluate(_ value: String, basis: Double) -> Value? {
        guard !value.isEmpty, value.utf8.count <= 65_536 else { return nil }
        var parser = LengthExpressionParser(
            value,
            fontSize: fontSize,
            rootFontSize: rootFontSize,
            zeroAdvance: zeroAdvance,
            viewport: viewport,
            percentageBasis: basis
        )
        guard let result = parser.parse(), result.rawValue.isFinite else { return nil }
        return result
    }
}

/// Parses a CSS Color 4 color into unpremultiplied, gamma-encoded sRGB.
/// `currentColor` intentionally remains unresolved: it is a property-level
/// dependency and is handled by cascade/layout.
func parseColor(_ source: String) -> Color? {
    let input = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !input.isEmpty, input != "currentcolor" else { return nil }
    if input == "transparent" { return Color(0, 0, 0, 0) }
    if input.first == "#" { return parseHexColor(String(input.dropFirst())) }
    if let rgb = CSSNamedColors.rgb[input] { return color(rgb) }

    guard let open = input.firstIndex(of: "("), input.last == ")" else { return nil }
    let function = String(input[..<open])
    let body = String(input[input.index(after: open)..<input.index(before: input.endIndex)])
    switch function {
    case "rgb", "rgba": return parseRGB(body)
    case "hsl", "hsla": return parseHSL(body)
    case "hwb": return parseHWB(body)
    case "oklab": return parseOKLab(body)
    case "oklch": return parseOKLCH(body)
    case "color": return parseColorFunction(body)
    default: return nil
    }
}

/// Serializes a parsed CSS color in the legacy CSSOM form used by computed
/// style declarations. Keeping it beside the parser makes script reads agree
/// with the colors that layout and paint consume.
public func serializedCSSColor(_ source: String) -> String? {
    guard let color = parseColor(source) else { return nil }
    let red = Int((Double(color.x) * 255).rounded())
    let green = Int((Double(color.y) * 255).rounded())
    let blue = Int((Double(color.z) * 255).rounded())
    let alpha = Double(color.w)
    guard alpha < 1 else { return "rgb(\(red), \(green), \(blue))" }
    let opacity = String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), alpha)
    return "rgba(\(red), \(green), \(blue), \(opacity))"
}

private func parseHexColor(_ text: String) -> Color? {
    let scalars = Array(text.utf8)
    guard [3, 4, 6, 8].contains(scalars.count) else { return nil }
    func nibble(_ value: UInt8) -> UInt8? {
        switch value {
        case 48...57: return value - 48
        case 97...102: return value - 87
        default: return nil
        }
    }
    let values: [UInt8]
    if scalars.count <= 4 {
        let parsed = scalars.map(nibble).reduce(into: [UInt8]()) { result, item in
            if let item { result.append(item * 17) }
        }
        guard parsed.count == scalars.count else { return nil }
        values = parsed
    } else {
        var parsed: [UInt8] = []
        for index in stride(from: 0, to: scalars.count, by: 2) {
            guard let high = nibble(scalars[index]), let low = nibble(scalars[index + 1]) else { return nil }
            parsed.append(high * 16 + low)
        }
        values = parsed
    }
    return Color(
        Float(values[0]) / 255,
        Float(values[1]) / 255,
        Float(values[2]) / 255,
        values.count == 4 ? Float(values[3]) / 255 : 1
    )
}

private func color(_ rgb: UInt32) -> Color {
    Color(
        Float((rgb >> 16) & 0xFF) / 255,
        Float((rgb >> 8) & 0xFF) / 255,
        Float(rgb & 0xFF) / 255,
        1
    )
}

private func parseRGB(_ body: String) -> Color? {
    let parts = splitColorArguments(body)
    guard parts.count == 3 || parts.count == 4,
        let red = rgbComponent(parts[0]), let green = rgbComponent(parts[1]),
        let blue = rgbComponent(parts[2])
    else { return nil }
    let alpha = parts.count == 4 ? normalizedComponent(parts[3]) : 1
    guard let alpha else { return nil }
    return Color(Float(red), Float(green), Float(blue), Float(alpha))
}

private func parseHSL(_ body: String) -> Color? {
    let parts = splitColorArguments(body)
    guard parts.count == 3 || parts.count == 4,
        let hue = cssAngle(parts[0], allowingUnitless: true), let saturation = unitInterval(parts[1]),
        let lightness = unitInterval(parts[2])
    else { return nil }
    let alpha = parts.count == 4 ? normalizedComponent(parts[3]) : 1
    guard let alpha else { return nil }
    let chroma = (1 - abs(2 * lightness - 1)) * saturation
    let x = chroma * (1 - abs((hue / 60).truncatingRemainder(dividingBy: 2) - 1))
    let m = lightness - chroma / 2
    let rgb: (Double, Double, Double)
    switch hue {
    case 0..<60: rgb = (chroma, x, 0)
    case 60..<120: rgb = (x, chroma, 0)
    case 120..<180: rgb = (0, chroma, x)
    case 180..<240: rgb = (0, x, chroma)
    case 240..<300: rgb = (x, 0, chroma)
    default: rgb = (chroma, 0, x)
    }
    return Color(Float(rgb.0 + m), Float(rgb.1 + m), Float(rgb.2 + m), Float(alpha))
}

private func parseHWB(_ body: String) -> Color? {
    let parts = splitColorArguments(body)
    guard parts.count == 3 || parts.count == 4,
        let hue = cssAngle(parts[0], allowingUnitless: true), let white = unitInterval(parts[1]),
        let black = unitInterval(parts[2])
    else { return nil }
    let alpha = parts.count == 4 ? normalizedComponent(parts[3]) : 1
    guard let alpha else { return nil }
    if white + black >= 1 {
        let gray = white / (white + black)
        return Color(Float(gray), Float(gray), Float(gray), Float(alpha))
    }
    guard let base = parseHSL("\(hue) 100% 50%") else { return nil }
    let factor = 1 - white - black
    return Color(
        base.x * Float(factor) + Float(white),
        base.y * Float(factor) + Float(white),
        base.z * Float(factor) + Float(white),
        Float(alpha)
    )
}

private func parseColorFunction(_ body: String) -> Color? {
    let parts = splitColorArguments(body)
    guard parts.count == 4 || parts.count == 5, parts[0] == "srgb",
        let red = normalizedComponent(parts[1]), let green = normalizedComponent(parts[2]),
        let blue = normalizedComponent(parts[3])
    else { return nil }
    let alpha = parts.count == 5 ? normalizedComponent(parts[4]) : 1
    guard let alpha else { return nil }
    return Color(Float(red), Float(green), Float(blue), Float(alpha))
}

private func splitColorArguments(_ value: String) -> [String] {
    // CSS permits old comma syntax and modern whitespace syntax with `/ alpha`.
    let normalized = value.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "/", with: " / ")
    var parts = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    if let slash = parts.firstIndex(of: "/") {
        guard slash + 1 < parts.count else { return [] }
        let alpha = parts[slash + 1]
        parts.removeSubrange(slash..<parts.count)
        parts.append(alpha)
    }
    return parts
}

private func rgbComponent(_ text: String) -> Double? {
    if text.hasSuffix("%"), let value = Double(text.dropLast()) { return clamp(value / 100) }
    guard let value = Double(text) else { return nil }
    return clamp(value / 255)
}
func normalizedComponent(_ text: String) -> Double? {
    let percentage = text.hasSuffix("%")
    guard let value = Double(percentage ? text.dropLast() : text[...]), value.isFinite else { return nil }
    return clamp(percentage ? value / 100 : value)
}
private func unitInterval(_ text: String) -> Double? {
    guard text.hasSuffix("%"), let value = Double(text.dropLast()) else { return nil }
    return clamp(value / 100)
}
private func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

private struct LengthExpressionParser {
    private var depth = 0
    typealias Value = CSSLength.Value
    private enum Token: Equatable {
        case number(Double, String)
        case symbol(Character)
        case identifier(String)
        case end
    }
    private var tokens: [Token] = []
    private var index = 0
    private let fontSize: Double
    private let rootFontSize: Double
    private let zeroAdvance: Double?
    private let viewport: CGSize
    private let percentageBasis: Double

    init(
        _ value: String,
        fontSize: Double,
        rootFontSize: Double,
        zeroAdvance: Double?,
        viewport: CGSize,
        percentageBasis: Double
    ) {
        self.tokens = Self.tokenize(value) + [.end]
        self.fontSize = fontSize
        self.rootFontSize = rootFontSize
        self.zeroAdvance = zeroAdvance
        self.viewport = viewport
        self.percentageBasis = percentageBasis
    }

    mutating func parse() -> Value? {
        let result = expression()
        return peek == .end ? result : nil
    }

    private var peek: Token { tokens[index] }
    private mutating func consume() -> Token {
        defer { index += 1 }
        return tokens[index]
    }
    private mutating func accept(_ character: Character) -> Bool {
        guard peek == .symbol(character) else { return false }
        index += 1
        return true
    }

    private mutating func expression() -> Value? {
        guard var value = term() else { return nil }
        while true {
            if accept("+") {
                guard let right = term() else { return nil }
                guard let result = add(value, right) else { return nil }
                value = result
            } else if accept("-") {
                guard let right = term() else { return nil }
                guard let result = subtract(value, right) else { return nil }
                value = result
            } else {
                return value
            }
        }
    }
    private mutating func term() -> Value? {
        guard var value = primary() else { return nil }
        while true {
            if accept("*") {
                guard let right = primary() else { return nil }
                guard let result = multiply(value, right) else { return nil }
                value = result
            } else if accept("/") {
                guard let right = primary(), case .number(let divisor) = right, divisor != 0 else {
                    return nil
                }
                value = map(value) { $0 / divisor }
            } else {
                return value
            }
        }
    }
    private mutating func primary() -> Value? {
        guard depth < 48 else { return nil }
        depth += 1
        defer { depth -= 1 }
        if accept("+") { return primary() }
        if accept("-") { return primary().map { map($0) { -$0 } } }
        if accept("(") {
            let value = expression()
            return accept(")") ? value : nil
        }
        // Never consume `.end`. Besides making malformed declarations benign,
        // this means all callers can reliably inspect the final token.
        switch peek {
        case .number(let value, let unit):
            index += 1
            return dimension(value, unit: unit)
        case .identifier(let name):
            index += 1
            guard accept("(") else { return nil }
            return function(name)
        default: return nil
        }
    }
    private mutating func function(_ name: String) -> Value? {
        switch name {
        case "calc":
            let value = expression()
            return accept(")") ? value : nil
        case "min", "max":
            var values: [Value] = []
            repeat {
                guard let value = expression() else { return nil }
                values.append(value)
                if accept(")") { break }
                guard accept(",") else { return nil }
            } while true
            guard let first = values.first, values.allSatisfy({ sameType($0, first) }) else { return nil }
            return name == "min"
                ? values.min { $0.rawValue < $1.rawValue }
                : values.max { $0.rawValue < $1.rawValue }
        case "clamp":
            guard let low = expression(), accept(","), let value = expression(), accept(","),
                let high = expression(), accept(")")
            else { return nil }
            guard sameType(low, value), sameType(value, high) else { return nil }
            return map(value) { max(low.rawValue, min($0, high.rawValue)) }
        default: return nil
        }
    }
    private func dimension(_ value: Double, unit: String) -> Value? {
        switch unit.lowercased() {
        case "": return .number(value)
        case "px": return .length(value)
        case "%": return .length(value * percentageBasis / 100)
        case "em": return .length(value * fontSize)
        case "rem": return .length(value * rootFontSize)
        case "ex", "rex": return .length(value * fontSize * 0.5)
        case "ch": return .length(value * (zeroAdvance ?? fontSize * 0.5))
        case "rch", "ic", "ric": return .length(value * fontSize * 0.5)
        case "lh", "rlh": return .length(value * fontSize * 1.2)
        case "vw": return .length(value * viewport.width / 100)
        case "vh": return .length(value * viewport.height / 100)
        case "vmin": return .length(value * min(viewport.width, viewport.height) / 100)
        case "vmax": return .length(value * max(viewport.width, viewport.height) / 100)
        case "cm": return .length(value * 96 / 2.54)
        case "mm": return .length(value * 96 / 25.4)
        case "q": return .length(value * 96 / 101.6)
        case "in": return .length(value * 96)
        case "pt": return .length(value * 96 / 72)
        case "pc": return .length(value * 16)
        default: return nil
        }
    }

    private func map(_ value: Value, _ transform: (Double) -> Double) -> Value {
        switch value {
        case .number(let raw): return .number(transform(raw))
        case .length(let raw): return .length(transform(raw))
        }
    }

    private func sameType(_ left: Value, _ right: Value) -> Bool {
        switch (left, right) {
        case (.number, .number), (.length, .length): return true
        default: return false
        }
    }

    private func add(_ left: Value, _ right: Value) -> Value? {
        guard sameType(left, right) else { return nil }
        return map(left) { $0 + right.rawValue }
    }

    private func subtract(_ left: Value, _ right: Value) -> Value? {
        guard sameType(left, right) else { return nil }
        return map(left) { $0 - right.rawValue }
    }

    private func multiply(_ left: Value, _ right: Value) -> Value? {
        switch (left, right) {
        case (.number(let left), .number(let right)): return .number(left * right)
        case (.number(let factor), .length(let length)), (.length(let length), .number(let factor)):
            return .length(length * factor)
        default: return nil
        }
    }
    private static func tokenize(_ string: String) -> [Token] {
        let characters = Array(string.lowercased())
        var output: [Token] = []
        var position = 0
        while position < characters.count {
            let character = characters[position]
            if character.isWhitespace {
                position += 1
                continue
            }
            if "+-*/(),".contains(character) {
                output.append(.symbol(character))
                position += 1
                continue
            }
            if character.isNumber || character == "." {
                let start = position
                var sawExponent = false
                position += 1
                while position < characters.count {
                    let next = characters[position]
                    if next.isNumber || next == "." {
                        position += 1
                    } else if (next == "e" || next == "E") && !sawExponent
                        && validExponent(in: characters, at: position)
                    {
                        sawExponent = true
                        position += 1
                        if position < characters.count && "+-".contains(characters[position]) {
                            position += 1
                        }
                    } else {
                        break
                    }
                }
                let number = Double(String(characters[start..<position]))
                let unitStart = position
                while position < characters.count,
                    characters[position].isLetter || characters[position] == "%"
                { position += 1 }
                if let number {
                    output.append(.number(number, String(characters[unitStart..<position])))
                } else {
                    return []
                }
                continue
            }
            if character.isLetter || character == "-" {
                let start = position
                position += 1
                while position < characters.count,
                    characters[position].isLetter || characters[position] == "-"
                { position += 1 }
                output.append(.identifier(String(characters[start..<position])))
                continue
            }
            return []
        }
        return output
    }

    /// `e` begins an exponent only when it is followed by exponent digits.
    /// In particular it must remain part of the `em` unit in `2em`.
    private static func validExponent(in characters: [Character], at position: Int) -> Bool {
        var next = position + 1
        if next < characters.count && "+-".contains(characters[next]) { next += 1 }
        return next < characters.count && characters[next].isNumber
    }
}
