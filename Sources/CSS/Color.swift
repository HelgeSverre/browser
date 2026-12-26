import Foundation
import Platform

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
    ColorParser().color(source.trimmingCharacters(in: .cssWhitespace).lowercased())
}

/// Resolves currentcolor at any depth to the color of an element.
package func parseColor(_ source: String, currentColor: SIMD4<Float>) -> SIMD4<Float>? {
    ColorParser(currentColor: currentColor, isDark: false)
        .color(source.trimmingCharacters(in: .cssWhitespace).lowercased())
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

/// Parses a CSS color for gradient stop interpolation while preserving which
/// sRGB-analogous channels or alpha were explicitly specified as `none` (bits 0..3).
package func parseColorStop(_ source: String, currentColor: SIMD4<Float>) -> (
    color: SIMD4<Float>, missing: UInt8
)? {
    let input = source.trimmingCharacters(in: .cssWhitespace).lowercased()
    let parser = ColorParser(currentColor: currentColor, isDark: false)
    guard let rgba = parser.color(input) else { return nil }
    return (rgba, parser.missingChannels(input))
}

/// Whether the text is a color, also one that needs an element.
func isCSSColor(_ source: String) -> Bool {
    ColorParser.standalone.color(source.trimmingCharacters(in: .cssWhitespace).lowercased()) != nil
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
    var currentColor: SIMD4<Float>?
    /// Which side of light-dark() applies.
    var isDark: Bool?

    static let standalone = ColorParser(currentColor: SIMD4(0, 0, 0, 1), isDark: false)

    func color(_ input: String) -> SIMD4<Float>? {
        if input == "currentcolor" { return currentColor }
        if input == "transparent" { return .zero }
        if input.first == "#" { return parseHexColor(String(input.dropFirst())) }
        if let rgb = CSSNamedColors.rgb[input] { return CSS.color(rgb) }
        if let rgba = CSSSystemColors.rgba(input, isDark: isDark ?? false) { return rgba }

        guard let open = input.firstIndex(of: "("), input.last == ")" else { return nil }
        let function = String(input[..<open])
        let body = String(input[input.index(after: open)..<input.index(before: input.endIndex)])
        switch function {
        case "rgb", "rgba": return rgb(body)
        case "hsl", "hsla": return hsl(body)
        case "hwb": return hwb(body)
        case "lab": return lab(body)
        case "lch": return lch(body)
        case "oklab": return oklab(body)
        case "oklch": return oklch(body)
        case "color": return colorFunction(body)
        case "color-mix" where NativeStackLimit().hasSpace: return mix(body)
        case "contrast-color" where NativeStackLimit().hasSpace: return contrastColor(body)
        case "light-dark" where NativeStackLimit().hasSpace: return lightDark(body)
        default: return nil
        }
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

    /// CSS Color 5 §6. Both sides must be valid.
    private func lightDark(_ body: String) -> SIMD4<Float>? {
        let sides = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        guard let isDark, sides.count == 2, let light = color(sides[0]), let dark = color(sides[1]) else {
            return nil
        }
        return isDark ? dark : light
    }

    /// Returns a bitmask of channels written as `none` (bits 0..2 = color, bit 3 = alpha).
    /// Non-RGB color models only preserve missing alpha because their channels are not sRGB.
    func missingChannels(_ input: String) -> UInt8 {
        guard let open = input.firstIndex(of: "("), input.last == ")" else { return 0 }
        let function = String(input[..<open])
        let body = String(input[input.index(after: open)..<input.index(before: input.endIndex)])
        func mask(_ arguments: ColorArguments?, includeRGB: Bool) -> UInt8 {
            guard let arguments, !arguments.isLegacy else { return 0 }
            var bits: UInt8 = 0
            if includeRGB {
                for index in 0..<3 where arguments.isNone(index) { bits |= 1 << index }
            }
            if arguments.isNone(3) { bits |= 1 << 3 }
            return bits
        }
        switch function {
        case "rgb", "rgba":
            return mask(ColorArguments(body, self, channels: rgbChannels), includeRGB: true)
        case "color":
            let text = body.trimmingCharacters(in: .cssWhitespace)
            let tokens = splitTopLevelColorTokens(text)
            if tokens.count >= 6, tokens[0] == "from" {
                guard let origin = color(tokens[1]),
                    let space = PredefinedColorSpace(rawValue: tokens[2])
                else { return 0 }
                return mask(
                    ColorArguments(
                        tokens: Array(tokens[3...]),
                        origin: origin,
                        keywords: space.relativeChannels(for: origin)
                    ),
                    includeRGB: true
                )
            }
            guard let spaceEnd = text.firstIndex(where: isCSSWhitespace) else { return 0 }
            return mask(ColorArguments(String(text[spaceEnd...]), self), includeRGB: true)
        case "hsl", "hsla":
            return mask(ColorArguments(body, self, channels: hslChannels), includeRGB: false)
        case "hwb":
            return mask(ColorArguments(body, self, channels: hwbChannels), includeRGB: false)
        case "lab":
            return mask(ColorArguments(body, self, channels: labChannels), includeRGB: false)
        case "lch":
            return mask(ColorArguments(body, self, channels: lchChannels), includeRGB: false)
        case "oklab", "oklch":
            return mask(ColorArguments(body, self), includeRGB: false)
        case "light-dark" where NativeStackLimit().hasSpace:
            let sides = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
            guard let isDark, sides.count == 2 else { return 0 }
            return missingChannels(isDark ? sides[1] : sides[0])
        default:
            return 0
        }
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

    /// CSS Color 4 §15.5: `xyz` serializes as its alias `xyz-d65`.
    var canonicalName: String { self == .xyz ? "xyz-d65" : rawValue }

    /// Converts gamma-encoded sRGB into three components in this space.
    func fromEncodedSRGB(_ srgb: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .srgb:
            return srgb
        case .srgbLinear:
            return linearSRGB(fromEncoded: srgb)
        case .displayP3:
            return ColorSpaceMath.encodedDisplayP3(fromSRGB: srgb)
        case .a98RGB:
            return ColorSpaceMath.encodedA98RGB(fromSRGB: srgb)
        case .prophotoRGB:
            return ColorSpaceMath.encodedProPhotoRGB(fromSRGB: srgb)
        case .rec2020:
            return ColorSpaceMath.encodedRec2020(fromSRGB: srgb)
        case .xyz, .xyzD65:
            return ColorSpaceMath.linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
        case .xyzD50:
            return ColorSpaceMath.xyzD65ToD50(
                ColorSpaceMath.linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
            )
        }
    }

    /// Channel keywords exposed to `color(from <origin> <space> ...)` (CSS Color 5 §4).
    func relativeChannels(for origin: SIMD4<Float>) -> [String: Double] {
        let components = fromEncodedSRGB(SIMD3(Double(origin.x), Double(origin.y), Double(origin.z)))
        switch self {
        case .xyz, .xyzD50, .xyzD65:
            return ["x": components.x, "y": components.y, "z": components.z, "alpha": Double(origin.w)]
        case .srgb, .srgbLinear, .displayP3, .a98RGB, .prophotoRGB, .rec2020:
            return ["r": components.x, "g": components.y, "b": components.z, "alpha": Double(origin.w)]
        }
    }

    /// Converts three components in this space into gamma-encoded sRGB.
    func toEncodedSRGB(_ c: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .srgb:
            return SIMD3(clamp(c.x), clamp(c.y), clamp(c.z))
        case .srgbLinear:
            return clippedEncodedSRGB(c)
        case .displayP3:
            let lin = SIMD3(inverseSRGBTransfer(c.x), inverseSRGBTransfer(c.y), inverseSRGBTransfer(c.z))
            let xyz = SIMD3(
                0.4865709486482162 * lin.x + 0.26566769316909306 * lin.y + 0.1982172852343625 * lin.z,
                0.2289745640697488 * lin.x + 0.6917385218365064 * lin.y + 0.079286914093745 * lin.z,
                0.04511338185890264 * lin.y + 1.043944368900976 * lin.z
            )
            return clippedEncodedSRGB(xyzD65ToLinearSRGB(xyz))
        case .a98RGB:
            func invA98(_ v: Double) -> Double { (v < 0 ? -1 : 1) * pow(abs(v), 563.0 / 256.0) }
            let lin = SIMD3(invA98(c.x), invA98(c.y), invA98(c.z))
            let xyz = SIMD3(
                0.5766690429101305 * lin.x + 0.1855582379065463 * lin.y + 0.1882286462349947 * lin.z,
                0.29734497525053605 * lin.x + 0.6273635662554661 * lin.y + 0.07529145849399788 * lin.z,
                0.02703136138641234 * lin.x + 0.07068885253582723 * lin.y + 0.9913375368376388 * lin.z
            )
            return clippedEncodedSRGB(xyzD65ToLinearSRGB(xyz))
        case .prophotoRGB:
            func invProPhoto(_ v: Double) -> Double {
                let a = abs(v)
                return a <= 16.0 / 512.0 ? v / 16.0 : (v < 0 ? -1 : 1) * pow(a, 1.8)
            }
            let lin = SIMD3(invProPhoto(c.x), invProPhoto(c.y), invProPhoto(c.z))
            let xyzD50 = SIMD3(
                0.7977604896723027 * lin.x + 0.13518583717574031 * lin.y + 0.0313493495815248 * lin.z,
                0.2880711282292934 * lin.x + 0.7118432178101014 * lin.y + 0.00008565396060525902 * lin.z,
                0.8251046025104601 * lin.z
            )
            return clippedEncodedSRGB(xyzD65ToLinearSRGB(xyzD50ToD65(xyzD50)))
        case .rec2020:
            func invRec2020(_ v: Double) -> Double {
                let alpha = 1.09929682680944
                let beta = 0.018053968510807
                let a = abs(v)
                return a < beta * 4.5 ? v / 4.5 : (v < 0 ? -1 : 1) * pow((a + alpha - 1) / alpha, 1 / 0.45)
            }
            let lin = SIMD3(invRec2020(c.x), invRec2020(c.y), invRec2020(c.z))
            let xyz = SIMD3(
                0.6369580483012914 * lin.x + 0.14461690358620832 * lin.y + 0.1688809751641721 * lin.z,
                0.2627002120112671 * lin.x + 0.6779980715188708 * lin.y + 0.05930171646986196 * lin.z,
                0.028072693049087428 * lin.y + 1.060985057710791 * lin.z
            )
            return clippedEncodedSRGB(xyzD65ToLinearSRGB(xyz))
        case .xyz, .xyzD65:
            return clippedEncodedSRGB(xyzD65ToLinearSRGB(c))
        case .xyzD50:
            return clippedEncodedSRGB(xyzD65ToLinearSRGB(xyzD50ToD65(c)))
        }
    }
}

private func xyzD50ToD65(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(
        0.9554734527042182 * xyz.x - 0.023098536874261423 * xyz.y + 0.0632593086610217 * xyz.z,
        -0.028369706963208136 * xyz.x + 1.0099954580058226 * xyz.y + 0.021041398966943008 * xyz.z,
        0.012314001688319899 * xyz.x - 0.020507696433477912 * xyz.y + 1.3303659366080753 * xyz.z
    )
}

private func xyzD65ToLinearSRGB(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(
        3.2409699419045226 * xyz.x - 1.537383177570094 * xyz.y - 0.4986107602930034 * xyz.z,
        -0.9692436362808796 * xyz.x + 1.8759675015077202 * xyz.y + 0.04155505740717559 * xyz.z,
        0.05563007969699366 * xyz.x - 0.20397695888897652 * xyz.y + 1.0569715142428786 * xyz.z
    )
}

extension ColorParser {
    /// CSS Color 5 §3. Omitted `in <colorspace>` defaults to `in oklab`.
    /// Omitted weights share the unused percentage; rectangular channels and
    /// non-hue polar channels are premultiplied by alpha.
    fileprivate func mix(_ body: String) -> SIMD4<Float>? {
        let arguments = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        guard arguments.count >= 2 else { return nil }
        let firstTokens = splitWhitespace(arguments[0])
        let hasExplicitSpace = firstTokens.first == "in"
        let space: ColorMixSpace
        let colorArguments: ArraySlice<String>
        if hasExplicitSpace {
            guard let parsed = ColorMixSpace(firstTokens) else { return nil }
            space = parsed
            colorArguments = arguments.dropFirst()
        } else {
            space = .oklab
            colorArguments = arguments[...]
        }
        guard !colorArguments.isEmpty else { return nil }
        var items: [(color: SIMD4<Float>, percentage: Double?)] = []
        items.reserveCapacity(colorArguments.count)
        for argument in colorArguments {
            guard let item = mixItem(argument) else { return nil }
            items.append(item)
        }
        if hasExplicitSpace && items.count == 1 {
            var color = items[0].color
            color.w *= Float((items[0].percentage ?? 100) / 100)
            return color
        }
        return space.mix(items)
    }

    private func mixItem(_ argument: String) -> (color: SIMD4<Float>, percentage: Double?)? {
        let parts = splitWhitespace(argument)
        guard (1...2).contains(parts.count) else { return nil }
        if parts.count == 1 {
            guard let color = self.color(parts[0]) else { return nil }
            return (color, nil)
        }
        if let weight = mixPercentage(parts[1]), let color = self.color(parts[0]) {
            return (color, weight)
        }
        guard let weight = mixPercentage(parts[0]), let color = self.color(parts[1])
        else { return nil }
        return (color, weight)
    }

    private func mixPercentage(_ token: String) -> Double? {
        guard let value = CSSLength.calculatedPercentage(token) else { return nil }
        // Only a calculation is clamped to the valid range.
        if token.last == ")" { return min(100, max(0, value)) }
        return (0...100).contains(value) ? value : nil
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
        || CSSSystemColors.rgb[lower] != nil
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
    case "rgb", "rgba", "hsl", "hsla", "hwb":
        if isRelativeColorBody(body) {
            return isCSSColor(lower) ? trimmed : nil
        }
        return serializedCSSColor(lower)
    case "color":
        return serializedColorFunction(body, original: trimmed)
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

private func serializedColorFunction(_ body: String, original: String) -> String? {
    if isRelativeColorBody(body) {
        return isCSSColor("color(\(body))") ? original : nil
    }
    let text = body.trimmingCharacters(in: .cssWhitespace)
    guard let spaceEnd = text.firstIndex(where: isCSSWhitespace) else { return nil }
    let spaceName = String(text[..<spaceEnd])
    guard let space = PredefinedColorSpace(rawValue: spaceName) else { return nil }
    let rest = String(text[spaceEnd...])
    guard let arguments = ColorArguments(rest, ColorParser.standalone), !arguments.isLegacy,
        let c0 = arguments.number(0, percentageReference: 1),
        let c1 = arguments.number(1, percentageReference: 1),
        let c2 = arguments.number(2, percentageReference: 1),
        let alpha = arguments.alpha
    else { return nil }
    func channel(_ index: Int, _ value: Double) -> String {
        arguments.isNone(index) ? "none" : cssOMNumber(value)
    }
    let components = "\(channel(0, c0)) \(channel(1, c1)) \(channel(2, c2))"
    if arguments.isNone(3) {
        return "color(\(space.canonicalName) \(components) / none)"
    }
    if alpha < 1 {
        return "color(\(space.canonicalName) \(components) / \(cssOMNumber(alpha)))"
    }
    return "color(\(space.canonicalName) \(components))"
}

private func serializedColorMix(_ body: String) -> String? {
    guard ColorParser.standalone.color("color-mix(\(body))") != nil else { return nil }
    let arguments = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
    guard arguments.count >= 2 else { return nil }
    let firstTokens = splitWhitespace(arguments[0])
    let space: ColorMixSpace
    let colorArguments: ArraySlice<String>
    if firstTokens.first == "in" {
        guard let parsed = ColorMixSpace(firstTokens) else { return nil }
        space = parsed
        colorArguments = arguments.dropFirst()
    } else {
        space = .oklab
        colorArguments = arguments[...]
    }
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
    if token.last == ")" { return min(100, max(0, value)) }
    return (0...100).contains(value) ? value : nil
}

/// Serializes a parsed CSS color in the legacy CSSOM form used by computed
/// style declarations. Keeping it beside the parser makes script reads agree
/// with the colors that layout and paint consume.
public func serializedCSSColor(_ source: String) -> String? {
    parseColor(source).map(serializedCSSColor)
}

func serializedCSSColor(_ color: SIMD4<Float>) -> String {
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

private func rgbChannels(_ origin: SIMD4<Float>) -> [String: Double] {
    [
        "r": Double(origin.x) * 255, "g": Double(origin.y) * 255, "b": Double(origin.z) * 255,
        "alpha": Double(origin.w),
    ]
}

private func hslChannels(_ origin: SIMD4<Float>) -> [String: Double] {
    let (h, s, l) = srgbToHSL(r: Double(origin.x), g: Double(origin.y), b: Double(origin.z))
    return ["h": h, "s": s * 100, "l": l * 100, "alpha": Double(origin.w)]
}

private func hwbChannels(_ origin: SIMD4<Float>) -> [String: Double] {
    let r = Double(origin.x)
    let g = Double(origin.y)
    let b = Double(origin.z)
    let white = min(r, min(g, b))
    let black = 1 - max(r, max(g, b))
    let (h, _, _) = srgbToHSL(r: r, g: g, b: b)
    let hue = white + black >= 1 - 1e-6 ? 0 : h
    return ["h": hue, "w": white * 100, "b": black * 100, "alpha": Double(origin.w)]
}

private func cieLabComponents(_ origin: SIMD4<Float>) -> SIMD3<Double> {
    let xyzD50 = ColorSpaceMath.xyzD65ToD50(
        ColorSpaceMath.linearSRGBToXYZD65(
            linearSRGB(fromEncoded: SIMD3(Double(origin.x), Double(origin.y), Double(origin.z)))
        )
    )
    return ColorSpaceMath.lab(fromXYZD50: xyzD50)
}

private func labChannels(_ origin: SIMD4<Float>) -> [String: Double] {
    let lab = cieLabComponents(origin)
    return ["l": lab.x, "a": lab.y, "b": lab.z, "alpha": Double(origin.w)]
}

private func lchChannels(_ origin: SIMD4<Float>) -> [String: Double] {
    let lab = cieLabComponents(origin)
    let chroma = hypot(lab.y, lab.z)
    // CSS Color 4's rounded D65->D50 Bradford matrix leaves ~1e-5 residual chroma on sRGB grays.
    let hue = chroma < 1e-4 ? 0 : atan2(lab.z, lab.y) * 180 / .pi
    return ["l": lab.x, "c": chroma, "h": hue < 0 ? hue + 360 : hue, "alpha": Double(origin.w)]
}

extension ColorParser {
    fileprivate func rgb(_ body: String) -> SIMD4<Float>? {
        let arguments = ColorArguments(body, self, channels: rgbChannels)
        guard let arguments, !arguments.isLegacy || arguments.hasSingleType,
            let red = arguments.number(0, percentageReference: 255),
            let green = arguments.number(1, percentageReference: 255),
            let blue = arguments.number(2, percentageReference: 255),
            let alpha = arguments.alpha
        else { return nil }
        return SIMD4(
            Float(clamp(red / 255)),
            Float(clamp(green / 255)),
            Float(clamp(blue / 255)),
            Float(alpha)
        )
    }

    fileprivate func hsl(_ body: String) -> SIMD4<Float>? {
        let arguments = ColorArguments(body, self, channels: hslChannels)
        guard let arguments, let hue = arguments.hue(0),
            // Only the modern syntax has numbers instead of percentages.
            !arguments.isLegacy || arguments.isPercentage(1) && arguments.isPercentage(2),
            let saturation = arguments.number(1, percentageReference: 100),
            let lightness = arguments.number(2, percentageReference: 100),
            let alpha = arguments.alpha
        else { return nil }
        return hslToSRGB(
            hue: hue,
            saturation: clamp(saturation / 100),
            lightness: clamp(lightness / 100),
            alpha: alpha
        )
    }

    fileprivate func hwb(_ body: String) -> SIMD4<Float>? {
        let arguments = ColorArguments(body, self, channels: hwbChannels)
        guard let arguments, !arguments.isLegacy, let hue = arguments.hue(0),
            let white = arguments.number(1, percentageReference: 100).map { clamp($0 / 100) },
            let black = arguments.number(2, percentageReference: 100).map { clamp($0 / 100) },
            let alpha = arguments.alpha
        else { return nil }
        if white + black >= 1 {
            let gray = Float(white / (white + black))
            return SIMD4(gray, gray, gray, Float(alpha))
        }
        let base = hslToSRGB(hue: hue, saturation: 1, lightness: 0.5, alpha: alpha)
        let factor = Float(1 - white - black)
        return SIMD4(
            base.x * factor + Float(white),
            base.y * factor + Float(white),
            base.z * factor + Float(white),
            base.w
        )
    }

    fileprivate func lab(_ body: String) -> SIMD4<Float>? {
        let arguments = ColorArguments(body, self, channels: labChannels)
        guard let arguments, !arguments.isLegacy,
            let lightness = arguments.number(0, percentageReference: 100),
            let a = arguments.number(1, percentageReference: 125),
            let b = arguments.number(2, percentageReference: 125),
            let alpha = arguments.alpha
        else { return nil }
        return cieLabColor(lightness: min(100, max(0, lightness)), a: a, b: b, alpha: alpha)
    }

    fileprivate func lch(_ body: String) -> SIMD4<Float>? {
        let arguments = ColorArguments(body, self, channels: lchChannels)
        guard let arguments, !arguments.isLegacy,
            let lightness = arguments.number(0, percentageReference: 100),
            let chroma = arguments.number(1, percentageReference: 150).map({ max(0, $0) }),
            let hue = arguments.hue(2),
            let alpha = arguments.alpha
        else { return nil }
        let radians = hue * .pi / 180
        return cieLabColor(
            lightness: min(100, max(0, lightness)),
            a: chroma * cos(radians),
            b: chroma * sin(radians),
            alpha: alpha
        )
    }

    fileprivate func colorFunction(_ body: String) -> SIMD4<Float>? {
        let text = body.trimmingCharacters(in: .cssWhitespace)
        let tokens = splitTopLevelColorTokens(text)
        let space: PredefinedColorSpace
        let arguments: ColorArguments
        if tokens.count >= 6, tokens[0] == "from" {
            // CSS Color 5 §4: `color(from <origin-color> <colorspace> <c1> <c2> <c3> [ / <alpha> ]?)`.
            guard NativeStackLimit().hasSpace,
                let origin = color(tokens[1]),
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
        let encoded = space.toEncodedSRGB(SIMD3(c0, c1, c2))
        return SIMD4(Float(encoded.x), Float(encoded.y), Float(encoded.z), Float(alpha))
    }
}

private func cieLabColor(lightness: Double, a: Double, b: Double, alpha: Double) -> SIMD4<Float> {
    // CSS Color 4 §10.2 & §18: CIE Lab (D50) -> XYZ-D50 -> XYZ-D65 -> linear sRGB -> sRGB.
    let kappa = 24389.0 / 27.0
    let epsilon = 216.0 / 24389.0
    let d50White = SIMD3<Double>(0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585)
    let f1 = (lightness + 16.0) / 116.0
    let f0 = a / 500.0 + f1
    let f2 = f1 - b / 200.0
    let f0Cubed = f0 * f0 * f0
    let f2Cubed = f2 * f2 * f2
    let x = f0Cubed > epsilon ? f0Cubed : (116.0 * f0 - 16.0) / kappa
    let y = lightness > kappa * epsilon ? f1 * f1 * f1 : lightness / kappa
    let z = f2Cubed > epsilon ? f2Cubed : (116.0 * f2 - 16.0) / kappa
    let encoded = clippedEncodedSRGB(xyzD65ToLinearSRGB(xyzD50ToD65(SIMD3(x, y, z) * d50White)))
    return SIMD4(Float(encoded.x), Float(encoded.y), Float(encoded.z), Float(alpha))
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
    private let originAlpha: Double

    /// A color function with `channels` also accepts a relative color.
    init?(_ body: String, _ parser: ColorParser, channels: ((SIMD4<Float>) -> [String: Double])? = nil) {
        var tokens = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        var keywords: [String: Double] = [:]
        var originAlpha = 1.0
        isLegacy = tokens.count > 1
        if !isLegacy {
            tokens = splitTopLevelColorTokens(body)
            // CSS Color 5 §4: `from <color> <c1> <c2> <c3> [ / <alpha> ]?`.
            if let channels, tokens.count > 1, tokens[0] == "from" {
                guard NativeStackLimit().hasSpace, let origin = parser.color(tokens[1]) else { return nil }
                keywords = channels(origin)
                originAlpha = Double(origin.w)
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
    init?(tokens: [String], origin: SIMD4<Float>, keywords: [String: Double]) {
        var tokens = tokens
        guard tokens.count == 3 || tokens.count == 5 && tokens[3] == "/" else { return nil }
        if tokens.count == 5 { tokens.remove(at: 3) }
        isLegacy = false
        originAlpha = Double(origin.w)
        var components: [Component] = []
        for token in tokens {
            guard let component = Component(token, isLegacy: false, keywords: keywords) else { return nil }
            components.append(component)
        }
        self.components = components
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

    /// An omitted alpha value is that of the origin color or opaque.
    var alpha: Double? {
        components.count == 4 ? number(3, percentageReference: 1).map(clamp) : originAlpha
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

package func normalizedComponent(_ text: String) -> Double? {
    let percentage = text.hasSuffix("%")
    guard let value = cssNumber(percentage ? String(text.dropLast()) : text), value.isFinite else {
        return nil
    }
    return clamp(percentage ? value / 100 : value)
}

private func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

/// CSS Color 4 §6.2 system color keywords with light and dark scheme sRGB values.
enum CSSSystemColors {
    static let rgb: [String: (light: UInt32, dark: UInt32)] = [
        "canvas": (0xFFFFFF, 0x121212),
        "canvastext": (0x000000, 0xFFFFFF),
        "linktext": (0x0000EE, 0x9E9EFF),
        "visitedtext": (0x551A8B, 0xD0ADF0),
        "activetext": (0xFF0000, 0xFF6666),
        "buttonface": (0xF0F0F0, 0x3B3B3B),
        "buttontext": (0x000000, 0xFFFFFF),
        "buttonborder": (0x767676, 0x858585),
        "field": (0xFFFFFF, 0x3B3B3B),
        "fieldtext": (0x000000, 0xFFFFFF),
        "highlight": (0x0078D7, 0x3A7BD5),
        "highlighttext": (0xFFFFFF, 0xFFFFFF),
        "selecteditem": (0x0078D7, 0x3A7BD5),
        "selecteditemtext": (0xFFFFFF, 0xFFFFFF),
        "mark": (0xFFFF00, 0xFFFF00),
        "marktext": (0x000000, 0x000000),
        "graytext": (0x6D6D6D, 0x8D8D8D),
        "accentcolor": (0x0060DF, 0x4D9BFF),
        "accentcolortext": (0xFFFFFF, 0x000000),
    ]

    static func rgba(_ lower: String, isDark: Bool) -> SIMD4<Float>? {
        guard let pair = rgb[lower] else { return nil }
        return CSS.color(isDark ? pair.dark : pair.light)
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
            if rgb[String(value[start..<index]).asciiLowercased] != nil { return true }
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
