import Foundation
import simd

/// CSS Color 4 §12.2 analogous component categories for propagating missing (`none`)
/// channels across color space conversions.
enum AnalogousColorCategory: Hashable {
    case red
    case green
    case blue
    case lightness
    case colorfulness
    case hue
    case opponentA
    case opponentB
}

/// A parsed CSS color retaining its native color space, unclamped wide-gamut components,
/// alpha, and missing-component bitmask (bits 0..2 = color channels, bit 3 = alpha).
struct ParsedColor: Equatable {
    enum Space: Equatable {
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
        case hsl
        case hwb
        case lch
        case oklch

        /// Upper-nibble tag (bits 4..7) encoding source color space inside `parseColorStop`'s `UInt8`.
        /// RGB-family spaces use tag `0` so RGB masks remain backwards-compatible (e.g. `0b1010`).
        var missingMaskTag: UInt8 {
            switch self {
            case .srgb, .srgbLinear, .displayP3, .a98RGB, .prophotoRGB, .rec2020: 0
            case .hsl: 1
            case .hwb: 2
            case .lab: 3
            case .oklab: 4
            case .lch: 5
            case .oklch: 6
            case .xyzD50: 7
            case .xyzD65: 8
            }
        }

        static func fromMissingMaskTag(_ tag: UInt8) -> Space {
            switch tag {
            case 1: .hsl
            case 2: .hwb
            case 3: .lab
            case 4: .oklab
            case 5: .lch
            case 6: .oklch
            case 7: .xyzD50
            case 8: .xyzD65
            default: .srgb
            }
        }

        /// CSS Color 4 §12.2 analogous component category for channel index `0..2`.
        func analogousCategory(for channel: Int) -> AnalogousColorCategory? {
            switch self {
            case .srgb, .srgbLinear, .displayP3, .a98RGB, .prophotoRGB, .rec2020, .xyzD50, .xyzD65:
                switch channel {
                case 0: .red
                case 1: .green
                case 2: .blue
                default: nil
                }
            case .lab, .oklab:
                switch channel {
                case 0: .lightness
                case 1: .opponentA
                case 2: .opponentB
                default: nil
                }
            case .lch, .oklch:
                switch channel {
                case 0: .lightness
                case 1: .colorfulness
                case 2: .hue
                default: nil
                }
            case .hsl:
                switch channel {
                case 0: .hue
                case 1: .colorfulness
                case 2: .lightness
                default: nil
                }
            case .hwb:
                channel == 0 ? .hue : nil
            }
        }

        /// Maps source missing bits (0..3) onto this target space using CSS Color 4 §12.2
        /// analogous component rules. Alpha (bit 3) always carries through.
        func mappedMissingMask(from sourceMissing: UInt8, sourceSpace: Space) -> UInt8 {
            let colorBits = sourceMissing & 0b0111
            var result = sourceMissing & 0b1000
            guard colorBits != 0 else { return result }
            if self == sourceSpace {
                return result | colorBits
            }
            // After matching individual analogs, the remaining components form
            // one set. Carry it only when every remaining source component is missing.
            var sourceSet: UInt8 = 0b0111
            var targetSet: UInt8 = 0b0111
            for source in 0..<3 {
                guard let category = sourceSpace.analogousCategory(for: source) else { continue }
                for target in 0..<3 where analogousCategory(for: target) == category {
                    sourceSet &= ~(1 << source)
                    targetSet &= ~(1 << target)
                    if colorBits & (1 << source) != 0 { result |= 1 << target }
                }
            }
            if sourceSet != 0, colorBits & sourceSet == sourceSet { result |= targetSet }
            return result
        }

        var hueChannel: Int? {
            switch self {
            case .hsl, .hwb: 0
            case .lch, .oklch: 2
            default: nil
            }
        }
    }

    static let zero = ParsedColor(space: .srgb, components: .zero, alpha: 0, missing: 0)

    var space: Space
    var components: SIMD3<Double>
    var alpha: Double
    /// Bitmask of missing channels: bits `0..2` = color components, bit `3` = alpha.
    var missing: UInt8

    init(space: Space, components: SIMD3<Double>, alpha: Double, missing: UInt8 = 0) {
        self.space = space
        self.components = components
        self.alpha = alpha
        self.missing = missing & 0b1111
    }

    init(encodedSRGB rgba: SIMD4<Float>, missing: UInt8 = 0) {
        self.init(
            space: .srgb,
            components: SIMD3(Double(rgba.x), Double(rgba.y), Double(rgba.z)),
            alpha: Double(rgba.w),
            missing: missing
        )
    }

    /// Encodes `(sourceSpace, missingBits)` into `parseColorStop`'s `UInt8`.
    /// When no color channel bits are set, the tag stays `0` for backwards compatibility.
    var encodedMissingMask: UInt8 {
        let bits = missing & 0b1111
        guard (bits & 0b0111) != 0 else { return bits }
        return (space.missingMaskTag << 4) | bits
    }

    /// Converts this color to `target` without intermediate sRGB clamping, detecting
    /// powerless polar channels and carrying forward analogous missing components per CSS Color 4 §12.2.
    func converted(to target: Space) -> ParsedColor {
        if space == target {
            return self
        }
        var clean = components
        for channel in 0..<3 where (missing & (1 << channel)) != 0 {
            clean[channel] = 0
        }
        var (converted, powerlessMask) = ColorSpaceMath.convert(clean, from: space, to: target)
        let targetMissing = target.mappedMissingMask(from: missing, sourceSpace: space) | powerlessMask
        for channel in 0..<3 where (targetMissing & (1 << channel)) != 0 {
            converted[channel] = 0
        }
        return ParsedColor(space: target, components: converted, alpha: alpha, missing: targetMissing)
    }

    /// Converts to unpremultiplied, gamut-mapped/clipped gamma-encoded sRGB for painting.
    func toEncodedSRGB() -> SIMD4<Float> {
        var clean = components
        for channel in 0..<3 where (missing & (1 << channel)) != 0 {
            clean[channel] = 0
        }
        let rgb = ColorSpaceMath.toSRGB(clean, from: space)
        let a = (missing & (1 << 3)) != 0 ? 0 : min(1, max(0, alpha))
        return SIMD4(Float(rgb.x), Float(rgb.y), Float(rgb.z), Float(a))
    }
}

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

    var nativeSpace: ParsedColor.Space {
        switch self {
        case .srgb: .srgb
        case .srgbLinear: .srgbLinear
        case .displayP3: .displayP3
        case .a98RGB: .a98RGB
        case .prophotoRGB: .prophotoRGB
        case .rec2020: .rec2020
        case .xyzD50: .xyzD50
        case .xyzD65: .xyzD65
        case .lab: .lab
        case .oklab: .oklab
        case .hsl: .hsl
        case .hwb: .hwb
        case .lch: .lch
        case .oklch: .oklch
        }
    }

    package var hueMethod: HueInterpolationMethod? {
        switch self {
        case .hsl(let method), .hwb(let method), .lch(let method), .oklch(let method): method
        default: nil
        }
    }

    /// Index of the hue channel for polar spaces (`nil` for rectangular spaces).
    package var hueChannel: Int? { nativeSpace.hueChannel }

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

    /// Interpolates two unpremultiplied encoded-sRGB stops in this space at fraction `t` in `[0, 1]`,
    /// returning premultiplied gamma-encoded sRGB per CSS Color 4 §12.
    /// `missingFirst` and `missingSecond` carry channel bits in `0..3` and optional source-space tags in `4..7`.
    package func interpolateGradientStop(
        _ first: SIMD4<Float>,
        missingFirst: UInt8,
        _ second: SIMD4<Float>,
        missingSecond: UInt8,
        t: Double
    ) -> SIMD4<Float> {
        let sourceSpace0 = ParsedColor.Space.fromMissingMaskTag(missingFirst >> 4)
        let sourceSpace1 = ParsedColor.Space.fromMissingMaskTag(missingSecond >> 4)
        let bits0 = missingFirst & 0b1111
        let bits1 = missingSecond & 0b1111
        let target = nativeSpace
        let mapped0 = target.mappedMissingMask(from: bits0, sourceSpace: sourceSpace0)
        let mapped1 = target.mappedMissingMask(from: bits1, sourceSpace: sourceSpace1)

        var a0 = Double(first.w)
        var a1 = Double(second.w)
        let alphaBit: UInt8 = 1 << 3
        let a0Missing = (mapped0 & alphaBit) != 0
        let a1Missing = (mapped1 & alphaBit) != 0
        if a0Missing && !a1Missing { a0 = a1 }
        if a1Missing && !a0Missing { a1 = a0 }
        if a0Missing && a1Missing { return .zero }

        let alpha = a0 * (1 - t) + a1 * t
        guard alpha > 0 else { return .zero }

        let rgb0 = SIMD3(Double(first.x), Double(first.y), Double(first.z))
        let rgb1 = SIMD3(Double(second.x), Double(second.y), Double(second.z))

        let (raw0, powerless0) = ColorSpaceMath.convert(rgb0, from: .srgb, to: target)
        let (raw1, powerless1) = ColorSpaceMath.convert(rgb1, from: .srgb, to: target)
        let miss0 = mapped0 | powerless0
        let miss1 = mapped1 | powerless1

        var c0 = raw0
        var c1 = raw1
        for channel in 0..<3 where channel != hueChannel {
            let bit: UInt8 = 1 << channel
            let m0 = (miss0 & bit) != 0
            let m1 = (miss1 & bit) != 0
            if m0 && m1 {
                c0[channel] = 0
                c1[channel] = 0
            } else if m0 {
                c0[channel] = c1[channel]
            } else if m1 {
                c1[channel] = c0[channel]
            }
        }
        if let hueChannel {
            // Avoid NaN * 0 poisoning premultiplied non-hue channels when a hue is powerless.
            c0[hueChannel] = 0
            c1[hueChannel] = 0
        }
        var components = (c0 * a0 * (1 - t) + c1 * a1 * t) / alpha
        if let hueChannel, let hueMethod {
            let bit: UInt8 = 1 << hueChannel
            let h0 = (miss0 & bit) != 0 ? Double.nan : raw0[hueChannel]
            let h1 = (miss1 & bit) != 0 ? Double.nan : raw1[hueChannel]
            let hue = hueMethod.interpolate(h0, h1, t: t)
            components[hueChannel] = hue.isNaN ? 0 : hue
        }
        let srgb = ColorSpaceMath.toSRGB(components, from: target)
        return SIMD4(Float(srgb.x * alpha), Float(srgb.y * alpha), Float(srgb.z * alpha), Float(alpha))
    }

    /// Interpolates native `ParsedColor` items in this space without premature sRGB clamping,
    /// applying CSS Color 4 §12.2 analogous missing-component mapping and carry-forward.
    func mixParsed(_ items: [(color: ParsedColor, percentage: Double?)]) -> ParsedColor {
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
        let effectiveWeights = allZero ? Array(repeating: 1.0, count: items.count) : weights

        let target = nativeSpace
        let converted = items.map { $0.color.converted(to: target) }
        let alphaBit: UInt8 = 1 << 3

        // Alpha carry-forward: if all alphas are missing, result alpha is missing and color channels
        // interpolate unpremultiplied so nested mixes do not lose channel values.
        var alphaWeightSum = 0.0
        var alphaWeightedValue = 0.0
        for (index, entry) in converted.enumerated() where (entry.missing & alphaBit) == 0 {
            let w = effectiveWeights[index]
            alphaWeightSum += w
            alphaWeightedValue += entry.alpha * w
        }
        let allAlphaMissing = alphaWeightSum == 0 && converted.allSatisfy { ($0.missing & alphaBit) != 0 }
        var resultMissing: UInt8 = allAlphaMissing ? alphaBit : 0
        let effectiveAlphas: [Double]
        let finalAlpha: Double
        if allAlphaMissing {
            effectiveAlphas = Array(repeating: 1.0, count: converted.count)
            finalAlpha = 0
        } else {
            let carryAlpha = alphaWeightSum > 0 ? alphaWeightedValue / alphaWeightSum : 0
            var alphas: [Double] = []
            alphas.reserveCapacity(converted.count)
            var totalAlpha = 0.0
            for (index, entry) in converted.enumerated() {
                let a = (entry.missing & alphaBit) != 0 ? carryAlpha : entry.alpha
                alphas.append(a)
                totalAlpha += a * effectiveWeights[index]
            }
            effectiveAlphas = alphas
            if allZero {
                finalAlpha = 0
            } else {
                let alphaMultiplier = (total < 100 && omitted == 0) ? total / 100 : 1
                finalAlpha = (sumWeights > 0 ? totalAlpha / sumWeights : 0) * alphaMultiplier
            }
        }

        // Non-hue channel carry-forward BEFORE premultiplication.
        var resultComponents = SIMD3<Double>.zero
        let totalPremultipliedAlpha: Double = zip(effectiveWeights, effectiveAlphas).reduce(0) {
            $0 + $1.0 * $1.1
        }
        for channel in 0..<3 where channel != hueChannel {
            let bit: UInt8 = 1 << channel
            var presentWeight = 0.0
            var presentSum = 0.0
            var allMissing = true
            for (index, entry) in converted.enumerated() where (entry.missing & bit) == 0 {
                allMissing = false
                let w = effectiveWeights[index]
                presentWeight += w
                presentSum += entry.components[channel] * w
            }
            if allMissing {
                resultMissing |= bit
                resultComponents[channel] = 0
                continue
            }
            let carry = presentWeight > 0 ? presentSum / presentWeight : 0
            if allAlphaMissing {
                var unpmSum = 0.0
                for (index, entry) in converted.enumerated() {
                    let v = (entry.missing & bit) != 0 ? carry : entry.components[channel]
                    unpmSum += v * effectiveWeights[index]
                }
                resultComponents[channel] = sumWeights > 0 ? unpmSum / sumWeights : carry
            } else if totalPremultipliedAlpha > 0 {
                var pmSum = 0.0
                for (index, entry) in converted.enumerated() {
                    let v = (entry.missing & bit) != 0 ? carry : entry.components[channel]
                    pmSum += v * effectiveAlphas[index] * effectiveWeights[index]
                }
                resultComponents[channel] = pmSum / totalPremultipliedAlpha
            } else {
                resultComponents[channel] = 0
            }
        }

        // Polar hue interpolation (unpremultiplied) with missing/powerless carry-forward.
        if let hueChannel, let hueMethod {
            let bit: UInt8 = 1 << hueChannel
            var hue = Double.nan
            var running = 0.0
            var sawAny = false
            for (index, entry) in converted.enumerated() {
                guard (entry.missing & bit) == 0, !entry.components[hueChannel].isNaN else { continue }
                let w = effectiveWeights[index]
                let nextHue = entry.components[hueChannel]
                if !sawAny {
                    hue = HueInterpolationMethod.normalized(nextHue)
                    running = w
                    sawAny = true
                } else {
                    let t = (running + w) > 0 ? w / (running + w) : 0.5
                    hue = hueMethod.interpolate(hue, nextHue, t: t)
                    running += w
                }
            }
            if !sawAny {
                resultMissing |= bit
                resultComponents[hueChannel] = 0
            } else {
                resultComponents[hueChannel] = hue.isNaN ? 0 : hue
            }
        }

        return ParsedColor(
            space: target,
            components: resultComponents,
            alpha: finalAlpha,
            missing: resultMissing
        )
    }

    /// Convenience wrapper mixing encoded sRGB samples via `mixParsed`.
    func mix(_ items: [(color: SIMD4<Float>, percentage: Double?)]) -> SIMD4<Float> {
        mixParsed(items.map { (ParsedColor(encodedSRGB: $0.color), $0.percentage) }).toEncodedSRGB()
    }
}

/// Forward and inverse unbounded conversions for CSS Color 4 color spaces.
enum ColorSpaceMath {
    private static let kappa = 24389.0 / 27.0
    private static let epsilon = 216.0 / 24389.0
    private static let d50White = SIMD3(0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585)

    static func convert(
        _ value: SIMD3<Double>,
        from source: ParsedColor.Space,
        to target: ParsedColor.Space
    ) -> (components: SIMD3<Double>, powerless: UInt8) {
        if source == target { return (value, 0) }
        // Fast D50-native paths to avoid round-tripping through D65.
        switch (source, target) {
        case (.lab, .lch):
            return polarFromLab(value)
        case (.lch, .lab):
            return (labFromPolar(value), 0)
        case (.oklab, .oklch):
            return polarFromOKLab(value)
        case (.oklch, .oklab):
            return (labFromPolar(value), 0)
        case (.xyzD50, .lab):
            return (lab(fromXYZD50: value), 0)
        case (.lab, .xyzD50):
            return (xyzD50(fromLab: value), 0)
        case (.xyzD50, .lch):
            return polarFromLab(lab(fromXYZD50: value))
        case (.lch, .xyzD50):
            return (xyzD50(fromLab: labFromPolar(value)), 0)
        case (.prophotoRGB, .xyzD50):
            return (prophotoToXYZD50(value), 0)
        case (.xyzD50, .prophotoRGB):
            return (xyzD50ToProPhoto(value), 0)
        case (.xyzD65, .xyzD50):
            return (xyzD65ToD50(value), 0)
        case (.xyzD50, .xyzD65):
            return (xyzD50ToD65(value), 0)
        case (.srgb, .srgbLinear):
            return (linearSRGB(fromEncoded: value), 0)
        case (.srgbLinear, .srgb):
            return (encodedSRGB(value), 0)
        case (.srgb, .oklab):
            return (oklab(fromLinearSRGB: linearSRGB(fromEncoded: value)), 0)
        case (.oklab, .srgb):
            return (encodedSRGB(linearSRGB(forOKLab: value)), 0)
        case (.srgb, .oklch):
            return polarFromOKLab(oklab(fromLinearSRGB: linearSRGB(fromEncoded: value)))
        case (.oklch, .srgb):
            return (encodedSRGB(linearSRGB(forOKLab: labFromPolar(value))), 0)
        case (.srgbLinear, .oklab):
            return (oklab(fromLinearSRGB: value), 0)
        case (.oklab, .srgbLinear):
            return (linearSRGB(forOKLab: value), 0)
        case (.srgbLinear, .oklch):
            return polarFromOKLab(oklab(fromLinearSRGB: value))
        case (.oklch, .srgbLinear):
            return (linearSRGB(forOKLab: labFromPolar(value)), 0)
        case (.srgb, .hsl):
            return hslFromSRGB(value)
        case (.hsl, .srgb):
            return (srgbFromHSL(value), 0)
        case (.srgb, .hwb):
            return hwbFromSRGB(value)
        case (.hwb, .srgb):
            return (srgbFromHWB(value), 0)
        default:
            break
        }

        // General unbounded path via XYZ-D65 (preserving wide-gamut values).
        let xyzD65 = toXYZD65(value, from: source)
        return fromXYZD65(xyzD65, to: target)
    }

    static func toSRGB(_ value: SIMD3<Double>, from space: ParsedColor.Space) -> SIMD3<Double> {
        switch space {
        case .srgb:
            return SIMD3(min(1, max(0, value.x)), min(1, max(0, value.y)), min(1, max(0, value.z)))
        case .srgbLinear:
            return clippedEncodedSRGB(value)
        case .hsl:
            let rgb = srgbFromHSL(value)
            return SIMD3(min(1, max(0, rgb.x)), min(1, max(0, rgb.y)), min(1, max(0, rgb.z)))
        case .hwb:
            let rgb = srgbFromHWB(value)
            return SIMD3(min(1, max(0, rgb.x)), min(1, max(0, rgb.y)), min(1, max(0, rgb.z)))
        case .oklab:
            return gamutMappedSRGB(for: value)
        case .oklch:
            return gamutMappedSRGB(for: labFromPolar(value))
        case .lab:
            let linear = xyzD65ToLinearSRGB(xyzD50ToD65(xyzD50(fromLab: value)))
            return gamutMappedSRGB(for: oklab(fromLinearSRGB: linear))
        case .lch:
            let linear = xyzD65ToLinearSRGB(xyzD50ToD65(xyzD50(fromLab: labFromPolar(value))))
            return gamutMappedSRGB(for: oklab(fromLinearSRGB: linear))
        case .displayP3, .a98RGB, .prophotoRGB, .rec2020, .xyzD50, .xyzD65:
            return clippedEncodedSRGB(xyzD65ToLinearSRGB(toXYZD65(value, from: space)))
        }
    }

    static func toXYZD65(_ value: SIMD3<Double>, from space: ParsedColor.Space) -> SIMD3<Double> {
        switch space {
        case .srgb:
            return linearSRGBToXYZD65(linearSRGB(fromEncoded: value))
        case .srgbLinear:
            return linearSRGBToXYZD65(value)
        case .displayP3:
            let lin = SIMD3(
                inverseSRGBTransfer(value.x),
                inverseSRGBTransfer(value.y),
                inverseSRGBTransfer(value.z)
            )
            return SIMD3(
                0.4865709486482162 * lin.x + 0.26566769316909306 * lin.y + 0.1982172852343625 * lin.z,
                0.2289745640697488 * lin.x + 0.6917385218365064 * lin.y + 0.079286914093745 * lin.z,
                0.04511338185890264 * lin.y + 1.043944368900976 * lin.z
            )
        case .a98RGB:
            func invA98(_ v: Double) -> Double { (v < 0 ? -1 : 1) * pow(abs(v), 563.0 / 256.0) }
            let lin = SIMD3(invA98(value.x), invA98(value.y), invA98(value.z))
            return SIMD3(
                0.5766690429101305 * lin.x + 0.1855582379065463 * lin.y + 0.1882286462349947 * lin.z,
                0.29734497525053605 * lin.x + 0.6273635662554661 * lin.y + 0.07529145849399788 * lin.z,
                0.02703136138641234 * lin.x + 0.07068885253582723 * lin.y + 0.9913375368376388 * lin.z
            )
        case .prophotoRGB:
            return xyzD50ToD65(prophotoToXYZD50(value))
        case .rec2020:
            func invRec2020(_ v: Double) -> Double {
                let alpha = 1.09929682680944
                let beta = 0.018053968510807
                let a = abs(v)
                return a < beta * 4.5 ? v / 4.5 : (v < 0 ? -1 : 1) * pow((a + alpha - 1) / alpha, 1 / 0.45)
            }
            let lin = SIMD3(invRec2020(value.x), invRec2020(value.y), invRec2020(value.z))
            return SIMD3(
                0.6369580483012914 * lin.x + 0.14461690358620832 * lin.y + 0.1688809751641721 * lin.z,
                0.2627002120112671 * lin.x + 0.6779980715188708 * lin.y + 0.05930171646986196 * lin.z,
                0.028072693049087428 * lin.y + 1.060985057710791 * lin.z
            )
        case .xyzD65:
            return value
        case .xyzD50:
            return xyzD50ToD65(value)
        case .lab:
            return xyzD50ToD65(xyzD50(fromLab: value))
        case .lch:
            return xyzD50ToD65(xyzD50(fromLab: labFromPolar(value)))
        case .oklab:
            return linearSRGBToXYZD65(linearSRGB(forOKLab: value))
        case .oklch:
            return linearSRGBToXYZD65(linearSRGB(forOKLab: labFromPolar(value)))
        case .hsl:
            return linearSRGBToXYZD65(linearSRGB(fromEncoded: srgbFromHSL(value)))
        case .hwb:
            return linearSRGBToXYZD65(linearSRGB(fromEncoded: srgbFromHWB(value)))
        }
    }

    static func fromXYZD65(
        _ xyz: SIMD3<Double>,
        to target: ParsedColor.Space
    ) -> (components: SIMD3<Double>, powerless: UInt8) {
        switch target {
        case .srgb:
            return (encodedSRGB(xyzD65ToLinearSRGB(xyz)), 0)
        case .srgbLinear:
            return (xyzD65ToLinearSRGB(xyz), 0)
        case .displayP3:
            let lin = SIMD3(
                2.493496911941425 * xyz.x - 0.9313836179191239 * xyz.y - 0.40271078445071684 * xyz.z,
                -0.8294889695615747 * xyz.x + 1.7626640603183463 * xyz.y + 0.023624685841943577 * xyz.z,
                0.03584583024378447 * xyz.x - 0.07617238926804182 * xyz.y + 0.9568845240076872 * xyz.z
            )
            return (SIMD3(srgbTransfer(lin.x), srgbTransfer(lin.y), srgbTransfer(lin.z)), 0)
        case .a98RGB:
            let lin = SIMD3(
                2.0415879038107465 * xyz.x - 0.5650069742788596 * xyz.y - 0.34473135077832956 * xyz.z,
                -0.9692436362808798 * xyz.x + 1.8759675015077206 * xyz.y + 0.04155505740717561 * xyz.z,
                0.013444280632031142 * xyz.x - 0.11836239223101838 * xyz.y + 1.0151749943912054 * xyz.z
            )
            func enc(_ v: Double) -> Double { (v < 0 ? -1 : 1) * pow(abs(v), 256.0 / 563.0) }
            return (SIMD3(enc(lin.x), enc(lin.y), enc(lin.z)), 0)
        case .prophotoRGB:
            return (xyzD50ToProPhoto(xyzD65ToD50(xyz)), 0)
        case .rec2020:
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
            return (SIMD3(enc(lin.x), enc(lin.y), enc(lin.z)), 0)
        case .xyzD65:
            return (xyz, 0)
        case .xyzD50:
            return (xyzD65ToD50(xyz), 0)
        case .lab:
            return (lab(fromXYZD50: xyzD65ToD50(xyz)), 0)
        case .lch:
            return polarFromLab(lab(fromXYZD50: xyzD65ToD50(xyz)))
        case .oklab:
            return (oklab(fromLinearSRGB: xyzD65ToLinearSRGB(xyz)), 0)
        case .oklch:
            return polarFromOKLab(oklab(fromLinearSRGB: xyzD65ToLinearSRGB(xyz)))
        case .hsl:
            return hslFromSRGB(encodedSRGB(xyzD65ToLinearSRGB(xyz)))
        case .hwb:
            return hwbFromSRGB(encodedSRGB(xyzD65ToLinearSRGB(xyz)))
        }
    }

    private static func prophotoToXYZD50(_ value: SIMD3<Double>) -> SIMD3<Double> {
        func invProPhoto(_ v: Double) -> Double {
            let a = abs(v)
            return a <= 16.0 / 512.0 ? v / 16.0 : (v < 0 ? -1 : 1) * pow(a, 1.8)
        }
        let lin = SIMD3(invProPhoto(value.x), invProPhoto(value.y), invProPhoto(value.z))
        return SIMD3(
            0.7977604896723027 * lin.x + 0.13518583717574031 * lin.y + 0.0313493495815248 * lin.z,
            0.2880711282292934 * lin.x + 0.7118432178101014 * lin.y + 0.00008565396060525902 * lin.z,
            0.8251046025104601 * lin.z
        )
    }

    private static func xyzD50ToProPhoto(_ xyzD50: SIMD3<Double>) -> SIMD3<Double> {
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

    private static func labFromPolar(_ value: SIMD3<Double>) -> SIMD3<Double> {
        let h = value.z.isNaN ? 0 : value.z
        let radians = h * .pi / 180
        return SIMD3(value.x, value.y * cos(radians), value.y * sin(radians))
    }

    private static func polarFromLab(_ lab: SIMD3<Double>) -> (SIMD3<Double>, UInt8) {
        let chroma = hypot(lab.y, lab.z)
        if chroma < 1e-4 {
            return (SIMD3(lab.x, chroma, 0), 1 << 2)
        }
        let hue = HueInterpolationMethod.normalized(atan2(lab.z, lab.y) * 180 / .pi)
        return (SIMD3(lab.x, chroma, hue), 0)
    }

    private static func polarFromOKLab(_ lab: SIMD3<Double>) -> (SIMD3<Double>, UInt8) {
        let chroma = hypot(lab.y, lab.z)
        if chroma < 1e-6 {
            return (SIMD3(lab.x, chroma, 0), 1 << 2)
        }
        let hue = HueInterpolationMethod.normalized(atan2(lab.z, lab.y) * 180 / .pi)
        return (SIMD3(lab.x, chroma, hue), 0)
    }

    private static func hslFromSRGB(_ srgb: SIMD3<Double>) -> (SIMD3<Double>, UInt8) {
        let (h, s, l) = srgbToHSL(r: srgb.x, g: srgb.y, b: srgb.z)
        let powerless: UInt8 = s < 1e-6 ? 1 : 0
        return (SIMD3(powerless != 0 ? 0 : h, s, l), powerless)
    }

    private static func srgbFromHSL(_ value: SIMD3<Double>) -> SIMD3<Double> {
        let h = value.x.isNaN ? 0 : HueInterpolationMethod.normalized(value.x)
        let rgba = hslToSRGB(
            hue: h,
            saturation: min(1, max(0, value.y)),
            lightness: min(1, max(0, value.z)),
            alpha: 1
        )
        return SIMD3(Double(rgba.x), Double(rgba.y), Double(rgba.z))
    }

    private static func hwbFromSRGB(_ srgb: SIMD3<Double>) -> (SIMD3<Double>, UInt8) {
        let maxC = max(srgb.x, max(srgb.y, srgb.z))
        let minC = min(srgb.x, min(srgb.y, srgb.z))
        let white = minC
        let black = 1 - maxC
        let (h, _, _) = srgbToHSL(r: srgb.x, g: srgb.y, b: srgb.z)
        let powerless: UInt8 = white + black >= 1 - 1e-6 ? 1 : 0
        return (SIMD3(powerless != 0 ? 0 : h, white, black), powerless)
    }

    private static func srgbFromHWB(_ value: SIMD3<Double>) -> SIMD3<Double> {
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
    }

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
