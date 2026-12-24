/// A piece of a list, a rule or an address. Rules are parsed as bytes, because a list holds
/// tens of thousands of lines and building a `String` for each costs more than reading it.
typealias Bytes = ArraySlice<UInt8>

extension UInt8 {
    @inline(__always)
    static func character(_ scalar: Unicode.Scalar) -> UInt8 { UInt8(ascii: scalar) }

    @inline(__always)
    var isASCIILetter: Bool { (self | 0x20) >= 0x61 && (self | 0x20) <= 0x7A }
    @inline(__always)
    var isASCIIDigit: Bool { self >= 0x30 && self <= 0x39 }
    @inline(__always)
    var isBlank: Bool { self == 0x20 || self == 0x09 }
    @inline(__always)
    var asciiLowercased: UInt8 { self >= 0x41 && self <= 0x5A ? self | 0x20 : self }

    /// Part of a token, the unit by which rules and addresses are indexed. `%` is not, so that
    /// `%2Fpixel` in a nested address has a word of its own.
    @inline(__always)
    var isTokenByte: Bool { isASCIILetter || isASCIIDigit }

    /// Matches `^` in a pattern.
    @inline(__always)
    var isSeparator: Bool {
        !(isASCIILetter || isASCIIDigit || self == .character("_") || self == .character("-")
            || self == .character(".") || self == .character("%"))
    }

    @inline(__always)
    var isHostByte: Bool {
        isASCIILetter || isASCIIDigit || self == .character("-") || self == .character(".")
            || self == .character("_")
    }
}

/// FNV-1a. Distributes short names well and needs no setup.
struct Fingerprint {
    private(set) var value: UInt32 = 2_166_136_261

    @inline(__always)
    mutating func add(_ byte: UInt8) { value = (value ^ UInt32(byte)) &* 16_777_619 }
}

extension Collection where Element == UInt8 {
    var text: String { String(decoding: self, as: UTF8.self) }

    @inline(__always)
    var fingerprint: UInt32 {
        var fingerprint = Fingerprint()
        for byte in self { fingerprint.add(byte) }
        return fingerprint.value
    }

    func starts(withText text: StaticString) -> Bool {
        text.withUTF8Buffer { starts(with: $0) }
    }
}

extension ArraySlice where Element == UInt8 {
    var trimmed: Bytes {
        var slice = self
        while let first = slice.first, first.isBlank || first == 0x0D { slice.removeFirst() }
        while let last = slice.last, last.isBlank || last == 0x0D { slice.removeLast() }
        return slice
    }

    func equals(_ text: StaticString) -> Bool {
        text.withUTF8Buffer { $0.count == count && elementsEqual($0) }
    }

    func hasSuffix(_ text: StaticString) -> Bool {
        text.withUTF8Buffer { $0.count <= count && suffix($0.count).elementsEqual($0) }
    }

    /// The first position of `text` at or after `start`.
    func position(of text: StaticString, from start: Int? = nil) -> Int? {
        text.withUTF8Buffer { needle in
            var index = start ?? startIndex
            while index + needle.count <= endIndex {
                if self[index] == needle[0], self[index..<(index + needle.count)].elementsEqual(needle) {
                    return index
                }
                index += 1
            }
            return nil
        }
    }
}

/// Numbers each distinct byte string. A lookup compares the stored bytes after the hash,
/// so a collision cannot return another name.
struct ByteTable: Sendable {
    private var pool: [UInt8] = []
    private var ends: [UInt32] = []
    /// The number plus one of the name in each slot; zero is an empty slot.
    private var slots = [UInt32](repeating: 0, count: 1024)

    var count: Int { ends.count }

    subscript(number: UInt32) -> Bytes {
        let start = number == 0 ? 0 : Int(ends[Int(number) - 1])
        return pool[start..<Int(ends[Int(number)])]
    }

    func number(of name: Bytes) -> UInt32? {
        let found = slots[slot(for: name)]
        return found == 0 ? nil : found - 1
    }

    mutating func insert(_ name: Bytes) -> UInt32 {
        let slot = slot(for: name)
        if slots[slot] != 0 { return slots[slot] - 1 }
        pool.append(contentsOf: name)
        ends.append(UInt32(pool.count))
        slots[slot] = UInt32(ends.count)
        let number = UInt32(ends.count - 1)
        if ends.count * 2 > slots.count { grow() }
        return number
    }

    private func slot(for name: Bytes) -> Int {
        var slot = Int(name.fingerprint) & (slots.count - 1)
        while slots[slot] != 0, !self[slots[slot] - 1].elementsEqual(name) {
            slot = (slot + 1) & (slots.count - 1)
        }
        return slot
    }

    private mutating func grow() {
        slots = [UInt32](repeating: 0, count: slots.count * 2)
        for number in ends.indices {
            var slot = Int(self[UInt32(number)].fingerprint) & (slots.count - 1)
            while slots[slot] != 0 { slot = (slot + 1) & (slots.count - 1) }
            slots[slot] = UInt32(number) + 1
        }
    }
}
