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

    /// Evaluates `super[key]` up to the point where the key is converted: `this` is checked first,
    /// then the key expression runs, then the lookup base is captured.
    func superReference(_ key: JSExpression, in scope: JSScope) throws -> JSSuperReference {
        let receiver = try thisValue(in: scope)
        let keyValue = try evaluate(key, in: scope)
        guard let home = functionScope(of: scope)?.function?.homeObject else {
            throw JSError.syntax("'super' is only valid in a method")
        }
        return JSSuperReference(base: prototype(of: home), receiver: receiver, key: keyValue)
    }

    func getSuper(_ reference: JSSuperReference, _ key: JSPropertyKey) throws -> JSValue {
        guard let base = reference.base else { throw JSError.type("cannot read a 'super' property of null") }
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
        return result
    }

    /// `ClassDefinitionEvaluation`.
    func evaluateClass(_ node: JSClassNode, in scope: JSScope) throws -> JSValue {
        let savedStrict = strict
        strict = true
        defer { strict = savedStrict }

        let classScope = makeScope(parent: scope)
        if let name = node.name {
            classScope.bindings[name] = JSScope.Binding(
                value: .undefined, initialized: false, mutable: false, lexical: true)
        }

        var prototypeParent: JSObject? = objectPrototype
        var constructorParent = functionPrototype
        if let heritage = node.heritage {
            switch try evaluate(heritage, in: classScope) {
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
        constructor.homeObject = prototype
        constructor.defineOwn(
            "name",
            JSProperty(
                slot: .data(.string(node.name ?? node.inferredName ?? "")), writable: false, enumerable: false
            ))
        constructor.defineOwn("prototype", .constant(.object(prototype)))
        prototype.defineOwn("constructor", .hidden(.object(constructor)))

        for member in node.members {
            let target = member.isStatic ? constructor : prototype
            let key: JSPropertyKey
            switch member.key {
            case .fixed(let name): key = .string(name)
            case .computed(let expression): key = try toPropertyKey(try evaluate(expression, in: classScope))
            }
            if member.isStatic, key == "prototype" {
                throw JSError.type("a class cannot have a static member named 'prototype'")
            }
            let function = makeFunction(member.function, scope: classScope)
            function.homeObject = target
            let prefix = member.kind == .getter ? "get " : member.kind == .setter ? "set " : ""
            function.defineOwn(
                "name",
                JSProperty(
                    slot: .data(.string(prefix + key.functionName)), writable: false, enumerable: false))
            switch member.kind {
            case .getter, .setter:
                var getter: JSObject?
                var setter: JSObject?
                if case .accessor(let existingGetter, let existingSetter) = target.ownProperty(key)?.slot {
                    (getter, setter) = (existingGetter, existingSetter)
                }
                if member.kind == .getter { getter = function } else { setter = function }
                target.defineOwn(
                    key,
                    JSProperty(
                        slot: .accessor(getter: getter, setter: setter), writable: false, enumerable: false))
            default: target.defineOwn(key, .hidden(.object(function)))
            }
        }

        if let name = node.name {
            classScope.bindings[name] = JSScope.Binding(
                value: .object(constructor), mutable: false, lexical: true)
        }
        return .object(constructor)
    }
}
