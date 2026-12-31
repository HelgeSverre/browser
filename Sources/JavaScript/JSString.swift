import Foundation

/// An ECMAScript string, which is a sequence of UTF-16 code units. The value takes 14 bytes (stride 16)
/// so `JSValue` stays 15 bytes (stride 16) and `JSScope.Binding` stays 16 bytes, while finding its
/// length and each code unit in constant time.
///
/// The same text always has the same form:
/// - Up to 13 characters of ASCII are `packed` into the value.
/// - Longer ASCII is `narrow`, with a byte for each character.
/// - Up to 6 code units of which one is not ASCII are `short`, also in the value.
/// - A longer string with such a character is `wide`, with its code units. Surrogates may be unpaired.
public struct JSString: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    static let maxInlineASCII = 13
    static let maxInlineUTF16 = 6

    /// 1...13, packed into 4 bits so `Storage` fits its 5-case tag in the remaining bits of byte 13.
    private enum PackedLength: UInt8 {
        case l1 = 1
        case l2, l3, l4, l5, l6, l7, l8, l9, l10, l11, l12, l13

        @inline(__always)
        init(_ count: Int) {
            assert(count >= 1 && count <= JSString.maxInlineASCII)
            self = unsafeBitCast(UInt8(truncatingIfNeeded: count &- 1), to: PackedLength.self)
        }
    }

    /// 1...6, packed into 3 bits of byte 13 alongside `Storage`'s tag.
    private enum ShortLength: UInt8 {
        case l1 = 1
        case l2, l3, l4, l5, l6

        @inline(__always)
        init(_ count: Int) {
            assert(count >= 1 && count <= JSString.maxInlineUTF16)
            self = unsafeBitCast(UInt8(truncatingIfNeeded: count &- 1), to: ShortLength.self)
        }
    }

    // The characters of a storage that a string can see never change.
    // Inline cases come first so byte 13 top two bits are `0x00` for packed/short, `0x40` for heap
    // narrow/wide, and `0x80` for empty (letting `JSValueWords` test inline strings in one mask).
    private enum Storage: @unchecked Sendable {
        case packed(UInt64, UInt32, UInt8, PackedLength)
        case short(UInt64, UInt32, UInt8, ShortLength)
        /// The storage and the 40-bit number of code units (`low`, `high`).
        case narrow(JSTextStorage, UInt32, UInt8)
        case wide(JSTextStorage, UInt32, UInt8)
        case empty
    }

    private let storage: Storage

    @inline(__always)
    private static func makeNarrow(_ text: JSTextStorage, _ count: Int) -> Storage {
        assert(count > maxInlineASCII && count <= 0xFF_FFFF_FFFF)
        return .narrow(text, UInt32(truncatingIfNeeded: count), UInt8(truncatingIfNeeded: count >> 32))
    }

    @inline(__always)
    private static func makeWide(_ text: JSTextStorage, _ count: Int) -> Storage {
        assert(count > maxInlineUTF16 && count <= 0xFF_FFFF_FFFF)
        return .wide(text, UInt32(truncatingIfNeeded: count), UInt8(truncatingIfNeeded: count >> 32))
    }

    @inline(__always)
    private static func longCount(_ low: UInt32, _ high: UInt8) -> Int {
        Int(low) | Int(high) << 32
    }

    static let empty = JSString(storage: .empty)
    static let space = JSString(unit: 0x20)

    @inline(__always)
    static func packed(word0: UInt64, word1: UInt64, length: Int) -> JSString {
        JSString(storage: makePacked(word0, word1, length))
    }

    @inline(__always)
    private static func makePacked(_ word0: UInt64, _ word1: UInt64, _ count: Int) -> Storage {
        assert(count >= 1 && count <= maxInlineASCII)
        return .packed(
            word0,
            UInt32(truncatingIfNeeded: word1),
            UInt8(truncatingIfNeeded: word1 >> 32),
            PackedLength(count)
        )
    }

    @inline(__always)
    private static func secondWord(_ w1: UInt32, _ w2: UInt8) -> UInt64 {
        UInt64(w1) | UInt64(w2) << 32
    }

    @inline(__always)
    private init(storage: Storage) {
        self.storage = storage
    }

    public init(_ text: String) {
        var text = text
        self = text.withUTF8 { JSString(utf8: $0) }
    }

    public init(stringLiteral text: String) { self.init(text) }

    /// A string from well-formed UTF-8.
    init(utf8 bytes: UnsafeBufferPointer<UInt8>) {
        let count = bytes.count
        guard count > 0, let start = bytes.baseAddress else {
            storage = .empty
            return
        }
        if count <= Self.maxInlineASCII {
            let words = Self.words(start, count)
            if (words.0 | words.1) & 0x8080_8080_8080_8080 == 0 {
                storage = Self.makePacked(words.0, words.1, count)
                return
            }
        } else if Self.isASCII(bytes) {
            storage = Self.makeNarrow(Self.copy(start, count), count)
            return
        }
        // A character of four bytes has two code units, and every other one has one.
        var length = 0
        for byte in bytes { length += (byte & 0xC0 != 0x80 ? 1 : 0) + (byte >= 0xF0 ? 1 : 0) }
        if length <= Self.maxInlineUTF16 {
            storage = withUnsafeTemporaryAllocation(of: UInt16.self, capacity: Self.maxInlineUTF16) { units in
                let units = units.baseAddress.unsafelyUnwrapped
                _ = Self.transcode(bytes, to: units)
                return Self.short(units, length)
            }
            return
        }
        let copy = JSTextStorage.make(count: length * 2, capacity: length * 2)
        _ = Self.transcode(bytes, to: copy.units)
        storage = Self.makeWide(copy, length)
    }

    /// The ASCII text of at most `capacity` characters that `write` produces.
    init(asciiCapacity capacity: Int, _ write: (inout ASCIIWriter) -> Void) {
        self = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { buffer in
            var writer = ASCIIWriter(buffer: buffer)
            write(&writer)
            return JSString(ascii: writer.written)
        }
    }

    public init(utf16 units: some Collection<UInt16>) {
        let string = units.withContiguousStorageIfAvailable { JSString(units: $0) }
        self = string ?? Array(units).withUnsafeBufferPointer { JSString(units: $0) }
    }

    /// A string of ASCII bytes.
    @inline(__always)
    init(ascii bytes: UnsafeBufferPointer<UInt8>) {
        let count = bytes.count
        guard count > 0, let start = bytes.baseAddress else {
            storage = .empty
            return
        }
        if count <= Self.maxInlineASCII {
            let words = Self.words(start, count)
            storage = Self.makePacked(words.0, words.1, count)
        } else {
            storage = Self.makeNarrow(Self.copy(start, count), count)
        }
    }

    /// The bytes of a string of 1 to 16 characters, the first one lowest.
    @inline(__always)
    private static func words(_ bytes: UnsafePointer<UInt8>, _ count: Int) -> (UInt64, UInt64) {
        let start = UnsafeRawPointer(bytes)
        // Two loads that can overlap cover every length.
        if count >= 8 {
            let last = UInt64(littleEndian: start.loadUnaligned(fromByteOffset: count - 8, as: UInt64.self))
            return (
                UInt64(littleEndian: start.loadUnaligned(as: UInt64.self)),
                count == 8 ? 0 : last &>> UInt64((16 - count) * 8)
            )
        }
        if count >= 4 {
            let first = UInt32(littleEndian: start.loadUnaligned(as: UInt32.self))
            let last = UInt32(littleEndian: start.loadUnaligned(fromByteOffset: count - 4, as: UInt32.self))
            return (UInt64(first) | UInt64(last) &<< UInt64((count - 4) * 8), 0)
        }
        var word = UInt64(bytes[0])
        if count > 1 { word |= UInt64(bytes[1]) << 8 }
        if count > 2 { word |= UInt64(bytes[2]) << 16 }
        return (word, 0)
    }

    private static func isASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let start = bytes.baseAddress.map({ UnsafeRawPointer($0) }) else { return true }
        let high: UInt64 = 0x8080_8080_8080_8080
        var index = 0
        while index + 32 <= bytes.count {
            let words = start.loadUnaligned(fromByteOffset: index, as: SIMD4<UInt64>.self)
            if (words.x | words.y | words.z | words.w) & high != 0 { return false }
            index += 32
        }
        while index + 8 <= bytes.count {
            if start.loadUnaligned(fromByteOffset: index, as: UInt64.self) & high != 0 { return false }
            index += 8
        }
        while index < bytes.count {
            if bytes[index] >= 0x80 { return false }
            index += 1
        }
        return true
    }

    @inline(__always)
    private static func copy(_ bytes: UnsafePointer<UInt8>, _ count: Int) -> JSTextStorage {
        let storage = JSTextStorage.make(count: count, capacity: count)
        UnsafeMutableRawPointer(storage.bytes).copyMemory(from: bytes, byteCount: count)
        return storage
    }

    /// A string of code units.
    init(units: UnsafeBufferPointer<UInt16>) {
        let count = units.count
        guard count > 0, let start = units.baseAddress else {
            storage = .empty
            return
        }
        var bits: UInt16 = 0
        for unit in units { bits |= unit }
        if bits >= 0x80 {
            if count <= Self.maxInlineUTF16 {
                storage = Self.short(start, count)
                return
            }
            let copy = JSTextStorage.make(count: count * 2, capacity: count * 2)
            copy.units.update(from: start, count: count)
            storage = Self.makeWide(copy, count)
        } else if count > Self.maxInlineASCII {
            let copy = JSTextStorage.make(count: count, capacity: count)
            Self.narrow(start, count, to: copy.bytes)
            storage = Self.makeNarrow(copy, count)
        } else {
            var words: (UInt64, UInt64) = (0, 0)
            for index in 0..<min(count, 8) { words.0 |= UInt64(units[index]) &<< UInt64(index * 8) }
            for index in min(count, 8)..<count { words.1 |= UInt64(units[index]) &<< UInt64((index - 8) * 8) }
            storage = Self.makePacked(words.0, words.1, count)
        }
    }

    /// The storage of 1 to 6 code units, the first one lowest.
    @inline(__always)
    private static func short(_ units: UnsafePointer<UInt16>, _ count: Int) -> Storage {
        let bytes = UnsafeRawPointer(units).assumingMemoryBound(to: UInt8.self)
        let words = words(bytes, count * 2)
        return .short(words.0, UInt32(truncatingIfNeeded: words.1), 0, ShortLength(count))
    }

    /// The string of one code unit.
    @inline(__always)
    init(unit: UInt16) {
        if unit < 0x80 {
            storage = .packed(UInt64(unit), 0, 0, .l1)
        } else {
            storage = .short(UInt64(unit), 0, 0, .l1)
        }
    }

    /// A string whose `count` characters are in a storage.
    init(_ text: JSTextStorage, count: Int, isWide: Bool) {
        if count == 0 {
            storage = .empty
        } else if isWide {
            storage =
                count <= Self.maxInlineUTF16 ? Self.short(text.units, count) : Self.makeWide(text, count)
        } else if count <= Self.maxInlineASCII {
            let words = Self.words(text.bytes, count)
            storage = Self.makePacked(words.0, words.1, count)
        } else {
            storage = Self.makeNarrow(text, count)
        }
    }

    /// Writes code units below 128 as bytes.
    @inline(__always)
    static func narrow(_ units: UnsafePointer<UInt16>, _ count: Int, to bytes: UnsafeMutablePointer<UInt8>) {
        for index in 0..<count { bytes[index] = UInt8(truncatingIfNeeded: units[index]) }
    }

    /// Writes ASCII as code units.
    @inline(__always)
    static func widen(_ bytes: UnsafePointer<UInt8>, _ count: Int, to units: UnsafeMutablePointer<UInt16>) {
        for index in 0..<count { units[index] = UInt16(bytes[index]) }
    }

    /// Writes the code units of well-formed UTF-8, which are at most as many as its bytes. Returns how many.
    static func transcode(_ bytes: UnsafeBufferPointer<UInt8>, to units: UnsafeMutablePointer<UInt16>) -> Int
    {
        var count = 0
        var index = 0
        while index < bytes.count {
            let first = UInt32(bytes[index])
            if first < 0x80 {
                units[count] = UInt16(first)
                index += 1
            } else if first < 0xE0 {
                units[count] = UInt16((first & 0x1F) << 6 | UInt32(bytes[index + 1]) & 0x3F)
                index += 2
            } else {
                let low = (UInt32(bytes[index + 1]) & 0x3F) << 6 | UInt32(bytes[index + 2]) & 0x3F
                if first < 0xF0 {
                    units[count] = UInt16((first & 0x0F) << 12 | low)
                    index += 3
                } else {
                    let value = ((first & 0x07) << 18 | low << 6 | UInt32(bytes[index + 3]) & 0x3F) - 0x10000
                    units[count] = UInt16(0xD800 + value >> 10)
                    units[count + 1] = UInt16(0xDC00 + value & 0x3FF)
                    count += 1
                    index += 4
                }
            }
            count += 1
        }
        return count
    }

    /// Use at a scalar-string boundary. Each unpaired surrogate becomes U+FFFD.
    public var text: String {
        switch storage {
        case .packed(let w0, let w1, let w2, let len):
            return PackedASCII.unpackString(word0: w0, word1: Self.secondWord(w1, w2), length: len.rawValue)
        case .narrow(let text, let lo, let hi):
            let count = Self.longCount(lo, hi)
            return String(unsafeUninitializedCapacity: count) { bytes in
                bytes.baseAddress.unsafelyUnwrapped.update(from: text.bytes, count: count)
                return count
            }
        case .wide(let text, let lo, let hi): return Self.string(text.units, Self.longCount(lo, hi))
        case .short: return withView { Self.string($0.wide.unsafelyUnwrapped, $0.count) }
        case .empty: return ""
        }
    }

    private static func string(_ units: UnsafePointer<UInt16>, _ count: Int) -> String {
        // The size as UTF-8. A pair of surrogates takes four bytes, and a replacement character three.
        var size = 0
        var index = 0
        while index < count {
            let unit = units[index]
            index += 1
            if unit < 0x80 {
                size += 1
            } else if unit < 0x800 {
                size += 2
            } else if unit & 0xFC00 == 0xD800, index < count, units[index] & 0xFC00 == 0xDC00 {
                size += 4
                index += 1
            } else {
                size += 3
            }
        }
        return String(unsafeUninitializedCapacity: size) { bytes in
            var written = 0
            var index = 0
            func write(_ value: UInt32) {
                bytes[written] = UInt8(truncatingIfNeeded: value)
                written += 1
            }
            while index < count {
                var value = UInt32(units[index])
                index += 1
                if value < 0x80 {
                    write(value)
                    continue
                }
                if value & 0xFC00 == 0xD800, index < count, units[index] & 0xFC00 == 0xDC00 {
                    value = 0x10000 + ((value & 0x3FF) << 10 | UInt32(units[index]) & 0x3FF)
                    index += 1
                    write(0xF0 | value >> 18)
                    write(0x80 | value >> 12 & 0x3F)
                } else if value >= 0x800 {
                    if value & 0xF800 == 0xD800 { value = 0xFFFD }
                    write(0xE0 | value >> 12)
                }
                write(value < 0x800 ? 0xC0 | value >> 6 : 0x80 | value >> 6 & 0x3F)
                write(0x80 | value & 0x3F)
            }
            return written
        }
    }

    public var description: String { text }

    /// Calls `body` with the UTF-8 of `text`.
    func withUTF8<Result>(_ body: (UnsafeBufferPointer<UInt8>) throws -> Result) rethrows -> Result {
        if !isASCII {
            var text = text
            return try text.withUTF8(body)
        }
        return try withView { try body(UnsafeBufferPointer(start: $0.narrow, count: $0.count)) }
    }

    /// The code units of a string that is not stored in its value, which keep their address as long as a copy of the string
    /// lives.
    @inline(__always)
    var stableView: JSTextView {
        switch storage {
        case .narrow(let text, let lo, let hi): return JSTextView(narrow: text.bytes, Self.longCount(lo, hi))
        case .wide(let text, let lo, let hi): return JSTextView(wide: text.units, Self.longCount(lo, hi))
        case .empty, .packed, .short: return JSTextView(UnsafeBufferPointer<UInt8>(start: nil, count: 0))
        }
    }

    @inline(__always)
    var isASCII: Bool {
        switch storage {
        case .wide, .short: false
        case .packed, .narrow, .empty: true
        }
    }

    /// Whether the strings are copies of the same one. False for some that are.
    @inline(__always)
    func isCopy(of other: JSString) -> Bool {
        switch (storage, other.storage) {
        case (.narrow(let left, let alo, let ahi), .narrow(let right, let blo, let bhi)),
            (.wide(let left, let alo, let ahi), .wide(let right, let blo, let bhi)):
            left === right && alo == blo && ahi == bhi
        default: false
        }
    }

    var asciiText: String? { isASCII ? text : nil }

    @inline(__always)
    var packedWords: (word0: UInt64, word1: UInt64, length: UInt8)? {
        if case .packed(let w0, let w1, let w2, let len) = storage {
            return (w0, Self.secondWord(w1, w2), len.rawValue)
        }
        return nil
    }

    /// The code units of a string that is stored in its value: a byte or two for each, the first one lowest.
    @inline(__always)
    var inlineWords: (word0: UInt64, word1: UInt64, length: UInt8, isWide: Bool)? {
        switch storage {
        case .packed(let w0, let w1, let w2, let len): (w0, Self.secondWord(w1, w2), len.rawValue, false)
        case .short(let w0, let w1, _, let len): (w0, UInt64(w1), len.rawValue, true)
        case .narrow, .wide, .empty: nil
        }
    }

    public var isWellFormed: Bool {
        withView { view in
            guard let units = view.wide else { return true }
            return Self.isWellFormed(units, view.count)
        }
    }

    private static func isWellFormed(_ units: UnsafePointer<UInt16>, _ count: Int) -> Bool {
        var index = 0
        while index < count {
            let unit = units[index]
            index += 1
            guard unit & 0xF800 == 0xD800 else { continue }
            guard unit & 0xFC00 == 0xD800, index < count, units[index] & 0xFC00 == 0xDC00 else {
                return false
            }
            index += 1
        }
        return true
    }

    public var utf16: [UInt16] {
        withView { view in
            [UInt16](unsafeUninitializedCapacity: view.count) { units, count in
                count = view.count
                guard let start = units.baseAddress, count > 0 else { return }
                if let narrow = view.narrow {
                    Self.widen(narrow, count, to: start)
                } else if let wide = view.wide {
                    start.initialize(from: wide, count: count)
                }
            }
        }
    }

    /// Iterating a string by code point combines pairs and retains lone surrogates.
    var codePoints: [UInt32] {
        withView { view in
            var result: [UInt32] = []
            result.reserveCapacity(view.count)
            var index = 0
            while index < view.count {
                let (value, length) = view.codePoint(at: index)
                result.append(value)
                index += length
            }
            return result
        }
    }

    /// The number of code units.
    @inline(__always)
    var length: Int {
        switch storage {
        case .narrow(_, let lo, let hi), .wide(_, let lo, let hi): Self.longCount(lo, hi)
        case .packed(_, _, _, let len): Int(len.rawValue)
        case .short(_, _, _, let len): Int(len.rawValue)
        case .empty: 0
        }
    }

    @inline(__always)
    var isEmpty: Bool {
        if case .empty = storage { return true }
        return false
    }

    /// The memory that the characters need.
    @inline(__always)
    var byteCount: Int {
        switch storage {
        case .narrow(_, let lo, let hi): Self.longCount(lo, hi)
        case .wide(_, let lo, let hi): Self.longCount(lo, hi) &* 2
        case .packed(_, _, _, let len): Int(len.rawValue)
        case .short(_, _, _, let len): Int(len.rawValue) &* 2
        case .empty: 0
        }
    }

    @inline(__always)
    func codeUnit(at index: Int) -> UInt16? {
        switch storage {
        case .packed(let w0, let w1, let w2, let len):
            guard UInt(bitPattern: index) < UInt(len.rawValue) else { return nil }
            let word = index < 8 ? w0 : Self.secondWord(w1, w2)
            return UInt16(UInt8(truncatingIfNeeded: word &>> UInt64((index & 7) &* 8)))
        case .narrow(let text, let lo, let hi):
            guard UInt(bitPattern: index) < UInt(bitPattern: Self.longCount(lo, hi)) else { return nil }
            return UInt16(text.bytes[index])
        case .wide(let text, let lo, let hi):
            guard UInt(bitPattern: index) < UInt(bitPattern: Self.longCount(lo, hi)) else { return nil }
            return text.units[index]
        case .short(let w0, let w1, _, let len):
            guard UInt(bitPattern: index) < UInt(len.rawValue) else { return nil }
            let word = index < 4 ? w0 : UInt64(w1)
            return UInt16(truncatingIfNeeded: word &>> UInt64((index & 3) &* 16))
        case .empty: return nil
        }
    }

    /// The code point that starts at an index.
    @inline(__always)
    func codePoint(at index: Int) -> UInt32? {
        guard let unit = codeUnit(at: index) else { return nil }
        guard unit & 0xFC00 == 0xD800, let next = codeUnit(at: index &+ 1), next & 0xFC00 == 0xDC00 else {
            return UInt32(unit)
        }
        return 0x10000 + ((UInt32(unit) & 0x3FF) << 10 | UInt32(next) & 0x3FF)
    }

    @inline(__always)
    func character(at index: Int) -> JSString? { codeUnit(at: index).map { JSString(unit: $0) } }

    /// The character of one or two code units at an index, which moves behind it. Nil at the end.
    @inline(__always)
    func character(startingAt index: inout Int) -> JSString? {
        guard let unit = codeUnit(at: index) else { return nil }
        index += 1
        if unit & 0xFC00 == 0xD800, let next = codeUnit(at: index), next & 0xFC00 == 0xDC00 {
            index += 1
            return JSString(storage: .short(UInt64(unit) | UInt64(next) << 16, 0, 0, .l2))
        }
        return JSString(unit: unit)
    }

    /// The code units between two indexes, of which the first is not behind the second.
    @inline(__always)
    func substring(_ start: Int, _ end: Int) -> JSString {
        if start == end { return JSString(storage: .empty) }
        if case .packed(let word0, let w1, let w2, _) = storage {
            let count = end - start
            let word1 = Self.secondWord(w1, w2)
            let bits = (UInt128(word1) << 64 | UInt128(word0)) &>> UInt128(truncatingIfNeeded: start * 8)
            let kept = bits & UInt128.max &>> UInt128(truncatingIfNeeded: (16 - count) * 8)
            return JSString(
                storage: Self.makePacked(
                    UInt64(truncatingIfNeeded: kept),
                    UInt64(truncatingIfNeeded: kept &>> 64),
                    count
                )
            )
        }
        return longSubstring(start, end)
    }

    private func longSubstring(_ start: Int, _ end: Int) -> JSString {
        if start == 0, end == length { return self }
        return withView { $0.substring(start, end) }
    }

    /// Apply scalar algorithms to each well-formed run. A lone surrogate
    /// separates runs and survives normalization and case conversion.
    func mapUnicode(_ transform: (String) throws -> String) rethrows -> JSString {
        if isWellFormed { return Self(try transform(text)) }
        var result = JSTextBuffer()
        try forEachRun {
            result.append(contentsOf: JSString(try transform($0)))
        } unpaired: {
            result.appendCodePoint(UInt32($0))
        }
        return result.string
    }

    func forEachRun(
        _ unicode: (String) throws -> Void,
        unpaired: (UInt16) throws -> Void
    ) rethrows {
        try withView { view in
            guard let units = view.wide else { return try unicode(text) }
            try Self.forEachRun(units, view.count, unicode, unpaired: unpaired)
        }
    }

    private static func forEachRun(
        _ units: UnsafePointer<UInt16>,
        _ count: Int,
        _ unicode: (String) throws -> Void,
        unpaired: (UInt16) throws -> Void
    ) rethrows {
        var start = 0
        var i = 0
        while i < count {
            let unit = units[i]
            if UTF16.isLeadSurrogate(unit), i + 1 < count, UTF16.isTrailSurrogate(units[i + 1]) {
                i += 2
                continue
            }
            if UTF16.isLeadSurrogate(unit) || UTF16.isTrailSurrogate(unit) {
                if start < i { try unicode(Self.string(units + start, i - start)) }
                try unpaired(unit)
                start = i + 1
            }
            i += 1
        }
        if start < i { try unicode(Self.string(units + start, i - start)) }
    }

    typealias Builder = JSTextBuffer

    @inline(__always)
    static func + (left: Self, right: Self) -> Self {
        if case .packed(let aw0, let aw1, let aw2, let al) = left.storage,
            case .packed(let bw0, let bw1, let bw2, let bl) = right.storage,
            Int(al.rawValue) + Int(bl.rawValue) <= Self.maxInlineASCII
        {
            let rightHigh = Self.secondWord(bw1, bw2)
            let leftHigh = Self.secondWord(aw1, aw2)
            let moved =
                (UInt128(rightHigh) << 64 | UInt128(bw0))
                &<< UInt128(truncatingIfNeeded: Int(al.rawValue) * 8)
            return Self(
                storage: Self.makePacked(
                    aw0 | UInt64(truncatingIfNeeded: moved),
                    leftHigh | UInt64(truncatingIfNeeded: moved &>> 64),
                    Int(al.rawValue) + Int(bl.rawValue)
                )
            )
        }
        return joined(left, right)
    }

    @inline(never)
    private static func joined(_ left: Self, _ right: Self) -> Self {
        // A loop that adds short ASCII to a long ASCII text writes the bytes of the value in place.
        if case .narrow(let text, let lo, let hi) = left.storage,
            case .packed(let w0, let w1, let w2, let len) = right.storage
        {
            let start = Self.longCount(lo, hi)
            let added = Int(len.rawValue)
            let storage = text.extended(from: start, by: added)
            storeBytes(w0, secondWord(w1, w2), added, to: storage.bytes + start)
            return Self(storage: Self.makeNarrow(storage, start + added))
        }
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        let count = left.length + right.length
        return right.withView { added in
            if case .narrow(let text, let lo, let hi) = left.storage, let narrow = added.narrow {
                let start = Self.longCount(lo, hi)
                let storage = text.extended(from: start, by: added.count)
                (storage.bytes + start).update(from: narrow, count: added.count)
                return Self(storage: Self.makeNarrow(storage, count))
            }
            if case .wide(let text, let lo, let hi) = left.storage {
                let start = Self.longCount(lo, hi)
                let storage = text.extended(from: start * 2, by: added.count * 2)
                added.copy(to: storage.units + start)
                return Self(storage: Self.makeWide(storage, count))
            }
            return left.withView { first in
                if let narrow = first.narrow, let more = added.narrow {
                    let storage = JSTextStorage.make(count: count, capacity: count, grows: true)
                    storage.bytes.update(from: narrow, count: first.count)
                    (storage.bytes + first.count).update(from: more, count: added.count)
                    return Self(storage: Self.makeNarrow(storage, count))
                }
                if count <= Self.maxInlineUTF16 {
                    return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: Self.maxInlineUTF16) {
                        units in
                        let units = units.baseAddress.unsafelyUnwrapped
                        first.copy(to: units)
                        added.copy(to: units + first.count)
                        return Self(storage: short(units, count))
                    }
                }
                let storage = JSTextStorage.make(count: count * 2, capacity: count * 2, grows: true)
                first.copy(to: storage.units)
                added.copy(to: storage.units + first.count)
                return Self(storage: Self.makeWide(storage, count))
            }
        }
    }

    /// Writes the characters of an ASCII text.
    @inline(__always)
    private static func copyASCII(_ text: Self, to target: UnsafeMutablePointer<UInt8>) {
        switch text.storage {
        case .packed(let w0, let w1, let w2, let len):
            storeBytes(w0, secondWord(w1, w2), Int(len.rawValue), to: target)
        case .narrow(let storage, let lo, let hi):
            target.update(from: storage.bytes, count: longCount(lo, hi))
        case .short, .wide, .empty: break
        }
    }

    /// Writes the first `count` of up to 16 bytes, the first one lowest, without a call.
    @inline(__always)
    private static func storeBytes(
        _ word0: UInt64,
        _ word1: UInt64,
        _ count: Int,
        to target: UnsafeMutablePointer<UInt8>
    ) {
        var index = 0
        while index < count {
            let word = index < 8 ? word0 : word1
            target[index] = UInt8(truncatingIfNeeded: word &>> UInt64((index & 7) &* 8))
            index &+= 1
        }
    }

    /// The text with two others behind it, and with room for more if it is not short.
    func appending(_ first: Self, _ second: Self) -> Self {
        let added = first.length + second.length
        let count = length + added
        if count <= Self.maxInlineASCII || !first.isASCII || !second.isASCII { return self + first + second }
        let storage: JSTextStorage
        switch self.storage {
        case .wide, .short: return self + first + second
        case .narrow(let text, let lo, let hi):
            storage = text.extended(from: Self.longCount(lo, hi), by: added)
        case .packed, .empty:
            storage = JSTextStorage.make(count: count, capacity: max(count, 64), grows: true)
            withView { $0.copy(to: storage.bytes) }
        }
        let end = storage.bytes + length
        Self.copyASCII(first, to: end)
        Self.copyASCII(second, to: end + first.length)
        return Self(storage: Self.makeNarrow(storage, count))
    }

    @inline(__always)
    public static func == (lhs: Self, rhs: Self) -> Bool {
        if case .packed(let aw0, let aw1, let aw2, let al) = lhs.storage {
            guard case .packed(let bw0, let bw1, let bw2, let bl) = rhs.storage else { return false }
            return al == bl && aw0 == bw0 && aw1 == bw1 && aw2 == bw2
        }
        return longEqual(lhs, rhs)
    }

    private static func longEqual(_ lhs: Self, _ rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.narrow(let a, let alo, let ahi), .narrow(let b, let blo, let bhi)):
            alo == blo && ahi == bhi && (a === b || memcmp(a.bytes, b.bytes, Self.longCount(alo, ahi)) == 0)
        case (.wide(let a, let alo, let ahi), .wide(let b, let blo, let bhi)):
            alo == blo && ahi == bhi
                && (a === b || memcmp(a.bytes, b.bytes, Self.longCount(alo, ahi) * 2) == 0)
        case (.short(let a0, let a1, _, let count), .short(let b0, let b1, _, let other)):
            count == other && a0 == b0 && a1 == b1
        case (.empty, .empty): true
        default: false
        }
    }

    /// The hash of the string as the key of a collection.
    var keyHash: UInt32 {
        switch storage {
        case .packed(let w0, let w1, let w2, let len):
            JSValueKey.mix(w0 ^ UInt64(len.rawValue) << 56, Self.secondWord(w1, w2) ^ 0x8EBC_6AF0_9C88_C6E3)
        case .short(let w0, let w1, _, let len):
            JSValueKey.mix(w0 ^ UInt64(len.rawValue) << 56, UInt64(w1) ^ 0x8EBC_6AF0_9C88_C6E3)
        case .narrow(let text, let lo, let hi): Self.keyHash(text.bytes, Self.longCount(lo, hi))
        case .wide(let text, let lo, let hi): Self.keyHash(text.bytes, Self.longCount(lo, hi) * 2)
        case .empty: 6
        }
    }

    /// Whether every character is ASCII.
    var isNarrow: Bool {
        switch storage {
        case .packed, .narrow, .empty: true
        case .short, .wide: false
        }
    }

    /// The first characters in a number: eight bytes of ASCII texts, or four code units. Of two texts with
    /// different numbers, the one with the lower number comes first.
    func orderPrefix(narrow: Bool) -> UInt64 {
        withView { view in
            var prefix: UInt64 = 0
            if narrow, let bytes = view.narrow {
                if view.count >= 8 {
                    return UInt64(bigEndian: UnsafeRawPointer(bytes).loadUnaligned(as: UInt64.self))
                }
                for index in 0..<8 { prefix = prefix << 8 | (index < view.count ? UInt64(bytes[index]) : 0) }
                return prefix
            }
            for index in 0..<4 { prefix = prefix << 16 | (index < view.count ? UInt64(view[index]) : 0) }
            return prefix
        }
    }

    private static func keyHash(_ bytes: UnsafeMutablePointer<UInt8>, _ count: Int) -> UInt32 {
        let start = UnsafeRawPointer(bytes)
        // A long string has at least 14 bytes (narrow >= 14 ASCII, wide >= 7 UTF-16 code units).
        if count < 16 {
            let hash = UInt64(count)
            let first = start.loadUnaligned(as: UInt64.self)
            let second = start.loadUnaligned(fromByteOffset: count - 8, as: UInt64.self)
            let product = (first ^ hash ^ 0xA076_1D64_78BD_642F).multipliedFullWidth(
                by: second ^ hash &+ 0xE703_7ED1_A0B4_28DB
            )
            return JSValueKey.mix(product.high ^ product.low)
        }
        var hash = UInt64(count)
        var offset = 0
        while offset < count - 16 {
            hash = mix(hash, start, offset)
            offset += 16
        }
        hash = mix(hash, start, count - 16)
        return JSValueKey.mix(hash)
    }

    @inline(__always)
    private static func mix(_ hash: UInt64, _ start: UnsafeRawPointer, _ offset: Int) -> UInt64 {
        let first = start.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
        let second = start.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)
        let product = (first ^ hash ^ 0xA076_1D64_78BD_642F).multipliedFullWidth(
            by: second ^ hash &+ 0xE703_7ED1_A0B4_28DB
        )
        return product.high ^ product.low
    }

    public func hash(into hasher: inout Hasher) {
        switch storage {
        case .packed(let w0, let w1, let w2, let len):
            hasher.combine(w0)
            hasher.combine(Self.secondWord(w1, w2))
            hasher.combine(len.rawValue)
        case .short(let w0, let w1, _, let len):
            hasher.combine(w0)
            hasher.combine(UInt64(w1))
            hasher.combine(len.rawValue)
        case .narrow(let text, let lo, let hi):
            hasher.combine(bytes: UnsafeRawBufferPointer(start: text.bytes, count: Self.longCount(lo, hi)))
        case .wide(let text, let lo, let hi):
            hasher.combine(
                bytes: UnsafeRawBufferPointer(start: text.bytes, count: Self.longCount(lo, hi) * 2)
            )
        case .empty: hasher.combine(0 as UInt8)
        }
    }
}

extension Dictionary where Key == JSString {
    subscript(_ name: String) -> Value? {
        get { self[JSString(name)] }
        set { self[JSString(name)] = newValue }
    }
}

extension JSString: FastStringKey {
    @inline(__always)
    var fastKeyHash: UInt32 { keyHash }

    @inline(__always)
    var packedASCII: PackedASCII? {
        switch storage {
        case .packed(let w0, let w1, let w2, let len):
            return PackedASCII(word0: w0, word1: Self.secondWord(w1, w2), length: len.rawValue, state: 1)
        case .narrow(let text, let lo, let hi) where hi == 0 && lo <= 16:
            let count = Int(lo)
            let words = Self.words(text.bytes, count)
            return PackedASCII(word0: words.0, word1: words.1, length: UInt8(count), state: 1)
        default:
            return nil
        }
    }

    @inline(__always)
    static func unpackPackedASCII(_ packed: PackedASCII) -> JSString {
        let count = Int(packed.length)
        if count == 0 { return JSString(storage: .empty) }
        if count <= Self.maxInlineASCII {
            return JSString(storage: Self.makePacked(packed.word0, packed.word1, count))
        }
        var words = (packed.word0.littleEndian, packed.word1.littleEndian)
        return withUnsafeBytes(of: &words) { bytes in
            let start = bytes.baseAddress.unsafelyUnwrapped.assumingMemoryBound(to: UInt8.self)
            return JSString(storage: Self.makeNarrow(Self.copy(start, count), count))
        }
    }
}
