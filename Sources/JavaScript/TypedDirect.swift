extension JSTypedElementKind {
    /// The number stored at an address. The kind is not one of the two for BigInts.
    @inline(__always)
    func number(at place: UnsafeRawPointer, littleEndian: Bool = true) -> Double {
        @inline(__always)
        func load<T: FixedWidthInteger & BitwiseCopyable>(_ type: T.Type) -> T {
            let bits = place.loadUnaligned(as: type)
            return littleEndian ? T(littleEndian: bits) : T(bigEndian: bits)
        }
        switch self {
        case .int8: return Double(load(Int8.self))
        case .uint8, .uint8Clamped: return Double(load(UInt8.self))
        case .int16: return Double(load(Int16.self))
        case .uint16: return Double(load(UInt16.self))
        case .int32: return Double(load(Int32.self))
        case .uint32: return Double(load(UInt32.self))
        case .float16: return JSBinary16.decode(load(UInt16.self))
        case .float32: return Double(Float32(bitPattern: load(UInt32.self)))
        case .float64, .bigInt64, .bigUint64: return Double(bitPattern: load(UInt64.self))
        }
    }

    /// Stores a number, converted to this kind, which is not one of the two for BigInts.
    @inline(__always)
    func store(_ number: Double, at place: UnsafeMutableRawPointer, littleEndian: Bool = true) {
        @inline(__always)
        func store<T: FixedWidthInteger & BitwiseCopyable>(_ bits: T) {
            place.storeBytes(of: littleEndian ? bits.littleEndian : bits.bigEndian, as: T.self)
        }
        switch self {
        case .int8, .uint8: store(UInt8(truncatingIfNeeded: JSNumber.toInt32(number)))
        case .uint8Clamped:
            // NaN is stored as zero.
            store(number > 0 ? UInt8(min(number, 255).rounded(.toNearestOrEven)) : 0)
        case .int16, .uint16: store(UInt16(truncatingIfNeeded: JSNumber.toInt32(number)))
        case .int32, .uint32: store(UInt32(bitPattern: JSNumber.toInt32(number)))
        case .float16: store(JSBinary16.encode(number))
        case .float32: store(Float32(number).bitPattern)
        case .float64, .bigInt64, .bigUint64: store(number.bitPattern)
        }
    }
}

extension JSTypedArray {
    /// Read a numeric element at a checked byte offset from the start of the buffer.
    @inline(__always)
    func ownedNumber(at offset: Int) -> Double? {
        guard !elementKind.isBigInt, let base = buffer.ownedBase else { return nil }
        return elementKind.number(at: base + offset)
    }

    /// The address of the first element, unless the buffer belongs to a host or is detached.
    @inline(__always)
    var start: UnsafeMutableRawPointer? { buffer.ownedBase.map { $0 + byteOffset } }

    /// Calls `body` with each number from `first` up to `end` and its index, until it returns true. Returns
    /// false if the elements are no numbers in memory of the engine.
    @inline(__always)
    func forEachNumber(from first: Int, to end: Int, _ body: (Double, Int) -> Bool) -> Bool {
        guard !elementKind.isBigInt, let start else { return false }
        let (kind, width) = (elementKind, elementKind.byteWidth)
        for index in first..<max(first, min(end, length)) {
            if body(kind.number(at: start + index &* width), index) { break }
        }
        return true
    }
}

/// The bodies of methods of typed arrays and views, for arguments that need no conversion which can run a
/// script.
enum JSTypedDirect {
    @inline(__always)
    private static func values(_ arguments: UnsafeRawPointer) -> UnsafePointer<JSValue> {
        arguments.assumingMemoryBound(to: JSValue.self)
    }

    /// Calls `body` with the typed array that is the receiver.
    @inline(__always)
    private static func withView(_ arguments: UnsafeRawPointer, _ body: (JSTypedArray) -> Bool) -> Bool {
        let receiver = values(arguments) - 1
        guard receiver.isObject else { return false }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in
            guard case .typedArray(let view) = object.builtinSlots, !object.isProxy else { return false }
            return body(view)
        }
    }

    static let length: JSDirectBody = { arguments, _, result, _ in
        withView(arguments) { JSDirect.store(.number(Double($0.isOutOfBounds ? 0 : $0.length)), in: result) }
    }

    static let at: JSDirectBody = { arguments, count, result, _ in
        withView(arguments) { view in
            let length = view.length
            guard !view.isOutOfBounds, !view.elementKind.isBigInt, let start = view.start,
                let index = JSDirect.integer(arguments, 0, of: count, -length - 1, length, fallback: 0)
            else { return false }
            let position = index < 0 ? index + length : index
            guard position >= 0, position < length else { return JSDirect.store(.undefined, in: result) }
            let place = start + position * view.elementKind.byteWidth
            return JSDirect.store(.number(view.elementKind.number(at: place)), in: result)
        }
    }

    static let indexOf: JSDirectBody = { arguments, count, result, interpreter in
        find(arguments, count, interpreter, orNaN: false).map {
            JSDirect.store(.number(Double($0)), in: result)
        } ?? false
    }

    static let includes: JSDirectBody = { arguments, count, result, interpreter in
        find(arguments, count, interpreter, orNaN: true).map {
            JSDirect.store(.boolean($0 >= 0), in: result)
        } ?? false
    }

    /// The index of a number, or -1 if no element has it. Nil if the general body has to look.
    @inline(__always)
    private static func find(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ interpreter: UnsafeRawPointer,
        orNaN: Bool
    ) -> Int? {
        var found = -1
        let isDone = withView(arguments) { view in
            let length = view.length
            guard let number = JSDirect.number(arguments, 0, of: count), !view.isOutOfBounds,
                let first = JSDirect.relativeIndex(arguments, 1, of: count, length, fallback: 0),
                JSArrayDirect.takeSteps(interpreter, for: length - first)
            else { return false }
            let findsNaN = orNaN && number.isNaN
            return view.forEachNumber(from: first, to: length) { element, index in
                guard element == number || (findsNaN && element.isNaN) else { return false }
                found = index
                return true
            }
        }
        return isDone ? found : nil
    }

    // MARK: DataView

    /// The place of a value of `width` bytes in the view that is the receiver, at the index that is the first
    /// argument. Nil if it is outside, or the general body has to find it.
    @inline(__always)
    private static func place(_ arguments: UnsafeRawPointer, _ count: Int, _ width: Int)
        -> UnsafeMutableRawPointer?
    {
        let receiver = values(arguments) - 1
        guard receiver.isObject, let index = JSDirect.number(arguments, 0, of: count), index >= 0,
            index < 0x1p53
        else { return nil }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in
            guard case .dataView(let view) = object.builtinSlots, !object.isProxy, !view.isOutOfBounds,
                let base = view.buffer.ownedBase, Int(index) <= view.byteLength - width
            else { return nil }
            return base + view.byteOffset + Int(index)
        }
    }

    @inline(__always)
    private static func isLittleEndian(_ arguments: UnsafeRawPointer, _ index: Int, _ count: Int) -> Bool {
        index < count && JSInterpreter.toBoolean(values(arguments)[index])
    }

    @inline(__always)
    private static func read(
        _ kind: JSTypedElementKind,
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer
    ) -> Bool {
        guard let place = place(arguments, count, kind.byteWidth) else { return false }
        let number = kind.number(at: place, littleEndian: isLittleEndian(arguments, 1, count))
        return JSDirect.store(.number(number), in: result)
    }

    @inline(__always)
    private static func write(
        _ kind: JSTypedElementKind,
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer
    ) -> Bool {
        guard let number = JSDirect.number(arguments, 1, of: count),
            let place = place(arguments, count, kind.byteWidth)
        else { return false }
        kind.store(number, at: place, littleEndian: isLittleEndian(arguments, 2, count))
        return JSDirect.store(.undefined, in: result)
    }

    /// The body of the `get` method of a view for a kind of numbers.
    static func getter(_ kind: JSTypedElementKind) -> JSDirectBody? {
        switch kind {
        case .int8: { arguments, count, result, _ in JSTypedDirect.read(.int8, arguments, count, result) }
        case .uint8: { arguments, count, result, _ in JSTypedDirect.read(.uint8, arguments, count, result) }
        case .int16: { arguments, count, result, _ in JSTypedDirect.read(.int16, arguments, count, result) }
        case .uint16: { arguments, count, result, _ in JSTypedDirect.read(.uint16, arguments, count, result) }
        case .int32: { arguments, count, result, _ in JSTypedDirect.read(.int32, arguments, count, result) }
        case .uint32: { arguments, count, result, _ in JSTypedDirect.read(.uint32, arguments, count, result) }
        case .float16:
            { arguments, count, result, _ in JSTypedDirect.read(.float16, arguments, count, result) }
        case .float32:
            { arguments, count, result, _ in JSTypedDirect.read(.float32, arguments, count, result) }
        case .float64:
            { arguments, count, result, _ in JSTypedDirect.read(.float64, arguments, count, result) }
        case .uint8Clamped, .bigInt64, .bigUint64: nil
        }
    }

    /// The body of its `set` method.
    static func setter(_ kind: JSTypedElementKind) -> JSDirectBody? {
        switch kind {
        case .int8: { arguments, count, result, _ in JSTypedDirect.write(.int8, arguments, count, result) }
        case .uint8: { arguments, count, result, _ in JSTypedDirect.write(.uint8, arguments, count, result) }
        case .int16: { arguments, count, result, _ in JSTypedDirect.write(.int16, arguments, count, result) }
        case .uint16:
            { arguments, count, result, _ in JSTypedDirect.write(.uint16, arguments, count, result) }
        case .int32: { arguments, count, result, _ in JSTypedDirect.write(.int32, arguments, count, result) }
        case .uint32:
            { arguments, count, result, _ in JSTypedDirect.write(.uint32, arguments, count, result) }
        case .float16:
            { arguments, count, result, _ in JSTypedDirect.write(.float16, arguments, count, result) }
        case .float32:
            { arguments, count, result, _ in JSTypedDirect.write(.float32, arguments, count, result) }
        case .float64:
            { arguments, count, result, _ in JSTypedDirect.write(.float64, arguments, count, result) }
        case .uint8Clamped, .bigInt64, .bigUint64: nil
        }
    }
}
