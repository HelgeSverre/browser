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
        let count: UInt32
        let hash: UInt32

        var isShort: Bool { count <= 16 }
        var isASCII: Bool { (word0 | word1) & 0x8080_8080_8080_8080 == 0 }

        @inline(__always)
        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.count == rhs.count && lhs.word0 == rhs.word0 && lhs.word1 == rhs.word1
        }

        /// `bytes` must have at least 16 readable bytes behind the name.
        @inline(__always)
        init(_ bytes: UnsafePointer<UInt8>, count: Int) {
            let raw = UnsafeRawPointer(bytes)
            if count <= 16 {
                self.count = UInt32(truncatingIfNeeded: count)
                var w0 = UInt64(littleEndian: raw.loadUnaligned(as: UInt64.self))
                var w1: UInt64 = 0
                if count > 8 {
                    w1 = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                    w1 &= ~0 >> UInt64(8 * (16 - count))
                } else {
                    w0 &= ~0 >> UInt64(8 * (8 - count))
                }
                word0 = w0
                word1 = w1
            } else {
                precondition(count <= Int(UInt32.max))
                self.count = UInt32(count)
                var value: UInt64 = 0xcbf2_9ce4_8422_2325
                var offset = 0
                while offset + 8 <= count {
                    let chunk = UInt64(
                        littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                    )
                    value = (value ^ chunk) &* 0x9e37_79b9_7f4a_7c15
                    offset += 8
                }
                if offset < count {
                    let tail =
                        UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                        & (~0 >> UInt64(8 * (8 - (count - offset))))
                    value = (value ^ tail) &* 0x9e37_79b9_7f4a_7c15
                }
                word0 = value
                word1 = UInt64(littleEndian: raw.loadUnaligned(as: UInt64.self))
            }
            var mixed = (word0 ^ UInt64(truncatingIfNeeded: count)) &* 0x9e37_79b9_7f4a_7c15
            mixed = (mixed ^ (mixed >> 32) ^ word1) &* 0xff51_afd7_ed55_8ccd
            hash = UInt32(truncatingIfNeeded: mixed ^ (mixed >> 32))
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
                JSNameTable.place(number, hash: Int(key.hash), in: slots, mask: Self.mask)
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
        if strings.count <= index {
            strings.append(contentsOf: repeatElement(nil, count: index + 1 - strings.count))
        }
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

    /// The name with the UTF-8 at `bytes`, which has at least 16 readable bytes behind the name.
    func intern(_ bytes: UnsafePointer<UInt8>, count: Int) -> JSName {
        let key = Key(bytes, count: count)
        let hash = Int(key.hash)
        var unusedSlot = 0
        if let index = Self.find(
            key,
            hash,
            bytes,
            in: known.names,
            slots: known.slots,
            mask: Known.mask,
            emptySlot: &unusedSlot
        ) {
            return JSName(number: UInt32(index))
        }
        if let first = own.baseAddress {
            if let places = slots.baseAddress {
                if let found = Self.find(
                    key,
                    hash,
                    bytes,
                    in: first,
                    slots: places,
                    mask: slots.count - 1,
                    emptySlot: &unusedSlot
                ) {
                    return JSName(number: UInt32(Self.knownCount + found))
                }
                return JSName(number: UInt32(Self.knownCount + append(key, bytes, emptySlot: unusedSlot)))
            }
            var index = 0
            while index < ownCount {
                if Self.isName(first + index, key, bytes) {
                    return JSName(number: UInt32(Self.knownCount + index))
                }
                index += 1
            }
        }
        return JSName(number: UInt32(Self.knownCount + append(key, bytes, emptySlot: nil)))
    }

    private func append(_ key: Key, _ bytes: UnsafePointer<UInt8>, emptySlot: Int?) -> Int {
        if ownCount == own.count {
            let larger = UnsafeMutableBufferPointer<Name>.allocate(capacity: max(2, ownCount * 2))
            if let start = own.baseAddress {
                larger.baseAddress.unsafelyUnwrapped.moveInitialize(from: start, count: ownCount)
                own.deallocate()
            }
            own = larger
        }
        let text = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(key.count)), as: UTF8.self)
        own.initializeElement(at: ownCount, to: Name(key: key, text: text))
        ownCount += 1
        if ownCount > 8, ownCount * 2 > slots.count {
            let count = max(64, slots.count * 4)
            slots.deallocate()
            slots = .allocate(capacity: count)
            slots.initialize(repeating: 0)
            let mask = count - 1
            let places = slots.baseAddress.unsafelyUnwrapped
            for index in 0..<ownCount {
                Self.place(index, hash: Int(own[index].key.hash), in: places, mask: mask)
            }
        } else if let emptySlot {
            slots[emptySlot] = UInt32(ownCount)
        }
        return ownCount - 1
    }

    /// The index of the name with a key and the UTF-8 at `bytes`, if it is there.
    /// On a miss, `emptySlot` receives the slot where the entry should be inserted.
    @inline(__always)
    private static func find(
        _ key: Key,
        _ hash: Int,
        _ bytes: UnsafePointer<UInt8>,
        in names: UnsafePointer<Name>,
        slots: UnsafePointer<UInt32>,
        mask: Int,
        emptySlot: inout Int
    ) -> Int? {
        var slot = hash & mask
        while true {
            let entry = slots[slot]
            if entry == 0 {
                emptySlot = slot
                return nil
            }
            let index = Int(entry) - 1
            if isName(names + index, key, bytes) { return index }
            slot = (slot + 1) & mask
        }
    }

    @inline(__always)
    private static func isName(_ name: UnsafePointer<Name>, _ key: Key, _ bytes: UnsafePointer<UInt8>) -> Bool
    {
        name.pointee.key == key && (key.isShort || hasText(name, bytes))
    }

    /// Whether the text of a name is `bytes`, for a length that is already known to be the same.
    private static func hasText(_ name: UnsafePointer<Name>, _ bytes: UnsafePointer<UInt8>) -> Bool {
        let count = Int(name.pointee.key.count)
        return name.pointee.text.utf8.withContiguousStorageIfAvailable { storage in
            guard storage.count == count, let stored = storage.baseAddress else { return false }
            let lhs = UnsafeRawPointer(stored)
            let rhs = UnsafeRawPointer(bytes)
            var offset = 0
            while offset + 8 <= count {
                if lhs.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                    != rhs.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                {
                    return false
                }
                offset += 8
            }
            while offset < count {
                if stored[offset] != bytes[offset] { return false }
                offset += 1
            }
            return true
        } ?? name.pointee.text.utf8.elementsEqual(UnsafeBufferPointer(start: bytes, count: count))
    }

    private static func place(_ index: Int, hash: Int, in slots: UnsafeMutablePointer<UInt32>, mask: Int) {
        var slot = hash & mask
        while slots[slot] != 0 { slot = (slot + 1) & mask }
        slots[slot] = UInt32(index + 1)
    }

    /// Calls `body` with the UTF-8 of a text, behind which it can read at least 16 zero bytes, and its length.
    private static func withPadding<Result>(
        _ text: String,
        _ body: (UnsafePointer<UInt8>, Int) -> Result
    ) -> Result {
        var text = text
        if let result = text.withUTF8({ utf8 -> Result? in
            let count = utf8.count
            guard count <= 16 else { return nil }
            var padded: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
            return withUnsafeMutableBytes(of: &padded) { buffer in
                if let src = utf8.baseAddress, count > 0 {
                    buffer.baseAddress!.copyMemory(from: src, byteCount: count)
                }
                return body(buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count)
            }
        }) {
            return result
        }
        var bytes = Array(text.utf8)
        let count = bytes.count
        bytes.append(contentsOf: repeatElement(0, count: 16))
        return bytes.withUnsafeBufferPointer { body($0.baseAddress!, count) }
    }
}
