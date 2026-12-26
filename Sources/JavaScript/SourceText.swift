/// The UTF-8 of one source, which its functions keep for their own text and for parsing them later.
///
/// Offsets into a source count bytes. Zero bytes follow the text, so that code may read a few bytes past
/// any offset without a check.
final class JSSourceText {
    static let padding = 16

    let bytes: UnsafePointer<UInt8>
    let count: Int
    let names: JSNameTable
    let isModule: Bool

    /// What the parser learned from functions whose trees it did not build, in the order of the source.
    var functions: [JSFunctionSummary] = []
    /// The names that those functions use without declaring them.
    var freeNames: [JSName] = []
    /// The regular expressions of functions that have been checked, by their offsets.
    var regularExpressions: [Int: JSRegExpState] = [:]
    /// Finds the positions that trees of the source hold. Nil when nothing needs them.
    var locations: JSParseLocations?
    /// Empty tables of a parser that is done, for the next one.
    var spareScopes: JSParser.Scopes?

    init(_ text: String, isModule: Bool = false, names: JSNameTable = JSNameTable()) {
        self.isModule = isModule
        self.names = names
        var text = text
        (bytes, count) = text.withUTF8 { source in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: source.count + Self.padding)
            if let start = source.baseAddress { copy.initialize(from: start, count: source.count) }
            (copy + source.count).initialize(repeating: 0, count: Self.padding)
            return (UnsafePointer(copy), source.count)
        }
    }

    deinit { bytes.deallocate() }

    func text(in range: Range<Int>) -> String {
        String(
            decoding: UnsafeBufferPointer(start: bytes + range.lowerBound, count: range.count),
            as: UTF8.self
        )
    }

    /// The scalar that starts at `offset`, and the offset behind it.
    func scalar(at offset: Int) -> (scalar: Unicode.Scalar, end: Int) { Self.scalar(bytes, at: offset) }

    static func scalar(_ bytes: UnsafePointer<UInt8>, at offset: Int) -> (scalar: Unicode.Scalar, end: Int) {
        let first = UInt32(bytes[offset])
        func next(_ distance: Int) -> UInt32 { UInt32(bytes[offset + distance] & 0x3F) }
        let value: UInt32
        let length: Int
        switch first {
        case ..<0x80: (value, length) = (first, 1)
        case ..<0xE0: (value, length) = ((first & 0x1F) << 6 | next(1), 2)
        case ..<0xF0: (value, length) = ((first & 0x0F) << 12 | next(1) << 6 | next(2), 3)
        default: (value, length) = ((first & 0x07) << 18 | next(1) << 12 | next(2) << 6 | next(3), 4)
        }
        return (Unicode.Scalar(value) ?? "\u{FFFD}", offset + length)
    }

    /// How many scalars come before `offset`, for messages.
    func scalarOffset(of offset: Int) -> Int {
        (0..<offset).reduce(0) { bytes[$1] & 0xC0 == 0x80 ? $0 : $0 + 1 }
    }
}

/// A name of one source, as its number in the table of that source.
struct JSName: Hashable {
    let number: UInt32

    init(number: UInt32) { self.number = number }
    init(_ known: JSKnownName) { number = known.rawValue }

    static func == (name: JSName, known: JSKnownName) -> Bool { name.number == known.rawValue }
    static func != (name: JSName, known: JSKnownName) -> Bool { name.number != known.rawValue }

    var isKeyword: Bool { number < JSTokenKind.keywordCount }
    /// Strict mode code reserves the name besides the keywords.
    var isStrictReserved: Bool {
        JSKnownName.implements.rawValue...JSKnownName.yield.rawValue ~= number
    }
    /// Strict mode code can neither bind the name nor assign to it.
    var isRestricted: Bool { self == .eval || self == .arguments }
}

/// The names that the grammar mentions without reserving them. In every table they come right behind the
/// keywords.
enum JSKnownName: UInt32, CaseIterable {
    case implements = 36
    case interface, `let`, package, `private`, protected, `public`, `static`, yield
    case arguments, `as`, async, await, constructor, eval, from, get, meta, of, prototype, set, target, using
    case __proto__
}

/// The names of one source. Equal names have the same number, whose comparison takes no look at the text.
final class JSNameTable {
    /// The first bytes of a name of up to 16 bytes, or a hash of a longer one.
    private struct Key: Equatable {
        var word0: UInt64 = 0
        var word1: UInt64 = 0
        let count: Int

        var isShort: Bool { count <= 16 }
        var isASCII: Bool { (word0 | word1) & 0x8080_8080_8080_8080 == 0 }

        @inline(__always)
        var hash: Int {
            var value = (word0 ^ UInt64(truncatingIfNeeded: count)) &* 0x9e37_79b9_7f4a_7c15
            value = (value ^ (value >> 32) ^ word1) &* 0xff51_afd7_ed55_8ccd
            return Int(truncatingIfNeeded: value ^ (value >> 32))
        }

        /// `bytes` can be read up to the next multiple of eight behind the name.
        @inline(__always)
        init(_ bytes: UnsafePointer<UInt8>, count: Int) {
            self.count = count
            let raw = UnsafeRawPointer(bytes)
            guard count <= 16 else {
                word0 = 0xcbf2_9ce4_8422_2325
                for index in 0..<count { word0 = (word0 ^ UInt64(bytes[index])) &* 0x100_0000_01b3 }
                word1 = UInt64(littleEndian: raw.loadUnaligned(as: UInt64.self))
                return
            }
            word0 = UInt64(littleEndian: raw.loadUnaligned(as: UInt64.self))
            if count > 8 {
                word1 = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                word1 &= ~0 >> UInt64(8 * (16 - count))
            } else {
                word0 &= ~0 >> UInt64(8 * (8 - count))
            }
        }
    }

    private struct Storage {
        var texts: [String] = []
        /// The same texts as the engine keeps them, once something has asked for them.
        var strings: [JSString?] = []
        var keys: [Key] = []
        /// The number of a name plus one, at the place that its hash gives or behind it.
        var slots = [UInt32](repeating: 0, count: 256)
    }

    /// A table with nothing but the keywords and the known names.
    private static let known: Storage = {
        let table = JSNameTable(Storage())
        for kind in JSTokenKind.keywords { _ = table.intern(kind.spelling) }
        for name in JSKnownName.allCases {
            let interned = table.intern(String(describing: name))
            assert(interned == name)
        }
        return table.storage
    }()

    private var storage: Storage

    private init(_ storage: Storage) { self.storage = storage }
    convenience init() { self.init(Self.known) }

    /// How many names the table has.
    var count: Int { storage.texts.count }

    subscript(name: JSName) -> String { storage.texts[Int(name.number)] }

    func string(_ name: JSName) -> JSString {
        let number = Int(name.number)
        while storage.strings.count <= number { storage.strings.append(nil) }
        if let string = storage.strings[number] { return string }
        let string = JSString(storage.texts[number])
        storage.strings[number] = string
        return string
    }

    /// The key of a short ASCII name in the engine's own maps.
    func packed(_ name: JSName) -> PackedASCII? {
        let key = storage.keys[Int(name.number)]
        guard key.isShort, key.isASCII else { return nil }
        return PackedASCII(word0: key.word0, word1: key.word1, length: UInt8(key.count), state: 1)
    }

    func intern(_ text: String) -> JSName {
        var bytes = Array(text.utf8)
        let count = bytes.count
        bytes.append(contentsOf: repeatElement(0, count: 16))
        return bytes.withUnsafeBufferPointer { intern($0.baseAddress!, count: count) }
    }

    /// The name with the UTF-8 at `bytes`, which has at least 16 readable bytes.
    func intern(_ bytes: UnsafePointer<UInt8>, count: Int) -> JSName {
        let key = Key(bytes, count: count)
        let mask = storage.slots.count - 1
        var slot = key.hash & mask
        while true {
            let entry = storage.slots[slot]
            if entry == 0 { break }
            let number = Int(entry) - 1
            if storage.keys[number] == key, key.isShort || matches(number, bytes) {
                return JSName(number: entry - 1)
            }
            slot = (slot + 1) & mask
        }
        let number = storage.texts.count
        storage.texts.append(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
        storage.keys.append(key)
        storage.slots[slot] = UInt32(number + 1)
        if storage.texts.count * 2 > storage.slots.count { grow() }
        return JSName(number: UInt32(number))
    }

    /// Whether the text of a name is `bytes`, for a length that is already known to be the same.
    private func matches(_ number: Int, _ bytes: UnsafePointer<UInt8>) -> Bool {
        var index = 0
        for byte in storage.texts[number].utf8 {
            guard byte == bytes[index] else { return false }
            index += 1
        }
        return true
    }

    private func grow() {
        var slots = [UInt32](repeating: 0, count: storage.slots.count * 4)
        let mask = slots.count - 1
        for (number, key) in storage.keys.enumerated() {
            var slot = key.hash & mask
            while slots[slot] != 0 { slot = (slot + 1) & mask }
            slots[slot] = UInt32(number + 1)
        }
        storage.slots = slots
    }
}
