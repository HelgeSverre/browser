import Foundation
import simd

/// Parses absolute or relative `oklab()` components into a native `ParsedColor`.
extension ColorParser {
    func oklabParsed(_ body: String) -> ParsedColor? {
        oklabParsed(body[...])
    }

    func oklabParsed(_ body: Substring) -> ParsedColor? {
        if let fast = Self.parseFastOKLab(body) { return fast }
        let arguments = ColorArguments(String(body), self) { origin in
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
        oklchParsed(body[...])
    }

    func oklchParsed(_ body: Substring) -> ParsedColor? {
        if let fast = Self.parseFastOKLCH(body) { return fast }
        let arguments = ColorArguments(String(body), self) { origin in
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

    /// Zero-allocation UTF-8 fast path for plain non-relative `oklab(L a b [/ A])`.
    /// Returns `nil` for relative colors (`from`), `none`, `calc()`, or any unusual syntax
    /// so `ColorArguments` handles them with full spec parity.
    private static func parseFastOKLab(_ body: Substring) -> ParsedColor? {
        body.utf8.withContiguousStorageIfAvailable { bytes -> ParsedColor? in
            var scanner = OKColorScanner(bytes: bytes)
            scanner.skipWhitespace()
            guard let lightness = scanner.parseNumberOrPercentage(in: body, percentageReference: 1),
                scanner.consumeRequiredWhitespace(),
                let a = scanner.parseNumberOrPercentage(in: body, percentageReference: 0.4),
                scanner.consumeRequiredWhitespace(),
                let b = scanner.parseNumberOrPercentage(in: body, percentageReference: 0.4),
                let alpha = scanner.parseOptionalAlpha(in: body)
            else { return nil }
            return ParsedColor(
                space: .oklab,
                components: SIMD3(min(1, max(0, lightness)), a, b),
                alpha: alpha,
                missing: 0
            )
        } ?? nil
    }

    /// Zero-allocation UTF-8 fast path for plain non-relative `oklch(L C H [/ A])`.
    /// Returns `nil` for relative colors (`from`), `none`, `calc()`, or any unusual syntax
    /// so `ColorArguments` handles them with full spec parity.
    private static func parseFastOKLCH(_ body: Substring) -> ParsedColor? {
        body.utf8.withContiguousStorageIfAvailable { bytes -> ParsedColor? in
            var scanner = OKColorScanner(bytes: bytes)
            scanner.skipWhitespace()
            guard let lightness = scanner.parseNumberOrPercentage(in: body, percentageReference: 1),
                scanner.consumeRequiredWhitespace(),
                let chroma = scanner.parseNumberOrPercentage(in: body, percentageReference: 0.4),
                scanner.consumeRequiredWhitespace(),
                let hue = scanner.parseHue(in: body),
                let alpha = scanner.parseOptionalAlpha(in: body)
            else { return nil }
            return ParsedColor(
                space: .oklch,
                components: SIMD3(min(1, max(0, lightness)), max(0, chroma), hue),
                alpha: alpha,
                missing: 0
            )
        } ?? nil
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

private struct OKColorScanner {
    let bytes: UnsafeBufferPointer<UInt8>
    let count: Int
    var index = 0

    private static let powersOfTen: [Double] = [
        1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    ]

    init(bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
        self.count = bytes.count
    }

    @inline(__always)
    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    @inline(__always)
    private func isTokenDelimiter(at pos: Int) -> Bool {
        pos == count || isCSSWhitespaceByte(bytes[pos]) || bytes[pos] == 0x2F /* / */
    }

    @inline(__always)
    mutating func skipWhitespace() {
        while index < count, isCSSWhitespaceByte(bytes[index]) {
            index &+= 1
        }
    }

    @inline(__always)
    mutating func consumeRequiredWhitespace() -> Bool {
        guard index < count, isCSSWhitespaceByte(bytes[index]) else { return false }
        index &+= 1
        skipWhitespace()
        return true
    }

    mutating func parseNumber(in body: Substring) -> Double? {
        guard index < count else { return nil }
        let start = index
        var isNegative = false
        let first = bytes[index]
        if first == 0x2D /* - */ {
            isNegative = true
            index &+= 1
        } else if first == 0x2B /* + */ {
            index &+= 1
        }
        var digits: UInt64 = 0
        var digitCount = 0
        var hasInteger = false
        while index < count, Self.isDigit(bytes[index]) {
            if digitCount < 16 {
                digits = digits &* 10 &+ UInt64(bytes[index] &- 0x30)
            }
            digitCount &+= 1
            hasInteger = true
            index &+= 1
        }
        var fractionCount = 0
        if index < count, bytes[index] == 0x2E /* . */ {
            if index &+ 1 < count, Self.isDigit(bytes[index &+ 1]) {
                index &+= 1
                while index < count, Self.isDigit(bytes[index]) {
                    if digitCount < 16 {
                        digits = digits &* 10 &+ UInt64(bytes[index] &- 0x30)
                    }
                    digitCount &+= 1
                    fractionCount &+= 1
                    index &+= 1
                }
            } else if !hasInteger {
                return nil
            }
        } else if !hasInteger {
            return nil
        }

        var hasExponent = false
        if index < count, (bytes[index] | 0x20) == 0x65 /* e */ {
            var next = index &+ 1
            if next < count, bytes[next] == 0x2B || bytes[next] == 0x2D {
                next &+= 1
            }
            if next < count, Self.isDigit(bytes[next]) {
                hasExponent = true
                index = next &+ 1
                while index < count, Self.isDigit(bytes[index]) {
                    index &+= 1
                }
            }
        }

        if !hasExponent, digitCount <= 15 {
            let value = Double(digits) / Self.powersOfTen[fractionCount]
            return isNegative ? -value : value
        }
        let utf8 = body.utf8
        let startIdx = utf8.index(utf8.startIndex, offsetBy: start)
        let endIdx = utf8.index(utf8.startIndex, offsetBy: index)
        guard let parsed = Double(body[startIdx..<endIdx]), parsed.isFinite else { return nil }
        return parsed
    }

    mutating func parseNumberOrPercentage(in body: Substring, percentageReference: Double) -> Double? {
        guard let number = parseNumber(in: body) else { return nil }
        if index < count, bytes[index] == 0x25 /* % */ {
            index &+= 1
            guard isTokenDelimiter(at: index) else { return nil }
            let scaled = number * percentageReference / 100
            return scaled.isFinite ? scaled : nil
        }
        guard isTokenDelimiter(at: index) else { return nil }
        return number
    }

    mutating func parseHue(in body: Substring) -> Double? {
        guard let number = parseNumber(in: body) else { return nil }
        let unitStart = index
        while index < count, !isCSSWhitespaceByte(bytes[index]), bytes[index] != 0x2F /* / */ {
            index &+= 1
        }
        let degrees: Double
        switch index &- unitStart {
        case 0:
            degrees = number
        case 3:
            let b0 = bytes[unitStart] | 0x20
            let b1 = bytes[unitStart &+ 1] | 0x20
            let b2 = bytes[unitStart &+ 2] | 0x20
            if b0 == 0x64 && b1 == 0x65 && b2 == 0x67 /* deg */ {
                degrees = number
            } else if b0 == 0x72 && b1 == 0x61 && b2 == 0x64 /* rad */ {
                degrees = number * 180 / .pi
            } else {
                return nil
            }
        case 4:
            let b0 = bytes[unitStart] | 0x20
            let b1 = bytes[unitStart &+ 1] | 0x20
            let b2 = bytes[unitStart &+ 2] | 0x20
            let b3 = bytes[unitStart &+ 3] | 0x20
            if b0 == 0x67 && b1 == 0x72 && b2 == 0x61 && b3 == 0x64 /* grad */ {
                degrees = number * 0.9
            } else if b0 == 0x74 && b1 == 0x75 && b2 == 0x72 && b3 == 0x6E /* turn */ {
                degrees = number * 360
            } else {
                return nil
            }
        default:
            return nil
        }
        guard degrees.isFinite else { return nil }
        let hue = degrees.truncatingRemainder(dividingBy: 360)
        return hue < 0 ? hue + 360 : hue
    }

    mutating func parseOptionalAlpha(in body: Substring) -> Double? {
        skipWhitespace()
        if index == count { return 1 }
        guard bytes[index] == 0x2F /* / */ else { return nil }
        index &+= 1
        skipWhitespace()
        guard let rawAlpha = parseNumberOrPercentage(in: body, percentageReference: 1) else {
            return nil
        }
        skipWhitespace()
        guard index == count else { return nil }
        return min(1, max(0, rawAlpha))
    }
}
