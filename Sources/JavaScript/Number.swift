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

    static func toInt32(_ number: Double) -> Int32 {
        Int32(truncatingIfNeeded: Int64(toUint32(number)))
    }

    static func toUint32(_ number: Double) -> UInt32 {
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
}
