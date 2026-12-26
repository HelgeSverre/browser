import Foundation

/// An evaluated `super[key]` reference.
struct JSSuperReference {
    let base: JSObject?
    let receiver: JSValue
    let key: JSValue
}

extension JSInterpreter {
    /// The scope of the innermost non-arrow function around `scope`.
    func functionScope(of scope: JSScope) -> JSScope? {
        var current: JSScope? = scope
        while let candidate = current {
            if candidate.function != nil { return candidate }
            current = candidate.parent
        }
        return nil
    }

    /// The `new.target` of the innermost non-arrow function around `scope`.
    func newTarget(in scope: JSScope) -> JSValue {
        functionScope(of: scope)?.newTarget.map(JSValue.object) ?? .undefined
    }

    /// Evaluates `super[key]` up to the point where the key is converted: `this` is checked first,
    /// then the key expression runs, then the lookup base is captured.
    func superReference(_ key: JSExpression, in scope: JSScope) throws -> JSSuperReference {
        let receiver = try thisValue(in: scope)
        return try superReference(receiver: receiver, key: evaluate(key, in: scope), in: scope)
    }

    func superReference(receiver: JSValue, key: JSValue, in scope: JSScope) throws -> JSSuperReference {
        let base = try superBase(of: functionScope(of: scope)?.function)
        return JSSuperReference(base: base, receiver: receiver, key: key)
    }

    /// Where `super` properties of a method are looked up first.
    func superBase(of method: JSObject?) throws -> JSObject? {
        guard let home = method?.homeObject else {
            throw JSError.syntax("'super' is only valid in a method")
        }
        return prototype(of: home)
    }

    func getSuper(_ reference: JSSuperReference, _ key: JSPropertyKey) throws -> JSValue {
        guard let base = reference.base else { throw JSError.type("cannot read a 'super' property of null") }
        if case .string(let name) = key, let packed = name.packedASCII {
            return try getNamed(base, name, packed: packed, receiver: reference.receiver)
        }
        return try get(base, key, receiver: reference.receiver)
    }

    func putSuper(_ reference: JSSuperReference, _ key: JSPropertyKey, _ value: JSValue) throws {
        guard let base = reference.base else { throw JSError.type("cannot set a 'super' property of null") }
        if !(try set(base, key, value, receiver: reference.receiver)), strict {
            throw JSError.type("cannot assign to read-only property '\(key)'")
        }
    }

    func callSuper(_ arguments: [JSExpression], in scope: JSScope) throws -> JSValue {
        guard let functionScope = functionScope(of: scope), let active = functionScope.function else {
            throw JSError.syntax("'super' is only valid in a derived constructor")
        }
        let parent = prototype(of: active)
        let values = try evaluateList(arguments, in: scope)
        guard let parent, JSInterpreter.isConstructor(parent) else {
            throw JSError.type("the superclass is not a constructor")
        }
        let result = try construct(parent, values, newTarget: functionScope.newTarget)
        guard functionScope.thisValue == nil else {
            throw JSError.reference("'super' has already been called")
        }
        functionScope.thisValue = result
        if case .object(let object) = result { try initializeInstance(object, of: active) }
        return result
    }

    // MARK: Private names and fields

    func privateName(_ name: String, in scope: JSScope) throws -> JSPrivateName {
        try privateName(JSString(name), in: scope)
    }

    func privateName(_ name: JSString, in scope: JSScope) throws -> JSPrivateName {
        var current: JSScope? = scope
        while let candidate = current {
            if let found = candidate.privateNames?[name] { return found }
            current = candidate.parent
        }
        throw JSError.syntax("private name '#\(name.text)' is not defined")
    }

    func hasPrivate(_ name: String, in value: JSValue, scope: JSScope) throws -> JSValue {
        guard case .object(let target) = value else {
            throw JSError.type("the right-hand side of 'in' is not an object")
        }
        return .boolean(target.privateElements[try privateName(name, in: scope)] != nil)
    }

    func privateGet(_ base: JSValue, _ name: JSPrivateName) throws -> JSValue {
        guard case .object(let object) = base, let property = object.privateElements[name] else {
            // The prototype of a host exception reads the attributes of the exception by such a name.
            if case .object(let object) = base, let value = object.hostSlot(name) { return value }
            throw JSError.type("cannot read private member '#\(name.name)' of a value that does not have it")
        }
        switch property.slot {
        case .data(let value): return value
        case .accessor(let getter, _):
            guard let getter else { throw JSError.type("private member '#\(name.name)' has no getter") }
            return try call(.object(getter), this: base, [])
        case .host(let accessor): return accessor.getter()
        }
    }

    func privateSet(_ base: JSValue, _ name: JSPrivateName, _ value: JSValue) throws {
        guard case .object(let object) = base, let property = object.privateElements[name] else {
            throw JSError.type("cannot write private member '#\(name.name)' of a value that does not have it")
        }
        switch property.slot {
        case .data:
            guard property.writable else {
                throw JSError.type("private method '#\(name.name)' is not writable")
            }
            object.privateElements[name]?.slot = .data(value)
        case .accessor(_, let setter):
            guard let setter else { throw JSError.type("private member '#\(name.name)' has no setter") }
            _ = try call(.object(setter), this: base, [value])
        case .host: break
        }
    }

    private func defineField(_ field: JSClassElements.Field, on object: JSObject) throws {
        let value =
            try field.initializer.map { try call(.object($0), this: .object(object), []) } ?? .undefined
        switch field.key {
        case .property(let key):
            if field.namesFunction, case .object(let function) = value,
                case .data(.string("")) = function.ownProperty("name")?.slot
            {
                function.defineOwn(
                    "name",
                    JSProperty(slot: .data(.string(key.functionName)), writable: false, enumerable: false)
                )
            }
            try createDataProperty(object, key, value)
        case .private(let name):
            guard object.allowsPrivateElements else {
                throw JSError.type("Object cannot have private elements")
            }
            guard object.privateElements[name] == nil else {
                throw JSError.type("private field '#\(name.name)' has already been declared")
            }
            object.privateElements[name] = JSProperty(slot: .data(value))
        }
    }

    /// `InitializeInstanceElements`.
    func initializeInstance(_ object: JSObject, of constructor: JSObject) throws {
        guard let elements = constructor.classElements else { return }
        for (name, property) in elements.privateMethods {
            guard object.allowsPrivateElements else {
                throw JSError.type("Object cannot have private elements")
            }
            guard object.privateElements[name] == nil else {
                throw JSError.type("private method '#\(name.name)' has already been declared")
            }
            object.privateElements[name] = property
        }
        for field in elements.fields { try defineField(field, on: object) }
    }

    /// `ClassDefinitionEvaluation`.
    func evaluateClass(_ node: JSClassNode, in scope: JSScope) throws -> JSValue {
        let savedStrict = strict
        strict = true
        defer { strict = savedStrict }

        let classScope = classScope(node, in: scope)
        let heritage = try node.heritage.map { try evaluate($0, in: classScope) }
        let (constructor, prototype) = try beginClass(node, in: classScope, heritage: heritage)
        return try finishClass(node, in: classScope, constructor: constructor, prototype: prototype)
    }

    func classScope(_ node: JSClassNode, in scope: JSScope) -> JSScope {
        let classScope = makeScope(parent: scope)
        setStaticLayout(classScope, node.layout)
        registerScope(classScope)
        if !node.privateNames.isEmpty {
            classScope.privateNames = Dictionary(
                uniqueKeysWithValues: node.privateNames.map { (JSString($0), JSPrivateName($0)) }
            )
        }
        if let name = node.name {
            classScope.bindings[name] = JSScope.Binding(
                value: .undefined,
                initialized: false,
                mutable: false,
                lexical: true
            )
        }

        return classScope
    }

    func beginClass(_ node: JSClassNode, in classScope: JSScope, heritage: JSValue?) throws -> (
        JSObject, JSObject
    ) {
        var prototypeParent: JSObject? = objectPrototype
        var constructorParent = functionPrototype
        if let heritage {
            switch heritage {
            case .null: prototypeParent = nil
            case .object(let superclass) where JSInterpreter.isConstructor(superclass):
                switch try get(superclass, "prototype") {
                case .object(let object): prototypeParent = object
                case .null: prototypeParent = nil
                default: throw JSError.type("the 'prototype' of a superclass must be an object or null")
                }
                constructorParent = superclass
            default: throw JSError.type("a class may only extend a constructor or null")
            }
        }

        let prototype = makeObject(prototype: prototypeParent)
        let constructor = makeFunction(node.constructor, scope: classScope)
        constructor.prototype = constructorParent
        if node.constructor.needsHomeObject { constructor.homeObject = prototype }
        constructor.defineOwn(
            "name",
            JSProperty(
                slot: .data(.string(node.name ?? node.inferredName ?? "")),
                writable: false,
                enumerable: false
            )
        )
        constructor.defineOwn("prototype", .constant(.object(prototype)))
        prototype.defineOwn("constructor", .hidden(.object(constructor)))

        return (constructor, prototype)
    }

    func classKey(_ value: JSValue, isStatic: Bool) throws -> JSPropertyKey {
        let key = try toPropertyKey(value)
        if isStatic, key == "prototype" {
            throw JSError.type("a class cannot have a static member named 'prototype'")
        }
        return key
    }

    func finishClass(
        _ node: JSClassNode,
        in classScope: JSScope,
        constructor: JSObject,
        prototype: JSObject,
        keys: [Int: JSPropertyKey] = [:]
    ) throws -> JSValue {
        let elements = JSClassElements()
        var staticPrivateMethods: [(JSPrivateName, JSProperty)] = []
        var staticFields: [JSClassElements.Field?] = []
        var staticBlocks: [Int: JSObject] = [:]

        for (index, member) in node.members.enumerated() {
            let target = member.isStatic ? constructor : prototype
            var function: JSObject?
            if let body = member.function {
                let created = makeFunction(body, scope: classScope)
                if body.needsHomeObject { created.homeObject = target }
                function = created
            }
            if member.kind == .staticBlock {
                staticBlocks[staticFields.count] = function
                staticFields.append(nil)
                continue
            }
            var namesFunction = false
            if case .computed = member.key, case .return(let value?)? = member.function?.body.first {
                switch value {
                case .function(let node): namesFunction = node.name == nil
                case .class(let node): namesFunction = node.name == nil
                default: break
                }
            }

            if let privateName = member.privateName, let name = classScope.privateNames?[privateName] {
                switch member.kind {
                case .field:
                    let field = JSClassElements.Field(
                        key: .private(name),
                        initializer: function,
                        namesFunction: false
                    )
                    if member.isStatic { staticFields.append(field) } else { elements.fields.append(field) }
                case .method, .getter, .setter:
                    guard let function else { continue }
                    let prefix = member.kind == .getter ? "get " : member.kind == .setter ? "set " : ""
                    function.defineOwn(
                        "name",
                        JSProperty(
                            slot: .data(.string(prefix + "#" + privateName)),
                            writable: false,
                            enumerable: false
                        )
                    )
                    var property = JSProperty(slot: .data(.object(function)), writable: false)
                    if member.kind != .method {
                        property.slot =
                            member.kind == .getter
                            ? .accessor(getter: function, setter: nil)
                            : .accessor(getter: nil, setter: function)
                    }
                    func merge(into list: inout [(JSPrivateName, JSProperty)]) {
                        if let index = list.firstIndex(where: { $0.0 === name }),
                            case .accessor(let getter, let setter) = list[index].1.slot,
                            case .accessor(let newGetter, let newSetter) = property.slot
                        {
                            list[index].1.slot = .accessor(
                                getter: newGetter ?? getter,
                                setter: newSetter ?? setter
                            )
                        } else {
                            list.append((name, property))
                        }
                    }
                    if member.isStatic {
                        merge(into: &staticPrivateMethods)
                    } else {
                        merge(into: &elements.privateMethods)
                    }
                case .staticBlock: break
                }
                continue
            }

            let key: JSPropertyKey
            switch member.key {
            case .fixed(let name): key = .string(name)
            case .computed(let expression):
                key =
                    try keys[index]
                    ?? classKey(evaluate(expression, in: classScope), isStatic: member.isStatic)
            }
            if member.kind == .field {
                let field = JSClassElements.Field(
                    key: .property(key),
                    initializer: function,
                    namesFunction: namesFunction
                )
                if member.isStatic { staticFields.append(field) } else { elements.fields.append(field) }
                continue
            }
            guard let function else { continue }
            let prefix = member.kind == .getter ? "get " : member.kind == .setter ? "set " : ""
            setFunctionName(function, key: key, prefix: prefix)
            switch member.kind {
            case .getter, .setter:
                defineAccessor(
                    function,
                    on: target,
                    key: key,
                    isGetter: member.kind == .getter,
                    enumerable: false
                )
            default: target.defineOwn(key, .hidden(.object(function)))
            }
        }

        if let name = node.name {
            classScope.bindings[name] = JSScope.Binding(
                value: .object(constructor),
                mutable: false,
                lexical: true
            )
        }
        if !elements.fields.isEmpty || !elements.privateMethods.isEmpty {
            constructor.classElements = elements
        }
        for (name, property) in staticPrivateMethods { constructor.privateElements[name] = property }
        for (position, field) in staticFields.enumerated() {
            if let field {
                try defineField(field, on: constructor)
            } else if let block = staticBlocks[position] {
                _ = try call(.object(block), this: .object(constructor), [])
            }
        }
        return .object(constructor)
    }
}
