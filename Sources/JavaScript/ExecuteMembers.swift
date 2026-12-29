/// The instructions for properties and literals, as far as `JSInterpreter.execute` leaves them to other
/// functions. The registers of a frame belong to its function alone, so an object in one stays alive
/// while a getter or setter runs.
extension JSInterpreter {
    // MARK: Named properties

    @inline(__always)
    private func name(_ index: Int, _ frame: JSFramePointer, _ pc: UnsafePointer<Int32>)
        -> UnsafeMutablePointer<JSPropertyName>
    {
        bytecode(of: frame).names[pc[index]]
    }

    @inline(never)
    func getNamed(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let cache = bytecode(of: frame).readCaches.element(at: pc[4])
        let value = try readNamed(register(2, frame, pc), name(3, frame, pc), cache)
        register(1, frame, pc).store(value)
    }

    @inline(never)
    func getLength(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        if case .string(let text) = register(2, frame, pc).pointee {
            return register(1, frame, pc).store(.number(Double(text.length)))
        }
        try getNamed(frame, pc)
    }

    @inline(__always)
    func readNamed(
        _ base: UnsafeMutablePointer<JSValue>,
        _ name: UnsafeMutablePointer<JSPropertyName>,
        _ cache: UnsafeMutablePointer<JSReadCache>
    ) throws -> JSValue {
        if let object = base.unretainedObject {
            return try object._withUnsafeGuaranteedRef { object in
                if object.shapeID == cache.pointee.ownShape {
                    return object.cachedValue(at: cache.pointee.ownSlot, of: name.pointee.text)
                }
                return try readNamed(object, name.pointee.text, name.pointee.packed, cache)
            }
        }
        if case .string = base.pointee, stringPrototype.shapeID == cache.pointee.ownShape {
            // A value needs no receiver, so the string is not retained.
            return stringPrototype.cachedValue(at: cache.pointee.ownSlot, of: name.pointee.text)
        }
        let base = base.pointee
        if let prototype = primitivePrototype(of: base) {
            return try readNamed(of: base, from: prototype, name.pointee.text, name.pointee.packed, cache)
        }
        let key = try propertyKey(.string(name.pointee.text), of: base)
        return try getValue(base, key, packed: name.pointee.packed)
    }

    @inline(never)
    func setNamed(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let base = register(1, frame, pc)
        let name = name(2, frame, pc)
        let value = register(3, frame, pc)
        guard let object = base.unretainedObject else {
            let key = try propertyKey(.string(name.pointee.text), of: base.pointee)
            return try put(base.pointee, key, value.pointee)
        }
        let cache = bytecode(of: frame).writeCaches.element(at: pc[4])
        try object._withUnsafeGuaranteedRef { object in
            if object.shapeID == cache.pointee.ownShape {
                object.replaceCachedData(at: cache.pointee.ownSlot, of: name.pointee.text, value.pointee)
            } else if !object.addProperty(value.pointee, by: cache, realm.shapes.generation.pointee) {
                try writeNamed(object, name.pointee.text, name.pointee.packed, value.pointee, cache)
            }
        }
    }

    // MARK: Elements

    @inline(never)
    func getElement(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let base = register(2, frame, pc)
        let key = register(3, frame, pc)
        if let object = base.unretainedObject {
            if case .symbol(let symbol) = key.pointee {
                let found = object._withUnsafeGuaranteedRef { lookupSymbolSlot($0, symbol) }
                switch found.kind {
                case .absent:
                    register(1, frame, pc).store(.undefined)
                    return
                case .data:
                    let source = found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                        $0.cachedStorage(at: found.slot)
                    }
                    register(1, frame, pc).store(source.pointee)
                    return
                case .getter, .undecided: break
                }
            } else if key.words.pointee.tag == JSValueWords.stringTag,
                key.words.pointee.inlinePackedASCII == nil,
                case .string(let name) = key.pointee,
                let source = object._withUnsafeGuaranteedRef({ object -> UnsafeMutablePointer<JSValue>? in
                    guard object.hostProperties?.value == nil, let slot = object.ownDataSlot(name: name)
                    else { return nil }
                    return object.cachedStorage(at: slot)
                })
            {
                register(1, frame, pc).store(source.pointee)
                return
            }
        }
        if let value = try typedElement(base, key) {
            return register(1, frame, pc).store(value)
        }
        let value = try readElement(base.pointee, key.pointee)
        register(1, frame, pc).store(value)
    }

    @inline(never)
    func setElement(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let base = register(1, frame, pc)
        let key = register(2, frame, pc)
        let value = register(3, frame, pc)
        if let object = base.unretainedObject {
            if let packed = key.words.pointee.inlinePackedASCII {
                if object._withUnsafeGuaranteedRef({
                    assignPackedElement($0, packed, UnsafePointer(value))
                }) {
                    return
                }
            } else if key.words.pointee.tag == JSValueWords.stringTag,
                case .string(let name) = key.pointee,
                object._withUnsafeGuaranteedRef({
                    $0.replaceOwnWritableData(name: name, from: UnsafePointer(value))
                })
            {
                return
            }
        }
        if try storeTypedElement(base, key, value) {
            return
        }
        try writeElement(base.pointee, key.pointee, value.pointee)
    }

    /// The element of a typed array, or nil if there is none or the object is another one. The registers keep
    /// their values, so nothing has to count a reference.
    @inline(__always)
    private func typedElement(
        _ object: UnsafeMutablePointer<JSValue>,
        _ key: UnsafeMutablePointer<JSValue>
    ) throws -> JSValue? {
        guard object.isObject, key.isNumber else { return nil }
        return try object.knownObject._withUnsafeGuaranteedRef { object in
            guard case .typedArray(let view) = object.builtinSlots, !object.isProxy,
                let offset = view.offset(of: key.number)
            else { return nil }
            if !view.elementKind.isBigInt, let base = view.buffer.ownedBase {
                return .number(view.elementKind.number(at: base + offset))
            }
            return try view.elementKind.read(from: view.buffer, at: offset)
        }
    }

    /// Replaces an element of a typed array by a number. Returns false if that takes the general function.
    @inline(__always)
    private func storeTypedElement(
        _ object: UnsafeMutablePointer<JSValue>,
        _ key: UnsafeMutablePointer<JSValue>,
        _ value: UnsafeMutablePointer<JSValue>
    ) throws -> Bool {
        guard object.isObject, key.isNumber, value.isNumber else { return false }
        return try object.knownObject._withUnsafeGuaranteedRef { object in
            guard case .typedArray(let view) = object.builtinSlots, !object.isProxy,
                !view.elementKind.isBigInt, let offset = view.offset(of: key.number)
            else { return false }
            if let base = view.buffer.ownedBase {
                view.elementKind.store(value.number, at: base + offset)
                return true
            }
            try view.elementKind.write(.number(value.number), to: view.buffer, at: offset)
            return true
        }
    }

    @inline(never)
    func convertPropertyKey(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let key = register(3, frame, pc).pointee
        switch key {
        // Using these as a key runs no code.
        case .number, .string, .symbol: register(1, frame, pc).store(key)
        default:
            let key = try propertyKey(key, of: register(2, frame, pc).pointee)
            register(1, frame, pc).store(key.value)
        }
    }

    @inline(never)
    func deleteMember(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let base = register(2, frame, pc)
        let key = register(3, frame, pc)
        if let object = base.unretainedObject, let packed = key.words.pointee.inlinePackedASCII,
            let deleted = object._withUnsafeGuaranteedRef({ $0.deleteOwnPacked(packed) })
        {
            if !deleted, strict {
                throw JSError.type("cannot delete property '\(JSString.unpackPackedASCII(packed))'")
            }
            register(1, frame, pc).store(.boolean(deleted))
            return
        }
        let deleted = try deleteMember(base.pointee, key.pointee)
        register(1, frame, pc).store(.boolean(deleted))
    }

    // MARK: Private names

    /// The private name of an operand.
    private func privateName(_ variable: UnsafeMutablePointer<JSEnvironmentSite>, _ frame: JSFramePointer)
        throws -> JSPrivateName
    {
        if let binding = variable.cache.binding(from: frame.pointee.scope, self),
            case .symbol(let symbol) = binding.pointee.value
        {
            return JSPrivateName(of: symbol)
        }
        return try privateName(variable.pointee.identifier, in: frame.pointee.environment)
    }

    /// Resolves a private name site from `scope` (either the active frame or an inlined closure's
    /// captured environment) using `variable`'s cache, falling back to lexical lookup on miss.
    func resolvePrivateName(
        _ variable: UnsafeMutablePointer<JSEnvironmentSite>,
        from scope: JSScope
    ) throws -> JSPrivateName {
        if let binding = variable.cache.binding(from: scope.reference, self),
            case .symbol(let symbol) = binding.pointee.value
        {
            return JSPrivateName(of: symbol)
        }
        return try privateName(variable.pointee.identifier, in: scope)
    }

    /// Finds data that belongs to a private name, for the next use of the name in this function too.
    func privateData(
        _ name: JSPrivateName,
        of object: JSObject,
        _ variable: UnsafeMutablePointer<JSEnvironmentSite>
    ) -> JSShapeProperty? {
        guard let element = object.privateElement(name), element.attributes.isData else { return nil }
        if let shape = object.observedShapeID(absence: false) {
            variable.cache.remember(
                JSRememberedSlot(shape: shape, slot: element.slot),
                of: name,
                isField: element.attributes.contains(.writable)
            )
        }
        return element
    }

    @inline(never)
    func getPrivate(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = bytecode(of: frame).variables.element(at: pc[3])
        let name = try privateName(variable, frame)
        let base = register(2, frame, pc).pointee
        let value: JSValue
        if case .object(let object) = base, let element = privateData(name, of: object, variable) {
            value = object.cachedValue(at: element.slot)
        } else {
            value = try privateGet(base, name)
        }
        register(1, frame, pc).store(value)
    }

    @inline(never)
    func setPrivate(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = bytecode(of: frame).variables.element(at: pc[2])
        let name = try privateName(variable, frame)
        let base = register(1, frame, pc).pointee
        let value = register(3, frame, pc).pointee
        if case .object(let object) = base, let element = privateData(name, of: object, variable),
            element.attributes.contains(.writable)
        {
            object.replacePrivateField(at: element.slot, value)
        } else {
            try privateSet(base, name, value)
        }
    }

    @inline(never)
    func hasPrivate(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = bytecode(of: frame).variables.element(at: pc[3])
        let name = try privateName(variable, frame)
        let value = register(2, frame, pc).pointee
        if case .object(let object) = value { _ = privateData(name, of: object, variable) }
        register(1, frame, pc).store(try hasPrivate(name, in: value))
    }

    // MARK: Classes

    // The code of a class is strict, whatever the function around it is.

    @inline(never)
    func beginClass(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        guard case .class(let node) = bytecode(of: frame).expressions[pc[3]].pointee else { return }
        let window = register(1, frame, pc)
        let (constructor, prototype) = try beginClass(
            node,
            in: frame.pointee.environment,
            heritage: node.heritage == nil ? nil : window.pointee
        )
        window.store(.object(constructor))
        (window + 1).store(.object(prototype))
    }

    @inline(never)
    func classKey(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let key = try withStrictCode {
            try classKey(register(2, frame, pc).pointee, isStatic: pc[3] != 0)
        }
        register(1, frame, pc).store(key.value)
    }

    @inline(never)
    func finishClass(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let window = register(2, frame, pc)
        guard case .class(let node) = bytecode(of: frame).expressions[pc[4]].pointee,
            case .object(let constructor) = window.pointee, case .object(let prototype) = window[1]
        else { return }
        let keys: [JSPropertyKey] =
            pc[3] <= 2 ? [] : try (2..<Int(pc[3])).map { try toPropertyKey(window[$0]) }
        try withStrictCode {
            try finishClass(
                node,
                in: frame.pointee.environment,
                constructor: constructor,
                prototype: prototype,
                keys: keys
            )
        }
        register(1, frame, pc).store(.object(constructor))
    }

    // MARK: Super properties

    private func object(_ value: JSValue) -> JSObject? {
        if case .object(let object) = value { return object }
        return nil
    }

    @inline(never)
    func getSuperBase(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        var method = object(frame.pointee.registers[JSBytecode.functionRegister])
        if method?.asFunction?.node?.isArrow == true {
            method = functionScope(of: frame.pointee.environment)?.function
        }
        register(1, frame, pc).store(try superBase(of: method).map(JSValue.object) ?? .null)
    }

    @inline(never)
    func getSuperNamed(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        guard case .object(let base) = register(2, frame, pc).pointee else {
            throw JSError.type("cannot read a 'super' property of null")
        }
        let name = name(3, frame, pc)
        let value = try readNamed(
            of: register(4, frame, pc).pointee,
            from: base,
            name.pointee.text,
            name.pointee.packed,
            bytecode(of: frame).readCaches.element(at: pc[5])
        )
        register(1, frame, pc).store(value)
    }

    /// Reads or assigns a `super` property whose key is in a register.
    @inline(never)
    func accessSuper(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let isRead = begin(frame, pc) == .getSuper
        // An assignment has the value where a read has nothing: behind the others.
        let first = isRead ? 2 : 1
        let reference = JSSuperReference(
            base: object(register(first, frame, pc).pointee),
            receiver: register(first + 2, frame, pc).pointee,
            key: register(first + 1, frame, pc).pointee
        )
        let key = reference.base == nil ? "" : try toPropertyKey(reference.key)
        if isRead {
            register(1, frame, pc).store(try getSuper(reference, key))
        } else {
            try putSuper(reference, key, register(4, frame, pc).pointee)
        }
    }

    // MARK: Arrays

    /// The values of a window, which holds `undefined` afterwards.
    @inline(__always)
    func takeWindow(_ window: UnsafeMutablePointer<JSValue>, _ count: Int) -> [JSValue] {
        let values: [JSValue]
        // An array expression allocates its exact size, which is much faster for short lists.
        switch count {
        case 0: values = []
        case 1: values = [window.move()]
        case 2: values = [window.move(), (window + 1).move()]
        case 3: values = [window.move(), (window + 1).move(), (window + 2).move()]
        case 4:
            values = [
                window.move(), (window + 1).move(), (window + 2).move(), (window + 3).move(),
            ]
        default:
            values = [JSValue](unsafeUninitializedCapacity: count) { buffer, initialized in
                guard let start = buffer.baseAddress else { return }
                start.moveInitialize(from: window, count: count)
                initialized = count
            }
        }
        window.initialize(repeating: .undefined, count: count)
        return values
    }

    @inline(never)
    func newArray(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let array = makeArray(taking: register(2, frame, pc), count: Int(pc[3]))
        register(1, frame, pc).store(.object(array))
    }

    /// The array of a literal that is being filled.
    @inline(__always)
    private func literal(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSObject {
        guard case .object(let object) = register(1, frame, pc).pointee else {
            preconditionFailure("a literal is an object")
        }
        return object
    }

    @inline(never)
    func appendElements(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        append(takeWindow(register(2, frame, pc), Int(pc[3])), to: literal(frame, pc))
    }

    @inline(never)
    func appendSpread(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        append(try iterate(register(2, frame, pc).pointee), to: literal(frame, pc))
    }

    @inline(never)
    func appendHoles(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        literal(frame, pc).arrayLength += Int(pc[2])
    }

    private func append(_ values: [JSValue], to array: JSObject) {
        if array.elements.isComplete { return array.appendElements(values) }
        for value in values {
            array.defineOwn(String(array.arrayLength), JSProperty(slot: .data(value)))
        }
    }

    // MARK: Objects

    @inline(never)
    func newObject(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let object = makeObject()
        object.reserveSlots(Int(pc[2]))
        register(1, frame, pc).store(.object(object))
    }

    @inline(never)
    func newObjectFromPlan(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let plan = bytecode(of: frame).plans[pc[4]]
        let window = register(2, frame, pc)
        let count = plan.pointee.count
        let slots = JSSlotBuffer.allocate(plan.pointee.slotClass)
        slots.moveInitialize(from: window, count: count)
        window.initialize(repeating: .undefined, count: count)
        let object: JSObject
        // The values can have freed the shape.
        if let shape = plan.pointee.shape.shape(in: realm.shapes) {
            object = makeObject(shape: shape, slots, plan.pointee.slotClass)
        } else {
            object = makeObject()
            plan.pointee.shape.define(slots, on: object)
            JSSlotBuffer.free(slots, plan.pointee.slotClass)
        }
        for index in plan.pointee.methods {
            if case .object(let method) = object.storedValues[index] { method.homeObject = object }
        }
        register(1, frame, pc).store(.object(object))
    }

    @inline(never)
    func defineProperty(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let isComputed = begin(frame, pc) == .defineComputedProperty
        let property = bytecode(of: frame).properties[pc[2]]
        let target = literal(frame, pc)
        let value = register(isComputed ? 4 : 3, frame, pc).pointee
        if !isComputed {
            switch property.pointee.kind {
            case .value:
                if case .fixed(let name) = property.pointee.key {
                    if case .function(let node) = property.pointee.value, node.needsHomeObject {
                        if case .object(let function) = value { function.homeObject = target }
                    }
                    if target.kind == .ordinary, !target.isProxy, target.hostProperties == nil,
                        target.shape.flags.contains(.allPlain)
                    {
                        let packed = name.packedASCII
                        switch target.replaceData(name, packed: packed, value) {
                        case .stored: return
                        case .absent:
                            if target.extensible, target.storesName(packed) {
                                target.appendData(name, value, origin: .fixed)
                                return
                            }
                        case .undecided: break
                        }
                    }
                    return try define(property.pointee, on: target, key: .string(name), value: value)
                }
            case .spread:
                if JSInterpreter.isNullish(value) { return }
                if case .object(let source) = value, target.shareStored(of: source) {
                    return try step(count: target.shape.propertyCount)
                }
                return try copyDataProperties(from: value, to: target)
            default: break
            }
        }
        let key: JSPropertyKey
        switch property.pointee.key {
        case .fixed(let name): key = .string(name)
        case .computed where isComputed: key = try toPropertyKey(register(3, frame, pc).pointee)
        // A spread copies the keys of its value.
        case .computed: key = .string("")
        }
        try define(property.pointee, on: target, key: key, value: value)
    }

    @inline(never)
    func newFunction(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let node = bytecode(of: frame).functions[pc[2]].pointee
        register(1, frame, pc).store(.object(makeFunction(node, scope: frame.pointee.environment)))
    }

    @inline(never)
    func newRegExp(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let pattern = bytecode(of: frame).patterns[pc[2]].pointee
        if !pattern.isCompiled { try compileRegExpLiteral(pattern) }
        register(1, frame, pc).store(.object(makeRegExp(pattern)))
    }

    @inline(never)
    func dynamicImport(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let values = takeWindow(register(2, frame, pc), Int(pc[3]))
        register(1, frame, pc).store(
            try dynamicImport(values[0], options: values.count > 1 ? values[1] : nil)
        )
    }

    // MARK: Templates

    @inline(never)
    func templateObject(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let site = bytecode(of: frame).templates[pc[2]].pointee
        register(1, frame, pc).store(.object(templateObject(for: site)))
    }

    @inline(never)
    func appendSubstitution(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let result = register(1, frame, pc)
        guard case .string(var text) = result.pointee else {
            preconditionFailure("a template starts with a string")
        }
        // With one reference the text can grow in place.
        result.store(.undefined)
        try appendSubstitution(register(2, frame, pc).pointee, suffix: self.text(3, frame, pc), to: &text)
        result.store(.string(text))
    }
}
