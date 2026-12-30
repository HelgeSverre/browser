import Foundation
import Platform

#if canImport(Darwin)
    import Darwin
#endif

/// Canvas gradients retain the color space distinction after conversion to sRGB.
package struct GradientColor {
    package let rgba: SIMD4<Float>
    package let isLegacy: Bool

    /// A canvas has no associated element, so currentcolor is black and light-dark() is light.
    package init?(_ source: String) {
        let input = source.trimmingCharacters(in: .cssWhitespace).lowercased()
        guard let rgba = ColorParser.standalone.color(input) else { return nil }
        self.rgba = rgba
        isLegacy = usesLegacyColorSyntax(input)
    }
}

/// Parses an absolute CSS color into unpremultiplied, gamma-encoded sRGB. Nil for a color that needs
/// an element, such as currentcolor.
package func parseColor(_ source: String) -> SIMD4<Float>? {
    ColorParser().color(source.trimmingCSSWhitespace().asciiLowercased)
}

/// Resolves currentcolor at any depth to the color of an element.
package func parseColor(_ source: String, currentColor: SIMD4<Float>) -> SIMD4<Float>? {
    ColorParser(currentColor: currentColor, isDark: false)
        .color(source.trimmingCSSWhitespace().asciiLowercased)
}

/// Parses a CSS `scrollbar-color` pair (`<thumb> <track>`). Returns nil for `auto` or invalid values.
package func parseScrollbarColor(_ source: String, currentColor: SIMD4<Float>) -> (
    thumb: SIMD4<Float>, track: SIMD4<Float>
)? {
    let tokens = CSSComponentScanner.splitTopLevelWhitespace(source)
    guard tokens.count == 2,
        let thumb = parseColor(tokens[0], currentColor: currentColor),
        let track = parseColor(tokens[1], currentColor: currentColor)
    else { return nil }
    return (thumb, track)
}

/// Parses a CSS color for gradient stop interpolation while preserving its
/// source-space missing-channel metadata (channel bits 0..3, space tag bits 4..7).
package func parseColorStop(_ source: String, currentColor: SIMD4<Float>) -> (
    color: SIMD4<Float>, missing: UInt8
)? {
    let input = source.trimmingCharacters(in: .cssWhitespace).lowercased()
    let parser = ColorParser(currentColor: currentColor, isDark: false)
    guard let parsed = parser.parsedColor(input) else { return nil }
    return (parsed.toEncodedSRGB(), parsed.encodedMissingMask)
}

/// Whether the text is a color, also one that needs an element.
func isCSSColor(_ source: String) -> Bool {
    ColorParser.standalone.parsedColor(source.trimmingCSSWhitespace().asciiLowercased) != nil
}

/// CSS Color 4 legacy color spaces include both absolute rgb()/hsl()
/// syntaxes and hwb(). Relative colors and color-mix() carry modern color
/// semantics even when all input colors were legacy.
package func usesLegacyColorSyntax(_ input: String) -> Bool {
    guard let open = input.firstIndex(of: "(") else { return true }
    let body = input[input.index(after: open)...]
    switch input[..<open] {
    case "rgb", "rgba", "hsl", "hsla", "hwb":
        return !isRelativeColorBody(String(body))
    case "light-dark":
        return CSSComponentScanner.splitTopLevel(String(body.dropLast()), separator: ",").first
            .map(usesLegacyColorSyntax) ?? false
    default:
        return false
    }
}

/// Parses colors in lowercase without space around them. A color that needs a value which is nil here
/// is not a color.
struct ColorParser {
    private let currentColor: ParsedColor?
    /// Which side of light-dark() applies.
    var isDark: Bool?

    init(currentColor: SIMD4<Float>? = nil, isDark: Bool? = nil) {
        self.currentColor = currentColor.map { ParsedColor(encodedSRGB: $0) }
        self.isDark = isDark
    }

    /// Resolve nested currentColor before conversion to the paint surface's gamut.
    init(elementColor: String?, fallback: SIMD4<Float> = SIMD4(0, 0, 0, 1)) {
        self.currentColor =
            elementColor.flatMap {
                ColorParser().parsedColor($0.trimmingCSSWhitespace().asciiLowercased)
            } ?? ParsedColor(encodedSRGB: fallback)
        self.isDark = false
    }

    static let standalone = ColorParser(currentColor: SIMD4(0, 0, 0, 1), isDark: false)

    func color(_ input: String) -> SIMD4<Float>? {
        parsedColor(input)?.toEncodedSRGB()
    }

    func parsedColor(_ input: String) -> ParsedColor? {
        let utf8 = input.utf8
        if let open = utf8.firstIndex(of: 0x28 /* ( */) {
            guard utf8.last == 0x29 /* ) */ else { return nil }
            let function = input[..<open]
            let bodySlice = input[utf8.index(after: open)..<utf8.index(before: utf8.endIndex)]
            switch function {
            case "oklch": return oklchParsed(bodySlice)
            case "oklab": return oklabParsed(bodySlice)
            case "rgb", "rgba": return rgbParsed(String(bodySlice))
            case "hsl", "hsla": return hslParsed(String(bodySlice))
            case "hwb": return hwbParsed(String(bodySlice))
            case "lab": return labParsed(String(bodySlice))
            case "lch": return lchParsed(String(bodySlice))
            case "color": return colorFunctionParsed(String(bodySlice))
            case "color-mix" where NativeStackLimit().hasSpace: return parsedMix(String(bodySlice))
            case "contrast-color" where NativeStackLimit().hasSpace:
                return contrastColor(String(bodySlice)).map { ParsedColor(encodedSRGB: $0) }
            case "light-dark" where NativeStackLimit().hasSpace:
                return lightDarkParsed(String(bodySlice))
            default: return nil
            }
        }
        if utf8.first == 0x23 /* # */ {
            return parseHexColor(utf8.dropFirst()).map { ParsedColor(encodedSRGB: $0) }
        }
        if input == "currentcolor" { return currentColor }
        if input == "transparent" { return .zero }
        if let rgb = CSSNamedColors.rgb[input] { return ParsedColor(encodedSRGB: CSS.color(rgb)) }
        if let system = CSSSystemColor(rawValue: input) {
            return ParsedColor(encodedSRGB: system.rgba(isDark: isDark ?? false))
        }
        return nil
    }

    /// CSS Color 5 §7. Selects white or black with higher WCAG 2.1 contrast.
    private func contrastColor(_ body: String) -> SIMD4<Float>? {
        let trimmed = body.trimmingCharacters(in: .cssWhitespace)
        guard !trimmed.isEmpty,
            CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true).count == 1,
            let source = color(trimmed)
        else { return nil }
        let luminance = Self.relativeLuminance(source)
        let contrastWithWhite = (1.0 + 0.05) / (luminance + 0.05)
        let contrastWithBlack = (luminance + 0.05) / (0.0 + 0.05)
        return contrastWithBlack > contrastWithWhite ? SIMD4(0, 0, 0, 1) : SIMD4(1, 1, 1, 1)
    }

    private static func relativeLuminance(_ srgb: SIMD4<Float>) -> Double {
        func linearize(_ channel: Float) -> Double {
            let c = min(max(Double(channel), 0), 1)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(srgb.x) + 0.7152 * linearize(srgb.y) + 0.0722 * linearize(srgb.z)
    }

    /// CSS Color 5 §6. Both sides must be valid; retains the active side's native space and missing channels.
    private func lightDarkParsed(_ body: String) -> ParsedColor? {
        let sides = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        guard let isDark, sides.count == 2,
            let light = parsedColor(sides[0]),
            let dark = parsedColor(sides[1])
        else {
            return nil
        }
        return isDark ? dark : light
    }

    /// Returns an encoded bitmask of missing (`none`) channels and source color space
    /// (bits 0..2 = native color channels, bit 3 = alpha, bits 4..7 = space tag).
    func missingChannels(_ input: String) -> UInt8 {
        parsedColor(input)?.encodedMissingMask ?? 0
    }
}

enum PredefinedColorSpace: String {
    case srgb
    case srgbLinear = "srgb-linear"
    case displayP3 = "display-p3"
    case a98RGB = "a98-rgb"
    case prophotoRGB = "prophoto-rgb"
    case rec2020
    case xyz
    case xyzD50 = "xyz-d50"
    case xyzD65 = "xyz-d65"

    var nativeSpace: ParsedColor.Space {
        switch self {
        case .srgb: .srgb
        case .srgbLinear: .srgbLinear
        case .displayP3: .displayP3
        case .a98RGB: .a98RGB
        case .prophotoRGB: .prophotoRGB
        case .rec2020: .rec2020
        case .xyz, .xyzD65: .xyzD65
        case .xyzD50: .xyzD50
        }
    }

    /// Channel keywords exposed to `color(from <origin> <space> ...)` (CSS Color 5 §4).
    func relativeChannels(for origin: ParsedColor) -> [String: Double] {
        let components = origin.converted(to: nativeSpace).components
        switch self {
        case .xyz, .xyzD50, .xyzD65:
            return ["x": components.x, "y": components.y, "z": components.z, "alpha": origin.alpha]
        case .srgb, .srgbLinear, .displayP3, .a98RGB, .prophotoRGB, .rec2020:
            return ["r": components.x, "g": components.y, "b": components.z, "alpha": origin.alpha]
        }
    }

    /// Converts three components in this space into gamma-encoded sRGB.
    func toEncodedSRGB(_ c: SIMD3<Double>) -> SIMD3<Double> {
        ColorSpaceMath.toSRGB(c, from: nativeSpace)
    }
}

/// CSS Color 5 §3. One or more colors, with an optional interpolation method.
private func colorMixArguments(_ body: String) -> (ColorMixSpace, ArraySlice<String>)? {
    let items = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
    guard let first = items.first, !items.contains("") else { return nil }
    let tokens = splitWhitespace(first)
    if tokens.first != "in" { return (.oklab, items[...]) }
    guard items.count > 1, let space = ColorMixSpace(tokens) else { return nil }
    return (space, items.dropFirst())
}

extension ColorParser {
    fileprivate func parsedMix(_ body: String) -> ParsedColor? {
        guard let (space, colorArguments) = colorMixArguments(body) else { return nil }
        var items: [(color: ParsedColor, percentage: Double?)] = []
        items.reserveCapacity(colorArguments.count)
        for argument in colorArguments {
            guard let item = mixItem(argument) else { return nil }
            items.append(item)
        }
        if items.count == 1 {
            var color = items[0].color.converted(to: space.nativeSpace)
            if (color.missing & (1 << 3)) == 0 {
                color.alpha *= (items[0].percentage ?? 100) / 100
            }
            return color
        }
        return space.mixParsed(items)
    }

    private func mixItem(_ argument: String) -> (color: ParsedColor, percentage: Double?)? {
        let parts = splitWhitespace(argument)
        guard (1...2).contains(parts.count) else { return nil }
        if parts.count == 1 {
            guard let color = self.parsedColor(parts[0]) else { return nil }
            return (color, nil)
        }
        if let weight = parseMixPercentage(parts[1]), let color = self.parsedColor(parts[0]) {
            return (color, weight)
        }
        guard let weight = parseMixPercentage(parts[0]), let color = self.parsedColor(parts[1])
        else { return nil }
        return (color, weight)
    }
}

/// Serializes a specified CSS color per CSS Color 4 §15 / CSS Color 5 §2.4.
/// Legacy sRGB syntaxes serialize to `rgb(...)`/`rgba(...)` (keywords stay lowercase);
/// `color(<space> ...)`, `color-mix(...)`, `oklab(...)`, `oklch(...)`, `light-dark(...)`,
/// and relative colors keep their specified modern form without eager flattening.
func serializedSpecifiedCSSColor(_ source: String) -> String? {
    let trimmed = source.trimmingCharacters(in: .cssWhitespace)
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.asciiLowercased
    if lower == "transparent" || lower == "currentcolor" || CSSNamedColors.rgb[lower] != nil
        || CSSSystemColor(rawValue: lower) != nil
    {
        return lower
    }
    if lower.first == "#" {
        return serializedCSSColor(lower)
    }
    guard let open = lower.firstIndex(of: "("), lower.last == ")" else { return nil }
    let function = String(lower[..<open])
    let body = String(lower[lower.index(after: open)..<lower.index(before: lower.endIndex)])
    switch function {
    case "rgb", "rgba", "hsl", "hsla", "hwb", "color":
        if isRelativeColorBody(body) {
            return isCSSColor(lower) ? trimmed : nil
        }
        return computedCSSColor(lower)
    case "color-mix":
        return serializedColorMix(body)
    case "contrast-color":
        let trimmed = body.trimmingCharacters(in: .cssWhitespace)
        guard !trimmed.isEmpty,
            CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true).count == 1,
            let inner = serializedSpecifiedCSSColor(trimmed)
        else { return nil }
        return "contrast-color(\(inner))"
    case "light-dark":
        let sides = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        guard sides.count == 2,
            let light = serializedSpecifiedCSSColor(sides[0]),
            let dark = serializedSpecifiedCSSColor(sides[1])
        else { return nil }
        return "light-dark(\(light), \(dark))"
    case "lab", "lch", "oklab", "oklch":
        return isCSSColor(lower) ? trimmed : nil
    default:
        return nil
    }
}

private func isRelativeColorBody(_ body: String) -> Bool {
    let trimmed = body.trimmingCharacters(in: .cssWhitespace)
    guard trimmed.hasPrefix("from") else { return false }
    return trimmed.dropFirst(4).first.map(isCSSWhitespace) == true
}

private func serializedColorMix(_ body: String) -> String? {
    guard ColorParser.standalone.color("color-mix(\(body))") != nil else { return nil }
    guard let (space, colorArguments) = colorMixArguments(body) else { return nil }
    let spaceText = space.serialized

    var parsed: [(color: String, percentage: Double?)] = []
    for item in colorArguments {
        let parts = splitWhitespace(item)
        guard (1...2).contains(parts.count) else { return nil }
        if parts.count == 1 {
            guard let color = serializedSpecifiedCSSColor(parts[0]) else { return nil }
            parsed.append((color, nil))
        } else if let weight = parseMixPercentage(parts[1]),
            let color = serializedSpecifiedCSSColor(parts[0])
        {
            parsed.append((color, weight))
        } else if let weight = parseMixPercentage(parts[0]),
            let color = serializedSpecifiedCSSColor(parts[1])
        {
            parsed.append((color, weight))
        } else {
            return nil
        }
    }

    func format(_ color: String, _ percentage: Double?) -> String {
        guard let percentage else { return color }
        return "\(color) \(cssOMNumber(percentage))%"
    }

    // CSS Color 5 §2.4: normalize omitted / complementary 2-color percentages.
    if parsed.count == 2 {
        var p1 = parsed[0].percentage
        var p2 = parsed[1].percentage
        if p1 == nil, let right = p2 {
            p1 = 100 - right
            p2 = nil
        } else if let left = p1, let right = p2, abs((left + right) - 100) < 1e-9 {
            p2 = nil
        }
        if let left = p1, p2 == nil, abs(left - 50) < 1e-9 {
            p1 = nil
        }
        let first = format(parsed[0].color, p1)
        let second = format(parsed[1].color, p2)
        return "color-mix(\(spaceText), \(first), \(second))"
    }

    let formatted = parsed.map { format($0.color, $0.percentage) }.joined(separator: ", ")
    return "color-mix(\(spaceText), \(formatted))"
}

private func parseMixPercentage(_ token: String) -> Double? {
    guard let value = CSSLength.calculatedPercentage(token) else { return nil }
    // Only a calculation is clamped to the valid range.
    if token.last == ")" { return min(100, max(0, value)) }
    return (0...100).contains(value) ? value : nil
}

extension ParsedColor {
    /// CSS Color 4 §16. HSL and HWB use sRGB unless doing so would lose a missing component.
    fileprivate func modernText(number: (Double) -> String) -> String {
        let cylindricalSRGB = space == .hsl || space == .hwb
        if cylindricalSRGB && missing == 0 {
            return converted(to: .srgb).modernText(number: number)
        }
        var values = (0..<3).map { channel in
            if missing & (1 << channel) != 0 { return "none" }
            if cylindricalSRGB && channel != 0 { return number(components[channel] * 100) + "%" }
            return number(components[channel])
        }.joined(separator: " ")
        if missing & 8 != 0 {
            values += " / none"
        } else if alpha != 1 {
            values += " / " + number(alpha)
        }
        switch space {
        case .hsl, .hwb, .lab, .lch, .oklab, .oklch: return "\(space.rawValue)(\(values))"
        default: return "color(\(space.rawValue) \(values))"
        }
    }
}

/// Serialize modern colors in their computed color space. Only legacy colors round to byte channels.
func computedCSSColor(
    _ value: String,
    elementColor: String? = nil,
    number: (Double) -> String = cssOMNumber
) -> String? {
    let input = value.trimmingCSSWhitespace().asciiLowercased
    if input == "currentcolor", let elementColor { return computedCSSColor(elementColor, number: number) }
    let parser = input.contains("currentcolor") ? ColorParser(elementColor: elementColor) : .standalone
    guard let color = parser.parsedColor(input) else { return nil }
    if color.missing == 0 && (usesLegacyColorSyntax(input) || input.hasPrefix("contrast-color(")) {
        return serializedCSSColor(color.toEncodedSRGB())
    }
    return color.modernText(number: number)
}

/// Legacy sRGB serialization for callers that consume an absolute paint color.
public func serializedCSSColor(_ source: String) -> String? {
    parseColor(source).map(serializedCSSColor)
}

private func formatAlpha(_ alpha: Double) -> String {
    if alpha == 0 { return alpha.sign == .minus ? "-0" : "0" }
    #if canImport(Darwin)
        var buffer = (
            CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0),
            CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0),
            CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0),
            CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0), CChar(0)
        )
        return withUnsafeMutableBytes(of: &buffer) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                return String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), alpha)
            }
            let written = withVaList([alpha]) {
                vsnprintf(base, raw.count, "%.6g", $0)
            }
            guard written >= 0 else {
                return String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), alpha)
            }
            let length = min(Int(written), raw.count)
            // Ensure POSIX decimal point even if the process LC_NUMERIC locale uses a comma.
            for i in 0..<length where raw[i] == 0x2C /* , */ {
                raw[i] = 0x2E /* . */
            }
            return String(decoding: raw.prefix(length), as: UTF8.self)
        }
    #else
        return String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), alpha)
    #endif
}

func serializedCSSColor(_ color: SIMD4<Float>) -> String {
    let red = Int((Double(color.x) * 255).rounded())
    let green = Int((Double(color.y) * 255).rounded())
    let blue = Int((Double(color.z) * 255).rounded())
    let alpha = Double(color.w)
    guard alpha < 1 else { return "rgb(\(red), \(green), \(blue))" }
    let opacity = formatAlpha(alpha)
    return "rgba(\(red), \(green), \(blue), \(opacity))"
}

@inline(__always)
private func hexNibble(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: byte &- 0x30
    case 0x41...0x46: byte &- 0x37
    case 0x61...0x66: byte &- 0x57
    default: nil
    }
}

private func parseHexColor(_ bytes: Substring.UTF8View) -> SIMD4<Float>? {
    let count = bytes.count
    guard count == 3 || count == 4 || count == 6 || count == 8 else { return nil }
    var i = bytes.startIndex
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let a: UInt8
    if count <= 4 {
        guard let rn = hexNibble(bytes[i]) else { return nil }
        bytes.formIndex(after: &i)
        guard let gn = hexNibble(bytes[i]) else { return nil }
        bytes.formIndex(after: &i)
        guard let bn = hexNibble(bytes[i]) else { return nil }
        r = rn &* 17
        g = gn &* 17
        b = bn &* 17
        if count == 4 {
            bytes.formIndex(after: &i)
            guard let an = hexNibble(bytes[i]) else { return nil }
            a = an &* 17
        } else {
            a = 255
        }
    } else {
        guard let r0 = hexNibble(bytes[i]) else { return nil }
        bytes.formIndex(after: &i)
        guard let r1 = hexNibble(bytes[i]) else { return nil }
        bytes.formIndex(after: &i)
        guard let g0 = hexNibble(bytes[i]) else { return nil }
        bytes.formIndex(after: &i)
        guard let g1 = hexNibble(bytes[i]) else { return nil }
        bytes.formIndex(after: &i)
        guard let b0 = hexNibble(bytes[i]) else { return nil }
        bytes.formIndex(after: &i)
        guard let b1 = hexNibble(bytes[i]) else { return nil }
        r = (r0 &<< 4) | r1
        g = (g0 &<< 4) | g1
        b = (b0 &<< 4) | b1
        if count == 8 {
            bytes.formIndex(after: &i)
            guard let a0 = hexNibble(bytes[i]) else { return nil }
            bytes.formIndex(after: &i)
            guard let a1 = hexNibble(bytes[i]) else { return nil }
            a = (a0 &<< 4) | a1
        } else {
            a = 255
        }
    }
    return SIMD4<Float>(
        Float(r) / 255,
        Float(g) / 255,
        Float(b) / 255,
        count == 4 || count == 8 ? Float(a) / 255 : 1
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

private func rgbChannels(_ origin: ParsedColor) -> [String: Double] {
    let rgb = origin.converted(to: .srgb).components
    return [
        "r": rgb.x * 255, "g": rgb.y * 255, "b": rgb.z * 255,
        "alpha": origin.alpha,
    ]
}

private func hslChannels(_ origin: ParsedColor) -> [String: Double] {
    let hsl = origin.converted(to: .hsl).components
    return ["h": hsl.x.isNaN ? 0 : hsl.x, "s": hsl.y * 100, "l": hsl.z * 100, "alpha": origin.alpha]
}

private func hwbChannels(_ origin: ParsedColor) -> [String: Double] {
    let hwb = origin.converted(to: .hwb).components
    return ["h": hwb.x.isNaN ? 0 : hwb.x, "w": hwb.y * 100, "b": hwb.z * 100, "alpha": origin.alpha]
}

private func labChannels(_ origin: ParsedColor) -> [String: Double] {
    let lab = origin.converted(to: .lab).components
    return ["l": lab.x, "a": lab.y, "b": lab.z, "alpha": origin.alpha]
}

private func lchChannels(_ origin: ParsedColor) -> [String: Double] {
    let lch = origin.converted(to: .lch).components
    let hue = lch.z.isNaN ? 0 : lch.z
    return ["l": lch.x, "c": lch.y, "h": hue < 0 ? hue + 360 : hue, "alpha": origin.alpha]
}

extension ColorParser {
    fileprivate func rgbParsed(_ body: String) -> ParsedColor? {
        let arguments = ColorArguments(body, self, channels: rgbChannels)
        guard let arguments, !arguments.isLegacy || arguments.hasSingleType,
            let red = arguments.unitChannel(0, scale: 255),
            let green = arguments.unitChannel(1, scale: 255),
            let blue = arguments.unitChannel(2, scale: 255),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: .srgb,
            components: SIMD3(red, green, blue),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }

    fileprivate func hslParsed(_ body: String) -> ParsedColor? {
        let arguments = ColorArguments(body, self, channels: hslChannels)
        guard let arguments, let hue = arguments.hue(0),
            // Only the modern syntax has numbers instead of percentages.
            !arguments.isLegacy || arguments.isPercentage(1) && arguments.isPercentage(2),
            let saturation = arguments.unitChannel(1, scale: 100),
            let lightness = arguments.unitChannel(2, scale: 100),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: .hsl,
            components: SIMD3(hue, saturation, lightness),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }

    fileprivate func hwbParsed(_ body: String) -> ParsedColor? {
        let arguments = ColorArguments(body, self, channels: hwbChannels)
        guard let arguments, !arguments.isLegacy, let hue = arguments.hue(0),
            let white = arguments.unitChannel(1, scale: 100),
            let black = arguments.unitChannel(2, scale: 100),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: .hwb,
            components: SIMD3(hue, white, black),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }

    fileprivate func labParsed(_ body: String) -> ParsedColor? {
        let arguments = ColorArguments(body, self, channels: labChannels)
        guard let arguments, !arguments.isLegacy,
            let lightness = arguments.number(0, percentageReference: 100),
            let a = arguments.number(1, percentageReference: 125),
            let b = arguments.number(2, percentageReference: 125),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: .lab,
            components: SIMD3(
                arguments.isNone(0) ? 0 : min(100, max(0, lightness)),
                arguments.isNone(1) ? 0 : a,
                arguments.isNone(2) ? 0 : b
            ),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }

    fileprivate func lchParsed(_ body: String) -> ParsedColor? {
        let arguments = ColorArguments(body, self, channels: lchChannels)
        guard let arguments, !arguments.isLegacy,
            let lightness = arguments.number(0, percentageReference: 100),
            let chroma = arguments.number(1, percentageReference: 150).map({ max(0, $0) }),
            let hue = arguments.hue(2),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: .lch,
            components: SIMD3(
                arguments.isNone(0) ? 0 : min(100, max(0, lightness)),
                arguments.isNone(1) ? 0 : chroma,
                arguments.isNone(2) ? 0 : hue
            ),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }

    fileprivate func colorFunctionParsed(_ body: String) -> ParsedColor? {
        let text = body.trimmingCharacters(in: .cssWhitespace)
        let tokens = splitTopLevelColorTokens(text)
        let space: PredefinedColorSpace
        let arguments: ColorArguments
        if tokens.count >= 6, tokens[0] == "from" {
            // CSS Color 5 §4: `color(from <origin-color> <colorspace> <c1> <c2> <c3> [ / <alpha> ]?)`.
            guard NativeStackLimit().hasSpace,
                let origin = parsedColor(tokens[1]),
                let parsedSpace = PredefinedColorSpace(rawValue: tokens[2]),
                let parsedArguments = ColorArguments(
                    tokens: Array(tokens[3...]),
                    origin: origin,
                    keywords: parsedSpace.relativeChannels(for: origin)
                )
            else { return nil }
            space = parsedSpace
            arguments = parsedArguments
        } else {
            guard let spaceEnd = text.firstIndex(where: isCSSWhitespace),
                let parsedSpace = PredefinedColorSpace(rawValue: String(text[..<spaceEnd])),
                let parsedArguments = ColorArguments(String(text[spaceEnd...]), self),
                !parsedArguments.isLegacy
            else { return nil }
            space = parsedSpace
            arguments = parsedArguments
        }
        guard let c0 = arguments.number(0, percentageReference: 1),
            let c1 = arguments.number(1, percentageReference: 1),
            let c2 = arguments.number(2, percentageReference: 1),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: space.nativeSpace,
            components: SIMD3(
                arguments.isNone(0) ? 0 : c0,
                arguments.isNone(1) ? 0 : c1,
                arguments.isNone(2) ? 0 : c2
            ),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }
}

func hslToSRGB(hue: Double, saturation: Double, lightness: Double, alpha: Double) -> SIMD4<Float> {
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

/// The three components and the alpha value of a color function.
struct ColorArguments {
    private enum Component {
        case none
        case number(Double)
        case percentage(Double)
        case angle(Double)

        /// `keywords` has the channels of the color that a relative color starts from.
        init?(_ text: String, isLegacy: Bool, keywords: [String: Double]) {
            if text == "none" {
                // Without interpolation a missing component is zero.
                guard !isLegacy else { return nil }
                self = .none
            } else if let number = cssNumber(text) ?? keywords[text] {
                self = .number(number)
            } else {
                // A calculation with a relative length would need an element.
                guard let value = CSSMathContext(keywords: keywords).evaluate(text), !value.isRelative else {
                    return nil
                }
                if let number = value.value(as: nil) {
                    self = .number(number)
                } else if let percentage = value.value(as: .percent) {
                    self = .percentage(percentage)
                } else if let degrees = value.value(as: .angle) {
                    self = .angle(degrees)
                } else {
                    return nil
                }
            }
        }
    }

    /// Whether commas separate the components.
    let isLegacy: Bool
    private let components: [Component]
    private let originAlpha: Double?

    /// A color function with `channels` also accepts a relative color.
    init?(_ body: String, _ parser: ColorParser, channels: ((ParsedColor) -> [String: Double])? = nil) {
        var tokens = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        var keywords: [String: Double] = [:]
        var originAlpha: Double?
        isLegacy = tokens.count > 1
        if !isLegacy {
            tokens = splitTopLevelColorTokens(body)
            // CSS Color 5 §4: `from <color> <c1> <c2> <c3> [ / <alpha> ]?`.
            if let channels, tokens.count > 1, tokens[0] == "from" {
                guard NativeStackLimit().hasSpace, let origin = parser.parsedColor(tokens[1]) else {
                    return nil
                }
                keywords = channels(origin)
                originAlpha = origin.alpha
                tokens.removeFirst(2)
            }
            guard tokens.count == 3 || tokens.count == 5 && tokens[3] == "/" else { return nil }
            if tokens.count == 5 { tokens.remove(at: 3) }
        }
        guard (3...4).contains(tokens.count) else { return nil }
        self.originAlpha = originAlpha
        var components: [Component] = []
        for token in tokens {
            guard let component = Component(token, isLegacy: isLegacy, keywords: keywords) else { return nil }
            components.append(component)
        }
        self.components = components
    }

    /// Initializes from pre-split modern tokens whose `from <origin> <space>` prefix was consumed.
    init?(tokens: [String], origin: ParsedColor, keywords: [String: Double]) {
        var tokens = tokens
        guard tokens.count == 3 || tokens.count == 5 && tokens[3] == "/" else { return nil }
        if tokens.count == 5 { tokens.remove(at: 3) }
        isLegacy = false
        originAlpha = origin.alpha
        var components: [Component] = []
        for token in tokens {
            guard let component = Component(token, isLegacy: false, keywords: keywords) else { return nil }
            components.append(component)
        }
        self.components = components
    }

    var missingMask: UInt8 {
        guard !isLegacy else { return 0 }
        var bits: UInt8 = 0
        for index in 0..<4 where isNone(index) {
            bits |= 1 << index
        }
        return bits
    }

    func number(_ index: Int, percentageReference: Double) -> Double? {
        switch components[index] {
        case .none: 0
        case .number(let value): value
        case .percentage(let value): value * percentageReference / 100
        case .angle: nil
        }
    }

    func isNone(_ index: Int) -> Bool {
        guard index < components.count else { return false }
        if case .none = components[index] { return true }
        return false
    }

    /// In degrees from 0 up to 360.
    func hue(_ index: Int) -> Double? {
        switch components[index] {
        case .none: return 0
        case .number(let value), .angle(let value):
            let hue = value.truncatingRemainder(dividingBy: 360)
            return hue < 0 ? hue + 360 : hue
        case .percentage: return nil
        }
    }

    /// CSS Color 5 §4. Relative RGB, HSL and HWB retain out-of-gamut channels until paint.
    fileprivate func unitChannel(_ index: Int, scale: Double) -> Double? {
        guard let value = number(index, percentageReference: scale) else { return nil }
        return originAlpha == nil ? clamp(value / scale) : value / scale
    }

    /// An omitted alpha value is that of the origin color or opaque.
    var alpha: Double? {
        components.count == 4 ? number(3, percentageReference: 1).map(clamp) : originAlpha ?? 1
    }

    func isPercentage(_ index: Int) -> Bool {
        if case .percentage = components[index] { true } else { false }
    }

    /// Whether the three components are all numbers or all percentages.
    var hasSingleType: Bool {
        isPercentage(0) == isPercentage(1) && isPercentage(1) == isPercentage(2)
    }
}

/// Splits a CSS color function body at top-level whitespace and top-level `/`,
/// keeping balanced `(...)` groups (such as nested `rgb(...)` or `calc(...)`) intact.
private func splitTopLevelColorTokens(_ text: String) -> [String] {
    let bytes = text.utf8
    var tokens: [String] = []
    var start: String.Index?
    var depth = 0
    for index in bytes.indices {
        let byte = bytes[index]
        let isSlash = byte == UInt8(ascii: "/")
        if depth == 0, isSlash || byte == 0x20 || (0x09...0x0D).contains(byte) {
            if let first = start { tokens.append(String(text[first..<index])) }
            if isSlash { tokens.append("/") }
            start = nil
            continue
        }
        if byte == UInt8(ascii: "(") { depth += 1 }
        if byte == UInt8(ascii: ")") { depth = max(0, depth - 1) }
        start = start ?? index
    }
    if let start { tokens.append(String(text[start...])) }
    return tokens
}

func srgbToHSL(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
    let maxC = max(r, max(g, b))
    let minC = min(r, min(g, b))
    let delta = maxC - minC
    let lightness = (maxC + minC) / 2
    guard delta > 0 else { return (0, 0, lightness) }
    let denominator = 1 - abs(2 * lightness - 1)
    let saturation = denominator != 0 ? delta / denominator : 0
    var hue: Double
    if maxC == r {
        hue = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6))
    } else if maxC == g {
        hue = 60 * (((b - r) / delta) + 2)
    } else {
        hue = 60 * (((r - g) / delta) + 4)
    }
    // CSS Color 4 §7.2. Negative saturation reverses the hue for out-of-gamut colors.
    if saturation < 0 { hue += 180 }
    return (HueInterpolationMethod.normalized(hue), abs(saturation), lightness)
}

package func normalizedComponent(_ text: String) -> Double? {
    let percentage = text.hasSuffix("%")
    guard let value = cssNumber(percentage ? String(text.dropLast()) : text), value.isFinite else {
        return nil
    }
    return clamp(percentage ? value / 100 : value)
}

private func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

/// CSS Color 4 §6.2 system color keywords with light and dark scheme sRGB values.
package enum CSSSystemColor: String {
    case canvas
    case canvasText = "canvastext"
    case linkText = "linktext"
    case visitedText = "visitedtext"
    case activeText = "activetext"
    case buttonFace = "buttonface"
    case buttonText = "buttontext"
    case buttonBorder = "buttonborder"
    case field
    case fieldText = "fieldtext"
    case highlight
    case highlightText = "highlighttext"
    case selectedItem = "selecteditem"
    case selectedItemText = "selecteditemtext"
    case mark
    case markText = "marktext"
    case grayText = "graytext"
    case accentColor = "accentcolor"
    case accentColorText = "accentcolortext"

    package func rgba(isDark: Bool) -> SIMD4<Float> {
        let rgb: UInt32 =
            switch self {
            case .canvas: isDark ? 0x121212 : 0xFFFFFF
            case .canvasText: isDark ? 0xFFFFFF : 0x000000
            case .linkText: isDark ? 0x9E9EFF : 0x0000EE
            case .visitedText: isDark ? 0xD0ADF0 : 0x551A8B
            case .activeText: isDark ? 0xFF6666 : 0xFF0000
            case .buttonFace: isDark ? 0x6B6B6B : 0xEFEFEF
            case .buttonText: isDark ? 0xFFFFFF : 0x000000
            case .buttonBorder: isDark ? 0x858585 : 0x767676
            case .field: isDark ? 0x3B3B3B : 0xFFFFFF
            case .fieldText: isDark ? 0xFFFFFF : 0x000000
            case .highlight: isDark ? 0x3A7BD5 : 0x0078D7
            case .highlightText: 0xFFFFFF
            case .selectedItem: isDark ? 0x3A7BD5 : 0x0078D7
            case .selectedItemText: 0xFFFFFF
            case .mark: 0xFFFF00
            case .markText: 0x000000
            case .grayText: isDark ? 0x8D8D8D : 0x6D6D6D
            case .accentColor: isDark ? 0x4D9BFF : 0x0060DF
            case .accentColorText: isDark ? 0x000000 : 0xFFFFFF
            }
        return CSS.color(rgb)
    }

    static func containsKeyword(in value: String) -> Bool {
        var index = value.startIndex
        while index < value.endIndex {
            guard isIdentByte(value.utf8[index]) else {
                index = value.index(after: index)
                continue
            }
            let start = index
            while index < value.endIndex, isIdentByte(value.utf8[index]) {
                index = value.index(after: index)
            }
            if Self(rawValue: String(value[start..<index]).asciiLowercased) != nil { return true }
        }
        return false
    }

    static func isIdentByte(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x2D
            || byte == 0x5F
    }
}
