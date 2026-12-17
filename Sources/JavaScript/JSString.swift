/// ECMAScript strings are sequences of UTF-16 code units. Keep the ordinary
/// Swift String fast path, using raw units only for ill-formed sequences.
public struct JSString: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    private enum Storage: Sendable {
        case unicode(String)
        case unpaired([UInt16])
    }

    private let storage: Storage

    public init(_ text: String) { storage = .unicode(text) }
    public init(stringLiteral text: String) { self.init(text) }

    public init(utf16 units: some Collection<UInt16>) {
        if let text = String(validating: units, as: UTF16.self) {
            storage = .unicode(text)
        } else {
            storage = .unpaired(Array(units))
        }
    }

    /// Use at a scalar-string boundary. Each unpaired surrogate becomes U+FFFD.
    public var text: String {
        switch storage {
        case .unicode(let text): text
        case .unpaired(let units): String(decoding: units, as: UTF16.self)
        }
    }

    public var description: String { text }

    public var isWellFormed: Bool {
        if case .unicode = storage { return true }
        return false
    }

    public var utf16: [UInt16] {
        switch storage {
        case .unicode(let text): Array(text.utf16)
        case .unpaired(let units): units
        }
    }

    /// Iterating a string by code point combines pairs and retains lone surrogates.
    var codePoints: [UInt32] {
        if case .unicode(let text) = storage { return text.unicodeScalars.map(\.value) }
        var points: [UInt32] = []
        forEachRun { text in
            points.append(contentsOf: text.unicodeScalars.lazy.map(\.value))
        } unpaired: { unit in
            points.append(UInt32(unit))
        }
        return points
    }

    var length: Int {
        switch storage {
        case .unicode(let text): text.utf16.count
        case .unpaired(let units): units.count
        }
    }

    var isEmpty: Bool {
        if case .unicode(let text) = storage { return text.isEmpty }
        return false
    }

    var byteCount: Int {
        switch storage {
        case .unicode(let text): text.utf8.count
        case .unpaired(let units): units.count * MemoryLayout<UInt16>.stride
        }
    }

    func codeUnit(at index: Int) -> UInt16? {
        guard index >= 0 else { return nil }
        switch storage {
        case .unicode(let text):
            let units = text.utf16
            guard let position = units.index(units.startIndex, offsetBy: index, limitedBy: units.endIndex),
                position != units.endIndex
            else { return nil }
            return units[position]
        case .unpaired(let units):
            return index < units.count ? units[index] : nil
        }
    }

    func character(at index: Int) -> JSString? {
        codeUnit(at: index).map { JSString(utf16: [$0]) }
    }

    /// Apply scalar algorithms to each well-formed run. A lone surrogate
    /// separates runs and survives normalization and case conversion.
    func mapUnicode(_ transform: (String) throws -> String) rethrows -> JSString {
        if case .unicode(let text) = storage { return Self(try transform(text)) }
        var result: [UInt16] = []
        try forEachRun {
            result.append(contentsOf: try transform($0).utf16)
        } unpaired: {
            result.append($0)
        }
        return Self(utf16: result)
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
            if units == nil, case .unicode(let text) = string.storage {
                scalars.append(contentsOf: text.unicodeScalars)
            } else {
                useCodeUnits()
                units?.append(contentsOf: string.utf16)
            }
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
        if case .unicode(let a) = left.storage, case .unicode(let b) = right.storage {
            return Self(a + b)
        }
        // Concatenation may join a trailing high and a leading low surrogate.
        return Self(utf16: left.utf16 + right.utf16)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.unicode(let a), .unicode(let b)): a.utf8.elementsEqual(b.utf8)
        case (.unpaired(let a), .unpaired(let b)): a == b
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch storage {
        case .unicode(var text): text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        case .unpaired(let units): units.withUnsafeBytes { hasher.combine(bytes: $0) }
        }
    }
}

extension Dictionary where Key == JSString {
    subscript(_ name: String) -> Value? {
        get { self[JSString(name)] }
        set { self[JSString(name)] = newValue }
    }
}
