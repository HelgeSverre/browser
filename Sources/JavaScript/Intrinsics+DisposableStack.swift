/// The internal slots of a `DisposableStack` or an `AsyncDisposableStack`.
final class JSDisposableStack: JSReferenceHolder {
    let isAsync: Bool
    /// Holds the resources, and shares their disposal with `using` declarations.
    fileprivate(set) var scope: JSScope
    fileprivate(set) var isDisposed = false

    init(isAsync: Bool, scope: JSScope) {
        self.isAsync = isAsync
        self.scope = scope
    }

    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(scope) }
}

/// What the function that `adopt` adds to a stack calls.
private final class JSAdoptedResource: JSReferenceHolder {
    let value: JSValue
    let onDispose: JSValue

    init(value: JSValue, onDispose: JSValue) {
        self.value = value
        self.onDispose = onDispose
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(value)
        graph.visit(onDispose)
    }
}

/// An asynchronous disposal between two awaits.
private final class JSAsyncStackDisposal: JSReferenceHolder {
    let scope: JSScope
    let promise: JSObject
    var steps = JSResourceDisposal()
    var pending: Result<JSCompletion, Error> = .success(.normal(nil))

    init(scope: JSScope, promise: JSObject) {
        self.scope = scope
        self.promise = promise
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(scope)
        graph.visit(promise)
    }
}

extension JSInterpreter {
    func installDisposableStacks() {
        installDisposableStack("DisposableStack", isAsync: false)
        installDisposableStack("AsyncDisposableStack", isAsync: true)
    }

    private func installDisposableStack(_ name: String, isAsync: Bool) {
        let prototype = makeObject()
        constructor(name, 0, prototype: prototype) { interpreter, _, _, newTarget in
            guard newTarget != nil else { throw JSError.type("\(name) requires new") }
            let object = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: prototype)
            )
            object.disposableStack = JSDisposableStack(isAsync: isAsync, scope: JSScope(parent: nil))
            return .object(object)
        }
        defineTag(prototype, name)

        func stack(_ value: JSValue) throws -> JSDisposableStack {
            guard case .object(let object) = value, let stack = object.disposableStack,
                stack.isAsync == isAsync
            else { throw JSError.type("expected a receiver of type \(name)") }
            return stack
        }
        func pendingStack(_ value: JSValue) throws -> JSDisposableStack {
            let stack = try stack(value)
            guard !stack.isDisposed else { throw JSError.reference("the \(name) is already disposed") }
            return stack
        }
        let kind: JSDisposableResource.Kind = isAsync ? .async : .sync

        method(prototype, "use", 1) { interpreter, this, arguments, _ in
            let value = arguments.at(0)
            let scope = try pendingStack(this).scope
            try interpreter.addDisposableResource(value, kind: isAsync ? .awaitUsing : .using, in: scope)
            return value
        }
        method(prototype, "adopt", 2) { interpreter, this, arguments, _ in
            let stack = try pendingStack(this)
            let onDispose = try interpreter.requireCallable(arguments.at(1), "\(name).prototype.adopt")
            let adopted = JSAdoptedResource(value: arguments.at(0), onDispose: onDispose)
            let dispose = interpreter.makeBuiltin("", 0, capturing: adopted) { adopted, interpreter, _ in
                try interpreter.call(adopted.onDispose, this: .undefined, [adopted.value])
            }
            stack.scope.resources.append(.init(value: .undefined, method: .object(dispose), kind: kind))
            return adopted.value
        }
        method(prototype, "defer", 1) { interpreter, this, arguments, _ in
            let stack = try pendingStack(this)
            let onDispose = try interpreter.requireCallable(arguments.at(0), "\(name).prototype.defer")
            stack.scope.resources.append(.init(value: .undefined, method: onDispose, kind: kind))
            return .undefined
        }
        method(prototype, "move", 0) { interpreter, this, _, _ in
            let stack = try pendingStack(this)
            let object = interpreter.makeObject(prototype: prototype)
            object.disposableStack = JSDisposableStack(isAsync: isAsync, scope: stack.scope)
            stack.scope = JSScope(parent: nil)
            stack.isDisposed = true
            return .object(object)
        }
        let disposed = getter(prototype, "disposed") { _, this, _, _ in .boolean(try stack(this).isDisposed) }
        prototype.defineOwn(
            "disposed",
            JSProperty(slot: .accessor(getter: disposed, setter: nil), writable: false, enumerable: false)
        )

        let dispose: JSObject
        if isAsync {
            dispose = method(prototype, "disposeAsync", 0) { interpreter, this, _, _ in
                let promise = interpreter.makePromise()
                do {
                    let stack = try stack(this)
                    if stack.isDisposed {
                        try interpreter.fulfillPromise(promise, value: .undefined)
                    } else {
                        stack.isDisposed = true
                        try interpreter.advance(JSAsyncStackDisposal(scope: stack.scope, promise: promise))
                    }
                } catch {
                    guard let reason = interpreter.catchValue(for: error) else { throw error }
                    try interpreter.rejectPromise(promise, reason: reason)
                }
                return .object(promise)
            }
        } else {
            dispose = method(prototype, "dispose", 0) { interpreter, this, _, _ in
                let stack = try stack(this)
                guard !stack.isDisposed else { return .undefined }
                stack.isDisposed = true
                _ = try interpreter.disposeResources(in: stack.scope, after: .success(.normal(nil)))
                return .undefined
            }
        }
        let symbol = isAsync ? symbols.asyncDispose : symbols.dispose
        prototype.defineOwn(.symbol(symbol), .hidden(.object(dispose)))
    }

    /// Runs disposal methods up to the next await, then settles the promise once none is left.
    private func advance(_ disposal: JSAsyncStackDisposal, resumed: Result<JSValue, Error>? = nil) throws {
        let awaited = disposal.steps.next(
            in: disposal.scope,
            using: self,
            pending: &disposal.pending,
            resumed: resumed
        )
        if let awaited {
            let settled: JSObject
            do {
                settled = try promiseResolve(awaited)
            } catch {
                guard catchValue(for: error) != nil else { throw error }
                return try advance(disposal, resumed: .failure(error))
            }
            let onFulfilled = makeBuiltin("", 1, capturing: disposal) { disposal, interpreter, arguments in
                try interpreter.advance(disposal, resumed: .success(arguments.at(0)))
                return .undefined
            }
            let onRejected = makeBuiltin("", 1, capturing: disposal) { disposal, interpreter, arguments in
                try interpreter.advance(disposal, resumed: .failure(JSThrow(value: arguments.at(0))))
                return .undefined
            }
            return try performPromiseThen(
                settled,
                onFulfilled: .object(onFulfilled),
                onRejected: .object(onRejected),
                capability: nil
            )
        }
        switch disposal.pending {
        case .success:
            try fulfillPromise(disposal.promise, value: .undefined)
        case .failure(let error):
            guard let reason = catchValue(for: error) else { throw error }
            try rejectPromise(disposal.promise, reason: reason)
        }
    }
}
