/// Integer-indexed views over the byte storage owned by an ArrayBuffer.
package enum JSTypedElementKind: String, CaseIterable, Sendable {
    case uint8 = "Uint8Array"
    case uint8Clamped = "Uint8ClampedArray"
    case int16 = "Int16Array"
    case uint16 = "Uint16Array"
    case int32 = "Int32Array"
    case uint32 = "Uint32Array"

    var byteWidth: Int {
        switch self {
        case .uint8, .uint8Clamped: 1
        case .int16, .uint16: 2
        case .int32, .uint32: 4
        }
    }

    func read(from buffer: JSArrayBuffer, at offset: Int) throws -> Double {
        switch self {
        case .uint8, .uint8Clamped: return Double(try buffer.integer(at: offset, as: UInt8.self))
        case .int16: return Double(try buffer.integer(at: offset, as: Int16.self))
        case .uint16: return Double(try buffer.integer(at: offset, as: UInt16.self))
        case .int32: return Double(try buffer.integer(at: offset, as: Int32.self))
        case .uint32: return Double(try buffer.integer(at: offset, as: UInt32.self))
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
    let length: Int
    let elementKind: JSTypedElementKind

    init(
        bufferObject: JSObject,
        buffer: JSArrayBuffer,
        byteOffset: Int,
        length: Int,
        elementKind: JSTypedElementKind
    ) {
        self.bufferObject = bufferObject
        self.buffer = buffer
        self.byteOffset = byteOffset
        self.length = length
        self.elementKind = elementKind
    }

    var byteLength: Int { length * elementKind.byteWidth }
    var isDetached: Bool { buffer.isDetached }

    func element(at index: Int) throws -> Double? {
        guard !isDetached, index >= 0, index < length else { return nil }
        return try elementKind.read(from: buffer, at: byteOffset + index * elementKind.byteWidth)
    }

    func fill(_ value: Double, from start: Int, to end: Int) throws {
        // Converting any of the three arguments can detach the view, even for an empty range.
        guard !isDetached else { throw JSError.type("ArrayBuffer is detached") }
        guard start < end else { return }
        try setElement(at: start, to: value)
        guard end - start > 1 else { return }
        let width = elementKind.byteWidth
        let firstByte = byteOffset + start * width
        let endByte = byteOffset + end * width
        try buffer.repeatPrefix(of: firstByte..<endByte, length: width)
    }

    func setElement(at index: Int, to value: Double) throws {
        guard !isDetached, index >= 0, index < length else { return }
        let offset = byteOffset + index * elementKind.byteWidth
        switch elementKind {
        case .uint8:
            try buffer.replaceInteger(UInt8(truncatingIfNeeded: JSNumber.toUint32(value)), at: offset)
        case .uint8Clamped:
            let clamped = value.isNaN ? 0 : min(max(value, 0), 255)
            try buffer.replaceInteger(UInt8(clamped.rounded(.toNearestOrEven)), at: offset)
        case .int16, .uint16:
            try buffer.replaceInteger(UInt16(truncatingIfNeeded: JSNumber.toUint32(value)), at: offset)
        case .int32, .uint32:
            try buffer.replaceInteger(JSNumber.toUint32(value), at: offset)
        }
    }
}

final class JSDataView {
    let bufferObject: JSObject
    let buffer: JSArrayBuffer
    let byteOffset: Int
    let byteLength: Int

    init(bufferObject: JSObject, buffer: JSArrayBuffer, byteOffset: Int, byteLength: Int) {
        self.bufferObject = bufferObject
        self.buffer = buffer
        self.byteOffset = byteOffset
        self.byteLength = byteLength
    }

    var isDetached: Bool { buffer.isDetached }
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

    func replaceBytes(_ bytes: [UInt8], at offset: Int = 0) throws {
        guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        guard offset >= 0, offset <= byteLength, bytes.count <= byteLength - offset else {
            throw JSError.range("buffer source range is out of bounds")
        }
        try buffer.replaceBytes(bytes, at: byteOffset + offset)
    }
}

private enum JSDataViewScalar: CaseIterable {
    case int8
    case uint8
    case int16
    case uint16
    case int32
    case uint32
    case float32
    case float64

    var byteWidth: Int {
        switch self {
        case .int8, .uint8: 1
        case .int16, .uint16: 2
        case .int32, .uint32, .float32: 4
        case .float64: 8
        }
    }

    var suffix: String {
        switch self {
        case .int8: "Int8"
        case .uint8: "Uint8"
        case .int16: "Int16"
        case .uint16: "Uint16"
        case .int32: "Int32"
        case .uint32: "Uint32"
        case .float32: "Float32"
        case .float64: "Float64"
        }
    }
}

extension JSInterpreter {
    /// Resolve the brand and range before any argument conversion that might detach the
    /// buffer. JSBufferSource checks attachment when the bytes are actually read or written.
    func bufferSource(of value: JSValue, operation: String) throws -> JSBufferSource {
        let object = try requireObject(value, operation)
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
        length: Int,
        prototype: JSObject? = nil
    ) throws -> JSObject {
        let buffer = try attachedArrayBuffer(of: .object(bufferObject), operation: kind.rawValue)
        try checkedViewRange(
            buffer,
            byteOffset: byteOffset,
            byteLength: kind.byteLength(for: length),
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

    private func allocateTypedArray(_ kind: JSTypedElementKind, length: Int, prototype: JSObject) throws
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

    func typedArraySource(_ kind: JSTypedElementKind, of value: JSValue, operation: String) throws
        -> JSBufferSource
    {
        let view = try typedArray(of: value, operation: operation)
        guard view.elementKind == kind else {
            throw JSError.type("\(operation) requires a \(kind.rawValue)")
        }
        return try bufferSource(of: value, operation: operation)
    }

    private func typedArray(of value: JSValue, operation: String) throws -> JSTypedArray {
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
        guard !source.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        let start = source.byteOffset + range.lowerBound * source.elementKind.byteWidth
        let end = start + range.count * source.elementKind.byteWidth
        let shared = source.buffer === target.buffer
        if source.elementKind == target.elementKind && (snapshot || !shared) {
            let bytes = try source.buffer.copiedBytes(in: start..<end)
            try target.buffer.replaceBytes(
                bytes,
                at: target.byteOffset + offset * target.elementKind.byteWidth
            )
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
        for index in 0..<range.count {
            try step()
            let byteIndex = inputOffset + index * source.elementKind.byteWidth
            let value = try source.elementKind.read(from: input, at: byteIndex)
            try target.setElement(at: offset + index, to: value)
        }
    }

    private func setTypedArray(_ target: JSTypedArray, source: JSValue, offset: Double) throws {
        guard offset >= 0 else { throw JSError.range("negative typed array offset") }
        guard !target.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        let object = try toObject(source)
        if let view = object.typedArray {
            guard !view.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            guard offset <= Double(target.length - view.length) else {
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
        guard offset <= Double(target.length - length) else {
            throw JSError.range("typed array source is too large")
        }
        for index in 0..<length {
            try step()
            try target.setElement(at: Int(offset) + index, to: toNumber(get(object, String(index))))
        }
    }

    /// Iterable inputs are collected before construction. Array-like properties are
    /// read one at a time, interleaved with any mapping and writes.
    private func typedArrayElements(_ source: JSValue) throws -> (Int, (Int) throws -> JSValue) {
        let method = try getValue(source, .symbol(symbols.iterator))
        if JSInterpreter.isNullish(method) {
            let object = try toObject(source)
            let length = Int(try lengthOfArrayLike(object))
            return (length, { index in try self.get(object, String(index)) })
        }
        let iterator = try getIterator(source, method: method)
        var values: [JSValue] = []
        while let next = try iteratorStep(iterator) {
            guard values.count < JSArrayBuffer.maximumByteLength else {
                throw JSError.range("typed array source is too large")
            }
            values.append(next)
        }
        return (values.count, { values[$0] })
    }

    private func typedArrayFrom(_ this: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        guard case .object(let constructor) = this, JSInterpreter.isConstructor(constructor) else {
            throw JSError.type("TypedArray.from requires a constructor")
        }
        let mapped = try arrayFromMapper(arguments, operation: "TypedArray.from")
        let (length, element) = try typedArrayElements(arguments.at(0))
        let target = try constructObject(constructor, [.number(Double(length))])
        guard let view = target.typedArray, !view.isDetached, view.length >= length else {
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
        arguments: [JSValue],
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
            let length: Int
            if case .undefined = arguments.at(2) {
                guard !buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
                guard buffer.byteLength.isMultiple(of: kind.byteWidth), offset <= buffer.byteLength else {
                    throw JSError.range("invalid typed array buffer length")
                }
                length = (buffer.byteLength - offset) / kind.byteWidth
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
            guard !source.isDetached else { throw JSError.type("ArrayBuffer is detached") }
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

    private func typedArrayRange(_ this: JSValue, _ arguments: [JSValue], copy: Bool) throws -> JSValue {
        let object = try requireObject(this, "TypedArray")
        let source = try typedArray(of: this, operation: "TypedArray")
        if copy && source.isDetached { throw JSError.type("ArrayBuffer is detached") }
        let length = source.isDetached ? 0 : Double(source.length)
        let first = Int(try relativeIndex(arguments.at(0), length: length, fallback: 0))
        let end = Int(try relativeIndex(arguments.at(1), length: length, fallback: length))
        let count = max(end - first, 0)
        guard let defaultConstructor = typedArrayIntrinsics[source.elementKind]?.constructor else {
            throw JSError.type("missing typed array constructor")
        }
        let species = try speciesConstructor(object, default: defaultConstructor)
        let offset = source.byteOffset + first * source.elementKind.byteWidth
        let size = JSValue.number(Double(count))
        let args: [JSValue] = copy ? [size] : [.object(source.bufferObject), .number(Double(offset)), size]
        let result = try constructObject(species, args)
        guard let target = result.typedArray, !target.isDetached, !copy || target.length >= count else {
            throw JSError.type("invalid typed array species result")
        }
        if copy && count > 0 {
            try copyElements(from: source, range: first..<end, to: target)
        }
        return .object(result)
    }

    func typedArrayGet(_ object: JSObject, index: Int) throws -> JSValue {
        guard let view = object.typedArray else { return .undefined }
        return try view.element(at: index).map(JSValue.number) ?? .undefined
    }

    func typedArraySet(_ object: JSObject, index: Int, value: JSValue) throws -> Bool {
        guard let view = object.typedArray else { return false }
        try view.setElement(at: index, to: toNumber(value))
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
        byteLength: Int,
        prototype: JSObject? = nil
    ) throws -> JSObject {
        let buffer = try attachedArrayBuffer(of: .object(bufferObject), operation: "DataView")
        try checkedViewRange(buffer, byteOffset: byteOffset, byteLength: byteLength, operation: "DataView")
        let object = makeObject(prototype: prototype ?? dataViewPrototype, kind: .dataView)
        object.dataView = JSDataView(
            bufferObject: bufferObject,
            buffer: buffer,
            byteOffset: byteOffset,
            byteLength: byteLength
        )
        return object
    }

    private func dataViewRange(
        _ view: JSDataView,
        offset: JSValue,
        scalar: JSDataViewScalar,
        operation: String
    ) throws -> Range<Int> {
        guard !view.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        let relative = try viewIndex(offset, operation: operation)
        guard relative <= view.byteLength, scalar.byteWidth <= view.byteLength - relative else {
            throw JSError.range("\(operation) is outside the view")
        }
        return (view.byteOffset + relative)..<(view.byteOffset + relative + scalar.byteWidth)
    }

    private func unsignedValue(_ bytes: [UInt8], littleEndian: Bool) -> UInt64 {
        if littleEndian {
            return bytes.enumerated().reduce(UInt64(0)) { partial, entry in
                partial | (UInt64(entry.element) << (8 * entry.offset))
            }
        }
        return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    private func bytes(_ value: UInt64, width: Int, littleEndian: Bool) -> [UInt8] {
        let indexes = littleEndian ? Array(0..<width) : Array((0..<width).reversed())
        return indexes.map { UInt8((value >> (8 * $0)) & 0xff) }
    }

    private func numericBits(_ value: JSValue, width: Int) throws -> UInt64 {
        let number = try toNumber(value)
        guard number.isFinite, number != 0 else { return 0 }
        let modulus = Double(UInt64(1) << (width * 8))
        var remainder = number.rounded(.towardZero).truncatingRemainder(dividingBy: modulus)
        if remainder < 0 { remainder += modulus }
        return UInt64(remainder)
    }

    private func dataViewValue(_ scalar: JSDataViewScalar, bytes: [UInt8], littleEndian: Bool) -> Double {
        let raw = unsignedValue(bytes, littleEndian: littleEndian)
        switch scalar {
        case .int8: return Double(Int8(bitPattern: UInt8(raw)))
        case .uint8: return Double(UInt8(raw))
        case .int16: return Double(Int16(bitPattern: UInt16(raw)))
        case .uint16: return Double(UInt16(raw))
        case .int32: return Double(Int32(bitPattern: UInt32(raw)))
        case .uint32: return Double(UInt32(raw))
        case .float32: return Double(Float32(bitPattern: UInt32(raw)))
        case .float64: return Double(bitPattern: raw)
        }
    }

    private func dataViewBytes(
        _ scalar: JSDataViewScalar,
        value: JSValue,
        littleEndian: Bool
    ) throws -> [UInt8] {
        let raw: UInt64
        switch scalar {
        case .int8, .uint8: raw = try numericBits(value, width: 1)
        case .int16, .uint16: raw = try numericBits(value, width: 2)
        case .int32, .uint32: raw = try numericBits(value, width: 4)
        case .float32: raw = UInt64(Float32(try toNumber(value)).bitPattern)
        case .float64: raw = (try toNumber(value)).bitPattern
        }
        return bytes(raw, width: scalar.byteWidth, littleEndian: littleEndian)
    }

    private func installDataViewMethods(_ prototype: JSObject) {
        for scalar in JSDataViewScalar.allCases {
            method(prototype, "get\(scalar.suffix)", 1) { interpreter, this, arguments, _ in
                let view = try interpreter.dataView(
                    of: this,
                    operation: "DataView.prototype.get\(scalar.suffix)"
                )
                let range = try interpreter.dataViewRange(
                    view,
                    offset: arguments.at(0),
                    scalar: scalar,
                    operation: "DataView.prototype.get\(scalar.suffix)"
                )
                let littleEndian = JSInterpreter.toBoolean(arguments.at(1))
                return .number(
                    interpreter.dataViewValue(
                        scalar,
                        bytes: try view.buffer.copiedBytes(in: range),
                        littleEndian: littleEndian
                    )
                )
            }
            method(prototype, "set\(scalar.suffix)", 2) { interpreter, this, arguments, _ in
                let view = try interpreter.dataView(
                    of: this,
                    operation: "DataView.prototype.set\(scalar.suffix)"
                )
                let range = try interpreter.dataViewRange(
                    view,
                    offset: arguments.at(0),
                    scalar: scalar,
                    operation: "DataView.prototype.set\(scalar.suffix)"
                )
                try view.buffer.replaceBytes(
                    interpreter.dataViewBytes(
                        scalar,
                        value: arguments.at(1),
                        littleEndian: JSInterpreter.toBoolean(arguments.at(2))
                    ),
                    at: range.lowerBound
                )
                return .undefined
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
        let species = makeBuiltin("get [Symbol.species]", 0) { _, this, _, _ in this }
        typedArray.defineOwn(
            .symbol(symbols.species),
            JSProperty(slot: .accessor(getter: species, setter: nil), writable: false, enumerable: false)
        )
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

        for (name, value) in [("buffer", 0), ("byteOffset", 1), ("byteLength", 2), ("length", 3)] {
            let getter = getter(typedArrayPrototype, name) { interpreter, this, _, _ in
                let view = try interpreter.typedArray(of: this, operation: "TypedArray.prototype.\(name)")
                if value == 0 { return .object(view.bufferObject) }
                guard !view.isDetached else { return .number(0) }
                switch value {
                case 1: return .number(Double(view.byteOffset))
                case 2: return .number(Double(view.byteLength))
                default: return .number(Double(view.length))
                }
            }
            typedArrayPrototype.defineOwn(
                name,
                JSProperty(slot: .accessor(getter: getter, setter: nil), writable: false, enumerable: false)
            )
        }
        method(typedArrayPrototype, "fill", 1) { interpreter, this, arguments, _ in
            let view = try interpreter.typedArray(of: this, operation: "TypedArray.prototype.fill")
            guard !view.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            let length = Double(view.length)
            let value = try interpreter.toNumber(arguments.at(0))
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

        constructor("DataView", 3, prototype: dataViewPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else { throw JSError.type("DataView requires 'new'") }
            guard case .object(let bufferObject) = arguments.at(0), bufferObject.arrayBuffer != nil else {
                throw JSError.type("DataView requires an ArrayBuffer")
            }
            let buffer = try interpreter.attachedArrayBuffer(
                of: .object(bufferObject),
                operation: "DataView"
            )
            let byteOffset = try interpreter.viewIndex(
                arguments.at(1),
                operation: "DataView byteOffset"
            )
            guard byteOffset <= buffer.byteLength else {
                throw JSError.range("DataView byteOffset is out of range")
            }
            let byteLength: Int
            if case .undefined = arguments.at(2) {
                byteLength = buffer.byteLength - byteOffset
            } else {
                byteLength = try interpreter.viewIndex(arguments.at(2), operation: "DataView byteLength")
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
                guard !view.isDetached else { throw JSError.type("ArrayBuffer is detached") }
                return .number(Double(value == 1 ? view.byteOffset : view.byteLength))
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
