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

    func privateName(_ identifier: JSIdentifier, in scope: JSScope) throws -> JSPrivateName {
        var current: JSScope? = scope
        while let candidate = current {
            if let found = candidate.privateName(identifier) { return found }
            current = candidate.parent
        }
        throw JSError.syntax("a private name is not defined")
    }

    func hasPrivate(_ name: JSPrivateName, in value: JSValue) throws -> JSValue {
        guard case .object(let target) = value else {
            throw JSError.type("the right-hand side of 'in' is not an object")
        }
        return .boolean(target.privateElement(name) != nil)
    }

    func privateGet(_ base: JSValue, _ name: JSPrivateName) throws -> JSValue {
        guard case .object(let object) = base, let element = object.privateElement(name) else {
            // The prototype of a host exception reads the attributes of the exception by such a name.
            if case .object(let object) = base, let value = object.hostSlot(name) { return value }
            throw JSError.type("cannot read private member '#\(name.name)' of a value that does not have it")
        }
        let value = object.cachedValue(at: element.slot)
        guard element.attributes.contains(.accessor) else { return value }
        guard case .object = value else {
            throw JSError.type("private member '#\(name.name)' has no getter")
        }
        return try call(value, this: base, [])
    }

    func privateSet(_ base: JSValue, _ name: JSPrivateName, _ value: JSValue) throws {
        guard case .object(let object) = base, let element = object.privateElement(name) else {
            throw JSError.type("cannot write private member '#\(name.name)' of a value that does not have it")
        }
        if element.attributes.contains(.accessor) {
            let setter = object.cachedValue(at: element.slot + 1)
            guard case .object = setter else {
                throw JSError.type("private member '#\(name.name)' has no setter")
            }
            _ = try call(setter, this: base, [value])
            return
        }
        guard element.attributes.contains(.writable) else {
            throw JSError.type("private method '#\(name.name)' is not writable")
        }
        object.replacePrivateField(at: element.slot, value)
    }

    /// Gives an object a private field, method or accessor.
    private func addPrivate(
        _ name: JSPrivateName,
        _ slot: JSProperty.Slot,
        to object: JSObject,
        isField: Bool = false
    ) throws {
        guard object.allowsPrivateElements else {
            throw JSError.type("Object cannot have private elements")
        }
        guard object.privateElement(name) == nil else {
            let kind = isField ? "field" : "method"
            throw JSError.type("private \(kind) '#\(name.name)' has already been declared")
        }
        object.addPrivateElement(name, slot, isWritable: isField)
    }

    private func addPrivateMethod(_ method: JSClassElements.PrivateMethod, to object: JSObject) throws {
        if object.allowsPrivateElements, object.addPrivateMethod(method, realm) { return }
        try addPrivate(method.name, method.slot, to: object)
    }

    private static let prototypeKey = JSPropertyKey.string(JSString("prototype"))
    private static let constructorKey = JSPropertyKey.string(JSString("constructor"))

    private func callClassInitializer(_ function: JSObject, receiver: JSValue) throws -> JSValue {
        if let code = function.enteredCode {
            return try code._withUnsafeGuaranteedRef { code in
                try run(code, function, count: 0) { _ in receiver }
            }
        }
        if let node = function.asFunction?.node, node.kind == .normal,
            let code = try enterableCode(of: function)
        {
            return try code._withUnsafeGuaranteedRef { code in
                try run(code, function, count: 0) { _ in receiver }
            }
        }
        return try callAccessor(function, receiver: receiver)
    }

    private func defineField(_ elements: JSClassElements, at index: Int, on object: JSObject) throws {
        // Each part is read where it is. The initializer can run script, so no access to the list lasts
        // across its call.
        let (initializer, namesFunction) = elements.fields.withUnsafeMutableBufferPointer {
            let field = $0.baseAddress.unsafelyUnwrapped + index
            return (field.pointee.initializer, field.pointee.namesFunction)
        }
        let value: JSValue
        if let initializer {
            value = try callClassInitializer(initializer, receiver: .object(object))
        } else {
            value = elements.fields[index].constant
        }
        if !namesFunction, object.allowsPrivateElements,
            elements.fields.withUnsafeMutableBufferPointer({
                object.addField(&($0.baseAddress.unsafelyUnwrapped + index).pointee, value, realm)
            })
        {
            return
        }
        try defineFieldValue(
            key: elements.fields[index].key,
            value: value,
            namesFunction: namesFunction,
            on: object
        )
    }

    private func defineFieldValue(
        key: JSClassElements.FieldKey,
        value: JSValue,
        namesFunction: Bool,
        on object: JSObject
    ) throws {
        switch key {
        case .property(let key):
            if !namesFunction, case .string(let name) = key,
                object.canAppendData(name, name.packedASCII),
                object.kind == .function || object.kind == .ordinary
            {
                object.appendData(name, value)
                return
            }
            if namesFunction, case .object(let function) = value,
                case .data(.string("")) = function.ownProperty("name")?.slot
            {
                function.defineOwn(
                    "name",
                    JSProperty(slot: .data(.string(key.functionName)), writable: false, enumerable: false)
                )
            }
            try createDataProperty(object, key, value)
        case .private(let name): try addPrivate(name, .data(value), to: object, isField: true)
        }
    }

    /// `InitializeInstanceElements`.
    func initializeInstance(_ object: JSObject, of constructor: JSObject) throws {
        guard let elements = constructor.classElements else { return }
        if !elements.privateMethods.isEmpty {
            for index in 0..<elements.privateMethods.count {
                try addPrivateMethod(elements.privateMethods[index], to: object)
            }
        }
        let fieldCount = elements.fields.count
        guard fieldCount > 0 else { return }
        let allowsPrivate = object.allowsPrivateElements
        var index = 0
        while index < fieldCount {
            if allowsPrivate {
                // Adding a field that starts with a constant runs no script, so a run of them shares one
                // access to the list. A field initializer can construct another instance of the class.
                index = elements.fields.withUnsafeMutableBufferPointer { fields in
                    // Reads each field where it is, which a copy of the whole field would retain.
                    let base = fields.baseAddress.unsafelyUnwrapped
                    var next = index
                    while next < fieldCount {
                        let field = base + next
                        guard field.pointee.initializer == nil, !field.pointee.namesFunction,
                            object.addConstantField(&field.pointee, realm)
                        else { break }
                        next += 1
                    }
                    return next
                }
                guard index < fieldCount else { return }
            }
            if elements.fields[index].initializer != nil {
                try defineField(elements, at: index, on: object)
            } else {
                let field = elements.fields[index]
                try defineFieldValue(
                    key: field.key,
                    value: field.constant,
                    namesFunction: field.namesFunction,
                    on: object
                )
            }
            index += 1
        }
    }

    /// `ClassDefinitionEvaluation`.
    func evaluateClass(_ node: JSClassNode, in scope: JSScope) throws -> JSValue {
        try withStrictCode {
            let classScope = classScope(node, in: scope)
            let heritage = try node.heritage.map { try evaluate($0, in: classScope) }
            let (constructor, prototype) = try beginClass(node, in: classScope, heritage: heritage)
            var keys: [JSPropertyKey] = []
            for member in node.members {
                guard case .computed(let expression) = member.key else { continue }
                keys.append(try classKey(evaluate(expression, in: classScope), isStatic: member.isStatic))
            }
            try finishClass(node, in: classScope, constructor: constructor, prototype: prototype, keys: keys)
            return .object(constructor)
        }
    }

    /// Runs `body` as strict code.
    func withStrictCode<Result>(_ body: () throws -> Result) rethrows -> Result {
        let savedStrict = strict
        strict = true
        defer { strict = savedStrict }
        return try body()
    }

    /// The record for the members of a class, or the enclosing scope when the class has neither private
    /// names nor its own binding name.
    func classScope(_ node: JSClassNode, in scope: JSScope) -> JSScope {
        guard !node.privateNames.isEmpty || node.name != nil else { return scope }
        let classScope = makePooledScope(node.environment, parent: scope)
        registerScope(classScope)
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

        let plan = realm.classPlan(for: node)
        let prototype: JSObject
        if let prototypeParent,
            let pooled = realm.takeOrdinaryObject(
                prototype: prototypeParent,
                shape: realm.shapes.root(.ordinary)
            )
        {
            realm.addUnregisteredObject()
            prototype = pooled
        } else {
            prototype = makeObject(prototype: prototypeParent)
        }
        if !classScope.registeredInRealm { registerScope(classScope) }
        let fnProto = functionPrototype
        let fnRoot = realm.shapes.functionRoot
        let constructor = makeClassFunction(
            node.constructor,
            closure: classScope,
            functionPrototype: fnProto,
            functionRoot: fnRoot,
            hasWith: classScope.hasWith
        )
        if heritage != nil || node.constructor.isAsync || node.constructor.isGenerator {
            constructor.prototype = constructorParent
        }
        if node.constructor.needsHomeObject { constructor.homeObject = prototype }
        if constructor.shape === fnRoot, let cached = realm.classConstructorShape() {
            constructor.installClassLinkShape(
                cached.shape,
                slotClass: max(cached.slotClass, plan.constructorSlotClass),
                slotIndex: 2,
                prototype
            )
        } else {
            constructor.defineOwn(Self.prototypeKey, .constant(.object(prototype)))
            if constructor.slotClass > 0, constructor.shape.slotCount == 3 {
                realm.cacheClassConstructorShape(constructor.shape, slotClass: constructor.slotClass)
            }
        }
        if prototype.shape === realm.shapes.root(.ordinary),
            let cached = realm.classPrototypeShape()
        {
            prototype.installClassLinkShape(
                cached.shape,
                slotClass: max(cached.slotClass, plan.prototypeSlotClass),
                slotIndex: 0,
                constructor
            )
        } else {
            prototype.defineOwn(Self.constructorKey, .hidden(.object(constructor)))
            if prototype.slotClass > 0, prototype.shape.slotCount == 1 {
                realm.cacheClassPrototypeShape(prototype.shape, slotClass: prototype.slotClass)
            }
        }
        realm.trackClassPair(constructor, prototype)

        return (constructor, prototype)
    }

    func classKey(_ value: JSValue, isStatic: Bool) throws -> JSPropertyKey {
        let key = try toPropertyKey(value)
        if isStatic, key == "prototype" {
            throw JSError.type("a class cannot have a static member named 'prototype'")
        }
        return key
    }

    /// Gives a class its members. `scope` is the record of `classScope`, or the one around the class if no
    /// member uses a name of the class. `keys` has the computed keys in the order of the members.
    func finishClass(
        _ node: JSClassNode,
        in classScope: JSScope,
        constructor: JSObject,
        prototype: JSObject,
        keys: [JSPropertyKey]
    ) throws {
        let plan = realm.classPlan(for: node)
        var elements: JSClassElements?
        var keys = keys[...]
        var staticPrivateMethods: [JSClassElements.PrivateMethod] = []
        var staticComputedKeys: [JSPropertyKey] = []
        var sawPrototypeAccessor = false
        var sawStaticAccessor = false
        let shapesGen = realm.shapes.generation.pointee
        let fastProtoShape: JSShape?
        if plan.canFastPrototype,
            let cachedProto = realm.classPrototypeShape(),
            prototype.shape === cachedProto.shape,
            let cachedFast = plan.validFastPrototypeShape(generation: shapesGen)
        {
            if plan.prototypeSlotNeed > 0 { prototype.reserveSlots(plan.prototypeSlotNeed) }
            fastProtoShape = cachedFast
        } else {
            if plan.prototypeSlotNeed > 0 { prototype.reserveSlots(plan.prototypeSlotNeed) }
            fastProtoShape = nil
        }
        if plan.staticSlotNeed > 0 { constructor.reserveSlots(plan.staticSlotNeed) }
        var nextFastProtoSlot = 1
        let shouldCacheFastProto =
            plan.canFastPrototype && fastProtoShape == nil
            && prototype.shape === realm.classPrototypeShape()?.shape

        if !classScope.registeredInRealm { registerScope(classScope) }
        let fnProto = functionPrototype
        let fnRoot = realm.shapes.functionRoot
        let scopeHasWith = classScope.hasWith

        if let fastProtoShape, plan.canFastClass {
            var nextSlot = 1
            for step in plan.fastProtoMembers {
                let function = step.node._withUnsafeGuaranteedRef { body in
                    makeClassFunction(
                        body,
                        closure: classScope,
                        functionPrototype: fnProto,
                        functionRoot: fnRoot,
                        hasWith: scopeHasWith,
                        isSimple: step.isSimpleFunction
                    )
                }
                if step.needsHomeObject { function.homeObject = prototype }
                switch step.kind {
                case .method:
                    prototype.initializeFastClassSlot(nextSlot, .object(function))
                    nextSlot += 1
                case .getter:
                    prototype.initializeFastClassSlot(nextSlot, .object(function))
                    prototype.initializeFastClassSlot(nextSlot + 1, .undefined)
                    nextSlot += 2
                case .setter:
                    prototype.initializeFastClassSlot(nextSlot, .undefined)
                    prototype.initializeFastClassSlot(nextSlot + 1, .object(function))
                    nextSlot += 2
                default: break
                }
            }
            assert(nextSlot == Int(fastProtoShape.slotCount))
            prototype.installFastPrototypeShape(fastProtoShape)
            if !plan.fastInstanceFields.isEmpty {
                let elements = realm.takeClassElements()
                for index in plan.fastInstanceFields.indices {
                    let field = plan.fastInstanceFields[index]
                    let initFn: JSObject?
                    if let initNode = field.initializer {
                        let fn = initNode._withUnsafeGuaranteedRef { body in
                            makeClassFunction(
                                body,
                                closure: classScope,
                                functionPrototype: fnProto,
                                functionRoot: fnRoot,
                                hasWith: scopeHasWith,
                                isSimple: field.isSimpleFunction
                            )
                        }
                        if field.needsHomeObject { fn.homeObject = prototype }
                        initFn = fn
                    } else {
                        initFn = nil
                    }
                    let addition =
                        index == 0
                        ? plan.instanceFieldAddition(for: field.key, realm: realm)
                        : JSRememberedAddition()
                    elements.fields.append(
                        JSClassElements.Field(
                            key: .property(.string(field.key)),
                            initializer: initFn,
                            constant: field.constant,
                            namesFunction: false,
                            addition: addition
                        )
                    )
                }
                constructor.classElements = elements
            }
            if classScope.layoutID == Unmanaged.passUnretained(node.layout).toOpaque(), let name = node.name {
                _ = classScope.withBinding(packed: name.packedASCII, name: name) {
                    $0.value = .object(constructor)
                    $0.flags.insert(.initialized)
                }
            }
            var isFirstFixedStatic = true
            for step in plan.fastStaticSteps {
                if step.isBlock {
                    if let initNode = step.initializer {
                        let function = initNode._withUnsafeGuaranteedRef { body in
                            makeClassFunction(
                                body,
                                closure: classScope,
                                functionPrototype: fnProto,
                                functionRoot: fnRoot,
                                hasWith: scopeHasWith,
                                isSimple: step.isSimpleFunction
                            )
                        }
                        if step.needsHomeObject { function.homeObject = constructor }
                        _ = try callClassInitializer(function, receiver: .object(constructor))
                        realm.recycleStaticInitializer(function)
                    }
                    continue
                }
                let value: JSValue
                if let initNode = step.initializer {
                    let initializer = initNode._withUnsafeGuaranteedRef { body in
                        makeClassFunction(
                            body,
                            closure: classScope,
                            functionPrototype: fnProto,
                            functionRoot: fnRoot,
                            hasWith: scopeHasWith,
                            isSimple: step.isSimpleFunction
                        )
                    }
                    if step.needsHomeObject { initializer.homeObject = constructor }
                    value = try callClassInitializer(initializer, receiver: .object(constructor))
                    realm.recycleStaticInitializer(initializer)
                } else {
                    value = step.constant
                }
                let name = step.key.unsafelyUnwrapped
                if isFirstFixedStatic {
                    isFirstFixedStatic = false
                    if constructor.addCachedStaticField(name, value, &plan.firstStaticFieldAddition, realm) {
                        continue
                    }
                }
                try defineFieldValue(
                    key: .property(.string(name)),
                    value: value,
                    namesFunction: false,
                    on: constructor
                )
            }
            return
        }

        func memberNamesFunction(_ member: JSClassMember) -> Bool {
            guard case .computed = member.key, case .return(let value?)? = member.function?.body.first else {
                return false
            }
            switch value {
            case .function(let node): return node.name == nil
            case .class(let node): return node.name == nil
            default: return false
            }
        }

        for member in node.members {
            if member.kind == .staticBlock { continue }
            if member.isStatic, member.kind == .field {
                if member.privateName == nil, case .computed = member.key {
                    staticComputedKeys.append(keys.removeFirst())
                }
                continue
            }
            let target = member.isStatic ? constructor : prototype
            var function: JSObject?
            let constant = member.fieldConstant
            let body = member.function
            if constant == nil, let body {
                let created = makeClassFunction(
                    body,
                    closure: classScope,
                    functionPrototype: fnProto,
                    functionRoot: fnRoot,
                    hasWith: scopeHasWith
                )
                if body.needsHomeObject { created.homeObject = target }
                function = created
            }

            if let privateName = member.privateName, let name = classScope.privateName(privateName) {
                switch member.kind {
                case .field:
                    let targetElements = elements ?? realm.takeClassElements()
                    elements = targetElements
                    targetElements.fields.append(
                        JSClassElements.Field(
                            key: .private(name),
                            initializer: function,
                            constant: constant ?? .undefined
                        )
                    )
                case .method, .getter, .setter:
                    guard let function else { continue }
                    let slot: JSProperty.Slot =
                        switch member.kind {
                        case .getter: .accessor(getter: function, setter: nil)
                        case .setter: .accessor(getter: nil, setter: function)
                        default: .data(.object(function))
                        }
                    func merge(into list: inout [JSClassElements.PrivateMethod]) {
                        if let other = list.first(where: { $0.name == name }), other.merge(slot) { return }
                        list.append(JSClassElements.PrivateMethod(name, slot))
                    }
                    if member.isStatic {
                        merge(into: &staticPrivateMethods)
                    } else {
                        let targetElements = elements ?? realm.takeClassElements()
                        elements = targetElements
                        merge(into: &targetElements.privateMethods)
                    }
                case .staticBlock: break
                }
                continue
            }

            let key: JSPropertyKey
            switch member.key {
            case .fixed(let name): key = .string(name)
            case .computed: key = keys.removeFirst()
            }
            if member.kind == .field {
                let targetElements = elements ?? realm.takeClassElements()
                elements = targetElements
                targetElements.fields.append(
                    JSClassElements.Field(
                        key: .property(key),
                        initializer: function,
                        constant: constant ?? .undefined,
                        namesFunction: memberNamesFunction(member)
                    )
                )
                continue
            }
            guard let function else { continue }
            if !member.isStatic, fastProtoShape != nil {
                switch member.kind {
                case .method:
                    prototype.initializeFastClassSlot(nextFastProtoSlot, .object(function))
                    nextFastProtoSlot += 1
                case .getter:
                    prototype.initializeFastClassSlot(nextFastProtoSlot, .object(function))
                    prototype.initializeFastClassSlot(nextFastProtoSlot + 1, .undefined)
                    nextFastProtoSlot += 2
                case .setter:
                    prototype.initializeFastClassSlot(nextFastProtoSlot, .undefined)
                    prototype.initializeFastClassSlot(nextFastProtoSlot + 1, .object(function))
                    nextFastProtoSlot += 2
                default: break
                }
                continue
            }
            if body?.memberName == nil {
                let prefix = member.kind == .getter ? "get " : member.kind == .setter ? "set " : ""
                setFunctionName(function, key: key, prefix: prefix)
            }
            switch member.kind {
            case .getter, .setter:
                let isGetter = member.kind == .getter
                let hasPriorAccessor = member.isStatic ? sawStaticAccessor : sawPrototypeAccessor
                if member.isStatic { sawStaticAccessor = true } else { sawPrototypeAccessor = true }
                if !hasPriorAccessor {
                    target.defineOwn(
                        key,
                        JSProperty(
                            slot: .accessor(
                                getter: isGetter ? function : nil,
                                setter: isGetter ? nil : function
                            ),
                            writable: false,
                            enumerable: false
                        )
                    )
                } else {
                    defineAccessor(
                        function,
                        on: target,
                        key: key,
                        isGetter: isGetter,
                        enumerable: false
                    )
                }
            default: target.defineOwn(key, .hidden(.object(function)))
            }
        }

        if let fastProtoShape {
            assert(nextFastProtoSlot == Int(fastProtoShape.slotCount))
            prototype.installFastPrototypeShape(fastProtoShape)
        } else if shouldCacheFastProto {
            plan.cacheFastPrototypeShape(prototype.shape, generation: realm.shapes.generation.pointee)
        }

        if classScope.layoutID == Unmanaged.passUnretained(node.layout).toOpaque(), let name = node.name {
            _ = classScope.withBinding(packed: name.packedASCII, name: name) {
                $0.value = .object(constructor)
                $0.flags.insert(.initialized)
            }
        }
        if let elements {
            constructor.classElements = elements
        }
        if !staticPrivateMethods.isEmpty {
            for method in staticPrivateMethods { try addPrivateMethod(method, to: constructor) }
        }
        guard plan.hasStaticWork else { return }
        var staticKeyIndex = 0
        var isFirstFixedStaticField = true
        for member in node.members where member.isStatic {
            if member.kind == .staticBlock {
                if member.fieldConstant == nil, let body = member.function {
                    let function = makeClassFunction(
                        body,
                        closure: classScope,
                        functionPrototype: fnProto,
                        functionRoot: fnRoot,
                        hasWith: scopeHasWith
                    )
                    if body.needsHomeObject { function.homeObject = constructor }
                    _ = try callClassInitializer(function, receiver: .object(constructor))
                    realm.recycleStaticInitializer(function)
                }
                continue
            }
            guard member.kind == .field else { continue }
            let constant = member.fieldConstant
            let value: JSValue
            if constant == nil, let body = member.function {
                let initializer = makeClassFunction(
                    body,
                    closure: classScope,
                    functionPrototype: fnProto,
                    functionRoot: fnRoot,
                    hasWith: scopeHasWith
                )
                if body.needsHomeObject { initializer.homeObject = constructor }
                value = try callClassInitializer(initializer, receiver: .object(constructor))
                realm.recycleStaticInitializer(initializer)
            } else {
                value = constant ?? .undefined
            }
            if let privateName = member.privateName, let name = classScope.privateName(privateName) {
                try addPrivate(name, .data(value), to: constructor, isField: true)
                continue
            }
            switch member.key {
            case .fixed(let name):
                if isFirstFixedStaticField {
                    isFirstFixedStaticField = false
                    if constructor.addCachedStaticField(name, value, &plan.firstStaticFieldAddition, realm) {
                        continue
                    }
                }
                try defineFieldValue(
                    key: .property(.string(name)),
                    value: value,
                    namesFunction: false,
                    on: constructor
                )
            case .computed:
                let fieldKey = staticComputedKeys[staticKeyIndex]
                staticKeyIndex += 1
                try defineFieldValue(
                    key: .property(fieldKey),
                    value: value,
                    namesFunction: memberNamesFunction(member),
                    on: constructor
                )
            }
        }
    }
}
