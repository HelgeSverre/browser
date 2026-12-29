import Foundation
import simd

/// Parses absolute or relative `oklab()` components into a native `ParsedColor`.
extension ColorParser {
    func oklabParsed(_ body: String) -> ParsedColor? {
        let arguments = ColorArguments(body, self) { origin in
            let lab = origin.converted(to: .oklab).components
            return ["l": lab.x, "a": lab.y, "b": lab.z, "alpha": origin.alpha]
        }
        guard let arguments, !arguments.isLegacy,
            let lightness = arguments.number(0, percentageReference: 1),
            let a = arguments.number(1, percentageReference: 0.4),
            let b = arguments.number(2, percentageReference: 0.4),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: .oklab,
            components: SIMD3(
                arguments.isNone(0) ? 0 : min(1, max(0, lightness)),
                arguments.isNone(1) ? 0 : a,
                arguments.isNone(2) ? 0 : b
            ),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }

    /// Parses absolute or relative `oklch()` components into a native `ParsedColor`.
    func oklchParsed(_ body: String) -> ParsedColor? {
        let arguments = ColorArguments(body, self) { origin in
            let converted = origin.converted(to: .oklch)
            let lch = converted.components
            let hue = lch.z.isNaN ? 0 : lch.z
            return [
                "l": lch.x, "c": lch.y, "h": hue < 0 ? hue + 360 : hue, "alpha": origin.alpha,
            ]
        }
        guard let arguments, !arguments.isLegacy,
            let lightness = arguments.number(0, percentageReference: 1),
            let chroma = arguments.number(1, percentageReference: 0.4).map({ max(0, $0) }),
            let hue = arguments.hue(2),
            let alpha = arguments.alpha
        else { return nil }
        return ParsedColor(
            space: .oklch,
            components: SIMD3(
                arguments.isNone(0) ? 0 : min(1, max(0, lightness)),
                arguments.isNone(1) ? 0 : chroma,
                arguments.isNone(2) ? 0 : hue
            ),
            alpha: arguments.isNone(3) ? 0 : alpha,
            missing: arguments.missingMask
        )
    }

    /// Parses absolute or relative `oklab()` components and converts them to the
    /// engine's gamma-encoded sRGB color representation.
    func oklab(_ body: String) -> SIMD4<Float>? {
        oklabParsed(body)?.toEncodedSRGB()
    }

    /// Parses absolute or relative `oklch()` components and converts polar chroma
    /// and hue to the rectangular OKLab components used by the conversion matrices.
    func oklch(_ body: String) -> SIMD4<Float>? {
        oklchParsed(body)?.toEncodedSRGB()
    }
}

package func gamutMappedSRGB(for source: SIMD3<Double>) -> SIMD3<Double> {
    let original = linearSRGB(forOKLab: source)
    guard !isInSRGBGamut(original) else { return encodedSRGB(original) }
    guard source.x > 0, source.x < 1 else {
        return SIMD3(repeating: source.x <= 0 ? 0 : 1)
    }

    // All sRGB colors have OKLCH chroma below 1. Bound the bisection
    // interval even when a finite CSS component is too large to square.
    let chroma = min(1, hypot(source.y, source.z))
    guard chroma > 0 else { return clippedEncodedSRGB(original) }
    let hue = atan2(source.z, source.y)
    let initialClipped = clippedEncodedSRGB(original)
    if deltaEOK(source, oklab(from: initialClipped)) < 0.02 { return initialClipped }

    var minimum = 0.0
    var maximum = chroma
    var minimumIsInGamut = true
    var clipped = initialClipped
    while maximum - minimum > 0.0001 {
        let midpoint = (minimum + maximum) / 2
        let candidate = SIMD3(source.x, midpoint * cos(hue), midpoint * sin(hue))
        let linearCandidate = linearSRGB(forOKLab: candidate)
        if minimumIsInGamut, isInSRGBGamut(linearCandidate) {
            minimum = midpoint
            continue
        }

        clipped = clippedEncodedSRGB(linearCandidate)
        let difference = deltaEOK(candidate, oklab(from: clipped))
        if difference < 0.02 {
            if 0.02 - difference < 0.0001 { return clipped }
            minimumIsInGamut = false
            minimum = midpoint
        } else {
            maximum = midpoint
        }
    }
    return clipped
}

func linearSRGB(forOKLab oklab: SIMD3<Double>) -> SIMD3<Double> {
    let lms = SIMD3(
        oklab.x + 0.3963377774 * oklab.y + 0.2158037573 * oklab.z,
        oklab.x - 0.1055613458 * oklab.y - 0.0638541728 * oklab.z,
        oklab.x - 0.0894841775 * oklab.y - 1.2914855480 * oklab.z
    )
    let cubedLMS = lms * lms * lms
    return SIMD3(
        4.0767416621 * cubedLMS.x - 3.3077115913 * cubedLMS.y + 0.2309699292 * cubedLMS.z,
        -1.2684380046 * cubedLMS.x + 2.6097574011 * cubedLMS.y - 0.3413193965 * cubedLMS.z,
        -0.0041960863 * cubedLMS.x - 0.7034186147 * cubedLMS.y + 1.7076147010 * cubedLMS.z
    )
}

func oklab(fromLinearSRGB linear: SIMD3<Double>) -> SIMD3<Double> {
    let lms = SIMD3(
        0.4122214708 * linear.x + 0.5363325363 * linear.y + 0.0514459929 * linear.z,
        0.2119034982 * linear.x + 0.6806995451 * linear.y + 0.1073969566 * linear.z,
        0.0883024619 * linear.x + 0.2817188376 * linear.y + 0.6299787005 * linear.z
    )
    let cubeRootLMS = SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
    return SIMD3(
        0.2104542553 * cubeRootLMS.x + 0.7936177850 * cubeRootLMS.y - 0.0040720468 * cubeRootLMS.z,
        1.9779984951 * cubeRootLMS.x - 2.4285922050 * cubeRootLMS.y + 0.4505937099 * cubeRootLMS.z,
        0.0259040371 * cubeRootLMS.x + 0.7827717662 * cubeRootLMS.y - 0.8086757660 * cubeRootLMS.z
    )
}

func linearSRGB(fromEncoded encodedSRGB: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(
        inverseSRGBTransfer(encodedSRGB.x),
        inverseSRGBTransfer(encodedSRGB.y),
        inverseSRGBTransfer(encodedSRGB.z)
    )
}

package func oklab(from encodedSRGB: SIMD3<Double>) -> SIMD3<Double> {
    oklab(fromLinearSRGB: linearSRGB(fromEncoded: encodedSRGB))
}

private func isInSRGBGamut(_ linear: SIMD3<Double>) -> Bool {
    linear.x >= 0 && linear.x <= 1
        && linear.y >= 0 && linear.y <= 1
        && linear.z >= 0 && linear.z <= 1
}

private func deltaEOK(_ lhs: SIMD3<Double>, _ rhs: SIMD3<Double>) -> Double {
    simd_distance(lhs, rhs)
}

func encodedSRGB(_ linear: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(srgbTransfer(linear.x), srgbTransfer(linear.y), srgbTransfer(linear.z))
}

func clippedEncodedSRGB(_ linear: SIMD3<Double>) -> SIMD3<Double> {
    let encoded = encodedSRGB(linear)
    return SIMD3(
        clampSRGB(encoded.x),
        clampSRGB(encoded.y),
        clampSRGB(encoded.z)
    )
}

func srgbTransfer(_ component: Double) -> Double {
    let sign = component < 0 ? -1.0 : 1.0
    let absValue = abs(component)
    if absValue <= 0.0031308 { return sign * 12.92 * absValue }
    return sign * (1.055 * pow(absValue, 1 / 2.4) - 0.055)
}

func inverseSRGBTransfer(_ component: Double) -> Double {
    let sign = component < 0 ? -1.0 : 1.0
    let absValue = abs(component)
    if absValue <= 0.04045 { return sign * absValue / 12.92 }
    return sign * pow((absValue + 0.055) / 1.055, 2.4)
}

private func clampSRGB(_ component: Double) -> Double {
    min(1, max(0, component))
}
