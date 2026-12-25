/// A function object, which is the only kind of object with the kind `function`. A proxy that can be
/// called is not one of them.
///
/// The class of an object is fixed when it is allocated, so whoever creates a function has to know
/// what it calls. The members are not kept in `JSObject`, where every other object would pay for them.
final class JSFunction: JSObject {
    /// The syntax of a function that a script defines, and the scope that it was created in. Each holds
    /// one reference, which a call need not count again because the function stays alive.
    private(set) var nodeRef: Unmanaged<JSFunctionNode>?
    private(set) var closureRef: Unmanaged<JSScope>?
    /// What any other function does.
    private(set) var native: JSNativeFunction?
    var forwarding = Forwarding.none
    /// The value of a lazy `length` property of a built-in function.
    let builtinLength: UInt16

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
    }

    /// A function that a script defines. The caller registers it with the realm of `shapes`.
    init(_ node: JSFunctionNode, closure: JSScope, prototype: JSObject, shapes: JSShapeTable) {
        nodeRef = .passRetained(node)
        closureRef = .passRetained(closure)
        builtinLength = 0
        super.init(
            prototype: prototype,
            kind: .function,
            shape: node.hasPrototypeProperty ? shapes.constructorRoot : shapes.functionRoot,
            flags: .callable
        )
    }

    /// A function that the engine or the embedding application implements. With a `length`, it has the
    /// properties `length` and `name`, whose values are created when they are needed.
    ///
    /// - Parameter shapes: Those of the realm that the caller registers the function with.
    init(_ native: JSNativeFunction, length: Int?, prototype: JSObject?, shapes: JSShapeTable? = nil) {
        let lazyLength = length.flatMap(UInt16.init(exactly:))
        self.native = native
        builtinLength = lazyLength ?? 0
        let shape =
            if lazyLength == nil {
                shapes?.root(.function) ?? JSShapeTable.detachedRoot(.function)
            } else {
                shapes?.functionRoot ?? JSShapeTable.detachedFunctionRoot
            }
        super.init(prototype: prototype, kind: .function, shape: shape, flags: .callable)
        if let length, lazyLength == nil {
            defineOwn(
                "length",
                JSProperty(slot: .data(.number(Double(length))), writable: false, enumerable: false)
            )
            defineOwn(
                "name",
                JSProperty(slot: .data(.string(native.initialName)), writable: false, enumerable: false)
            )
        }
    }

    /// A function defined through the public host API. It receives no `this` value.
    convenience init(hostFunction name: String, length: Int, body: @escaping ([JSValue]) throws -> JSValue) {
        let target = JSNativeFunction.Target.builtin(
            { interpreter, _, arguments, _ in try interpreter.callHost(body, arguments: arguments) },
            constructs: false,
            initialName: name
        )
        self.init(JSNativeFunction(target), length: length, prototype: nil)
        usesIntrinsicPrototype = true
    }

    var node: JSFunctionNode? { nodeRef?.takeUnretainedValue() }
    var closure: JSScope? { closureRef?.takeUnretainedValue() }

    /// Reports what the function holds besides the references of every object.
    func visitTarget(_ graph: inout JSReferenceGraph) {
        graph.visit(closure)
        native?.visitReferences(&graph)
    }

    /// False once the function has given up its references.
    var holdsTarget: Bool { nodeRef != nil || native != nil }

    /// What a function held. The references go away with this value.
    struct Target {
        fileprivate(set) var node: JSFunctionNode?
        fileprivate(set) var closure: JSScope?
        fileprivate(set) var native: JSNativeFunction?
    }

    /// Leaves a function that does nothing, for one that is being destroyed or gives up its references.
    /// Returns nil if it did so before.
    func takeTarget() -> Target? {
        guard holdsTarget else { return nil }
        var target = Target(node: nodeRef?.takeRetainedValue(), closure: closureRef?.takeRetainedValue())
        nodeRef = nil
        closureRef = nil
        swap(&target.native, &native)
        return target
    }
}

/// What a function does that no script defines.
///
/// The record is private to its function, which reports what the record holds as its own references.
final class JSNativeFunction {
    enum Target {
        /// An intrinsic. The last closure argument is the constructor that `new` was applied to.
        case builtin(JSBuiltinBody, constructs: Bool, initialName: String)
        /// The name of a function that the embedding application has installed.
        case host(String)
        case bound(JSObject, this: JSValue)
    }

    let target: Target
    /// The arguments that `bind` received after the receiver.
    private(set) var boundArguments: [JSValue]
    /// The script values a builtin function works with. Its closure reaches them through this
    /// record, which the cycle pass can enumerate, and holds no strong reference of its own.
    private let captures: (any JSReferenceHolder)?

    init(_ target: Target, boundArguments: [JSValue] = [], captures: (any JSReferenceHolder)? = nil) {
        self.target = target
        self.boundArguments = boundArguments
        self.captures = captures
    }

    /// The name in the source text of the function. Bound functions do not expose their target.
    var initialName: String {
        switch target {
        case .builtin(_, _, let name), .host(let name): name
        case .bound: ""
        }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if case .bound(let function, let this) = target {
            graph.visit(function)
            graph.visit(this)
        }
        if !boundArguments.isEmpty {
            boundArguments.claimStorage()
            for argument in boundArguments { graph.visit(argument) }
        }
        if let captures { graph.visit(record: captures) }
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

    /// The body of an intrinsic.
    @inline(__always)
    var builtinBody: JSBuiltinBody? {
        guard case .builtin(let body, _, _)? = asFunction?.native?.target else { return nil }
        return body
    }
}
