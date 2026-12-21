/// An ECMAScript integer. The magnitude is little endian with no high zero
/// words. The empty magnitude is always positive, including after negation.
public struct JSBigInt: Sendable, Hashable, Comparable, CustomStringConvertible {
    private var words: [UInt64]
    private let negative: Bool

    /// Each magnitude is an eager array of whole words indexed by an Int bit count.
    private static let maximumBits =
        min(
            JSInterpreter.maximumMaterializedBytes / MemoryLayout<UInt64>.stride,
            Int.max / UInt64.bitWidth
        ) * UInt64.bitWidth
    private static var tooLarge: JSError { .range("BigInt exceeds the supported size") }
    static let zero = JSBigInt([])
    static let one = JSBigInt([1])

    private init(_ magnitude: [UInt64], negative: Bool = false) {
        words = magnitude
        while words.last == 0 { words.removeLast() }
        self.negative = negative && !words.isEmpty
    }

    var wordCount: Int { words.count }
    private var bitCount: Int { words.count * 64 - (words.last?.leadingZeroBitCount ?? 0) }

    private func checked() throws -> Self {
        guard bitCount <= Self.maximumBits else { throw Self.tooLarge }
        return self
    }

    private func smallerMagnitude(than other: Self) -> Bool {
        if words.count != other.words.count { return words.count < other.words.count }
        return words.reversed().lexicographicallyPrecedes(other.words.reversed())
    }

    public static func < (a: Self, b: Self) -> Bool {
        if a.negative != b.negative { return a.negative }
        return a.negative ? b.smallerMagnitude(than: a) : a.smallerMagnitude(than: b)
    }

    /// NumberToBigInt. Split the significand from its binary scale so the
    /// entire integral range of binary64 is representable.
    init(_ number: Double) throws {
        guard number.isFinite, number.rounded(.towardZero) == number else {
            throw JSError.range("BigInt requires an integral number")
        }
        if number == 0 {
            self = .zero
            return
        }
        let shift = number.exponent - Double.significandBitCount
        let significand = number.significandBitPattern | (1 << Double.significandBitCount)
        let magnitude = significand >> max(0, -shift)
        self = try Self([magnitude], negative: number < 0).shiftLeft(max(0, shift))
    }

    /// Keep valid out-of-range text ordered relative to every representable
    /// integer. Comparisons need only that ordering. Construction needs a value.
    enum Parsed: Comparable {
        case belowRange
        case integer(JSBigInt)
        case aboveRange

        func materialized() throws -> JSBigInt {
            guard case .integer(let integer) = self else { throw JSBigInt.tooLarge }
            return integer
        }
    }

    /// StringToBigInt. Only decimal strings accept a leading sign.
    static func parse(_ text: String) -> Parsed? {
        var digits = JSNumber.trim(text)
        if digits.isEmpty { return .integer(.zero) }
        var radix = 10
        let negative = digits.first == "-"
        if negative || digits.first == "+" {
            digits.removeFirst()
        } else if digits.first == "0" {
            switch digits.dropFirst().first {
            case "x", "X": radix = 16
            case "b", "B": radix = 2
            case "o", "O": radix = 8
            default: break
            }
            if radix != 10 { digits.removeFirst(2) }
        }
        return parse(digits: digits, radix: radix, negative: negative)
    }

    /// Multiply by a word-sized power of the radix and add each successive
    /// chunk. The lexer has already removed separators from source literals.
    static func parse(digits: some Collection<Unicode.Scalar>, radix: Int, negative: Bool = false) -> Parsed?
    {
        guard !digits.isEmpty else { return nil }
        var magnitude: [UInt64] = []
        var scale: UInt64 = 1
        var chunk: UInt64 = 0
        func appendChunk() {
            var carry = UInt128(chunk)
            for i in magnitude.indices {
                carry += UInt128(magnitude[i]) * UInt128(scale)
                magnitude[i] = UInt64(truncatingIfNeeded: carry)
                carry >>= 64
            }
            if carry != 0 { magnitude.append(UInt64(carry)) }
            scale = 1
            chunk = 0
        }
        for scalar in digits {
            guard let digit = JSNumber.digitValue(scalar), digit < radix else { return nil }
            // Continue validating syntax after overflow, without growing storage.
            if magnitude.count > maximumBits / 64 { continue }
            if scale > UInt64.max / UInt64(radix) { appendChunk() }
            scale *= UInt64(radix)
            chunk = chunk * UInt64(radix) + UInt64(digit)
        }
        if magnitude.count <= maximumBits / 64 { appendChunk() }
        guard magnitude.count <= maximumBits / 64 else { return negative ? .belowRange : .aboveRange }
        return .integer(Self(magnitude, negative: negative))
    }

    /// A hexadecimal digit consumes at most four bits. The quadratic part
    /// of parsing stops when the first overflowing word is produced.
    static func parsingWork(bytes: Int) -> Int128 {
        let words = min(bytes / 16, maximumBits / 64)
        return Int128(bytes) + Int128(words) * Int128(words)
    }

    public var description: String { string(radix: 10) }

    /// Swift's decimal parser rounds once to the nearest binary64 value.
    var number: Double {
        if bitCount > 1024 { return negative ? -.infinity : .infinity }
        return Double(description)!
    }

    func string(radix: Int) -> String {
        guard !words.isEmpty else { return "0" }
        var scale = UInt64(radix)
        var width = 1
        while scale <= UInt64.max / UInt64(radix) {
            scale *= UInt64(radix)
            width += 1
        }
        var magnitude = words
        var chunks: [String] = []
        while !magnitude.isEmpty {
            let chunk = String(Self.divide(&magnitude, by: scale), radix: radix)
            chunks.append(chunk)
            if !magnitude.isEmpty { chunks.append(String(repeating: "0", count: width - chunk.utf8.count)) }
        }
        return (negative ? "-" : "") + chunks.reversed().joined()
    }

    private static func divide(_ magnitude: inout [UInt64], by divisor: UInt64) -> UInt64 {
        var remainder: UInt64 = 0
        for i in magnitude.indices.reversed() {
            (magnitude[i], remainder) = divisor.dividingFullWidth((high: remainder, low: magnitude[i]))
        }
        while magnitude.last == 0 { magnitude.removeLast() }
        return remainder
    }

    // MARK: Arithmetic

    static prefix func - (value: Self) -> Self { Self(value.words, negative: !value.negative) }

    func adding(_ other: Self) throws -> Self {
        if smallerMagnitude(than: other) { return try other.adding(self) }
        var result = words
        var carry: Int128 = 0
        for i in result.indices {
            carry += Int128(result[i])
            if i < other.words.count {
                let word = Int128(other.words[i])
                carry += other.negative == negative ? word : -word
            }
            result[i] = UInt64(truncatingIfNeeded: carry)
            carry >>= 64
        }
        if carry > 0 { result.append(UInt64(carry)) }
        return try Self(result, negative: negative).checked()
    }

    func multiplied(by other: Self) throws -> Self {
        if words.isEmpty || other.words.isEmpty { return .zero }
        guard bitCount - 1 <= Self.maximumBits - other.bitCount else { throw Self.tooLarge }
        var result = [UInt64](repeating: 0, count: words.count + other.words.count)
        for i in words.indices {
            var carry: UInt128 = 0
            for j in other.words.indices {
                carry += UInt128(words[i]) * UInt128(other.words[j]) + UInt128(result[i + j])
                result[i + j] = UInt64(truncatingIfNeeded: carry)
                carry >>= 64
            }
            result[i + other.words.count] = UInt64(carry)
        }
        return try Self(result, negative: negative != other.negative).checked()
    }

    func power(_ exponent: Self, charge: (Int128) throws -> Void) throws -> Self {
        guard !exponent.negative else { throw JSError.range("negative BigInt exponent") }
        guard let low = exponent.words.first else { return .one }
        if bitCount <= 1 { return negative && low & 1 == 0 ? .one : self }
        guard exponent.words.count == 1, low < Self.maximumBits else { throw Self.tooLarge }
        var result = Self.one
        var factor = self
        var count = low
        while count > 0 {
            if count & 1 != 0 {
                try charge(Int128(result.wordCount) * Int128(factor.wordCount))
                result = try result.multiplied(by: factor)
            }
            count >>= 1
            if count > 0 {
                try charge(Int128(factor.wordCount) * Int128(factor.wordCount))
                factor = try factor.multiplied(by: factor)
            }
        }
        return result
    }

    func divided(by divisor: Self) throws -> (quotient: Self, remainder: Self) {
        guard !divisor.words.isEmpty else { throw JSError.range("BigInt division by zero") }
        if smallerMagnitude(than: divisor) { return (.zero, self) }
        let sign = negative != divisor.negative
        if divisor.words.count == 1 {
            var quotient = words
            let remainder = Self.divide(&quotient, by: divisor.words[0])
            return (Self(quotient, negative: sign), Self([remainder], negative: negative))
        }

        // Binary long division of magnitudes. Truncate the quotient toward
        // zero and give the remainder the sign of the dividend.
        let shift = bitCount - divisor.bitCount
        var quotient = [UInt64](repeating: 0, count: shift / 64 + 1)
        var remainder = Self(words)
        var trial = try Self(divisor.words).shiftLeft(shift)
        for i in (0...shift).reversed() {
            if remainder >= trial {
                remainder = try remainder.adding(-trial)
                quotient[i / 64] |= 1 << (i % 64)
            }
            trial = trial.shiftRight(1)
        }
        return (Self(quotient, negative: sign), Self(remainder.words, negative: negative))
    }

    // MARK: Bits

    func shifted(by count: Self) throws -> Self {
        if words.isEmpty || count.words.isEmpty { return self }
        guard count.words.count == 1, count.words[0] < Self.maximumBits else {
            if count.negative { return negative ? -.one : .zero }
            throw Self.tooLarge
        }
        let amount = Int(count.words[0])
        return count.negative ? shiftRight(amount) : try shiftLeft(amount)
    }

    private func shiftLeft(_ count: Int) throws -> Self {
        guard bitCount <= Self.maximumBits - count else { throw Self.tooLarge }
        var result = [UInt64](repeating: 0, count: count / 64)
        let bits = count % 64
        var carry: UInt64 = 0
        for word in words {
            result.append((word << bits) | carry)
            carry = word >> (64 - bits)
        }
        if carry != 0 { result.append(carry) }
        return Self(result, negative: negative)
    }

    /// Negation of a fixed-width two's complement representation is its own inverse.
    private static func negate(_ words: inout [UInt64]) {
        var carry: UInt64 = 1
        for i in words.indices {
            words[i] = ~words[i] &+ carry
            if words[i] != 0 { carry = 0 }
        }
    }

    private func twosComplement(_ count: Int) -> [UInt64] {
        var result = Array(words.prefix(count))
        result += repeatElement(0, count: count - result.count)
        if negative { Self.negate(&result) }
        return result
    }

    private init(twosComplement words: [UInt64]) {
        var magnitude = words
        let negative = (words.last ?? 0) >> 63 != 0
        if negative { Self.negate(&magnitude) }
        self.init(magnitude, negative: negative)
    }

    package init(bitPattern: UInt64, signed: Bool) {
        if signed {
            self.init(twosComplement: [bitPattern])
        } else {
            self.init([bitPattern])
        }
    }

    /// Both signed and unsigned 64-bit stores retain the same low word.
    package var lowWord: UInt64 {
        let magnitude = words.first ?? 0
        return negative ? 0 &- magnitude : magnitude
    }

    private func shiftRight(_ count: Int) -> Self {
        let bits = count % 64
        var result = Array(twosComplement(words.count + 1).dropFirst(count / 64))
        if result.isEmpty { return negative ? -.one : .zero }
        var next: UInt64 = negative ? .max : 0
        for i in result.indices.reversed() {
            let word = result[i]
            result[i] = (word >> bits) | (next << (64 - bits))
            next = word
        }
        return Self(twosComplement: result)
    }

    func bitwise(_ other: Self, _ operation: (UInt64, UInt64) -> UInt64) throws -> Self {
        let count = max(words.count, other.words.count) + 1
        let result = zip(twosComplement(count), other.twosComplement(count)).map(operation)
        return try Self(twosComplement: result).checked()
    }

    func truncated(to bits: Int, signed: Bool) throws -> Self {
        if bits == 0 { return .zero }
        if bits > bitCount && (signed || !negative) { return self }
        guard bits <= Self.maximumBits else { throw Self.tooLarge }
        let count = (bits + 63) / 64
        var result = twosComplement(count)
        let unused = 64 * count - bits
        let high = result[count - 1] << unused
        if signed {
            result[count - 1] = UInt64(bitPattern: Int64(bitPattern: high) >> unused)
            return Self(twosComplement: result)
        }
        result[count - 1] = high >> unused
        return Self(result)
    }
}
