import Foundation

/// ECMAScript strings are sequences of UTF-16 code units. Keep the ordinary
/// Swift String fast path, splitting short packed ASCII, longer/empty ASCII,
/// and non-ASCII in the enum tag so `JSString` (and therefore `JSValue`) stays
/// 24 bytes wide while preserving O(1) ASCII length, indexing, and packed keys.
///
/// Disjoint partition invariant:
/// - ASCII with `1 <= length <= 16` is always `.packed`.
/// - Empty string (`""`) and ASCII with `length > 16` are always `.ascii`.
/// - Well-formed non-ASCII strings are always `.unicode`.
/// - Strings with unpaired surrogates are always `.unpaired`.
public struct JSString: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    private enum Storage: Sendable {
        case packed(UInt64, UInt64, UInt8)
        case ascii(String)
        case unicode(String)
        case unpaired([UInt16])
    }

    private let storage: Storage

    private init(storage: Storage) {
        self.storage = storage
    }

    public init(_ text: String) {
        let utf8 = text.utf8
        let count = utf8.count
        if count == 0 {
            storage = .ascii(text)
            return
        }
        var ascii = true
        var word0: UInt64 = 0
        var word1: UInt64 = 0
        let scanned = utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            if count <= 16 {
                let base = UnsafeRawPointer(buffer.baseAddress!)
                if count >= 8 {
                    word0 = UInt64(littleEndian: base.loadUnaligned(as: UInt64.self))
                    let remaining = count - 8
                    if remaining == 8 {
                        word1 = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                    } else if remaining > 0 {
                        let offset = base.advanced(by: 8)
                        var value: UInt64 = 0
                        if remaining >= 4 {
                            value = UInt64(UInt32(littleEndian: offset.loadUnaligned(as: UInt32.self)))
                            for index in 4..<remaining {
                                value |= UInt64(buffer[8 + index]) << UInt64(index &* 8)
                            }
                        } else {
                            for index in 0..<remaining {
                                value |= UInt64(buffer[8 + index]) << UInt64(index &* 8)
                            }
                        }
                        word1 = value
                    }
                } else if count >= 4 {
                    word0 = UInt64(UInt32(littleEndian: base.loadUnaligned(as: UInt32.self)))
                    for index in 4..<count {
                        word0 |= UInt64(buffer[index]) << UInt64(index &* 8)
                    }
                } else {
                    for index in 0..<count {
                        word0 |= UInt64(buffer[index]) << UInt64(index &* 8)
                    }
                }
                ascii = (word0 & 0x8080_8080_8080_8080) == 0 && (word1 & 0x8080_8080_8080_8080) == 0
            } else {
                for byte in buffer where byte >= 128 {
                    ascii = false
                    break
                }
            }
            return true
        }
        if scanned != true {
            if count <= 16 {
                var index = 0
                for byte in utf8 {
                    if byte >= 128 {
                        ascii = false
                        break
                    }
                    if index < 8 {
                        word0 |= UInt64(byte) << UInt64(index &* 8)
                    } else {
                        word1 |= UInt64(byte) << UInt64((index - 8) &* 8)
                    }
                    index += 1
                }
            } else {
                for byte in utf8 where byte >= 128 {
                    ascii = false
                    break
                }
            }
        }
        if ascii {
            storage = count <= 16 ? .packed(word0, word1, UInt8(count)) : .ascii(text)
        } else {
            storage = .unicode(text)
        }
    }

    public init(stringLiteral text: String) { self.init(text) }

    /// The ASCII text of at most `capacity` characters that `write` produces.
    init(asciiCapacity capacity: Int, _ write: (inout ASCIIWriter) -> Void) {
        storage = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { buffer in
            var writer = ASCIIWriter(buffer: buffer)
            write(&writer)
            let count = writer.count
            guard count > 0, count <= 16 else {
                return .ascii(String(decoding: writer.written, as: UTF8.self))
            }
            var packed = PackedASCII()
            for index in stride(from: count - 1, through: 0, by: -1) { packed.prepend(buffer[index]) }
            return .packed(packed.word0, packed.word1, packed.length)
        }
    }

    public init(utf16 units: some Collection<UInt16>) {
        // Slices such as capture ranges need their own code-unit buffer
        // only when the code units cannot be represented by a Swift String.
        let count = units.count
        if count == 0 {
            storage = .ascii("")
            return
        }
        if count <= 16 {
            var word0: UInt64 = 0
            var word1: UInt64 = 0
            var ascii = true
            var index = 0
            for unit in units {
                if unit >= 128 {
                    ascii = false
                    break
                }
                if index < 8 {
                    word0 |= UInt64(unit) << UInt64(index &* 8)
                } else {
                    word1 |= UInt64(unit) << UInt64((index - 8) &* 8)
                }
                index += 1
            }
            if ascii {
                storage = .packed(word0, word1, UInt8(count))
                return
            }
        } else if units.allSatisfy({ $0 < 128 }) {
            storage = .ascii(String(decoding: units, as: UTF16.self))
            return
        }
        if let text = String(validating: units, as: UTF16.self) {
            storage = .unicode(text)
        } else {
            storage = .unpaired(Array(units))
        }
    }

    /// Use at a scalar-string boundary. Each unpaired surrogate becomes U+FFFD.
    public var text: String {
        switch storage {
        case .packed(let w0, let w1, let len): PackedASCII.unpackString(word0: w0, word1: w1, length: len)
        case .ascii(let text), .unicode(let text): text
        case .unpaired(let units): String(decoding: units, as: UTF16.self)
        }
    }

    public var description: String { text }

    /// Calls `body` with the UTF-8 of `text`.
    func withUTF8<Result>(_ body: (UnsafeBufferPointer<UInt8>) throws -> Result) rethrows -> Result {
        if case .packed(let word0, let word1, let length) = storage {
            return try withUnsafeBytes(of: (word0.littleEndian, word1.littleEndian)) { bytes in
                try bytes.withMemoryRebound(to: UInt8.self) {
                    try body(UnsafeBufferPointer(rebasing: $0[..<Int(length)]))
                }
            }
        }
        var text = text
        return try text.withUTF8(body)
    }

    var asciiText: String? {
        switch storage {
        case .packed(let w0, let w1, let len): PackedASCII.unpackString(word0: w0, word1: w1, length: len)
        case .ascii(let text): text
        case .unicode, .unpaired: nil
        }
    }

    var packedWords: (word0: UInt64, word1: UInt64, length: UInt8)? {
        if case .packed(let w0, let w1, let len) = storage { return (w0, w1, len) }
        return nil
    }

    public var isWellFormed: Bool {
        if case .unpaired = storage { return false }
        return true
    }

    public var utf16: [UInt16] {
        switch storage {
        case .packed(let w0, let w1, let len):
            var result: [UInt16] = []
            result.reserveCapacity(Int(len))
            for index in 0..<Int(len) {
                let word = index < 8 ? w0 : w1
                result.append(UInt16(UInt8(truncatingIfNeeded: word >> UInt64((index & 7) &* 8))))
            }
            return result
        case .ascii(let text): return text.utf8.map { UInt16($0) }
        case .unicode(let text): return Array(text.utf16)
        case .unpaired(let units): return units
        }
    }

    /// Iterating a string by code point combines pairs and retains lone surrogates.
    var codePoints: [UInt32] {
        switch storage {
        case .packed(let w0, let w1, let len):
            var result: [UInt32] = []
            result.reserveCapacity(Int(len))
            for index in 0..<Int(len) {
                let word = index < 8 ? w0 : w1
                result.append(UInt32(UInt8(truncatingIfNeeded: word >> UInt64((index & 7) &* 8))))
            }
            return result
        case .ascii(let text), .unicode(let text):
            return text.unicodeScalars.map(\.value)
        case .unpaired:
            var points: [UInt32] = []
            forEachRun { text in
                points.append(contentsOf: text.unicodeScalars.lazy.map(\.value))
            } unpaired: { unit in
                points.append(UInt32(unit))
            }
            return points
        }
    }

    var length: Int {
        switch storage {
        case .packed(_, _, let len): Int(len)
        case .ascii(let text): text.utf8.count
        case .unicode(let text): text.utf16.count
        case .unpaired(let units): units.count
        }
    }

    var isEmpty: Bool {
        switch storage {
        case .packed: false
        case .ascii(let text), .unicode(let text): text.isEmpty
        case .unpaired(let units): units.isEmpty
        }
    }

    var byteCount: Int {
        switch storage {
        case .packed(_, _, let len): Int(len)
        case .ascii(let text), .unicode(let text): text.utf8.count
        case .unpaired(let units): units.count * MemoryLayout<UInt16>.stride
        }
    }

    private static let asciiCharacters: [JSString] = (0..<128).map { code in
        JSString(storage: .packed(UInt64(code), 0, 1))
    }

    func codeUnit(at index: Int) -> UInt16? {
        guard index >= 0 else { return nil }
        switch storage {
        case .packed(let w0, let w1, let len):
            guard index < Int(len) else { return nil }
            let word = index < 8 ? w0 : w1
            return UInt16(UInt8(truncatingIfNeeded: word >> UInt64((index & 7) &* 8)))
        case .ascii(let text):
            let bytes = text.utf8
            guard index < bytes.count else { return nil }
            if let byte = bytes.withContiguousStorageIfAvailable({ buffer in buffer[index] }) {
                return UInt16(byte)
            }
            return UInt16(bytes[bytes.index(bytes.startIndex, offsetBy: index)])
        case .unicode(let text):
            let view = text.utf16
            guard let position = view.index(view.startIndex, offsetBy: index, limitedBy: view.endIndex),
                position != view.endIndex
            else { return nil }
            return view[position]
        case .unpaired(let units):
            guard index < units.count else { return nil }
            return units[index]
        }
    }

    /// Whether the string finds a code unit by its index in constant time.
    @inline(__always)
    var isIndexed: Bool {
        if case .unicode = storage { return false }
        return true
    }

    /// The code unit at `index` of a string that is not indexed, if `cache` holds its code units. Nil for
    /// a string that is not held and for an index outside of the string.
    @inline(__always)
    func heldCodeUnit(at index: Int, in cache: borrowing JSCodeUnitCache) -> UInt16? {
        guard case .unicode(let text) = storage else { return nil }
        return cache.heldCodeUnit(of: text, at: index)
    }

    /// The length in code units, which `cache` knows without a walk for the string that it holds.
    @inline(__always)
    func length(in cache: borrowing JSCodeUnitCache) -> Int {
        guard case .unicode(let text) = storage else { return length }
        return cache.heldCount(of: text) ?? text.utf16.count
    }

    func character(at index: Int) -> JSString? {
        guard let unit = codeUnit(at: index) else { return nil }
        return Self.character(unit)
    }

    private static func character(_ unit: UInt16) -> JSString {
        if unit < 128 { return Self.asciiCharacters[Int(unit)] }
        return JSString(utf16: [unit])
    }

    /// The code unit at `index`, found in constant time once `cache` holds this string.
    @inline(__always)
    func codeUnit(at index: Int, cache: inout JSCodeUnitCache) -> UInt16? {
        guard case .unicode(let text) = storage else { return codeUnit(at: index) }
        switch cache.codeUnit(of: text, at: index) {
        case .found(let unit): return unit
        case .outside: return nil
        case .notHeld: return codeUnit(at: index)
        }
    }

    @inline(__always)
    func character(at index: Int, cache: inout JSCodeUnitCache) -> JSString? {
        guard let unit = codeUnit(at: index, cache: &cache) else { return nil }
        return Self.character(unit)
    }

    /// Apply scalar algorithms to each well-formed run. A lone surrogate
    /// separates runs and survives normalization and case conversion.
    func mapUnicode(_ transform: (String) throws -> String) rethrows -> JSString {
        switch storage {
        case .packed(let w0, let w1, let len):
            return Self(try transform(PackedASCII.unpackString(word0: w0, word1: w1, length: len)))
        case .ascii(let text), .unicode(let text):
            return Self(try transform(text))
        case .unpaired:
            var result: [UInt16] = []
            try forEachRun {
                result.append(contentsOf: try transform($0).utf16)
            } unpaired: {
                result.append($0)
            }
            return Self(utf16: result)
        }
    }

    func forEachRun(
        _ unicode: (String) throws -> Void,
        unpaired: (UInt16) throws -> Void
    ) rethrows {
        guard case .unpaired(let units) = storage else { return try unicode(text) }
        var start = 0
        var i = 0
        while i < units.count {
            let unit = units[i]
            if UTF16.isLeadSurrogate(unit), i + 1 < units.count, UTF16.isTrailSurrogate(units[i + 1]) {
                i += 2
                continue
            }
            if UTF16.isLeadSurrogate(unit) || UTF16.isTrailSurrogate(unit) {
                if start < i { try unicode(String(decoding: units[start..<i], as: UTF16.self)) }
                try unpaired(unit)
                start = i + 1
            }
            i += 1
        }
        if start < i { try unicode(String(decoding: units[start..<i], as: UTF16.self)) }
    }

    /// Keep appending scalars until an unpaired surrogate requires raw units.
    /// The complete sequence can pair surrogates across append boundaries.
    struct Builder {
        private var scalars = String.UnicodeScalarView()
        private var units: [UInt16]?

        mutating func append(_ scalar: Unicode.Scalar) {
            if units == nil {
                scalars.append(scalar)
            } else {
                units?.append(contentsOf: scalar.utf16)
            }
        }

        mutating func appendEscape(_ value: UInt32) {
            if let scalar = Unicode.Scalar(value) {
                append(scalar)
            } else {
                useCodeUnits()
                units?.append(UInt16(value))
            }
        }

        mutating func append(contentsOf string: JSString) {
            if units == nil {
                switch string.storage {
                case .packed(let w0, let w1, let len):
                    for index in 0..<Int(len) {
                        let word = index < 8 ? w0 : w1
                        let byte = UInt8(truncatingIfNeeded: word >> UInt64((index & 7) &* 8))
                        scalars.append(Unicode.Scalar(byte))
                    }
                    return
                case .ascii(let text), .unicode(let text):
                    scalars.append(contentsOf: text.unicodeScalars)
                    return
                case .unpaired:
                    break
                }
            }
            useCodeUnits()
            units?.append(contentsOf: string.utf16)
        }

        private mutating func useCodeUnits() {
            guard units == nil else { return }
            units = Array(String(scalars).utf16)
            scalars = String.UnicodeScalarView()
        }

        var byteCount: Int {
            if let units { return units.count * MemoryLayout<UInt16>.stride }
            return String(scalars).utf8.count
        }

        var string: JSString {
            if let units { return JSString(utf16: units) }
            return JSString(String(scalars))
        }
    }

    static func + (left: Self, right: Self) -> Self {
        switch (left.storage, right.storage) {
        case (.packed(let aw0, let aw1, let al), .packed(let bw0, let bw1, let bl)):
            let total = Int(al) + Int(bl)
            if total <= 16 {
                let shift = UInt64(al) &* 8
                var w0 = aw0
                var w1 = aw1
                if al < 8 {
                    w0 |= bw0 << shift
                    if total > 8 {
                        w1 = (bw0 >> (64 - shift)) | (bw1 << shift)
                    }
                } else if al == 8 {
                    w1 = bw0
                } else {
                    w1 |= bw0 << (shift - 64)
                }
                return Self(storage: .packed(w0, w1, UInt8(total)))
            }
            return Self(
                storage: .ascii(
                    PackedASCII.unpackString(word0: aw0, word1: aw1, length: al)
                        + PackedASCII.unpackString(word0: bw0, word1: bw1, length: bl)
                )
            )
        case (.packed(let w0, let w1, let len), .ascii(let b)):
            if b.isEmpty { return left }
            return Self(storage: .ascii(PackedASCII.unpackString(word0: w0, word1: w1, length: len) + b))
        case (.ascii(let a), .packed(let w0, let w1, let len)):
            if a.isEmpty { return right }
            return Self(storage: .ascii(a + PackedASCII.unpackString(word0: w0, word1: w1, length: len)))
        case (.ascii(let a), .ascii(let b)):
            if a.isEmpty { return right }
            if b.isEmpty { return left }
            return Self(storage: .ascii(a + b))
        case (.packed(let w0, let w1, let len), .unicode(let b)):
            return Self(storage: .unicode(PackedASCII.unpackString(word0: w0, word1: w1, length: len) + b))
        case (.unicode(let a), .packed(let w0, let w1, let len)):
            return Self(storage: .unicode(a + PackedASCII.unpackString(word0: w0, word1: w1, length: len)))
        case (.ascii(let a), .unicode(let b)),
            (.unicode(let a), .ascii(let b)),
            (.unicode(let a), .unicode(let b)):
            return Self(storage: .unicode(a + b))
        default:
            // Concatenation may join a trailing high and a leading low surrogate.
            return Self(utf16: left.utf16 + right.utf16)
        }
    }

    private static func utf8Equal(_ a: String, _ b: String) -> Bool {
        let aBytes = a.utf8
        let bBytes = b.utf8
        let count = aBytes.count
        guard count == bBytes.count else { return false }
        if count == 0 { return true }
        if let result = aBytes.withContiguousStorageIfAvailable({ left in
            bBytes.withContiguousStorageIfAvailable { right in
                memcmp(left.baseAddress!, right.baseAddress!, count) == 0
            }
        }), let equal = result {
            return equal
        }
        return aBytes.elementsEqual(bBytes)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.packed(let aw0, let aw1, let al), .packed(let bw0, let bw1, let bl)):
            return al == bl && aw0 == bw0 && aw1 == bw1
        case (.ascii(let a), .ascii(let b)), (.unicode(let a), .unicode(let b)):
            return utf8Equal(a, b)
        case (.unpaired(let a), .unpaired(let b)):
            return a == b
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch storage {
        case .packed(let w0, let w1, let len):
            hasher.combine(w0)
            hasher.combine(w1)
            hasher.combine(len)
        case .ascii(var text), .unicode(var text):
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        case .unpaired(let units):
            units.withUnsafeBytes { hasher.combine(bytes: $0) }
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
        switch storage {
        case .packed(let w0, let w1, let len):
            return PackedASCII(word0: w0, word1: w1, length: len, state: 1)
        case .ascii, .unicode, .unpaired:
            return nil
        }
    }

    static func unpackPackedASCII(_ packed: PackedASCII) -> JSString {
        JSString(storage: .packed(packed.word0, packed.word1, packed.length))
    }
}

/// The UTF-16 code units of the string that a script indexes repeatedly.
///
/// A string that is not ASCII is kept as UTF-8, where finding a code unit takes a walk from
/// the nearest marker that the text keeps. A loop over such a string pays for that walk at
/// every index, so a string that is indexed often enough is transcoded once.
struct JSCodeUnitCache {
    enum Result {
        case found(UInt16)
        /// The index is outside the string.
        case outside
        /// The string is not held, so the caller walks the text.
        case notHeld
    }

    /// Keeps the bytes alive and unchanged, so that their address names the text.
    private var text = ""
    private var bytes: UnsafeRawPointer?
    private var byteCount = 0
    private var units: [UInt16] = []
    /// The text that was indexed last without being held, and how often in a row.
    private var candidate: UnsafeRawPointer?
    private var uses = 0

    @inline(__always)
    mutating func codeUnit(of text: String, at index: Int) -> Result {
        let found = text.utf8.withContiguousStorageIfAvailable { buffer in
            (UnsafeRawPointer(buffer.baseAddress), buffer.count)
        }
        guard let (base, count) = found, let base else { return .notHeld }
        if base == bytes, count == byteCount {
            return index >= 0 && index < units.count ? .found(units[index]) : .outside
        }
        return consider(text, base, count)
    }

    /// Whether `text` is the held string.
    @inline(__always)
    private func holds(_ text: String) -> Bool {
        let found = text.utf8.withContiguousStorageIfAvailable { buffer in
            (UnsafeRawPointer(buffer.baseAddress), buffer.count)
        }
        guard let (base, count) = found, let base else { return false }
        return base == bytes && count == byteCount
    }

    /// The code unit of the held string at `index`. Nil for any other string and outside of the string.
    /// It changes nothing, so a string that is not held comes no closer to being held.
    @inline(__always)
    func heldCodeUnit(of text: String, at index: Int) -> UInt16? {
        guard holds(text), index >= 0, index < units.count else { return nil }
        return units[index]
    }

    /// The number of code units of the held string. Nil for any other string.
    @inline(__always)
    func heldCount(of text: String) -> Int? { holds(text) ? units.count : nil }

    @inline(never)
    private mutating func consider(_ text: String, _ base: UnsafeRawPointer, _ count: Int) -> Result {
        // A short string is stored inside the value, at no address of its own.
        guard count > 15 else { return .notHeld }
        if base == candidate {
            uses += 1
        } else {
            candidate = base
            uses = 1
        }
        // A walk covers up to 64 code units and transcoding covers them all, so transcoding
        // costs no more than the walks so far. A string that is indexed less keeps walking.
        guard uses > count / 32 else { return .notHeld }
        self.text = text
        bytes = base
        byteCount = count
        units = Array(text.utf16)
        candidate = nil
        uses = 0
        return .notHeld
    }

    /// Lets go of the held string.
    mutating func removeAll() { self = JSCodeUnitCache() }
}
