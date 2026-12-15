import Foundation

/// The internal slots and reactions retained by a Promise object.
final class JSPromise {
    enum State {
        case pending
        case fulfilled
        case rejected
    }

    var state: State = .pending
    var result: JSValue = .undefined
    var fulfillReactions: [JSPromiseReaction] = []
    var rejectReactions: [JSPromiseReaction] = []

    func releaseReferences() {
        fulfillReactions = []
        rejectReactions = []
    }
}

final class JSPromiseCapability {
    let promise: JSObject
    let resolve: JSObject
    let reject: JSObject

    init(promise: JSObject, resolve: JSObject, reject: JSObject) {
        self.promise = promise
        self.resolve = resolve
        self.reject = reject
    }
}

final class JSPromiseReaction {
    enum Kind {
        case fulfill
        case reject
    }

    let kind: Kind
    let handler: JSValue?
    let capability: JSPromiseCapability

    init(kind: Kind, handler: JSValue?, capability: JSPromiseCapability) {
        self.kind = kind
        self.handler = handler
        self.capability = capability
    }
}

private final class JSPromiseResolvingFunctions {
    var alreadyResolved = false
    let promise: JSObject

    init(promise: JSObject) { self.promise = promise }
}

enum JSJob {
    case callback(JSObject, JSValue, [JSValue])
    case promiseReaction(JSPromiseReaction, JSValue)
    case promiseResolveThenable(JSObject, JSObject, JSObject)
}

extension JSInterpreter {
    func run(_ job: JSJob) throws {
        switch job {
        case .callback(let callback, let receiver, let arguments):
            _ = try invoke(callback, this: receiver, arguments)
        case .promiseReaction(let reaction, let argument):
            try runPromiseReaction(reaction, argument: argument)
        case .promiseResolveThenable(let promise, let thenable, let then):
            try runPromiseResolveThenableJob(promise, thenable: thenable, then: then)
        }
    }

    // MARK: Promise construction and settlement

    func makePromise(prototype: JSObject? = nil) -> JSObject {
        let promise = makeObject(prototype: prototype ?? promisePrototype, kind: .promise)
        promise.promise = JSPromise()
        return promise
    }

    func requirePromise(_ value: JSValue, _ operation: String) throws -> JSObject {
        guard case .object(let promise) = value, promise.kind == .promise, promise.promise != nil else {
            throw JSError.type("(operation) requires a Promise")
        }
        return promise
    }

    func newPromiseCapability(prototype: JSObject? = nil) -> JSPromiseCapability {
        let promise = makePromise(prototype: prototype)
        let functions = JSPromiseResolvingFunctions(promise: promise)
        let resolve = makeBuiltin("", 1) { interpreter, _, arguments, _ in
            guard !functions.alreadyResolved else { return .undefined }
            functions.alreadyResolved = true
            try interpreter.resolvePromise(promise, with: arguments.at(0))
            return .undefined
        }
        let reject = makeBuiltin("", 1) { interpreter, _, arguments, _ in
            guard !functions.alreadyResolved else { return .undefined }
            functions.alreadyResolved = true
            try interpreter.rejectPromise(promise, reason: arguments.at(0))
            return .undefined
        }
        return JSPromiseCapability(promise: promise, resolve: resolve, reject: reject)
    }

    func resolvePromise(_ promise: JSObject, with resolution: JSValue) throws {
        guard let slots = promise.promise, slots.state == .pending else { return }
        if case .object(let object) = resolution, object === promise {
            try rejectPromise(promise, reason: .object(makeError("TypeError", "cannot resolve a Promise with itself")))
            return
        }
        guard case .object(let thenable) = resolution else {
            try fulfillPromise(promise, value: resolution)
            return
        }
        let then: JSValue
        do {
            then = try get(thenable, "then")
        } catch {
            try rejectPromise(promise, reason: exceptionValue(for: error))
            return
        }
        guard case .object(let callable) = then, callable.callable != nil else {
            try fulfillPromise(promise, value: resolution)
            return
        }
        try enqueuePromiseResolveThenable(promise, thenable: thenable, then: callable)
    }

    func fulfillPromise(_ promise: JSObject, value: JSValue) throws {
        guard let slots = promise.promise, slots.state == .pending else { return }
        slots.state = .fulfilled
        slots.result = value
        let reactions = slots.fulfillReactions
        slots.fulfillReactions = []
        slots.rejectReactions = []
        for reaction in reactions { try enqueuePromiseReaction(reaction, argument: value) }
    }

    func rejectPromise(_ promise: JSObject, reason: JSValue) throws {
        guard let slots = promise.promise, slots.state == .pending else { return }
        slots.state = .rejected
        slots.result = reason
        let reactions = slots.rejectReactions
        slots.fulfillReactions = []
        slots.rejectReactions = []
        for reaction in reactions { try enqueuePromiseReaction(reaction, argument: reason) }
    }

    func performPromiseThen(_ promise: JSObject, onFulfilled: JSValue, onRejected: JSValue) throws -> JSObject {
        let slots = try requirePromise(.object(promise), "Promise.prototype.then").promise!
        let capability = newPromiseCapability()
        let fulfillReaction = JSPromiseReaction(
            kind: .fulfill, handler: JSInterpreter.isCallable(onFulfilled) ? onFulfilled : nil,
            capability: capability)
        let rejectReaction = JSPromiseReaction(
            kind: .reject, handler: JSInterpreter.isCallable(onRejected) ? onRejected : nil,
            capability: capability)
        switch slots.state {
        case .pending:
            slots.fulfillReactions.append(fulfillReaction)
            slots.rejectReactions.append(rejectReaction)
        case .fulfilled:
            try enqueuePromiseReaction(fulfillReaction, argument: slots.result)
        case .rejected:
            try enqueuePromiseReaction(rejectReaction, argument: slots.result)
        }
        return capability.promise
    }

    private func runPromiseReaction(_ reaction: JSPromiseReaction, argument: JSValue) throws {
        guard let handler = reaction.handler else {
            switch reaction.kind {
            case .fulfill: try resolvePromise(reaction.capability.promise, with: argument)
            case .reject: try rejectPromise(reaction.capability.promise, reason: argument)
            }
            return
        }
        do {
            try resolvePromise(reaction.capability.promise, with: call(handler, this: .undefined, [argument]))
        } catch {
            try rejectPromise(reaction.capability.promise, reason: exceptionValue(for: error))
        }
    }

    private func runPromiseResolveThenableJob(_ promise: JSObject, thenable: JSObject, then: JSObject) throws {
        let resolvingFunctions = JSPromiseResolvingFunctions(promise: promise)
        let resolve = makeBuiltin("", 1) { interpreter, _, arguments, _ in
            guard !resolvingFunctions.alreadyResolved else { return .undefined }
            resolvingFunctions.alreadyResolved = true
            try interpreter.resolvePromise(promise, with: arguments.at(0))
            return .undefined
        }
        let reject = makeBuiltin("", 1) { interpreter, _, arguments, _ in
            guard !resolvingFunctions.alreadyResolved else { return .undefined }
            resolvingFunctions.alreadyResolved = true
            try interpreter.rejectPromise(promise, reason: arguments.at(0))
            return .undefined
        }
        do {
            _ = try call(.object(then), this: .object(thenable), [.object(resolve), .object(reject)])
        } catch {
            guard !resolvingFunctions.alreadyResolved else { return }
            resolvingFunctions.alreadyResolved = true
            try rejectPromise(promise, reason: exceptionValue(for: error))
        }
    }

    private func exceptionValue(for error: Error) -> JSValue {
        if let thrown = error as? JSThrow { return thrown.value }
        guard let error = hostError(for: error) as? JSError else {
            return .object(makeError("Error", String(describing: error)))
        }
        let name: String
        let message: String
        switch error {
        case .syntax(let detail): (name, message) = ("SyntaxError", detail)
        case .reference(let detail): (name, message) = ("ReferenceError", detail)
        case .type(let detail): (name, message) = ("TypeError", detail)
        case .range(let detail): (name, message) = ("RangeError", detail)
        case .budgetExceeded(let detail), .host(let detail): (name, message) = ("Error", detail)
        }
        return .object(makeError(name, message))
    }

    // MARK: Intrinsics

    func installPromise() {
        let promise = constructor("Promise", 1, prototype: promisePrototype) { interpreter, _, arguments, newTarget in
            guard let newTarget else { throw JSError.type("Promise must be called with new") }
            let executor = try interpreter.requireCallable(arguments.at(0), "Promise executor")
            let capability = interpreter.newPromiseCapability(
                prototype: try interpreter.prototype(forNew: newTarget, default: interpreter.promisePrototype))
            do {
                _ = try interpreter.call(executor, this: .undefined, [.object(capability.resolve), .object(capability.reject)])
            } catch {
                _ = try interpreter.call(
                    .object(capability.reject), this: .undefined, [interpreter.exceptionValue(for: error)])
            }
            return .object(capability.promise)
        }
        promiseConstructor = promise

        method(promise, "resolve", 1) { interpreter, _, arguments, _ in
            if case .object(let value) = arguments.at(0), value.kind == .promise,
                case .object(let constructor) = try interpreter.get(value, "constructor"), constructor === promise
            {
                return .object(value)
            }
            let capability = interpreter.newPromiseCapability()
            try interpreter.resolvePromise(capability.promise, with: arguments.at(0))
            return .object(capability.promise)
        }
        method(promise, "reject", 1) { interpreter, _, arguments, _ in
            let capability = interpreter.newPromiseCapability()
            try interpreter.rejectPromise(capability.promise, reason: arguments.at(0))
            return .object(capability.promise)
        }

        method(promisePrototype, "then", 2) { interpreter, this, arguments, _ in
            .object(try interpreter.performPromiseThen(
                try interpreter.requirePromise(this, "Promise.prototype.then"),
                onFulfilled: arguments.at(0), onRejected: arguments.at(1)))
        }
        method(promisePrototype, "catch", 1) { interpreter, this, arguments, _ in
            .object(try interpreter.performPromiseThen(
                try interpreter.requirePromise(this, "Promise.prototype.catch"),
                onFulfilled: .undefined, onRejected: arguments.at(0)))
        }
        method(promisePrototype, "finally", 1) { interpreter, this, arguments, _ in
            let promise = try interpreter.requirePromise(this, "Promise.prototype.finally")
            guard JSInterpreter.isCallable(arguments.at(0)) else {
                return .object(try interpreter.performPromiseThen(promise, onFulfilled: arguments.at(0), onRejected: arguments.at(0)))
            }
            let onFinally = arguments.at(0)
            let fulfill = interpreter.makeBuiltin("", 0) { interpreter, _, arguments, _ in
                let value = arguments.at(0)
                let result = try interpreter.call(onFinally, this: .undefined, [])
                let settled = try interpreter.promiseResolve(result)
                let forward = interpreter.makeBuiltin("", 0) { _, _, _, _ in value }
                return .object(try interpreter.performPromiseThen(settled, onFulfilled: .object(forward), onRejected: .undefined))
            }
            let reject = interpreter.makeBuiltin("", 0) { interpreter, _, arguments, _ in
                let reason = arguments.at(0)
                let result = try interpreter.call(onFinally, this: .undefined, [])
                let settled = try interpreter.promiseResolve(result)
                let forward = interpreter.makeBuiltin("", 0) { _, _, _, _ in throw JSThrow(value: reason) }
                return .object(try interpreter.performPromiseThen(settled, onFulfilled: .object(forward), onRejected: .undefined))
            }
            return .object(try interpreter.performPromiseThen(promise, onFulfilled: .object(fulfill), onRejected: .object(reject)))
        }
    }

    private func promiseResolve(_ value: JSValue) throws -> JSObject {
        if case .object(let promise) = value, promise.kind == .promise { return promise }
        let capability = newPromiseCapability()
        try resolvePromise(capability.promise, with: value)
        return capability.promise
    }
}
