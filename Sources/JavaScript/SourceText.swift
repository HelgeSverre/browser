/// The UTF-8 of one source, which its functions keep for their own text.
///
/// Offsets into a source count bytes. Zero bytes follow the text, so that code may read a few bytes past
/// any offset without a check.
final class JSSourceText {
    static let padding = 16

    let bytes: UnsafePointer<UInt8>
    let count: Int

    init(_ text: String) {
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

    private struct Name {
        let key: Key
        let text: String
    }

    /// The names that only this table has. Their numbers start behind the known ones. The lexer looks up
    /// every name of a source, so names and slots lie in memory that needs no reference counting.
    private var own = UnsafeMutableBufferPointer<Name>(start: nil, count: 0)
    private var ownCount = 0
    /// The same names as the engine keeps them, once something has asked for them.
    private var strings: [JSString?] = []
    /// The index of an own name plus one, at the place that its hash gives or behind it. Empty as long as
    /// there are so few names that a search finds them as fast. Many sources are one short function.
    private var slots = UnsafeMutableBufferPointer<UInt32>(start: nil, count: 0)
    private let known = JSNameTable.known

    /// The keywords and the known names, which all tables share and none changes. It is never freed.
    private struct Known {
        static let mask = 255
        /// The names by number. Finding a name reads only keys, which needs no reference counting.
        let names: UnsafePointer<Name>
        let strings: UnsafePointer<JSString>
        /// The number of a name plus one, at the place that its hash gives or behind it.
        let slots: UnsafePointer<UInt32>

        init() {
            let texts =
                JSTokenKind.keywords.map(\.spelling) + JSKnownName.allCases.map { String(describing: $0) }
            assert(texts.count == JSNameTable.knownCount && texts.count * 2 <= Self.mask)
            let names = UnsafeMutablePointer<Name>.allocate(capacity: texts.count)
            let strings = UnsafeMutablePointer<JSString>.allocate(capacity: texts.count)
            let slots = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.mask + 1)
            slots.initialize(repeating: 0, count: Self.mask + 1)
            for (number, text) in texts.enumerated() {
                let key = JSNameTable.withPadding(text) { Key($0, count: $1) }
                (names + number).initialize(to: Name(key: key, text: text))
                (strings + number).initialize(to: JSString(text))
                JSNameTable.place(number, hash: key.hash, in: slots, mask: Self.mask)
            }
            self.names = UnsafePointer(names)
            self.strings = UnsafePointer(strings)
            self.slots = UnsafePointer(slots)
        }
    }

    nonisolated(unsafe) private static let known = Known()
    @inline(__always)
    private static var knownCount: Int { Int(JSKnownName.__proto__.rawValue) + 1 }

    deinit {
        UnsafeMutableBufferPointer(rebasing: own[..<ownCount]).deinitialize()
        own.deallocate()
        slots.deallocate()
    }

    /// How many names the table has.
    var count: Int { Self.knownCount + ownCount }

    subscript(name: JSName) -> String {
        let index = Int(name.number) - Self.knownCount
        return index < 0 ? known.names[Int(name.number)].text : own[index].text
    }

    func string(_ name: JSName) -> JSString {
        let index = Int(name.number) - Self.knownCount
        if index < 0 { return known.strings[Int(name.number)] }
        while strings.count <= index { strings.append(nil) }
        if let string = strings[index] { return string }
        let string = JSString(own[index].text)
        strings[index] = string
        return string
    }

    /// The key of a short ASCII name in the engine's own maps.
    func packed(_ name: JSName) -> PackedASCII? {
        let index = Int(name.number) - Self.knownCount
        let key = index < 0 ? known.names[Int(name.number)].key : own[index].key
        guard key.isShort, key.isASCII else { return nil }
        return PackedASCII(word0: key.word0, word1: key.word1, length: UInt8(key.count), state: 1)
    }

    func intern(_ text: String) -> JSName {
        Self.withPadding(text) { intern($0, count: $1) }
    }

    /// The name with the UTF-8 at `bytes`, which has at least 16 readable bytes.
    func intern(_ bytes: UnsafePointer<UInt8>, count: Int) -> JSName {
        let key = Key(bytes, count: count)
        let hash = key.hash
        if let index = Self.find(key, hash, bytes, in: known.names, slots: known.slots, mask: Known.mask) {
            return JSName(number: UInt32(index))
        }
        var found: Int?
        if let first = own.baseAddress {
            if let places = slots.baseAddress {
                found = Self.find(key, hash, bytes, in: first, slots: places, mask: slots.count - 1)
            } else {
                found = (0..<ownCount).first { Self.isName(first + $0, key, bytes) }
            }
        }
        return JSName(number: UInt32(Self.knownCount + (found ?? append(key, hash, bytes))))
    }

    private func append(_ key: Key, _ hash: Int, _ bytes: UnsafePointer<UInt8>) -> Int {
        if ownCount == own.count {
            let larger = UnsafeMutableBufferPointer<Name>.allocate(capacity: max(2, ownCount * 2))
            _ = larger.moveInitialize(fromContentsOf: own)
            own.deallocate()
            own = larger
        }
        let text = String(decoding: UnsafeBufferPointer(start: bytes, count: key.count), as: UTF8.self)
        own.initializeElement(at: ownCount, to: Name(key: key, text: text))
        ownCount += 1
        if ownCount > 8, ownCount * 2 > slots.count {
            let count = max(64, slots.count * 4)
            slots.deallocate()
            slots = .allocate(capacity: count)
            slots.initialize(repeating: 0)
            for index in 0..<ownCount { place(index, hash: own[index].key.hash) }
        } else if !slots.isEmpty {
            place(ownCount - 1, hash: hash)
        }
        return ownCount - 1
    }

    private func place(_ index: Int, hash: Int) {
        Self.place(index, hash: hash, in: slots.baseAddress!, mask: slots.count - 1)
    }

    /// The index of the name with a key and the UTF-8 at `bytes`, if it is there.
    @inline(__always)
    private static func find(
        _ key: Key,
        _ hash: Int,
        _ bytes: UnsafePointer<UInt8>,
        in names: UnsafePointer<Name>,
        slots: UnsafePointer<UInt32>,
        mask: Int
    ) -> Int? {
        var slot = hash & mask
        while slots[slot] != 0 {
            let index = Int(slots[slot]) - 1
            if isName(names + index, key, bytes) { return index }
            slot = (slot + 1) & mask
        }
        return nil
    }

    @inline(__always)
    private static func isName(_ name: UnsafePointer<Name>, _ key: Key, _ bytes: UnsafePointer<UInt8>) -> Bool
    {
        name.pointee.key == key && (key.isShort || hasText(name, bytes))
    }

    /// Whether the text of a name is `bytes`, for a length that is already known to be the same.
    private static func hasText(_ name: UnsafePointer<Name>, _ bytes: UnsafePointer<UInt8>) -> Bool {
        name.pointee.text.utf8.elementsEqual(
            UnsafeBufferPointer(start: bytes, count: name.pointee.key.count)
        )
    }

    private static func place(_ index: Int, hash: Int, in slots: UnsafeMutablePointer<UInt32>, mask: Int) {
        var slot = hash & mask
        while slots[slot] != 0 { slot = (slot + 1) & mask }
        slots[slot] = UInt32(index + 1)
    }

    /// Calls `body` with the UTF-8 of a text, behind which it can read further bytes, and its length.
    private static func withPadding<Result>(
        _ text: String,
        _ body: (UnsafePointer<UInt8>, Int) -> Result
    ) -> Result {
        var bytes = Array(text.utf8)
        let count = bytes.count
        bytes.append(contentsOf: repeatElement(0, count: 16))
        return bytes.withUnsafeBufferPointer { body($0.baseAddress!, count) }
    }
}
