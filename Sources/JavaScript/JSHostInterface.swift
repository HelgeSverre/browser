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
        let method = interpreter.makeBuiltin(name, length) { interpreter, receiver, arguments, _ in
            try interpreter.callHost({ try body(receiver, $0) }, arguments: arguments)
        }
        prototype[name] = .object(method)
    }

    package func getter(_ name: String, _ body: @escaping (JSValue) throws -> JSValue) {
        let getter = interpreter.getter(prototype, name) { _, receiver, _, _ in
            try body(receiver)
        }
        prototype.defineOwn(name, JSProperty(slot: .accessor(getter: getter, setter: nil)))
    }
}

extension JSContext {
    /// Register a host interface whose instances are supplied by the embedder.
    /// Its intrinsic prototype remains valid if script replaces the global.
    package func installHostInterface(
        _ name: String,
        inheriting parent: JSObject? = nil,
        configure: (JSHostInterface) -> Void = { _ in }
    ) -> JSObject {
        let prototype = interpreter.makeObject(prototype: parent ?? interpreter.objectPrototype)
        interpreter.defineTag(prototype, name)
        let constructor = interpreter.constructor(name, 0, prototype: prototype) { _, _, _, _ in
            throw JSError.type("\(name) cannot be constructed directly")
        }
        if case .object(let inherited) = parent?["constructor"] {
            constructor.prototype = inherited
        }
        configure(JSHostInterface(prototype: prototype, interpreter: interpreter))
        return prototype
    }

    package func makeHostObject(prototype: JSObject) -> JSObject {
        interpreter.makeObject(prototype: prototype)
    }

    /// Initialize a fresh realm's global object with a host-defined interface.
    package func installGlobalInterface(_ name: String, inheriting parent: JSObject) {
        globalObject.prototype = installHostInterface(name, inheriting: parent)
    }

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
            return try interpreter.callHost(
                { arguments in
                    try initialize(instance, arguments)
                    return .object(instance)
                },
                arguments: arguments
            )
        }
        return JSHostInterface(prototype: prototype, interpreter: interpreter)
    }

    /// Creates an ordinary realm object for a host method result.
    package func makeObject() throws -> JSObject {
        try requireLive()
        return interpreter.makeObject()
    }

}
