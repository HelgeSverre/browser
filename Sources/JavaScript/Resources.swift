/// A resource captures its method at initialization, before its binding leaves the TDZ.
struct JSDisposableResource {
    enum Kind { case sync, async, asyncFromSync }
    let value: JSValue
    let method: JSValue?
    let kind: Kind
}

extension JSInterpreter {
    func addDisposableResource(_ value: JSValue, kind: JSVariableKind, in scope: JSScope) throws {
        let isAsync = kind == .awaitUsing
        if Self.isNullish(value) {
            if isAsync { scope.resources.append(.init(value: .undefined, method: nil, kind: .async)) }
            return
        }
        let (method, hint) = try disposalMethod(of: value, isAsync: isAsync)
        scope.resources.append(.init(value: value, method: method, kind: hint))
    }

    /// The method that disposes of a value, which is not null or undefined.
    func disposalMethod(of value: JSValue, isAsync: Bool) throws -> (JSValue, JSDisposableResource.Kind) {
        guard case .object(let object) = value else { throw JSError.type("a resource must be an object") }
        var method = isAsync ? try get(object, .symbol(symbols.asyncDispose)) : .undefined
        var hint: JSDisposableResource.Kind = .async
        if Self.isNullish(method) {
            method = try get(object, .symbol(symbols.dispose))
            hint = isAsync ? .asyncFromSync : .sync
        }
        guard Self.isCallable(method) else {
            throw JSError.type("a resource needs a callable disposal method")
        }
        return (method, hint)
    }

    func makeSuppressedError(
        _ error: JSValue,
        _ suppressed: JSValue,
        prototype: JSObject? = nil,
        message: String? = nil
    ) -> JSObject {
        let object = makeObject(
            prototype: prototype ?? nativeErrorPrototypes["SuppressedError"],
            kind: .error
        )
        object.nativeError = .suppressed
        if let message { object.defineOwn("message", .hidden(.string(message))) }
        object.defineOwn("error", .hidden(error))
        object.defineOwn("suppressed", .hidden(suppressed))
        captureStack(on: object, name: "SuppressedError")
        return object
    }

    func disposeResources(in scope: JSScope, after result: Result<JSCompletion, Error>) throws -> JSCompletion
    {
        guard !scope.resources.isEmpty else { return try result.get() }
        var pending = result
        var disposal = JSResourceDisposal()
        if disposal.next(in: scope, using: self, pending: &pending) != nil {
            throw JSError.syntax("await using requires async execution")
        }
        return try pending.get()
    }
}

/// DisposeResources. The frame holds the pending completion and the scope holds
/// unprocessed resources, keeping both visible to cycle collection across an await.
struct JSResourceDisposal {
    private var needsAwait = false
    private var hasAwaited = false

    mutating func next(
        in scope: JSScope,
        using interpreter: JSInterpreter,
        pending: inout Result<JSCompletion, Error>,
        resumed: Result<JSValue, Error>? = nil
    ) -> JSValue? {
        if case .failure(let error) = pending, !(error is JSGeneratorReturn),
            interpreter.catchValue(for: error) == nil
        {
            // Host failures and exhausted execution budgets cannot run more script.
            scope.resources.removeAll()
            return nil
        }
        func record(_ error: Error) -> Bool {
            guard let thrown = interpreter.catchValue(for: error) else {
                pending = .failure(error)
                scope.resources.removeAll()
                return false
            }
            if case .failure(let prior) = pending, let suppressed = interpreter.catchValue(for: prior) {
                let object = interpreter.makeSuppressedError(thrown, suppressed)
                pending = .failure(JSThrow(value: .object(object)))
            } else {
                pending = .failure(error)
            }
            return true
        }
        if case .failure(let error) = resumed, !record(error) { return nil }
        while let resource = scope.resources.last {
            if resource.kind == .sync, needsAwait, !hasAwaited {
                needsAwait = false
                return .undefined
            }
            scope.resources.removeLast()
            guard let method = resource.method else {
                needsAwait = true
                continue
            }
            do {
                if resource.kind == .asyncFromSync {
                    // Await the wrapper's promise, ignoring the sync method's return value.
                    let promise = interpreter.makePromise()
                    do {
                        _ = try interpreter.call(method, this: resource.value, [])
                        try interpreter.fulfillPromise(promise, value: .undefined)
                    } catch {
                        guard let reason = interpreter.catchValue(for: error) else { throw error }
                        try interpreter.rejectPromise(promise, reason: reason)
                    }
                    hasAwaited = true
                    return .object(promise)
                }
                let result = try interpreter.call(method, this: resource.value, [])
                if resource.kind == .async {
                    hasAwaited = true
                    return result
                }
            } catch {
                if !record(error) { return nil }
            }
        }
        if needsAwait, !hasAwaited {
            needsAwait = false
            return .undefined
        }
        return nil
    }
}
