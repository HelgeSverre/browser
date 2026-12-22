import Foundation

/// Number conversions defined by ECMAScript.
enum JSNumber {
    /// `Number::toString` for radix 10.
    static func string(from value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value == 0 { return "0" }
        if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
        // All integers below 2^53 are exact and print without exponent or fraction.
        if value >= 0, value <= 9_007_199_254_740_991 {
            let integer = Int64(value)
            if Double(integer) == value { return String(integer) }
        }
        if value < 0, value >= -9_007_199_254_740_991 {
            let integer = Int64(-value)
            if Double(integer) == -value { return "-" + String(integer) }
        }
        if value < 0 { return "-" + string(from: -value) }

        // Swift prints the shortest digits that round-trip, which is what the specification asks for.
        let text = "\(value)"
        var mantissa = Substring(text)
        var exponent = 0
        if let marker = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = text[..<marker]
            exponent = Int(text[text.index(after: marker)...]) ?? 0
        }
        let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
        var digits = Array(parts[0].utf8) + (parts.count > 1 ? Array(parts[1].utf8) : [])
        var point = parts[0].utf8.count + exponent
        while digits.count > 1, digits.first == 48 {
            digits.removeFirst()
            point -= 1
        }
        while digits.count > 1, digits.last == 48 { digits.removeLast() }
        let count = digits.count
        let all = String(decoding: digits, as: UTF8.self)

        if count <= point, point <= 21 { return all + String(repeating: "0", count: point - count) }
        if point > 0, point <= 21 {
            return String(decoding: digits[..<point], as: UTF8.self) + "."
                + String(decoding: digits[point...], as: UTF8.self)
        }
        if point > -6, point <= 0 { return "0." + String(repeating: "0", count: -point) + all }
        let scientific = point - 1
        let suffix = "e" + (scientific < 0 ? "-" : "+") + String(abs(scientific))
        if count == 1 { return all + suffix }
        return String(decoding: digits[..<1], as: UTF8.self) + "."
            + String(decoding: digits[1...], as: UTF8.self)
            + suffix
    }

    /// `Number::toString` for a radix from 2 to 36.
    static func string(from value: Double, radix: Int) -> String {
        if radix == 10 || value.isNaN || value.isInfinite || value == 0 { return string(from: value) }
        if value < 0 { return "-" + string(from: -value, radix: radix) }
        let symbols = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        var whole = value.rounded(.down)
        var fraction = value - whole
        var integerDigits: [Character] = []
        if whole == 0 { integerDigits.append("0") }
        while whole > 0 {
            let digit = Int(whole.truncatingRemainder(dividingBy: Double(radix)))
            integerDigits.append(symbols[digit])
            whole = (whole / Double(radix)).rounded(.down)
        }
        var result = String(integerDigits.reversed())
        guard fraction > 0 else { return result }
        result.append(".")
        // Emit digits until the remaining fraction is below the precision of the value.
        var precision = max(value.ulp / 2, Double.leastNonzeroMagnitude)
        repeat {
            fraction *= Double(radix)
            precision *= Double(radix)
            let digit = Int(fraction.rounded(.down))
            result.append(symbols[min(digit, radix - 1)])
            fraction -= Double(digit)
        } while fraction >= precision && fraction > 0
        return result
    }

    static func isWhitespaceOrLineTerminator(_ scalar: Unicode.Scalar) -> Bool {
        JSLexer.isWhitespace(scalar) || JSLexer.isLineTerminator(scalar)
    }

    static func trim(_ text: String) -> Substring.UnicodeScalarView {
        var scalars = Substring(text).unicodeScalars
        while let first = scalars.first, isWhitespaceOrLineTerminator(first) { scalars.removeFirst() }
        while let last = scalars.last, isWhitespaceOrLineTerminator(last) { scalars.removeLast() }
        return scalars
    }

    /// `StringToNumber`.
    static func parse(_ text: String) -> Double {
        let scalars = Array(trim(text))
        if scalars.isEmpty { return 0 }
        if scalars.count > 2, scalars[0] == "0" {
            let radix: Int?
            switch scalars[1] {
            case "x", "X": radix = 16
            case "o", "O": radix = 8
            case "b", "B": radix = 2
            default: radix = nil
            }
            if let radix {
                var value = 0.0
                for scalar in scalars[2...] {
                    guard let digit = digitValue(scalar), digit < radix else { return .nan }
                    value = value * Double(radix) + Double(digit)
                }
                return value
            }
        }
        return decimalPrefix(scalars, requireWhole: true) ?? .nan
    }

    static func digitValue(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar {
        case "0"..."9": return Int(scalar.value - 48)
        case "a"..."z": return Int(scalar.value - 87)
        case "A"..."Z": return Int(scalar.value - 55)
        default: return nil
        }
    }

    /// Parses a `StrDecimalLiteral`. With `requireWhole` unset the longest valid prefix is used.
    static func decimalPrefix(_ scalars: [Unicode.Scalar], requireWhole: Bool) -> Double? {
        var index = 0
        var negative = false
        if index < scalars.count, scalars[index] == "+" || scalars[index] == "-" {
            negative = scalars[index] == "-"
            index += 1
        }
        let infinity = Array("Infinity".unicodeScalars)
        if scalars.count - index >= infinity.count,
            Array(scalars[index..<(index + infinity.count)]) == infinity
        {
            guard !requireWhole || scalars.count == index + infinity.count else { return nil }
            return negative ? -.infinity : .infinity
        }
        func isDigit(_ position: Int) -> Bool {
            position < scalars.count && scalars[position] >= "0" && scalars[position] <= "9"
        }
        let start = index
        while isDigit(index) { index += 1 }
        let integerDigits = index - start
        var fractionDigits = 0
        if index < scalars.count, scalars[index] == ".", integerDigits > 0 || isDigit(index + 1) {
            index += 1
            let fractionStart = index
            while isDigit(index) { index += 1 }
            fractionDigits = index - fractionStart
        }
        guard integerDigits + fractionDigits > 0 else { return nil }
        if index < scalars.count, scalars[index] == "e" || scalars[index] == "E" {
            var cursor = index + 1
            if cursor < scalars.count, scalars[cursor] == "+" || scalars[cursor] == "-" { cursor += 1 }
            if isDigit(cursor) {
                while isDigit(cursor) { cursor += 1 }
                index = cursor
            }
        }
        guard !requireWhole || index == scalars.count else { return nil }
        var literal = String.UnicodeScalarView()
        literal.append(contentsOf: scalars[start..<index])
        var normalized = String(literal)
        if normalized.hasPrefix(".") { normalized = "0" + normalized }
        normalized = normalized.replacingOccurrences(of: ".e", with: ".0e").replacingOccurrences(
            of: ".E",
            with: ".0E"
        )
        if normalized.hasSuffix(".") { normalized += "0" }
        guard let magnitude = Double(normalized) else { return nil }
        return negative ? -magnitude : magnitude
    }

    // MARK: Exact decimal digits

    /// The exact decimal expansion of a finite number that is zero or positive: its significant digits as
    /// ASCII, and the power of ten of the first one.
    static func exactDigits(_ value: Double) -> (digits: [UInt8], exponent: Int) {
        guard value != 0 else { return ([48], 0) }
        // No double needs more than 767 significant digits.
        var buffer = [CChar](repeating: 0, count: 832)
        let length = withVaList([value]) { vsnprintf(&buffer, buffer.count, "%.800e", $0) }
        let text = String(
            decoding: buffer.prefix(max(0, Int(length))).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
        let parts = text.split(separator: "e")
        guard parts.count == 2 else { return ([48], 0) }
        var digits = Array(parts[0].utf8.filter { $0 != 46 })
        while digits.count > 1, digits.last == 48 { digits.removeLast() }
        return (digits, Int(parts[1]) ?? 0)
    }

    /// The digits of the shortest decimal that converts back to `value`, which is zero or positive.
    static func shortestDigits(_ value: Double) -> (digits: [UInt8], exponent: Int) {
        guard value != 0 else { return ([48], 0) }
        let parts = value.description.split(separator: "e")
        let mantissa = Array(parts[0].utf8)
        var exponent =
            (mantissa.firstIndex(of: 46) ?? mantissa.count) - 1 + (parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
        var digits = mantissa.filter { $0 != 46 }
        while digits.count > 1, digits.first == 48 {
            digits.removeFirst()
            exponent -= 1
        }
        while digits.count > 1, digits.last == 48 { digits.removeLast() }
        return (digits, exponent)
    }

    /// Rounds a finite number that is zero or positive to `significantDigits` digits, or to `fraction`
    /// digits after the decimal point. A tie rounds up. The result has exactly the digits kept, which is
    /// none when the number rounds to zero at that position.
    static func rounded(_ value: Double, significantDigits: Int?, fraction: Int?) -> (
        digits: [UInt8], exponent: Int
    ) {
        var (digits, exponent) = exactDigits(value)
        let zero = value == 0
        var keep = significantDigits ?? (exponent + 1 + (fraction ?? 0))
        if zero, let significantDigits { return (Array(repeating: 48, count: significantDigits), 0) }
        if keep < 0 { return ([], exponent) }
        let roundsUp = keep < digits.count && digits[keep] >= 53
        digits = Array(digits.prefix(keep))
        digits += Array(repeating: 48, count: keep - digits.count)
        if roundsUp {
            var position = keep - 1
            while position >= 0, digits[position] == 57 {
                digits[position] = 48
                position -= 1
            }
            if position >= 0 {
                digits[position] += 1
            } else {
                digits.insert(49, at: 0)
                exponent += 1
                if significantDigits != nil { digits.removeLast() } else { keep += 1 }
            }
        }
        if significantDigits == nil, digits.isEmpty { return ([], exponent) }
        return (digits, exponent)
    }

    @inline(__always)
    static func toInt32(_ number: Double) -> Int32 {
        // Every integer in this range converts exactly, and its low bits are the result.
        if abs(number) < 9_007_199_254_740_992 { return Int32(truncatingIfNeeded: Int64(number)) }
        return wrapToInt32(number)
    }

    @inline(never)
    private static func wrapToInt32(_ number: Double) -> Int32 {
        Int32(truncatingIfNeeded: wrapToUint32(number))
    }

    @inline(__always)
    static func toUint32(_ number: Double) -> UInt32 {
        if abs(number) < 9_007_199_254_740_992 { return UInt32(truncatingIfNeeded: Int64(number)) }
        return wrapToUint32(number)
    }

    @inline(never)
    private static func wrapToUint32(_ number: Double) -> UInt32 {
        guard number.isFinite, number != 0 else { return 0 }
        let modulo = number.rounded(.towardZero).truncatingRemainder(dividingBy: 4_294_967_296)
        return UInt32(modulo < 0 ? modulo + 4_294_967_296 : modulo)
    }

    static func toIntegerOrInfinity(_ number: Double) -> Double {
        if number.isNaN { return 0 }
        if number.isInfinite { return number }
        let truncated = number.rounded(.towardZero)
        return truncated == 0 ? 0 : truncated
    }

    /// `Number::exponentiate`, which differs from C `pow` for a base of magnitude one.
    static func power(_ base: Double, _ exponent: Double) -> Double {
        if exponent.isNaN { return .nan }
        if exponent == 0 { return 1 }
        if abs(base) == 1, exponent.isInfinite { return .nan }
        return Foundation.pow(base, exponent)
    }

    /// Exact fixed-point accumulator over the entire finite IEEE-754 binary64 range.
    /// Every finite double is an exact integer multiple of `2^-1074`; 35 `UInt64` words
    /// (2240 signed two's-complement bits) cover `2^-1074` through `2^1024` with 141 bits
    /// of headroom above `Double.greatestFiniteMagnitude` for cancellation without overflow.
    struct ExactSum {
        private static let wordCount = 35
        private var words = [UInt64](repeating: 0, count: wordCount)

        /// Adds a finite non-zero double to the exact sum.
        mutating func add(_ value: Double) {
            let bits = value.bitPattern
            let isNegative = (bits >> 63) != 0
            let biasedExp = Int((bits >> 52) & 0x7FF)
            let fraction = bits & 0x000F_FFFF_FFFF_FFFF
            let mantissa: UInt64
            let bitOffset: Int
            if biasedExp == 0 {
                mantissa = fraction
                bitOffset = 0
            } else {
                mantissa = (1 << 52) | fraction
                bitOffset = biasedExp - 1
            }

            let wordIndex = bitOffset >> 6
            let bitShift = bitOffset & 63
            let lo = mantissa << bitShift
            let hi = bitShift == 0 ? 0 : (mantissa >> (64 - bitShift))

            if !isNegative {
                let (sum0, c0) = words[wordIndex].addingReportingOverflow(lo)
                words[wordIndex] = sum0
                var carry: UInt64 = c0 ? 1 : 0
                if hi != 0 || carry != 0 {
                    let (sum1, c1) = words[wordIndex + 1].addingReportingOverflow(hi)
                    let (sum2, c2) = sum1.addingReportingOverflow(carry)
                    words[wordIndex + 1] = sum2
                    carry = (c1 || c2) ? 1 : 0
                    var index = wordIndex + 2
                    while carry != 0, index < Self.wordCount {
                        let (sum, overflow) = words[index].addingReportingOverflow(1)
                        words[index] = sum
                        carry = overflow ? 1 : 0
                        index += 1
                    }
                }
            } else {
                let (diff0, b0) = words[wordIndex].subtractingReportingOverflow(lo)
                words[wordIndex] = diff0
                var borrow: UInt64 = b0 ? 1 : 0
                if hi != 0 || borrow != 0 {
                    let (diff1, b1) = words[wordIndex + 1].subtractingReportingOverflow(hi)
                    let (diff2, b2) = diff1.subtractingReportingOverflow(borrow)
                    words[wordIndex + 1] = diff2
                    borrow = (b1 || b2) ? 1 : 0
                    var index = wordIndex + 2
                    while borrow != 0, index < Self.wordCount {
                        let (diff, underflow) = words[index].subtractingReportingOverflow(1)
                        words[index] = diff
                        borrow = underflow ? 1 : 0
                        index += 1
                    }
                }
            }
        }

        /// Rounds the exact sum to the nearest IEEE-754 binary64 value (ties to even).
        /// An exact zero sum returns `+0.0`.
        func rounded() -> Double {
            let isNegative = (words[Self.wordCount - 1] & (1 << 63)) != 0
            var magnitude = words
            if isNegative {
                var carry: UInt64 = 1
                for i in 0..<Self.wordCount {
                    let (sum, overflow) = (~magnitude[i]).addingReportingOverflow(carry)
                    magnitude[i] = sum
                    carry = overflow ? 1 : 0
                }
            }
            var topWord = Self.wordCount - 1
            while topWord >= 0, magnitude[topWord] == 0 { topWord -= 1 }
            guard topWord >= 0 else { return 0.0 }

            let msb = topWord * 64 + (63 - magnitude[topWord].leadingZeroBitCount)
            let signBit: UInt64 = isNegative ? (1 << 63) : 0

            // Subnormal range: exact multiple of 2^-1074 with no discarded low bits.
            if msb < 52 {
                return Double(bitPattern: signBit | magnitude[0])
            }

            let shift = msb - 52
            let wordIndex = shift >> 6
            let bitIndex = shift & 63
            var significand = magnitude[wordIndex] >> bitIndex
            if bitIndex > 11 {
                significand |= magnitude[wordIndex + 1] << (64 - bitIndex)
            }

            var biasedExp = shift + 1
            if shift > 0 {
                let halfPos = shift - 1
                let halfWord = halfPos >> 6
                let halfBit = halfPos & 63
                let roundBit = ((magnitude[halfWord] >> halfBit) & 1) != 0
                var sticky = false
                if halfBit > 0 {
                    sticky = (magnitude[halfWord] & ((UInt64(1) << halfBit) - 1)) != 0
                }
                if !sticky {
                    for i in 0..<halfWord where magnitude[i] != 0 {
                        sticky = true
                        break
                    }
                }
                if roundBit && (sticky || (significand & 1) != 0) {
                    significand += 1
                    if significand == (1 << 53) {
                        significand >>= 1
                        biasedExp += 1
                    }
                }
            }

            if biasedExp >= 2047 { return isNegative ? -.infinity : .infinity }
            let fraction = significand & 0x000F_FFFF_FFFF_FFFF
            return Double(bitPattern: signBit | (UInt64(biasedExp) << 52) | fraction)
        }
    }
}
