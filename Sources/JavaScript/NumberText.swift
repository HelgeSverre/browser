import Foundation

/// Numbers written as text. Every result is what the exact binary value gives, whichever of these ways
/// finds its digits: integer arithmetic when 128 bits hold every step, a few digits more than asked for
/// from the C library otherwise, and the full expansion when those digits look like a tie.
extension JSNumber {
    /// `Number::toString` for radix 10.
    static func string(from value: Double) -> String { text(from: value).text }

    static func text(from value: Double) -> JSString {
        let magnitude = abs(value)
        // All integers below 2^53 are exact and print without exponent or fraction.
        if magnitude < 0x1p53 {
            let integer = Int64(magnitude)
            if Double(integer) == magnitude {
                if value >= 0 {
                    if integer < 10_000 {
                        return .unpackPackedASCII(smallDecimal(Int(integer)))
                    }
                    if let packed = PackedASCII.integer(Int(integer)) {
                        return .unpackPackedASCII(packed)
                    }
                }
                return JSString(asciiCapacity: 24) {
                    $0.append(UInt8(ascii: "-"))
                    $0.append(decimal: UInt64(integer))
                }
            }
        }
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
        return JSString(asciiCapacity: 40) { text in
            text.appendSign(of: value)
            withShortestDigits(magnitude) { digits, exponent in
                let point = exponent + 1
                if digits.count <= point, point <= 21 {
                    text.append(digits[...])
                    text.append(zeros: point - digits.count)
                } else if point > 0, point <= 21 {
                    text.append(digits[..<point])
                    text.append(UInt8(ascii: "."))
                    text.append(digits[point...])
                } else if point > -6, point <= 0 {
                    text.append(zeros: 1)
                    text.append(UInt8(ascii: "."))
                    text.append(zeros: -point)
                    text.append(digits[...])
                } else {
                    text.append(scientific: digits, exponent: exponent)
                }
            }
        }
    }

    /// `Number.prototype.toFixed` for a finite number below 10^21.
    static func fixed(_ value: Double, fraction: Int) -> JSString {
        if let integer = scaled(abs(value), power: fraction), fraction <= 20 {
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 44) { buffer in
                var start = 44
                var rest = integer
                if fraction > 0 {
                    for _ in 0..<fraction {
                        start -= 1
                        let q = rest / 10
                        buffer[start] = UInt8(truncatingIfNeeded: 48 &+ (rest &- q &* 10))
                        rest = q
                    }
                    start -= 1
                    buffer[start] = UInt8(ascii: ".")
                }
                repeat {
                    start -= 1
                    let q = rest / 10
                    buffer[start] = UInt8(truncatingIfNeeded: 48 &+ (rest &- q &* 10))
                    rest = q
                } while rest > 0
                if value < 0 {
                    start -= 1
                    buffer[start] = UInt8(ascii: "-")
                }
                return JSString(ascii: UnsafeBufferPointer(rebasing: buffer[start...]))
            }
        }
        // The digits are those of an integer, so the last one stands at the last decimal place.
        func write(_ digits: UnsafeBufferPointer<UInt8>) -> JSString {
            JSString(asciiCapacity: digits.count + fraction + 3) { text in
                text.appendSign(of: value)
                let point = digits.count - fraction
                if point > 0 { text.append(digits[..<point]) } else { text.append(zeros: 1) }
                if fraction > 0 {
                    text.append(UInt8(ascii: "."))
                    text.append(zeros: -point)
                    text.append(digits[max(0, point)...])
                }
            }
        }
        if let integer = scaled(abs(value), power: fraction) { return withDecimalDigits(integer, write) }
        let digits = rounded(abs(value), significantDigits: nil, fraction: fraction).digits
        return (digits.isEmpty ? [48] : digits).withUnsafeBufferPointer(write)
    }

    /// `Number.prototype.toExponential` for a finite number. Without `fraction` it takes the digits needed
    /// to tell the number from its neighbors.
    static func exponential(_ value: Double, fraction: Int?) -> JSString {
        func write(_ digits: UnsafeBufferPointer<UInt8>, _ exponent: Int) -> JSString {
            JSString(asciiCapacity: digits.count + 8) { text in
                text.appendSign(of: value)
                text.append(scientific: digits, exponent: exponent)
            }
        }
        guard let fraction else { return withShortestDigits(abs(value), write) }
        return withRoundedDigits(abs(value), count: fraction + 1, write)
    }

    /// `Number.prototype.toPrecision` for a finite number.
    static func precision(_ value: Double, digits count: Int) -> JSString {
        withRoundedDigits(abs(value), count: count) { digits, exponent in
            JSString(asciiCapacity: count + 9) { text in
                text.appendSign(of: value)
                if exponent < -6 || exponent >= count {
                    text.append(scientific: digits, exponent: exponent)
                } else if exponent < 0 {
                    text.append(zeros: 1)
                    text.append(UInt8(ascii: "."))
                    text.append(zeros: -exponent - 1)
                    text.append(digits[...])
                } else {
                    text.append(digits[...exponent])
                    if exponent < count - 1 {
                        text.append(UInt8(ascii: "."))
                        text.append(digits[(exponent + 1)...])
                    }
                }
            }
        }
    }

    /// `Number::toString` for a radix from 2 to 36.
    static func string(from value: Double, radix: Int) -> String { text(from: value, radix: radix).text }

    static func text(from value: Double, radix: Int) -> JSString {
        if radix == 10 || !value.isFinite || value == 0 { return text(from: value) }
        if value > 0, value <= 0x1p53 {
            let integer = Int(value)
            if Double(integer) == value {
                if radix == 16 {
                    return .unpackPackedASCII(hexInteger(UInt64(bitPattern: Int64(integer))))
                }
                if let packed = PackedASCII.integer(integer, radix: UInt64(radix)) {
                    return .unpackPackedASCII(packed)
                }
            }
        }
        let magnitude = abs(value)
        let base = Double(radix)
        var whole = magnitude.rounded(.down)
        var fraction = magnitude - whole
        // Radix 2 takes the most digits: one per bit from the first of the value to the last.
        let exponent = Int(magnitude.exponent)
        return JSString(asciiCapacity: max(exponent, 0) + max(54 - exponent, 0) + 4) { text in
            text.appendSign(of: value)
            let start = text.count
            while whole > 0x1p53 {
                text.append(digitCharacter(Int(whole.truncatingRemainder(dividingBy: base))))
                whole = (whole / base).rounded(.down)
            }
            var rest = UInt64(whole)
            repeat {
                let (quotient, digit) = rest.quotientAndRemainder(dividingBy: UInt64(radix))
                text.append(digitCharacter(Int(digit)))
                rest = quotient
            } while rest > 0
            text.reverse(from: start)
            guard fraction > 0 else { return }
            text.append(UInt8(ascii: "."))
            // Emit digits until the remaining fraction is below the precision of the value.
            var precision = max(magnitude.ulp / 2, Double.leastNonzeroMagnitude)
            repeat {
                fraction *= base
                precision *= base
                let digit = Int(fraction)
                text.append(digitCharacter(min(digit, radix - 1)))
                fraction -= Double(digit)
            } while fraction >= precision && fraction > 0
        }
    }

    @inline(__always)
    private static func digitCharacter(_ digit: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: digit < 10 ? 48 + digit : 87 + digit)
    }

    // MARK: Digits

    @inline(__always)
    private static func smallDecimal(_ value: Int) -> PackedASCII {
        if value < 10 {
            return PackedASCII(word0: UInt64(48 &+ value), word1: 0, length: 1, state: 1)
        }
        if value < 100 {
            let tens = value / 10
            let ones = value &- tens &* 10
            return PackedASCII(
                word0: UInt64(48 &+ tens) | (UInt64(48 &+ ones) &<< 8),
                word1: 0,
                length: 2,
                state: 1
            )
        }
        if value < 1000 {
            let hundreds = value / 100
            let rem = value &- hundreds &* 100
            let tens = rem / 10
            let ones = rem &- tens &* 10
            return PackedASCII(
                word0: UInt64(48 &+ hundreds) | (UInt64(48 &+ tens) &<< 8) | (UInt64(48 &+ ones) &<< 16),
                word1: 0,
                length: 3,
                state: 1
            )
        }
        let thousands = value / 1000
        let rem1 = value &- thousands &* 1000
        let hundreds = rem1 / 100
        let rem2 = rem1 &- hundreds &* 100
        let tens = rem2 / 10
        let ones = rem2 &- tens &* 10
        return PackedASCII(
            word0: UInt64(48 &+ thousands) | (UInt64(48 &+ hundreds) &<< 8)
                | (UInt64(48 &+ tens) &<< 16) | (UInt64(48 &+ ones) &<< 24),
            word1: 0,
            length: 4,
            state: 1
        )
    }

    @inline(__always)
    private static func hexInteger(_ value: UInt64) -> PackedASCII {
        var rest = value
        var packed = PackedASCII(state: 1)
        repeat {
            let nibble = rest & 15
            packed.prepend(UInt8(truncatingIfNeeded: nibble < 10 ? 48 &+ nibble : 87 &+ nibble))
            rest &>>= 4
        } while rest > 0
        return packed
    }

    private static let powersOfTen:
        (
            UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
            UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64
        ) = (
            1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000,
            10_000_000_000, 100_000_000_000, 1_000_000_000_000, 10_000_000_000_000,
            100_000_000_000_000, 1_000_000_000_000_000, 10_000_000_000_000_000,
            100_000_000_000_000_000, 1_000_000_000_000_000_000, 10_000_000_000_000_000_000
        )

    private static let powersOfFive:
        (
            UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
            UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
            UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64
        ) = (
            1, 5, 25, 125, 625, 3_125, 15_625, 78_125, 390_625, 1_953_125,
            9_765_625, 48_828_125, 244_140_625, 1_220_703_125, 6_103_515_625, 30_517_578_125,
            152_587_890_625, 762_939_453_125, 3_814_697_265_625, 19_073_486_328_125,
            95_367_431_640_625, 476_837_158_203_125, 2_384_185_791_015_625, 11_920_928_955_078_125,
            59_604_644_775_390_625, 298_023_223_876_953_125, 1_490_116_119_384_765_625,
            7_450_580_596_923_828_125
        )

    @inline(__always)
    private static func powerOfTen(_ exponent: Int) -> UInt64 {
        withUnsafePointer(to: powersOfTen) {
            UnsafeRawPointer($0).assumingMemoryBound(to: UInt64.self)[exponent]
        }
    }

    @inline(__always)
    private static func powerOfFive(_ exponent: Int) -> UInt64 {
        withUnsafePointer(to: powersOfFive) {
            UnsafeRawPointer($0).assumingMemoryBound(to: UInt64.self)[exponent]
        }
    }

    /// `value`, which is zero or positive, times ten to the `power`, rounded to an integer with a tie up.
    /// Nil when the integer or a step on the way to it does not fit.
    private static func scaled(_ value: Double, power: Int) -> UInt64? {
        if power < 0 {
            guard power >= -19, value < 0x1p64 else { return nil }
            // Half of the divisor is an integer, so a fraction of the value never decides.
            let divisor = powerOfTen(-power)
            let (quotient, remainder) = UInt64(value).quotientAndRemainder(dividingBy: divisor)
            return remainder >= divisor / 2 ? quotient + 1 : quotient
        }
        // 5^27 is the largest power of five in 64 bits. The twos of ten go to the binary exponent.
        guard power <= 27 else { return nil }
        let fraction = value.significandBitPattern
        let biased = value.exponentBitPattern
        let significand = biased == 0 ? fraction : fraction | 1 << Double.significandBitCount
        let exponent = Int(max(biased, 1)) - 1075 + power
        let product = UInt128(significand) * UInt128(powerOfFive(power))
        if exponent >= 0 {
            guard product.leadingZeroBitCount - 64 >= exponent else { return nil }
            return UInt64(truncatingIfNeeded: product &<< UInt128(exponent))
        }
        // The product is below 2^116, which is less than half of 2^128.
        guard exponent > -128 else { return 0 }
        return UInt64(exactly: (product + (1 &<< UInt128(-exponent - 1))) &>> UInt128(-exponent))
    }

    fileprivate static func withDecimalDigits<Result>(
        _ integer: UInt64,
        _ body: (UnsafeBufferPointer<UInt8>) -> Result
    ) -> Result {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { buffer in
            var start = 20
            var rest = integer
            repeat {
                start -= 1
                buffer[start] = UInt8(truncatingIfNeeded: 48 + rest % 10)
                rest /= 10
            } while rest > 0
            return body(UnsafeBufferPointer(rebasing: buffer[start...]))
        }
    }

    /// Calls `body` with `value`, which is zero or positive, rounded to `count` digits, a tie up, and the
    /// power of ten of the first digit.
    private static func withRoundedDigits<Result>(
        _ value: Double,
        count: Int,
        _ body: (UnsafeBufferPointer<UInt8>, Int) -> Result
    ) -> Result {
        // 10^18 and the next power, which the first guess below can reach, fit in 64 bits.
        if value > 0, count <= 18 {
            // The binary exponent times log10(2), in fixed point. It is the decimal exponent or one less.
            var exponent = (Int(value.exponent) * 78913) >> 18
            let limit = powerOfTen(count)
            while let integer = scaled(value, power: count - 1 - exponent) {
                if integer < limit { return withDecimalDigits(integer) { body($0, exponent) } }
                // The guess was one less, or the number rounds up to the next power of ten.
                exponent += 1
            }
        }
        let (digits, exponent) = rounded(value, significantDigits: count, fraction: nil)
        return digits.withUnsafeBufferPointer { body($0, exponent) }
    }

    /// The digits of the shortest decimal that converts back to `value`, which is zero or positive.
    static func shortestDigits(_ value: Double) -> (digits: [UInt8], exponent: Int) {
        withShortestDigits(value) { (Array($0), $1) }
    }

    private static func withShortestDigits<Result>(
        _ value: Double,
        _ body: (UnsafeBufferPointer<UInt8>, Int) -> Result
    ) -> Result {
        // An odd number over two to the n is that number times five to the n over ten to the n. Up to 15
        // digits no two decimals convert to the same double, so when that is all of them, none is shorter.
        let biased = value.exponentBitPattern
        if biased > 1023 - 32 {
            let significand = value.significandBitPattern | 1 << Double.significandBitCount
            let zeros = significand.trailingZeroBitCount
            let places = 1075 - Int(biased) - zeros
            if 0...21 ~= places {
                let (integer, overflow) = (significand >> UInt64(zeros))
                    .multipliedReportingOverflow(by: powerOfFive(places))
                if !overflow, integer < 1_000_000_000_000_000 {
                    return withDecimalDigits(integer) { body($0, $0.count - 1 - places) }
                }
            }
        }
        // Swift prints the shortest digits that round-trip, which is what the specification asks for.
        var description = value.description
        return description.withUTF8 { text in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: text.count) { buffer in
                var digits = ASCIIWriter(buffer: buffer)
                var exponent = -1
                var index = 0
                var inFraction = false
                while index < text.count, text[index] != UInt8(ascii: "e") {
                    let byte = text[index]
                    index += 1
                    if byte == UInt8(ascii: ".") {
                        inFraction = true
                    } else if byte == 48, digits.count == 0 {
                        // Zeros before the first digit count only when they follow the point.
                        if inFraction { exponent -= 1 }
                    } else {
                        digits.append(byte)
                        if !inFraction { exponent += 1 }
                    }
                }
                if digits.count == 0 {
                    digits.append(zeros: 1)
                    exponent = 0
                }
                digits.trimZeros()
                if index < text.count {
                    let negative = text[index + 1] == UInt8(ascii: "-")
                    var power = 0
                    for byte in text[(index + 1)...] where byte >= 48 { power = power * 10 + Int(byte - 48) }
                    exponent += negative ? -power : power
                }
                return body(digits.written, exponent)
            }
        }
    }

    /// The first `count` digits of a finite number above zero and the power of ten of the first one.
    /// Trailing zeros are left out. The C library rounds the last digit when more would follow.
    private static func leadingDigits(_ value: Double, count: Int) -> (digits: [UInt8], exponent: Int) {
        var buffer = [CChar](repeating: 0, count: count + 16)
        let length = withVaList([Int32(count - 1), value]) { vsnprintf(&buffer, buffer.count, "%.*e", $0) }
        let text = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        let marker = text.lastIndex(of: UInt8(ascii: "e")) ?? text.count
        var digits = text[..<marker].filter { 48...57 ~= $0 }
        while digits.count > 1, digits.last == 48 { digits.removeLast() }
        return (digits, Int(String(decoding: text[(marker + 1)...], as: UTF8.self)) ?? 0)
    }

    /// Rounds a finite number that is zero or positive to `significantDigits` digits, or to `fraction`
    /// digits after the decimal point. A tie rounds up. The result has exactly the digits kept, which is
    /// none when the number rounds to zero at that position.
    static func rounded(_ value: Double, significantDigits: Int?, fraction: Int?) -> (
        digits: [UInt8], exponent: Int
    ) {
        guard value > 0 else {
            return (Array(repeating: 48, count: significantDigits ?? (1 + (fraction ?? 0))), 0)
        }
        // The decimal exponent is at most this.
        let bound = (Int(value.exponent) * 78913) >> 18 + 1
        let most = significantDigits ?? max(0, bound + 1 + (fraction ?? 0))
        var (digits, exponent) = leadingDigits(value, count: most + 3)
        var keep = significantDigits ?? (exponent + 1 + (fraction ?? 0))
        // The digits beyond those kept were rounded themselves. That cannot carry a number across the
        // middle between two results, but it can move one onto it. No double has more than 767 digits.
        if digits.count == keep + 1, digits.last == 53 {
            (digits, exponent) = leadingDigits(value, count: 767)
            keep = significantDigits ?? (exponent + 1 + (fraction ?? 0))
        }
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
                if significantDigits != nil { digits.removeLast() }
            }
        }
        return (digits, exponent)
    }
}

/// The direct bodies of the number built-ins, for a receiver and arguments that need no conversion which
/// can run a script. A call that would throw takes the general body.
extension JSDirect {
    /// The argument at `index` if it is a number, `fallback` if it is missing or undefined, and nil else.
    @inline(__always)
    static func number(
        _ arguments: UnsafeRawPointer,
        _ index: Int,
        of count: Int,
        fallback: Double
    ) -> Double? {
        guard index < count else { return fallback }
        let argument = arguments.assumingMemoryBound(to: JSValue.self) + index
        if argument.isNumber { return argument.number }
        if case .undefined = argument.pointee { return fallback }
        return nil
    }

    /// The receiver if it is a number.
    @inline(__always)
    static func numberReceiver(_ arguments: UnsafeRawPointer) -> Double? {
        let receiver = arguments.assumingMemoryBound(to: JSValue.self) - 1
        return receiver.isNumber ? receiver.number : nil
    }

    /// The first argument as text if it is a string or a number, whose text no script can change.
    @inline(__always)
    static func numericText(_ arguments: UnsafeRawPointer, of count: Int) -> JSString? {
        guard count > 0 else { return nil }
        let argument = arguments.assumingMemoryBound(to: JSValue.self)
        if argument.isNumber { return JSNumber.text(from: argument.number) }
        return string(argument)
    }

    /// `parseInt`.
    static let parseInt: JSDirectBody = { arguments, count, result, _ in
        guard count > 0, let radix = number(arguments, 1, of: count, fallback: 0) else { return false }
        let argument = arguments.assumingMemoryBound(to: JSValue.self)
        let radix32 = JSNumber.toInt32(radix)
        if let packed = argument.words.pointee.inlinePackedASCII {
            var words = (packed.word0.littleEndian, packed.word1.littleEndian)
            let parsed = withUnsafeBytes(of: &words) { raw in
                let bytes = UnsafeBufferPointer(
                    start: raw.baseAddress.unsafelyUnwrapped.assumingMemoryBound(to: UInt8.self),
                    count: Int(packed.length)
                )
                return JSNumber.parseIntBytes(bytes, radix: radix32)
            }
            return store(.number(parsed), in: result)
        }
        guard let text = numericText(arguments, of: count) else { return false }
        return store(.number(JSInterpreter.parseInt(text, radix: radix32)), in: result)
    }

    /// `parseFloat`.
    static let parseFloat: JSDirectBody = { arguments, count, result, _ in
        guard count > 0 else { return false }
        let argument = arguments.assumingMemoryBound(to: JSValue.self)
        if let packed = argument.words.pointee.inlinePackedASCII {
            var words = (packed.word0.littleEndian, packed.word1.littleEndian)
            let parsed = withUnsafeBytes(of: &words) { raw in
                let bytes = UnsafeBufferPointer(
                    start: raw.baseAddress.unsafelyUnwrapped.assumingMemoryBound(to: UInt8.self),
                    count: Int(packed.length)
                )
                return JSNumber.decimalPrefix(JSNumber.trim(bytes), requireWhole: false) ?? .nan
            }
            return store(.number(parsed), in: result)
        }
        guard let text = numericText(arguments, of: count) else { return false }
        return store(.number(JSInterpreter.parseFloat(text)), in: result)
    }

    /// `Number.prototype.toString`.
    static let numberToString: JSDirectBody = { arguments, count, result, _ in
        guard let value = numberReceiver(arguments),
            let requested = number(arguments, 0, of: count, fallback: 10)
        else { return false }
        let radix = JSNumber.toIntegerOrInfinity(requested)
        guard radix >= 2, radix <= 36 else { return false }
        return store(.string(JSNumber.text(from: value, radix: Int(radix))), in: result)
    }

    /// `Number.prototype.toFixed`.
    static let toFixed: JSDirectBody = { arguments, count, result, _ in
        guard let value = numberReceiver(arguments),
            let requested = number(arguments, 0, of: count, fallback: 0)
        else { return false }
        let digits = JSNumber.toIntegerOrInfinity(requested)
        guard digits >= 0, digits <= 100 else { return false }
        guard value.isFinite, abs(value) < 1e21 else {
            return store(.string(JSNumber.text(from: value)), in: result)
        }
        return store(.string(JSNumber.fixed(value, fraction: Int(digits))), in: result)
    }

    /// `Number.prototype.toPrecision`.
    static let toPrecision: JSDirectBody = { arguments, count, result, _ in
        guard let value = numberReceiver(arguments) else { return false }
        // A missing or undefined precision gives the text of `toString`, and NaN stands for it here.
        guard let requested = number(arguments, 0, of: count, fallback: .nan) else { return false }
        if requested.isNaN, count == 0 || !arguments.assumingMemoryBound(to: JSValue.self).isNumber {
            return store(.string(JSNumber.text(from: value)), in: result)
        }
        let precision = JSNumber.toIntegerOrInfinity(requested)
        guard value.isFinite else { return store(.string(JSNumber.text(from: value)), in: result) }
        guard precision >= 1, precision <= 100 else { return false }
        return store(.string(JSNumber.precision(value, digits: Int(precision))), in: result)
    }
}

/// Writes ASCII text into memory that the caller sized for it.
struct ASCIIWriter {
    let buffer: UnsafeMutableBufferPointer<UInt8>
    private(set) var count = 0

    init(buffer: UnsafeMutableBufferPointer<UInt8>) { self.buffer = buffer }

    var written: UnsafeBufferPointer<UInt8> { UnsafeBufferPointer(rebasing: buffer[..<count]) }

    @inline(__always)
    mutating func append(_ byte: UInt8) {
        buffer[count] = byte
        count += 1
    }

    @inline(__always)
    mutating func append(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) {
        for byte in bytes { append(byte) }
    }

    /// Counts bytes that were written straight into the buffer.
    @inline(__always)
    mutating func skip(_ bytes: Int) { count += bytes }

    @inline(__always)
    mutating func append(zeros: Int) {
        if zeros > 0 { for _ in 0..<zeros { append(48) } }
    }

    @inline(__always)
    mutating func appendSign(of value: Double) {
        if value < 0 { append(UInt8(ascii: "-")) }
    }

    mutating func append(decimal integer: UInt64) {
        JSNumber.withDecimalDigits(integer) { append($0[...]) }
    }

    /// One digit before the point, the rest after it, and an exponent with its sign.
    mutating func append(scientific digits: UnsafeBufferPointer<UInt8>, exponent: Int) {
        append(digits[0])
        if digits.count > 1 {
            append(UInt8(ascii: "."))
            append(digits[1...])
        }
        append(UInt8(ascii: "e"))
        append(exponent < 0 ? UInt8(ascii: "-") : UInt8(ascii: "+"))
        append(decimal: UInt64(exponent.magnitude))
    }

    mutating func reverse(from start: Int) {
        var low = start
        var high = count - 1
        while low < high {
            buffer.swapAt(low, high)
            low += 1
            high -= 1
        }
    }

    /// Drops zeros from the end, but not the first digit.
    mutating func trimZeros() {
        while count > 1, buffer[count - 1] == 48 { count -= 1 }
    }
}
