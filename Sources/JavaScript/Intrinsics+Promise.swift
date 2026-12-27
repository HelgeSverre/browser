import Foundation

/// HostPromiseRejectionTracker records potential rejections synchronously.
/// The host decides when to notify users after reactions have had a chance to run.
package enum JSPromiseRejectionEvent {
    case rejected(JSObject, reason: JSValue)
    case handled(JSObject)
}

/// Buffer potential rejections until a host drains its microtask queue.
/// A weak identity lets the promise die even if the host still needs to
/// report its rejection. The payload is chosen by the host.
package struct JSPendingRejections<Payload> {
    /// The promises, each with its payload at the same place of the other list. Finding one in a list of
    /// its own needs no type at run time that depends on `Payload`.
    private var candidates = JSRejectedPromises()
    private var payloads: [Payload] = []
    private let limit: Int
    package private(set) var overflowed = false

    package init(limit: Int = .max) { self.limit = limit }

    package mutating func track(_ event: JSPromiseRejectionEvent, snapshot: (JSValue) -> Payload) {
        switch event {
        case .rejected(let promise, let reason):
            guard payloads.count < limit else {
                overflowed = true
                return
            }
            candidates.append(promise)
            payloads.append(snapshot(reason))
        case .handled(let promise):
            if let index = candidates.remove(promise) { payloads.remove(at: index) }
        }
    }

    package mutating func drain() -> [Payload] {
        defer {
            candidates.removeAll()
            payloads.removeAll(keepingCapacity: true)
            overflowed = false
        }
        return payloads
    }
}

/// A promise is rejected once, so it is here at most once.
private struct JSRejectedPromises {
    private struct Entry { weak var promise: JSObject? }

    private var entries: [Entry] = []

    mutating func append(_ promise: JSObject) { entries.append(Entry(promise: promise)) }

    /// Removes a promise and returns the place that it had. Most promises are handled right after they
    /// have been rejected, so the search starts with the last one.
    mutating func remove(_ promise: JSObject) -> Int? {
        var index = entries.count
        while index > 0 {
            index -= 1
            guard entries[index].promise === promise else { continue }
            entries.remove(at: index)
            return index
        }
        return nil
    }

    mutating func removeAll() { entries.removeAll(keepingCapacity: true) }
}

/// The internal slots and reactions retained by a Promise object.
final class JSPromise {
    enum State: Equatable {
        case pending
        case fulfilled
        case rejected
    }

    var state: State = .pending
    var isHandled = false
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

/// What a promise does when it settles, apart from settling the promise of a capability.
enum JSReactionHandler {
    /// The result passes on to the capability.
    case none
    case function(JSValue)
    /// An async function goes on. One reaction serves both ways to settle.
    case resume(JSCoroutine)
    /// The value of a synchronous iterator becomes that of an asynchronous one, with one reaction too.
    case unwrap(JSUnwrappedStep)

    /// The handler that a script gives to `then`, which can be any value.
    init(_ value: JSValue) { self = JSInterpreter.isCallable(value) ? .function(value) : .none }
}

/// A result of a synchronous iterator whose value has to settle.
final class JSUnwrappedStep: JSReferenceHolder {
    /// The promise for the result.
    let promise: JSObject
    let isDone: Bool
    /// The iterator to close if the value rejects.
    let iterator: JSIteratorRecord?

    init(promise: JSObject, isDone: Bool, iterator: JSIteratorRecord?) {
        self.promise = promise
        self.isDone = isDone
        self.iterator = iterator
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(promise)
        graph.visit(record: iterator)
    }
}

final class JSPromiseReaction {
    enum Kind {
        case fulfill
        case reject
    }

    let kind: Kind
    let handler: JSReactionHandler
    let capability: JSPromiseCapability?
    /// HTML's HostMakeJobCallback keeps the active script for a built-in handler such as `eval`.
    let referrer: JSDynamicImportReferrer?

    init(
        kind: Kind,
        handler: JSReactionHandler,
        capability: JSPromiseCapability?,
        referrer: JSDynamicImportReferrer?
    ) {
        self.kind = kind
        self.handler = handler
        self.capability = capability
        self.referrer = referrer
    }
}

/// The state a pair of resolving functions shares.
private final class JSPromiseResolvingFunctions: JSReferenceHolder {
    let promise: JSObject
    var alreadyResolved = false

    init(promise: JSObject) { self.promise = promise }

    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(promise) }
}

/// The resolving functions a Promise constructor hands to a capability executor.
private final class JSPromiseCapabilityExecutor: JSReferenceHolder {
    var resolve: JSObject?
    var reject: JSObject?

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(resolve)
        graph.visit(reject)
    }
}

/// What a `finally` reaction keeps: the callback, then the settlement it passes on.
private final class JSPromiseFinally: JSReferenceHolder {
    let value: JSValue
    let forwardsRejection: Bool

    init(_ value: JSValue, forwardsRejection: Bool) {
        self.value = value
        self.forwardsRejection = forwardsRejection
    }

    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(value) }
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

private final class JSPromiseCombinatorState: JSReferenceHolder {
    let capability: JSPromiseCapability
    var values: [JSValue] = []
    var remaining = 1

    init(capability: JSPromiseCapability) {
        self.capability = capability
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        values.claimStorage()
        graph.visit(record: capability)
        for value in values { graph.visit(value) }
    }
}

private final class JSPromiseCombinatorElement {
    var wasCalled = false
}

/// One of the two reactions a combinator attaches to each input promise.
private final class JSPromiseCombinatorHandler: JSReferenceHolder {
    let kind: JSPromiseCombinator
    let state: JSPromiseCombinatorState
    let element: JSPromiseCombinatorElement
    let index: Int
    let fulfilled: Bool

    init(
        kind: JSPromiseCombinator,
        state: JSPromiseCombinatorState,
        element: JSPromiseCombinatorElement,
        index: Int,
        fulfilled: Bool
    ) {
        self.kind = kind
        self.state = state
        self.element = element
        self.index = index
        self.fulfilled = fulfilled
    }

    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(record: state) }
}

enum JSJob {
    case callback(JSObject, JSValue, [JSValue])
    case hostMicrotask(() throws -> Void)
    case promiseReaction(JSPromiseReaction, JSValue)
    /// An async function goes on behind an `await`, or throws the value there.
    case resume(JSCoroutine, JSIteratorOperation, JSValue)
    /// The value of a synchronous iterator has settled, or has rejected with the value.
    case unwrap(JSUnwrappedStep, JSIteratorOperation, JSValue)
    case promiseResolveThenable(JSObject, JSObject, JSObject, JSDynamicImportReferrer?)
}

extension JSInterpreter {
    func run(_ job: JSJob) throws {
        switch job {
        case .callback(let callback, let receiver, let arguments):
            _ = try invoke(callback, this: receiver, arguments)
        case .hostMicrotask(let operation):
            try operation()
        case .promiseReaction(let reaction, let argument):
            try runPromiseReaction(reaction, argument: argument)
        case .resume(let coroutine, let operation, let value):
            try settle(coroutine, operation, value)
        case .unwrap(let step, let operation, let value):
            if operation == .throw {
                if let iterator = step.iterator { try iteratorClose(iterator, afterThrow: true) }
                try rejectPromise(step.promise, reason: value)
            } else {
                try resolvePromise(step.promise, with: iteratorResult(value, done: step.isDone))
            }
        case .promiseResolveThenable(let promise, let thenable, let then, let referrer):
            let saved = beginCode(strict: strict, referrer: referrer)
            defer { endCode(saved) }
            try runPromiseResolveThenableJob(promise, thenable: thenable, then: then)
        }
    }

    // MARK: Promise construction and settlement

    func makePromise(prototype: JSObject? = nil) -> JSObject {
        let promise = makeObject(prototype: prototype ?? promisePrototype, kind: .promise)
        promise.promise = JSPromise()
        return promise
    }

    func requirePromise(_ value: JSValue, _ operation: String) throws -> (object: JSObject, slots: JSPromise)
    {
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

    /// `NewPromiseCapability` for a constructor selected by a static Promise method.
    func newPromiseCapability(_ constructor: JSValue) throws -> JSPromiseCapability {
        guard case .object(let object) = constructor, JSInterpreter.isConstructor(object) else {
            throw JSError.type("Promise constructor is not a constructor")
        }
        let functions = JSPromiseCapabilityExecutor()
        let executor = makeBuiltin("", 2, capturing: functions) { functions, _, arguments in
            guard functions.resolve == nil, functions.reject == nil else {
                throw JSError.type("Promise capability executor called more than once")
            }
            guard case .object(let resolved) = arguments.at(0), resolved.isCallable,
                case .object(let rejected) = arguments.at(1), rejected.isCallable
            else {
                throw JSError.type("Promise capability executor requires callable resolving functions")
            }
            functions.resolve = resolved
            functions.reject = rejected
            return .undefined
        }
        guard case .object(let promise) = try construct(object, [.object(executor)]),
            let resolve = functions.resolve,
            let reject = functions.reject
        else {
            throw JSError.type("Promise constructor did not provide resolving functions")
        }
        return JSPromiseCapability(promise: promise, resolve: resolve, reject: reject)
    }

    private func makePromiseResolvers(for promise: JSObject) -> JSPromiseResolvers {
        let state = JSPromiseResolvingFunctions(promise: promise)
        let resolve = makeBuiltin("", 1, capturing: state) { state, interpreter, arguments in
            guard !state.alreadyResolved else { return .undefined }
            state.alreadyResolved = true
            try interpreter.resolvePromise(state.promise, with: arguments.at(0))
            return .undefined
        }
        let reject = makeBuiltin("", 1, capturing: state) { state, interpreter, arguments in
            guard !state.alreadyResolved else { return .undefined }
            state.alreadyResolved = true
            try interpreter.rejectPromise(state.promise, reason: arguments.at(0))
            return .undefined
        }
        return JSPromiseResolvers(state: state, resolve: resolve, reject: reject)
    }

    func resolvePromise(_ promise: JSObject, with resolution: JSValue) throws {
        guard let slots = promise.promise, slots.state == .pending else { return }
        if case .object(let object) = resolution, object === promise {
            try rejectPromise(
                promise,
                reason: .object(makeError("TypeError", "cannot resolve a Promise with itself"))
            )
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
        guard case .object(let callable) = then, callable.isCallable else {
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
        if state == .rejected && !slots.isHandled {
            promiseRejectionTracker?(.rejected(promise, reason: result))
        }
        for reaction in reactions {
            switch reaction.handler {
            case .resume, .unwrap:
                try enqueue(reaction.handler, state == .fulfilled ? .next : .throw, result)
            default: try enqueuePromiseReaction(reaction, argument: result)
            }
        }
    }

    func performPromiseThen(_ promise: JSObject, onFulfilled: JSValue, onRejected: JSValue) throws -> JSObject
    {
        let capability = newPromiseCapability()
        try performPromiseThen(
            promise,
            onFulfilled: onFulfilled,
            onRejected: onRejected,
            capability: capability
        )
        return capability.promise
    }

    /// Internal observers can omit the result capability. Handler failures then reach the checkpoint.
    func performPromiseThen(
        _ promise: JSObject,
        onFulfilled: JSValue,
        onRejected: JSValue,
        capability: JSPromiseCapability?
    ) throws {
        let slots = try requirePromise(.object(promise), "Promise.prototype.then").slots
        if slots.state == .pending, slots.fulfillReactions.count >= limits.maximumQueuedJobs {
            throw JSError.budgetExceeded("maximumQueuedJobs reached")
        }
        let referrer = activeReferrer
        let fulfillReaction = JSPromiseReaction(
            kind: .fulfill,
            handler: JSReactionHandler(onFulfilled),
            capability: capability,
            referrer: referrer
        )
        let rejectReaction = JSPromiseReaction(
            kind: .reject,
            handler: JSReactionHandler(onRejected),
            capability: capability,
            referrer: referrer
        )
        switch slots.state {
        case .pending:
            slots.fulfillReactions.append(fulfillReaction)
            slots.rejectReactions.append(rejectReaction)
        case .fulfilled:
            try enqueuePromiseReaction(fulfillReaction, argument: slots.result)
        case .rejected:
            try enqueuePromiseReaction(rejectReaction, argument: slots.result)
            if !slots.isHandled { promiseRejectionTracker?(.handled(promise)) }
        }
        slots.isHandled = true
    }

    /// Makes an async function go on when `value` has settled. That takes one job, unless `value` is an
    /// object with a `then` of its own.
    func resume(_ coroutine: JSCoroutine, when value: JSValue) throws {
        try react(to: value, .resume(coroutine))
    }

    /// Runs a handler that one reaction carries out for both ways in which `value` can settle.
    func react(to value: JSValue, _ handler: JSReactionHandler) throws {
        guard case .object = value else { return try enqueue(handler, .next, value) }
        let promise = try promiseResolve(value)
        let slots = try requirePromise(.object(promise), "await").slots
        switch slots.state {
        case .pending:
            guard slots.fulfillReactions.count < limits.maximumQueuedJobs else {
                throw JSError.budgetExceeded("maximumQueuedJobs reached")
            }
            let reaction = JSPromiseReaction(
                kind: .fulfill,
                handler: handler,
                capability: nil,
                referrer: nil
            )
            slots.fulfillReactions.append(reaction)
            slots.rejectReactions.append(reaction)
        case .fulfilled: try enqueue(handler, .next, slots.result)
        case .rejected:
            try enqueue(handler, .throw, slots.result)
            if !slots.isHandled { promiseRejectionTracker?(.handled(promise)) }
        }
        slots.isHandled = true
    }

    private func runPromiseReaction(_ reaction: JSPromiseReaction, argument: JSValue) throws {
        let target = reaction.capability?.promise
        guard case .function(let handler) = reaction.handler else {
            guard let target else { return }
            switch reaction.kind {
            case .fulfill: try resolvePromise(target, with: argument)
            case .reject: try rejectPromise(target, reason: argument)
            }
            return
        }
        let saved = beginCode(strict: strict, referrer: reaction.referrer)
        defer { endCode(saved) }
        do {
            let value = try call(handler, this: .undefined, [argument])
            if let target { try resolvePromise(target, with: value) }
        } catch {
            guard let target, let reason = catchValue(for: error) else { throw error }
            try rejectPromise(target, reason: reason)
        }
    }

    private func runPromiseResolveThenableJob(_ promise: JSObject, thenable: JSObject, then: JSObject) throws
    {
        let resolvers = makePromiseResolvers(for: promise)
        do {
            _ = try call(
                .object(then),
                this: .object(thenable),
                [.object(resolvers.resolve), .object(resolvers.reject)]
            )
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            guard !resolvers.state.alreadyResolved else { return }
            resolvers.state.alreadyResolved = true
            try rejectPromise(promise, reason: reason)
        }
    }

    private func makeFinallyHandler(_ onFinally: JSValue, forwardsRejection: Bool) -> JSObject {
        let callback = JSPromiseFinally(onFinally, forwardsRejection: forwardsRejection)
        return makeBuiltin("", 0, capturing: callback) { callback, interpreter, arguments in
            let result = try interpreter.call(callback.value, this: .undefined, [])
            let settled = try interpreter.promiseResolve(result)
            let settlement = JSPromiseFinally(arguments.at(0), forwardsRejection: callback.forwardsRejection)
            let forward = interpreter.makeBuiltin("", 0, capturing: settlement) { settlement, _, _ in
                if settlement.forwardsRejection { throw JSThrow(value: settlement.value) }
                return settlement.value
            }
            return .object(
                try interpreter.performPromiseThen(
                    settled,
                    onFulfilled: .object(forward),
                    onRejected: .undefined
                )
            )
        }
    }

    private func callResolver(_ resolver: JSObject, with value: JSValue) throws {
        _ = try call(.object(resolver), this: .undefined, [value])
    }

    private func settleCombinator(_ state: JSPromiseCombinatorState) throws {
        try callResolver(state.capability.resolve, with: .object(makeArray(state.values)))
    }

    private func combinatorHandler(
        _ kind: JSPromiseCombinator,
        state: JSPromiseCombinatorState,
        element: JSPromiseCombinatorElement,
        index: Int,
        fulfilled: Bool
    ) -> JSObject {
        let handler = JSPromiseCombinatorHandler(
            kind: kind,
            state: state,
            element: element,
            index: index,
            fulfilled: fulfilled
        )
        return makeBuiltin("", 1, capturing: handler) { handler, interpreter, arguments in
            let (state, element, index, fulfilled) = (
                handler.state, handler.element, handler.index, handler.fulfilled
            )
            let value = arguments.at(0)
            switch handler.kind {
            case .race:
                if fulfilled {
                    try interpreter.callResolver(state.capability.resolve, with: value)
                } else {
                    try interpreter.callResolver(state.capability.reject, with: value)
                }
            case .all:
                guard fulfilled else {
                    try interpreter.callResolver(state.capability.reject, with: value)
                    return .undefined
                }
                guard !element.wasCalled else { return .undefined }
                element.wasCalled = true
                state.values[index] = value
                state.remaining -= 1
                if state.remaining == 0 { try interpreter.settleCombinator(state) }
            case .allSettled:
                guard !element.wasCalled else { return .undefined }
                element.wasCalled = true
                let result = interpreter.makeObject()
                try interpreter.createDataProperty(
                    result,
                    "status",
                    .string(fulfilled ? "fulfilled" : "rejected")
                )
                try interpreter.createDataProperty(result, fulfilled ? "value" : "reason", value)
                state.values[index] = .object(result)
                state.remaining -= 1
                if state.remaining == 0 { try interpreter.settleCombinator(state) }
            case .any:
                if fulfilled {
                    try interpreter.callResolver(state.capability.resolve, with: value)
                    return .undefined
                }
                guard !element.wasCalled else { return .undefined }
                element.wasCalled = true
                state.values[index] = value
                state.remaining -= 1
                if state.remaining == 0 {
                    try interpreter.callResolver(
                        state.capability.reject,
                        with: .object(interpreter.makeAggregateError(state.values))
                    )
                }
            }
            return .undefined
        }
    }

    private func performPromiseCombinator(
        _ kind: JSPromiseCombinator,
        constructor: JSValue,
        input: JSValue
    ) throws -> JSObject {
        let capability = try newPromiseCapability(constructor)
        let state = JSPromiseCombinatorState(capability: capability)
        do {
            let resolve = try requireCallable(try getValue(constructor, "resolve"), "Promise.resolve")
            let iterator = try getIterator(input)
            var index = 0
            while let value = try iteratorStep(iterator) {
                try closingOnThrow(iterator) {
                    guard index < limits.maximumQueuedJobs else {
                        try? iteratorClose(iterator, afterThrow: true)
                        throw JSError.budgetExceeded("maximumQueuedJobs reached")
                    }
                    switch kind {
                    case .all, .allSettled, .any:
                        state.values.append(.undefined)
                        state.remaining += 1
                    case .race:
                        break
                    }
                    let nextPromise = try call(resolve, this: constructor, [value])
                    let element = JSPromiseCombinatorElement()
                    let fulfill = combinatorHandler(
                        kind,
                        state: state,
                        element: element,
                        index: index,
                        fulfilled: true
                    )
                    let reject = combinatorHandler(
                        kind,
                        state: state,
                        element: element,
                        index: index,
                        fulfilled: false
                    )
                    let then = try getValue(nextPromise, "then")
                    _ = try call(then, this: nextPromise, [.object(fulfill), .object(reject)])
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
                    try callResolver(capability.reject, with: .object(makeAggregateError(state.values)))
                }
            case .race:
                break
            }
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            try callResolver(capability.reject, with: reason)
        }
        return capability.promise
    }

    // MARK: Intrinsics

    func installPromise() {
        let promise = constructor("Promise", 1, prototype: promisePrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else { throw JSError.type("Promise must be called with new") }
            let executor = try interpreter.requireCallable(arguments.at(0), "Promise executor")
            let capability = interpreter.newPromiseCapability(
                prototype: try interpreter.prototype(forNew: newTarget, default: interpreter.promisePrototype)
            )
            do {
                _ = try interpreter.call(
                    executor,
                    this: .undefined,
                    [.object(capability.resolve), .object(capability.reject)]
                )
            } catch {
                guard let reason = interpreter.catchValue(for: error) else { throw error }
                _ = try interpreter.call(
                    .object(capability.reject),
                    this: .undefined,
                    [reason]
                )
            }
            return .object(capability.promise)
        }
        promiseConstructor = promise

        method(promise, "resolve", 1) { interpreter, this, arguments, _ in
            .object(try interpreter.promiseResolve(this, arguments.at(0)))
        }
        method(promise, "reject", 1) { interpreter, this, arguments, _ in
            let capability = try interpreter.newPromiseCapability(this)
            try interpreter.callResolver(capability.reject, with: arguments.at(0))
            return .object(capability.promise)
        }
        method(promise, "try", 1) { interpreter, this, arguments, _ in
            _ = try interpreter.requireObject(this, "Promise.try")
            let result: JSValue
            do {
                result = try interpreter.call(
                    arguments.at(0),
                    this: .undefined,
                    Array(arguments.dropFirst())
                )
            } catch {
                guard let reason = interpreter.catchValue(for: error) else { throw error }
                let capability = try interpreter.newPromiseCapability(this)
                try interpreter.callResolver(capability.reject, with: reason)
                return .object(capability.promise)
            }
            return .object(try interpreter.promiseResolve(this, result))
        }
        method(promise, "all", 1) { interpreter, this, arguments, _ in
            .object(try interpreter.performPromiseCombinator(.all, constructor: this, input: arguments.at(0)))
        }
        method(promise, "allSettled", 1) { interpreter, this, arguments, _ in
            .object(
                try interpreter.performPromiseCombinator(
                    .allSettled,
                    constructor: this,
                    input: arguments.at(0)
                )
            )
        }
        method(promise, "race", 1) { interpreter, this, arguments, _ in
            .object(
                try interpreter.performPromiseCombinator(.race, constructor: this, input: arguments.at(0))
            )
        }
        method(promise, "any", 1) { interpreter, this, arguments, _ in
            .object(try interpreter.performPromiseCombinator(.any, constructor: this, input: arguments.at(0)))
        }
        method(promise, "withResolvers", 0) { interpreter, this, _, _ in
            let capability = try interpreter.newPromiseCapability(this)
            let result = interpreter.makeObject()
            try interpreter.createDataProperty(result, "promise", .object(capability.promise))
            try interpreter.createDataProperty(result, "resolve", .object(capability.resolve))
            try interpreter.createDataProperty(result, "reject", .object(capability.reject))
            return .object(result)
        }

        defineTag(promisePrototype, "Promise")
        method(promisePrototype, "then", 2) { interpreter, this, arguments, _ in
            let record = try interpreter.requirePromise(this, "Promise.prototype.then")
            return .object(
                try interpreter.performPromiseThen(
                    record.object,
                    onFulfilled: arguments.at(0),
                    onRejected: arguments.at(1)
                )
            )
        }
        method(promisePrototype, "catch", 1) { interpreter, this, arguments, _ in
            let record = try interpreter.requirePromise(this, "Promise.prototype.catch")
            return .object(
                try interpreter.performPromiseThen(
                    record.object,
                    onFulfilled: .undefined,
                    onRejected: arguments.at(0)
                )
            )
        }
        method(promisePrototype, "finally", 1) { interpreter, this, arguments, _ in
            let promise = try interpreter.requirePromise(this, "Promise.prototype.finally").object
            guard JSInterpreter.isCallable(arguments.at(0)) else {
                return .object(
                    try interpreter.performPromiseThen(
                        promise,
                        onFulfilled: arguments.at(0),
                        onRejected: arguments.at(0)
                    )
                )
            }
            let onFinally = arguments.at(0)
            let fulfill = interpreter.makeFinallyHandler(onFinally, forwardsRejection: false)
            let reject = interpreter.makeFinallyHandler(onFinally, forwardsRejection: true)
            return .object(
                try interpreter.performPromiseThen(
                    promise,
                    onFulfilled: .object(fulfill),
                    onRejected: .object(reject)
                )
            )
        }
    }

    /// `PromiseResolve` for a constructor selected by a static Promise method.
    func promiseResolve(_ constructor: JSValue, _ value: JSValue) throws -> JSObject {
        let target = try requireObject(constructor, "Promise.resolve")
        if target === promiseConstructor { return try promiseResolve(value) }
        if case .object(let promise) = value, promise.kind == .promise,
            case .object(let current) = try get(promise, "constructor"), current === target
        {
            return promise
        }
        let capability = try newPromiseCapability(constructor)
        try callResolver(capability.resolve, with: value)
        return capability.promise
    }

    private func constructor(of promise: JSObject) throws -> JSValue {
        // Most promises inherit it from the intrinsic prototype.
        if promise.shape.isEmptyRoot, promise.prototype === promisePrototype,
            let constructor = data(
                of: promisePrototype,
                .string("constructor"),
                &executionState.pointee.promiseConstructor
            )
        {
            return constructor
        }
        return try get(promise, "constructor")
    }

    func promiseResolve(_ value: JSValue) throws -> JSObject {
        if case .object(let promise) = value, promise.kind == .promise,
            promise.realm === realm,
            case .object(let constructor) = try constructor(of: promise),
            constructor === promiseConstructor
        {
            return promise
        }
        let promise = makePromise()
        try resolvePromise(promise, with: value)
        return promise
    }

    /// Calls `resume` when `value` has settled.
    func awaitValue<Owner: JSReferenceHolder>(
        _ value: JSValue,
        capturing owner: Owner,
        resume: @escaping (Owner, JSInterpreter, Result<JSValue, Error>) throws -> Void
    ) throws {
        let promise = try promiseResolve(value)
        let fulfill = makeBuiltin("", 1, capturing: owner) { owner, interpreter, arguments in
            try resume(owner, interpreter, .success(arguments.at(0)))
            return .undefined
        }
        let reject = makeBuiltin("", 1, capturing: owner) { owner, interpreter, arguments in
            try resume(owner, interpreter, .failure(JSThrow(value: arguments.at(0))))
            return .undefined
        }
        try performPromiseThen(
            promise,
            onFulfilled: .object(fulfill),
            onRejected: .object(reject),
            capability: nil
        )
    }
}
