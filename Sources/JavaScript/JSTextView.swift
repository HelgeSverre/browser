import Foundation

/// The code units of a string where they are. The bytes of an ASCII string are its code units.
struct JSTextView {
    /// The characters of an ASCII text.
    let narrow: UnsafePointer<UInt8>?
    /// The code units of any other text.
    let wide: UnsafePointer<UInt16>?
    let count: Int

    @inline(__always)
    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        // An empty buffer can have no address, and still is a text.
        self.init(narrow: bytes.baseAddress ?? UnsafePointer(bitPattern: 1).unsafelyUnwrapped, bytes.count)
    }

    @inline(__always)
    init(_ units: UnsafeBufferPointer<UInt16>) {
        narrow = nil
        wide = units.baseAddress
        count = units.count
    }

    @inline(__always)
    init(narrow: UnsafePointer<UInt8>, _ count: Int) {
        self.narrow = narrow
        wide = nil
        self.count = count
    }

    @inline(__always)
    init(wide: UnsafePointer<UInt16>, _ count: Int) {
        narrow = nil
        self.wide = wide
        self.count = count
    }

    @inline(__always)
    init(_ start: UnsafeRawPointer, _ count: Int, isWide: Bool) {
        narrow = isWide ? nil : start.assumingMemoryBound(to: UInt8.self)
        wide = isWide ? start.assumingMemoryBound(to: UInt16.self) : nil
        self.count = count
    }

    @inline(__always)
    subscript(index: Int) -> UInt32 {
        if let narrow { return UInt32(narrow[index]) }
        return UInt32(wide.unsafelyUnwrapped[index])
    }

    func substring(_ start: Int, _ end: Int) -> JSString {
        if let narrow {
            return JSString(ascii: UnsafeBufferPointer(start: narrow + start, count: end - start))
        }
        return JSString(units: UnsafeBufferPointer(start: wide.unsafelyUnwrapped + start, count: end - start))
    }

    /// Writes the code units to other memory.
    @inline(__always)
    func copy(to units: UnsafeMutablePointer<UInt16>) {
        if let narrow {
            JSString.widen(narrow, count, to: units)
        } else if let wide {
            units.update(from: wide, count: count)
        }
    }

    /// Copies ASCII, and nothing of another text.
    @inline(__always)
    func copy(to bytes: UnsafeMutablePointer<UInt8>) {
        if let narrow { bytes.update(from: narrow, count: count) }
    }

    /// The code point at an index before the end.
    @inline(__always)
    func codePoint(at index: Int) -> (value: UInt32, length: Int) {
        let unit = self[index]
        guard unit & 0xFC00 == 0xD800, index + 1 < count else { return (unit, 1) }
        let next = self[index + 1]
        guard next & 0xFC00 == 0xDC00 else { return (unit, 1) }
        return (0x10000 + ((unit & 0x3FF) << 10 | next & 0x3FF), 2)
    }

    /// The code point that ends at an index after the start.
    @inline(__always)
    func codePoint(before index: Int) -> (value: UInt32, length: Int) {
        let unit = self[index - 1]
        guard unit & 0xFC00 == 0xDC00, index > 1 else { return (unit, 1) }
        let previous = self[index - 2]
        guard previous & 0xFC00 == 0xD800 else { return (unit, 1) }
        return (0x10000 + ((previous & 0x3FF) << 10 | unit & 0x3FF), 2)
    }

    /// Whether an index is between the two halves of a surrogate pair.
    func splitsPair(at index: Int) -> Bool {
        self[index] & 0xFC00 == 0xDC00 && self[index - 1] & 0xFC00 == 0xD800
    }

    /// The index behind the character at `index`, which can lie beyond the end.
    @inline(__always)
    func index(after index: Int, isUnicode: Bool) -> Int {
        guard isUnicode, wide != nil, index < count else { return index + 1 }
        return index + codePoint(at: index).length
    }

    /// The value of a number of hexadecimal digits, or nil if there are not that many.
    @inline(__always)
    func hexadecimal(at start: Int, _ digits: Int) -> UInt32? {
        guard start + digits <= count else { return nil }
        var value: UInt32 = 0
        for index in start..<start + digits {
            let unit = self[index]
            if unit &- 0x30 < 10 {
                value = value << 4 | (unit - 0x30)
            } else if (unit | 0x20) &- 0x61 < 6 {
                value = value << 4 | ((unit | 0x20) - 0x57)
            } else {
                return nil
            }
        }
        return value
    }

    // MARK: Comparison

    /// Whether `other` stands at an index from which it does not go beyond the end.
    @inline(__always)
    func contains(_ other: JSTextView, at index: Int) -> Bool {
        if let narrow, let characters = other.narrow {
            return memcmp(narrow + index, characters, other.count) == 0
        }
        if let wide, let units = other.wide { return memcmp(wide + index, units, other.count * 2) == 0 }
        return containsMixed(other, at: index)
    }

    /// The same for a text that is ASCII and one that is not. An ASCII part of the latter can be equal.
    private func containsMixed(_ other: JSTextView, at index: Int) -> Bool {
        for position in 0..<other.count where self[index + position] != other[position] { return false }
        return true
    }

    /// Whether the text comes before another one in the order of the code units.
    func precedes(_ other: JSTextView) -> Bool {
        let shared = min(count, other.count)
        if let narrow, let characters = other.narrow {
            let order = memcmp(narrow, characters, shared)
            return order == 0 ? count < other.count : order < 0
        }
        for index in 0..<shared {
            let (left, right) = (self[index], other[index])
            if left != right { return left < right }
        }
        return count < other.count
    }

    /// The first index at `start` or later where `other` stands. An empty text stands everywhere.
    func firstIndex(of other: JSTextView, from start: Int) -> Int? {
        guard start <= count - other.count else { return nil }
        guard other.count > 0 else { return start }
        let first = other[0]
        // The index behind the last one where the text can begin.
        let end = count - other.count + 1
        if let narrow {
            guard other.narrow != nil else { return nil }
            var index = start
            while index < end, let found = memchr(narrow + index, Int32(first), end - index) {
                index = UnsafeRawPointer(found) - UnsafeRawPointer(narrow)
                if other.count == 1 || contains(other, at: index) { return index }
                index += 1
            }
            return nil
        }
        let units = wide.unsafelyUnwrapped
        let unit = UInt16(first)
        for index in start..<end where units[index] == unit && contains(other, at: index) { return index }
        return nil
    }

    /// The first index at `start` or later of an ASCII character, or the end.
    @inline(__always)
    func firstIndex(of character: UInt8, from start: Int) -> Int {
        guard start < count else { return count }
        if let narrow {
            guard let found = memchr(narrow + start, Int32(character), count - start) else { return count }
            return UnsafeRawPointer(found) - UnsafeRawPointer(narrow)
        }
        var index = start
        while index < count, self[index] != character { index += 1 }
        return index
    }

    /// The last index up to `start` where `other` stands.
    func lastIndex(of other: JSTextView, from start: Int) -> Int? {
        var index = min(start, count - other.count)
        guard index >= 0 else { return nil }
        guard other.count > 0 else { return index }
        let first = other[0]
        while index >= 0 {
            if self[index] == first, contains(other, at: index) { return index }
            index -= 1
        }
        return nil
    }
}

extension JSString {
    /// Calls `body` with the code units, which it may not keep.
    @inline(__always)
    func withView<Result>(_ body: (JSTextView) throws -> Result) rethrows -> Result {
        if let (word0, word1, length, isWide) = inlineWords {
            return try withUnsafeBytes(of: (word0.littleEndian, word1.littleEndian)) { bytes in
                try body(JSTextView(bytes.baseAddress.unsafelyUnwrapped, Int(length), isWide: isWide))
            }
        }
        return try withExtendedLifetime(self) { try body(stableView) }
    }

    /// Calls `body` with the code units of two strings.
    @inline(__always)
    func withViews<Result>(_ other: JSString, _ body: (JSTextView, JSTextView) throws -> Result) rethrows
        -> Result
    {
        try withView { view in try other.withView { try body(view, $0) } }
    }
}
