import Foundation
import Platform

/// Parses an absolute CSS color into unpremultiplied, gamma-encoded sRGB.
/// `currentColor` intentionally remains unresolved: it is a property-level
/// dependency and is handled by cascade/layout.
package func parseColor(_ source: String) -> SIMD4<Float>? {
    return parseNormalizedColor(source.trimmingCharacters(in: .cssWhitespace).lowercased())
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
    return SIMD4<Float>(Float(rgb.0 + m), Float(rgb.1 + m), Float(rgb.2 + m), Float(alpha))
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
