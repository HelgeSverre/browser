/// Integer-indexed views over the byte storage owned by an ArrayBuffer.
enum JSTypedElementKind {
    case uint8

    var byteWidth: Int { 1 }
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
        switch elementKind {
        case .uint8: return Double(try buffer.byte(at: byteOffset + index))
        }
    }

    func setElement(at index: Int, to value: UInt8) throws -> Bool {
        guard !isDetached, index >= 0, index < length else { return false }
        try buffer.replaceByte(value, at: byteOffset + index)
        return true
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

    private func uint8Value(_ value: JSValue) throws -> UInt8 {
        let number = try toNumber(value)
        guard number.isFinite, number != 0 else { return 0 }
        var remainder = number.rounded(.towardZero).truncatingRemainder(dividingBy: 256)
        if remainder < 0 { remainder += 256 }
        return UInt8(remainder)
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

    func makeUint8Array(
        bufferObject: JSObject,
        byteOffset: Int,
        length: Int,
        prototype: JSObject? = nil
    ) throws -> JSObject {
        let buffer = try attachedArrayBuffer(of: .object(bufferObject), operation: "Uint8Array")
        try checkedViewRange(buffer, byteOffset: byteOffset, byteLength: length, operation: "Uint8Array")
        let object = makeObject(prototype: prototype ?? uint8ArrayPrototype, kind: .typedArray)
        object.typedArray = JSTypedArray(
            bufferObject: bufferObject,
            buffer: buffer,
            byteOffset: byteOffset,
            length: length,
            elementKind: .uint8
        )
        return object
    }

    private func makeUint8Array(length: Int, prototype: JSObject? = nil) throws -> JSObject {
        guard length <= JSArrayBuffer.maximumByteLength else {
            throw JSError.range("Uint8Array length exceeds the supported limit")
        }
        let buffer = try makeArrayBuffer(copying: Array(repeating: 0, count: length))
        return try makeUint8Array(bufferObject: buffer, byteOffset: 0, length: length, prototype: prototype)
    }

    func makeUint8Array(copying bytes: [UInt8]) throws -> JSObject {
        let buffer = try makeArrayBuffer(copying: bytes)
        return try makeUint8Array(bufferObject: buffer, byteOffset: 0, length: bytes.count)
    }

    func uint8ArraySource(of value: JSValue, operation: String) throws -> JSBufferSource {
        let object = try requireObject(value, operation)
        guard let view = object.typedArray, view.elementKind == .uint8 else {
            throw JSError.type("\(operation) requires a Uint8Array")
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

    private func valuesForTypedArraySet(_ value: JSValue) throws -> [UInt8] {
        if let source = try? typedArray(of: value, operation: "TypedArray.prototype.set") {
            guard !source.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            var values: [UInt8] = []
            values.reserveCapacity(source.length)
            for index in 0..<source.length {
                guard let element = try source.element(at: index) else {
                    throw JSError.type("ArrayBuffer is detached")
                }
                values.append(UInt8(element))
            }
            return values
        }
        let source = try toObject(value)
        let length = try lengthOfArrayLike(source)
        guard length <= Double(JSArrayBuffer.maximumByteLength) else {
            throw JSError.range("typed array source is too large")
        }
        var values: [UInt8] = []
        values.reserveCapacity(Int(length))
        for index in 0..<Int(length) {
            values.append(try uint8Value(get(source, String(index))))
        }
        return values
    }

    /// %TypedArray%.from collects iterable values before construction. Array-like
    /// properties are instead read one at a time, interleaved with mapping and writes.
    private func typedArrayFrom(_ this: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        guard case .object(let constructor) = this, JSInterpreter.isConstructor(constructor) else {
            throw JSError.type("TypedArray.from requires a constructor")
        }
        let mapped = try arrayFromMapper(arguments, operation: "TypedArray.from")
        let source = arguments.at(0)
        let method = try getValue(source, .symbol(symbols.iterator))
        let length: Int
        let element: (Int) throws -> JSValue
        if JSInterpreter.isNullish(method) {
            let object = try toObject(source)
            length = Int(try lengthOfArrayLike(object))
            element = { index in try self.get(object, String(index)) }
        } else {
            let iterator = try getIterator(source, method: method)
            var values: [JSValue] = []
            while let next = try iteratorStep(iterator) {
                guard values.count < JSArrayBuffer.maximumByteLength else {
                    throw JSError.range("typed array source is too large")
                }
                values.append(next)
            }
            length = values.count
            element = { values[$0] }
        }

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
        _ arguments: [JSValue],
        newTarget: JSObject?,
        default prototype: JSObject
    ) throws -> JSObject {
        guard let newTarget else { throw JSError.type("Uint8Array requires 'new'") }
        let instancePrototype = try self.prototype(forNew: newTarget, default: prototype)
        let first = arguments.at(0)
        if case .undefined = first { return try makeUint8Array(length: 0, prototype: instancePrototype) }
        if case .number = first {
            return try makeUint8Array(
                length: viewIndex(first, operation: "Uint8Array length"),
                prototype: instancePrototype
            )
        }
        if case .object(let bufferObject) = first, bufferObject.arrayBuffer != nil {
            let buffer = try attachedArrayBuffer(of: first, operation: "Uint8Array")
            let byteOffset = try viewIndex(arguments.at(1), operation: "Uint8Array byteOffset")
            guard byteOffset <= buffer.byteLength else {
                throw JSError.range("Uint8Array byteOffset is out of range")
            }
            let length: Int
            if case .undefined = arguments.at(2) {
                length = buffer.byteLength - byteOffset
            } else {
                length = try viewIndex(arguments.at(2), operation: "Uint8Array length")
            }
            try checkedViewRange(buffer, byteOffset: byteOffset, byteLength: length, operation: "Uint8Array")
            return try makeUint8Array(
                bufferObject: bufferObject,
                byteOffset: byteOffset,
                length: length,
                prototype: instancePrototype
            )
        }
        let values = try valuesForTypedArraySet(first)
        let result = try makeUint8Array(length: values.count, prototype: instancePrototype)
        let view = try typedArray(of: .object(result), operation: "Uint8Array construction")
        for (index, value) in values.enumerated() { _ = try view.setElement(at: index, to: value) }
        return result
    }

    func typedArrayGet(_ object: JSObject, index: Int) throws -> JSValue {
        guard let view = object.typedArray else { return .undefined }
        return try view.element(at: index).map(JSValue.number) ?? .undefined
    }

    func typedArraySet(_ object: JSObject, index: Int, value: JSValue) throws -> Bool {
        guard let view = object.typedArray else { return false }
        return try view.setElement(at: index, to: uint8Value(value))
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
        let uint8ArrayPrototype = uint8ArrayPrototype
        let dataViewPrototype = dataViewPrototype

        let typedArray = makeConstructor("TypedArray", 0, prototype: typedArrayPrototype) { _, _, _, _ in
            throw JSError.type("TypedArray is an abstract constructor")
        }
        method(typedArray, "from", 1) { interpreter, this, arguments, _ in
            try interpreter.typedArrayFrom(this, arguments)
        }
        func installTypedArrayConstructor(
            _ name: String,
            prototype: JSObject,
            byteWidth: Int,
            _ body: @escaping JSBuiltinBody
        ) {
            let concrete = constructor(name, 3, prototype: prototype, body)
            concrete.prototype = typedArray
            let width = JSProperty.constant(.number(Double(byteWidth)))
            concrete.defineOwn("BYTES_PER_ELEMENT", width)
            prototype.defineOwn("BYTES_PER_ELEMENT", width)
            defineTag(prototype, name)
        }

        installTypedArrayConstructor(
            "Uint8Array",
            prototype: uint8ArrayPrototype,
            byteWidth: JSTypedElementKind.uint8.byteWidth
        ) {
            interpreter,
            _,
            arguments,
            newTarget in
            .object(
                try interpreter.typedArrayConstructor(
                    arguments,
                    newTarget: newTarget,
                    default: uint8ArrayPrototype
                )
            )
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
        method(typedArrayPrototype, "set", 1) { interpreter, this, arguments, _ in
            let target = try interpreter.typedArray(of: this, operation: "TypedArray.prototype.set")
            guard !target.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            let offset = try interpreter.viewIndex(
                arguments.at(1),
                operation: "TypedArray.prototype.set offset"
            )
            guard offset <= target.length else {
                throw JSError.range("typed array offset is out of range")
            }
            let values = try interpreter.valuesForTypedArraySet(arguments.at(0))
            guard values.count <= target.length - offset else {
                throw JSError.range("typed array source is too large")
            }
            for (index, value) in values.enumerated() {
                guard try target.setElement(at: offset + index, to: value) else {
                    throw JSError.type("ArrayBuffer is detached")
                }
            }
            return .undefined
        }
        method(typedArrayPrototype, "subarray", 2) { interpreter, this, arguments, _ in
            let object = try interpreter.requireObject(this, "TypedArray.prototype.subarray")
            let view = try interpreter.typedArray(of: this, operation: "TypedArray.prototype.subarray")
            guard !view.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            let length = Double(view.length)
            let first = Int(try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0))
            let final = Int(try interpreter.relativeIndex(arguments.at(1), length: length, fallback: length))
            return .object(
                try interpreter.makeUint8Array(
                    bufferObject: view.bufferObject,
                    byteOffset: view.byteOffset + first,
                    length: max(final - first, 0),
                    prototype: object.prototype
                )
            )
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
