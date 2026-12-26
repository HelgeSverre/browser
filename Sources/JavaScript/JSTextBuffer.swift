/// Collects the parts of a string. It keeps one byte for each character until the first one that is not
/// ASCII, and code units from then on.
struct JSTextBuffer: ~Copyable {
    /// The number of code units.
    private(set) var count = 0
    private var capacity = 0
    private var isWide = false
    private var memory: UnsafeMutableRawPointer?

    init() {}

    deinit { memory?.deallocate() }

    private var bytes: UnsafeMutablePointer<UInt8> {
        memory.unsafelyUnwrapped.assumingMemoryBound(to: UInt8.self)
    }
    private var units: UnsafeMutablePointer<UInt16> {
        memory.unsafelyUnwrapped.assumingMemoryBound(to: UInt16.self)
    }

    /// Makes room for `added` more code units.
    @inline(__always)
    private mutating func reserve(_ added: Int) {
        if added > capacity - count { grow(added, wide: isWide) }
    }

    @inline(never)
    private mutating func grow(_ added: Int, wide: Bool) {
        let needed = max(count + added, capacity * 2, 64)
        let larger = UnsafeMutableRawPointer.allocate(byteCount: wide ? needed * 2 : needed, alignment: 2)
        if count > 0 {
            if wide == isWide {
                larger.copyMemory(from: memory.unsafelyUnwrapped, byteCount: wide ? count * 2 : count)
            } else {
                let units = larger.assumingMemoryBound(to: UInt16.self)
                for index in 0..<count { units[index] = UInt16(bytes[index]) }
            }
        }
        memory?.deallocate()
        memory = larger
        capacity = needed
        isWide = wide
    }

    mutating func append(ascii source: UnsafeBufferPointer<UInt8>) {
        guard let start = source.baseAddress, source.count > 0 else { return }
        reserve(source.count)
        if isWide {
            for index in 0..<source.count { units[count + index] = UInt16(source[index]) }
        } else {
            (bytes + count).update(from: start, count: source.count)
        }
        count += source.count
    }

    mutating func append(units source: UnsafeBufferPointer<UInt16>) {
        guard let start = source.baseAddress, source.count > 0 else { return }
        if !isWide {
            var bits: UInt16 = 0
            for unit in source { bits |= unit }
            if bits < 0x80 {
                reserve(source.count)
                for index in 0..<source.count {
                    bytes[count + index] = UInt8(truncatingIfNeeded: source[index])
                }
                count += source.count
                return
            }
            grow(source.count, wide: true)
        }
        reserve(source.count)
        (units + count).update(from: start, count: source.count)
        count += source.count
    }

    mutating func append(contentsOf text: JSString) {
        if text.isASCII { return text.withUTF8 { append(ascii: $0) } }
        if let units = text.unpairedUnits { return units.withUnsafeBufferPointer { append(units: $0) } }
        var string = text.text
        string.withUTF8 { source in
            // UTF-8 has at least as many bytes as UTF-16 has code units.
            if isWide { reserve(source.count) } else { grow(source.count, wide: true) }
            count += JSString.transcode(source, to: units + count)
        }
    }

    mutating func append(_ scalar: Unicode.Scalar) { appendCodePoint(scalar.value) }

    /// Adds a code point, which can be a surrogate. Two that end up side by side become a pair.
    mutating func appendCodePoint(_ value: UInt32) {
        if !isWide {
            if value < 0x80 {
                reserve(1)
                bytes[count] = UInt8(value)
                count += 1
                return
            }
            grow(2, wide: true)
        }
        reserve(2)
        if value > 0xFFFF {
            units[count] = UInt16(0xD800 + (value - 0x10000) >> 10)
            units[count + 1] = UInt16(0xDC00 + (value - 0x10000) & 0x3FF)
            count += 2
        } else {
            units[count] = UInt16(value)
            count += 1
        }
    }

    /// The memory that the text needs.
    var byteCount: Int { isWide ? count * 2 : count }

    /// Adds the part of `input` between two indexes.
    mutating func append(_ input: JSRegExpInput, from start: Int, to end: Int) {
        guard start < end else { return }
        if let narrow = input.narrow {
            append(ascii: UnsafeBufferPointer(start: narrow + start, count: end - start))
        } else if let wide = input.wide {
            append(units: UnsafeBufferPointer(start: wide + start, count: end - start))
        }
    }

    var string: JSString {
        guard count > 0 else { return "" }
        return isWide
            ? JSString(units: UnsafeBufferPointer(start: units, count: count))
            : JSString(ascii: UnsafeBufferPointer(start: bytes, count: count))
    }
}
