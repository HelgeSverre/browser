import Foundation

/// An ECMAScript string, which is a sequence of UTF-16 code units. The value takes 24 bytes and finds its
/// length and each code unit in constant time.
///
/// The same text always has the same form:
/// - Up to 16 characters of ASCII are `packed` into the value.
/// - Longer ASCII is `narrow`, with a byte for each character.
/// - Up to 8 code units of which one is not ASCII are `short`, also in the value.
/// - A longer string with such a character is `wide`, with its code units. Surrogates may be unpaired.
public struct JSString: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    // The characters of a storage that a string can see never change.
    private enum Storage: @unchecked Sendable {
        case packed(UInt64, UInt64, UInt8)
        case short(UInt64, UInt64, UInt8)
        /// The storage and the number of code units.
        case narrow(JSTextStorage, Int)
        case wide(JSTextStorage, Int)
        case empty
    }

    private let storage: Storage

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
        if count <= 16 {
            let words = Self.words(start, count)
            if (words.0 | words.1) & 0x8080_8080_8080_8080 == 0 {
                storage = .packed(words.0, words.1, UInt8(count))
                return
            }
        } else if Self.isASCII(bytes) {
            storage = .narrow(Self.copy(start, count), count)
            return
        }
        // A character of four bytes has two code units, and every other one has one.
        var length = 0
        for byte in bytes { length += (byte & 0xC0 != 0x80 ? 1 : 0) + (byte >= 0xF0 ? 1 : 0) }
        if length <= 8 {
            storage = withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 8) { units in
                let units = units.baseAddress.unsafelyUnwrapped
                _ = Self.transcode(bytes, to: units)
                return Self.short(units, length)
            }
            return
        }
        let copy = JSTextStorage.make(count: length * 2, capacity: length * 2)
        _ = Self.transcode(bytes, to: copy.units)
        storage = .wide(copy, length)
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
        if count <= 16 {
            let words = Self.words(start, count)
            storage = .packed(words.0, words.1, UInt8(count))
        } else {
            storage = .narrow(Self.copy(start, count), count)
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
            if count <= 8 {
                storage = Self.short(start, count)
                return
            }
            let copy = JSTextStorage.make(count: count * 2, capacity: count * 2)
            copy.units.update(from: start, count: count)
            storage = .wide(copy, count)
        } else if count > 16 {
            let copy = JSTextStorage.make(count: count, capacity: count)
            Self.narrow(start, count, to: copy.bytes)
            storage = .narrow(copy, count)
        } else {
            var words: (UInt64, UInt64) = (0, 0)
            for index in 0..<min(count, 8) { words.0 |= UInt64(units[index]) &<< UInt64(index * 8) }
            for index in min(count, 8)..<count { words.1 |= UInt64(units[index]) &<< UInt64((index - 8) * 8) }
            storage = .packed(words.0, words.1, UInt8(count))
        }
    }

    /// The storage of 1 to 8 code units, the first one lowest.
    @inline(__always)
    private static func short(_ units: UnsafePointer<UInt16>, _ count: Int) -> Storage {
        let bytes = UnsafeRawPointer(units).assumingMemoryBound(to: UInt8.self)
        let words = words(bytes, count * 2)
        return .short(words.0, words.1, UInt8(count))
    }

    /// The string of one code unit.
    @inline(__always)
    init(unit: UInt16) {
        if unit < 0x80 {
            storage = .packed(UInt64(unit), 0, 1)
        } else {
            storage = .short(UInt64(unit), 0, 1)
        }
    }

    /// A string whose `count` characters are in a storage. There are more than 16, or one is not ASCII.
    init(_ text: JSTextStorage, count: Int, isWide: Bool) {
        if isWide {
            storage = count <= 8 ? Self.short(text.units, count) : .wide(text, count)
        } else {
            storage = .narrow(text, count)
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
        case .packed(let w0, let w1, let len):
            return PackedASCII.unpackString(word0: w0, word1: w1, length: len)
        case .narrow(let text, let count):
            return String(unsafeUninitializedCapacity: count) { bytes in
                bytes.baseAddress.unsafelyUnwrapped.update(from: text.bytes, count: count)
                return count
            }
        case .wide(let text, let count): return Self.string(text.units, count)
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
        case .narrow(let text, let count): return JSTextView(narrow: text.bytes, count)
        case .wide(let text, let count): return JSTextView(wide: text.units, count)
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
        case (.narrow(let left, let a), .narrow(let right, let b)),
            (.wide(let left, let a), .wide(let right, let b)):
            left === right && a == b
        default: false
        }
    }

    var asciiText: String? { isASCII ? text : nil }

    @inline(__always)
    var packedWords: (word0: UInt64, word1: UInt64, length: UInt8)? {
        if case .packed(let w0, let w1, let len) = storage { return (w0, w1, len) }
        return nil
    }

    /// The code units of a string that is stored in its value: a byte or two for each, the first one lowest.
    @inline(__always)
    var inlineWords: (word0: UInt64, word1: UInt64, length: UInt8, isWide: Bool)? {
        switch storage {
        case .packed(let w0, let w1, let len): (w0, w1, len, false)
        case .short(let w0, let w1, let len): (w0, w1, len, true)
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
        case .packed(_, _, let len), .short(_, _, let len): Int(len)
        case .narrow(_, let count), .wide(_, let count): count
        case .empty: 0
        }
    }

    @inline(__always)
    var isEmpty: Bool {
        if case .empty = storage { return true }
        return false
    }

    /// The memory that the characters need.
    var byteCount: Int { isASCII ? length : length * 2 }

    @inline(__always)
    func codeUnit(at index: Int) -> UInt16? {
        switch storage {
        case .packed(let w0, let w1, let len):
            guard UInt(bitPattern: index) < UInt(len) else { return nil }
            return UInt16(UInt8(truncatingIfNeeded: (index < 8 ? w0 : w1) &>> UInt64((index & 7) &* 8)))
        case .narrow(let text, let count):
            guard UInt(bitPattern: index) < UInt(bitPattern: count) else { return nil }
            return UInt16(text.bytes[index])
        case .wide(let text, let count):
            guard UInt(bitPattern: index) < UInt(bitPattern: count) else { return nil }
            return text.units[index]
        case .short(let w0, let w1, let len):
            guard UInt(bitPattern: index) < UInt(len) else { return nil }
            return UInt16(truncatingIfNeeded: (index < 4 ? w0 : w1) &>> UInt64((index & 3) &* 16))
        case .empty: return nil
        }
    }

    /// The code point that starts at an index.
    func codePoint(at index: Int) -> UInt32? {
        guard index >= 0, index < length else { return nil }
        return withView { $0.codePoint(at: index).value }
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
            return JSString(storage: .short(UInt64(unit) | UInt64(next) << 16, 0, 2))
        }
        return JSString(unit: unit)
    }

    /// The code units between two indexes, of which the first is not behind the second.
    @inline(__always)
    func substring(_ start: Int, _ end: Int) -> JSString {
        if start == end { return JSString(storage: .empty) }
        if case .packed(let word0, let word1, _) = storage {
            let count = end - start
            let bits = (UInt128(word1) << 64 | UInt128(word0)) &>> UInt128(truncatingIfNeeded: start * 8)
            let kept = bits & UInt128.max &>> UInt128(truncatingIfNeeded: (16 - count) * 8)
            return JSString(
                storage: .packed(
                    UInt64(truncatingIfNeeded: kept),
                    UInt64(truncatingIfNeeded: kept &>> 64),
                    UInt8(count)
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
        if case .packed(let aw0, let aw1, let al) = left.storage,
            case .packed(let bw0, let bw1, let bl) = right.storage, al + bl <= 16
        {
            let moved = (UInt128(bw1) << 64 | UInt128(bw0)) &<< UInt128(truncatingIfNeeded: Int(al) * 8)
            return Self(
                storage: .packed(
                    aw0 | UInt64(truncatingIfNeeded: moved),
                    aw1 | UInt64(truncatingIfNeeded: moved &>> 64),
                    al + bl
                )
            )
        }
        return joined(left, right)
    }

    @inline(never)
    private static func joined(_ left: Self, _ right: Self) -> Self {
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        let count = left.length + right.length
        return right.withView { added in
            if case .narrow(let text, let start) = left.storage, let narrow = added.narrow {
                let storage = text.extended(from: start, by: added.count)
                (storage.bytes + start).update(from: narrow, count: added.count)
                return Self(storage: .narrow(storage, count))
            }
            if case .wide(let text, let start) = left.storage {
                let storage = text.extended(from: start * 2, by: added.count * 2)
                added.copy(to: storage.units + start)
                return Self(storage: .wide(storage, count))
            }
            return left.withView { first in
                if let narrow = first.narrow, let more = added.narrow {
                    let storage = JSTextStorage.make(count: count, capacity: count, grows: true)
                    storage.bytes.update(from: narrow, count: first.count)
                    (storage.bytes + first.count).update(from: more, count: added.count)
                    return Self(storage: .narrow(storage, count))
                }
                if count <= 8 {
                    return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 8) { units in
                        let units = units.baseAddress.unsafelyUnwrapped
                        first.copy(to: units)
                        added.copy(to: units + first.count)
                        return Self(storage: short(units, count))
                    }
                }
                let storage = JSTextStorage.make(count: count * 2, capacity: count * 2, grows: true)
                first.copy(to: storage.units)
                added.copy(to: storage.units + first.count)
                return Self(storage: .wide(storage, count))
            }
        }
    }

    /// The text with two others behind it, and with room for more if it is not short.
    func appending(_ first: Self, _ second: Self) -> Self {
        let added = first.length + second.length
        let count = length + added
        if count <= 16 || !first.isASCII || !second.isASCII { return self + first + second }
        let storage: JSTextStorage
        switch self.storage {
        case .wide, .short: return self + first + second
        case .narrow(let text, let start): storage = text.extended(from: start, by: added)
        case .packed, .empty:
            storage = JSTextStorage.make(count: count, capacity: max(count, 64), grows: true)
            withView { $0.copy(to: storage.bytes) }
        }
        var end = storage.bytes + length
        for part in [first, second] {
            part.withView { $0.copy(to: end) }
            end += part.length
        }
        return Self(storage: .narrow(storage, count))
    }

    @inline(__always)
    public static func == (lhs: Self, rhs: Self) -> Bool {
        if case .packed(let aw0, let aw1, let al) = lhs.storage {
            guard case .packed(let bw0, let bw1, let bl) = rhs.storage else { return false }
            return al == bl && aw0 == bw0 && aw1 == bw1
        }
        return longEqual(lhs, rhs)
    }

    private static func longEqual(_ lhs: Self, _ rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.narrow(let a, let count), .narrow(let b, let other)):
            count == other && (a === b || memcmp(a.bytes, b.bytes, count) == 0)
        case (.wide(let a, let count), .wide(let b, let other)):
            count == other && (a === b || memcmp(a.bytes, b.bytes, count * 2) == 0)
        case (.short(let a0, let a1, let count), .short(let b0, let b1, let other)):
            count == other && a0 == b0 && a1 == b1
        case (.empty, .empty): true
        default: false
        }
    }

    /// The hash of the string as the key of a collection.
    var keyHash: UInt32 {
        switch storage {
        case .packed(let w0, let w1, let len), .short(let w0, let w1, let len):
            JSValueKey.mix(w0 ^ UInt64(len) << 56, w1 ^ 0x8EBC_6AF0_9C88_C6E3)
        case .narrow(let text, let count): Self.keyHash(text.bytes, count)
        case .wide(let text, let count): Self.keyHash(text.bytes, count * 2)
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
        // A long string has more than 16 bytes. The last 16 can be read twice.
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
        case .packed(let w0, let w1, let len), .short(let w0, let w1, let len):
            hasher.combine(w0)
            hasher.combine(w1)
            hasher.combine(len)
        case .narrow(let text, let count):
            hasher.combine(bytes: UnsafeRawBufferPointer(start: text.bytes, count: count))
        case .wide(let text, let count):
            hasher.combine(bytes: UnsafeRawBufferPointer(start: text.bytes, count: count * 2))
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
    var packedASCII: PackedASCII? {
        if case .packed(let w0, let w1, let len) = storage {
            return PackedASCII(word0: w0, word1: w1, length: len, state: 1)
        }
        return nil
    }

    static func unpackPackedASCII(_ packed: PackedASCII) -> JSString {
        JSString(storage: packed.length == 0 ? .empty : .packed(packed.word0, packed.word1, packed.length))
    }
}
