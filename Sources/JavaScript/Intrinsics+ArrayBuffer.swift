/// Fixed-length ArrayBuffer storage and its ECMAScript intrinsic surface.
///
/// All views retain this state, so detachment invalidates them together.
final class JSArrayBuffer {
    /// A single allocation must stay bounded independently of the process address space.
    static let maximumByteLength = 64 * 1_024 * 1_024

    private var storage: [UInt8]?
    /// Host-managed memory may have a detach key that excludes ordinary transfers.
    var isTransferable = true

    init(byteLength: Int) throws {
        guard (0...Self.maximumByteLength).contains(byteLength) else {
            throw JSError.range("ArrayBuffer byte length exceeds the supported limit")
        }
        storage = Array(repeating: 0, count: byteLength)
    }

    init(copying bytes: [UInt8]) throws {
        guard bytes.count <= Self.maximumByteLength else {
            throw JSError.range("ArrayBuffer byte length exceeds the supported limit")
        }
        storage = bytes
    }

    var byteLength: Int { storage?.count ?? 0 }
    var isDetached: Bool { storage == nil }

    func copiedBytes() throws -> [UInt8] {
        guard let storage else { throw JSError.type("ArrayBuffer is detached") }
        return storage
    }

    func copiedBytes(in range: Range<Int>) throws -> [UInt8] {
        guard let storage else { throw JSError.type("ArrayBuffer is detached") }
        guard range.lowerBound >= 0, range.upperBound <= storage.count else {
            throw JSError.range("ArrayBuffer range is out of bounds")
        }
        return Array(storage[range])
    }

    func byte(at index: Int) throws -> UInt8 {
        guard let storage else { throw JSError.type("ArrayBuffer is detached") }
        guard storage.indices.contains(index) else {
            throw JSError.range("ArrayBuffer range is out of bounds")
        }
        return storage[index]
    }

    func replaceBytes(_ bytes: [UInt8], at offset: Int) throws {
        guard let count = storage?.count else { throw JSError.type("ArrayBuffer is detached") }
        guard offset >= 0, offset <= count, bytes.count <= count - offset else {
            throw JSError.range("ArrayBuffer range is out of bounds")
        }
        storage!.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }

    func replaceByte(_ byte: UInt8, at index: Int) throws {
        guard let count = storage?.count else { throw JSError.type("ArrayBuffer is detached") }
        guard index >= 0, index < count else { throw JSError.range("ArrayBuffer range is out of bounds") }
        storage![index] = byte
    }

    func detach() { storage = nil }
}

extension JSInterpreter {
    /// Creates a fixed-size buffer for host bindings. Bytes are copied so callers never retain the
    /// buffer's owned allocation; future views can retain `arrayBufferStorage` instead.
    func makeArrayBuffer(copying bytes: [UInt8] = []) throws -> JSObject {
        let object = makeObject(prototype: arrayBufferPrototype, kind: .arrayBuffer)
        object.arrayBuffer = try JSArrayBuffer(copying: bytes)
        return object
    }

    func copiedArrayBufferBytes(_ value: JSValue) throws -> [UInt8] {
        try arrayBufferStorage(of: value, operation: "ArrayBuffer byte access").copiedBytes()
    }

    func replaceArrayBufferBytes(_ value: JSValue, with bytes: [UInt8], at offset: Int = 0) throws {
        try arrayBufferStorage(of: value, operation: "ArrayBuffer byte access")
            .replaceBytes(bytes, at: offset)
    }

    func detachArrayBuffer(_ value: JSValue) throws {
        try arrayBufferStorage(of: value, operation: "ArrayBuffer detachment").detach()
    }

    func arrayBufferStorage(of value: JSValue, operation: String) throws -> JSArrayBuffer {
        let object = try requireObject(value, operation)
        guard object.kind == .arrayBuffer, let storage = object.arrayBuffer else {
            throw JSError.type("\(operation) requires an ArrayBuffer")
        }
        return storage
    }

    func attachedArrayBuffer(of value: JSValue, operation: String) throws -> JSArrayBuffer {
        let storage = try arrayBufferStorage(of: value, operation: operation)
        guard !storage.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        return storage
    }

    private func arrayBufferLength(_ value: JSValue) throws -> Int {
        if case .undefined = value { return 0 }
        let length = try toIntegerOrInfinity(value)
        guard length.isFinite, length >= 0, length <= Double(JSArrayBuffer.maximumByteLength) else {
            throw JSError.range("invalid ArrayBuffer byte length")
        }
        return Int(length)
    }

    func installArrayBuffer() {
        let prototype = arrayBufferPrototype
        let constructor = constructor("ArrayBuffer", 1, prototype: prototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else { throw JSError.type("ArrayBuffer requires 'new'") }
            let object = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: prototype),
                kind: .arrayBuffer
            )
            object.arrayBuffer = try JSArrayBuffer(byteLength: interpreter.arrayBufferLength(arguments.at(0)))
            return .object(object)
        }
        let byteLength = getter(prototype, "byteLength") { interpreter, this, _, _ in
            let storage = try interpreter.arrayBufferStorage(
                of: this,
                operation: "ArrayBuffer.prototype.byteLength"
            )
            return .number(Double(storage.byteLength))
        }
        prototype.defineOwn(
            "byteLength",
            JSProperty(slot: .accessor(getter: byteLength, setter: nil), writable: false, enumerable: false)
        )
        let detached = getter(prototype, "detached") { interpreter, this, _, _ in
            let storage = try interpreter.arrayBufferStorage(
                of: this,
                operation: "ArrayBuffer.prototype.detached"
            )
            return .boolean(storage.isDetached)
        }
        prototype.defineOwn(
            "detached",
            JSProperty(slot: .accessor(getter: detached, setter: nil), writable: false, enumerable: false)
        )
        method(prototype, "slice", 2) { interpreter, this, arguments, _ in
            let sourceObject = try interpreter.requireObject(this, "ArrayBuffer.prototype.slice")
            let source = try interpreter.attachedArrayBuffer(
                of: this,
                operation: "ArrayBuffer.prototype.slice"
            )
            let length = Double(source.byteLength)
            let first = try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0)
            let final = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: length)
            let count = max(final - first, 0)
            let species = try interpreter.speciesConstructor(
                try interpreter.requireObject(this, "ArrayBuffer.prototype.slice"),
                default: constructor
            )
            guard case .object(let target) = try interpreter.construct(species, [.number(count)]) else {
                throw JSError.type("ArrayBuffer species constructor did not return an object")
            }
            guard target !== sourceObject else {
                throw JSError.type("ArrayBuffer species constructor returned the source buffer")
            }
            let destination = try interpreter.attachedArrayBuffer(
                of: .object(target),
                operation: "ArrayBuffer species constructor"
            )
            guard destination.byteLength >= Int(count) else {
                throw JSError.type("ArrayBuffer species constructor returned a buffer that is too small")
            }
            try destination.replaceBytes(source.copiedBytes(in: Int(first)..<Int(final)), at: 0)
            return .object(target)
        }
        method(constructor, "isView", 1) { _, _, arguments, _ in
            guard case .object(let object) = arguments.at(0) else { return .boolean(false) }
            return .boolean(object.typedArray != nil || object.dataView != nil)
        }
        let species = makeBuiltin("get [Symbol.species]", 0) { _, this, _, _ in this }
        constructor.defineOwn(
            JSPropertyKey.symbol(symbols.species),
            JSProperty(slot: .accessor(getter: species, setter: nil), writable: false, enumerable: false)
        )
        defineTag(prototype, "ArrayBuffer")
    }
}
