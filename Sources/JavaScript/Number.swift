import Foundation

#if arch(arm64)
    import _Builtin_intrinsics.arm.acle
#endif

/// Number conversions defined by ECMAScript.
enum JSNumber {
    static func isWhitespaceOrLineTerminator(_ scalar: Unicode.Scalar) -> Bool {
        JSLexer.isWhitespace(scalar) || JSLexer.isLineTerminator(scalar)
    }

    static func trim(_ text: String) -> Substring.UnicodeScalarView {
        var scalars = Substring(text).unicodeScalars
        while let first = scalars.first, isWhitespaceOrLineTerminator(first) { scalars.removeFirst() }
        while let last = scalars.last, isWhitespaceOrLineTerminator(last) { scalars.removeLast() }
        return scalars
    }

    /// The bytes of UTF-8 text without white space and line terminators at its start and end.
    static func trim(_ bytes: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8> {
        // Most text has none.
        if let first = bytes.first, let last = bytes.last, 0x21...0x7E ~= first, 0x21...0x7E ~= last {
            return bytes
        }
        /// How many bytes the white space that starts at `index` takes. No white space takes four.
        func whitespaceLength(at index: Int, end: Int) -> Int {
            let first = bytes[index]
            if first < 0x80 { return first == 32 || 9...13 ~= first ? 1 : 0 }
            let length = first < 0xE0 ? 2 : 3
            guard 0xC2...0xEF ~= first, index + length <= end else { return 0 }
            var value = UInt32(first) & (length == 2 ? 0x1F : 0x0F)
            for byte in bytes[(index + 1)..<(index + length)] { value = value << 6 | UInt32(byte & 0x3F) }
            return Unicode.Scalar(value).map(isWhitespaceOrLineTerminator) == true ? length : 0
        }
        var start = 0
        var end = bytes.count
        while start < end {
            let length = whitespaceLength(at: start, end: end)
            if length == 0 { break }
            start += length
        }
        while start < end {
            var last = end - 1
            while last > start, bytes[last] & 0xC0 == 0x80 { last -= 1 }
            let length = whitespaceLength(at: last, end: end)
            if length == 0 { break }
            end = last
        }
        return UnsafeBufferPointer(rebasing: bytes[start..<end])
    }

    /// `StringToNumber`.
    static func parse(_ text: String) -> Double {
        var text = text
        return text.withUTF8(parse)
    }

    static func parse(_ text: UnsafeBufferPointer<UInt8>) -> Double {
        let bytes = trim(text)
        if bytes.isEmpty { return 0 }
        if bytes.count > 2, bytes[0] == UInt8(ascii: "0") {
            let radix: Int?
            switch bytes[1] | 0x20 {
            case UInt8(ascii: "x"): radix = 16
            case UInt8(ascii: "o"): radix = 8
            case UInt8(ascii: "b"): radix = 2
            default: radix = nil
            }
            if let radix {
                let (value, count) = digits(bytes[2...], radix: radix)
                return count == bytes.count - 2 ? value : .nan
            }
        }
        return decimalPrefix(bytes, requireWhole: true) ?? .nan
    }

    /// The value of the digits that `bytes` starts with, and how many there are.
    static func digits(_ bytes: Slice<UnsafeBufferPointer<UInt8>>, radix: Int) -> (value: Double, count: Int)
    {
        let base = bytes.base
        let end = bytes.endIndex
        var index = bytes.startIndex
        // Integer steps while the next one stays below 2^53, where each step in a double is exact too.
        let exactLimit = (UInt64(1) << 53) / 36
        var exact: UInt64 = 0
        while index < end, exact < exactLimit {
            let digit = digitValue(byte: base[index])
            guard digit < radix else { return (Double(exact), index - bytes.startIndex) }
            exact = exact &* UInt64(radix) &+ UInt64(digit)
            index += 1
        }
        var value = Double(exact)
        while index < end {
            let digit = digitValue(byte: base[index])
            guard digit < radix else { break }
            value = value * Double(radix) + Double(digit)
            index += 1
        }
        return (value, index - bytes.startIndex)
    }

    /// The value of an ASCII digit or letter, and 36 or more for any other byte.
    @inline(__always)
    static func digitValue(byte: UInt8) -> Int {
        let decimal = byte &- 48
        if decimal < 10 { return Int(decimal) }
        let letter = (byte | 0x20) &- 97
        return letter < 26 ? Int(letter) + 10 : 36
    }

    static func digitValue(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar {
        case "0"..."9": return Int(scalar.value - 48)
        case "a"..."z": return Int(scalar.value - 87)
        case "A"..."Z": return Int(scalar.value - 55)
        default: return nil
        }
    }

    private static let pow10Double:
        (
            Double, Double, Double, Double, Double, Double, Double, Double,
            Double, Double, Double, Double, Double, Double, Double, Double,
            Double, Double, Double, Double, Double, Double, Double
        ) = (
            1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
            1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
            1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
        )

    @inline(__always)
    private static func powerOfTenDouble(_ exponent: Int) -> Double {
        withUnsafePointer(to: pow10Double) {
            UnsafeRawPointer($0).assumingMemoryBound(to: Double.self)[exponent]
        }
    }

    @inline(__always)
    static func parseIntBytes(_ text: UnsafeBufferPointer<UInt8>, radix requested: Int32) -> Double {
        var bytes = trim(text)[...]
        let negative = bytes.first == UInt8(ascii: "-")
        if negative || bytes.first == UInt8(ascii: "+") { bytes = bytes.dropFirst() }
        var radix = requested == 0 ? 10 : Int(requested)
        guard 2...36 ~= radix else { return .nan }
        if requested == 0 || radix == 16, bytes.first == UInt8(ascii: "0"),
            let marker = bytes.dropFirst().first, marker | 0x20 == UInt8(ascii: "x")
        {
            bytes = bytes.dropFirst(2)
            radix = 16
        }
        let (value, count) = digits(bytes, radix: radix)
        guard count > 0 else { return .nan }
        return negative ? -value : value
    }

    /// Parses a `StrDecimalLiteral`. With `requireWhole` unset the longest valid prefix is used.
    static func decimalPrefix(_ bytes: UnsafeBufferPointer<UInt8>, requireWhole: Bool) -> Double? {
        var index = 0
        var negative = false
        if let sign = bytes.first, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") {
            negative = sign == UInt8(ascii: "-")
            index = 1
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "I") {
            guard bytes[index...].starts(with: "Infinity".utf8), !requireWhole || bytes.count == index + 8
            else { return nil }
            return negative ? -.infinity : .infinity
        }
        // The digits as one integer, as long as it converts exactly.
        var significand: UInt64 = 0
        var isExact = true
        func skipDigits() -> Int {
            let start = index
            while index < bytes.count, 48...57 ~= bytes[index] {
                if significand < 1 << 53 {
                    significand = significand * 10 + UInt64(bytes[index] - 48)
                } else {
                    isExact = false
                }
                index += 1
            }
            return index - start
        }
        let start = index
        let integerDigits = skipDigits()
        var fractionDigits = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            fractionDigits = skipDigits()
        }
        guard integerDigits + fractionDigits > 0 else { return nil }
        let mantissaEnd = index
        var exponent = 0
        if index < bytes.count, bytes[index] | 0x20 == UInt8(ascii: "e") {
            var cursor = index + 1
            var isNegative = false
            if cursor < bytes.count, bytes[cursor] == UInt8(ascii: "+") || bytes[cursor] == UInt8(ascii: "-")
            {
                isNegative = bytes[cursor] == UInt8(ascii: "-")
                cursor += 1
            }
            if cursor < bytes.count, 48...57 ~= bytes[cursor] {
                while cursor < bytes.count, 48...57 ~= bytes[cursor] {
                    // More digits only move the number further out of the range that is computed here.
                    if exponent < 1 << 32 { exponent = exponent * 10 + Int(bytes[cursor] - 48) }
                    cursor += 1
                }
                if isNegative { exponent = -exponent }
                index = cursor
            }
        }
        guard !requireWhole || index == bytes.count else { return nil }
        let magnitude: Double
        let power = exponent - fractionDigits
        if isExact, significand <= 1 << 53, abs(power) <= 22 {
            // Both operands are exact, since 10^22 is the largest power of ten that a double holds, so the
            // one operation rounds the exact quotient or product.
            let scale = powerOfTenDouble(abs(power))
            magnitude = power < 0 ? Double(significand) / scale : Double(significand) * scale
        } else {
            // Swift requires digits on both sides of a point.
            var literal = integerDigits == 0 ? "0" : ""
            let mantissa = bytes[start..<(fractionDigits == 0 ? start + integerDigits : mantissaEnd)]
            literal += String(decoding: mantissa, as: UTF8.self)
            literal += String(decoding: bytes[mantissaEnd..<index], as: UTF8.self)
            guard let value = Double(literal) else { return nil }
            magnitude = value
        }
        return negative ? -magnitude : magnitude
    }

    @_transparent
    static func toInt32(_ number: Double) -> Int32 {
        #if arch(arm64)
            // The processor has an instruction for exactly this conversion.
            return __jcvt(number)
        #else
            // Every integer in this range converts exactly, and its low bits are the result.
            if abs(number) < 9_007_199_254_740_992 { return Int32(truncatingIfNeeded: Int64(number)) }
            return wrapToInt32(number)
        #endif
    }

    @_transparent
    static func toUint32(_ number: Double) -> UInt32 { UInt32(bitPattern: toInt32(number)) }

    #if !arch(arm64)
        @inline(never)
        private static func wrapToInt32(_ number: Double) -> Int32 {
            guard number.isFinite, number != 0 else { return 0 }
            let modulo = number.rounded(.towardZero).truncatingRemainder(dividingBy: 4_294_967_296)
            return Int32(truncatingIfNeeded: Int64(modulo))
        }
    #endif

    /// `Math.round`: the nearest integer, and the larger one of two that are equally near.
    static func roundHalfUp(_ number: Double) -> Double {
        guard number.isFinite, number != 0 else { return number }
        let lower = number.rounded(.down)
        let rounded = number - lower >= 0.5 ? lower + 1 : lower
        return rounded == 0 && number < 0 ? -0.0 : rounded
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
