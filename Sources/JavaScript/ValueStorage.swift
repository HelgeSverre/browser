extension UnsafePointer<JSValue> {
    /// Whether the value holds no reference, so that it can be overwritten without releasing it and
    /// copied byte by byte.
    @inline(__always)
    var holdsPlainData: Bool {
        switch pointee {
        case .number, .undefined, .null, .boolean: return true
        default: return false
        }
    }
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
/// The compiler puts the case of a value in the top bits of its last two bytes. Those of a number have
/// no other bits set. A reader still has to treat a value with an unexpected tag correctly, by looking
/// at the value itself.
struct JSValueWords {
    /// The bits of a number, or a Boolean in the lowest byte.
    var payload: Double
    var second: UInt64
    var tag: UInt16

    @_transparent
    static var numberTag: UInt16 { 0x2000 }
    @_transparent
    static var booleanTag: UInt16 { 0 }
    /// Values with a smaller tag are numbers and Booleans.
    @_transparent
    static var otherTags: UInt16 { 0x4000 }
    /// The payload of an object is its address.
    @_transparent
    static var objectTag: UInt16 { 0x8000 }
    /// `undefined` has this tag and no other bit set. `null` has it too, and a payload of 1.
    @_transparent
    static var undefinedTag: UInt16 { 0xC000 }
    /// Whether the value is a number, a Boolean, null or undefined. The last two have the largest tags.
    @_transparent
    var isPlain: Bool { Int16(bitPattern: tag &+ JSValueWords.otherTags) >= 0 }

    /// Whether the value is `undefined`. A value whose bits differ from the usual ones can be, too.
    @_transparent
    var isUndefined: Bool { tag == JSValueWords.undefinedTag && payload.bitPattern == 0 }

    /// Whether the two are the same value with the same references: the same object, or the same bits
    /// throughout. Equal values can differ in bits that their kind leaves unused.
    @inline(__always)
    func isSame(as other: JSValueWords) -> Bool {
        guard tag == other.tag, payload.bitPattern == other.payload.bitPattern else { return false }
        return tag == JSValueWords.objectTag || second == other.second
    }
}

extension UnsafeMutablePointer<JSValue> {
    /// Copies a value to memory without one.
    @inline(__always)
    func initializeCopy(of value: UnsafePointer<JSValue>) {
        if value.isPlain {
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
