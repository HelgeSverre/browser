/// A function object, which is the only kind of object with the kind `function`. A proxy that can be
/// called is not one of them.
///
/// The class of an object is fixed when it is allocated, so whoever creates a function has to know
/// what it calls. The members are not kept in `JSObject`, where every other object would pay for them.
/// An instance of this class itself is a function that a script defines. Any other one is a
/// `JSNativeFunction`.
class JSFunction: JSObject {
    /// The syntax of a function that a script defines, and the scope that it was created in. Each holds
    /// one reference, which a call need not count again because the function stays alive.
    private(set) final var nodeRef: Unmanaged<JSFunctionNode>?
    private(set) final var closureRef: Unmanaged<JSScope>?
    /// The code of `nodeRef`, once a call has found that nothing but the code decides how to run it.
    final var code: Unmanaged<JSBytecode>?
    private(set) final var isNative: Bool
    /// Only a native function has another value.
    final var forwarding = Forwarding.none
    /// The value of a lazy `length` property of a native function.
    final let builtinLength: UInt16

    /// A built-in whose call a compiled call site carries out itself, so that the arguments
    /// of the function it calls go straight into that function's registers.
    enum Forwarding: UInt8 {
        case none
        /// `Function.prototype.call`.
        case call
        /// `Function.prototype.apply`.
        case apply
        /// `Reflect.apply`.
        case reflectApply
        /// `next` of a generator.
        case resume
        /// `return` and `throw` of a generator. Only a `yield*` calls them in a way of its own.
        case resumeWithReturn, resumeWithThrow
    }

    /// A function that a script defines. The caller registers it with the realm of `shapes`.
    init(_ node: JSFunctionNode, closure: JSScope, prototype: JSObject, shapes: JSShapeTable) {
        nodeRef = .passRetained(node)
        closureRef = .passRetained(closure)
        isNative = false
        builtinLength = 0
        super.init(
            prototype: prototype,
            kind: .function,
            shape: node.hasPrototypeProperty ? shapes.constructorRoot : shapes.functionRoot,
            flags: .callable
        )
    }

    fileprivate init(nativeLength: UInt16, prototype: JSObject?, shape: JSShape) {
        isNative = true
        builtinLength = nativeLength
        super.init(prototype: prototype, kind: .function, shape: shape, flags: .callable)
    }

    /// Runtime-probed byte offsets of hot `JSFunction` and `JSNativeFunction` stored fields for JIT code generation.
    static func jitFunctionFieldOffsets() -> (code: Int, closureRef: Int, isNative: Int, nativeDirect: Int) {
        let probe = JSNativeFunction(.released, length: 0, prototype: nil)
        let base = UnsafeRawPointer(Unmanaged.passUnretained(probe).toOpaque())
        let code = withUnsafeMutablePointer(to: &probe.code) { UnsafeRawPointer($0) - base }
        let closureRef = withUnsafeMutablePointer(to: &probe.closureRef) { UnsafeRawPointer($0) - base }
        let isNative = withUnsafeMutablePointer(to: &probe.isNative) { UnsafeRawPointer($0) - base }
        let nativeDirect = withUnsafeMutablePointer(to: &probe.direct) { UnsafeRawPointer($0) - base }
        return (code: code, closureRef: closureRef, isNative: isNative, nativeDirect: nativeDirect)
    }

    final var node: JSFunctionNode? { nodeRef?.takeUnretainedValue() }
    final var closure: JSScope? { closureRef?.takeUnretainedValue() }
    @inline(__always)
    final var native: JSNativeFunction? {
        isNative ? unsafeDowncast(self, to: JSNativeFunction.self) : nil
    }

    /// Reports what the function holds besides the references of every object.
    final func visitTarget(_ graph: inout JSReferenceGraph) {
        if let closureRef { closureRef._withUnsafeGuaranteedRef { graph.visit($0) } }
        if isNative { unsafeDowncast(self, to: JSNativeFunction.self).visitCallee(&graph) }
    }

    /// False once the function has given up its references.
    final var holdsTarget: Bool { nodeRef != nil || native?.callee.isReleased == false }

    /// Releases the syntax and takes the closure, for the destruction of a function that a script
    /// defines. The caller owns the reference to the closure.
    final func takeClosure() -> Unmanaged<JSScope>? {
        nodeRef?.release()
        code = nil
        defer { (nodeRef, closureRef) = (nil, nil) }
        return closureRef
    }

    /// What a function held. The references go away with this value.
    struct Target {
        fileprivate(set) var node: JSFunctionNode?
        fileprivate(set) var closure: JSScope?
        fileprivate(set) var callee = JSNativeFunction.Callee.released
        fileprivate(set) var body: JSBuiltinBody?
        fileprivate(set) var boundArguments: [JSValue] = []
        fileprivate(set) var captures: (any JSReferenceHolder)?
    }

    /// Resets all `JSFunction` and `JSObject` fields without draining `heap`, for recycling a uniquely
    /// owned non-native script function into its realm's pool. Never called from `deinit`.
    @inline(__always)
    final func resetFunctionFieldsForPool(_ heap: JSThreadHeap) {
        assert(!isNative && extra == nil && builtinSlots == nil)
        nodeRef?.release()
        nodeRef = nil
        code = nil
        forwarding = .none
        if let closure = closureRef {
            closureRef = nil
            if closure.isOnlyReference { heap.discard(closure) } else { closure.release() }
        }
        resetObjectFieldsForPool(heap)
    }

    /// Resets a uniquely owned non-native script function for its realm's pool and drains `heap` if needed.
    @inline(__always)
    final func resetFunctionForPool(_ heap: JSThreadHeap) {
        assert(!isNative && extra == nil && builtinSlots == nil)
        if nodeRef == nil && closureRef == nil && !holdsObjects && hasNoStoredValues && prototypeRef == nil {
            code = nil
            forwarding = .none
            _ = resetEmptyObjectFieldsForPool(heap)
            return
        }
        resetFunctionFieldsForPool(heap)
        heap.drainIfNeeded()
    }

    /// Fast pool reset for a short-lived non-native class static initializer/block function that has
    /// no stored slots or elements and whose closure is still held by the class.
    @inline(__always)
    final func resetSimpleFunctionForPool(_ heap: JSThreadHeap) {
        assert(!isNative && extra == nil && builtinSlots == nil)
        if !holdsObjects && hasNoStoredValues {
            nodeRef?.release()
            nodeRef = nil
            code = nil
            forwarding = .none
            var needsDrain = false
            if let closure = closureRef {
                closureRef = nil
                if closure.isOnlyReference {
                    heap.discard(closure)
                    needsDrain = true
                } else {
                    closure.release()
                }
            }
            if resetEmptyObjectFieldsForPool(heap) { needsDrain = true }
            if needsDrain { heap.drainIfNeeded() }
            return
        }
        resetFunctionForPool(heap)
    }

    /// Reinitializes a pooled non-native script function with an explicit root shape.
    @inline(__always)
    final func reinitFromPool(
        _ node: JSFunctionNode,
        closure: JSScope,
        prototype: JSObject,
        shape: JSShape
    ) {
        assert(nodeRef == nil && closureRef == nil && code == nil && forwarding == .none)
        assert(!isNative && extra == nil && builtinSlots == nil)
        nodeRef = .passRetained(node)
        closureRef = .passRetained(closure)
        reinitFromPool(prototype: prototype, shape: shape, flags: .callable)
    }

    /// Reinitializes a pooled non-native script function for immediate reuse within its realm.
    @inline(__always)
    final func reinitFromPool(
        _ node: JSFunctionNode,
        closure: JSScope,
        prototype: JSObject,
        shapes: JSShapeTable
    ) {
        let shape = node.hasPrototypeProperty ? shapes.constructorRoot : shapes.functionRoot
        reinitFromPool(node, closure: closure, prototype: prototype, shape: shape)
    }

    /// Clears a non-native script function's target without constructing a `Target` record.
    /// Caller owns the returned references and must release them once the object is consistent.
    @inline(__always)
    final func takeScriptTarget() -> (node: Unmanaged<JSFunctionNode>?, closure: Unmanaged<JSScope>?) {
        assert(!isNative)
        let refs = (nodeRef, closureRef)
        nodeRef = nil
        closureRef = nil
        code = nil
        return refs
    }

    /// Leaves a function that does nothing, for one that is being destroyed or gives up its references.
    /// Returns nil if it did so before.
    final func takeTarget() -> Target? {
        guard holdsTarget else { return nil }
        var target = Target(node: nodeRef?.takeRetainedValue(), closure: closureRef?.takeRetainedValue())
        nodeRef = nil
        closureRef = nil
        code = nil
        native?.moveCallee(to: &target)
        return target
    }
}

/// A function that no script defines.
final class JSNativeFunction: JSFunction {
    enum Callee {
        /// An intrinsic, which has a `body`.
        case builtin(constructs: Bool, initialName: String)
        /// The name of a function that the embedding application has installed.
        case host(String)
        case bound(JSObject, this: JSValue)
        /// The function has given up its references.
        case released

        fileprivate var isReleased: Bool {
            if case .released = self { return true }
            return false
        }

        /// The name in the source text of the function. Bound functions do not expose their target.
        var initialName: String {
            switch self {
            case .builtin(_, let name), .host(let name): name
            case .bound, .released: ""
            }
        }
    }

    private(set) var callee: Callee
    /// What an intrinsic runs. The last closure argument is the constructor that `new` was applied to.
    private(set) var body: JSBuiltinBody?
    /// What an intrinsic runs in place of `body` for the calls that this takes.
    var direct: JSDirectBody?
    /// The same for `new` with this function, whose `new.target` it is too.
    var directConstruct: JSDirectBody?
    /// The arguments that `bind` received after the receiver.
    private(set) var boundArguments: [JSValue]
    /// The script values a builtin function works with. Its closure reaches them through this
    /// record, which the cycle pass can enumerate, and holds no strong reference of its own.
    private(set) var captures: (any JSReferenceHolder)?
    /// Cached `JSString` for the lazy `name` property of this native function.
    private var cachedInitialName: JSString?

    @inline(__always)
    final var initialNameString: JSString {
        if let cached = cachedInitialName { return cached }
        let value = JSString(callee.initialName)
        cachedInitialName = value
        return value
    }

    /// With a `length`, the function has the properties `length` and `name`, whose values are created
    /// when they are needed.
    ///
    /// - Parameter shapes: Those of the realm that the caller registers the function with.
    init(
        _ callee: Callee,
        body: JSBuiltinBody? = nil,
        boundArguments: [JSValue] = [],
        captures: (any JSReferenceHolder)? = nil,
        length: Int?,
        prototype: JSObject?,
        shapes: JSShapeTable? = nil
    ) {
        let lazyLength = length.flatMap(UInt16.init(exactly:))
        self.callee = callee
        self.body = body
        self.boundArguments = boundArguments
        self.captures = captures
        let shape =
            if lazyLength == nil {
                shapes?.root(.function) ?? JSShapeTable.detachedRoot(.function)
            } else {
                shapes?.functionRoot ?? JSShapeTable.detachedFunctionRoot
            }
        super.init(nativeLength: lazyLength ?? 0, prototype: prototype, shape: shape)
        if let length, lazyLength == nil {
            defineOwn(
                "length",
                JSProperty(slot: .data(.number(Double(length))), writable: false, enumerable: false)
            )
            defineOwn(
                "name",
                JSProperty(slot: .data(.string(callee.initialName)), writable: false, enumerable: false)
            )
        }
    }

    /// A function defined through the public host API. It receives no `this` value.
    convenience init(hostFunction name: String, length: Int, body: @escaping ([JSValue]) throws -> JSValue) {
        self.init(
            .builtin(constructs: false, initialName: name),
            body: { interpreter, _, arguments, _ in try interpreter.callHost(body, arguments: arguments) },
            length: length,
            prototype: nil
        )
        usesIntrinsicPrototype = true
    }

    fileprivate func visitCallee(_ graph: inout JSReferenceGraph) {
        if case .bound(let function, let this) = callee {
            graph.visit(function)
            graph.visit(this)
        }
        if !boundArguments.isEmpty {
            boundArguments.claimStorage()
            for argument in boundArguments { graph.visit(argument) }
        }
        if let captures { graph.visit(record: captures) }
    }

    fileprivate func moveCallee(to target: inout Target) {
        swap(&target.callee, &callee)
        // `swap` would wrap the closures.
        target.body = body
        body = nil
        direct = nil
        directConstruct = nil
        swap(&target.boundArguments, &boundArguments)
        swap(&target.captures, &captures)
        cachedInitialName = nil
    }
}

extension JSObject {
    /// The object as a function, if it is one.
    @inline(__always)
    var asFunction: JSFunction? {
        kind == .function ? unsafeDowncast(self, to: JSFunction.self) : nil
    }

    /// What a call of a function that a script defines needs. The function keeps both alive.
    @inline(__always)
    var scriptFunction: (node: Unmanaged<JSFunctionNode>, closure: Unmanaged<JSScope>)? {
        guard let function = asFunction, let node = function.nodeRef, let closure = function.closureRef else {
            return nil
        }
        return (node, closure)
    }

    /// The code that a call or construction of a function enters at once, or nil if that takes a look at
    /// the function.
    @inline(__always)
    var enteredCode: Unmanaged<JSBytecode>? { asFunction?.code }

    /// The same, for `JSInterpreter.execute`.
    @_transparent
    var codeToEnter: Unmanaged<JSBytecode>? {
        kind == .function ? unsafeDowncast(self, to: JSFunction.self).code : nil
    }

    /// Whether an object that this function constructs gets no fields and no private methods.
    @_transparent
    var hasNoClassElements: Bool { builtinSlots == nil }

    /// The scope that a function with code was created in.
    @_transparent
    var closureToEnter: UnsafeMutableRawPointer {
        unsafeDowncast(self, to: JSFunction.self).closureRef.unsafelyUnwrapped.toOpaque()
    }

    /// The body of an intrinsic for a call with its arguments in registers, for `JSInterpreter.execute`.
    @_transparent
    var directBody: JSDirectBody? {
        guard kind == .function, unsafeDowncast(self, to: JSFunction.self).isNative else { return nil }
        return unsafeDowncast(self, to: JSNativeFunction.self).direct
    }

    /// The body of an intrinsic.
    @inline(__always)
    var builtinBody: JSBuiltinBody? { asFunction?.native?.body }
}

extension JSInterpreter {
    /// Creates or reuses a pooled non-native script function for a class member (constructor, method,
    /// accessor, field initializer, or static block) whose `closure` is already registered in `realm`.
    @inline(__always)
    func makeClassFunction(
        _ node: JSFunctionNode,
        closure: JSScope,
        functionPrototype: JSObject,
        functionRoot: JSShape,
        hasWith: Bool,
        isSimple: Bool = false
    ) -> JSObject {
        assert(!node.bindsOwnName && closure.registeredInRealm)
        let prototype =
            (isSimple || (!node.isAsync && !node.isGenerator))
            ? functionPrototype : self.functionPrototype(for: node)
        let shape = (isSimple || !node.hasPrototypeProperty) ? functionRoot : realm.shapes.constructorRoot
        let function: JSFunction
        if let pooled = realm.takeFunction(node, closure: closure, prototype: prototype, shape: shape) {
            function = pooled
        } else {
            function = JSFunction(node, closure: closure, prototype: prototype, shapes: realm.shapes)
        }
        realm.addUnregisteredObject()
        if let code = node.compiledRaw, !hasWith {
            function.code = Unmanaged.fromOpaque(code)
        }
        return function
    }

    /// Creates or reuses a pooled non-native script function in the current realm.
    ///
    /// A function without a binding of its own name closes over `scope` itself. That is the case of
    /// nearly every arrow function and callback, which a loop can create once for each iteration, so it
    /// reads the realm, the prototype and the shapes without counting references to them.
    @inline(__always)
    func makePooledFunction(_ node: JSFunctionNode, scope: JSScope) -> JSObject {
        guard !node.bindsOwnName else { return makePooledFunctionBindingName(node, scope: scope) }
        if !scope.registeredInRealm { registerClosure(scope) }
        let isPlain = !node.isAsync && !node.isGenerator
        return Unmanaged.passUnretained(realm)._withUnsafeGuaranteedRef { realm -> JSObject in
            let shapes = Unmanaged.passUnretained(realm.shapes)
            let prototype = Unmanaged.passUnretained(
                isPlain ? functionPrototype : functionPrototype(for: node)
            )
            let function = prototype._withUnsafeGuaranteedRef { prototype in
                shapes._withUnsafeGuaranteedRef { shapes in
                    realm.takeFunction(node, closure: scope, prototype: prototype, shapes: shapes)
                        ?? JSFunction(node, closure: scope, prototype: prototype, shapes: shapes)
                }
            }
            realm.addUnregisteredObject()
            if let code = node.compiledRaw, !scope.hasWith {
                function.code = Unmanaged.fromOpaque(code)
            }
            return function
        }
    }

    /// Registers the record that a new function closes over, which nothing has registered yet.
    @inline(never)
    private func registerClosure(_ scope: JSScope) {
        if let parentRaw = scope.parentRaw,
            Unmanaged<JSScope>.fromOpaque(parentRaw)._withUnsafeGuaranteedRef({ $0.registeredInRealm })
        {
            realm.add(scope)
        } else {
            registerScope(scope)
        }
    }

    /// The same for a function that may bind its own name in a record of its own.
    @inline(never)
    private func makePooledFunctionBindingName(_ node: JSFunctionNode, scope: JSScope) -> JSObject {
        var closure = scope
        node.dropUnusedOwnName(stackLimit: executionState.pointee.stackLimit)
        if node.bindsOwnName {
            if let recycled = JSThreadHeap.takeScope() {
                recycled.enter(scope)
                closure = recycled
            } else {
                closure = makeScope(parent: scope)
            }
            setStaticLayout(closure, node.ownNameScopeLayout())
        }
        if !closure.registeredInRealm { registerClosure(closure) }
        let prototype =
            (!node.isAsync && !node.isGenerator) ? functionPrototype : self.functionPrototype(for: node)
        let function: JSFunction
        if let pooled = realm.takeFunction(node, closure: closure, prototype: prototype, shapes: realm.shapes)
        {
            function = pooled
        } else {
            function = JSFunction(node, closure: closure, prototype: prototype, shapes: realm.shapes)
        }
        realm.addUnregisteredObject()
        if let code = node.compiledRaw, !closure.hasWith {
            function.code = Unmanaged.fromOpaque(code)
        }
        if node.bindsOwnName, let name = node.name {
            node.ownNameScopeLayout().declareNames(in: closure) {
                closure.bindings[name] = JSScope.Binding(
                    value: .object(function),
                    mutable: false,
                    throwsOnAssignment: false
                )
            }
        }
        return function
    }

    @inline(never)
    func newPooledFunction(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) {
        _ = begin(frame, pc)
        let nodeRef = Unmanaged.passUnretained(bytecode(of: frame).functions[pc[2]].pointee)
        let scopeRef = Unmanaged<JSScope>.fromOpaque(frame.pointee.scope)
        let function = nodeRef._withUnsafeGuaranteedRef { node in
            scopeRef._withUnsafeGuaranteedRef { scope in
                makePooledFunction(node, scope: scope)
            }
        }
        let target = register(1, frame, pc)
        if !target.isPlain { target.end() }
        target.initialize(to: .object(function))
    }
}
