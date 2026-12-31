import Foundation

extension JSInterpreter {
    // MARK: Construction helpers

    func makeBuiltin(
        _ name: String,
        _ length: Int,
        constructs: Bool = false,
        capturing captures: (any JSReferenceHolder)? = nil,
        _ body: @escaping JSBuiltinBody
    ) -> JSFunction {
        let function = JSNativeFunction(
            .builtin(constructs: constructs, initialName: name),
            body: body,
            captures: captures,
            length: length,
            prototype: functionPrototype,
            shapes: realm.shapes
        )
        realm.add(function)
        return function
    }

    /// A native function without properties.
    func makeFunction(
        _ callee: JSNativeFunction.Callee,
        boundArguments: [JSValue] = [],
        prototype: JSObject?
    ) -> JSFunction {
        let function = JSNativeFunction(
            callee,
            boundArguments: boundArguments,
            length: nil,
            prototype: prototype,
            shapes: realm.shapes
        )
        realm.add(function)
        return function
    }

    /// Creates a function whose body works with script values created at run time.
    ///
    /// A closure that captured those values would keep them alive where the cycle pass cannot
    /// see. They belong in `captures` instead, and `body` should capture nothing from the realm.
    func makeBuiltin<Captures: JSReferenceHolder>(
        _ name: String,
        _ length: Int,
        capturing captures: Captures,
        _ body: @escaping (Captures, JSInterpreter, UnsafeBufferPointer<JSValue>) throws -> JSValue
    ) -> JSFunction {
        makeBuiltin(name, length, capturing: captures as any JSReferenceHolder) {
            [weak captures] interpreter, _, arguments, _ in
            // The record is gone only once the function itself has been released.
            guard let captures else { return .undefined }
            return try body(captures, interpreter, arguments)
        }
    }

    /// `direct` carries out the calls that it can without a list of arguments, with the same result as
    /// `body`.
    @discardableResult
    func method(
        _ object: JSObject,
        _ name: String,
        _ length: Int,
        direct: JSDirectBody? = nil,
        _ body: @escaping JSBuiltinBody
    ) -> JSFunction {
        let function = makeBuiltin(name, length, body)
        function.native?.direct = direct
        object.defineOwn(name, .hidden(.object(function)))
        return function
    }

    func getter(_ object: JSObject, _ name: String, _ body: @escaping JSBuiltinBody) -> JSObject {
        makeBuiltin("get \(name)", 0, body)
    }

    func defineSpeciesGetter(on constructor: JSObject) {
        let species = makeBuiltin("get [Symbol.species]", 0) { _, this, _, _ in this }
        constructor.defineOwn(
            .symbol(symbols.species),
            JSProperty(slot: .accessor(getter: species, setter: nil), writable: false, enumerable: false)
        )
    }

    /// Links a built-in constructor and its prototype without exposing a global binding.
    func makeConstructor(
        _ name: String,
        _ length: Int,
        prototype: JSObject,
        _ body: @escaping JSBuiltinBody
    ) -> JSObject {
        if installingIntrinsics { intrinsicPrototypes[.builtin(name)] = prototype }
        let function = makeBuiltin(name, length, constructs: true, body)
        // Both gain many keys, and no other object has the same ones.
        function.useDictionaryProperties()
        prototype.useDictionaryProperties()
        function.defineOwn("prototype", .constant(.object(prototype)))
        prototype.defineOwn("constructor", .hidden(.object(function)))
        return function
    }

    /// Creates a constructor, links it to `prototype` and publishes it on its namespace.
    @discardableResult
    func constructor(
        _ name: String,
        _ length: Int,
        prototype: JSObject,
        on namespace: JSObject? = nil,
        _ body: @escaping JSBuiltinBody
    ) -> JSObject {
        let function = makeConstructor(name, length, prototype: prototype, body)
        // Host namespaces are installed after the built-ins. Capture the qualified
        // name at installation so a later fallback never consults script properties.
        if !installingIntrinsics, let namespace,
            case .data(.string(let tag))? = namespace.ownProperty(.symbol(symbols.toStringTag))?.slot
        {
            intrinsicPrototypes[.host(tag, name)] = prototype
        }
        (namespace ?? globalObject).defineOwn(name, .hidden(.object(function)))
        return function
    }

    func requireObject(_ value: JSValue, _ operation: String) throws -> JSObject {
        guard case .object(let object) = value else { throw JSError.type("\(operation) requires an object") }
        return object
    }

    @inline(__always)
    func requireCallable(_ value: JSValue, _ operation: @autoclosure () -> String) throws -> JSValue {
        guard JSInterpreter.isCallable(value) else {
            throw JSError.type("\(operation()) requires a function")
        }
        return value
    }

    // MARK: Property descriptors

    private enum JSDescriptorKeys {
        static let enumerable = JSString("enumerable")
        static let configurable = JSString("configurable")
        static let value = JSString("value")
        static let writable = JSString("writable")
        static let get = JSString("get")
        static let set = JSString("set")
        static let enumerableKey = JSShapeKey.string(enumerable)
        static let configurableKey = JSShapeKey.string(configurable)
        static let valueKey = JSShapeKey.string(value)
        static let writableKey = JSShapeKey.string(writable)
        static let getKey = JSShapeKey.string(get)
        static let setKey = JSShapeKey.string(set)
        static let valuePacked = "value".packedASCII.unsafelyUnwrapped
        static let writablePacked = "writable".packedASCII.unsafelyUnwrapped
        static let getPacked = "get".packedASCII.unsafelyUnwrapped
        static let setPacked = "set".packedASCII.unsafelyUnwrapped
    }

    /// True if no object in the prototype chain starting at `start` can supply or intercept any of the
    /// six property descriptor keys.
    private static func descriptorChainIsClear(from start: JSObject?, in interpreter: JSInterpreter) -> Bool {
        if let proto = start, proto === interpreter.objectPrototype {
            let shapeID = proto.shapeID
            if shapeID != 0, shapeID == interpreter.safeDescriptorPrototypeShapeID,
                proto.prototype == nil, !proto.isProxy, proto.hostProperties == nil
            {
                return true
            }
            guard !proto.isProxy, proto.hostProperties == nil, proto.prototype == nil,
                descriptorProtoHasNoKeys(proto)
            else { return false }
            if shapeID != 0 { interpreter.safeDescriptorPrototypeShapeID = shapeID }
            return true
        }
        var current = start
        while let proto = current {
            if proto.isProxy || proto.hostProperties != nil || !descriptorProtoHasNoKeys(proto) {
                return false
            }
            current = proto.prototype
        }
        return true
    }

    private static func descriptorProtoHasNoKeys(_ proto: JSObject) -> Bool {
        let shape = proto.shape
        guard shape.count > 0 else { return true }
        return shape.index(of: JSDescriptorKeys.enumerableKey) == nil
            && shape.index(of: JSDescriptorKeys.configurableKey) == nil
            && shape.index(packed: JSDescriptorKeys.valuePacked) == nil
            && shape.index(packed: JSDescriptorKeys.writablePacked) == nil
            && shape.index(packed: JSDescriptorKeys.getPacked) == nil
            && shape.index(packed: JSDescriptorKeys.setPacked) == nil
    }

    /// True if `objectPrototype` currently has only writable data properties and no prototype, proxy,
    /// host properties, or intrinsic prototype dispatch.
    private static func objectPrototypeAllowsAssignShadowing(_ interpreter: JSInterpreter) -> Bool {
        let proto = interpreter.objectPrototype
        let shapeID = proto.shapeID
        if shapeID != 0, shapeID == interpreter.safeAssignPrototypeShapeID,
            proto.prototype == nil, !proto.isProxy, proto.hostProperties == nil,
            !proto.usesIntrinsicPrototype
        {
            return true
        }
        guard proto.prototype == nil, !proto.isProxy, proto.hostProperties == nil,
            !proto.usesIntrinsicPrototype, proto.shape.kindClass == .ordinary
        else { return false }
        let properties = proto.shape.table.properties
        let visible = Int(proto.shape.count)
        for index in 0..<visible {
            let attributes = properties[index].attributes
            if attributes.contains(.removed) { continue }
            guard attributes.isData, attributes.contains(.writable) else { return false }
        }
        if shapeID != 0 { interpreter.safeAssignPrototypeShapeID = shapeID }
        return true
    }

    /// Fast-parses a plain ordinary data-descriptor object without running scripts. Returns nil if the
    /// descriptor needs the general path (proxies, accessors, inherited keys, or invalid values).
    private static func plainDataDescriptor(_ object: JSObject, in interpreter: JSInterpreter) -> JSProperty?
    {
        guard object.kind == .ordinary, !object.isProxy, object.hostProperties == nil,
            !object.shape.isDictionary,
            object.shape.flags.contains(.allPlain),
            object.shape.flags.isDisjoint(with: [.hasSymbols, .hasPrivateNames, .mayHoldIndexKeys]),
            descriptorChainIsClear(from: object.prototype, in: interpreter)
        else { return nil }
        let count = Int(object.shape.count)
        let keys = object.shape.table.keys
        let properties = object.shape.table.properties
        var value: JSValue = .undefined
        var writable = false
        var enumerable = false
        var configurable = false
        for index in 0..<count {
            guard case .string(let name) = keys[index] else { return nil }
            let slotValue = object.cachedValue(at: properties[index].slot)
            if name == JSDescriptorKeys.value {
                value = slotValue
            } else if name == JSDescriptorKeys.writable {
                writable = JSInterpreter.toBoolean(slotValue)
            } else if name == JSDescriptorKeys.enumerable {
                enumerable = JSInterpreter.toBoolean(slotValue)
            } else if name == JSDescriptorKeys.configurable {
                configurable = JSInterpreter.toBoolean(slotValue)
            } else if name == JSDescriptorKeys.get || name == JSDescriptorKeys.set {
                return nil
            }
        }
        return JSProperty(
            slot: .data(value),
            writable: writable,
            enumerable: enumerable,
            configurable: configurable
        )
    }

    /// Fast-parses a plain ordinary descriptor object without running `hasProperty`/`get` per field.
    private func plainPropertyDescriptor(_ object: JSObject) throws -> JSPropertyDescriptor? {
        guard object.kind == .ordinary, !object.isProxy, object.hostProperties == nil,
            !object.shape.isDictionary,
            object.shape.flags.contains(.allPlain),
            object.shape.flags.isDisjoint(with: [.hasSymbols, .hasPrivateNames, .mayHoldIndexKeys]),
            JSInterpreter.descriptorChainIsClear(from: object.prototype, in: self)
        else { return nil }
        let count = Int(object.shape.count)
        let keys = object.shape.table.keys
        let properties = object.shape.table.properties
        var descriptor = JSPropertyDescriptor()
        for index in 0..<count {
            guard case .string(let name) = keys[index] else { return nil }
            let slotValue = object.cachedValue(at: properties[index].slot)
            if name == JSDescriptorKeys.enumerable {
                descriptor.enumerable = JSInterpreter.toBoolean(slotValue)
            } else if name == JSDescriptorKeys.configurable {
                descriptor.configurable = JSInterpreter.toBoolean(slotValue)
            } else if name == JSDescriptorKeys.value {
                descriptor.value = slotValue
            } else if name == JSDescriptorKeys.writable {
                descriptor.writable = JSInterpreter.toBoolean(slotValue)
            } else if name == JSDescriptorKeys.get {
                descriptor.hasGetter = true
                if case .undefined = slotValue {
                } else {
                    descriptor.getter = try requireObject(
                        try requireCallable(slotValue, "a getter"),
                        "a getter"
                    )
                }
            } else if name == JSDescriptorKeys.set {
                descriptor.hasSetter = true
                if case .undefined = slotValue {
                } else {
                    descriptor.setter = try requireObject(
                        try requireCallable(slotValue, "a setter"),
                        "a setter"
                    )
                }
            }
        }
        if descriptor.isAccessor, descriptor.isData {
            throw JSError.type("a property descriptor cannot be both an accessor and a data descriptor")
        }
        return descriptor
    }

    func toPropertyDescriptor(_ value: JSValue) throws -> JSPropertyDescriptor {
        let object = try requireObject(value, "a property descriptor")
        if let fast = try plainPropertyDescriptor(object) { return fast }
        var descriptor = JSPropertyDescriptor()
        if try hasProperty(object, "enumerable") {
            descriptor.enumerable = JSInterpreter.toBoolean(try get(object, "enumerable"))
        }
        if try hasProperty(object, "configurable") {
            descriptor.configurable = JSInterpreter.toBoolean(try get(object, "configurable"))
        }
        if try hasProperty(object, "value") { descriptor.value = try get(object, "value") }
        if try hasProperty(object, "writable") {
            descriptor.writable = JSInterpreter.toBoolean(try get(object, "writable"))
        }
        if try hasProperty(object, "get") {
            let getter = try get(object, "get")
            descriptor.hasGetter = true
            if case .undefined = getter {
            } else {
                descriptor.getter = try requireObject(try requireCallable(getter, "a getter"), "a getter")
            }
        }
        if try hasProperty(object, "set") {
            let setter = try get(object, "set")
            descriptor.hasSetter = true
            if case .undefined = setter {
            } else {
                descriptor.setter = try requireObject(try requireCallable(setter, "a setter"), "a setter")
            }
        }
        if descriptor.isAccessor, descriptor.isData {
            throw JSError.type("a property descriptor cannot be both an accessor and a data descriptor")
        }
        return descriptor
    }

    func fromPropertyDescriptor(_ property: JSProperty) -> JSValue {
        let result = makeObject()
        switch property.slot {
        case .data(let value):
            result.defineOwn("value", JSProperty(slot: .data(value)))
            result.defineOwn("writable", JSProperty(slot: .data(.boolean(property.writable))))
        case .host(let accessor):
            result.defineOwn("value", JSProperty(slot: .data(accessor.getter())))
            result.defineOwn("writable", JSProperty(slot: .data(.boolean(accessor.setter != nil))))
        case .accessor(let getter, let setter):
            result.defineOwn("get", JSProperty(slot: .data(getter.map(JSValue.object) ?? .undefined)))
            result.defineOwn("set", JSProperty(slot: .data(setter.map(JSValue.object) ?? .undefined)))
        }
        result.defineOwn("enumerable", JSProperty(slot: .data(.boolean(property.enumerable))))
        result.defineOwn("configurable", JSProperty(slot: .data(.boolean(property.configurable))))
        return .object(result)
    }

    /// `CreateListFromArrayLike`.
    func list(fromArrayLike value: JSValue) throws -> [JSValue] {
        let object = try requireObject(value, "an argument list")
        if object.kind == .array, !object.hasStoredNames, object.elements.isComplete {
            return object.elements.values
        }
        let length = try lengthOfArrayLike(object)
        var result: [JSValue] = []
        var index = 0.0
        while index < length {
            try step()
            if let position = Int(exactly: index), position >= 0,
                let element = try fastArrayLikeElement(object, index: position)
            {
                result.append(element)
            } else {
                result.append(try get(object, JSNumber.string(from: index)))
            }
            index += 1
        }
        return result
    }

    // MARK: Installation

    func installIntrinsics() {
        // `%ThrowTypeError%` and the restricted function properties that share it.
        let thrower = makeBuiltin("", 0) { _, _, _, _ in
            throw JSError.type("'caller', 'callee' and 'arguments' are restricted function properties")
        }
        thrower.restrictStored(.seal)
        throwTypeError = thrower
        for name in ["caller", "arguments"] {
            functionPrototype.defineOwn(
                name,
                JSProperty(
                    slot: .accessor(getter: thrower, setter: thrower),
                    writable: false,
                    enumerable: false
                )
            )
        }

        installObject()
        installFunction()
        installErrors()
        installArray()
        installArrayBuffer()
        installTypedViews()
        installString()
        installGlobals()
        installNumberAndBoolean()
        installBigInt()
        installMath()
        installSymbol()
        installIteration()
        installDisposableStacks()
        installIterator()
        installReflect()
        installJSON()
        installKeyedCollections()
        installWeakRefs()
        installDate()
        installTemporal()
        installIntl()
        installURIFunctions()
        installPromise()
        installRegExp()
        installRegExpLegacyStatics()
        installUint8ArrayEncoding()
        installLegacyStringMethods()
        installProxy()
        installGrouping()
    }

    private func installGlobals() {
        globalObject.defineOwn("globalThis", .hidden(.object(globalObject)))
        globalObject.defineOwn("undefined", .constant(.undefined))
        globalObject.defineOwn("NaN", .constant(.number(.nan)))
        globalObject.defineOwn("Infinity", .constant(.number(.infinity)))

        method(globalObject, "isNaN", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.toNumber(arguments.at(0)).isNaN)
        }
        method(globalObject, "isFinite", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.toNumber(arguments.at(0)).isFinite)
        }
        method(globalObject, "parseFloat", 1, direct: JSDirect.parseFloat) { interpreter, _, arguments, _ in
            .number(JSInterpreter.parseFloat(try interpreter.toJSString(arguments.at(0))))
        }
        method(globalObject, "parseInt", 2, direct: JSDirect.parseInt) { interpreter, _, arguments, _ in
            let text = try interpreter.toJSString(arguments.at(0))
            return .number(JSInterpreter.parseInt(text, radix: try interpreter.toInt32(arguments.at(1))))
        }
        let eval = makeBuiltin("eval", 1) { interpreter, _, arguments, _ in
            try interpreter.performEval(arguments.at(0), callerScope: nil)
        }
        evalFunction = eval
        globalObject.defineOwn("eval", .hidden(.object(eval)))
    }

    static func parseFloat(_ text: JSString) -> Double {
        text.withUTF8 { JSNumber.decimalPrefix(JSNumber.trim($0), requireWhole: false) } ?? .nan
    }

    static func parseInt(_ text: JSString, radix requested: Int32) -> Double {
        text.withUTF8 { text in
            var bytes = JSNumber.trim(text)[...]
            let negative = bytes.first == UInt8(ascii: "-")
            if negative || bytes.first == UInt8(ascii: "+") { bytes = bytes.dropFirst() }
            var radix = requested == 0 ? 10 : Int(requested)
            guard 2...36 ~= radix else { return .nan }
            if requested == 0 || radix == 16, bytes.first == UInt8(ascii: "0"),
                let marker = bytes.dropFirst().first, marker | 0x20 == UInt8(ascii: "x")
            {
                bytes = bytes.dropFirst(2)
                radix = 16
            }
            let (value, count) = JSNumber.digits(bytes, radix: radix)
            guard count > 0 else { return .nan }
            return negative ? -value : value
        }
    }

    // MARK: Object

    private func installObject() {
        let object = constructor("Object", 1, prototype: objectPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            if let newTarget, newTarget !== interpreter.objectConstructor {
                let prototype = try interpreter.prototype(
                    forNew: newTarget,
                    default: interpreter.objectPrototype
                )
                return .object(interpreter.makeObject(prototype: prototype))
            }
            if JSInterpreter.isNullish(arguments.at(0)) { return .object(interpreter.makeObject()) }
            return .object(try interpreter.toObject(arguments.at(0)))
        }

        objectConstructor = object
        method(object, "getPrototypeOf", 1) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            return try interpreter.getPrototypeOf(target).map(JSValue.object) ?? .null
        }
        method(object, "setPrototypeOf", 2) { interpreter, _, arguments, _ in
            let value = arguments.at(0)
            if JSInterpreter.isNullish(value) {
                throw JSError.type("Object.setPrototypeOf requires an object")
            }
            guard try interpreter.setPrototype(of: value, to: arguments.at(1)) else {
                throw JSError.type("cannot set the prototype of this object")
            }
            return value
        }
        method(object, "create", 2) { interpreter, _, arguments, _ in
            let result: JSObject
            switch arguments.at(0) {
            case .object(let prototype): result = interpreter.makeObject(prototype: prototype)
            case .null: result = interpreter.makeObject(prototype: nil)
            default: throw JSError.type("an object prototype may only be an object or null")
            }
            if case .undefined = arguments.at(1) {
            } else {
                try interpreter.defineProperties(result, arguments.at(1))
            }
            return .object(result)
        }
        let definePropertyDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 3 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0],
                case .string(let name) = args[1],
                case .object(let descriptorObject) = args[2],
                target.kind == .ordinary, !target.isProxy, target.hostProperties == nil,
                target.extensible, !target.shape.flags.contains(.hasLazy),
                let packed = name.packedASCII, target.storesName(packed),
                target.shape.index(packed: packed) == nil
            else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                guard let property = JSInterpreter.plainDataDescriptor(descriptorObject, in: interpreter)
                else { return false }
                target.defineOwn(.string(name), property, origin: .data)
                return JSDirect.store(args[0], in: result)
            }
        }
        method(object, "defineProperty", 3, direct: definePropertyDirect) { interpreter, _, arguments, _ in
            let target = try interpreter.requireObject(arguments.at(0), "Object.defineProperty")
            let key = try interpreter.toPropertyKey(arguments.at(1))
            let descriptor = try interpreter.toPropertyDescriptor(arguments.at(2))
            guard try interpreter.defineOwnProperty(target, key, descriptor, origin: .data) else {
                throw JSError.type("cannot redefine property '\(key)'")
            }
            return arguments.at(0)
        }
        method(object, "defineProperties", 2) { interpreter, _, arguments, _ in
            let target = try interpreter.requireObject(arguments.at(0), "Object.defineProperties")
            try interpreter.defineProperties(target, arguments.at(1))
            return arguments.at(0)
        }
        method(object, "getOwnPropertyDescriptor", 2) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            let key = try interpreter.toPropertyKey(arguments.at(1))
            return try interpreter.getOwnProperty(target, key).map(interpreter.fromPropertyDescriptor)
                ?? .undefined
        }
        let getOwnPropertyNamesDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0],
                let keyCount = target.countOrdinaryStringKeys(enumerableOnly: false)
            else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                let array = interpreter.makePooledArray()
                array.fillStringKeys(of: target, count: keyCount, enumerableOnly: false)
                return JSDirect.store(.object(array), in: result)
            }
        }
        method(object, "getOwnPropertyNames", 1, direct: getOwnPropertyNamesDirect) {
            interpreter,
            _,
            arguments,
            _ in
            let target = try interpreter.toObject(arguments.at(0))
            if let count = target.countOrdinaryStringKeys(enumerableOnly: false) {
                let result = interpreter.makeArray()
                result.fillStringKeys(of: target, count: count, enumerableOnly: false)
                return .object(result)
            }
            return .object(interpreter.makeArray(try interpreter.ownStringKeys(target).map(JSValue.string)))
        }
        method(object, "getOwnPropertySymbols", 1) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            let symbols = try interpreter.ownPropertyKeys(target).filter {
                if case .symbol = $0 { true } else { false }
            }
            return .object(interpreter.makeArray(symbols.map(\.value)))
        }
        let keysDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0],
                let keyCount = target.countOrdinaryStringKeys(enumerableOnly: true)
            else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard keyCount <= 62, remaining & 63 >= 2 + keyCount else { return false }
                let array = interpreter.makePooledArray()
                array.fillStringKeys(of: target, count: keyCount, enumerableOnly: true)
                interpreter.executionState.pointee.stepsRemaining = remaining &- keyCount
                return JSDirect.store(.object(array), in: result)
            }
        }
        method(object, "keys", 1, direct: keysDirect) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            if let count = target.countOrdinaryStringKeys(enumerableOnly: true) {
                try interpreter.step(count: count)
                let result = interpreter.makeArray()
                result.fillStringKeys(of: target, count: count, enumerableOnly: true)
                return .object(result)
            }
            return .object(
                interpreter.makeArray(try interpreter.enumerableKeys(of: target).map(JSValue.string))
            )
        }
        let valuesDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0],
                let (stringCount, valueCount) = target.countEnumerableDataStringKeys()
            else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard stringCount <= 62, remaining & 63 >= 2 + stringCount else { return false }
                let array = interpreter.makePooledArray()
                array.fillValues(of: target, count: valueCount)
                interpreter.executionState.pointee.stepsRemaining = remaining &- stringCount
                return JSDirect.store(.object(array), in: result)
            }
        }
        method(object, "values", 1, direct: valuesDirect) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            if let (stringCount, valueCount) = target.countEnumerableDataStringKeys() {
                try interpreter.step(count: stringCount)
                let result = interpreter.makeArray()
                result.fillValues(of: target, count: valueCount)
                return .object(result)
            }
            var values: [JSValue] = []
            for key in try interpreter.ownStringKeys(target) {
                try interpreter.step()
                guard try interpreter.getOwnProperty(target, .string(key))?.enumerable == true else {
                    continue
                }
                values.append(try interpreter.get(target, .string(key)))
            }
            return .object(interpreter.makeArray(values))
        }
        let entriesDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0],
                let (stringCount, entryCount) = target.countEnumerableDataStringKeys()
            else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard stringCount <= 62, remaining & 63 >= 2 + stringCount else { return false }
                let array = interpreter.makePooledArray()
                if entryCount > 0 {
                    withUnsafeTemporaryAllocation(of: JSValue.self, capacity: entryCount) { buffer in
                        let start = buffer.baseAddress.unsafelyUnwrapped
                        var written = 0
                        target.forEachEnumerableDataEntry { key, value in
                            let pair = interpreter.makePooledArray()
                            pair.initializePair(.string(key), value)
                            (start + written).initialize(to: .object(pair))
                            written += 1
                        }
                        assert(written == entryCount)
                        array.moveElements(from: start, count: written)
                    }
                }
                interpreter.executionState.pointee.stepsRemaining = remaining &- stringCount
                return JSDirect.store(.object(array), in: result)
            }
        }
        method(object, "entries", 1, direct: entriesDirect) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            if let (stringCount, entryCount) = target.countEnumerableDataStringKeys() {
                try interpreter.step(count: stringCount)
                let result = interpreter.makeArray()
                if entryCount > 0 {
                    withUnsafeTemporaryAllocation(of: JSValue.self, capacity: entryCount) { buffer in
                        let start = buffer.baseAddress.unsafelyUnwrapped
                        var written = 0
                        target.forEachEnumerableDataEntry { key, value in
                            let pair = interpreter.makeArray()
                            pair.initializePair(.string(key), value)
                            (start + written).initialize(to: .object(pair))
                            written += 1
                        }
                        assert(written == entryCount)
                        result.moveElements(from: start, count: written)
                    }
                }
                return .object(result)
            }
            var entries: [JSValue] = []
            for key in try interpreter.ownStringKeys(target) {
                try interpreter.step()
                guard try interpreter.getOwnProperty(target, .string(key))?.enumerable == true else {
                    continue
                }
                entries.append(
                    .object(interpreter.makeArray([.string(key), try interpreter.get(target, .string(key))]))
                )
            }
            return .object(interpreter.makeArray(entries))
        }
        let assignDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 2, count <= 4 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0],
                target.shape.kindClass == .ordinary, !target.isProxy, target.hostProperties == nil,
                target.extensible, !target.usesIntrinsicPrototype
            else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                if count == 2 {
                    let raw = args[1]
                    if JSInterpreter.isNullish(raw) { return JSDirect.store(args[0], in: result) }
                    guard case .object(let source) = raw else { return false }
                    let sourceCount = Int(source.shape.count)
                    let remaining = interpreter.executionState.pointee.stepsRemaining
                    guard sourceCount <= 62, remaining & 63 >= 2 + sourceCount else { return false }
                    guard target.assignPlainData(from: source, charge: { _ in }) else { return false }
                    interpreter.executionState.pointee.stepsRemaining = remaining &- sourceCount
                    return JSDirect.store(args[0], in: result)
                }
                guard let proto = target.prototype, proto === interpreter.objectPrototype,
                    JSInterpreter.objectPrototypeAllowsAssignShadowing(interpreter)
                else { return false }
                let targetHasOwn = target.shape.count > 0
                var totalSteps = 0
                for index in 1..<count {
                    let raw = args[index]
                    if JSInterpreter.isNullish(raw) { continue }
                    guard case .object(let source) = raw else { return false }
                    let sourceShape = source.shape
                    guard sourceShape.kindClass == .ordinary, !sourceShape.isDictionary,
                        sourceShape.flags.contains(.allPlain),
                        sourceShape.flags.isDisjoint(with: [.mayHoldIndexKeys, .hasSymbols]),
                        source.shapeID != 0, source.hostProperties == nil
                    else { return false }
                    let sourceCount = Int(sourceShape.count)
                    totalSteps += sourceCount
                    if targetHasOwn, source !== target {
                        let keys = sourceShape.table.keys
                        for keyIndex in 0..<sourceCount {
                            if let existing = target.shape.index(of: keys[keyIndex]) {
                                let attributes = target.shape.property(at: existing).attributes
                                guard attributes.isData, attributes.contains(.writable) else { return false }
                            }
                        }
                    }
                }
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard totalSteps <= 62, remaining & 63 >= 2 + totalSteps else { return false }
                for index in 1..<count {
                    let raw = args[index]
                    if JSInterpreter.isNullish(raw) { continue }
                    guard case .object(let source) = raw else { return false }
                    _ = target.assignPlainData(from: source, charge: { _ in })
                }
                interpreter.executionState.pointee.stepsRemaining = remaining &- totalSteps
                return JSDirect.store(args[0], in: result)
            }
        }
        method(object, "assign", 2, direct: assignDirect) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            for source in arguments.dropFirst() where !JSInterpreter.isNullish(source) {
                let from = try interpreter.toObject(source)
                if try target.assignPlainData(from: from, charge: { try interpreter.step(count: $0) }) {
                    continue
                }
                for key in try interpreter.ownPropertyKeys(from) {
                    try interpreter.step()
                    guard try interpreter.getOwnProperty(from, key)?.enumerable == true else { continue }
                    let value = try interpreter.get(from, key)
                    guard try interpreter.set(target, key, value, receiver: .object(target)) else {
                        throw JSError.type("cannot assign to read-only property '\(key)'")
                    }
                }
            }
            return .object(target)
        }
        method(object, "getOwnPropertyDescriptors", 1) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            let result = interpreter.makeObject()
            for key in try interpreter.ownPropertyKeys(target) {
                try interpreter.step()
                guard let property = try interpreter.getOwnProperty(target, key) else { continue }
                try interpreter.createDataProperty(
                    result,
                    key,
                    interpreter.fromPropertyDescriptor(property),
                    origin: .data
                )
            }
            return .object(result)
        }
        let fromEntriesDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                guard let array = interpreter.pristineArray(args[0], reading: .max),
                    array.hostProperties == nil
                else { return false }
                let entryCount = array.elements.count
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard entryCount <= 62, remaining & 63 >= 2 + entryCount else { return false }
                for index in 0..<entryCount {
                    guard case .object(let pair) = array.elements[index],
                        pair.kind == .array, !pair.isProxy, pair.hostProperties == nil,
                        !pair.hasStoredNames, pair.elements.isComplete, pair.elements.count >= 2,
                        case .string = pair.elements[0]
                    else { return false }
                }
                let object = interpreter.makePooledObject()
                if entryCount == 1 {
                    guard case .object(let pair) = array.elements[0],
                        case .string(let key) = pair.elements[0]
                    else { return false }
                    object.appendData(key, pair.elements[1], origin: .data)
                } else if entryCount > 1 {
                    object.reserveSlots(entryCount)
                    for index in 0..<entryCount {
                        guard case .object(let pair) = array.elements[index],
                            case .string(let key) = pair.elements[0]
                        else { return false }
                        object.defineOwn(
                            .string(key),
                            JSProperty(slot: .data(pair.elements[1])),
                            origin: .data
                        )
                    }
                }
                interpreter.executionState.pointee.stepsRemaining = remaining &- entryCount
                return JSDirect.store(.object(object), in: result)
            }
        }
        method(object, "fromEntries", 1, direct: fromEntriesDirect) { interpreter, _, arguments, _ in
            if JSInterpreter.isNullish(arguments.at(0)) {
                throw JSError.type("Object.fromEntries requires an iterable")
            }
            let result = interpreter.makeObject()
            if let array = interpreter.pristineArray(arguments.at(0), reading: .max),
                array.hostProperties == nil
            {
                let count = array.elements.count
                var isPlain = true
                for index in 0..<count {
                    guard case .object(let pair) = array.elements[index],
                        pair.kind == .array, !pair.isProxy, pair.hostProperties == nil,
                        !pair.hasStoredNames, pair.elements.isComplete, pair.elements.count >= 2,
                        case .string = pair.elements[0]
                    else {
                        isPlain = false
                        break
                    }
                }
                if isPlain {
                    try interpreter.step(count: count)
                    if count == 1 {
                        guard case .object(let pair) = array.elements[0],
                            case .string(let key) = pair.elements[0]
                        else { preconditionFailure("validated above") }
                        result.appendData(key, pair.elements[1], origin: .data)
                        return .object(result)
                    }
                    if count > 1 { result.reserveSlots(count) }
                    for index in 0..<count {
                        guard case .object(let pair) = array.elements[index],
                            case .string(let key) = pair.elements[0]
                        else { preconditionFailure("validated above") }
                        result.defineOwn(
                            .string(key),
                            JSProperty(slot: .data(pair.elements[1])),
                            origin: .data
                        )
                    }
                    return .object(result)
                }
            }
            let record = try interpreter.getIterator(arguments.at(0))
            while let entry = try interpreter.iteratorStep(record) {
                try interpreter.closingOnThrow(record) {
                    guard case .object(let pair) = entry else {
                        throw JSError.type("an entry must be an object")
                    }
                    let key = try interpreter.get(pair, "0")
                    let value = try interpreter.get(pair, "1")
                    try interpreter.createDataProperty(
                        result,
                        try interpreter.toPropertyKey(key),
                        value,
                        origin: .data
                    )
                }
            }
            return .object(result)
        }
        method(object, "is", 2) { _, _, arguments, _ in
            .boolean(JSInterpreter.sameValue(arguments.at(0), arguments.at(1)))
        }
        let hasOwnDirect: JSDirectBody = { arguments, count, result, _ in
            guard count >= 2 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0],
                case .string(let name) = args[1],
                let packed = name.packedASCII,
                target.hostProperties?.lazy == nil,
                target.storesName(packed)
            else { return false }
            return JSDirect.store(.boolean(target.shape.index(packed: packed) != nil), in: result)
        }
        method(object, "hasOwn", 2, direct: hasOwnDirect) { interpreter, _, arguments, _ in
            let target = try interpreter.toObject(arguments.at(0))
            let rawKey = arguments.at(1)
            if case .string(let name) = rawKey, let packed = name.packedASCII,
                target.hostProperties?.lazy == nil, target.storesName(packed)
            {
                return .boolean(target.shape.index(packed: packed) != nil)
            }
            let key = try interpreter.toPropertyKey(rawKey)
            return .boolean(try interpreter.getOwnProperty(target, key) != nil)
        }
        method(object, "preventExtensions", 1) { interpreter, _, arguments, _ in
            if case .object(let target) = arguments.at(0) {
                guard try interpreter.preventExtensions(target) else {
                    throw JSError.type("cannot prevent extensions of this object")
                }
            }
            return arguments.at(0)
        }
        method(object, "isExtensible", 1) { interpreter, _, arguments, _ in
            if case .object(let target) = arguments.at(0) {
                return .boolean(try interpreter.isExtensible(target))
            }
            return .boolean(false)
        }
        let freezeDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0] else {
                return JSDirect.store(args[0], in: result)
            }
            guard !target.isProxy, target.hostProperties == nil, target.hostOperations == nil,
                target.shape.kindClass == .ordinary, target.elements.isEmpty,
                !target.shape.flags.contains(.hasLazy), target.mappedParameters.count == 0
            else { return false }
            let propCount = Int(target.shape.count)
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard propCount <= 62, remaining & 63 >= 2 + propCount else { return false }
                target.restrictStored(.freeze)
                interpreter.executionState.pointee.stepsRemaining = remaining &- propCount
                return JSDirect.store(args[0], in: result)
            }
        }
        method(object, "freeze", 1, direct: freezeDirect) { interpreter, _, arguments, _ in
            if case .object(let target) = arguments.at(0) {
                try interpreter.setIntegrity(of: target, frozen: true)
            }
            return arguments.at(0)
        }
        method(object, "seal", 1) { interpreter, _, arguments, _ in
            if case .object(let target) = arguments.at(0) {
                try interpreter.setIntegrity(of: target, frozen: false)
            }
            return arguments.at(0)
        }
        @inline(__always)
        func checkIntegrityDirect(
            _ arguments: UnsafeRawPointer,
            _ count: Int,
            _ result: UnsafeMutableRawPointer,
            _ rawInterpreter: UnsafeRawPointer,
            frozen: Bool
        ) -> Bool {
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let target) = args[0] else {
                return JSDirect.store(.boolean(true), in: result)
            }
            guard !target.isProxy, target.hostProperties == nil,
                target.shape.kindClass == .ordinary, target.elements.isEmpty,
                !target.shape.flags.contains(.hasLazy),
                !target.shape.flags.contains(.hasPrivateNames)
            else { return false }
            if target.extensible { return JSDirect.store(.boolean(false), in: result) }
            let propCount = Int(target.shape.count)
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard propCount <= 62, remaining & 63 >= 2 + propCount else { return false }
                let properties = target.shape.table.properties
                var ok = true
                for index in 0..<propCount {
                    let attributes = properties[index].attributes
                    if attributes.contains(.removed) { continue }
                    if attributes.contains(.configurable)
                        || (frozen && attributes.isData && attributes.contains(.writable))
                    {
                        ok = false
                        break
                    }
                }
                interpreter.executionState.pointee.stepsRemaining = remaining &- propCount
                return JSDirect.store(.boolean(ok), in: result)
            }
        }
        let isFrozenDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            checkIntegrityDirect(arguments, count, result, rawInterpreter, frozen: true)
        }
        let isSealedDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            checkIntegrityDirect(arguments, count, result, rawInterpreter, frozen: false)
        }
        method(object, "isFrozen", 1, direct: isFrozenDirect) {
            interpreter,
            _,
            arguments,
            _ in
            guard case .object(let target) = arguments.at(0) else { return .boolean(true) }
            return .boolean(try interpreter.hasIntegrity(target, frozen: true))
        }
        method(object, "isSealed", 1, direct: isSealedDirect) {
            interpreter,
            _,
            arguments,
            _ in
            guard case .object(let target) = arguments.at(0) else { return .boolean(true) }
            return .boolean(try interpreter.hasIntegrity(target, frozen: false))
        }

        method(objectPrototype, "hasOwnProperty", 1) { interpreter, this, arguments, _ in
            let key = try interpreter.toPropertyKey(arguments.at(0))
            return .boolean(try interpreter.getOwnProperty(try interpreter.toObject(this), key) != nil)
        }
        method(objectPrototype, "isPrototypeOf", 1) { interpreter, this, arguments, _ in
            guard case .object(let value) = arguments.at(0) else { return .boolean(false) }
            let target = try interpreter.toObject(this)
            var current = try interpreter.getPrototypeOf(value)
            while let candidate = current {
                try interpreter.step()
                if candidate === target { return .boolean(true) }
                current = try interpreter.getPrototypeOf(candidate)
            }
            return .boolean(false)
        }
        method(objectPrototype, "propertyIsEnumerable", 1) { interpreter, this, arguments, _ in
            let key = try interpreter.toPropertyKey(arguments.at(0))
            return .boolean(
                try interpreter.getOwnProperty(try interpreter.toObject(this), key)?.enumerable ?? false
            )
        }
        // Annex B accessor helpers.
        for (name, isGetter) in [("__defineGetter__", true), ("__defineSetter__", false)] {
            method(objectPrototype, name, 2) { interpreter, this, arguments, _ in
                let target = try interpreter.toObject(this)
                guard case .object(let function) = arguments.at(1), JSInterpreter.isCallable(arguments.at(1))
                else { throw JSError.type("Object.prototype.\(name) requires a function") }
                var descriptor = JSPropertyDescriptor(enumerable: true, configurable: true)
                if isGetter {
                    (descriptor.getter, descriptor.hasGetter) = (function, true)
                } else {
                    (descriptor.setter, descriptor.hasSetter) = (function, true)
                }
                let key = try interpreter.toPropertyKey(arguments.at(0))
                guard try interpreter.defineOwnProperty(target, key, descriptor, origin: .data) else {
                    throw JSError.type("cannot redefine property '\(key)'")
                }
                return .undefined
            }
        }
        for (name, isGetter) in [("__lookupGetter__", true), ("__lookupSetter__", false)] {
            method(objectPrototype, name, 1) { interpreter, this, arguments, _ in
                var current: JSObject? = try interpreter.toObject(this)
                let key = try interpreter.toPropertyKey(arguments.at(0))
                while let object = current {
                    try interpreter.step()
                    if let property = try interpreter.getOwnProperty(object, key) {
                        guard case .accessor(let getter, let setter) = property.slot else {
                            return .undefined
                        }
                        return (isGetter ? getter : setter).map(JSValue.object) ?? .undefined
                    }
                    current = try interpreter.getPrototypeOf(object)
                }
                return .undefined
            }
        }
        method(objectPrototype, "valueOf", 0) { interpreter, this, _, _ in
            .object(try interpreter.toObject(this))
        }
        let objectToStringDirect: JSDirectBody = { arguments, _, result, interpreter in
            let this = (arguments.assumingMemoryBound(to: JSValue.self) - 1).pointee
            let tag: JSString
            switch this {
            case .undefined: tag = JSObjectTags.undefined
            case .null: tag = JSObjectTags.null
            case .object(let object):
                guard !object.isProxy else { return false }
                let resolved = Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef {
                    interpreter -> JSString? in
                    let found = interpreter.lookupSymbolSlot(object, interpreter.symbols.toStringTag)
                    switch found.kind {
                    case .absent: return JSObjectTags.builtIn(object)
                    case .data:
                        let storage = found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                            $0.cachedStorage(at: found.slot)
                        }
                        if case .string(let custom) = storage.pointee {
                            return interpreter.formatObjectTag(custom)
                        }
                        return JSObjectTags.builtIn(object)
                    case .getter, .undecided: return nil
                    }
                }
                guard let resolved else { return false }
                tag = resolved
            default: return false
            }
            return JSDirect.store(.string(tag), in: result)
        }
        method(objectPrototype, "toString", 0, direct: objectToStringDirect) { interpreter, this, _, _ in
            .string(try interpreter.objectTagString(of: this))
        }
        method(objectPrototype, "toLocaleString", 0) { interpreter, this, _, _ in
            try interpreter.call(try interpreter.getValue(this, "toString"), this: this, [])
        }
        let protoGetter = getter(objectPrototype, "__proto__") { interpreter, this, _, _ in
            try interpreter.getPrototypeOf(try interpreter.toObject(this)).map(JSValue.object) ?? .null
        }
        let protoSetter = makeBuiltin("set __proto__", 1) { interpreter, this, arguments, _ in
            if JSInterpreter.isNullish(this) {
                throw JSError.type("cannot set __proto__ of \(this.description)")
            }
            switch arguments.at(0) {
            case .object, .null:
                guard try interpreter.setPrototype(of: this, to: arguments.at(0)) else {
                    throw JSError.type("cannot set the prototype of this object")
                }
            default: break
            }
            return .undefined
        }
        objectPrototype.defineOwn(
            "__proto__",
            JSProperty(
                slot: .accessor(getter: protoGetter, setter: protoSetter),
                writable: false,
                enumerable: false
            )
        )
    }

    /// Sets `[[Prototype]]`. Returns false when the object rejects the change.
    func setPrototype(of value: JSValue, to prototype: JSValue) throws -> Bool {
        let replacement: JSObject?
        switch prototype {
        case .object(let object): replacement = object
        case .null: replacement = nil
        default: throw JSError.type("an object prototype may only be an object or null")
        }
        guard case .object(let target) = value else { return true }
        if let proxy = target.proxy { return try setPrototypeOf(proxy: proxy, to: replacement) }
        if self.prototype(of: target) === replacement { return true }
        // `Object.prototype` is an immutable prototype exotic object.
        guard target.extensible, target !== objectPrototype else { return false }
        var current = replacement
        while let candidate = current {
            if candidate === target { return false }
            // The search for a cycle ends at a proxy, whose prototype is not a stored value.
            if candidate.isProxy { break }
            current = self.prototype(of: candidate)
        }
        target.usesIntrinsicPrototype = false
        target.prototype = replacement
        return true
    }

    func enumerableKeys(of object: JSObject) throws -> [JSString] {
        var keys: [JSString] = []
        for key in try ownStringKeys(object) {
            try step()
            if try getOwnProperty(object, .string(key))?.enumerable == true { keys.append(key) }
        }
        return keys
    }

    func defineProperties(_ target: JSObject, _ properties: JSValue) throws {
        let source = try toObject(properties)
        var descriptors: [(JSPropertyKey, JSPropertyDescriptor)] = []
        for key in try ownPropertyKeys(source) {
            try step()
            guard try getOwnProperty(source, key)?.enumerable == true else { continue }
            descriptors.append((key, try toPropertyDescriptor(try get(source, key))))
        }
        for (key, descriptor) in descriptors {
            guard try defineOwnProperty(target, key, descriptor, origin: .data) else {
                throw JSError.type("cannot redefine property '\(key)'")
            }
        }
    }

    /// `SetIntegrityLevel`.
    func setIntegrity(of object: JSObject, frozen: Bool) throws {
        guard try preventExtensions(object) else {
            throw JSError.type("cannot prevent extensions of this object")
        }
        // An element of an arguments object that becomes read-only keeps the value of its parameter.
        if object.isProxy || object.mappedParameters.count > 0 {
            for key in try ownPropertyKeys(object) {
                try step()
                var descriptor = JSPropertyDescriptor(configurable: false)
                if frozen {
                    guard let current = try getOwnProperty(object, key) else { continue }
                    if !current.isAccessor { descriptor.writable = false }
                }
                guard try defineOwnProperty(object, key, descriptor) else {
                    throw JSError.type("cannot redefine property '\(key)'")
                }
            }
            return
        }
        if object.hostProperties == nil, object.shape.kindClass == .ordinary, object.elements.isEmpty,
            !object.shape.flags.contains(.hasLazy)
        {
            var stringCount = 0
            let keys = object.shape.table.keys
            let visible = Int(object.shape.count)
            for index in 0..<visible {
                if case .string = keys[index] { stringCount += 1 }
            }
            if stringCount > 0 { try step(count: stringCount) }
            object.restrictStored(frozen ? .freeze : .seal)
            return
        }
        object.materializeLazyProperties()
        object.sparsify(from: 0)
        if object.kind == .array, frozen { object.lengthWritable = false }
        try object.shape.forEachProperty { key, _ in
            if case .string = key { try step() }
        }
        object.restrictStored(frozen ? .freeze : .seal)
    }

    func hasIntegrity(_ object: JSObject, frozen: Bool) throws -> Bool {
        if try isExtensible(object) { return false }
        if !object.isProxy, object.hostProperties == nil, object.shape.kindClass == .ordinary,
            object.elements.isEmpty, !object.shape.flags.contains(.hasLazy),
            !object.shape.flags.contains(.hasPrivateNames)
        {
            let properties = object.shape.table.properties
            let visible = Int(object.shape.count)
            for index in 0..<visible {
                try step()
                let attributes = properties[index].attributes
                if attributes.contains(.removed) { continue }
                if attributes.contains(.configurable) { return false }
                if frozen, attributes.isData, attributes.contains(.writable) { return false }
            }
            return true
        }
        for key in try ownPropertyKeys(object) {
            try step()
            guard let property = try getOwnProperty(object, key) else { continue }
            if property.configurable { return false }
            if frozen, case .data = property.slot, property.writable { return false }
        }
        return true
    }

    private enum JSObjectTags {
        static let undefined = JSString("[object Undefined]")
        static let null = JSString("[object Null]")
        static let object = JSString("[object Object]")
        static let array = JSString("[object Array]")
        static let function = JSString("[object Function]")
        static let error = JSString("[object Error]")
        static let boolean = JSString("[object Boolean]")
        static let number = JSString("[object Number]")
        static let string = JSString("[object String]")
        static let arguments = JSString("[object Arguments]")
        static let date = JSString("[object Date]")
        static let regExp = JSString("[object RegExp]")
        static let arrayBuffer = JSString("[object ArrayBuffer]")
        static let dataView = JSString("[object DataView]")
        private static let prefix: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            0x5B, 0x6F, 0x62, 0x6A, 0x65, 0x63, 0x74, 0x20  // "[object "
        )

        @inline(__always)
        static func builtIn(_ object: JSObject) -> JSString {
            if object.kind == .array { return array }
            if object.isCallable { return function }
            switch object.kind {
            case .array: return array
            case .error: return error
            case .boolean: return boolean
            case .number: return number
            case .string: return string
            case .arguments: return arguments
            case .date: return date
            case .regExp: return regExp
            case .arrayBuffer: return arrayBuffer
            case .dataView: return dataView
            case .function, .ordinary, .symbol, .bigInt, .promise, .typedArray: return self.object
            }
        }

        @inline(__always)
        static func format(_ tag: JSString) -> JSString {
            guard tag.isASCII else { return JSString("[object \(tag.text)]") }
            return JSString(asciiCapacity: 9 + tag.length) { writer in
                writer.append(prefix.0)
                writer.append(prefix.1)
                writer.append(prefix.2)
                writer.append(prefix.3)
                writer.append(prefix.4)
                writer.append(prefix.5)
                writer.append(prefix.6)
                writer.append(prefix.7)
                tag.withUTF8 { bytes in
                    for byte in bytes { writer.append(byte) }
                }
                writer.append(0x5D)  // "]"
            }
        }
    }

    @inline(__always)
    func formatObjectTag(_ tag: JSString) -> JSString {
        if let cached = lastObjectTag, cached.tag == tag { return cached.formatted }
        let formatted = JSObjectTags.format(tag)
        lastObjectTag = (tag, formatted)
        return formatted
    }

    func objectTagString(of value: JSValue) throws -> JSString {
        let object: JSObject
        switch value {
        case .undefined: return JSObjectTags.undefined
        case .null: return JSObjectTags.null
        case .object(let existing): object = existing
        default: object = try toObject(value)
        }
        // The built-in tag is fixed before the tag property is read, which may revoke a proxy.
        let isArray = object.isProxy ? try isArray(.object(object)) : object.kind == .array
        let found = lookupSymbolSlot(object, symbols.toStringTag)
        let tagValue: JSValue
        switch found.kind {
        case .absent: return isArray ? JSObjectTags.array : JSObjectTags.builtIn(object)
        case .data:
            let storage = found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                $0.cachedStorage(at: found.slot)
            }
            if case .string(let tag) = storage.pointee { return formatObjectTag(tag) }
            return isArray ? JSObjectTags.array : JSObjectTags.builtIn(object)
        case .getter:
            let storage = found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                $0.cachedStorage(at: found.slot)
            }
            if let fn = storage.unretainedObject,
                let code = fn._withUnsafeGuaranteedRef({ $0.enteredCode }),
                let constant = code._withUnsafeGuaranteedRef({ Self.constantReturnValue(of: $0) })
            {
                try charge(code._withUnsafeGuaranteedRef { $0.entrySteps })
                tagValue = constant
            } else if case .object(let fn) = storage.pointee {
                tagValue = try callAccessor(fn, receiver: .object(object))
            } else {
                tagValue = .undefined
            }
        case .undecided:
            tagValue = try get(
                found.holder.unsafelyUnwrapped.takeUnretainedValue(),
                .symbol(symbols.toStringTag),
                receiver: .object(object)
            )
        }
        if case .string(let tag) = tagValue { return formatObjectTag(tag) }
        if isArray { return JSObjectTags.array }
        return JSObjectTags.builtIn(object)
    }

    func objectTag(of value: JSValue) throws -> String {
        try objectTagString(of: value).text
    }

    // MARK: Function

    private func createDynamicFunction(
        _ arguments: UnsafeBufferPointer<JSValue>,
        newTarget: JSObject?,
        isAsync: Bool,
        isGenerator: Bool = false
    ) throws
        -> JSValue
    {
        let parameters: String
        let body: String
        switch arguments.count {
        case 0:
            parameters = ""
            body = ""
        case 1:
            parameters = ""
            body = try toString(arguments[0])
        case 2:
            parameters = try toString(arguments[0])
            body = try toString(arguments[1])
        default:
            var parts: [String] = []
            parts.reserveCapacity(arguments.count - 1)
            for index in 0..<(arguments.count - 1) { parts.append(try toString(arguments[index])) }
            parameters = parts.joined(separator: ",")
            body = try toString(arguments[arguments.count - 1])
        }
        do {
            let referrer = activeReferrer
            let cacheKey = DynamicCodeCache.FunctionKey(
                parameters: parameters,
                body: body,
                isAsync: isAsync,
                isGenerator: isGenerator,
                referrer: DynamicCodeCache.ReferrerKey(referrer)
            )
            let node: JSFunctionNode
            if let cached = dynamicCodeCache.function(for: cacheKey) {
                node = cached
            } else {
                var hasTaggedTemplate = false
                let parsed = try JSParser.parseDynamicFunction(
                    parameters: parameters,
                    body: body,
                    isAsync: isAsync,
                    isGenerator: isGenerator,
                    referrer: referrer,
                    limits: limits,
                    reusing: &spareParserScopes,
                    hasTaggedTemplate: &hasTaggedTemplate
                )
                if !hasTaggedTemplate {
                    dynamicCodeCache.storeFunction(
                        parsed,
                        for: cacheKey,
                        byteCount: parameters.utf8.count + body.utf8.count
                    )
                }
                node = parsed
            }
            let function = makeFunction(node, scope: globalScope)
            function.prototype = try prototype(
                forNew: newTarget,
                default: functionPrototype(for: node)
            )
            return .object(function)
        } catch let failure as JSSyntaxFailure {
            throw JSThrow(value: .object(makeError("SyntaxError", failure.message)))
        }
    }

    private func installFunction() {
        let function = constructor("Function", 1, prototype: functionPrototype) { js, _, args, target in
            try js.createDynamicFunction(args, newTarget: target, isAsync: false)
        }
        // These constructors inherit from Function and are reached through
        // their prototypes, without adding names to the global object.
        func installDerived(_ name: String, _ prototype: JSObject, isAsync: Bool, isGenerator: Bool) {
            let derived = makeConstructor(name, 1, prototype: prototype) { js, _, args, target in
                try js.createDynamicFunction(
                    args,
                    newTarget: target,
                    isAsync: isAsync,
                    isGenerator: isGenerator
                )
            }
            derived.prototype = function
            prototype.defineOwn(
                "constructor",
                JSProperty(slot: .data(.object(derived)), writable: false, enumerable: false)
            )
        }
        installDerived("AsyncFunction", asyncFunctionPrototype, isAsync: true, isGenerator: false)
        defineTag(asyncFunctionPrototype, "AsyncFunction")
        installDerived("GeneratorFunction", generatorFunctionPrototype, isAsync: false, isGenerator: true)
        installDerived(
            "AsyncGeneratorFunction",
            asyncGeneratorFunctionPrototype,
            isAsync: true,
            isGenerator: true
        )

        method(functionPrototype, "call", 1) { interpreter, this, arguments, _ in
            try interpreter.call(
                try interpreter.requireCallable(this, "Function.prototype.call"),
                this: arguments.at(0),
                Array(arguments.dropFirst())
            )
        }.forwarding = .call
        method(functionPrototype, "apply", 2) { interpreter, this, arguments, _ in
            let function = try interpreter.requireCallable(this, "Function.prototype.apply")
            if JSInterpreter.isNullish(arguments.at(1)) {
                return try interpreter.call(function, this: arguments.at(0), [])
            }
            return try interpreter.call(
                function,
                this: arguments.at(0),
                try interpreter.list(fromArrayLike: arguments.at(1))
            )
        }.forwarding = .apply
        method(functionPrototype, "bind", 1) { interpreter, this, arguments, _ in
            guard case .object(let target) = this, target.isCallable else {
                throw JSError.type("Function.prototype.bind requires a function")
            }
            let boundArguments = Array(arguments.dropFirst())
            let bound = interpreter.makeFunction(
                .bound(target, this: arguments.at(0)),
                boundArguments: boundArguments,
                prototype: try interpreter.getPrototypeOf(target)
            )
            var length = 0.0
            if try interpreter.getOwnProperty(target, "length") != nil,
                case .number(let targetLength) = try interpreter.get(target, "length")
            {
                length = max(JSNumber.toIntegerOrInfinity(targetLength) - Double(boundArguments.count), 0)
            }
            var name = ""
            if case .string(let targetName) = try interpreter.get(target, "name") { name = targetName.text }
            bound.defineOwn(
                "length",
                JSProperty(slot: .data(.number(length)), writable: false, enumerable: false)
            )
            bound.defineOwn(
                "name",
                JSProperty(slot: .data(.string("bound \(name)")), writable: false, enumerable: false)
            )
            return .object(bound)
        }
        method(functionPrototype, "toString", 0) { _, this, _, _ in
            guard case .object(let object) = this, object.isCallable else {
                throw JSError.type("Function.prototype.toString requires a function")
            }
            if let source = object.asFunction?.node?.sourceText { return .string(source) }
            // Bound functions and proxies do not expose their targets or consult a name getter.
            let name = object.asFunction?.native?.callee.initialName ?? ""
            return .string("function \(Self.isNativeFunctionName(name) ? name : "")() { [native code] }")
        }
    }

    /// Whether the text of a NativeFunction can contain the name. The text of other names, such as
    /// that of the accessor `RegExp["$&"]`, leaves the name out.
    private static func isNativeFunctionName(_ name: String) -> Bool {
        let isAccessor = name.hasPrefix("get ") || name.hasPrefix("set ")
        let property = name.dropFirst(isAccessor ? 4 : 0)
        if property.hasPrefix("[") { return property.hasSuffix("]") }
        guard let first = property.unicodeScalars.first else { return true }
        // A PropertyName can also be a number, as in the functions that a WebAssembly module exports.
        if property == "0" || (first != "0" && property.utf8.allSatisfy { (48...57).contains($0) }) {
            return true
        }
        return JSLexer.isIdentifierStart(first)
            && property.unicodeScalars.allSatisfy(JSLexer.isIdentifierPart)
    }

    // MARK: Errors

    private func installErrors() {
        let base = installError("Error", prototype: errorPrototype, parent: nil)
        method(base, "isError", 1) { _, _, arguments, _ in
            guard case .object(let object) = arguments.at(0) else { return .boolean(false) }
            return .boolean(object.kind == .error)
        }
        installCaptureStackTrace(on: base)
        method(errorPrototype, "toString", 0) { interpreter, this, _, _ in
            let object = try interpreter.requireObject(this, "Error.prototype.toString")
            return .string(try interpreter.errorText(object))
        }
        for name in ["TypeError", "ReferenceError", "SyntaxError", "RangeError", "EvalError", "URIError"] {
            let prototype = makeObject(prototype: errorPrototype)
            nativeErrorPrototypes[name] = prototype
            installError(name, prototype: prototype, parent: base)
        }
        let aggregatePrototype = makeObject(prototype: errorPrototype)
        nativeErrorPrototypes["AggregateError"] = aggregatePrototype
        let aggregate = constructor("AggregateError", 2, prototype: aggregatePrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            let error = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: aggregatePrototype),
                kind: .error
            )
            error.nativeError = .aggregate
            if case .undefined = arguments.at(1) {
            } else {
                error.defineOwn("message", .hidden(.string(try interpreter.toJSString(arguments.at(1)))))
            }
            if case .object(let options) = arguments.at(2), try interpreter.hasProperty(options, "cause") {
                error.defineOwn("cause", .hidden(try interpreter.get(options, "cause")))
            }
            let errors = try interpreter.iterate(arguments.at(0))
            error.defineOwn("errors", .hidden(.object(interpreter.makeArray(errors))))
            interpreter.captureStack(on: error, name: "AggregateError")
            return .object(error)
        }
        aggregate.prototype = base
        aggregatePrototype.defineOwn("name", .hidden(.string("AggregateError")))
        aggregatePrototype.defineOwn("message", .hidden(.string("")))
        let suppressedPrototype = makeObject(prototype: errorPrototype)
        nativeErrorPrototypes["SuppressedError"] = suppressedPrototype
        let suppressed = constructor("SuppressedError", 3, prototype: suppressedPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            let prototype = try interpreter.prototype(forNew: newTarget, default: suppressedPrototype)
            let message: String?
            if case .undefined = arguments.at(2) {
                message = nil
            } else {
                message = try interpreter.toString(arguments.at(2))
            }
            return .object(
                interpreter.makeSuppressedError(
                    arguments.at(0),
                    arguments.at(1),
                    prototype: prototype,
                    message: message
                )
            )
        }
        suppressed.prototype = base
        suppressedPrototype.defineOwn("name", .hidden(.string("SuppressedError")))
        suppressedPrototype.defineOwn("message", .hidden(.string("")))
    }

    /// The result of `Error.prototype.toString`.
    func errorText(_ object: JSObject) throws -> String {
        let nameValue = try get(object, "name")
        let messageValue = try get(object, "message")
        var name = "Error"
        if case .undefined = nameValue {} else { name = try toString(nameValue) }
        var message = ""
        if case .undefined = messageValue {} else { message = try toString(messageValue) }
        if name.isEmpty { return message }
        return message.isEmpty ? name : "\(name): \(message)"
    }

    @discardableResult
    func installError(
        _ name: String,
        prototype: JSObject,
        parent: JSObject?,
        on namespace: JSObject? = nil
    ) -> JSObject {
        let nativeError = JSObject.NativeError(rawValue: name)
        let function = constructor(name, 1, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            let error = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: prototype),
                kind: .error
            )
            error.nativeError = nativeError
            if case .undefined = arguments.at(0) {
            } else {
                error.defineOwn("message", .hidden(.string(try interpreter.toString(arguments.at(0)))))
            }
            if case .object(let options) = arguments.at(1), try interpreter.hasProperty(options, "cause") {
                error.defineOwn("cause", .hidden(try interpreter.get(options, "cause")))
            }
            interpreter.captureStack(on: error, name: name)
            return .object(error)
        }
        if let parent { function.prototype = parent }
        prototype.defineOwn("name", .hidden(.string(name)))
        prototype.defineOwn("message", .hidden(.string("")))
        return function
    }

    func makeAggregateError(_ errors: [JSValue], message: String = "All promises were rejected") -> JSObject {
        let error = makeError("AggregateError", message)
        error.defineOwn("errors", .hidden(.object(makeArray(errors))))
        return error
    }

    // MARK: Number, Boolean and Math

    private func thisNumber(_ value: JSValue, _ operation: String) throws -> Double {
        if case .number(let number) = value { return number }
        if case .object(let object) = value, object.kind == .number,
            case .number(let number) = object.primitive
        {
            return number
        }
        throw JSError.type("\(operation) requires a number")
    }

    func stringRadix(_ value: JSValue) throws -> Int {
        if case .undefined = value { return 10 }
        let radix = try toIntegerOrInfinity(value)
        guard radix >= 2, radix <= 36 else {
            throw JSError.range("toString() radix must be between 2 and 36")
        }
        return Int(radix)
    }

    private func installNumberAndBoolean() {
        let numberPrototype = numberPrototype
        let number = constructor("Number", 1, prototype: numberPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            let primitive = try interpreter.toPrimitive(arguments.first ?? .number(0), hint: .number)
            let value: Double
            if case .bigInt(let integer) = primitive {
                value = integer.number
            } else {
                value = try interpreter.toNumber(primitive)
            }
            guard let newTarget else { return .number(value) }
            let prototype = try interpreter.prototype(forNew: newTarget, default: numberPrototype)
            return .object(interpreter.makeWrapper(.number(value), prototype: prototype, kind: .number))
        }
        number.asFunction?.native?.direct = { arguments, count, result, _ in
            guard count > 0 else { return false }
            switch arguments.assumingMemoryBound(to: JSValue.self).pointee {
            case .number(let number): return JSDirect.store(.number(number), in: result)
            case .bigInt(let integer): return JSDirect.store(.number(integer.number), in: result)
            case .string(let text): return JSDirect.store(.number(text.withUTF8(JSNumber.parse)), in: result)
            default: return false
            }
        }
        let constants: [(String, Double)] = [
            ("NaN", .nan), ("POSITIVE_INFINITY", .infinity), ("NEGATIVE_INFINITY", -.infinity),
            ("MAX_VALUE", .greatestFiniteMagnitude), ("MIN_VALUE", .leastNonzeroMagnitude),
            ("EPSILON", .ulpOfOne), ("MAX_SAFE_INTEGER", 9_007_199_254_740_991),
            ("MIN_SAFE_INTEGER", -9_007_199_254_740_991),
        ]
        for (name, value) in constants { number.defineOwn(name, .constant(.number(value))) }
        func isInteger(_ value: JSValue) -> Double? {
            guard case .number(let number) = value, number.isFinite, number.rounded(.towardZero) == number
            else {
                return nil
            }
            return number
        }
        method(number, "isNaN", 1) { _, _, arguments, _ in
            if case .number(let value) = arguments.at(0) { return .boolean(value.isNaN) }
            return .boolean(false)
        }
        method(number, "isFinite", 1) { _, _, arguments, _ in
            if case .number(let value) = arguments.at(0) { return .boolean(value.isFinite) }
            return .boolean(false)
        }
        method(number, "isInteger", 1) { _, _, arguments, _ in .boolean(isInteger(arguments.at(0)) != nil) }
        method(number, "isSafeInteger", 1) { _, _, arguments, _ in
            .boolean(isInteger(arguments.at(0)).map { abs($0) <= 9_007_199_254_740_991 } ?? false)
        }
        for name in ["parseFloat", "parseInt"] {
            if let shared = globalObject.ownProperty(name) { number.defineOwn(name, shared) }
        }

        method(numberPrototype, "valueOf", 0) { interpreter, this, _, _ in
            .number(try interpreter.thisNumber(this, "Number.prototype.valueOf"))
        }
        method(numberPrototype, "toString", 1, direct: JSDirect.numberToString) {
            interpreter,
            this,
            arguments,
            _ in
            let value = try interpreter.thisNumber(this, "Number.prototype.toString")
            let radix = try interpreter.stringRadix(arguments.at(0))
            return .string(JSNumber.text(from: value, radix: radix))
        }
        method(numberPrototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let value = try interpreter.thisNumber(this, "Number.prototype.toLocaleString")
            return try interpreter.localizedNumber(.number(value), arguments)
        }
        method(numberPrototype, "toFixed", 1, direct: JSDirect.toFixed) { interpreter, this, arguments, _ in
            let value = try interpreter.thisNumber(this, "Number.prototype.toFixed")
            let digits = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard digits >= 0, digits <= 100 else {
                throw JSError.range("toFixed() digits must be between 0 and 100")
            }
            guard value.isFinite, abs(value) < 1e21 else { return .string(JSNumber.text(from: value)) }
            return .string(JSNumber.fixed(value, fraction: Int(digits)))
        }
        method(numberPrototype, "toExponential", 1) { interpreter, this, arguments, _ in
            let value = try interpreter.thisNumber(this, "Number.prototype.toExponential")
            let digits = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard value.isFinite else { return .string(JSNumber.text(from: value)) }
            guard digits >= 0, digits <= 100 else {
                throw JSError.range("toExponential() digits must be between 0 and 100")
            }
            if case .undefined = arguments.at(0) {
                return .string(JSNumber.exponential(value, fraction: nil))
            }
            return .string(JSNumber.exponential(value, fraction: Int(digits)))
        }
        method(numberPrototype, "toPrecision", 1, direct: JSDirect.toPrecision) {
            interpreter,
            this,
            arguments,
            _ in
            let value = try interpreter.thisNumber(this, "Number.prototype.toPrecision")
            if case .undefined = arguments.at(0) { return .string(JSNumber.text(from: value)) }
            let precision = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard value.isFinite else { return .string(JSNumber.text(from: value)) }
            guard precision >= 1, precision <= 100 else {
                throw JSError.range("toPrecision() precision must be between 1 and 100")
            }
            return .string(JSNumber.precision(value, digits: Int(precision)))
        }

        let booleanPrototype = booleanPrototype
        constructor("Boolean", 1, prototype: booleanPrototype) { interpreter, _, arguments, newTarget in
            let value = JSValue.boolean(JSInterpreter.toBoolean(arguments.at(0)))
            guard let newTarget else { return value }
            let prototype = try interpreter.prototype(forNew: newTarget, default: booleanPrototype)
            return .object(interpreter.makeWrapper(value, prototype: prototype, kind: .boolean))
        }
        func thisBoolean(_ value: JSValue) throws -> Bool {
            if case .boolean(let boolean) = value { return boolean }
            if case .object(let object) = value, object.kind == .boolean,
                case .boolean(let boolean) = object.primitive
            {
                return boolean
            }
            throw JSError.type("Boolean.prototype method requires a boolean")
        }
        method(booleanPrototype, "valueOf", 0) { _, this, _, _ in .boolean(try thisBoolean(this)) }
        method(booleanPrototype, "toString", 0) { _, this, _, _ in
            .string(try thisBoolean(this) ? "true" : "false")
        }
    }

    private func installMath() {
        let math = makeObject()
        globalObject.defineOwn("Math", .hidden(.object(math)))
        defineTag(math, "Math")
        let constants: [(String, Double)] = [
            ("E", M_E), ("LN10", M_LN10), ("LN2", M_LN2), ("LOG10E", M_LOG10E), ("LOG2E", M_LOG2E),
            ("PI", Double.pi), ("SQRT1_2", 0.5.squareRoot()), ("SQRT2", 2.0.squareRoot()),
        ]
        for (name, value) in constants { math.defineOwn(name, .constant(.number(value))) }

        let unary: [(String, (Double) -> Double)] = [
            ("abs", { abs($0) }), ("floor", { $0.rounded(.down) }), ("ceil", { $0.rounded(.up) }),
            ("trunc", { $0.rounded(.towardZero) }), ("sqrt", { $0.squareRoot() }), ("cbrt", cbrt),
            ("sin", sin), ("cos", cos), ("tan", tan), ("asin", asin), ("acos", acos), ("atan", atan),
            ("exp", exp), ("log", log), ("log2", log2), ("log10", log10), ("expm1", expm1), ("log1p", log1p),
            ("sinh", sinh), ("cosh", cosh), ("tanh", tanh), ("asinh", asinh), ("acosh", acosh),
            ("atanh", atanh), ("fround", { Double(Float($0)) }),
            ("f16round", JSBinary16.round),
            ("clz32", { Double(JSNumber.toUint32($0).leadingZeroBitCount) }),
            ("sign", { $0.isNaN || $0 == 0 ? $0 : ($0 < 0 ? -1 : 1) }),
            ("round", JSNumber.roundHalfUp),
        ]
        // The functions that scripts call most have a body for a number in a register.
        let direct: [String: JSDirectBody] = [
            "abs": { arguments, count, result, _ in JSDirect.unary(arguments, count, result) { abs($0) } },
            "floor": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result) { $0.rounded(.down) }
            },
            "ceil": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result) { $0.rounded(.up) }
            },
            "trunc": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result) { $0.rounded(.towardZero) }
            },
            "sqrt": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result) { $0.squareRoot() }
            },
            "round": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result, JSNumber.roundHalfUp)
            },
            "sin": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, sin) },
            "cos": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, cos) },
            "log": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, log) },
            "exp": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, exp) },
            "cbrt": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, cbrt) },
            "tan": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, tan) },
            "asin": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, asin) },
            "acos": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, acos) },
            "atan": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, atan) },
            "log2": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, log2) },
            "log10": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, log10) },
            "expm1": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, expm1) },
            "log1p": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, log1p) },
            "sinh": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, sinh) },
            "cosh": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, cosh) },
            "tanh": { arguments, count, result, _ in JSDirect.unary(arguments, count, result, tanh) },
            "fround": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result) { Double(Float($0)) }
            },
            "clz32": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result) {
                    Double(JSNumber.toUint32($0).leadingZeroBitCount)
                }
            },
            "sign": { arguments, count, result, _ in
                JSDirect.unary(arguments, count, result) {
                    $0 > 0 ? 1 : $0 < 0 ? -1 : $0
                }
            },
        ]
        for (name, operation) in unary {
            method(math, name, 1, direct: direct[name]) { interpreter, _, arguments, _ in
                .number(operation(try interpreter.toNumber(arguments.at(0))))
            }
        }
        let power: JSDirectBody = { arguments, count, result, _ in
            JSDirect.binary(arguments, count, result, JSNumber.power)
        }
        method(math, "pow", 2, direct: power) { interpreter, _, arguments, _ in
            let base = try interpreter.toNumber(arguments.at(0))
            return .number(JSNumber.power(base, try interpreter.toNumber(arguments.at(1))))
        }
        let angle: JSDirectBody = { arguments, count, result, _ in
            JSDirect.binary(arguments, count, result, atan2)
        }
        method(math, "atan2", 2, direct: angle) { interpreter, _, arguments, _ in
            let y = try interpreter.toNumber(arguments.at(0))
            return .number(atan2(y, try interpreter.toNumber(arguments.at(1))))
        }
        let multiply: JSDirectBody = { arguments, count, result, _ in
            JSDirect.binary(arguments, count, result) {
                Double(Int32(bitPattern: JSNumber.toUint32($0) &* JSNumber.toUint32($1)))
            }
        }
        method(math, "imul", 2, direct: multiply) { interpreter, _, arguments, _ in
            let left = try interpreter.toUint32(arguments.at(0))
            let right = try interpreter.toUint32(arguments.at(1))
            return .number(Double(Int32(bitPattern: left &* right)))
        }
        method(math, "random", 0) { _, _, _, _ in .number(Double.random(in: 0..<1)) }
        let hypotenuse: JSDirectBody = { arguments, count, result, _ in
            guard count == 2 else { return false }
            return JSDirect.binary(arguments, count, result, hypot)
        }
        method(math, "hypot", 2, direct: hypotenuse) { interpreter, _, arguments, _ in
            // Every argument is converted, also after an infinite one, which decides over NaN.
            .number(try arguments.map { try interpreter.toNumber($0) }.reduce(0, hypot))
        }
        func extreme(
            _ name: String,
            identity: Double,
            direct: JSDirectBody,
            prefersFirst: @escaping (Double, Double) -> Bool
        ) {
            method(math, name, 2, direct: direct) { interpreter, _, arguments, _ in
                // Every argument is converted, also after one that is not a number.
                var result = identity
                for argument in arguments {
                    let number =
                        if case .number(let number) = argument {
                            number
                        } else {
                            try interpreter.toNumber(argument)
                        }
                    if number.isNaN {
                        result = .nan
                    } else if prefersFirst(number, result) {
                        result = number
                    }
                }
                return .number(result)
            }
        }
        let larger: JSDirectBody = { arguments, count, result, _ in
            JSDirect.extreme(arguments, count, result) {
                $0 > $1 || ($0 == 0 && $1 == 0 && $0.sign == .plus)
            }
        }
        let smaller: JSDirectBody = { arguments, count, result, _ in
            JSDirect.extreme(arguments, count, result) {
                $0 < $1 || ($0 == 0 && $1 == 0 && $0.sign == .minus)
            }
        }
        extreme("max", identity: -.infinity, direct: larger) {
            $0 > $1 || ($0 == 0 && $1 == 0 && $0.sign == .plus)
        }
        extreme("min", identity: .infinity, direct: smaller) {
            $0 < $1 || ($0 == 0 && $1 == 0 && $0.sign == .minus)
        }
        method(math, "sumPrecise", 1) { interpreter, _, arguments, _ in
            let record = try interpreter.getIterator(arguments.at(0))
            enum State {
                case minusZero
                case finite
                case plusInfinity
                case minusInfinity
                case notANumber
            }
            var state = State.minusZero
            var accumulator = JSNumber.ExactSum()
            while let value = try interpreter.iteratorStep(record) {
                try interpreter.closingOnThrow(record) {
                    guard case .number(let number) = value else {
                        throw JSError.type("Math.sumPrecise requires numbers")
                    }
                    switch state {
                    case .notANumber:
                        break
                    case .plusInfinity:
                        if number.isNaN || number == -.infinity { state = .notANumber }
                    case .minusInfinity:
                        if number.isNaN || number == .infinity { state = .notANumber }
                    case .minusZero, .finite:
                        if number.isNaN {
                            state = .notANumber
                        } else if number == .infinity {
                            state = .plusInfinity
                        } else if number == -.infinity {
                            state = .minusInfinity
                        } else if !(number == 0 && number.sign == .minus) {
                            state = .finite
                            if number != 0 { accumulator.add(number) }
                        }
                    }
                }
            }
            switch state {
            case .notANumber: return .number(.nan)
            case .plusInfinity: return .number(.infinity)
            case .minusInfinity: return .number(-.infinity)
            case .minusZero: return .number(-0.0)
            case .finite: return .number(accumulator.rounded())
            }
        }
    }
}
