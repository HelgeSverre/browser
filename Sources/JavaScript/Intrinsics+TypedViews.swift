/// Swift's Float16 is unavailable on Intel Macs. Round binary64 directly
/// to binary16 to avoid double rounding through binary32.
enum JSBinary16 {
    static func round(_ value: Double) -> Double { decode(encode(value)) }

    static func encode(_ value: Double) -> UInt16 {
        let sign: UInt16 = value.sign == .minus ? 0x8000 : 0
        if value.isNaN { return 0x7e00 }
        if value.magnitude >= 65520 { return sign | 0x7c00 }
        if value.magnitude < 0x1p-14 {
            return sign | UInt16((value.magnitude * 0x1p24).rounded(.toNearestOrEven))
        }
        // The hidden bit is included in the rounded significand. Adding it
        // to the biased exponent minus one carries rounding into the exponent.
        let significand = UInt16((value.significand * 1024).rounded(.toNearestOrEven))
        let exponent = UInt16(value.exponent + 14) << 10
        return sign | (exponent + significand)
    }

    static func decode(_ bits: UInt16) -> Double {
        let sign: FloatingPointSign = bits & 0x8000 == 0 ? .plus : .minus
        let exponent = Int(bits >> 10 & 31)
        let fraction = Double(bits & 1023)
        if exponent == 31 { return fraction == 0 ? (sign == .minus ? -.infinity : .infinity) : .nan }
        let significand = exponent == 0 ? fraction : 1024 + fraction
        return Double(sign: sign, exponent: max(exponent, 1) - 25, significand: significand)
    }
}

/// Integer-indexed views and DataView use the same element encodings.
package enum JSTypedElementKind: String, CaseIterable, Sendable {
    case int8 = "Int8Array"
    case uint8 = "Uint8Array"
    case uint8Clamped = "Uint8ClampedArray"
    case int16 = "Int16Array"
    case uint16 = "Uint16Array"
    case int32 = "Int32Array"
    case uint32 = "Uint32Array"
    case float16 = "Float16Array"
    case float32 = "Float32Array"
    case float64 = "Float64Array"
    case bigInt64 = "BigInt64Array"
    case bigUint64 = "BigUint64Array"

    var isBigInt: Bool { self == .bigInt64 || self == .bigUint64 }

    func convert(_ value: JSValue, in interpreter: JSInterpreter) throws -> JSValue {
        if isBigInt { return .bigInt(try interpreter.toBigInt(value)) }
        return .number(try interpreter.toNumber(value))
    }

    var byteWidth: Int {
        switch self {
        case .int8, .uint8, .uint8Clamped: 1
        case .int16, .uint16, .float16: 2
        case .int32, .uint32, .float32: 4
        case .float64, .bigInt64, .bigUint64: 8
        }
    }

    func read(from buffer: JSArrayBuffer, at offset: Int, littleEndian: Bool = UInt16(1).littleEndian == 1)
        throws -> JSValue
    {
        func load<T: FixedWidthInteger & BitwiseCopyable>(_ type: T.Type) throws -> T {
            let bits = try buffer.integer(at: offset, as: type)
            return littleEndian ? T(littleEndian: bits) : T(bigEndian: bits)
        }
        switch self {
        case .int8: return .number(Double(try load(Int8.self)))
        case .uint8, .uint8Clamped: return .number(Double(try load(UInt8.self)))
        case .int16: return .number(Double(try load(Int16.self)))
        case .uint16: return .number(Double(try load(UInt16.self)))
        case .int32: return .number(Double(try load(Int32.self)))
        case .uint32: return .number(Double(try load(UInt32.self)))
        case .float16: return .number(JSBinary16.decode(try load(UInt16.self)))
        case .float32: return .number(Double(Float32(bitPattern: try load(UInt32.self))))
        case .float64: return .number(Double(bitPattern: try load(UInt64.self)))
        case .bigInt64, .bigUint64:
            return .bigInt(JSBigInt(bitPattern: try load(UInt64.self), signed: self == .bigInt64))
        }
    }

    func write(
        _ value: JSValue,
        to buffer: JSArrayBuffer,
        at offset: Int,
        littleEndian: Bool = UInt16(1).littleEndian == 1
    ) throws {
        func store<T: FixedWidthInteger & BitwiseCopyable>(_ bits: T) throws {
            try buffer.replaceInteger(littleEndian ? bits.littleEndian : bits.bigEndian, at: offset)
        }
        switch (self, value) {
        case (.int8, .number(let value)), (.uint8, .number(let value)):
            try store(UInt8(truncatingIfNeeded: JSNumber.toUint32(value)))
        case (.uint8Clamped, .number(let value)):
            let clamped = value.isNaN ? 0 : min(max(value, 0), 255)
            try store(UInt8(clamped.rounded(.toNearestOrEven)))
        case (.int16, .number(let value)), (.uint16, .number(let value)):
            try store(UInt16(truncatingIfNeeded: JSNumber.toUint32(value)))
        case (.int32, .number(let value)), (.uint32, .number(let value)): try store(JSNumber.toUint32(value))
        case (.float16, .number(let value)): try store(JSBinary16.encode(value))
        case (.float32, .number(let value)): try store(Float32(value).bitPattern)
        case (.float64, .number(let value)): try store(value.bitPattern)
        case (.bigInt64, .bigInt(let integer)), (.bigUint64, .bigInt(let integer)):
            try store(integer.lowWord)
        default: throw JSError.type("invalid numeric type for typed array element")
        }
    }

    func byteLength(for length: Int) throws -> Int {
        guard length >= 0, length <= JSArrayBuffer.maximumByteLength / byteWidth else {
            throw JSError.range("\(rawValue) length exceeds the supported limit")
        }
        return length * byteWidth
    }
}

final class JSTypedArray {
    let bufferObject: JSObject
    let buffer: JSArrayBuffer
    let byteOffset: Int
    let elementKind: JSTypedElementKind
    /// The view was created without a length on a resizable buffer and spans what remains of it.
    let tracksLength: Bool
    let isResizable: Bool
    private let fixedLength: Int

    init(
        bufferObject: JSObject,
        buffer: JSArrayBuffer,
        byteOffset: Int,
        length: Int?,
        elementKind: JSTypedElementKind
    ) {
        self.bufferObject = bufferObject
        self.buffer = buffer
        self.byteOffset = byteOffset
        self.elementKind = elementKind
        tracksLength = length == nil
        isResizable = buffer.isResizable
        fixedLength = length ?? 0
    }

    /// `TypedArrayLength`. A resize can change it unless the buffer has a fixed length.
    @inline(__always)
    var length: Int { isResizable ? currentLength : fixedLength }

    private var currentLength: Int {
        if isOutOfBounds { return 0 }
        return tracksLength ? (buffer.byteLength - byteOffset) / elementKind.byteWidth : fixedLength
    }

    /// The place of an element in the buffer, or nil if there is no element with this key.
    @inline(__always)
    func offset(of key: Double) -> Int? {
        guard let index = Int(exactly: key), index >= 0, !isOutOfBounds, index < length else { return nil }
        return byteOffset + index * elementKind.byteWidth
    }

    var byteLength: Int { length * elementKind.byteWidth }
    var isDetached: Bool { buffer.isDetached }

    /// `IsTypedArrayOutOfBounds`: the buffer is detached or shorter than the range of the view.
    @inline(__always)
    var isOutOfBounds: Bool { buffer.isDetached || (isResizable && exceedsBuffer) }

    private var exceedsBuffer: Bool {
        byteOffset + fixedLength * elementKind.byteWidth > buffer.byteLength
    }

    func requireInBounds() throws {
        guard isOutOfBounds else { return }
        throw JSError.type(isDetached ? "ArrayBuffer is detached" : "typed array is out of bounds")
    }

    @inline(__always)
    private static func fastToUint32(_ value: Double) -> UInt32 {
        if value >= 0, value < 4_294_967_296, value.rounded(.towardZero) == value {
            return UInt32(value)
        }
        return JSNumber.toUint32(value)
    }

    @inline(__always)
    private static func fastToInt32(_ value: Double) -> Int32 {
        if value >= -2_147_483_648, value < 2_147_483_648, value.rounded(.towardZero) == value {
            return Int32(value)
        }
        return Int32(bitPattern: JSNumber.toUint32(value))
    }

    @inline(__always)
    func element(at index: Int) throws -> JSValue? {
        guard index >= 0, index < length else { return nil }
        if let base = buffer.ownedBase {
            let width = elementKind.byteWidth
            let offset = byteOffset + index * width
            switch elementKind {
            case .float32:
                return .number(Double(base.loadUnaligned(fromByteOffset: offset, as: Float32.self)))
            case .float64:
                return .number(base.loadUnaligned(fromByteOffset: offset, as: Double.self))
            case .int32:
                return .number(Double(base.loadUnaligned(fromByteOffset: offset, as: Int32.self)))
            case .uint32:
                return .number(Double(base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            case .uint16:
                return .number(Double(base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
            case .int16:
                return .number(Double(base.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
            case .uint8, .uint8Clamped:
                return .number(Double(base.load(fromByteOffset: offset, as: UInt8.self)))
            case .int8:
                return .number(Double(base.load(fromByteOffset: offset, as: Int8.self)))
            case .float16:
                return .number(JSBinary16.decode(base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
            case .bigInt64:
                return .bigInt(
                    JSBigInt(
                        bitPattern: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self),
                        signed: true
                    )
                )
            case .bigUint64:
                return .bigInt(
                    JSBigInt(
                        bitPattern: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self),
                        signed: false
                    )
                )
            }
        }
        guard !isDetached else { return nil }
        return try elementKind.read(from: buffer, at: byteOffset + index * elementKind.byteWidth)
    }

    func fill(_ value: JSValue, from start: Int, to end: Int) throws {
        // Converting any of the three arguments can detach or shrink the view, even for an empty range.
        try requireInBounds()
        let end = min(end, length)
        guard start < end else { return }
        try setElement(at: start, to: value)
        guard end - start > 1 else { return }
        let width = elementKind.byteWidth
        let firstByte = byteOffset + start * width
        let endByte = byteOffset + end * width
        try buffer.repeatPrefix(of: firstByte..<endByte, length: width)
    }

    @inline(__always)
    func setElement(at index: Int, to value: JSValue) throws {
        guard index >= 0, index < length else { return }
        if let base = buffer.ownedBase {
            let offset = byteOffset + index * elementKind.byteWidth
            switch (elementKind, value) {
            case (.float32, .number(let number)):
                base.storeBytes(of: Float32(number), toByteOffset: offset, as: Float32.self)
                return
            case (.float64, .number(let number)):
                base.storeBytes(of: number, toByteOffset: offset, as: Double.self)
                return
            case (.int32, .number(let number)):
                base.storeBytes(of: Self.fastToInt32(number), toByteOffset: offset, as: Int32.self)
                return
            case (.uint32, .number(let number)):
                base.storeBytes(of: Self.fastToUint32(number), toByteOffset: offset, as: UInt32.self)
                return
            case (.uint16, .number(let number)):
                base.storeBytes(
                    of: UInt16(truncatingIfNeeded: Self.fastToUint32(number)),
                    toByteOffset: offset,
                    as: UInt16.self
                )
                return
            case (.int16, .number(let number)):
                base.storeBytes(
                    of: Int16(truncatingIfNeeded: Self.fastToUint32(number)),
                    toByteOffset: offset,
                    as: Int16.self
                )
                return
            case (.uint8, .number(let number)):
                let byte =
                    number >= 0 && number < 256 && number.rounded(.towardZero) == number
                    ? UInt8(number) : UInt8(truncatingIfNeeded: JSNumber.toUint32(number))
                base.storeBytes(of: byte, toByteOffset: offset, as: UInt8.self)
                return
            case (.int8, .number(let number)):
                let byte = UInt8(truncatingIfNeeded: Self.fastToUint32(number))
                base.storeBytes(of: byte, toByteOffset: offset, as: UInt8.self)
                return
            case (.uint8Clamped, .number(let number)):
                let byte: UInt8
                if number >= 0 && number <= 255 {
                    byte = UInt8(number.rounded(.toNearestOrEven))
                } else if number > 255 {
                    byte = 255
                } else {
                    byte = 0
                }
                base.storeBytes(of: byte, toByteOffset: offset, as: UInt8.self)
                return
            case (.float16, .number(let number)):
                base.storeBytes(of: JSBinary16.encode(number), toByteOffset: offset, as: UInt16.self)
                return
            case (.bigInt64, .bigInt(let integer)), (.bigUint64, .bigInt(let integer)):
                base.storeBytes(of: integer.lowWord, toByteOffset: offset, as: UInt64.self)
                return
            default:
                throw JSError.type("invalid numeric type for typed array element")
            }
        }
        guard !isDetached else { return }
        let offset = byteOffset + index * elementKind.byteWidth
        try elementKind.write(value, to: buffer, at: offset)
    }
}

final class JSDataView {
    let bufferObject: JSObject
    let buffer: JSArrayBuffer
    let byteOffset: Int
    /// Nil when the view spans what remains of a resizable buffer.
    private let fixedLength: Int?

    init(bufferObject: JSObject, buffer: JSArrayBuffer, byteOffset: Int, byteLength: Int?) {
        self.bufferObject = bufferObject
        self.buffer = buffer
        self.byteOffset = byteOffset
        fixedLength = byteLength
    }

    var tracksLength: Bool { fixedLength == nil }
    var byteLength: Int { isOutOfBounds ? 0 : fixedLength ?? buffer.byteLength - byteOffset }
    var isOutOfBounds: Bool {
        buffer.isDetached || byteOffset + (fixedLength ?? 0) > buffer.byteLength
    }

    func requireInBounds() throws {
        guard isOutOfBounds else { return }
        throw JSError.type(buffer.isDetached ? "ArrayBuffer is detached" : "DataView is out of bounds")
    }
}

/// A checked view of an ArrayBuffer suitable for host APIs such as text codecs.
struct JSBufferSource {
    let bufferObject: JSObject
    let buffer: JSArrayBuffer
    let byteOffset: Int
    let byteLength: Int

    func copiedBytes() throws -> [UInt8] {
        guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        return try buffer.copiedBytes(in: byteOffset..<(byteOffset + byteLength))
    }

    /// Borrows the raw bytes inside this view without allocating for owned storage.
    /// `body` must not re-enter JavaScript or detach/resize the backing buffer.
    @inline(__always)
    func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) throws -> Result {
        guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        return try buffer.withUnsafeBytes(in: byteOffset..<(byteOffset + byteLength), body)
    }

    func replaceBytes(_ bytes: [UInt8], at offset: Int = 0) throws {
        guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        guard offset >= 0, offset <= byteLength, bytes.count <= byteLength - offset else {
            throw JSError.range("buffer source range is out of bounds")
        }
        try buffer.replaceBytes(bytes, at: byteOffset + offset)
    }
}

extension JSInterpreter {
    /// Resolve the brand and range before any argument conversion that might detach the
    /// buffer. JSBufferSource checks attachment when the bytes are actually read or written.
    /// Web IDL rejects resizable buffers for arguments without `[AllowResizable]`, which no
    /// caller has, so the range cannot change in between.
    func bufferSource(of value: JSValue, operation: String) throws -> JSBufferSource {
        let object = try bufferObject(of: value, operation: operation)
        let storage = object.arrayBuffer ?? object.typedArray?.buffer ?? object.dataView?.buffer
        if storage?.isResizable == true {
            throw JSError.type("\(operation) requires a buffer with a fixed length")
        }
        if let buffer = object.arrayBuffer {
            return JSBufferSource(
                bufferObject: object,
                buffer: buffer,
                byteOffset: 0,
                byteLength: buffer.byteLength
            )
        }
        if let view = object.typedArray {
            return JSBufferSource(
                bufferObject: view.bufferObject,
                buffer: view.buffer,
                byteOffset: view.byteOffset,
                byteLength: view.byteLength
            )
        }
        if let view = object.dataView {
            return JSBufferSource(
                bufferObject: view.bufferObject,
                buffer: view.buffer,
                byteOffset: view.byteOffset,
                byteLength: view.byteLength
            )
        }
        throw JSError.type("\(operation) requires an ArrayBuffer or view")
    }

    private func viewIndex(_ value: JSValue, operation: String) throws -> Int {
        if case .undefined = value { return 0 }
        let index = try toIntegerOrInfinity(value)
        guard index.isFinite, index >= 0, index <= Double(JSArrayBuffer.maximumByteLength) else {
            throw JSError.range("\(operation) must be a valid index")
        }
        return Int(index)
    }

    private func checkedViewRange(
        _ buffer: JSArrayBuffer,
        byteOffset: Int,
        byteLength: Int,
        operation: String
    ) throws {
        guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        guard byteOffset >= 0, byteOffset <= buffer.byteLength,
            byteLength >= 0, byteLength <= buffer.byteLength - byteOffset
        else { throw JSError.range("\(operation) is outside the backing buffer") }
    }

    func makeTypedArray(
        _ kind: JSTypedElementKind,
        bufferObject: JSObject,
        byteOffset: Int,
        length: Int?,
        prototype: JSObject? = nil
    ) throws -> JSObject {
        let buffer = try attachedArrayBuffer(of: .object(bufferObject), operation: kind.rawValue)
        assert(length != nil || buffer.isResizable, "a fixed-length buffer needs a view length")
        try checkedViewRange(
            buffer,
            byteOffset: byteOffset,
            byteLength: kind.byteLength(for: length ?? 0),
            operation: kind.rawValue
        )
        let object = makeObject(
            prototype: prototype ?? typedArrayIntrinsics[kind]?.prototype,
            kind: .typedArray
        )
        object.typedArray = JSTypedArray(
            bufferObject: bufferObject,
            buffer: buffer,
            byteOffset: byteOffset,
            length: length,
            elementKind: kind
        )
        return object
    }

    func allocateTypedArray(_ kind: JSTypedElementKind, length: Int, prototype: JSObject) throws
        -> JSObject
    {
        let size = try kind.byteLength(for: length)
        let buffer = makeObject(prototype: arrayBufferPrototype, kind: .arrayBuffer)
        buffer.arrayBuffer = try JSArrayBuffer(byteLength: size)
        return try makeTypedArray(
            kind,
            bufferObject: buffer,
            byteOffset: 0,
            length: length,
            prototype: prototype
        )
    }

    func makeTypedArray(_ kind: JSTypedElementKind, copying bytes: [UInt8]) throws -> JSObject {
        guard bytes.count.isMultiple(of: kind.byteWidth) else {
            throw JSError.range("invalid typed array buffer length")
        }
        let buffer = try makeArrayBuffer(copying: bytes)
        return try makeTypedArray(
            kind,
            bufferObject: buffer,
            byteOffset: 0,
            length: bytes.count / kind.byteWidth
        )
    }

    /// A buffer or view can come from another realm.
    func bufferObject(of value: JSValue, operation: String) throws -> JSObject {
        let object = try requireObject(value, operation)
        return object.resolvingView
    }

    func typedArraySource(_ kind: JSTypedElementKind, of value: JSValue, operation: String) throws
        -> JSBufferSource
    {
        let object = try bufferObject(of: value, operation: operation)
        let view = try typedArray(of: .object(object), operation: operation)
        guard view.elementKind == kind else {
            throw JSError.type("\(operation) requires a \(kind.rawValue)")
        }
        return try bufferSource(of: value, operation: operation)
    }

    func typedArray(of value: JSValue, operation: String) throws -> JSTypedArray {
        let object = try requireObject(value, operation)
        guard let view = object.typedArray else { throw JSError.type("\(operation) requires a typed array") }
        return view
    }

    private func dataView(of value: JSValue, operation: String) throws -> JSDataView {
        let object = try requireObject(value, operation)
        guard let view = object.dataView else { throw JSError.type("\(operation) requires a DataView") }
        return view
    }

    /// Copy element values without consulting user-defined properties. Only set
    /// snapshots aliased input. Slice must observe preceding writes by a custom species.
    private func copyElements(
        from source: JSTypedArray,
        range: Range<Int>,
        to target: JSTypedArray,
        offset: Int = 0,
        snapshot: Bool = false
    ) throws {
        try source.requireInBounds()
        guard source.elementKind.isBigInt == target.elementKind.isBigInt else {
            throw JSError.type("cannot mix BigInt and Number typed arrays")
        }
        let start = source.byteOffset + range.lowerBound * source.elementKind.byteWidth
        let end = start + range.count * source.elementKind.byteWidth
        let shared = source.buffer === target.buffer
        if source.elementKind == target.elementKind {
            let destination = target.byteOffset + offset * target.elementKind.byteWidth
            // Slice copies bytes forward, including NaN payloads. When the first
            // write overlaps later input, each subsequent block repeats that prefix.
            if shared && !snapshot && start < destination && destination < end {
                let prefix = try source.buffer.copiedBytes(in: start..<destination)
                try target.buffer.replaceBytes(prefix, at: destination)
                try target.buffer.repeatPrefix(
                    of: destination..<(destination + end - start),
                    length: prefix.count
                )
            } else {
                try target.buffer.replaceBytes(source.buffer.copiedBytes(in: start..<end), at: destination)
            }
            return
        }
        let input: JSArrayBuffer
        let inputOffset: Int
        if snapshot && shared {
            input = try JSArrayBuffer(copying: source.buffer.copiedBytes(in: start..<end))
            inputOffset = 0
        } else {
            input = source.buffer
            inputOffset = start
        }
        if !source.elementKind.isBigInt, let from = input.ownedBase, let to = target.start {
            // A write can change an element that is read later, so each one is copied by itself.
            try step(count: range.count)
            let (kind, targetKind) = (source.elementKind, target.elementKind)
            let (width, targetWidth) = (kind.byteWidth, targetKind.byteWidth)
            for index in 0..<min(range.count, target.length - offset) {
                let number = kind.number(at: from + inputOffset + index * width)
                targetKind.store(number, at: to + (offset + index) * targetWidth)
            }
            return
        }
        for index in 0..<range.count {
            try step()
            let byteIndex = inputOffset + index * source.elementKind.byteWidth
            let value = try source.elementKind.read(from: input, at: byteIndex)
            try target.setElement(at: offset + index, to: value)
        }
    }

    private func setTypedArray(_ target: JSTypedArray, source: JSValue, offset: Double) throws {
        guard offset >= 0 else { throw JSError.range("negative typed array offset") }
        try target.requireInBounds()
        let targetLength = target.length
        let object = try toObject(source)
        if let view = object.typedArray {
            try view.requireInBounds()
            guard offset <= Double(targetLength - view.length) else {
                throw JSError.range("typed array source is too large")
            }
            try copyElements(
                from: view,
                range: 0..<view.length,
                to: target,
                offset: Int(offset),
                snapshot: true
            )
            return
        }
        let length = Int(try lengthOfArrayLike(object))
        guard offset <= Double(targetLength - length) else {
            throw JSError.range("typed array source is too large")
        }
        for index in 0..<length {
            try step()
            let value = try target.elementKind.convert(element(of: object, at: Double(index)), in: self)
            try target.setElement(at: Int(offset) + index, to: value)
        }
    }

    /// Iterable inputs are collected before construction. Array-like properties are
    /// read one at a time, interleaved with any mapping and writes.
    private func typedArrayElements(_ source: JSValue) throws -> (Int, (Int) throws -> JSValue) {
        let method = try getValue(source, .symbol(symbols.iterator))
        if JSInterpreter.isNullish(method) {
            let object = try toObject(source)
            let length = Int(try lengthOfArrayLike(object))
            return (length, { index in try self.element(of: object, at: Double(index)) })
        }
        var values: [JSValue] = []
        try forEachValue(of: source, method: method) { values.append($0) }
        return (values.count, { values[$0] })
    }

    private func typedArrayFrom(_ this: JSValue, _ arguments: UnsafeBufferPointer<JSValue>) throws -> JSValue
    {
        guard case .object(let constructor) = this, JSInterpreter.isConstructor(constructor) else {
            throw JSError.type("TypedArray.from requires a constructor")
        }
        let mapped = try arrayFromMapper(arguments, operation: "TypedArray.from")
        let (length, element) = try typedArrayElements(arguments.at(0))
        let target = try constructObject(constructor, [.number(Double(length))])
        guard let view = target.typedArray, !view.isOutOfBounds, view.length >= length else {
            throw JSError.type("TypedArray.from requires a typed array of sufficient length")
        }
        for index in 0..<length {
            try step()
            let value = try mapped(element(index), Double(index))
            _ = try typedArraySet(target, index: index, value: value)
        }
        return .object(target)
    }

    private func typedArrayConstructor(
        _ kind: JSTypedElementKind,
        arguments: UnsafeBufferPointer<JSValue>,
        newTarget: JSObject?,
        default prototype: JSObject
    ) throws -> JSObject {
        guard let newTarget else { throw JSError.type("\(kind.rawValue) requires 'new'") }
        let first = arguments.at(0)
        guard case .object(let object) = first else {
            let count = try viewIndex(first, operation: kind.rawValue)
            return try allocateTypedArray(
                kind,
                length: count,
                prototype: self.prototype(forNew: newTarget, default: prototype)
            )
        }
        let instancePrototype = try self.prototype(forNew: newTarget, default: prototype)
        if let buffer = object.arrayBuffer {
            let offset = try viewIndex(arguments.at(1), operation: kind.rawValue)
            guard offset.isMultiple(of: kind.byteWidth) else { throw JSError.range("misaligned byte offset") }
            let length: Int?
            if case .undefined = arguments.at(2) {
                guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
                guard offset <= buffer.byteLength,
                    buffer.isResizable || buffer.byteLength.isMultiple(of: kind.byteWidth)
                else {
                    throw JSError.range("invalid typed array buffer length")
                }
                length = buffer.isResizable ? nil : (buffer.byteLength - offset) / kind.byteWidth
            } else {
                length = try viewIndex(arguments.at(2), operation: kind.rawValue)
            }
            return try makeTypedArray(
                kind,
                bufferObject: object,
                byteOffset: offset,
                length: length,
                prototype: instancePrototype
            )
        }
        if let source = object.typedArray {
            try source.requireInBounds()
            let result = try allocateTypedArray(kind, length: source.length, prototype: instancePrototype)
            let target = try typedArray(of: .object(result), operation: kind.rawValue)
            try copyElements(from: source, range: 0..<source.length, to: target)
            return result
        }
        let (length, element) = try typedArrayElements(first)
        let result = try allocateTypedArray(kind, length: length, prototype: instancePrototype)
        for index in 0..<length {
            try step()
            _ = try typedArraySet(result, index: index, value: element(index))
        }
        return result
    }

    private func typedArrayRange(
        _ this: JSValue,
        _ arguments: UnsafeBufferPointer<JSValue>,
        copy: Bool
    ) throws -> JSValue {
        let object = try requireObject(this, "TypedArray")
        let source = try typedArray(of: this, operation: "TypedArray")
        if copy && source.isOutOfBounds { throw JSError.type("ArrayBuffer is detached") }
        let length = source.isOutOfBounds ? 0 : Double(source.length)
        let first = Int(try relativeIndex(arguments.at(0), length: length, fallback: 0))
        let end = Int(try relativeIndex(arguments.at(1), length: length, fallback: length))
        let count = max(end - first, 0)
        guard let (prototype, defaultConstructor) = typedArrayIntrinsics[source.elementKind] else {
            throw JSError.type("missing typed array constructor")
        }
        if !source.isResizable, !source.isDetached, object.prototype === prototype, object.shape.isEmptyRoot,
            arrayIntrinsics.speciesIsIntact(source.elementKind)
        {
            if copy {
                let result = try allocateTypedArray(source.elementKind, length: count, prototype: prototype)
                if count > 0, let target = result.typedArray {
                    try copyElements(from: source, range: first..<end, to: target)
                }
                return .object(result)
            }
            return .object(
                try makeTypedArray(
                    source.elementKind,
                    bufferObject: source.bufferObject,
                    byteOffset: source.byteOffset + first * source.elementKind.byteWidth,
                    length: count,
                    prototype: prototype
                )
            )
        }
        let species = try speciesConstructor(object, default: defaultConstructor)
        let offset = source.byteOffset + first * source.elementKind.byteWidth
        let size = JSValue.number(Double(count))
        var args: [JSValue] = copy ? [size] : [.object(source.bufferObject), .number(Double(offset))]
        if case .undefined = arguments.at(1), !copy, source.tracksLength {
            // The subarray keeps tracking the length of the buffer.
        } else if !copy {
            args.append(size)
        }
        let result = try constructObject(species, args)
        guard let target = result.typedArray, !target.isOutOfBounds, !copy || target.length >= count,
            target.elementKind.isBigInt == source.elementKind.isBigInt
        else {
            throw JSError.type("invalid typed array species result")
        }
        if copy && count > 0 {
            // Species construction can shrink the source. Copy the part that remains.
            try source.requireInBounds()
            let remaining = min(end, source.length)
            if first < remaining { try copyElements(from: source, range: first..<remaining, to: target) }
        }
        return .object(result)
    }

    @inline(__always)
    func typedArrayGet(_ object: JSObject, index: Int) throws -> JSValue {
        guard let view = object.typedArray else { return .undefined }
        return try view.element(at: index) ?? .undefined
    }

    @inline(__always)
    func typedArraySet(_ object: JSObject, index: Int, value: JSValue) throws -> Bool {
        guard let view = object.typedArray else { return false }
        if !view.elementKind.isBigInt, case .number = value {
            try view.setElement(at: index, to: value)
        } else {
            try view.setElement(at: index, to: view.elementKind.convert(value, in: self))
        }
        return true
    }

    func typedArrayIndex(_ key: JSPropertyKey) -> JSIntegerIndexedKey? {
        guard case .string(let name) = key else { return nil }
        return JSObject.integerIndexedKey(name)
    }

    func integerIndexedProperty(_ object: JSObject, _ key: JSPropertyKey) -> JSIntegerIndexedKey? {
        guard object.typedArray != nil else { return nil }
        return typedArrayIndex(key)
    }
}

extension JSInterpreter {
    func makeDataView(
        bufferObject: JSObject,
        byteOffset: Int,
        byteLength: Int?,
        prototype: JSObject? = nil
    ) throws -> JSObject {
        let buffer = try attachedArrayBuffer(of: .object(bufferObject), operation: "DataView")
        assert(byteLength != nil || buffer.isResizable, "a fixed-length buffer needs a view length")
        try checkedViewRange(
            buffer,
            byteOffset: byteOffset,
            byteLength: byteLength ?? 0,
            operation: "DataView"
        )
        let object = makeObject(prototype: prototype ?? dataViewPrototype, kind: .dataView)
        object.dataView = JSDataView(
            bufferObject: bufferObject,
            buffer: buffer,
            byteOffset: byteOffset,
            byteLength: byteLength
        )
        return object
    }

    private func installDataViewMethods(_ prototype: JSObject) {
        for scalar in JSTypedElementKind.allCases where scalar != .uint8Clamped {
            let suffix = scalar.rawValue.dropLast("Array".count)
            for write in [false, true] {
                let name = (write ? "set" : "get") + suffix
                let operation = "DataView.prototype." + name
                let direct = write ? JSTypedDirect.setter(scalar) : JSTypedDirect.getter(scalar)
                method(prototype, name, write ? 2 : 1, direct: direct) { interpreter, this, arguments, _ in
                    let view = try interpreter.dataView(of: this, operation: operation)
                    let relative = try interpreter.viewIndex(arguments.at(0), operation: operation)
                    // Both conversions can run user code, including detaching the backing store.
                    let value = write ? try scalar.convert(arguments.at(1), in: interpreter) : nil
                    let littleEndian = JSInterpreter.toBoolean(arguments.at(write ? 2 : 1))
                    try view.requireInBounds()
                    guard relative <= view.byteLength, scalar.byteWidth <= view.byteLength - relative else {
                        throw JSError.range("\(operation) is outside the view")
                    }
                    let offset = view.byteOffset + relative
                    if let value {
                        try scalar.write(value, to: view.buffer, at: offset, littleEndian: littleEndian)
                        return .undefined
                    }
                    return try scalar.read(from: view.buffer, at: offset, littleEndian: littleEndian)
                }
            }
        }
    }

    func installTypedViews() {
        let typedArrayPrototype = typedArrayPrototype
        let dataViewPrototype = dataViewPrototype

        let typedArray = makeConstructor("TypedArray", 0, prototype: typedArrayPrototype) { _, _, _, _ in
            throw JSError.type("TypedArray is an abstract constructor")
        }
        method(typedArray, "from", 1) { interpreter, this, arguments, _ in
            try interpreter.typedArrayFrom(this, arguments)
        }
        method(typedArray, "of", 0) { interpreter, this, arguments, _ in
            try interpreter.typedArrayOf(this, arguments)
        }
        defineSpeciesGetter(on: typedArray)
        let tag = makeBuiltin("get [Symbol.toStringTag]", 0) { _, this, _, _ in
            guard case .object(let object) = this, let view = object.typedArray else { return .undefined }
            return .string(view.elementKind.rawValue)
        }
        typedArrayPrototype.defineOwn(
            .symbol(symbols.toStringTag),
            JSProperty(slot: .accessor(getter: tag, setter: nil), writable: false, enumerable: false)
        )
        for kind in JSTypedElementKind.allCases {
            let prototype = makeObject(prototype: typedArrayPrototype)
            let concrete = constructor(kind.rawValue, 3, prototype: prototype) {
                interpreter,
                _,
                arguments,
                newTarget in
                .object(
                    try interpreter.typedArrayConstructor(
                        kind,
                        arguments: arguments,
                        newTarget: newTarget,
                        default: prototype
                    )
                )
            }
            concrete.prototype = typedArray
            let width = JSProperty.constant(.number(Double(kind.byteWidth)))
            concrete.defineOwn("BYTES_PER_ELEMENT", width)
            prototype.defineOwn("BYTES_PER_ELEMENT", width)
            typedArrayIntrinsics[kind] = (prototype, concrete)
        }
        arrayIntrinsics.install(typed: typedArray, typedArrayIntrinsics)

        for (name, value) in [("buffer", 0), ("byteOffset", 1), ("byteLength", 2), ("length", 3)] {
            let getter = getter(typedArrayPrototype, name) { interpreter, this, _, _ in
                let view = try interpreter.typedArray(of: this, operation: "TypedArray.prototype.\(name)")
                if value == 0 { return .object(view.bufferObject) }
                guard !view.isOutOfBounds else { return .number(0) }
                switch value {
                case 1: return .number(Double(view.byteOffset))
                case 2: return .number(Double(view.byteLength))
                default: return .number(Double(view.length))
                }
            }
            if value == 3 { getter.asFunction?.native?.direct = JSTypedDirect.length }
            typedArrayPrototype.defineOwn(
                name,
                JSProperty(slot: .accessor(getter: getter, setter: nil), writable: false, enumerable: false)
            )
        }
        method(typedArrayPrototype, "fill", 1) { interpreter, this, arguments, _ in
            let view = try interpreter.typedArray(of: this, operation: "TypedArray.prototype.fill")
            try view.requireInBounds()
            let length = Double(view.length)
            let value = try view.elementKind.convert(arguments.at(0), in: interpreter)
            let start = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            let end = try interpreter.relativeIndex(arguments.at(2), length: length, fallback: length)
            try view.fill(value, from: Int(start), to: Int(end))
            return this
        }
        method(typedArrayPrototype, "set", 1) { interpreter, this, arguments, _ in
            let target = try interpreter.typedArray(of: this, operation: "TypedArray.prototype.set")
            let offset = try interpreter.toIntegerOrInfinity(arguments.at(1))
            try interpreter.setTypedArray(target, source: arguments.at(0), offset: offset)
            return .undefined
        }
        method(typedArrayPrototype, "slice", 2) { interpreter, this, arguments, _ in
            try interpreter.typedArrayRange(this, arguments, copy: true)
        }
        method(typedArrayPrototype, "subarray", 2) { interpreter, this, arguments, _ in
            try interpreter.typedArrayRange(this, arguments, copy: false)
        }
        installTypedArrayMethods(typedArrayPrototype)

        constructor("DataView", 1, prototype: dataViewPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else { throw JSError.type("DataView requires 'new'") }
            guard case .object(let bufferObject) = arguments.at(0), let buffer = bufferObject.arrayBuffer
            else {
                throw JSError.type("DataView requires an ArrayBuffer")
            }
            let byteOffset = try interpreter.viewIndex(
                arguments.at(1),
                operation: "DataView byteOffset"
            )
            // ToIndex can detach the buffer. Check it before reading the bounds or converting the length.
            guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            guard byteOffset <= buffer.byteLength else {
                throw JSError.range("DataView byteOffset is out of range")
            }
            let byteLength: Int?
            if case .undefined = arguments.at(2) {
                byteLength = buffer.isResizable ? nil : buffer.byteLength - byteOffset
            } else {
                let bufferLength = buffer.byteLength
                let length = try interpreter.viewIndex(arguments.at(2), operation: "DataView byteLength")
                // Check before the prototype lookup, which can resize the buffer again.
                guard length <= bufferLength - byteOffset else {
                    throw JSError.range("DataView is outside the backing buffer")
                }
                byteLength = length
            }
            return .object(
                try interpreter.makeDataView(
                    bufferObject: bufferObject,
                    byteOffset: byteOffset,
                    byteLength: byteLength,
                    prototype: try interpreter.prototype(forNew: newTarget, default: dataViewPrototype)
                )
            )
        }
        for (name, value) in [("buffer", 0), ("byteOffset", 1), ("byteLength", 2)] {
            let getter = getter(dataViewPrototype, name) { interpreter, this, _, _ in
                let view = try interpreter.dataView(of: this, operation: "DataView.prototype.\(name)")
                if value == 0 { return .object(view.bufferObject) }
                if value == 1 { return .number(view.isOutOfBounds ? 0 : Double(view.byteOffset)) }
                return .number(Double(view.byteLength))
            }
            dataViewPrototype.defineOwn(
                name,
                JSProperty(slot: .accessor(getter: getter, setter: nil), writable: false, enumerable: false)
            )
        }
        installDataViewMethods(dataViewPrototype)
        defineTag(dataViewPrototype, "DataView")
    }
}
