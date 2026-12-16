import Foundation

/// The internal slots and reactions retained by a Promise object.
final class JSPromise {
    enum State: Equatable {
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
}

private struct JSPromiseResolvers {
    let state: JSPromiseResolvingFunctions
    let resolve: JSObject
    let reject: JSObject
}

private enum JSPromiseCombinator {
    case all
    case allSettled
    case race
    case any
}

private final class JSPromiseCombinatorState {
    let capability: JSPromiseCapability
    var values: [JSValue] = []
    var remaining = 1

    init(capability: JSPromiseCapability) {
        self.capability = capability
    }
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

    func requirePromise(_ value: JSValue, _ operation: String) throws -> (object: JSObject, slots: JSPromise) {
        guard case .object(let promise) = value, promise.kind == .promise, let slots = promise.promise else {
            throw JSError.type("\(operation) requires a Promise")
        }
        return (promise, slots)
    }

    func newPromiseCapability(prototype: JSObject? = nil) -> JSPromiseCapability {
        let promise = makePromise(prototype: prototype)
        let resolvers = makePromiseResolvers(for: promise)
        return JSPromiseCapability(promise: promise, resolve: resolvers.resolve, reject: resolvers.reject)
    }

    private func makePromiseResolvers(for promise: JSObject) -> JSPromiseResolvers {
        let state = JSPromiseResolvingFunctions()
        let resolve = makeBuiltin("", 1) { interpreter, _, arguments, _ in
            guard !state.alreadyResolved else { return .undefined }
            state.alreadyResolved = true
            try interpreter.resolvePromise(promise, with: arguments.at(0))
            return .undefined
        }
        let reject = makeBuiltin("", 1) { interpreter, _, arguments, _ in
            guard !state.alreadyResolved else { return .undefined }
            state.alreadyResolved = true
            try interpreter.rejectPromise(promise, reason: arguments.at(0))
            return .undefined
        }
        return JSPromiseResolvers(state: state, resolve: resolve, reject: reject)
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
            guard let reason = catchValue(for: error) else { throw error }
            try rejectPromise(promise, reason: reason)
            return
        }
        guard case .object(let callable) = then, callable.callable != nil else {
            try fulfillPromise(promise, value: resolution)
            return
        }
        try enqueuePromiseResolveThenable(promise, thenable: thenable, then: callable)
    }

    func fulfillPromise(_ promise: JSObject, value: JSValue) throws {
        try settlePromise(promise, as: .fulfilled, with: value)
    }

    func rejectPromise(_ promise: JSObject, reason: JSValue) throws {
        try settlePromise(promise, as: .rejected, with: reason)
    }

    private func settlePromise(_ promise: JSObject, as state: JSPromise.State, with result: JSValue) throws {
        guard let slots = promise.promise, slots.state == .pending else { return }
        slots.state = state
        slots.result = result
        let reactions = state == .fulfilled ? slots.fulfillReactions : slots.rejectReactions
        slots.fulfillReactions = []
        slots.rejectReactions = []
        for reaction in reactions { try enqueuePromiseReaction(reaction, argument: result) }
    }

    func performPromiseThen(_ promise: JSObject, onFulfilled: JSValue, onRejected: JSValue) throws -> JSObject {
        let slots = try requirePromise(.object(promise), "Promise.prototype.then").slots
        if slots.state == .pending, slots.fulfillReactions.count >= limits.maximumQueuedJobs {
            throw JSError.budgetExceeded("maximumQueuedJobs reached")
        }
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
            guard let reason = catchValue(for: error) else { throw error }
            try rejectPromise(reaction.capability.promise, reason: reason)
        }
    }

    private func runPromiseResolveThenableJob(_ promise: JSObject, thenable: JSObject, then: JSObject) throws {
        let resolvers = makePromiseResolvers(for: promise)
        do {
            _ = try call(.object(then), this: .object(thenable), [.object(resolvers.resolve), .object(resolvers.reject)])
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            guard !resolvers.state.alreadyResolved else { return }
            resolvers.state.alreadyResolved = true
            try rejectPromise(promise, reason: reason)
        }
    }

    private func makeFinallyHandler(_ onFinally: JSValue, forwardsRejection: Bool) -> JSObject {
        makeBuiltin("", 0) { interpreter, _, arguments, _ in
            let preserved = arguments.at(0)
            let result = try interpreter.call(onFinally, this: .undefined, [])
            let settled = try interpreter.promiseResolve(result)
            let forward = interpreter.makeBuiltin("", 0) { _, _, _, _ in
                if forwardsRejection { throw JSThrow(value: preserved) }
                return preserved
            }
            return .object(try interpreter.performPromiseThen(
                settled, onFulfilled: .object(forward), onRejected: .undefined))
        }
    }

    private func settleCombinator(_ state: JSPromiseCombinatorState) throws {
        try fulfillPromise(state.capability.promise, value: .object(makeArray(state.values)))
    }

    private func combinatorHandler(
        _ kind: JSPromiseCombinator, state: JSPromiseCombinatorState, index: Int, fulfilled: Bool
    ) -> JSObject {
        makeBuiltin("", 1) { interpreter, _, arguments, _ in
            let value = arguments.at(0)
            switch kind {
            case .race:
                if fulfilled {
                    try interpreter.resolvePromise(state.capability.promise, with: value)
                } else {
                    try interpreter.rejectPromise(state.capability.promise, reason: value)
                }
            case .all:
                guard fulfilled else {
                    try interpreter.rejectPromise(state.capability.promise, reason: value)
                    return .undefined
                }
                state.values[index] = value
                state.remaining -= 1
                if state.remaining == 0 { try interpreter.settleCombinator(state) }
            case .allSettled:
                let result = interpreter.makeObject()
                try interpreter.createDataProperty(
                    result, "status", .string(fulfilled ? "fulfilled" : "rejected"))
                try interpreter.createDataProperty(result, fulfilled ? "value" : "reason", value)
                state.values[index] = .object(result)
                state.remaining -= 1
                if state.remaining == 0 { try interpreter.settleCombinator(state) }
            case .any:
                if fulfilled {
                    try interpreter.resolvePromise(state.capability.promise, with: value)
                    return .undefined
                }
                state.values[index] = value
                state.remaining -= 1
                if state.remaining == 0 {
                    try interpreter.rejectPromise(
                        state.capability.promise,
                        reason: .object(interpreter.makeAggregateError(state.values)))
                }
            }
            return .undefined
        }
    }

    private func performPromiseCombinator(_ kind: JSPromiseCombinator, input: JSValue) throws -> JSObject {
        let capability = newPromiseCapability()
        let state = JSPromiseCombinatorState(capability: capability)
        do {
            let iterator = try getIterator(input)
            var index = 0
            while let value = try iteratorStep(iterator) {
                try closingOnThrow(iterator) {
                    switch kind {
                    case .all, .allSettled, .any:
                        state.values.append(.undefined)
                        state.remaining += 1
                    case .race:
                        break
                    }
                    let promise = try promiseResolve(value)
                    let fulfill = combinatorHandler(kind, state: state, index: index, fulfilled: true)
                    let reject = combinatorHandler(kind, state: state, index: index, fulfilled: false)
                    _ = try performPromiseThen(promise, onFulfilled: .object(fulfill), onRejected: .object(reject))
                    index += 1
                }
            }
            switch kind {
            case .all, .allSettled:
                state.remaining -= 1
                if state.remaining == 0 { try settleCombinator(state) }
            case .any:
                state.remaining -= 1
                if state.remaining == 0 {
                    try rejectPromise(capability.promise, reason: .object(makeAggregateError(state.values)))
                }
            case .race:
                break
            }
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            try rejectPromise(capability.promise, reason: reason)
        }
        return capability.promise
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
                guard let reason = interpreter.catchValue(for: error) else { throw error }
                _ = try interpreter.call(
                    .object(capability.reject), this: .undefined, [reason])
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
        method(promise, "all", 1) { interpreter, _, arguments, _ in
            .object(try interpreter.performPromiseCombinator(.all, input: arguments.at(0)))
        }
        method(promise, "allSettled", 1) { interpreter, _, arguments, _ in
            .object(try interpreter.performPromiseCombinator(.allSettled, input: arguments.at(0)))
        }
        method(promise, "race", 1) { interpreter, _, arguments, _ in
            .object(try interpreter.performPromiseCombinator(.race, input: arguments.at(0)))
        }
        method(promise, "any", 1) { interpreter, _, arguments, _ in
            .object(try interpreter.performPromiseCombinator(.any, input: arguments.at(0)))
        }

        defineTag(promisePrototype, "Promise")
        method(promisePrototype, "then", 2) { interpreter, this, arguments, _ in
            let record = try interpreter.requirePromise(this, "Promise.prototype.then")
            return .object(try interpreter.performPromiseThen(
                record.object,
                onFulfilled: arguments.at(0), onRejected: arguments.at(1)))
        }
        method(promisePrototype, "catch", 1) { interpreter, this, arguments, _ in
            let record = try interpreter.requirePromise(this, "Promise.prototype.catch")
            return .object(try interpreter.performPromiseThen(
                record.object,
                onFulfilled: .undefined, onRejected: arguments.at(0)))
        }
        method(promisePrototype, "finally", 1) { interpreter, this, arguments, _ in
            let promise = try interpreter.requirePromise(this, "Promise.prototype.finally").object
            guard JSInterpreter.isCallable(arguments.at(0)) else {
                return .object(try interpreter.performPromiseThen(promise, onFulfilled: arguments.at(0), onRejected: arguments.at(0)))
            }
            let onFinally = arguments.at(0)
            let fulfill = interpreter.makeFinallyHandler(onFinally, forwardsRejection: false)
            let reject = interpreter.makeFinallyHandler(onFinally, forwardsRejection: true)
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
