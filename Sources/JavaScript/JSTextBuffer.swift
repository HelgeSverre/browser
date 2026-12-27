/// Collects the parts of a string. It keeps one byte for each character until the first one that is not
/// ASCII, and code units from then on.
struct JSTextBuffer: ~Copyable {
    /// The number of code units.
    private(set) var count = 0
    /// How many code units there is room for.
    private var capacity = 0
    private(set) var isWide = false
    private var storage: JSTextStorage?
    /// The memory of `storage`.
    private var memory = UnsafeMutableRawPointer(bitPattern: 1).unsafelyUnwrapped

    init() {}

    /// Calls `body` with a buffer that starts in memory on the stack, so that a short text allocates no more
    /// than its string.
    @inline(__always)
    static func build<Result>(_ body: (inout JSTextBuffer) throws -> Result) rethrows -> Result {
        try withUnsafeTemporaryAllocation(byteCount: 512, alignment: 16) { memory in
            var buffer = JSTextBuffer()
            buffer.memory = memory.baseAddress.unsafelyUnwrapped
            buffer.capacity = 512
            return try body(&buffer)
        }
    }

    @inline(__always)
    private var bytes: UnsafeMutablePointer<UInt8> { memory.assumingMemoryBound(to: UInt8.self) }
    @inline(__always)
    private var units: UnsafeMutablePointer<UInt16> { memory.assumingMemoryBound(to: UInt16.self) }

    /// Makes room for `added` more code units.
    @inline(__always)
    mutating func reserve(_ added: Int) {
        if added > capacity - count { grow(added, wide: isWide) }
    }

    @inline(never)
    private mutating func grow(_ added: Int, wide: Bool) {
        if wide, !isWide, storage == nil, (count + added) * 2 <= capacity {
            // The text stays on the stack. The last characters come first, because they move the furthest.
            for index in stride(from: count - 1, through: 0, by: -1) { units[index] = UInt16(bytes[index]) }
            capacity /= 2
            isWide = true
            return
        }
        let needed = max(count + added, count * 2, 64)
        // No string can add to the storage while the buffer does.
        let larger = JSTextStorage.make(count: .max, capacity: wide ? needed * 2 : needed)
        if count > 0 {
            if wide == isWide {
                UnsafeMutableRawPointer(larger.bytes)
                    .copyMemory(from: memory, byteCount: wide ? count * 2 : count)
            } else {
                JSString.widen(bytes, count, to: larger.units)
            }
        }
        storage = larger
        memory = UnsafeMutableRawPointer(larger.bytes)
        capacity = needed
        isWide = wide
    }

    /// Adds ASCII.
    @inline(__always)
    mutating func append(ascii source: UnsafeBufferPointer<UInt8>) {
        guard let start = source.baseAddress, source.count > 0 else { return }
        reserve(source.count)
        if isWide {
            JSString.widen(start, source.count, to: units + count)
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
                JSString.narrow(start, source.count, to: bytes + count)
                count += source.count
                return
            }
            grow(source.count, wide: true)
        }
        reserve(source.count)
        (units + count).update(from: start, count: source.count)
        count += source.count
    }

    @inline(__always)
    mutating func append(contentsOf text: JSString) {
        if let packed = text.packedWords {
            append(packed.word0, packed.word1, Int(packed.length))
        } else {
            text.withView { append($0, from: 0, to: $0.count) }
        }
    }

    /// Adds up to 16 characters of ASCII, the first one lowest.
    @inline(__always)
    mutating func append(_ word0: UInt64, _ word1: UInt64, _ length: Int) {
        // The two words are written whole, and what comes next replaces the rest.
        reserve(16)
        if isWide {
            for index in 0..<length {
                let word = index < 8 ? word0 : word1
                units[count + index] = UInt16(truncatingIfNeeded: word &>> UInt64((index & 7) * 8)) & 0xFF
            }
        } else {
            let end = memory + count
            var words = (word0.littleEndian, word1.littleEndian)
            withUnsafeBytes(of: &words) {
                end.copyMemory(from: $0.baseAddress.unsafelyUnwrapped, byteCount: 16)
            }
        }
        count += length
    }

    /// Adds the decimal text of a number.
    mutating func append(_ number: Double) {
        let integer = Int(truncatingIfNeeded: Int64(exactly: number) ?? .min)
        if integer >= 0, let packed = PackedASCII.integer(integer) {
            append(packed.word0, packed.word1, Int(packed.length))
        } else {
            append(contentsOf: JSNumber.text(from: number))
        }
    }

    /// Adds one ASCII character.
    @inline(__always)
    mutating func append(byte: UInt8) {
        reserve(1)
        if isWide { units[count] = UInt16(byte) } else { bytes[count] = byte }
        count += 1
    }

    /// Adds up to `count` ASCII characters to a text that has no others. `write` returns how many it wrote.
    @inline(__always)
    mutating func appendASCII(atMost count: Int, _ write: (UnsafeMutablePointer<UInt8>) -> Int) {
        assert(!isWide)
        reserve(count)
        self.count += write(bytes + self.count)
    }

    mutating func append(_ scalar: Unicode.Scalar) { appendCodePoint(scalar.value) }

    /// Adds a code point, which can be a surrogate. Two that end up side by side become a pair.
    @inline(__always)
    mutating func appendCodePoint(_ value: UInt32) {
        if value < 0x80 { append(byte: UInt8(truncatingIfNeeded: value)) } else { appendWide(value) }
    }

    private mutating func appendWide(_ value: UInt32) {
        if !isWide { grow(2, wide: true) }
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

    /// Adds the part of a text between two indexes.
    @inline(__always)
    mutating func append(_ input: JSTextView, from start: Int, to end: Int) {
        guard end - start > 8 else {
            for index in start..<end { appendCodePoint(input[index]) }
            return
        }
        if let narrow = input.narrow {
            append(ascii: UnsafeBufferPointer(start: narrow + start, count: end - start))
        } else if let wide = input.wide {
            append(units: UnsafeBufferPointer(start: wide + start, count: end - start))
        }
    }

    /// The text. The buffer is empty afterwards.
    var string: JSString {
        mutating get {
            let (count, isWide, size) = (count, isWide, byteCount)
            let room = isWide ? capacity * 2 : capacity
            self.count = 0
            capacity = 0
            self.isWide = false
            guard count > 0 else { return "" }
            let storage = storage.take()
            if let storage, isWide || size > JSString.maxInlineASCII, size + size / 4 + 32 >= room {
                storage.endWriting(at: size)
                return JSString(storage, count: count, isWide: isWide)
            }
            // A short text or one that leaves much of the memory unused gets memory of its own.
            return withExtendedLifetime(storage) {
                isWide
                    ? JSString(units: UnsafeBufferPointer(start: units, count: count))
                    : JSString(ascii: UnsafeBufferPointer(start: bytes, count: count))
            }
        }
    }
}
