import Foundation
import simd

/// CSS Color 4 §12.4 hue interpolation methods for polar color spaces.
package enum HueInterpolationMethod: String {
    case shorter
    case longer
    case increasing
    case decreasing

    /// Normalizes a hue angle to `[0, 360)`. Preserves `NaN` (powerless / achromatic hue).
    package static func normalized(_ hue: Double) -> Double {
        guard !hue.isNaN else { return .nan }
        let mod = hue.truncatingRemainder(dividingBy: 360)
        return mod < 0 ? mod + 360 : mod
    }

    /// Interpolates two angles in degrees at fraction `t` in `[0, 1]`.
    /// A powerless (`NaN`) hue carries forward the other color's hue.
    package func interpolate(_ first: Double, _ second: Double, t: Double) -> Double {
        if first.isNaN && second.isNaN { return 0 }
        if first.isNaN { return Self.normalized(second) }
        if second.isNaN { return Self.normalized(first) }
        var h1 = Self.normalized(first)
        var h2 = Self.normalized(second)
        switch self {
        case .shorter:
            if h2 - h1 > 180 {
                h1 += 360
            } else if h2 - h1 < -180 {
                h2 += 360
            }
        case .longer:
            let diff = h2 - h1
            if diff > 0 && diff < 180 {
                h1 += 360
            } else if diff > -180 && diff <= 0 {
                h2 += 360
            }
        case .increasing:
            if h2 < h1 { h2 += 360 }
        case .decreasing:
            if h1 < h2 { h1 += 360 }
        }
        return Self.normalized(h1 * (1 - t) + h2 * t)
    }
}

/// All CSS Color 4 color interpolation spaces for `color-mix()`.
package enum ColorMixSpace: Equatable {
    case srgb
    case srgbLinear
    case displayP3
    case a98RGB
    case prophotoRGB
    case rec2020
    case xyzD50
    case xyzD65
    case lab
    case oklab
    case hsl(HueInterpolationMethod)
    case hwb(HueInterpolationMethod)
    case lch(HueInterpolationMethod)
    case oklch(HueInterpolationMethod)

    /// Parses `in <colorspace> [<hue-interpolation-method> hue]`.
    /// Returns `nil` when invalid (including hue keywords on rectangular spaces).
    package init?(_ tokens: [String]) {
        guard tokens.count >= 2, tokens[0] == "in" else { return nil }
        let name = tokens[1]
        let hueMethod: HueInterpolationMethod?
        if tokens.count == 2 {
            hueMethod = nil
        } else if tokens.count == 4, tokens[3] == "hue",
            let method = HueInterpolationMethod(rawValue: tokens[2])
        {
            hueMethod = method
        } else {
            return nil
        }

        switch name {
        case "srgb":
            guard hueMethod == nil else { return nil }
            self = .srgb
        case "srgb-linear":
            guard hueMethod == nil else { return nil }
            self = .srgbLinear
        case "display-p3":
            guard hueMethod == nil else { return nil }
            self = .displayP3
        case "a98-rgb":
            guard hueMethod == nil else { return nil }
            self = .a98RGB
        case "prophoto-rgb":
            guard hueMethod == nil else { return nil }
            self = .prophotoRGB
        case "rec2020":
            guard hueMethod == nil else { return nil }
            self = .rec2020
        case "xyz", "xyz-d65":
            guard hueMethod == nil else { return nil }
            self = .xyzD65
        case "xyz-d50":
            guard hueMethod == nil else { return nil }
            self = .xyzD50
        case "lab":
            guard hueMethod == nil else { return nil }
            self = .lab
        case "oklab":
            guard hueMethod == nil else { return nil }
            self = .oklab
        case "hsl":
            self = .hsl(hueMethod ?? .shorter)
        case "hwb":
            self = .hwb(hueMethod ?? .shorter)
        case "lch":
            self = .lch(hueMethod ?? .shorter)
        case "oklch":
            self = .oklch(hueMethod ?? .shorter)
        default:
            return nil
        }
    }

    /// Strips an optional `in <colorspace> [<hue-method> hue]` clause from a gradient header.
    /// Returns `(space: nil, remaining: words, valid: true)` when no `in` clause is present.
    package static func extractFromGradientHeader(_ words: [String]) -> (
        space: ColorMixSpace?, remaining: [String], valid: Bool
    ) {
        guard let inIndex = words.firstIndex(of: "in") else {
            return (nil, words, true)
        }
        if inIndex + 3 < words.count, words[inIndex + 3] == "hue",
            let space = ColorMixSpace(Array(words[inIndex..<(inIndex + 4)]))
        {
            var rest = words
            rest.removeSubrange(inIndex..<(inIndex + 4))
            return (space, rest, !rest.contains("in"))
        }
        if inIndex + 1 < words.count,
            let space = ColorMixSpace(Array(words[inIndex..<(inIndex + 2)]))
        {
            if inIndex + 3 < words.count, words[inIndex + 3] == "hue" {
                return (nil, words, false)
            }
            var rest = words
            rest.removeSubrange(inIndex..<(inIndex + 2))
            return (space, rest, !rest.contains("in"))
        }
        return (nil, words, false)
    }

    package var hueMethod: HueInterpolationMethod? {
        switch self {
        case .hsl(let method), .hwb(let method), .lch(let method), .oklch(let method): method
        default: nil
        }
    }

    /// Index of the hue channel for polar spaces (`nil` for rectangular spaces).
    package var hueChannel: Int? {
        switch self {
        case .hsl, .hwb: 0
        case .lch, .oklch: 2
        default: nil
        }
    }

    /// Canonical serialization per CSS Color 4 §15.5 (`xyz` → `xyz-d65`, omits default `shorter hue`).
    var serialized: String {
        let name: String
        switch self {
        case .srgb: name = "srgb"
        case .srgbLinear: name = "srgb-linear"
        case .displayP3: name = "display-p3"
        case .a98RGB: name = "a98-rgb"
        case .prophotoRGB: name = "prophoto-rgb"
        case .rec2020: name = "rec2020"
        case .xyzD50: name = "xyz-d50"
        case .xyzD65: name = "xyz-d65"
        case .lab: name = "lab"
        case .oklab: name = "oklab"
        case .hsl: name = "hsl"
        case .hwb: name = "hwb"
        case .lch: name = "lch"
        case .oklch: name = "oklch"
        }
        if let method = hueMethod, method != .shorter {
            return "in \(name) \(method.rawValue) hue"
        }
        return "in \(name)"
    }

    func fromSRGB(_ srgb: SIMD3<Double>) -> SIMD3<Double> {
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
        case .xyzD65:
            return ColorSpaceMath.linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
        case .xyzD50:
            return ColorSpaceMath.xyzD65ToD50(
                ColorSpaceMath.linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
            )
        case .lab:
            let xyzD50 = ColorSpaceMath.xyzD65ToD50(
                ColorSpaceMath.linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
            )
            return ColorSpaceMath.lab(fromXYZD50: xyzD50)
        case .oklab:
            return CSS.oklab(from: srgb)
        case .hsl:
            let (h, s, l) = srgbToHSL(r: srgb.x, g: srgb.y, b: srgb.z)
            let hue = s < 1e-6 ? Double.nan : h
            return SIMD3(hue, s, l)
        case .hwb:
            let maxC = max(srgb.x, max(srgb.y, srgb.z))
            let minC = min(srgb.x, min(srgb.y, srgb.z))
            let white = minC
            let black = 1 - maxC
            let (h, _, _) = srgbToHSL(r: srgb.x, g: srgb.y, b: srgb.z)
            let hue = white + black >= 1 - 1e-6 ? Double.nan : h
            return SIMD3(hue, white, black)
        case .lch:
            let xyzD50 = ColorSpaceMath.xyzD65ToD50(
                ColorSpaceMath.linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
            )
            let lab = ColorSpaceMath.lab(fromXYZD50: xyzD50)
            let chroma = hypot(lab.y, lab.z)
            let hue =
                chroma < 1e-6
                ? Double.nan : HueInterpolationMethod.normalized(atan2(lab.z, lab.y) * 180 / .pi)
            return SIMD3(lab.x, chroma, hue)
        case .oklch:
            let lab = CSS.oklab(from: srgb)
            let chroma = hypot(lab.y, lab.z)
            let hue =
                chroma < 1e-7
                ? Double.nan : HueInterpolationMethod.normalized(atan2(lab.z, lab.y) * 180 / .pi)
            return SIMD3(lab.x, chroma, hue)
        }
    }

    func toSRGB(_ value: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .srgb:
            return SIMD3(min(1, max(0, value.x)), min(1, max(0, value.y)), min(1, max(0, value.z)))
        case .srgbLinear:
            return clippedEncodedSRGB(value)
        case .displayP3:
            return PredefinedColorSpace.displayP3.toEncodedSRGB(value)
        case .a98RGB:
            return PredefinedColorSpace.a98RGB.toEncodedSRGB(value)
        case .prophotoRGB:
            return PredefinedColorSpace.prophotoRGB.toEncodedSRGB(value)
        case .rec2020:
            return PredefinedColorSpace.rec2020.toEncodedSRGB(value)
        case .xyzD65:
            return PredefinedColorSpace.xyzD65.toEncodedSRGB(value)
        case .xyzD50:
            return PredefinedColorSpace.xyzD50.toEncodedSRGB(value)
        case .lab:
            let xyzD50 = ColorSpaceMath.xyzD50(fromLab: value)
            let linear = ColorSpaceMath.xyzD65ToLinearSRGB(ColorSpaceMath.xyzD50ToD65(xyzD50))
            return gamutMappedSRGB(for: CSS.oklab(fromLinearSRGB: linear))
        case .oklab:
            return gamutMappedSRGB(for: value)
        case .hsl:
            let h = value.x.isNaN ? 0 : HueInterpolationMethod.normalized(value.x)
            let rgba = hslToSRGB(
                hue: h,
                saturation: min(1, max(0, value.y)),
                lightness: min(1, max(0, value.z)),
                alpha: 1
            )
            return SIMD3(Double(rgba.x), Double(rgba.y), Double(rgba.z))
        case .hwb:
            let h = value.x.isNaN ? 0 : HueInterpolationMethod.normalized(value.x)
            let white = min(1, max(0, value.y))
            let black = min(1, max(0, value.z))
            if white + black >= 1 {
                let gray = white / (white + black)
                return SIMD3(repeating: gray)
            }
            let base = hslToSRGB(hue: h, saturation: 1, lightness: 0.5, alpha: 1)
            let factor = 1 - white - black
            return SIMD3(
                Double(base.x) * factor + white,
                Double(base.y) * factor + white,
                Double(base.z) * factor + white
            )
        case .lch:
            let h = value.z.isNaN ? 0 : value.z
            let radians = h * .pi / 180
            let lab = SIMD3(value.x, value.y * cos(radians), value.y * sin(radians))
            let xyzD50 = ColorSpaceMath.xyzD50(fromLab: lab)
            let linear = ColorSpaceMath.xyzD65ToLinearSRGB(ColorSpaceMath.xyzD50ToD65(xyzD50))
            return gamutMappedSRGB(for: CSS.oklab(fromLinearSRGB: linear))
        case .oklch:
            let h = value.z.isNaN ? 0 : value.z
            let radians = h * .pi / 180
            return gamutMappedSRGB(for: SIMD3(value.x, value.y * cos(radians), value.y * sin(radians)))
        }
    }

    /// Interpolates two unpremultiplied encoded-sRGB stops in this space at fraction `t` in `[0, 1]`,
    /// returning premultiplied gamma-encoded sRGB per CSS Color 4 §12.
    package func interpolateGradientStop(
        _ first: SIMD4<Float>,
        missingFirst: UInt8,
        _ second: SIMD4<Float>,
        missingSecond: UInt8,
        t: Double
    ) -> SIMD4<Float> {
        var a0 = Double(first.w)
        var a1 = Double(second.w)
        let alphaBit: UInt8 = 1 << 3
        if (missingFirst & alphaBit) != 0 && (missingSecond & alphaBit) == 0 { a0 = a1 }
        if (missingSecond & alphaBit) != 0 && (missingFirst & alphaBit) == 0 { a1 = a0 }

        let alpha = a0 * (1 - t) + a1 * t
        guard alpha > 0 else { return .zero }

        let rgb0 = SIMD3(Double(first.x), Double(first.y), Double(first.z))
        let rgb1 = SIMD3(Double(second.x), Double(second.y), Double(second.z))
        if self == .srgb {
            var c0 = rgb0
            var c1 = rgb1
            for channel in 0..<3 {
                let bit: UInt8 = 1 << channel
                if (missingFirst & bit) != 0 && (missingSecond & bit) == 0 { c0[channel] = c1[channel] }
                if (missingSecond & bit) != 0 && (missingFirst & bit) == 0 { c1[channel] = c0[channel] }
            }
            let pm = c0 * (a0 * (1 - t)) + c1 * (a1 * t)
            return SIMD4(Float(pm.x), Float(pm.y), Float(pm.z), Float(alpha))
        }

        let raw0 = fromSRGB(rgb0)
        let raw1 = fromSRGB(rgb1)
        var nonHue0 = raw0
        var nonHue1 = raw1
        if let hueChannel {
            // Avoid NaN * 0 poisoning premultiplied non-hue channels when a hue is powerless.
            nonHue0[hueChannel] = 0
            nonHue1[hueChannel] = 0
        }
        var components = (nonHue0 * a0 * (1 - t) + nonHue1 * a1 * t) / alpha
        if let hueChannel, let hueMethod {
            let hue = hueMethod.interpolate(raw0[hueChannel], raw1[hueChannel], t: t)
            components[hueChannel] = hue.isNaN ? 0 : hue
        }
        let srgb = toSRGB(components)
        return SIMD4(Float(srgb.x * alpha), Float(srgb.y * alpha), Float(srgb.z * alpha), Float(alpha))
    }

    /// Interpolates a list of `(encodedSRGB, alpha, weight)` samples in this space.
    /// Non-hue channels are premultiplied by alpha; polar hues are interpolated unpremultiplied
    /// with powerless hue carry-forward per CSS Color 4 §12.
    func mix(_ items: [(color: SIMD4<Float>, percentage: Double?)]) -> SIMD4<Float> {
        var weights: [Double] = []
        weights.reserveCapacity(items.count)
        var total = 0.0
        var omitted = 0
        for item in items {
            if let weight = item.percentage {
                total += weight
            } else {
                omitted += 1
            }
        }
        let share = omitted == 0 ? 0 : max(0, 100 - total) / Double(omitted)
        for item in items {
            weights.append(item.percentage ?? share)
        }
        let allZero = total == 0 && omitted == 0
        let sumWeights = allZero ? Double(items.count) : weights.reduce(0, +)

        if let hueChannel, let hueMethod {
            let converted = items.map { item -> (components: SIMD3<Double>, alpha: Double) in
                let c = fromSRGB(SIMD3(Double(item.color.x), Double(item.color.y), Double(item.color.z)))
                return (c, Double(item.color.w))
            }
            var premultiplied = SIMD3<Double>.zero
            var alphaSum = 0.0
            var midpoint = SIMD3<Double>.zero
            var midAlpha = 0.0
            for (index, entry) in converted.enumerated() {
                let w = weights[index]
                let pm = entry.components * entry.alpha
                if allZero {
                    midpoint = index == 0 ? pm : (midpoint + pm) / 2
                    midAlpha = index == 0 ? entry.alpha : (midAlpha + entry.alpha) / 2
                } else {
                    premultiplied += pm * w
                    alphaSum += entry.alpha * w
                }
            }
            let effectiveAlpha = allZero ? midAlpha : (sumWeights > 0 ? alphaSum / sumWeights : 0)
            guard effectiveAlpha > 0 else { return .zero }
            var unpremultiplied =
                allZero ? (midpoint / midAlpha) : (premultiplied / alphaSum)
            // Interpolate hue unpremultiplied with powerless carry-forward.
            var hue = converted[0].components[hueChannel]
            var running = allZero ? 1.0 : weights[0]
            for index in 1..<converted.count {
                let w = allZero ? 1.0 : weights[index]
                let nextHue = converted[index].components[hueChannel]
                let t = (running + w) > 0 ? w / (running + w) : 0.5
                hue = hueMethod.interpolate(hue, nextHue, t: t)
                running += w
            }
            unpremultiplied[hueChannel] = hue.isNaN ? 0 : hue
            let srgb = toSRGB(unpremultiplied)
            let finalAlpha = allZero ? 0 : alphaSum / max(100, total)
            return SIMD4(Float(srgb.x), Float(srgb.y), Float(srgb.z), Float(finalAlpha))
        }

        // Rectangular space interpolation (premultiplied alpha).
        var specified = SIMD4<Double>.zero
        var midpoint = SIMD4<Double>.zero
        for (index, item) in items.enumerated() {
            let alpha = Double(item.color.w)
            let components = fromSRGB(SIMD3(Double(item.color.x), Double(item.color.y), Double(item.color.z)))
            let pm = SIMD4(components * alpha, alpha)
            if allZero {
                midpoint = index == 0 ? pm : (midpoint + pm) / 2
            } else {
                specified += pm * weights[index]
            }
        }
        let mixed = allZero ? midpoint : specified
        guard mixed.w > 0 else { return .zero }
        let interpolated = toSRGB(SIMD3(mixed.x, mixed.y, mixed.z) / mixed.w)
        let alpha = allZero ? 0 : mixed.w / max(100, total)
        return SIMD4(Float(interpolated.x), Float(interpolated.y), Float(interpolated.z), Float(alpha))
    }
}

/// Forward and inverse matrices for CSS Color 4 color spaces.
enum ColorSpaceMath {
    private static let kappa = 24389.0 / 27.0
    private static let epsilon = 216.0 / 24389.0
    private static let d50White = SIMD3(0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585)

    static func linearSRGBToXYZD65(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            0.41239079926595934 * rgb.x + 0.357584339383878 * rgb.y + 0.1804807884018343 * rgb.z,
            0.21263900587151036 * rgb.x + 0.715168678767756 * rgb.y + 0.07219231536073371 * rgb.z,
            0.01933081871559185 * rgb.x + 0.11919477979462598 * rgb.y + 0.9505321522496607 * rgb.z
        )
    }

    static func xyzD65ToLinearSRGB(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            3.2409699419045226 * xyz.x - 1.537383177570094 * xyz.y - 0.4986107602930034 * xyz.z,
            -0.9692436362808796 * xyz.x + 1.8759675015077202 * xyz.y + 0.04155505740717559 * xyz.z,
            0.05563007969699366 * xyz.x - 0.20397695888897652 * xyz.y + 1.0569715142428786 * xyz.z
        )
    }

    static func xyzD50ToD65(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            0.9554734527042182 * xyz.x - 0.023098536874261423 * xyz.y + 0.0632593086610217 * xyz.z,
            -0.028369706963208136 * xyz.x + 1.0099954580058226 * xyz.y + 0.021041398966943008 * xyz.z,
            0.012314001688319899 * xyz.x - 0.020507696433477912 * xyz.y + 1.3303659366080753 * xyz.z
        )
    }

    static func xyzD65ToD50(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            1.0479298208405488 * xyz.x + 0.022946793341019088 * xyz.y - 0.05019222954313557 * xyz.z,
            0.029627815688159344 * xyz.x + 0.990434484573249 * xyz.y - 0.01707382502938514 * xyz.z,
            -0.009243058152591178 * xyz.x + 0.015055144896577895 * xyz.y + 0.7518742899580008 * xyz.z
        )
    }

    static func encodedDisplayP3(fromSRGB srgb: SIMD3<Double>) -> SIMD3<Double> {
        let xyz = linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
        let lin = SIMD3(
            2.493496911941425 * xyz.x - 0.9313836179191239 * xyz.y - 0.40271078445071684 * xyz.z,
            -0.8294889695615747 * xyz.x + 1.7626640603183463 * xyz.y + 0.023624685841943577 * xyz.z,
            0.03584583024378447 * xyz.x - 0.07617238926804182 * xyz.y + 0.9568845240076872 * xyz.z
        )
        return SIMD3(srgbTransfer(lin.x), srgbTransfer(lin.y), srgbTransfer(lin.z))
    }

    static func encodedA98RGB(fromSRGB srgb: SIMD3<Double>) -> SIMD3<Double> {
        let xyz = linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
        let lin = SIMD3(
            2.0415879038107465 * xyz.x - 0.5650069742788596 * xyz.y - 0.34473135077832956 * xyz.z,
            -0.9692436362808798 * xyz.x + 1.8759675015077206 * xyz.y + 0.04155505740717561 * xyz.z,
            0.013444280632031142 * xyz.x - 0.11836239223101838 * xyz.y + 1.0151749943912054 * xyz.z
        )
        func enc(_ v: Double) -> Double { (v < 0 ? -1 : 1) * pow(abs(v), 256.0 / 563.0) }
        return SIMD3(enc(lin.x), enc(lin.y), enc(lin.z))
    }

    static func encodedProPhotoRGB(fromSRGB srgb: SIMD3<Double>) -> SIMD3<Double> {
        let xyzD50 = xyzD65ToD50(linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb)))
        let lin = SIMD3(
            1.3457989731028281 * xyzD50.x - 0.25560752214902 * xyzD50.y - 0.05110628506753401 * xyzD50.z,
            -0.5446224939028347 * xyzD50.x + 1.5082327413132781 * xyzD50.y + 0.02053603239147973 * xyzD50.z,
            1.2119675456389454 * xyzD50.z
        )
        func enc(_ v: Double) -> Double {
            let a = abs(v)
            return a >= 1.0 / 512.0 ? (v < 0 ? -1 : 1) * pow(a, 1.0 / 1.8) : 16.0 * v
        }
        return SIMD3(enc(lin.x), enc(lin.y), enc(lin.z))
    }

    static func encodedRec2020(fromSRGB srgb: SIMD3<Double>) -> SIMD3<Double> {
        let xyz = linearSRGBToXYZD65(linearSRGB(fromEncoded: srgb))
        let lin = SIMD3(
            1.7166511879712674 * xyz.x - 0.35567078377639233 * xyz.y - 0.25336628137365974 * xyz.z,
            -0.6666843518324892 * xyz.x + 1.6164812366349395 * xyz.y + 0.01576854581391113 * xyz.z,
            0.017639857445310783 * xyz.x - 0.042770613257808524 * xyz.y + 0.9421031212354738 * xyz.z
        )
        func enc(_ v: Double) -> Double {
            let alpha = 1.09929682680944
            let beta = 0.018053968510807
            let a = abs(v)
            return a > beta ? (v < 0 ? -1 : 1) * (alpha * pow(a, 0.45) - (alpha - 1)) : 4.5 * v
        }
        return SIMD3(enc(lin.x), enc(lin.y), enc(lin.z))
    }

    static func lab(fromXYZD50 xyz: SIMD3<Double>) -> SIMD3<Double> {
        let scaled = xyz / d50White
        func f(_ t: Double) -> Double { t > epsilon ? cbrt(t) : (kappa * t + 16) / 116 }
        let fx = f(scaled.x)
        let fy = f(scaled.y)
        let fz = f(scaled.z)
        return SIMD3(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    static func xyzD50(fromLab lab: SIMD3<Double>) -> SIMD3<Double> {
        let f1 = (lab.x + 16) / 116
        let f0 = lab.y / 500 + f1
        let f2 = f1 - lab.z / 200
        let f0Cubed = f0 * f0 * f0
        let f2Cubed = f2 * f2 * f2
        let x = f0Cubed > epsilon ? f0Cubed : (116 * f0 - 16) / kappa
        let y = lab.x > kappa * epsilon ? pow((lab.x + 16) / 116, 3) : lab.x / kappa
        let z = f2Cubed > epsilon ? f2Cubed : (116 * f2 - 16) / kappa
        return SIMD3(x, y, z) * d50White
    }
}

private func oklab(fromLinearSRGB linear: SIMD3<Double>) -> SIMD3<Double> {
    let lms = SIMD3(
        0.4122214708 * linear.x + 0.5363325363 * linear.y + 0.0514459929 * linear.z,
        0.2119034982 * linear.x + 0.6806995451 * linear.y + 0.1073969566 * linear.z,
        0.0883024619 * linear.x + 0.2817188376 * linear.y + 0.6299787005 * linear.z
    )
    let c = SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
    return SIMD3(
        0.2104542553 * c.x + 0.7936177850 * c.y - 0.0040720468 * c.z,
        1.9779984951 * c.x - 2.4285922050 * c.y + 0.4505937099 * c.z,
        0.0259040371 * c.x + 0.7827717662 * c.y - 0.8086757660 * c.z
    )
}
