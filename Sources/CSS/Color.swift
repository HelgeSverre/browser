import Foundation

/// Parses a CSS Color 4 color into unpremultiplied, gamma-encoded sRGB.
/// `currentColor` intentionally remains unresolved: it is a property-level
/// dependency and is handled by cascade/layout.
package func parseColor(_ source: String) -> SIMD4<Float>? {
    let input = source.trimmingCharacters(in: .cssWhitespace).lowercased()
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

private func splitColorArguments(_ value: String) -> [String] {
    // CSS permits old comma syntax and modern whitespace syntax with `/ alpha`.
    if value.contains(",") {
        guard !value.contains("/") else { return [] }
        return value.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .cssWhitespace) }
    }
    let normalized = value.replacingOccurrences(of: "/", with: " / ")
    var parts = normalized.components(separatedBy: .cssWhitespace).filter { !$0.isEmpty }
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
