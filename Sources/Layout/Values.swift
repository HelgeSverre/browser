import CSS
import CoreGraphics
import Foundation
import Graphics

/// Resolves the CSS `<length-percentage>` values used during layout.
///
/// The parser deliberately produces `nil` for a value whose type cannot be
/// used as a length. This keeps invalid declarations out of the layout code.
struct CSSLength {
    let fontSize: Double
    let viewport: CGSize
    var rootFontSize: Double = 16
    var zeroAdvance: Double? = nil

    func resolve(_ value: String, basis: Double) -> Double? {
        guard !value.isEmpty, value.utf8.count <= 65_536 else { return nil }
        var parser = LengthExpressionParser(
            value,
            fontSize: fontSize,
            rootFontSize: rootFontSize,
            zeroAdvance: zeroAdvance,
            viewport: viewport,
            percentageBasis: basis
        )
        guard let result = parser.parse(), result.isFinite else { return nil }
        return min(33_554_431, max(-33_554_431, result))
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
        let hue = cssAngle(parts[0]), let saturation = unitInterval(parts[1]),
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
        let hue = cssAngle(parts[0]), let white = unitInterval(parts[1]), let black = unitInterval(parts[2])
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
func cssAngle(_ text: String) -> Double? {
    let lower = text.lowercased()
    let multipliers: [(String, Double)] = [("deg", 1), ("grad", 0.9), ("turn", 360), ("rad", 180 / .pi)]
    let degrees: Double?
    if let unit = multipliers.first(where: { lower.hasSuffix($0.0) }) {
        degrees = Double(lower.dropLast(unit.0.count)).map { $0 * unit.1 }
    } else {
        degrees = Double(lower)
    }
    guard let degrees, degrees.isFinite else { return nil }
    let result = degrees.truncatingRemainder(dividingBy: 360)
    return result < 0 ? result + 360 : result
}
private func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

private struct LengthExpressionParser {
    private var depth = 0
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

    mutating func parse() -> Double? {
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

    private mutating func expression() -> Double? {
        guard var value = term() else { return nil }
        while true {
            if accept("+") {
                guard let right = term() else { return nil }
                value += right
            } else if accept("-") {
                guard let right = term() else { return nil }
                value -= right
            } else {
                return value
            }
        }
    }
    private mutating func term() -> Double? {
        guard var value = primary() else { return nil }
        while true {
            if accept("*") {
                guard let right = primary() else { return nil }
                value *= right
            } else if accept("/") {
                guard let right = primary(), right != 0 else { return nil }
                value /= right
            } else {
                return value
            }
        }
    }
    private mutating func primary() -> Double? {
        guard depth < 48 else { return nil }
        depth += 1
        defer { depth -= 1 }
        if accept("+") { return primary() }
        if accept("-") { return primary().map { -$0 } }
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
    private mutating func function(_ name: String) -> Double? {
        switch name {
        case "calc":
            let value = expression()
            return accept(")") ? value : nil
        case "min", "max":
            var values: [Double] = []
            repeat {
                guard let value = expression() else { return nil }
                values.append(value)
                if accept(")") { break }
                guard accept(",") else { return nil }
            } while true
            return name == "min" ? values.min() : values.max()
        case "clamp":
            guard let low = expression(), accept(","), let value = expression(), accept(","),
                let high = expression(), accept(")")
            else { return nil }
            return max(low, min(value, high))
        default: return nil
        }
    }
    private func dimension(_ value: Double, unit: String) -> Double? {
        switch unit.lowercased() {
        case "", "px": return value
        case "%": return value * percentageBasis / 100
        case "em": return value * fontSize
        case "rem": return value * rootFontSize
        case "ex", "rex": return value * fontSize * 0.5
        case "ch": return value * (zeroAdvance ?? fontSize * 0.5)
        case "rch", "ic", "ric": return value * fontSize * 0.5
        case "lh", "rlh": return value * fontSize * 1.2
        case "vw": return value * viewport.width / 100
        case "vh": return value * viewport.height / 100
        case "vmin": return value * min(viewport.width, viewport.height) / 100
        case "vmax": return value * max(viewport.width, viewport.height) / 100
        case "cm": return value * 96 / 2.54
        case "mm": return value * 96 / 25.4
        case "q": return value * 96 / 101.6
        case "in": return value * 96
        case "pt": return value * 96 / 72
        case "pc": return value * 16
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
