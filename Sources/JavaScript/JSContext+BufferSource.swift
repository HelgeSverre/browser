/// A receiver-aware builder for small host interfaces.
///
/// The builder delegates all function construction to the interpreter so host
/// APIs retain the realm's ordinary constructor and property semantics.
package final class JSHostInterface {
    package let prototype: JSObject
    private let interpreter: JSInterpreter

    init(prototype: JSObject, interpreter: JSInterpreter) {
        self.prototype = prototype
        self.interpreter = interpreter
    }

    package func method(
        _ name: String,
        length: Int,
        _ body: @escaping (JSValue, [JSValue]) throws -> JSValue
    ) {
        interpreter.method(prototype, name, length) { _, receiver, arguments, _ in
            try body(receiver, arguments)
        }
    }

    package func getter(_ name: String, _ body: @escaping (JSValue) throws -> JSValue) {
        let getter = interpreter.getter(prototype, name) { _, receiver, _, _ in
            try body(receiver)
        }
        prototype.defineOwn(name, JSProperty(slot: .accessor(getter: getter, setter: nil)))
    }
}

extension JSContext {
    /// The largest byte sequence accepted by fixed-length buffer-backed APIs.
    package var maximumBufferSourceByteLength: Int { JSArrayBuffer.maximumByteLength }

    /// Installs a constructible host interface with receiver-aware prototype members.
    /// The initializer owns all host state; the interface itself does not retain this context.
    package func installHostInterface(
        _ name: String,
        length: Int,
        initialize: @escaping (JSObject, [JSValue]) throws -> Void
    ) -> JSHostInterface {
        let prototype = interpreter.makeObject(prototype: interpreter.objectPrototype)
        interpreter.defineTag(prototype, name)
        interpreter.constructor(name, length, prototype: prototype) { interpreter, _, arguments, newTarget in
            guard let newTarget else { throw JSError.type("\(name) requires 'new'") }
            let instance = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: prototype)
            )
            try initialize(instance, arguments)
            return .object(instance)
        }
        return JSHostInterface(prototype: prototype, interpreter: interpreter)
    }

    /// Creates an ordinary realm object for a host method result.
    package func makeObject() throws -> JSObject {
        try requireLive()
        return interpreter.makeObject()
    }

    /// Produces an owned Uint8Array from bytes supplied by a host binding.
    package func makeUint8Array(copying bytes: [UInt8]) throws -> JSValue {
        try perform { .object(try interpreter.makeUint8Array(copying: bytes)) }
    }

    /// Copies the bytes from an attached ArrayBuffer or view.
    package func bufferSourceBytes(_ value: JSValue, operation: String) throws -> [UInt8] {
        try perform { try interpreter.bufferSource(of: value, operation: operation).copiedBytes() }
    }

    /// Reports the byte capacity of an attached Uint8Array.
    package func uint8ArrayByteLength(_ value: JSValue, operation: String) throws -> Int {
        try perform { try interpreter.uint8ArraySource(of: value, operation: operation).byteLength }
    }

    /// Replaces a bounded range in an attached Uint8Array.
    package func replaceUint8ArrayBytes(
        _ bytes: [UInt8],
        in value: JSValue,
        at offset: Int,
        operation: String
    ) throws {
        try perform {
            try interpreter.uint8ArraySource(of: value, operation: operation).replaceBytes(bytes, at: offset)
        }
    }
}
