import Foundation
import Graphics
import simd

/// Parses absolute `oklab()` components and converts them to the engine's
/// gamma-encoded sRGB color representation.
func parseOKLab(_ body: String) -> Color? {
    guard let arguments = parseOKLabArguments(body),
        let lightness = oklabLightness(arguments.components[0]),
        let a = oklabOpponent(arguments.components[1]),
        let b = oklabOpponent(arguments.components[2])
    else { return nil }

    return oklabColor(lightness: lightness, a: a, b: b, alpha: arguments.alpha)
}

/// Parses absolute `oklch()` components and converts polar chroma and hue to
/// the rectangular OKLab components used by the conversion matrices.
func parseOKLCH(_ body: String) -> Color? {
    guard let arguments = parseOKLabArguments(body),
        let lightness = oklabLightness(arguments.components[0]),
        let chroma = oklabChroma(arguments.components[1]),
        let hue = oklabHue(arguments.components[2])
    else { return nil }

    let radians = hue * .pi / 180
    return oklabColor(
        lightness: lightness,
        a: chroma * cos(radians),
        b: chroma * sin(radians),
        alpha: arguments.alpha
    )
}

private struct OKLabArguments {
    let components: [String]
    let alpha: Double
}

private func parseOKLabArguments(_ body: String) -> OKLabArguments? {
    // CSS Color 4's OKLab functions use space-separated components. Commas
    // are intentionally rejected because these functions have no legacy form.
    guard !body.contains(",") else { return nil }
    let tokens = body
        .replacingOccurrences(of: "/", with: " / ")
        .split(whereSeparator: { $0.isWhitespace })
        .map(String.init)

    let slashIndices = tokens.indices.filter { tokens[$0] == "/" }
    guard slashIndices.count <= 1 else { return nil }
    if let slash = slashIndices.first {
        guard slash == 3, tokens.count == 5, let alpha = oklabAlpha(tokens[4]) else { return nil }
        return OKLabArguments(components: Array(tokens[..<slash]), alpha: alpha)
    }
    guard tokens.count == 3 else { return nil }
    return OKLabArguments(components: tokens, alpha: 1)
}

private func oklabLightness(_ text: String) -> Double? {
    guard let value = oklabComponent(text, percentageScale: 0.01) else { return nil }
    return min(1, max(0, value))
}

private func oklabOpponent(_ text: String) -> Double? {
    oklabComponent(text, percentageScale: 0.004)
}

private func oklabChroma(_ text: String) -> Double? {
    guard let value = oklabComponent(text, percentageScale: 0.004) else { return nil }
    return max(0, value)
}

private func oklabHue(_ text: String) -> Double? {
    text == "none" ? 0 : cssAngle(text)
}

private func oklabAlpha(_ text: String) -> Double? {
    text == "none" ? 0 : normalizedComponent(text)
}

private func oklabComponent(_ text: String, percentageScale: Double) -> Double? {
    if text == "none" { return 0 }
    let isPercentage = text.hasSuffix("%")
    let number = isPercentage ? text.dropLast() : text[...]
    guard let value = Double(number), value.isFinite else { return nil }
    return isPercentage ? value * percentageScale : value
}

private func oklabColor(lightness: Double, a: Double, b: Double, alpha: Double) -> Color {
    let encodedSRGB = gamutMappedSRGB(for: SIMD3(lightness, a, b))
    return Color(Float(encodedSRGB.x), Float(encodedSRGB.y), Float(encodedSRGB.z), Float(alpha))
}

private func gamutMappedSRGB(for source: SIMD3<Double>) -> SIMD3<Double> {
    let original = linearSRGB(for: source)
    guard !isInSRGBGamut(original) else { return encodedSRGB(original) }
    guard source.x > 0, source.x < 1 else {
        return SIMD3(repeating: source.x <= 0 ? 0 : 1)
    }

    let chroma = sqrt(source.y * source.y + source.z * source.z)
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
        let linearCandidate = linearSRGB(for: candidate)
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

private func linearSRGB(for oklab: SIMD3<Double>) -> SIMD3<Double> {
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

private func oklab(from encodedSRGB: SIMD3<Double>) -> SIMD3<Double> {
    let linear = SIMD3(
        inverseSRGBTransfer(encodedSRGB.x),
        inverseSRGBTransfer(encodedSRGB.y),
        inverseSRGBTransfer(encodedSRGB.z)
    )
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

private func isInSRGBGamut(_ linear: SIMD3<Double>) -> Bool {
    linear.x >= 0 && linear.x <= 1
        && linear.y >= 0 && linear.y <= 1
        && linear.z >= 0 && linear.z <= 1
}

private func deltaEOK(_ lhs: SIMD3<Double>, _ rhs: SIMD3<Double>) -> Double {
    let difference = lhs - rhs
    return sqrt(difference.x * difference.x + difference.y * difference.y + difference.z * difference.z)
}

private func encodedSRGB(_ linear: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(srgbTransfer(linear.x), srgbTransfer(linear.y), srgbTransfer(linear.z))
}

private func clippedEncodedSRGB(_ linear: SIMD3<Double>) -> SIMD3<Double> {
    let encoded = encodedSRGB(linear)
    return SIMD3(
        clampSRGB(encoded.x),
        clampSRGB(encoded.y),
        clampSRGB(encoded.z)
    )
}

private func srgbTransfer(_ component: Double) -> Double {
    if component <= 0.0031308 { return 12.92 * component }
    return 1.055 * pow(component, 1 / 2.4) - 0.055
}

private func inverseSRGBTransfer(_ component: Double) -> Double {
    if component <= 0.04045 { return component / 12.92 }
    return pow((component + 0.055) / 1.055, 2.4)
}

private func clampSRGB(_ component: Double) -> Double {
    min(1, max(0, component))
}
