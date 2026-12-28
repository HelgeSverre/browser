extension UnsafePointer<JSValue> {
    /// Whether the value holds no reference, so that it can be overwritten without releasing it and
    /// copied byte by byte.
    @inline(__always)
    var holdsPlainData: Bool { words.pointee.isReferenceFree }
}

extension UnsafeMutablePointer<JSValue> {
    /// The object that the value is, without a reference of its own. It lives for as long
    /// as the value stays in this storage.
    @inline(__always)
    var unretainedObject: Unmanaged<JSObject>? {
        if case .object(let object) = pointee { return Unmanaged.passUnretained(object) }
        return nil
    }

    @inline(__always)
    var holdsPlainData: Bool { UnsafePointer(self).holdsPlainData }

    @inline(__always)
    func store(_ value: JSValue) {
        if holdsPlainData { initialize(to: value) } else { pointee = value }
    }

    /// Ends the values of a run of registers, most of which hold plain data.
    @inline(__always)
    func deinitializeRegisters(count: Int) {
        for index in 0..<count where !(self + index).holdsPlainData {
            (self + index).deinitialize(count: 1)
        }
    }
}

/// The parts of a `JSValue` in memory, for code that reads or writes them one by one.
///
/// The compiler puts the case of a value in the top three bits of byte 14 (`tag`), keeping `JSValue`
/// at 15 bytes (stride 16) so `JSScope.Binding` shares byte 15 for its flags and also has stride 16.
/// Numbers have no other tag bits set. A reader still has to treat a value with an unexpected tag
/// correctly, by looking at the value itself.
struct JSValueWords {
    /// The bits of a number, or a Boolean in the lowest byte.
    var payload: Double
    var upper: UInt32
    var high: UInt16
    var tag: UInt8

    @_transparent
    static var kindMask: UInt8 { 0xE0 }
    @_transparent
    static var numberTag: UInt8 { 0x20 }
    @_transparent
    static var booleanTag: UInt8 { 0 }
    /// Values with a smaller tag are numbers and Booleans.
    @_transparent
    static var otherTags: UInt8 { 0x40 }
    /// Inline 112-bit `JSBigInt` has this tag; heap `JSBigInt` has `0x41`.
    @_transparent
    static var smallBigIntTag: UInt8 { 0x40 }
    /// Every `JSString` has this tag in byte 14. In byte 13 (top byte of `high`), top two bits `0x40`
    /// mark heap strings (`narrow`/`wide`), while `0x00` (`packed`/`short`) and `0x80` (`empty`) are inline.
    @_transparent
    static var stringTag: UInt8 { 0x60 }
    /// The payload of an object is its address.
    @_transparent
    static var objectTag: UInt8 { 0x80 }
    /// `undefined` has this tag and no other bit set. `null` has it too, and a payload of 1.
    @_transparent
    static var undefinedTag: UInt8 { 0xC0 }
    /// Whether the value is a number, a Boolean, null or undefined. The last two have the largest tags.
    @_transparent
    var isPlain: Bool { Int8(bitPattern: tag &+ JSValueWords.otherTags) >= 0 }

    /// Whether the value is an inline string (`packed`, `short`, or `empty`), holding no heap reference
    /// and having canonical bits across all 15 bytes.
    @_transparent
    var isInlineString: Bool { tag == JSValueWords.stringTag && (high & 0xC000) != 0x4000 }

    /// The `PackedASCII` of an inline 1–13-byte ASCII string without copying or retaining `JSString`.
    /// Nil for empty, non-ASCII, heap strings, and all non-string values.
    @_transparent
    var inlinePackedASCII: PackedASCII? {
        guard tag == JSValueWords.stringTag else { return nil }
        let tagByte = high >> 8
        guard tagByte < 13 else { return nil }
        return PackedASCII(
            word0: payload.bitPattern,
            word1: UInt64(upper) | UInt64(high & 0xFF) << 32,
            length: UInt8(truncatingIfNeeded: tagByte &+ 1),
            state: 1
        )
    }

    /// Whether the value owns no heap reference (plain values, inline strings, and inline 112-bit BigInts).
    @_transparent
    var isReferenceFree: Bool { isPlain || isInlineString || tag == JSValueWords.smallBigIntTag }

    /// Whether the value is `undefined`. A value whose bits differ from the usual ones can be, too.
    @_transparent
    var isUndefined: Bool { tag == JSValueWords.undefinedTag && payload.bitPattern == 0 }

    /// Whether the two are the same value with the same references: the same object, or the same bits
    /// throughout. Equal values can differ in bits that their kind leaves unused.
    @inline(__always)
    func isSame(as other: JSValueWords) -> Bool {
        guard tag == other.tag, payload.bitPattern == other.payload.bitPattern else { return false }
        return tag == JSValueWords.objectTag || tag < JSValueWords.otherTags
            || (upper == other.upper && high == other.high)
    }
}

extension UnsafeMutablePointer<JSValue> {
    /// Copies a number, Boolean, or object (whose bytes 8..13 are unused by Swift's enum layout).
    /// Do not call for `undefined` or `null`, whose enum switch inspects bytes 8..13 for zero.
    @_transparent
    func copyPayloadAndTag(from value: UnsafePointer<JSValue>) {
        words.pointee.payload = value.words.pointee.payload
        words.pointee.tag = value.words.pointee.tag
    }

    /// Copies a value to memory without one.
    @inline(__always)
    func initializeCopy(of value: UnsafePointer<JSValue>) {
        if value.isNumberOrBoolean {
            copyPayloadAndTag(from: value)
        } else if value.words.pointee.isReferenceFree {
            words.initialize(to: value.words.pointee)
        } else {
            initialize(to: value.pointee)
        }
    }

    /// Copies values to memory without any that does not overlap theirs.
    @inline(__always)
    func initializeCopies(of values: UnsafePointer<JSValue>, count: Int) {
        for index in 0..<count { (self + index).initializeCopy(of: values + index) }
    }
}

extension UnsafeBufferPointer<JSValue> {
    /// Whether one of the values is an object.
    @inline(__always)
    var containObject: Bool {
        for index in 0..<count where (baseAddress.unsafelyUnwrapped + index).isObject { return true }
        return false
    }

    /// The values with references of their own.
    var copies: [JSValue] {
        guard let baseAddress, count > 0 else { return [] }
        return [JSValue](unsafeUninitializedCapacity: count) { copies, initialized in
            copies.baseAddress.unsafelyUnwrapped.initializeCopies(of: baseAddress, count: count)
            initialized = count
        }
    }
}
