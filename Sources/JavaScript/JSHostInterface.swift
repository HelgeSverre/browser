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
        unscopable: Bool = false,
        _ body: @escaping (JSValue, [JSValue]) throws -> JSValue
    ) {
        let method = interpreter.makeBuiltin(name, length) { interpreter, receiver, arguments, _ in
            try interpreter.callHost({ try body(receiver, $0) }, arguments: arguments)
        }
        prototype[name] = .object(method)
        if unscopable {
            let key = JSPropertyKey.symbol(interpreter.symbols.unscopables)
            let names: JSObject
            if case .data(.object(let existing)) = prototype.ownProperty(key)?.slot {
                names = existing
            } else {
                names = interpreter.makeObject(prototype: nil)
                prototype.defineOwn(
                    key,
                    JSProperty(slot: .data(.object(names)), writable: false, enumerable: false)
                )
            }
            names[name] = .boolean(true)
        }
    }

    package func getter(_ name: String, _ body: @escaping (JSValue) throws -> JSValue) {
        accessor(name, get: body, set: nil)
    }

    package func accessor(
        _ name: String,
        get: @escaping (JSValue) throws -> JSValue,
        set: ((JSValue, JSValue) throws -> Void)?
    ) {
        let getter = interpreter.getter(prototype, name) { _, receiver, _, _ in try get(receiver) }
        let setter = set.map { set in
            interpreter.makeBuiltin("set \(name)", 1) { _, receiver, arguments, _ in
                try set(receiver, arguments.at(0))
                return .undefined
            }
        }
        prototype.defineOwn(name, JSProperty(slot: .accessor(getter: getter, setter: setter)))
    }

    /// Registers a static table of accessor properties whose getter and setter
    /// functions are created and stored in the prototype on first access.
    package func lazyAccessors(
        schema: JSLazyPropertySchema,
        get: @escaping (Int, JSValue) throws -> JSValue,
        set: ((Int, JSValue, JSValue) throws -> Void)? = nil
    ) {
        prototype.defineLazyProperties(schema: schema) { [weak interpreter] index in
            guard let interpreter else { return nil }
            let name = schema.keys[index].text
            let getter = interpreter.makeBuiltin("get \(name)", 0) { _, receiver, _, _ in
                try get(index, receiver)
            }
            let setter = set.map { set in
                interpreter.makeBuiltin("set \(name)", 1) { _, receiver, arguments, _ in
                    try set(index, receiver, arguments.at(0))
                    return .undefined
                }
            }
            return JSProperty(slot: .accessor(getter: getter, setter: setter))
        }
    }

    /// Web IDL constants on the prototype and its constructor. Each property is
    /// created on first access, which keeps interfaces with hundreds of them cheap.
    package func lazyConstants(schema: JSLazyPropertySchema, value: @escaping (Int) -> JSValue) {
        var objects = [prototype]
        if case .object(let constructor)? = prototype["constructor"] { objects.append(constructor) }
        for object in objects {
            object.defineLazyProperties(schema: schema) { index in
                JSProperty(slot: .data(value(index)), writable: false, configurable: false)
            }
        }
    }
}

extension JSContext {
    /// Registers a group of lazy own properties on the global object backed by a shared schema.
    /// Accessing, checking, deleting, or redefining any key runs `install` once; sibling keys
    /// installed via `defineOwn` claim their reserved slots, and the triggered key keeps its
    /// reserved slot order as well.
    package func defineLazyGlobals(
        schema: JSLazyPropertySchema,
        install: @escaping (Int) -> Void
    ) {
        globalObject.defineLazyProperties(schema: schema) { [weak self] index in
            guard let self else { return nil }
            install(index)
            let key = schema.keys[index]
            guard let property = globalObject.storedProperty(.string(key)) else { return nil }
            globalObject.removeStored(.string(key))
            return property
        }
    }

    /// A receiver-aware host method installed on an individual object rather
    /// than an interface prototype. Function.prototype.call and extracted
    /// methods still receive the object they were invoked with.
    package func defineHostMethod(
        _ name: String,
        length: Int,
        on object: JSObject,
        _ body: @escaping (JSValue, [JSValue]) throws -> JSValue
    ) {
        let method = interpreter.makeBuiltin(name, length) { interpreter, receiver, arguments, _ in
            try interpreter.callHost({ try body(receiver, $0) }, arguments: arguments)
        }
        object[name] = .object(method)
    }

    /// Install Web IDL value iterator methods on a fresh interface prototype.
    /// The array intrinsics read length and indexed properties from their receiver.
    package func installValueIterable(on prototype: JSObject) {
        installArrayLikeIterator(on: prototype)
        for name in ["entries", "keys", "values", "forEach"] {
            prototype[name] = interpreter.arrayPrototype[name]
        }
    }

    /// Web IDL LegacyUnforgeable attributes use the same accessor on every instance.
    package func unforgeableGetter(
        _ name: String,
        configurable: Bool = false,
        _ body: @escaping (JSValue) throws -> JSValue
    ) -> (JSObject) -> Void {
        let getter = interpreter.makeBuiltin("get \(name)", 0) { _, receiver, _, _ in try body(receiver) }
        let property = JSProperty(slot: .accessor(getter: getter, setter: nil), configurable: configurable)
        return { $0.defineOwn(name, property) }
    }

    /// Register a host interface whose instances are supplied by the embedder.
    /// Its intrinsic prototype remains valid if script replaces the global.
    package func installHostInterface(
        _ name: String,
        inheriting parent: JSObject? = nil,
        configure: (JSHostInterface) -> Void = { _ in }
    ) -> JSObject {
        installHostInterface(name, inheriting: parent, constructWithTarget: nil, configure: configure)
    }

    /// Some host constructors use new.target to find and initialize an existing object.
    package func installHostInterface(
        _ name: String,
        inheriting parent: JSObject?,
        constructWithTarget: ((JSObject) throws -> JSObject)?,
        configure: (JSHostInterface) -> Void
    ) -> JSObject {
        let prototype = interpreter.makeObject(prototype: parent ?? interpreter.objectPrototype)
        interpreter.defineTag(prototype, name)
        let constructor = interpreter.constructor(name, 0, prototype: prototype) { vm, _, _, newTarget in
            guard let newTarget, let constructWithTarget else {
                throw JSError.type("\(name) cannot be constructed directly")
            }
            return try vm.callHost({ _ in .object(try constructWithTarget(newTarget)) }, arguments: [])
        }
        if case .object(let inherited) = parent?["constructor"] {
            constructor.prototype = inherited
        }
        configure(JSHostInterface(prototype: prototype, interpreter: interpreter))
        return prototype
    }

    package func isConstructor(_ object: JSObject) -> Bool {
        object.realm === interpreter.realm && JSInterpreter.isConstructor(object)
    }

    /// A host task can construct on a different thread from the last script.
    /// Nested construction shares the caller's activation and preserves thrown values.
    package func construct(_ constructor: JSObject, arguments: [JSValue] = []) throws -> JSValue {
        try requireLive()
        guard isConstructor(constructor) else { throw JSError.type("Expected a constructor") }
        return try interpreter.withActivation { try interpreter.construct(constructor, arguments) }
    }

    package func setPrototype(of object: JSObject, to prototype: JSObject) throws {
        try requireLive()
        guard object.realm === interpreter.realm, prototype.realm === interpreter.realm,
            try interpreter.setPrototype(of: .object(object), to: .object(prototype))
        else { throw JSError.type("Cannot set the object prototype") }
    }

    package func makeHostObject(prototype: JSObject) -> JSObject {
        interpreter.makeObject(prototype: prototype)
    }

    /// Web IDL legacy aliases expose the same constructor under a second global name.
    package func installGlobalAlias(_ name: String, for prototype: JSObject) {
        guard let constructor = prototype["constructor"] else { return }
        globalObject.defineOwn(name, .hidden(constructor))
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
        inheriting parent: JSObject? = nil,
        on namespace: JSObject? = nil,
        tag: String? = nil,
        initialize: @escaping (JSObject, [JSValue]) throws -> Void
    ) -> JSHostInterface {
        let prototype = interpreter.makeObject(prototype: parent ?? interpreter.objectPrototype)
        interpreter.defineTag(prototype, tag ?? name)
        let constructor = interpreter.constructor(name, length, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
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
        if case .object(let inherited) = parent?["constructor"] {
            constructor.prototype = inherited
        }
        return JSHostInterface(prototype: prototype, interpreter: interpreter)
    }

    /// A legacy factory shares an interface prototype without replacing its constructor.
    package func installHostFactory(
        _ name: String,
        prototype: JSObject,
        create: @escaping ([JSValue]) throws -> JSValue
    ) {
        let factory = interpreter.makeBuiltin(name, 0, constructs: true) { vm, _, arguments, target in
            guard target != nil else { throw JSError.type("\(name) requires 'new'") }
            return try vm.callHost(create, arguments: arguments)
        }
        factory.defineOwn("prototype", .constant(.object(prototype)))
        globalObject.defineOwn(name, .hidden(.object(factory)))
    }

    /// A namespaced API keeps its constructors off the global object.
    package func installHostNamespace(_ name: String) -> JSObject {
        let namespace = interpreter.makeObject()
        interpreter.defineTag(namespace, name)
        interpreter.globalObject.defineOwn(name, .hidden(.object(namespace)))
        return namespace
    }

    package func installHostError(_ name: String, on namespace: JSObject) {
        let prototype = interpreter.makeObject(prototype: interpreter.errorPrototype)
        let parent = interpreter.errorPrototype["constructor"]
        guard case .object(let constructor) = parent else { return }
        interpreter.nativeErrorPrototypes[name] = prototype
        _ = interpreter.installError(name, prototype: prototype, parent: constructor, on: namespace)
    }

    package func hostError(_ name: String, _ message: String) -> any Error {
        JSThrow(value: .object(interpreter.makeError(name, message)))
    }

    package func makeHostFunction(
        _ name: String,
        length: Int,
        _ call: @escaping ([JSValue]) throws -> JSValue
    ) -> JSObject {
        interpreter.makeBuiltin(name, length) { interpreter, _, arguments, _ in
            try interpreter.callHost(call, arguments: arguments)
        }
    }

    /// A callable host object that ECMAScript B.3.6 lets act like `undefined`. It has no
    /// properties of its own.
    package func makeUndetectableFunction(
        prototype: JSObject,
        _ call: @escaping ([JSValue]) throws -> JSValue
    ) -> JSObject {
        let object = makeHostFunction("", length: 0, call)
        object.removeOwn("name")
        object.removeOwn("length")
        object.prototype = prototype
        object.isHTMLDDA = true
        return object
    }

    package func bigInt(_ value: JSValue) throws -> JSBigInt {
        try requireLive()
        return try interpreter.toBigInt(value)
    }

    package func number(_ value: JSValue) throws -> Double {
        try requireLive()
        return try interpreter.toNumber(value)
    }

    package func iterate(_ value: JSValue) throws -> [JSValue] {
        try requireLive()
        return try interpreter.iterate(value)
    }

    package var interruptionRequested: Bool { interpreter.interruptionRequested?() == true }

    package func frozenRecord(_ entries: [(String, JSValue)]) -> JSObject {
        let record = interpreter.makeObject(prototype: nil)
        for (name, value) in entries { record.defineConstant(name, value: value) }
        record.restrictStored(.preventExtensions)
        return record
    }

    /// Creates an ordinary realm object for a host method result.
    package func makeObject() throws -> JSObject {
        try requireLive()
        return interpreter.makeObject()
    }

}

/// A script value held privately by a host wrapper. Like a private field,
/// the reference participates in cycle collection even when it points back to the wrapper.
package struct JSHostSlot: Sendable {
    private let key: JSPrivateName

    package init(_ name: String) {
        key = JSPrivateName(name)
    }

    package subscript(_ object: JSObject) -> JSValue? {
        get { object.hostSlot(key) }
        nonmutating set { object.setHostSlot(key, newValue) }
    }
}
