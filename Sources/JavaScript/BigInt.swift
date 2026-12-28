#if canImport(ObjectiveC)
    import ObjectiveC
#endif

/// An ECMAScript integer.
///
/// Those that fit into 112 signed bits are stored in the value itself (15 bytes, stride 16, keeping
/// `JSValue` at 15 bytes / stride 16). Others have their magnitude in an object. Every integer has
/// only one of the two forms.
public struct JSBigInt: Sendable, Hashable, Comparable, CustomStringConvertible {
    // The words of a storage that a value can reach never change.
    private enum Value: @unchecked Sendable {
        /// A signed 112-bit two's-complement integer (`-2^111 ... 2^111 - 1`).
        case small(low: UInt64, mid: UInt32, high: Int16)
        case large(JSBigIntStorage)
    }

    private let value: Value

    /// The text and the magnitude of an integer are written at once, with lengths that fit an `Int`.
    fileprivate static let maximumBits =
        min(
            JSInterpreter.maximumMaterializedBytes / MemoryLayout<UInt64>.stride,
            Int.max / UInt64.bitWidth
        ) * UInt64.bitWidth
    private static var tooLarge: JSError { .range("BigInt exceeds the supported size") }
    private static var smallMin: Int128 { -(Int128(1) << 111) }
    static let zero = JSBigInt(small: 0)
    static let one = JSBigInt(small: 1)

    /// Whether `number` fits in the inline signed 112-bit representation (`-2^111 ... 2^111 - 1`).
    @inline(__always)
    private static func fitsSmall(_ number: Int128) -> Bool {
        (number << 16) >> 16 == number
    }

    @inline(__always)
    private init(small number: Int128) {
        assert(Self.fitsSmall(number))
        value = .small(
            low: UInt64(truncatingIfNeeded: number),
            mid: UInt32(truncatingIfNeeded: number >> 64),
            high: Int16(truncatingIfNeeded: number >> 96)
        )
    }

    @inline(__always)
    private static func fromInt128(_ number: Int128) -> Self {
        if fitsSmall(number) { return Self(small: number) }
        let magnitude = number.magnitude
        let low = UInt64(truncatingIfNeeded: magnitude)
        let high = UInt64(truncatingIfNeeded: magnitude >> 64)
        let count = high != 0 ? 2 : 1
        return Self(
            JSBigIntStorage(inline: (low, high, 0, 0), count: count, isNegative: number < 0)
        )
    }

    /// The integer, if it is stored in the value.
    @inline(__always)
    private var small: Int128? {
        guard case .small(let low, let mid, let high) = value else { return nil }
        return Int128(high) << 96 | Int128(mid) << 64 | Int128(low)
    }

    /// Calls `body` with the magnitude, whose words stay in place for the call.
    @inline(__always)
    private func withMagnitude<Result>(_ body: (JSMagnitude) throws -> Result) rethrows -> Result {
        switch value {
        case .small(let low, let mid, let high):
            let magnitude = (Int128(high) << 96 | Int128(mid) << 64 | Int128(low)).magnitude
            let words = (UInt64(truncatingIfNeeded: magnitude), UInt64(truncatingIfNeeded: magnitude >> 64))
            return try withUnsafeBytes(of: words) { bytes in
                let count = words.1 != 0 ? 2 : words.0 != 0 ? 1 : 0
                let words = bytes.baseAddress.unsafelyUnwrapped.assumingMemoryBound(to: UInt64.self)
                return try body(JSMagnitude(words: words, count: count, isNegative: high < 0))
            }
        case .large(let storage):
            if storage.isInline {
                let inline = storage.inline
                return try withUnsafeBytes(of: inline) { bytes in
                    let words = bytes.baseAddress.unsafelyUnwrapped.assumingMemoryBound(to: UInt64.self)
                    return try body(
                        JSMagnitude(words: words, count: storage.count, isNegative: storage.isNegative)
                    )
                }
            }
            return try withExtendedLifetime(storage) { try body(storage.overflowMagnitude) }
        }
    }

    /// The integer whose magnitude `body` writes into `count` words, all of which it initializes. It returns
    /// whether the integer is negative.
    @inline(__always)
    private static func make(count: Int, _ body: (UnsafeMutablePointer<UInt64>) throws -> Bool) throws -> Self
    {
        if count <= 4 {
            var inline: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
            return try withUnsafeMutablePointer(to: &inline) { pointer in
                let words = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: UInt64.self)
                let isNegative = try body(words)
                var used = count
                while used > 0, words[used - 1] == 0 { used -= 1 }
                if used <= 2, let small = small(words, used, isNegative) { return small }
                for index in used..<4 { words[index] = 0 }
                return Self(
                    JSBigIntStorage(
                        inline: (words[0], words[1], words[2], words[3]),
                        count: used,
                        isNegative: isNegative
                    )
                )
            }
        }
        guard count <= maximumBits / 64 + 1 else { throw tooLarge }
        let buffer = UnsafeMutablePointer<UInt64>.allocate(capacity: count)
        let isNegative: Bool
        do {
            isNegative = try body(buffer)
        } catch {
            buffer.deallocate()
            throw error
        }
        var used = count
        while used > 0, buffer[used - 1] == 0 { used -= 1 }
        if used <= 4 {
            defer { buffer.deallocate() }
            if used <= 2, let small = small(buffer, used, isNegative) { return small }
            let w0 = used > 0 ? buffer[0] : 0
            let w1 = used > 1 ? buffer[1] : 0
            let w2 = used > 2 ? buffer[2] : 0
            let w3 = used > 3 ? buffer[3] : 0
            return Self(JSBigIntStorage(inline: (w0, w1, w2, w3), count: used, isNegative: isNegative))
        }
        let bitCount = used * 64 - buffer[used - 1].leadingZeroBitCount
        guard bitCount <= maximumBits else {
            buffer.deallocate()
            throw tooLarge
        }
        return Self(JSBigIntOverflowStorage(overflow: buffer, count: used, isNegative: isNegative))
    }

    private init(_ storage: JSBigIntStorage) { value = .large(storage) }

    @inline(__always)
    private static func small(_ words: UnsafePointer<UInt64>, _ count: Int, _ isNegative: Bool) -> Self? {
        guard count <= 2 else { return nil }
        let low = count > 0 ? words[0] : 0
        let high = count > 1 ? words[1] : 0
        if high >> 47 == 0 {
            let number = UInt128(high) << 64 | UInt128(low)
            return Self(small: isNegative ? -Int128(number) : Int128(number))
        }
        return isNegative && high == (1 << 47) && low == 0 ? Self(small: smallMin) : nil
    }

    var isLarge: Bool {
        @inline(__always) get {
            if case .large = value { return true }
            return false
        }
    }

    /// The number of words of the magnitude.
    var wordCount: Int {
        @inline(__always) get {
            switch value {
            case .large(let storage): return storage.count
            case .small(let low, let mid, let high):
                let magnitude = (Int128(high) << 96 | Int128(mid) << 64 | Int128(low)).magnitude
                return magnitude >> 64 != 0 ? 2 : magnitude != 0 ? 1 : 0
            }
        }
    }

    // MARK: Comparison

    public static func == (a: Self, b: Self) -> Bool {
        switch (a.value, b.value) {
        case (.small(let low, let mid, let high), .small(let otherLow, let otherMid, let otherHigh)):
            return low == otherLow && mid == otherMid && high == otherHigh
        case (.large(let a), .large(let b)):
            guard a.countAndSign == b.countAndSign else { return false }
            if a.isInline {
                return a.inline.0 == b.inline.0 && a.inline.1 == b.inline.1
                    && a.inline.2 == b.inline.2 && a.inline.3 == b.inline.3
            }
            return a.overflowMagnitude.compare(b.overflowMagnitude) == 0
        default: return false
        }
    }

    public static func < (a: Self, b: Self) -> Bool {
        if let a = a.small, let b = b.small { return a < b }
        if case .large(let aStorage) = a.value, case .large(let bStorage) = b.value,
            aStorage.isInline, bStorage.isInline
        {
            if aStorage.isNegative != bStorage.isNegative { return aStorage.isNegative }
            let cmp: Int
            if aStorage.count != bStorage.count {
                cmp = aStorage.count < bStorage.count ? -1 : 1
            } else if aStorage.inline.3 != bStorage.inline.3 {
                cmp = aStorage.inline.3 < bStorage.inline.3 ? -1 : 1
            } else if aStorage.inline.2 != bStorage.inline.2 {
                cmp = aStorage.inline.2 < bStorage.inline.2 ? -1 : 1
            } else if aStorage.inline.1 != bStorage.inline.1 {
                cmp = aStorage.inline.1 < bStorage.inline.1 ? -1 : 1
            } else if aStorage.inline.0 != bStorage.inline.0 {
                cmp = aStorage.inline.0 < bStorage.inline.0 ? -1 : 1
            } else {
                cmp = 0
            }
            return aStorage.isNegative ? cmp > 0 : cmp < 0
        }
        return a.withMagnitude { a in
            b.withMagnitude { b in
                if a.isNegative != b.isNegative { return a.isNegative }
                return a.isNegative ? b.compare(a) < 0 : a.compare(b) < 0
            }
        }
    }

    public func hash(into hasher: inout Hasher) {
        withMagnitude { magnitude in
            hasher.combine(magnitude.isNegative)
            for index in 0..<magnitude.count { hasher.combine(magnitude[index]) }
        }
    }

    // MARK: Numbers

    /// `NumberToBigInt`. The significand and its binary scale represent every integral number.
    init(_ number: Double) throws {
        guard number.isFinite, number.rounded(.towardZero) == number else {
            throw JSError.range("BigInt requires an integral number")
        }
        if let integer = Int64(exactly: number) {
            self.init(small: Int128(integer))
            return
        }
        let shift = Int(number.exponent) - Double.significandBitCount
        let significand = number.significandBitPattern | (1 << Double.significandBitCount)
        self = try Self(small: Int128(number < 0 ? -Int64(significand) : Int64(significand)))
            .shiftedLeft(by: shift)
    }

    /// The nearest number.
    var number: Double {
        if let small, let integer = Int64(exactly: small) { return Double(integer) }
        return withMagnitude { magnitude in
            let bits = magnitude.bitCount
            guard bits <= 1024 else { return magnitude.isNegative ? -.infinity : .infinity }
            // The highest 64 bits, of which the lowest also stands for all bits below it. A number has fewer
            // bits, so this is rounded like the whole magnitude.
            let shift = bits - 64
            var top: UInt64
            if shift <= 0 {
                top = magnitude[0]
            } else {
                let (word, bit) = (shift / 64, UInt64(shift % 64))
                top = magnitude[word] >> bit
                if bit > 0 { top |= magnitude[word + 1] << (64 - bit) }
                if (0..<word).contains(where: { magnitude[$0] != 0 })
                    || magnitude[word] & ((1 << bit) - 1) != 0
                {
                    top |= 1
                }
            }
            let number = Double(sign: .plus, exponent: max(shift, 0), significand: Double(top))
            return magnitude.isNegative ? -number : number
        }
    }

    package init(bitPattern: UInt64, signed: Bool) {
        let sign = signed ? Int64(bitPattern: bitPattern) >> 63 : 0
        value = .small(
            low: bitPattern,
            mid: UInt32(truncatingIfNeeded: sign),
            high: Int16(truncatingIfNeeded: sign)
        )
    }

    /// Both signed and unsigned 64-bit stores retain the same low word.
    package var lowWord: UInt64 {
        switch value {
        case .small(let low, _, _): return low
        case .large(let storage):
            let first = storage.isInline ? storage.inline.0 : storage.overflowWords[0]
            return storage.isNegative ? 0 &- first : first
        }
    }

    // MARK: Text

    /// Keeps valid text that is out of range ordered relative to every integer. Comparisons need only that
    /// order. Construction needs a value.
    enum Parsed: Comparable {
        case belowRange
        case integer(JSBigInt)
        case aboveRange

        func materialized() throws -> JSBigInt {
            guard case .integer(let integer) = self else { throw JSBigInt.tooLarge }
            return integer
        }
    }

    /// `StringToBigInt`. Only decimal strings accept a leading sign.
    static func parse(_ text: UnsafeBufferPointer<UInt8>) -> Parsed? {
        let text = JSNumber.trim(text)
        guard let first = text.first else { return .integer(.zero) }
        var start = 0
        var radix = 10
        if first == 0x2D || first == 0x2B {
            start = 1
        } else if first == 0x30, text.count > 1 {
            switch text[1] | 0x20 {
            case 0x78: radix = 16
            case 0x62: radix = 2
            case 0x6F: radix = 8
            default: break
            }
            if radix != 10 { start = 2 }
        }
        return parse(digits: UnsafeBufferPointer(rebasing: text[start...]), radix, isNegative: first == 0x2D)
    }

    static func parse(digits: some Collection<Unicode.Scalar>, radix: Int, negative: Bool = false) -> Parsed?
    {
        let digits = digits.map { UInt8(exactly: $0.value) ?? 0 }
        return digits.withUnsafeBufferPointer { parse(digits: $0, radix, isNegative: negative) }
    }

    private static func parse(digits: UnsafeBufferPointer<UInt8>, _ radix: Int, isNegative: Bool) -> Parsed? {
        guard !digits.isEmpty else { return nil }
        let radix = UInt64(radix)
        let maximumWords = maximumBits / 64
        // The digits are collected in a word, which is then added to the magnitude.
        var magnitude: [UInt64] = []
        var scale: UInt64 = 1
        var chunk: UInt64 = 0
        func appendChunk() {
            var carry = chunk
            for index in magnitude.indices {
                let product = magnitude[index].multipliedFullWidth(by: scale)
                let (low, overflow) = product.low.addingReportingOverflow(carry)
                magnitude[index] = low
                carry = product.high &+ (overflow ? 1 : 0)
            }
            if carry != 0 { magnitude.append(carry) }
            scale = 1
            chunk = 0
        }
        for byte in digits {
            guard let digit = JSNumber.digitValue(Unicode.Scalar(byte)), digit < Int(radix) else {
                return nil
            }
            // The rest of a text that is out of range must be valid too.
            if magnitude.count > maximumWords { continue }
            let (product, overflow) = scale.multipliedReportingOverflow(by: radix)
            if overflow { appendChunk() }
            scale = overflow ? radix : product
            chunk = chunk * radix + UInt64(digit)
        }
        if magnitude.isEmpty { return .integer(Self(small: isNegative ? -Int128(chunk) : Int128(chunk))) }
        if magnitude.count <= maximumWords { appendChunk() }
        let integer =
            magnitude.count > maximumWords
            ? nil
            : try? make(count: magnitude.count) { words in
                for index in magnitude.indices { words[index] = magnitude[index] }
                return isNegative
            }
        return integer.map(Parsed.integer) ?? (isNegative ? .belowRange : .aboveRange)
    }

    /// A hexadecimal digit consumes at most four bits. The quadratic part
    /// of parsing stops when the first overflowing word is produced.
    static func parsingWork(bytes: Int) -> Int128 {
        let words = min(bytes / 16, maximumBits / 64)
        return Int128(bytes) + Int128(words) * Int128(words)
    }

    public var description: String { string(radix: 10) }

    func string(radix: Int) -> String { withText(radix: radix) { String(decoding: $0, as: UTF8.self) } }

    func text(radix: Int = 10) -> JSString { withText(radix: radix) { JSString(ascii: $0) } }

    private func withText<Result>(radix: Int, _ body: (UnsafeBufferPointer<UInt8>) -> Result) -> Result {
        withMagnitude { magnitude in
            // Every digit takes at least this many bits.
            let bitsPerDigit = radix.bitWidth - 1 - radix.leadingZeroBitCount
            let capacity = magnitude.bitCount / bitsPerDigit + 2
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { buffer in
                let bytes = buffer.baseAddress.unsafelyUnwrapped
                var start = capacity
                if magnitude.count == 0 {
                    start -= 1
                    bytes[start] = 0x30
                } else if radix & (radix - 1) == 0 {
                    magnitude.write(digitsOf: bitsPerDigit, into: bytes, endingAt: &start)
                } else {
                    magnitude.write(radix: UInt64(radix), into: bytes, endingAt: &start)
                }
                if magnitude.isNegative {
                    start -= 1
                    bytes[start] = 0x2D
                }
                return body(UnsafeBufferPointer(start: bytes + start, count: capacity - start))
            }
        }
    }

    // MARK: Arithmetic

    static prefix func - (value: Self) -> Self {
        if let small = value.small, small != smallMin { return Self(small: -small) }
        return value.withMagnitude { magnitude in
            // The magnitude has the size of one that exists.
            try! make(count: magnitude.count) { words in
                words.update(from: magnitude.words, count: magnitude.count)
                return !magnitude.isNegative
            }
        }
    }

    @inline(__always)
    func adding(_ other: Self) throws -> Self {
        if let a = small, let b = other.small { return Self.fromInt128(a &+ b) }
        return try sum(other, negated: false)
    }

    @inline(__always)
    func subtracting(_ other: Self) throws -> Self {
        if let a = small, let b = other.small { return Self.fromInt128(a &- b) }
        return try sum(other, negated: true)
    }

    /// Allocates a storage known to be large (`used > 2` words, or caller ensures `fitsSmall` is false)
    /// and initializes all `count` words via `body`.
    @inline(__always)
    private static func makeLarge(count: Int, _ body: (UnsafeMutablePointer<UInt64>) throws -> Bool) throws
        -> Self
    {
        try make(count: count, body)
    }

    @inline(__always)
    private static func smallWord(_ value: Self) -> (word: UInt64, isNegative: Bool)? {
        guard case .small(let low, let mid, let high) = value.value else { return nil }
        let sign = Int64(bitPattern: low) >> 63
        if mid == UInt32(truncatingIfNeeded: sign), high == Int16(truncatingIfNeeded: sign) {
            let signed = Int64(bitPattern: low)
            return (signed.magnitude, signed < 0)
        }
        return nil
    }

    /// Same-sign addition of two non-zero 4-word-or-smaller magnitudes where at least one is `.large`.
    /// Because `|a + b| = |a| + |b| >= max(|a|, |b|)`, the result never fits in signed 112-bit `.small`.
    @inline(__always)
    private static func addInlineSameSign(
        _ a: (UInt64, UInt64, UInt64, UInt64),
        _ b: (UInt64, UInt64, UInt64, UInt64),
        isNegative: Bool
    ) -> Self {
        let (r0, c0) = a.0.addingReportingOverflow(b.0)
        let (s1, c1a) = a.1.addingReportingOverflow(b.1)
        let (r1, c1b) = s1.addingReportingOverflow(c0 ? 1 : 0)
        let (s2, c2a) = a.2.addingReportingOverflow(b.2)
        let (r2, c2b) = s2.addingReportingOverflow(c1a || c1b ? 1 : 0)
        let (s3, c3a) = a.3.addingReportingOverflow(b.3)
        let (r3, c3b) = s3.addingReportingOverflow(c2a || c2b ? 1 : 0)
        if !(c3a || c3b) {
            let used = r3 != 0 ? 4 : r2 != 0 ? 3 : r1 != 0 ? 2 : 1
            return Self(
                JSBigIntStorage(inline: (r0, r1, r2, r3), count: used, isNegative: isNegative)
            )
        }
        let buffer = UnsafeMutablePointer<UInt64>.allocate(capacity: 5)
        buffer[0] = r0
        buffer[1] = r1
        buffer[2] = r2
        buffer[3] = r3
        buffer[4] = 1
        return Self(JSBigIntOverflowStorage(overflow: buffer, count: 5, isNegative: isNegative))
    }

    /// Single-limb multiplication of an inline 4-word-or-smaller `.large` magnitude by `word >= 2`.
    @inline(__always)
    private static func multiplyInline(
        _ a: (UInt64, UInt64, UInt64, UInt64),
        by word: UInt64,
        isNegative: Bool
    ) -> Self {
        let p0 = a.0.multipliedFullWidth(by: word)
        let r0 = p0.low
        let p1 = a.1.multipliedFullWidth(by: word)
        let (r1, o1) = p1.low.addingReportingOverflow(p0.high)
        let c1 = p1.high &+ (o1 ? 1 : 0)
        let p2 = a.2.multipliedFullWidth(by: word)
        let (r2, o2) = p2.low.addingReportingOverflow(c1)
        let c2 = p2.high &+ (o2 ? 1 : 0)
        let p3 = a.3.multipliedFullWidth(by: word)
        let (r3, o3) = p3.low.addingReportingOverflow(c2)
        let c3 = p3.high &+ (o3 ? 1 : 0)
        if c3 == 0 {
            let used = r3 != 0 ? 4 : r2 != 0 ? 3 : r1 != 0 ? 2 : 1
            return Self(
                JSBigIntStorage(inline: (r0, r1, r2, r3), count: used, isNegative: isNegative)
            )
        }
        let buffer = UnsafeMutablePointer<UInt64>.allocate(capacity: 5)
        buffer[0] = r0
        buffer[1] = r1
        buffer[2] = r2
        buffer[3] = r3
        buffer[4] = c3
        return Self(JSBigIntOverflowStorage(overflow: buffer, count: 5, isNegative: isNegative))
    }

    private func sum(_ other: Self, negated: Bool) throws -> Self {
        if case .large(let aStorage) = value, case .large(let bStorage) = other.value {
            if aStorage.isInline, bStorage.isInline {
                let sign = bStorage.isNegative != negated
                if aStorage.isNegative == sign {
                    return Self.addInlineSameSign(aStorage.inline, bStorage.inline, isNegative: sign)
                }
            }
            return try withMagnitude { a in
                try other.withMagnitude { b in
                    try Self.sum(a, b, negated: negated)
                }
            }
        }
        if case .large(let aStorage) = value, let b = Self.smallWord(other) {
            if b.word == 0 { return self }
            let sign = b.isNegative != negated
            if aStorage.isInline, aStorage.isNegative == sign {
                return Self.addInlineSameSign(aStorage.inline, (b.word, 0, 0, 0), isNegative: sign)
            }
            return try withMagnitude { a in
                try Self.sum(a, word: b.word, sign: sign)
            }
        }
        if case .large(let bStorage) = other.value, let a = Self.smallWord(self) {
            if a.word == 0 { return negated ? -other : other }
            let bSign = bStorage.isNegative != negated
            if bStorage.isInline, bSign == a.isNegative {
                return Self.addInlineSameSign(bStorage.inline, (a.word, 0, 0, 0), isNegative: a.isNegative)
            }
            return try other.withMagnitude { b in
                try Self.sum(b, word: a.word, sign: a.isNegative, resultSignIfFlipped: bSign)
            }
        }
        return try withMagnitude { a in
            try other.withMagnitude { b in
                try Self.sum(a, b, negated: negated)
            }
        }
    }

    @inline(__always)
    private static func sum(_ a: JSMagnitude, _ b: JSMagnitude, negated: Bool) throws -> Self {
        let sign = b.isNegative != negated
        if a.isNegative == sign {
            let (long, short) = a.count >= b.count ? (a, b) : (b, a)
            let canOverflow: Bool
            if short.count == long.count {
                let (topSum, overflow) = long.words[long.count - 1].addingReportingOverflow(
                    short.words[short.count - 1]
                )
                canOverflow = overflow || topSum == .max
            } else {
                canOverflow = long.words[long.count - 1] == .max
            }
            let capacity = canOverflow ? long.count + 1 : long.count
            if long.count > 2 {
                return try Self.makeLarge(count: capacity) { words in
                    long.add(short, into: words, capacity: capacity)
                    return sign
                }
            }
            return try Self.make(count: capacity) { words in
                long.add(short, into: words, capacity: capacity)
                return sign
            }
        }
        let isLarger = a.compare(b) >= 0
        let (long, short) = isLarger ? (a, b) : (b, a)
        return try Self.make(count: long.count) { words in
            long.subtract(short, into: words)
            return isLarger ? a.isNegative : sign
        }
    }

    /// Adds or subtracts a single `UInt64` word with `sign` to/from a large magnitude `a`.
    @inline(__always)
    private static func sum(
        _ a: JSMagnitude,
        word: UInt64,
        sign: Bool,
        resultSignIfFlipped: Bool? = nil
    ) throws -> Self {
        let aSign = resultSignIfFlipped ?? a.isNegative
        if aSign == sign {
            let canOverflow = a.words[a.count - 1] == .max
            let capacity = canOverflow ? a.count + 1 : a.count
            return try Self.makeLarge(count: capacity) { words in
                let (first, carry0) = a.words[0].addingReportingOverflow(word)
                words[0] = first
                var carry: UInt64 = carry0 ? 1 : 0
                var index = 1
                while carry != 0, index < a.count {
                    let (sum, overflow) = a.words[index].addingReportingOverflow(1)
                    words[index] = sum
                    carry = overflow ? 1 : 0
                    index += 1
                }
                if index < a.count {
                    (words + index).update(from: a.words + index, count: a.count - index)
                }
                if canOverflow { words[a.count] = carry }
                return sign
            }
        }
        return try Self.make(count: a.count) { words in
            let (first, borrow0) = a.words[0].subtractingReportingOverflow(word)
            words[0] = first
            var borrow: UInt64 = borrow0 ? 1 : 0
            var index = 1
            while borrow != 0, index < a.count {
                let (diff, underflow) = a.words[index].subtractingReportingOverflow(1)
                words[index] = diff
                borrow = underflow ? 1 : 0
                index += 1
            }
            if index < a.count {
                (words + index).update(from: a.words + index, count: a.count - index)
            }
            return aSign
        }
    }

    func multiplied(by other: Self) throws -> Self {
        if case .small(let a, let mid, let high) = value,
            case .small(let b, let otherMid, let otherHigh) = other.value
        {
            let aSign = Int64(bitPattern: a) >> 63
            let bSign = Int64(bitPattern: b) >> 63
            if mid == UInt32(truncatingIfNeeded: aSign), high == Int16(truncatingIfNeeded: aSign),
                otherMid == UInt32(truncatingIfNeeded: bSign), otherHigh == Int16(truncatingIfNeeded: bSign)
            {
                let product = Int64(bitPattern: a).multipliedFullWidth(by: Int64(bitPattern: b))
                return Self.fromInt128(Int128(product.high) << 64 | Int128(product.low))
            }
        }
        if case .large(let aStorage) = value, let b = Self.smallWord(other) {
            if b.word == 0 { return .zero }
            if b.word == 1 { return b.isNegative ? -self : self }
            if aStorage.isInline {
                return Self.multiplyInline(
                    aStorage.inline,
                    by: b.word,
                    isNegative: aStorage.isNegative != b.isNegative
                )
            }
            return try withExtendedLifetime(aStorage) {
                try Self.multiplied(aStorage.overflowMagnitude, by: b.word, isNegative: b.isNegative)
            }
        }
        if case .large(let bStorage) = other.value, let a = Self.smallWord(self) {
            if a.word == 0 { return .zero }
            if a.word == 1 { return a.isNegative ? -other : other }
            if bStorage.isInline {
                return Self.multiplyInline(
                    bStorage.inline,
                    by: a.word,
                    isNegative: bStorage.isNegative != a.isNegative
                )
            }
            return try withExtendedLifetime(bStorage) {
                try Self.multiplied(bStorage.overflowMagnitude, by: a.word, isNegative: a.isNegative)
            }
        }
        return try withMagnitude { a in
            try other.withMagnitude { b in
                if a.count == 0 || b.count == 0 { return .zero }
                if b.count == 1 {
                    return try Self.multiplied(a, by: b[0], isNegative: b.isNegative)
                }
                if a.count == 1 {
                    return try Self.multiplied(b, by: a[0], isNegative: a.isNegative)
                }
                guard a.bitCount - 1 <= Self.maximumBits - b.bitCount else { throw Self.tooLarge }
                return try Self.makeLarge(count: a.count + b.count) { words in
                    a.multiply(b, into: words)
                    return a.isNegative != b.isNegative
                }
            }
        }
    }

    @inline(__always)
    private static func multiplied(_ a: JSMagnitude, by word: UInt64, isNegative: Bool) throws -> Self {
        let wordBits = UInt64.bitWidth - word.leadingZeroBitCount
        guard a.bitCount - 1 <= Self.maximumBits - wordBits else { throw Self.tooLarge }
        let topProduct = a.words[a.count - 1].multipliedFullWidth(by: word)
        let canCarryOut: Bool
        if topProduct.high != 0 {
            canCarryOut = true
        } else if a.count > 1 {
            let (_, overflow) = topProduct.low.addingReportingOverflow(word &- 1)
            canCarryOut = overflow
        } else {
            canCarryOut = false
        }
        let capacity = canCarryOut ? a.count + 1 : a.count
        let resultSign = a.isNegative != isNegative
        if a.count > 2 {
            return try Self.makeLarge(count: capacity) { words in
                a.multiply(by: word, into: words, capacity: capacity)
                return resultSign
            }
        }
        return try Self.make(count: capacity) { words in
            a.multiply(by: word, into: words, capacity: capacity)
            return resultSign
        }
    }

    func power(_ exponent: Self, charge: (Int128) throws -> Void) throws -> Self {
        guard !exponent.withMagnitude({ $0.isNegative }) else {
            throw JSError.range("negative BigInt exponent")
        }
        if exponent == .zero || self == .one { return .one }
        if self == .zero { return .zero }
        let low = exponent.lowWord
        if self == -.one { return low & 1 == 0 ? .one : self }
        guard let small = exponent.small, small < Self.maximumBits else { throw Self.tooLarge }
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

    /// The quotient, rounded toward zero, or the remainder, which has the sign of the dividend.
    func divided(by divisor: Self, wantsRemainder: Bool) throws -> Self {
        guard divisor != .zero else { throw JSError.range("BigInt division by zero") }
        if case .small(let a, let mid, let high) = value,
            case .small(let b, let otherMid, let otherHigh) = divisor.value
        {
            let aSign = Int64(bitPattern: a) >> 63
            let bSign = Int64(bitPattern: b) >> 63
            if mid == UInt32(truncatingIfNeeded: aSign), high == Int16(truncatingIfNeeded: aSign),
                otherMid == UInt32(truncatingIfNeeded: bSign), otherHigh == Int16(truncatingIfNeeded: bSign)
            {
                // The quotient of the smallest Int64 and -1 needs one bit more (fits in Int112).
                let (a, b) = (Int64(bitPattern: a), Int64(bitPattern: b))
                if b != -1 { return Self(small: Int128(wantsRemainder ? a % b : a / b)) }
            }
        }
        if case .large(let aStorage) = value, aStorage.isInline, wantsRemainder,
            let b = Self.smallWord(divisor), b.word <= 0xFFFF_FFFF
        {
            return Self.remainderInline32(aStorage.inline, isNegative: aStorage.isNegative, by: b.word)
        }
        return try withMagnitude { a in
            try divisor.withMagnitude { b in
                if a.compare(b) < 0 { return wantsRemainder ? self : .zero }
                if b.count == 1 {
                    if wantsRemainder {
                        let remainder = Int128(a.remainder(by: b[0]))
                        return Self(small: a.isNegative ? -remainder : remainder)
                    }
                    return try Self.make(count: a.count) { words in
                        _ = a.divide(by: b[0], quotient: words)
                        return a.isNegative != b.isNegative
                    }
                }
                return try withUnsafeTemporaryAllocation(of: UInt64.self, capacity: a.count + 1 + b.count) {
                    let scratch = $0.baseAddress.unsafelyUnwrapped
                    if wantsRemainder {
                        a.divide(by: b, quotient: nil, scratch)
                        return try Self.make(count: b.count) { words in
                            words.update(from: scratch, count: b.count)
                            return a.isNegative
                        }
                    }
                    return try Self.make(count: a.count - b.count + 1) { words in
                        a.divide(by: b, quotient: words, scratch)
                        return a.isNegative != b.isNegative
                    }
                }
            }
        }
    }

    /// Remainder of an inline 4-word magnitude divided by a non-zero 32-bit divisor.
    @inline(__always)
    private static func remainderInline32(
        _ w: (UInt64, UInt64, UInt64, UInt64),
        isNegative: Bool,
        by d: UInt64
    ) -> Self {
        var rem: UInt64 = 0
        if w.3 != 0 {
            let u = rem << 32 | w.3 >> 32
            rem = ((u % d) << 32 | (w.3 & 0xFFFF_FFFF)) % d
        }
        if w.2 != 0 || rem != 0 {
            let u = rem << 32 | w.2 >> 32
            rem = ((u % d) << 32 | (w.2 & 0xFFFF_FFFF)) % d
        }
        if w.1 != 0 || rem != 0 {
            let u = rem << 32 | w.1 >> 32
            rem = ((u % d) << 32 | (w.1 & 0xFFFF_FFFF)) % d
        }
        let u = rem << 32 | w.0 >> 32
        rem = ((u % d) << 32 | (w.0 & 0xFFFF_FFFF)) % d
        return Self(small: isNegative ? -Int128(rem) : Int128(rem))
    }

    /// Reads an inline small signed 64-bit word from unpacked `JSValueWords`, if it fits in `Int64`.
    @inline(__always)
    private static func smallWord(low: UInt64, mid: UInt32, high: Int16) -> (word: UInt64, isNegative: Bool)?
    {
        let sign = Int64(bitPattern: low) >> 63
        guard mid == UInt32(truncatingIfNeeded: sign), high == Int16(truncatingIfNeeded: sign) else {
            return nil
        }
        let signed = Int64(bitPattern: low)
        return (signed.magnitude, signed < 0)
    }

    /// Fast zero-ARC binary BigInt path for inline (`<= 4`-limb) operands where budget charging cannot
    /// trigger. Returns `nil` to fall back to the general path.
    @inline(__always)
    static func applyBorrowed(
        _ operation: JSBinaryOperator,
        _ left: UnsafePointer<JSValue>,
        _ right: UnsafePointer<JSValue>
    ) -> Self? {
        let lw = left.words.pointee
        let rw = right.words.pointee
        let leftSmall = lw.tag == JSValueWords.smallBigIntTag
        let rightSmall = rw.tag == JSValueWords.smallBigIntTag
        if leftSmall && rightSmall {
            let lLow = lw.payload.bitPattern
            let lMid = lw.upper
            let lHigh = Int16(bitPattern: lw.high)
            let rLow = rw.payload.bitPattern
            let rMid = rw.upper
            let rHigh = Int16(bitPattern: rw.high)
            switch operation {
            case .add:
                let a = Int128(lHigh) << 96 | Int128(lMid) << 64 | Int128(lLow)
                let b = Int128(rHigh) << 96 | Int128(rMid) << 64 | Int128(rLow)
                return fromInt128(a &+ b)
            case .subtract:
                let a = Int128(lHigh) << 96 | Int128(lMid) << 64 | Int128(lLow)
                let b = Int128(rHigh) << 96 | Int128(rMid) << 64 | Int128(rLow)
                return fromInt128(a &- b)
            case .multiply:
                guard smallWord(low: lLow, mid: lMid, high: lHigh) != nil,
                    smallWord(low: rLow, mid: rMid, high: rHigh) != nil
                else { return nil }
                let product = Int64(bitPattern: lLow).multipliedFullWidth(by: Int64(bitPattern: rLow))
                return fromInt128(Int128(product.high) << 64 | Int128(product.low))
            case .bitwiseAnd:
                return Self(low: lLow & rLow, mid: lMid & rMid, high: lHigh & rHigh)
            case .bitwiseOr:
                return Self(low: lLow | rLow, mid: lMid | rMid, high: lHigh | rHigh)
            case .bitwiseXor:
                return Self(low: lLow ^ rLow, mid: lMid ^ rMid, high: lHigh ^ rHigh)
            case .remainder:
                guard smallWord(low: lLow, mid: lMid, high: lHigh) != nil,
                    smallWord(low: rLow, mid: rMid, high: rHigh) != nil
                else { return nil }
                let b = Int64(bitPattern: rLow)
                guard b != 0 else { return nil }
                if b == -1 { return .zero }
                return Self(small: Int128(Int64(bitPattern: lLow) % b))
            default:
                return nil
            }
        }
        if !leftSmall && !rightSmall {
            let lRaw = UnsafeRawPointer(bitPattern: UInt(lw.payload.bitPattern)).unsafelyUnwrapped
            let rRaw = UnsafeRawPointer(bitPattern: UInt(rw.payload.bitPattern)).unsafelyUnwrapped
            return Unmanaged<JSBigIntStorage>.fromOpaque(lRaw)._withUnsafeGuaranteedRef { a in
                Unmanaged<JSBigIntStorage>.fromOpaque(rRaw)._withUnsafeGuaranteedRef { b in
                    guard a.isInline, b.isInline else { return nil }
                    switch operation {
                    case .add:
                        guard a.isNegative == b.isNegative else { return nil }
                        return addInlineSameSign(a.inline, b.inline, isNegative: a.isNegative)
                    case .subtract:
                        guard a.isNegative != b.isNegative else { return nil }
                        return addInlineSameSign(a.inline, b.inline, isNegative: a.isNegative)
                    case .bitwiseAnd, .bitwiseOr, .bitwiseXor:
                        guard !a.isNegative, !b.isNegative else { return nil }
                        let op: BitwiseOperation =
                            operation == .bitwiseAnd ? .and : operation == .bitwiseOr ? .or : .xor
                        let r0 = op.apply(a.inline.0, b.inline.0)
                        let r1 = op.apply(a.inline.1, b.inline.1)
                        let r2 = op.apply(a.inline.2, b.inline.2)
                        let r3 = op.apply(a.inline.3, b.inline.3)
                        let used = r3 != 0 ? 4 : r2 != 0 ? 3 : r1 != 0 ? 2 : r0 != 0 ? 1 : 0
                        if used <= 2, r1 >> 47 == 0 {
                            return Self(small: Int128(UInt128(r1) << 64 | UInt128(r0)))
                        }
                        return Self(
                            JSBigIntStorage(inline: (r0, r1, r2, r3), count: used, isNegative: false)
                        )
                    default:
                        return nil
                    }
                }
            }
        }
        if !leftSmall && rightSmall {
            guard
                let b = smallWord(
                    low: rw.payload.bitPattern,
                    mid: rw.upper,
                    high: Int16(bitPattern: rw.high)
                )
            else { return nil }
            let lRaw = UnsafeRawPointer(bitPattern: UInt(lw.payload.bitPattern)).unsafelyUnwrapped
            return Unmanaged<JSBigIntStorage>.fromOpaque(lRaw)._withUnsafeGuaranteedRef { a in
                guard a.isInline else { return nil }
                switch operation {
                case .add:
                    guard b.word != 0, a.isNegative == b.isNegative else { return nil }
                    return addInlineSameSign(a.inline, (b.word, 0, 0, 0), isNegative: a.isNegative)
                case .subtract:
                    guard b.word != 0, a.isNegative != b.isNegative else { return nil }
                    return addInlineSameSign(a.inline, (b.word, 0, 0, 0), isNegative: a.isNegative)
                case .multiply:
                    if b.word == 0 { return .zero }
                    if b.word == 1 { return b.isNegative ? nil : Self(a) }
                    return multiplyInline(a.inline, by: b.word, isNegative: a.isNegative != b.isNegative)
                case .remainder:
                    guard b.word != 0, b.word <= 0xFFFF_FFFF else { return nil }
                    return remainderInline32(a.inline, isNegative: a.isNegative, by: b.word)
                default:
                    return nil
                }
            }
        }
        guard
            let a = smallWord(low: lw.payload.bitPattern, mid: lw.upper, high: Int16(bitPattern: lw.high))
        else { return nil }
        let rRaw = UnsafeRawPointer(bitPattern: UInt(rw.payload.bitPattern)).unsafelyUnwrapped
        return Unmanaged<JSBigIntStorage>.fromOpaque(rRaw)._withUnsafeGuaranteedRef { b in
            guard b.isInline else { return nil }
            switch operation {
            case .add:
                guard a.word != 0, b.isNegative == a.isNegative else { return nil }
                return addInlineSameSign(b.inline, (a.word, 0, 0, 0), isNegative: a.isNegative)
            case .multiply:
                if a.word == 0 { return .zero }
                if a.word == 1 { return a.isNegative ? nil : Self(b) }
                return multiplyInline(b.inline, by: a.word, isNegative: b.isNegative != a.isNegative)
            default:
                return nil
            }
        }
    }

    // MARK: Bits

    /// Shifts to the left, or to the right if exactly one of `count` and `right` says so.
    func shifted(by count: Self, right: Bool) throws -> Self {
        if self == .zero || count == .zero { return self }
        let isRight = count.withMagnitude { $0.isNegative } != right
        guard let small = count.small, small.magnitude < Self.maximumBits else {
            if isRight { return self < .zero ? -.one : .zero }
            throw Self.tooLarge
        }
        let amount = Int(small.magnitude)
        return try isRight ? shiftedRight(by: amount) : shiftedLeft(by: amount)
    }

    private func shiftedLeft(by count: Int) throws -> Self {
        if let small, count < 112 {
            let shifted = small &<< count
            if Self.fitsSmall(shifted), shifted >> count == small { return Self(small: shifted) }
        }
        return try withMagnitude { magnitude in
            guard magnitude.bitCount <= Self.maximumBits - count else { throw Self.tooLarge }
            let (whole, bits) = (count / 64, UInt64(count % 64))
            return try Self.make(count: magnitude.count + whole + 1) { words in
                for index in 0..<whole { words[index] = 0 }
                var carry: UInt64 = 0
                for index in 0..<magnitude.count {
                    let word = magnitude[index]
                    words[whole + index] = word << bits | carry
                    carry = bits == 0 ? 0 : word >> (64 - bits)
                }
                words[whole + magnitude.count] = carry
                return magnitude.isNegative
            }
        }
    }

    private func shiftedRight(by count: Int) throws -> Self {
        if let small { return Self(small: small >> min(count, 111)) }
        return try withMagnitude { magnitude in
            let (whole, bits) = (count / 64, UInt64(count % 64))
            guard whole < magnitude.count else { return magnitude.isNegative ? -.one : .zero }
            // The result is rounded down, so a negative one is further from zero if it loses a bit.
            let losesBits =
                magnitude.isNegative
                && ((0..<whole).contains { magnitude[$0] != 0 } || magnitude[whole] & ((1 << bits) - 1) != 0)
            return try Self.make(count: magnitude.count - whole + 1) { words in
                var carry: UInt64 = losesBits ? 1 : 0
                for index in whole..<magnitude.count {
                    var word = magnitude[index] >> bits
                    if bits > 0, index + 1 < magnitude.count { word |= magnitude[index + 1] << (64 - bits) }
                    let (sum, overflow) = word.addingReportingOverflow(carry)
                    words[index - whole] = sum
                    carry = overflow ? 1 : 0
                }
                words[magnitude.count - whole] = carry
                return magnitude.isNegative
            }
        }
    }

    enum BitwiseOperation {
        case and, or, xor

        @inline(__always)
        func apply(_ a: UInt64, _ b: UInt64) -> UInt64 {
            switch self {
            case .and: a & b
            case .or: a | b
            case .xor: a ^ b
            }
        }
    }

    func bitwise(_ operation: BitwiseOperation, _ other: Self) throws -> Self {
        if case .small(let low, let mid, let high) = value,
            case .small(let otherLow, let otherMid, let otherHigh) = other.value
        {
            return Self(
                low: operation.apply(low, otherLow),
                mid: UInt32(truncatingIfNeeded: operation.apply(UInt64(mid), UInt64(otherMid))),
                high: Int16(
                    truncatingIfNeeded: operation.apply(
                        UInt64(bitPattern: Int64(high)),
                        UInt64(bitPattern: Int64(otherHigh))
                    )
                )
            )
        }
        if case .large(let aStorage) = value, case .large(let bStorage) = other.value,
            aStorage.isInline, bStorage.isInline, !aStorage.isNegative, !bStorage.isNegative
        {
            let r0 = operation.apply(aStorage.inline.0, bStorage.inline.0)
            let r1 = operation.apply(aStorage.inline.1, bStorage.inline.1)
            let r2 = operation.apply(aStorage.inline.2, bStorage.inline.2)
            let r3 = operation.apply(aStorage.inline.3, bStorage.inline.3)
            let used = r3 != 0 ? 4 : r2 != 0 ? 3 : r1 != 0 ? 2 : r0 != 0 ? 1 : 0
            if used <= 2, r1 >> 47 == 0 {
                return Self(small: Int128(UInt128(r1) << 64 | UInt128(r0)))
            }
            return Self(JSBigIntStorage(inline: (r0, r1, r2, r3), count: used, isNegative: false))
        }
        return try withMagnitude { a in
            try other.withMagnitude { b in
                if !a.isNegative && !b.isNegative {
                    let count = max(a.count, b.count)
                    return try Self.make(count: count) { words in
                        for index in 0..<count {
                            let left = index < a.count ? a[index] : 0
                            let right = index < b.count ? b[index] : 0
                            words[index] = operation.apply(left, right)
                        }
                        return false
                    }
                }
                let count = max(a.count, b.count) + 1
                return try Self.make(count: count) { words in
                    var left = JSTwosComplement(a)
                    var right = JSTwosComplement(b)
                    for index in 0..<count { words[index] = operation.apply(left.next(), right.next()) }
                    return JSTwosComplement.makeMagnitude(words, count)
                }
            }
        }
    }

    private init(low: UInt64, mid: UInt32, high: Int16) {
        value = .small(low: low, mid: mid, high: high)
    }

    /// `BigInt.asIntN` and `BigInt.asUintN`.
    func truncated(to bits: Int, signed: Bool) throws -> Self {
        if bits <= 64 {
            guard bits > 0 else { return .zero }
            let unused = UInt64(64 - bits)
            let high = lowWord << unused
            return signed
                ? Self(small: Int128(Int64(bitPattern: high) >> Int64(unused)))
                : Self(small: Int128(high >> unused))
        }
        return try withMagnitude { magnitude in
            if bits > magnitude.bitCount && (signed || !magnitude.isNegative) { return self }
            guard bits <= Self.maximumBits else { throw Self.tooLarge }
            let count = (bits + 63) / 64
            let unused = UInt64(64 * count - bits)
            return try Self.make(count: count) { words in
                var source = JSTwosComplement(magnitude)
                for index in 0..<count { words[index] = source.next() }
                let high = words[count - 1] << unused
                if signed {
                    words[count - 1] = UInt64(bitPattern: Int64(bitPattern: high) >> Int64(unused))
                    return JSTwosComplement.makeMagnitude(words, count)
                }
                words[count - 1] = high >> unused
                return false
            }
        }
    }
}

/// The words of an integer that does not fit into its value.
///
/// Integers with up to 4 magnitude words (256 bits) store them inline with no `deinit` and no
/// overflow pointer; larger integers use `JSBigIntOverflowStorage` so inline allocations avoid
/// destructor overhead. On Darwin, inheriting from `NSObject` routes allocation through `libobjc`
/// (`calloc`) instead of Swift's typed-malloc metadata lookup path.
#if canImport(ObjectiveC)
    private class JSBigIntStorage: NSObject, @unchecked Sendable {
        /// Packed `count << 1 | (isNegative ? 1 : 0)`.
        let countAndSign: Int
        /// Words 0..3 when `count <= 4` (unused words are always 0); `(0, 0, 0, 0)` when `count > 4`.
        let inline: (UInt64, UInt64, UInt64, UInt64)

        @inline(__always)
        init(inline: (UInt64, UInt64, UInt64, UInt64), count: Int, isNegative: Bool) {
            assert(count > 0 && count <= 4)
            self.countAndSign = count << 1 | (isNegative ? 1 : 0)
            self.inline = inline
            super.init()
        }

        @inline(__always)
        fileprivate init(overflowCount count: Int, isNegative: Bool) {
            assert(count > 4)
            self.countAndSign = count << 1 | (isNegative ? 1 : 0)
            self.inline = (0, 0, 0, 0)
            super.init()
        }

        @inline(__always)
        var count: Int { countAndSign >> 1 }

        @inline(__always)
        var isNegative: Bool { countAndSign & 1 != 0 }

        @inline(__always)
        var isInline: Bool { countAndSign <= 9 }

        /// Only valid when `!isInline` and while `self` is kept alive.
        @inline(__always)
        var overflowWords: UnsafeMutablePointer<UInt64> {
            unsafeDowncast(self, to: JSBigIntOverflowStorage.self).overflow
        }

        /// Only valid when `!isInline` and while `self` is kept alive.
        @inline(__always)
        var overflowMagnitude: JSMagnitude {
            JSMagnitude(words: overflowWords, count: count, isNegative: isNegative)
        }
    }
#else
    private class JSBigIntStorage: @unchecked Sendable {
        /// Packed `count << 1 | (isNegative ? 1 : 0)`.
        let countAndSign: Int
        /// Words 0..3 when `count <= 4` (unused words are always 0); `(0, 0, 0, 0)` when `count > 4`.
        let inline: (UInt64, UInt64, UInt64, UInt64)

        @inline(__always)
        init(inline: (UInt64, UInt64, UInt64, UInt64), count: Int, isNegative: Bool) {
            assert(count > 0 && count <= 4)
            self.countAndSign = count << 1 | (isNegative ? 1 : 0)
            self.inline = inline
        }

        @inline(__always)
        fileprivate init(overflowCount count: Int, isNegative: Bool) {
            assert(count > 4)
            self.countAndSign = count << 1 | (isNegative ? 1 : 0)
            self.inline = (0, 0, 0, 0)
        }

        @inline(__always)
        var count: Int { countAndSign >> 1 }

        @inline(__always)
        var isNegative: Bool { countAndSign & 1 != 0 }

        @inline(__always)
        var isInline: Bool { countAndSign <= 9 }

        /// Only valid when `!isInline` and while `self` is kept alive.
        @inline(__always)
        var overflowWords: UnsafeMutablePointer<UInt64> {
            unsafeDowncast(self, to: JSBigIntOverflowStorage.self).overflow
        }

        /// Only valid when `!isInline` and while `self` is kept alive.
        @inline(__always)
        var overflowMagnitude: JSMagnitude {
            JSMagnitude(words: overflowWords, count: count, isNegative: isNegative)
        }
    }
#endif

private final class JSBigIntOverflowStorage: JSBigIntStorage, @unchecked Sendable {
    let overflow: UnsafeMutablePointer<UInt64>

    @inline(__always)
    init(overflow: UnsafeMutablePointer<UInt64>, count: Int, isNegative: Bool) {
        self.overflow = overflow
        super.init(overflowCount: count, isNegative: isNegative)
    }

    deinit {
        overflow.deallocate()
    }
}

/// The magnitude and the sign of an integer. The lowest word comes first, and the highest one is not zero.
private struct JSMagnitude {
    let words: UnsafePointer<UInt64>
    let count: Int
    let isNegative: Bool

    @inline(__always)
    subscript(index: Int) -> UInt64 { words[index] }

    @inline(__always)
    var bitCount: Int { count == 0 ? 0 : count * 64 - words[count - 1].leadingZeroBitCount }

    /// Negative if this magnitude is smaller, and 0 if they are equal.
    @inline(__always)
    func compare(_ other: Self) -> Int {
        if count != other.count { return count < other.count ? -1 : 1 }
        var index = count
        while index > 0 {
            index -= 1
            if words[index] != other.words[index] { return words[index] < other.words[index] ? -1 : 1 }
        }
        return 0
    }

    /// Writes `capacity` words (`count` or `count + 1`), where this magnitude is not shorter than `other`.
    @inline(__always)
    func add(_ other: Self, into result: UnsafeMutablePointer<UInt64>, capacity: Int) {
        var carry: UInt64 = 0
        let shared = other.count
        for index in 0..<shared {
            let (sum, first) = words[index].addingReportingOverflow(other.words[index])
            let (total, second) = sum.addingReportingOverflow(carry)
            result[index] = total
            carry = first || second ? 1 : 0
        }
        var index = shared
        while carry != 0, index < count {
            let (total, overflow) = words[index].addingReportingOverflow(1)
            result[index] = total
            carry = overflow ? 1 : 0
            index += 1
        }
        if index < count {
            (result + index).update(from: words + index, count: count - index)
        }
        if capacity > count { result[count] = carry }
    }

    /// Writes as many words as this magnitude has, which is not less than the other one.
    @inline(__always)
    func subtract(_ other: Self, into result: UnsafeMutablePointer<UInt64>) {
        var borrow: UInt64 = 0
        let shared = other.count
        for index in 0..<shared {
            let (difference, first) = words[index].subtractingReportingOverflow(other.words[index])
            let (total, second) = difference.subtractingReportingOverflow(borrow)
            result[index] = total
            borrow = first || second ? 1 : 0
        }
        var index = shared
        while borrow != 0, index < count {
            let (total, underflow) = words[index].subtractingReportingOverflow(1)
            result[index] = total
            borrow = underflow ? 1 : 0
            index += 1
        }
        if index < count {
            (result + index).update(from: words + index, count: count - index)
        }
    }

    /// Single-limb multiplication without inner loop or zero-initialization.
    @inline(__always)
    func multiply(by word: UInt64, into result: UnsafeMutablePointer<UInt64>, capacity: Int) {
        var carry: UInt64 = 0
        for index in 0..<count {
            let product = words[index].multipliedFullWidth(by: word)
            let (low, overflow) = product.low.addingReportingOverflow(carry)
            result[index] = low
            carry = product.high &+ (overflow ? 1 : 0)
        }
        if capacity > count { result[count] = carry }
    }

    /// Writes as many words as both have together.
    @inline(__always)
    func multiply(_ other: Self, into result: UnsafeMutablePointer<UInt64>) {
        for index in 0..<other.count { result[index] = 0 }
        for index in 0..<count {
            let factor = UInt128(words[index])
            var carry: UInt64 = 0
            for position in 0..<other.count {
                let sum =
                    factor &* UInt128(other.words[position]) &+ UInt128(result[index + position])
                    &+ UInt128(carry)
                result[index + position] = UInt64(truncatingIfNeeded: sum)
                carry = UInt64(truncatingIfNeeded: sum >> 64)
            }
            result[index + other.count] = carry
        }
    }

    /// Returns the remainder without writing a quotient.
    func remainder(by divisor: UInt64) -> UInt64 {
        var remainder: UInt64 = 0
        if divisor >> 32 == 0 {
            for index in stride(from: count - 1, through: 0, by: -1) {
                let upper = remainder << 32 | words[index] >> 32
                let remHigh = upper % divisor
                let lower = remHigh << 32 | words[index] & 0xFFFF_FFFF
                remainder = lower % divisor
            }
            return remainder
        }
        let divisor = JSWordDivisor(divisor)
        let shift = divisor.shift
        remainder = shift == 0 ? 0 : words[count - 1] >> (64 - shift)
        for index in stride(from: count - 1, through: 0, by: -1) {
            var word = words[index] << shift
            if shift > 0, index > 0 { word |= words[index - 1] >> (64 - shift) }
            remainder = divisor.divide(high: remainder, low: word).remainder
        }
        return remainder >> shift
    }

    /// Returns the remainder, and writes a quotient with as many words if there is a place for it.
    func divide(by divisor: UInt64, quotient: UnsafeMutablePointer<UInt64>?) -> UInt64 {
        var remainder: UInt64 = 0
        if divisor >> 32 == 0 {
            // Halves of words need only divisions that the processor has.
            for index in stride(from: count - 1, through: 0, by: -1) {
                let upper = remainder << 32 | words[index] >> 32
                let high = upper / divisor
                let lower = (upper &- high &* divisor) << 32 | words[index] & 0xFFFF_FFFF
                let low = lower / divisor
                remainder = lower &- low &* divisor
                quotient?[index] = high << 32 | low
            }
            return remainder
        }
        let divisor = JSWordDivisor(divisor)
        let shift = divisor.shift
        remainder = shift == 0 ? 0 : words[count - 1] >> (64 - shift)
        for index in stride(from: count - 1, through: 0, by: -1) {
            var word = words[index] << shift
            if shift > 0, index > 0 { word |= words[index - 1] >> (64 - shift) }
            let step = divisor.divide(high: remainder, low: word)
            quotient?[index] = step.quotient
            remainder = step.remainder
        }
        return remainder >> shift
    }

    /// Divides by a magnitude that has at least two words and is not larger, digit by digit. The quotient
    /// has a word for each position of the divisor below this magnitude. The remainder is written to the
    /// start of `scratch`, which has room for both magnitudes and one word more.
    func divide(
        by other: Self,
        quotient: UnsafeMutablePointer<UInt64>?,
        _ scratch: UnsafeMutablePointer<UInt64>
    ) {
        // With the highest bit of the divisor set, an estimate from its highest words is nearly right.
        let shift = UInt64(other.words[other.count - 1].leadingZeroBitCount)
        let dividend = scratch
        let divisor = scratch + count + 1
        Self.shiftLeft(other, by: shift, into: divisor)
        dividend[count] = shift == 0 ? 0 : words[count - 1] >> (64 - shift)
        Self.shiftLeft(self, by: shift, into: dividend)
        let length = other.count
        let highest = JSWordDivisor(divisor[length - 1])
        let second = divisor[length - 2]
        for position in stride(from: count - length, through: 0, by: -1) {
            let part = dividend + position
            var estimate = UInt64.max
            var remainder: UInt64
            // An estimate that leaves a remainder of more than a word is not too large.
            var canBeLarge = true
            if part[length] < highest.divisor {
                (estimate, remainder) = highest.divide(high: part[length], low: part[length - 1])
            } else {
                let (sum, overflow) = part[length - 1].addingReportingOverflow(highest.divisor)
                (remainder, canBeLarge) = (sum, !overflow)
            }
            while canBeLarge {
                let product = estimate.multipliedFullWidth(by: second)
                guard (product.high, product.low) > (remainder, part[length - 2]) else { break }
                estimate -= 1
                let (sum, overflow) = remainder.addingReportingOverflow(highest.divisor)
                (remainder, canBeLarge) = (sum, !overflow)
            }
            // Subtracts the product, and adds the divisor again if the estimate was one too large.
            var borrow: UInt64 = 0
            for index in 0..<length {
                let product = estimate.multipliedFullWidth(by: divisor[index])
                let (low, carry) = product.low.addingReportingOverflow(borrow)
                let (difference, overflow) = part[index].subtractingReportingOverflow(low)
                part[index] = difference
                borrow = product.high &+ (carry ? 1 : 0) &+ (overflow ? 1 : 0)
            }
            let (top, isTooLarge) = part[length].subtractingReportingOverflow(borrow)
            part[length] = top
            if isTooLarge {
                estimate -= 1
                var carry: UInt64 = 0
                for index in 0..<length {
                    let sum = UInt128(part[index]) &+ UInt128(divisor[index]) &+ UInt128(carry)
                    part[index] = UInt64(truncatingIfNeeded: sum)
                    carry = UInt64(truncatingIfNeeded: sum >> 64)
                }
                part[length] = part[length] &+ carry
            }
            quotient?[position] = estimate
        }
        guard shift > 0 else { return }
        for index in 0..<length {
            dividend[index] = dividend[index] >> shift | dividend[index + 1] << (64 - shift)
        }
    }

    private static func shiftLeft(_ source: Self, by shift: UInt64, into result: UnsafeMutablePointer<UInt64>)
    {
        var carry: UInt64 = 0
        for index in 0..<source.count {
            let word = source.words[index]
            result[index] = word << shift | carry
            carry = shift == 0 ? 0 : word >> (64 - shift)
        }
    }

    // MARK: Digits

    @inline(__always)
    private static func digit(_ value: UInt64) -> UInt8 {
        UInt8(truncatingIfNeeded: value < 10 ? 0x30 + value : 0x57 + value)
    }

    /// Writes digits of `bits` bits each in front of `start`.
    func write(digitsOf bits: Int, into bytes: UnsafeMutablePointer<UInt8>, endingAt start: inout Int) {
        let total = bitCount
        var position = 0
        while position < total {
            let (word, bit) = (position / 64, position % 64)
            var value = words[word] >> UInt64(bit)
            if bit + bits > 64, word + 1 < count { value |= words[word + 1] << UInt64(64 - bit) }
            start -= 1
            bytes[start] = Self.digit(value & (1 << UInt64(bits) - 1))
            position += bits
        }
    }

    /// Writes digits in front of `start`.
    func write(radix: UInt64, into bytes: UnsafeMutablePointer<UInt8>, endingAt start: inout Int) {
        if radix == 10, count <= 4 {
            var r0 = words[0]
            var r1 = count > 1 ? words[1] : 0
            var r2 = count > 2 ? words[2] : 0
            var r3 = count > 3 ? words[3] : 0
            var used = count
            let divisor = JSWordDivisor.largestDecimal
            while used > 0 {
                var chunk: UInt64
                if used == 1, r0 < 10_000_000_000_000_000_000 {
                    chunk = r0
                    used = 0
                } else {
                    var remainder: UInt64 = 0
                    if used > 3 { (r3, remainder) = divisor.divide(high: remainder, low: r3) }
                    if used > 2 { (r2, remainder) = divisor.divide(high: remainder, low: r2) }
                    if used > 1 { (r1, remainder) = divisor.divide(high: remainder, low: r1) }
                    (r0, remainder) = divisor.divide(high: remainder, low: r0)
                    chunk = remainder
                    if used == 4, r3 == 0 { used = 3 }
                    if used == 3, r2 == 0 { used = 2 }
                    if used == 2, r1 == 0 { used = 1 }
                    if used == 1, r0 == 0 { used = 0 }
                }
                let end = start - 19
                while used > 0 ? start > end : chunk > 0 {
                    let next = chunk / 10
                    start -= 1
                    bytes[start] = Self.digit(chunk &- next &* 10)
                    chunk = next
                }
            }
            return
        }
        // The largest power of the radix in a word gives several digits for each division.
        var width = 19
        var divisor = JSWordDivisor.largestDecimal
        if radix != 10 {
            var scale = radix
            width = 1
            while scale <= UInt64.max / radix {
                scale *= radix
                width += 1
            }
            divisor = JSWordDivisor(scale)
        }
        withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count) { buffer in
            let rest = buffer.baseAddress.unsafelyUnwrapped
            rest.update(from: words, count: count)
            var used = count
            while used > 0 {
                var chunk: UInt64
                if used == 1, rest[0] < divisor.divisor >> divisor.shift {
                    chunk = rest[0]
                    used = 0
                } else {
                    let shift = divisor.shift
                    var remainder = shift == 0 ? 0 : rest[used - 1] >> (64 - shift)
                    for index in stride(from: used - 1, through: 0, by: -1) {
                        var word = rest[index] << shift
                        if shift > 0, index > 0 { word |= rest[index - 1] >> (64 - shift) }
                        (rest[index], remainder) = divisor.divide(high: remainder, low: word)
                    }
                    chunk = remainder >> shift
                    while used > 0, rest[used - 1] == 0 { used -= 1 }
                }
                // The first digits of the text have no zeros in front.
                let end = start - width
                while used > 0 ? start > end : chunk > 0 {
                    let next = radix == 10 ? chunk / 10 : chunk / radix
                    start -= 1
                    bytes[start] = Self.digit(chunk &- next &* radix)
                    chunk = next
                }
            }
        }
    }
}

/// Divides pairs of words by one word with multiplications (Möller and Granlund, "Improved division by
/// invariant integers").
private struct JSWordDivisor {
    /// The divisor, shifted so that its highest bit is set.
    let divisor: UInt64
    let shift: UInt64
    /// The quotient of the largest pair of words and the divisor, without its highest bit.
    private let reciprocal: UInt64

    /// 10 to the power of 19.
    static let largestDecimal = JSWordDivisor(
        divisor: 10_000_000_000_000_000_000,
        shift: 0,
        reciprocal: 15_581_492_618_384_294_730
    )

    private init(divisor: UInt64, shift: UInt64, reciprocal: UInt64) {
        self.divisor = divisor
        self.shift = shift
        self.reciprocal = reciprocal
    }

    init(_ word: UInt64) {
        shift = UInt64(word.leadingZeroBitCount)
        divisor = word << shift
        reciprocal = divisor.dividingFullWidth((high: ~divisor, low: .max)).quotient
    }

    /// The upper word is less than the shifted divisor, and both words are shifted like it.
    @inline(__always)
    func divide(high: UInt64, low: UInt64) -> (quotient: UInt64, remainder: UInt64) {
        let product = reciprocal.multipliedFullWidth(by: high)
        let (fraction, carry) = product.low.addingReportingOverflow(low)
        var quotient = product.high &+ high &+ (carry ? 1 : 0) &+ 1
        var remainder = low &- quotient &* divisor
        if remainder > fraction {
            quotient &-= 1
            remainder &+= divisor
        }
        if remainder >= divisor {
            quotient &+= 1
            remainder &-= divisor
        }
        return (quotient, remainder)
    }
}

/// Reads the words of an integer in two's complement, with as many of them as the reader wants.
private struct JSTwosComplement {
    private let magnitude: JSMagnitude
    private var index = 0
    private var carry: UInt64 = 1

    init(_ magnitude: JSMagnitude) { self.magnitude = magnitude }

    @inline(__always)
    mutating func next() -> UInt64 {
        let word = index < magnitude.count ? magnitude[index] : 0
        index += 1
        guard magnitude.isNegative else { return word }
        let (sum, overflow) = (~word).addingReportingOverflow(carry)
        carry = overflow ? 1 : 0
        return sum
    }

    /// Replaces the words of a signed integer by those of its magnitude. Returns whether it is negative.
    static func makeMagnitude(_ words: UnsafeMutablePointer<UInt64>, _ count: Int) -> Bool {
        guard words[count - 1] >> 63 != 0 else { return false }
        var carry: UInt64 = 1
        for index in 0..<count {
            let (sum, overflow) = (~words[index]).addingReportingOverflow(carry)
            words[index] = sum
            carry = overflow ? 1 : 0
        }
        return true
    }
}
