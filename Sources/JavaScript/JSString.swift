import Foundation

/// ECMAScript strings are sequences of UTF-16 code units. Keep the ordinary
/// Swift String fast path, splitting ASCII from non-ASCII in the enum tag so
/// `JSString` (and therefore `JSValue`) stays 24 bytes wide while preserving
/// O(1) ASCII length and indexing.
public struct JSString: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    private enum Storage: Sendable {
        case ascii(String)
        case unicode(String)
        case unpaired([UInt16])
    }

    private let storage: Storage

    private init(storage: Storage) {
        self.storage = storage
    }

    public init(_ text: String) {
        var ascii = true
        let scanned = text.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            for byte in buffer where byte >= 128 {
                ascii = false
                break
            }
            return true
        }
        if scanned != true {
            for byte in text.utf8 where byte >= 128 {
                ascii = false
                break
            }
        }
        storage = ascii ? .ascii(text) : .unicode(text)
    }

    public init(stringLiteral text: String) { self.init(text) }

    public init(utf16 units: some Collection<UInt16>) {
        // Slices such as capture ranges need their own code-unit buffer
        // only when the code units cannot be represented by a Swift String.
        if units.allSatisfy({ $0 < 128 }) {
            storage = .ascii(String(decoding: units, as: UTF16.self))
        } else if let text = String(validating: units, as: UTF16.self) {
            storage = .unicode(text)
        } else {
            storage = .unpaired(Array(units))
        }
    }

    /// Use at a scalar-string boundary. Each unpaired surrogate becomes U+FFFD.
    public var text: String {
        switch storage {
        case .ascii(let text), .unicode(let text): text
        case .unpaired(let units): String(decoding: units, as: UTF16.self)
        }
    }

    public var description: String { text }

    var asciiText: String? {
        if case .ascii(let text) = storage { return text }
        return nil
    }

    public var isWellFormed: Bool {
        if case .unpaired = storage { return false }
        return true
    }

    public var utf16: [UInt16] {
        switch storage {
        case .ascii(let text): text.utf8.map { UInt16($0) }
        case .unicode(let text): Array(text.utf16)
        case .unpaired(let units): units
        }
    }

    /// Iterating a string by code point combines pairs and retains lone surrogates.
    var codePoints: [UInt32] {
        switch storage {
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
        case .ascii(let text): text.utf8.count
        case .unicode(let text): text.utf16.count
        case .unpaired(let units): units.count
        }
    }

    var isEmpty: Bool {
        switch storage {
        case .ascii(let text), .unicode(let text): text.isEmpty
        case .unpaired(let units): units.isEmpty
        }
    }

    var byteCount: Int {
        switch storage {
        case .ascii(let text), .unicode(let text): text.utf8.count
        case .unpaired(let units): units.count * MemoryLayout<UInt16>.stride
        }
    }

    private static let asciiCharacters: [JSString] = (0..<128).map { code in
        JSString(storage: .ascii(String(UnicodeScalar(UInt8(code)))))
    }

    func codeUnit(at index: Int) -> UInt16? {
        guard index >= 0 else { return nil }
        switch storage {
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

    func character(at index: Int) -> JSString? {
        guard let unit = codeUnit(at: index) else { return nil }
        if unit < 128 { return Self.asciiCharacters[Int(unit)] }
        return JSString(utf16: [unit])
    }

    /// Apply scalar algorithms to each well-formed run. A lone surrogate
    /// separates runs and survives normalization and case conversion.
    func mapUnicode(_ transform: (String) throws -> String) rethrows -> JSString {
        switch storage {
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
        case (.ascii(let a), .ascii(let b)):
            return Self(storage: .ascii(a + b))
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
        case .ascii(let text): return text.packedASCII
        case .unicode, .unpaired: return nil
        }
    }

    static func unpackPackedASCII(_ packed: PackedASCII) -> JSString {
        JSString(storage: .ascii(String.unpackPackedASCII(packed)))
    }
}
