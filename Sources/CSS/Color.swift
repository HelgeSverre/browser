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

/// Whether the text is a color, also one that needs an element.
func isCSSColor(_ source: String) -> Bool {
    ColorParser.standalone.color(source.trimmingCharacters(in: .cssWhitespace).lowercased()) != nil
}

/// CSS Color 4 legacy color spaces include both absolute rgb()/hsl()
/// syntaxes and hwb(). Relative colors and color-mix() carry modern color
/// semantics even when all input colors were legacy.
private func usesLegacyColorSyntax(_ input: String) -> Bool {
    guard let open = input.firstIndex(of: "(") else { return true }
    let body = input[input.index(after: open)...]
    switch input[..<open] {
    case "rgb", "rgba", "hsl", "hsla", "hwb":
        return !body.drop(while: isCSSWhitespace).hasPrefix("from")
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

        guard let open = input.firstIndex(of: "("), input.last == ")" else { return nil }
        let function = String(input[..<open])
        let body = String(input[input.index(after: open)..<input.index(before: input.endIndex)])
        switch function {
        case "rgb", "rgba": return rgb(body)
        case "hsl", "hsla": return hsl(body)
        case "hwb": return hwb(body)
        case "oklab": return oklab(body)
        case "oklch": return oklch(body)
        case "color": return colorFunction(body)
        case "color-mix" where NativeStackLimit().hasSpace: return mix(body)
        case "light-dark" where NativeStackLimit().hasSpace: return lightDark(body)
        default: return nil
        }
    }

    /// CSS Color 5 §6. Both sides must be valid.
    private func lightDark(_ body: String) -> SIMD4<Float>? {
        let sides = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        guard let isDark, sides.count == 2, let light = color(sides[0]), let dark = color(sides[1]) else {
            return nil
        }
        return isDark ? dark : light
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

extension ColorParser {
    /// CSS Color 5 §3. Omitted weights share the unused percentage. Interpolate in
    /// premultiplied rectangular space, then apply any remaining transparency to
    /// alpha alone.
    fileprivate func mix(_ body: String) -> SIMD4<Float>? {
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

extension ColorParser {
    fileprivate func rgb(_ body: String) -> SIMD4<Float>? {
        let arguments = ColorArguments(body, self) { origin in
            [
                "r": Double(origin.x) * 255, "g": Double(origin.y) * 255, "b": Double(origin.z) * 255,
                "alpha": Double(origin.w),
            ]
        }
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
        let arguments = ColorArguments(body, self) { origin in
            let (h, s, l) = srgbToHSL(r: Double(origin.x), g: Double(origin.y), b: Double(origin.z))
            return ["h": h, "s": s * 100, "l": l * 100, "alpha": Double(origin.w)]
        }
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
        guard let arguments = ColorArguments(body, self), !arguments.isLegacy, let hue = arguments.hue(0),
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

    fileprivate func colorFunction(_ body: String) -> SIMD4<Float>? {
        let text = body.trimmingCharacters(in: .cssWhitespace)
        guard text.hasPrefix("srgb"), let next = text.dropFirst(4).first, isCSSWhitespace(next),
            let arguments = ColorArguments(String(text.dropFirst(4)), self), !arguments.isLegacy,
            let red = arguments.number(0, percentageReference: 1),
            let green = arguments.number(1, percentageReference: 1),
            let blue = arguments.number(2, percentageReference: 1),
            let alpha = arguments.alpha
        else { return nil }
        return SIMD4(Float(clamp(red)), Float(clamp(green)), Float(clamp(blue)), Float(alpha))
    }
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

/// The three components and the alpha value of a color function.
struct ColorArguments {
    private enum Component {
        case number(Double)
        case percentage(Double)
        case angle(Double)

        /// `keywords` has the channels of the color that a relative color starts from.
        init?(_ text: String, isLegacy: Bool, keywords: [String: Double]) {
            if text == "none" {
                // Without interpolation a missing component is zero.
                guard !isLegacy else { return nil }
                self = .number(0)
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

    func number(_ index: Int, percentageReference: Double) -> Double? {
        switch components[index] {
        case .number(let value): value
        case .percentage(let value): value * percentageReference / 100
        case .angle: nil
        }
    }

    /// In degrees from 0 up to 360.
    func hue(_ index: Int) -> Double? {
        switch components[index] {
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

package func normalizedComponent(_ text: String) -> Double? {
    let percentage = text.hasSuffix("%")
    guard let value = cssNumber(percentage ? String(text.dropLast()) : text), value.isFinite else {
        return nil
    }
    return clamp(percentage ? value / 100 : value)
}

private func clamp(_ value: Double) -> Double { min(1, max(0, value)) }
