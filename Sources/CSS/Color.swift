import Foundation
import Platform

/// A CSS color prepared for a canvas gradient.
///
/// Canvas gradients are not associated with the element that created them, so
/// `currentColor` resolves to opaque black. The syntax marker preserves whether
/// a color uses the legacy sRGB representation; rendering uses it to select the
/// corresponding interpolation behavior without making the general CSS color
/// parser depend on canvas.
package struct GradientColor {
    package let rgba: SIMD4<Float>
    package let isLegacy: Bool

    package init?(_ source: String) {
        let input = source.trimmingCharacters(in: .cssWhitespace).lowercased()
        guard let parsed = parseGradientColor(input) else { return nil }
        rgba = parsed.rgba
        isLegacy = parsed.isLegacy
    }
}

/// Parses an absolute CSS color into unpremultiplied, gamma-encoded sRGB.
/// `currentColor` intentionally remains unresolved: it is a property-level
/// dependency and is handled by cascade/layout.
package func parseColor(_ source: String) -> SIMD4<Float>? {
    return parseNormalizedColor(source.trimmingCharacters(in: .cssWhitespace).lowercased())
}

/// Parses the canvas-specific subset of a CSS color. Keep the general parser
/// unaware of canvas state: CSS properties resolve `currentColor` against their
/// owning element, while a detached canvas gradient resolves it to black.
private func parseGradientColor(_ input: String) -> (rgba: SIMD4<Float>, isLegacy: Bool)? {
    guard !input.isEmpty else { return nil }
    if input == "currentcolor" { return (SIMD4<Float>(0, 0, 0, 1), true) }

    if let body = colorFunctionBody(input, named: "light-dark") {
        guard NativeStackLimit().hasSpace else { return nil }
        let arguments = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        guard arguments.count == 2,
            let light = parseGradientColor(arguments[0]),
            parseGradientColor(arguments[1]) != nil
        else { return nil }
        // Canvas has no associated element color scheme. Its canvas-neutral
        // color parsing therefore uses the light alternative.
        return light
    }

    guard let rgba = parseNormalizedColor(input) else { return nil }
    return (rgba, usesLegacyColorSyntax(input))
}

private func colorFunctionBody(_ input: String, named name: String) -> String? {
    guard let open = input.firstIndex(of: "("), input.last == ")",
        input[..<open] == name
    else { return nil }
    return String(input[input.index(after: open)..<input.index(before: input.endIndex)])
}

/// CSS Color 4 defines the comma-separated forms of `rgb()`, `rgba()`,
/// `hsl()`, and `hsla()` as legacy syntax. Hex colors, named colors and
/// `transparent` likewise carry the legacy sRGB representation. In contrast,
/// Color 5's relative colors and `color-mix()` remain modern colors even when
/// their input colors use legacy syntax.
private func usesLegacyColorSyntax(_ input: String) -> Bool {
    if input == "transparent" || input.first == "#" || CSSNamedColors.rgb[input] != nil {
        return true
    }
    guard let open = input.firstIndex(of: "(") else { return false }
    switch input[..<open] {
    case "rgb", "rgba", "hsl", "hsla":
        let body = String(input[input.index(after: open)..<input.index(before: input.endIndex)])
        return CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true).count > 1
    default:
        return false
    }
}

private func parseNormalizedColor(_ input: String) -> SIMD4<Float>? {
    guard !input.isEmpty, input != "currentcolor" else { return nil }
    if input == "transparent" { return SIMD4<Float>(0, 0, 0, 0) }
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
    case "color-mix" where NativeStackLimit().hasSpace: return parseColorMix(body)
    default: return nil
    }
}

private enum MixSpace {
    case srgb
    case srgbLinear
    case oklab

    init?(_ tokens: [String]) {
        guard tokens.count == 2, tokens[0] == "in" else { return nil }
        switch tokens[1] {
        case "srgb": self = .srgb
        case "srgb-linear": self = .srgbLinear
        case "oklab": self = .oklab
        default: return nil
        }
    }

    func fromSRGB(_ srgb: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .srgb: return srgb
        case .srgbLinear: return linearSRGB(fromEncoded: srgb)
        case .oklab: return CSS.oklab(from: srgb)
        }
    }

    func toSRGB(_ value: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .srgb: return value
        case .srgbLinear: return clippedEncodedSRGB(value)
        case .oklab: return gamutMappedSRGB(for: value)
        }
    }
}

/// CSS Color 5 §3. Omitted weights share the unused percentage. Interpolate in
/// premultiplied rectangular space, then apply any remaining transparency to
/// alpha alone.
private func parseColorMix(_ body: String) -> SIMD4<Float>? {
    let arguments = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
    guard arguments.count >= 2, let space = MixSpace(splitWhitespace(arguments[0])) else { return nil }
    var specified = SIMD4<Double>.zero
    var unspecified = SIMD4<Double>.zero
    var midpoint = SIMD4<Double>.zero
    var total = 0.0
    var omitted = 0
    for (index, argument) in arguments.dropFirst().enumerated() {
        guard let item = mixItem(argument) else { return nil }
        if arguments.count == 2 {
            var color = item.color
            color.w *= Float((item.percentage ?? 100) / 100)
            return color
        }
        let alpha = Double(item.color.w)
        let components = space.fromSRGB(
            SIMD3(Double(item.color.x), Double(item.color.y), Double(item.color.z))
        )
        let premultiplied = SIMD4(components * alpha, alpha)
        if let weight = item.percentage {
            specified += premultiplied * weight
            total += weight
            // With all weights zero the specification uses successive
            // midpoints, then sets the final alpha to zero.
            if total == 0, omitted == 0 {
                midpoint = index == 0 ? premultiplied : (midpoint + premultiplied) / 2
            }
        } else {
            unspecified += premultiplied
            omitted += 1
        }
    }
    let share = omitted == 0 ? 0 : max(0, 100 - total) / Double(omitted)
    let allZero = total == 0 && omitted == 0
    let mixed = allZero ? midpoint : specified + unspecified * share
    guard mixed.w > 0 else { return .zero }
    let interpolated = space.toSRGB(SIMD3(mixed.x, mixed.y, mixed.z) / mixed.w)
    let alpha = allZero ? 0 : mixed.w / max(100, total)
    return SIMD4<Float>(
        Float(interpolated.x),
        Float(interpolated.y),
        Float(interpolated.z),
        Float(alpha)
    )
}

private func mixItem(_ argument: String) -> (color: SIMD4<Float>, percentage: Double?)? {
    let parts = splitWhitespace(argument)
    guard (1...2).contains(parts.count) else { return nil }
    if parts.count == 1 {
        guard let color = parseNormalizedColor(parts[0]) else { return nil }
        return (color, nil)
    }
    if let weight = mixPercentage(parts[1]), let color = parseNormalizedColor(parts[0]) {
        return (color, weight)
    }
    guard let weight = mixPercentage(parts[0]), let color = parseNormalizedColor(parts[1])
    else { return nil }
    return (color, weight)
}

private func mixPercentage(_ token: String) -> Double? {
    if token.last == "%" {
        guard let value = cssNumber(String(token.dropLast())), (0...100).contains(value) else { return nil }
        return value
    }
    guard token.last == ")", isLengthOrPercentage(token), let value = CSSLength.calculatedPercentage(token)
    else { return nil }
    return min(100, max(0, value))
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

private func parseHexColor(_ text: String) -> SIMD4<Float>? {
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
    return SIMD4<Float>(
        Float(values[0]) / 255,
        Float(values[1]) / 255,
        Float(values[2]) / 255,
        values.count == 4 ? Float(values[3]) / 255 : 1
    )
}

private func color(_ rgb: UInt32) -> SIMD4<Float> {
    SIMD4<Float>(
        Float((rgb >> 16) & 0xFF) / 255,
        Float((rgb >> 8) & 0xFF) / 255,
        Float(rgb & 0xFF) / 255,
        1
    )
}

private func parseRGB(_ body: String) -> SIMD4<Float>? {
    if let relative = parseRelativeColor(body) {
        return evaluateRelativeRGB(relative)
    }
    let parts = splitColorArguments(body)
    guard parts.count == 3 || parts.count == 4,
        let red = rgbComponent(parts[0]), let green = rgbComponent(parts[1]),
        let blue = rgbComponent(parts[2])
    else { return nil }
    let alpha = parts.count == 4 ? normalizedComponent(parts[3]) : 1
    guard let alpha else { return nil }
    return SIMD4<Float>(Float(red), Float(green), Float(blue), Float(alpha))
}

private func parseHSL(_ body: String) -> SIMD4<Float>? {
    if let relative = parseRelativeColor(body) {
        return evaluateRelativeHSL(relative)
    }
    let parts = splitColorArguments(body)
    guard parts.count == 3 || parts.count == 4,
        let hue = cssAngle(parts[0], allowingUnitless: true), let saturation = unitInterval(parts[1]),
        let lightness = unitInterval(parts[2])
    else { return nil }
    let alpha = parts.count == 4 ? normalizedComponent(parts[3]) : 1
    guard let alpha else { return nil }
    return hslToSRGB(hue: hue, saturation: saturation, lightness: lightness, alpha: alpha)
}

private func hslToSRGB(hue: Double, saturation: Double, lightness: Double, alpha: Double) -> SIMD4<Float> {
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
    return SIMD4<Float>(Float(rgb.0 + m), Float(rgb.1 + m), Float(rgb.2 + m), Float(alpha))
}

struct RelativeColorParts {
    let origin: SIMD4<Float>
    let channels: [String]
    let alpha: String?
}

/// CSS Color 5 §4: `from <color> <c1> <c2> <c3> [ / <alpha> ]?`.
func parseRelativeColor(_ body: String) -> RelativeColorParts? {
    let trimmed = body.trimmingCharacters(in: .cssWhitespace)
    guard trimmed.hasPrefix("from") else { return nil }
    let afterFrom = trimmed.index(trimmed.startIndex, offsetBy: 4)
    guard afterFrom < trimmed.endIndex, isCSSWhitespace(trimmed[afterFrom]) else { return nil }
    guard NativeStackLimit().hasSpace else { return nil }
    let tokens = splitTopLevelColorTokens(String(trimmed[afterFrom...]))
    guard tokens.count >= 4 else { return nil }
    let originToken = tokens[0]
    guard originToken != "/", let origin = parseNormalizedColor(originToken) else { return nil }
    let remainder = Array(tokens.dropFirst())
    if remainder.count == 3 {
        guard !remainder.contains("/") else { return nil }
        return RelativeColorParts(origin: origin, channels: remainder, alpha: nil)
    }
    if remainder.count == 5, remainder[3] == "/" {
        guard !remainder[0...2].contains("/"), remainder[4] != "/" else { return nil }
        return RelativeColorParts(origin: origin, channels: Array(remainder[0...2]), alpha: remainder[4])
    }
    return nil
}

/// Splits a CSS color function body at top-level whitespace and top-level `/`,
/// keeping balanced `(...)` groups (such as nested `rgb(...)` or `calc(...)`) intact.
private func splitTopLevelColorTokens(_ text: String) -> [String] {
    var tokens: [String] = []
    var current = ""
    var depth = 0
    for character in text {
        if character == "(" {
            depth += 1
            current.append(character)
        } else if character == ")" {
            depth = max(0, depth - 1)
            current.append(character)
        } else if depth == 0 && isCSSWhitespace(character) {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        } else if depth == 0 && character == "/" {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
            tokens.append("/")
        } else {
            current.append(character)
        }
    }
    if !current.isEmpty { tokens.append(current) }
    return tokens
}

private func evaluateRelativeRGB(_ parts: RelativeColorParts) -> SIMD4<Float>? {
    let origin = parts.origin
    let channels: [String: Double] = [
        "r": Double(origin.x) * 255,
        "g": Double(origin.y) * 255,
        "b": Double(origin.z) * 255,
        "alpha": Double(origin.w),
    ]
    guard
        let r = evaluateColorChannel(parts.channels[0], channels: channels, percentageReference: 255),
        let g = evaluateColorChannel(parts.channels[1], channels: channels, percentageReference: 255),
        let b = evaluateColorChannel(parts.channels[2], channels: channels, percentageReference: 255)
    else { return nil }
    let alpha: Double
    if let alphaToken = parts.alpha {
        guard let evaluated = evaluateColorChannel(alphaToken, channels: channels, percentageReference: 1)
        else { return nil }
        alpha = clamp(evaluated)
    } else {
        alpha = Double(origin.w)
    }
    return SIMD4<Float>(
        Float(clamp(r / 255)),
        Float(clamp(g / 255)),
        Float(clamp(b / 255)),
        Float(alpha)
    )
}

private func evaluateRelativeHSL(_ parts: RelativeColorParts) -> SIMD4<Float>? {
    let origin = parts.origin
    let (h0, s0, l0) = srgbToHSL(
        r: Double(origin.x),
        g: Double(origin.y),
        b: Double(origin.z)
    )
    let channels: [String: Double] = [
        "h": h0,
        "s": s0 * 100,
        "l": l0 * 100,
        "alpha": Double(origin.w),
    ]
    guard
        let rawH = evaluateColorChannel(
            parts.channels[0],
            channels: channels,
            percentageReference: 0,
            allowPercentages: false,
            allowAngles: true
        ),
        let rawS = evaluateColorChannel(parts.channels[1], channels: channels, percentageReference: 100),
        let rawL = evaluateColorChannel(parts.channels[2], channels: channels, percentageReference: 100)
    else { return nil }
    let alpha: Double
    if let alphaToken = parts.alpha {
        guard let evaluated = evaluateColorChannel(alphaToken, channels: channels, percentageReference: 1)
        else { return nil }
        alpha = clamp(evaluated)
    } else {
        alpha = Double(origin.w)
    }
    var hue = rawH.truncatingRemainder(dividingBy: 360)
    if hue < 0 { hue += 360 }
    return hslToSRGB(
        hue: hue,
        saturation: clamp(rawS / 100),
        lightness: clamp(rawL / 100),
        alpha: alpha
    )
}

private func srgbToHSL(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
    let maxC = max(r, max(g, b))
    let minC = min(r, min(g, b))
    let delta = maxC - minC
    let lightness = (maxC + minC) / 2
    guard delta > 0 else { return (0, 0, lightness) }
    let denominator = 1 - abs(2 * lightness - 1)
    let saturation = denominator > 0 ? delta / denominator : 0
    var hue: Double
    if maxC == r {
        hue = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6))
    } else if maxC == g {
        hue = 60 * (((b - r) / delta) + 2)
    } else {
        hue = 60 * (((r - g) / delta) + 4)
    }
    if hue < 0 { hue += 360 }
    return (hue, clamp(saturation), clamp(lightness))
}

func evaluateColorChannel(
    _ token: String,
    channels: [String: Double],
    percentageReference: Double,
    allowPercentages: Bool = true,
    allowAngles: Bool = false
) -> Double? {
    let trimmed = token.trimmingCharacters(in: .cssWhitespace)
    if trimmed == "none" { return 0 }
    if let value = channels[trimmed] { return value }
    if allowPercentages, trimmed.hasSuffix("%"), let value = cssNumber(String(trimmed.dropLast())) {
        return value * percentageReference / 100
    }
    if allowAngles, let degrees = cssRawAngle(trimmed, allowingUnitless: true) {
        return degrees
    }
    if let value = cssNumber(trimmed) { return value }
    if trimmed.contains("(") {
        var parser = ColorChannelExpressionParser(
            trimmed,
            channels: channels,
            percentageReference: percentageReference,
            allowPercentages: allowPercentages,
            allowAngles: allowAngles
        )
        return parser.parse()
    }
    return nil
}

private struct ColorChannelExpressionParser {
    private let stack = NativeStackLimit()
    private var input: Substring.UnicodeScalarView
    private let channels: [String: Double]
    private let percentageReference: Double
    private let allowPercentages: Bool
    private let allowAngles: Bool

    init(
        _ text: String,
        channels: [String: Double],
        percentageReference: Double,
        allowPercentages: Bool,
        allowAngles: Bool
    ) {
        self.input = text.unicodeScalars[...]
        self.channels = channels
        self.percentageReference = percentageReference
        self.allowPercentages = allowPercentages
        self.allowAngles = allowAngles
    }

    mutating func parse() -> Double? {
        skipWhitespace()
        guard let result = expression(), result.isFinite, input.isEmpty else { return nil }
        return result
    }

    private mutating func skipWhitespace() {
        while let first = input.first, first.properties.isWhitespace { input.removeFirst() }
    }

    private mutating func accept(_ scalar: Unicode.Scalar) -> Bool {
        guard input.first == scalar else { return false }
        input.removeFirst()
        skipWhitespace()
        return true
    }

    private mutating func expression() -> Double? {
        guard var value = term() else { return nil }
        while true {
            if accept("+") {
                guard let rhs = term() else { return nil }
                value += rhs
            } else if accept("-") {
                guard let rhs = term() else { return nil }
                value -= rhs
            } else {
                return value
            }
        }
    }

    private mutating func term() -> Double? {
        guard var value = primary() else { return nil }
        while true {
            if accept("*") {
                guard let rhs = primary() else { return nil }
                value *= rhs
            } else if accept("/") {
                guard let rhs = primary(), rhs != 0 else { return nil }
                value /= rhs
            } else {
                return value
            }
        }
    }

    private mutating func primary() -> Double? {
        guard stack.hasSpace else { return nil }
        if accept("+") { return primary() }
        if accept("-") { return primary().map { -$0 } }
        if accept("(") {
            let value = expression()
            return accept(")") ? value : nil
        }
        guard let first = input.first else { return nil }
        if "0"..."9" ~= first || first == "." {
            return number()
        }
        let ident = input.prefix { "a"..."z" ~= $0 || "A"..."Z" ~= $0 || $0 == "-" }
        guard !ident.isEmpty else { return nil }
        let name = String(ident).lowercased()
        input = input[ident.endIndex...]
        skipWhitespace()
        if accept("(") {
            return function(name)
        }
        return channels[name]
    }

    private mutating func number() -> Double? {
        let start = input
        var sawExponent = false
        while let next = input.first {
            if "0"..."9" ~= next || next == "." {
                input.removeFirst()
            } else if !sawExponent && (next == "e" || next == "E") {
                var exponent = input.dropFirst()
                if exponent.first == "+" || exponent.first == "-" { exponent.removeFirst() }
                guard let digit = exponent.first, "0"..."9" ~= digit else { break }
                input = exponent
                sawExponent = true
            } else {
                break
            }
        }
        guard let value = Double(Substring(start[..<input.startIndex])), value.isFinite else { return nil }
        let unit = input.prefix { "a"..."z" ~= $0 || "A"..."Z" ~= $0 || $0 == "%" }
        input = input[unit.endIndex...]
        skipWhitespace()
        let suffix = String(unit).lowercased()
        switch suffix {
        case "": return value
        case "%": return allowPercentages ? value * percentageReference / 100 : nil
        case "deg": return allowAngles ? value : nil
        case "grad": return allowAngles ? value * 0.9 : nil
        case "turn": return allowAngles ? value * 360 : nil
        case "rad": return allowAngles ? value * 180 / .pi : nil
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
        default:
            return nil
        }
    }
}

private func parseHWB(_ body: String) -> SIMD4<Float>? {
    let parts = splitColorArguments(body)
    guard parts.count == 3 || parts.count == 4,
        let hue = cssAngle(parts[0], allowingUnitless: true), let white = unitInterval(parts[1]),
        let black = unitInterval(parts[2])
    else { return nil }
    let alpha = parts.count == 4 ? normalizedComponent(parts[3]) : 1
    guard let alpha else { return nil }
    if white + black >= 1 {
        let gray = white / (white + black)
        return SIMD4<Float>(Float(gray), Float(gray), Float(gray), Float(alpha))
    }
    guard let base = parseHSL("\(hue) 100% 50%") else { return nil }
    let factor = 1 - white - black
    return SIMD4<Float>(
        base.x * Float(factor) + Float(white),
        base.y * Float(factor) + Float(white),
        base.z * Float(factor) + Float(white),
        Float(alpha)
    )
}

private func parseColorFunction(_ body: String) -> SIMD4<Float>? {
    let parts = splitColorArguments(body)
    guard parts.count == 4 || parts.count == 5, parts[0] == "srgb",
        let red = normalizedComponent(parts[1]), let green = normalizedComponent(parts[2]),
        let blue = normalizedComponent(parts[3])
    else { return nil }
    let alpha = parts.count == 5 ? normalizedComponent(parts[4]) : 1
    guard let alpha else { return nil }
    return SIMD4<Float>(Float(red), Float(green), Float(blue), Float(alpha))
}

func splitModernColorArguments(_ value: String) -> [String] {
    value.replacingOccurrences(of: "/", with: " / ")
        .components(separatedBy: .cssWhitespace)
        .filter { !$0.isEmpty }
}

private func splitColorArguments(_ value: String) -> [String] {
    // CSS permits old comma syntax and modern whitespace syntax with `/ alpha`.
    if value.contains(",") {
        guard !value.contains("/") else { return [] }
        return value.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .cssWhitespace) }
    }
    var parts = splitModernColorArguments(value)
    if let slash = parts.firstIndex(of: "/") {
        guard slash + 2 == parts.count else { return [] }
        let alpha = parts[slash + 1]
        parts.removeSubrange(slash..<parts.count)
        parts.append(alpha)
    }
    return parts
}

private func rgbComponent(_ text: String) -> Double? {
    if text.hasSuffix("%"), let value = cssNumber(String(text.dropLast())) { return clamp(value / 100) }
    guard let value = cssNumber(text) else { return nil }
    return clamp(value / 255)
}
package func normalizedComponent(_ text: String) -> Double? {
    let percentage = text.hasSuffix("%")
    guard let value = cssNumber(percentage ? String(text.dropLast()) : text), value.isFinite else {
        return nil
    }
    return clamp(percentage ? value / 100 : value)
}
private func unitInterval(_ text: String) -> Double? {
    guard text.hasSuffix("%"), let value = cssNumber(String(text.dropLast())) else { return nil }
    return clamp(value / 100)
}
private func clamp(_ value: Double) -> Double { min(1, max(0, value)) }
