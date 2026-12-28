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

/// Heap-shared wrapper so a script/module referrer costs one pointer instead of a String copy inside
/// `JSPromise`, `JSPromiseReaction`, and `JSJob`.
final class JSReferrerBox {
    let value: JSDynamicImportReferrer

    init(_ value: JSDynamicImportReferrer) {
        self.value = value
    }
}

/// Per-thread one-entry cache matching the active referrer so chains within a script allocate zero boxes.
/// `JSReferrerBox` is immutable and holds no JS references.
private final class JSReferrerCache {
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { raw in
            Unmanaged<JSReferrerCache>.fromOpaque(raw).release()
        }
        return key
    }()

    @inline(__always)
    static func current() -> JSReferrerCache {
        if let raw = pthread_getspecific(key) {
            return Unmanaged<JSReferrerCache>.fromOpaque(raw).takeUnretainedValue()
        }
        let cache = JSReferrerCache()
        pthread_setspecific(key, Unmanaged.passRetained(cache).toOpaque())
        return cache
    }

    var value: JSDynamicImportReferrer?
    var box: JSReferrerBox?

    @inline(__always)
    func box(for referrer: JSDynamicImportReferrer?) -> JSReferrerBox? {
        guard let referrer else { return nil }
        if value == referrer, let box { return box }
        let created = JSReferrerBox(referrer)
        value = referrer
        box = created
        return created
    }
}

/// The internal slots and reactions retained by a Promise object.
final class JSPromise {
    enum State: UInt8 {
        case pending
        case fulfilled
        case rejected
    }

    var state: State = .pending
    var isHandled = false
    private(set) var hasFirst = false
    var result: JSValue = .undefined
    private(set) var firstFulfill: JSReactionHandler = .none
    private(set) var firstReject: JSReactionHandler = .none
    private(set) var firstDestination: JSPromiseReactionDestination = .none
    private(set) var firstReferrer: JSReferrerBox?
    private var extra: JSPromiseExtraReactions?

    init() {}

    init(fulfilled value: JSValue) {
        state = .fulfilled
        result = value
    }

    /// Whether this promise may participate in a reference cycle (holds a JS object result or any
    /// attached reaction). Used with `JSObject.holdsRecord` so primitive-settled promises need no
    /// realm registry entry.
    @inline(__always)
    var holdsObjects: Bool {
        if case .object = result { return true }
        return hasFirst || extra != nil
    }

    var pendingReactionCount: Int { (hasFirst ? 1 : 0) + (extra?.fulfill.count ?? 0) }

    func appendReaction(
        fulfill: JSReactionHandler,
        reject: JSReactionHandler,
        destination: JSPromiseReactionDestination,
        referrer: JSReferrerBox?
    ) {
        if !hasFirst {
            hasFirst = true
            firstFulfill = fulfill
            firstReject = reject
            firstDestination = destination
            firstReferrer = referrer
        } else {
            let overflow: JSPromiseExtraReactions
            if let existing = extra {
                overflow = existing
            } else {
                overflow = JSPromiseExtraReactions()
                extra = overflow
            }
            overflow.fulfill.append(
                JSPromiseReaction(
                    kind: .fulfill,
                    handler: fulfill,
                    destination: destination,
                    referrer: referrer
                )
            )
            overflow.reject.append(
                JSPromiseReaction(
                    kind: .reject,
                    handler: reject,
                    destination: destination,
                    referrer: referrer
                )
            )
        }
    }

    func enqueueFirstAndClear(
        for state: State,
        result: JSValue,
        with body: (JSPromiseReaction, JSValue) throws -> Void
    ) rethrows {
        guard hasFirst else { return }
        let isFulfilled = state == .fulfilled
        let handler = isFulfilled ? firstFulfill : firstReject
        let destination = firstDestination
        let referrer = firstReferrer
        hasFirst = false
        firstFulfill = .none
        firstReject = .none
        firstDestination = .none
        firstReferrer = nil
        try body(
            JSPromiseReaction(
                kind: isFulfilled ? .fulfill : .reject,
                handler: handler,
                destination: destination,
                referrer: referrer
            ),
            result
        )
    }

    func takeExtraAndClear(for state: State) -> [JSPromiseReaction]? {
        guard let existing = extra else { return nil }
        extra = nil
        return state == .fulfilled ? existing.fulfill : existing.reject
    }

    func visitReactions(_ graph: inout JSReferenceGraph) {
        if hasFirst {
            firstFulfill.visitReferences(&graph)
            firstReject.visitReferences(&graph)
            firstDestination.visitReferences(&graph)
        }
        if let extra {
            extra.fulfill.claimStorage()
            extra.reject.claimStorage()
            for reaction in extra.fulfill { reaction.visitReferences(&graph) }
            for reaction in extra.reject { reaction.visitReferences(&graph) }
        }
    }

    func releaseReferences() {
        hasFirst = false
        firstFulfill = .none
        firstReject = .none
        firstDestination = .none
        firstReferrer = nil
        extra = nil
    }
}

/// Overflow storage allocated only when a pending promise has more than one observer.
private final class JSPromiseExtraReactions {
    var fulfill: [JSPromiseReaction] = []
    var reject: [JSPromiseReaction] = []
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
    /// The result passes on to the destination.
    case none
    case function(JSObject)
    /// An async function goes on. One reaction serves both ways to settle.
    case resume(JSCoroutine)
    /// The value of a synchronous iterator becomes that of an asynchronous one, with one reaction too.
    case unwrap(JSUnwrappedStep)

    /// The handler that a script gives to `then`, which can be any value.
    @inline(__always)
    init(_ value: JSValue) {
        if case .object(let object) = value, object.isCallable {
            self = .function(object)
        } else {
            self = .none
        }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        switch self {
        case .none: break
        case .function(let function): graph.visit(function)
        case .resume(let coroutine): graph.visit(record: coroutine)
        case .unwrap(let step): graph.visit(record: step)
        }
    }
}

enum JSPromiseReactionDestination {
    case none
    case promise(JSObject)
    case combinator(JSPromiseCombinatorState, JSPromiseCombinator, Int)

    func visitReferences(_ graph: inout JSReferenceGraph) {
        switch self {
        case .none: break
        case .promise(let promise): graph.visit(promise)
        case .combinator(let state, _, _): graph.visit(record: state)
        }
    }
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

struct JSPromiseReaction {
    enum Kind: UInt8 {
        case fulfill
        case reject
    }

    let kind: Kind
    let handler: JSReactionHandler
    let destination: JSPromiseReactionDestination
    /// HTML's HostMakeJobCallback keeps the active script for a built-in handler such as `eval`.
    let referrer: JSReferrerBox?

    init(
        kind: Kind,
        handler: JSReactionHandler,
        destination: JSPromiseReactionDestination,
        referrer: JSReferrerBox?
    ) {
        self.kind = kind
        self.handler = handler
        self.destination = destination
        self.referrer = referrer
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        handler.visitReferences(&graph)
        destination.visitReferences(&graph)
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

enum JSPromiseCombinator: UInt8 {
    case all
    case allSettled
    case race
    case any
}

final class JSPromiseCombinatorState: JSReferenceHolder {
    enum Target {
        case promise(JSObject)
        case capability(JSPromiseCapability)
    }

    let target: Target
    var values: [JSValue] = []
    var remaining = 1

    var promise: JSObject {
        switch target {
        case .promise(let promise): promise
        case .capability(let capability): capability.promise
        }
    }

    init(target: Target) {
        self.target = target
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        values.claimStorage()
        switch target {
        case .promise(let promise): graph.visit(promise)
        case .capability(let capability): graph.visit(record: capability)
        }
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

    /// Creates a native Promise already fulfilled with a primitive value, skipping settlement checks.
    func makeFulfilledPromise(_ value: JSValue) -> JSObject {
        let promise = makeObject(prototype: promisePrototype, kind: .promise)
        promise.promise = JSPromise(fulfilled: value)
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
        if case .object = result, !promise.isRegistered { promise.registerInRealm() }
        if state == .rejected && !slots.isHandled {
            promiseRejectionTracker?(.rejected(promise, reason: result))
        }
        let isFulfilled = state == .fulfilled
        if slots.hasFirst {
            try slots.enqueueFirstAndClear(for: state, result: result) { reaction, value in
                try enqueueSettled(reaction, isFulfilled: isFulfilled, result: value)
            }
        }
        if let extra = slots.takeExtraAndClear(for: state) {
            for reaction in extra {
                try enqueueSettled(reaction, isFulfilled: isFulfilled, result: result)
            }
        }
    }

    @inline(__always)
    private func enqueueSettled(
        _ reaction: JSPromiseReaction,
        isFulfilled: Bool,
        result: JSValue
    ) throws {
        switch reaction.handler {
        case .resume, .unwrap:
            try enqueue(reaction.handler, isFulfilled ? .next : .throw, result)
        default:
            try enqueuePromiseReaction(reaction, argument: result)
        }
    }

    func performPromiseThen(_ promise: JSObject, onFulfilled: JSValue, onRejected: JSValue) throws -> JSObject
    {
        try performPromiseThen(
            promise,
            onFulfilled: onFulfilled,
            onRejected: onRejected,
            referrerCache: nil
        )
    }

    private func performPromiseThen(
        _ promise: JSObject,
        onFulfilled: JSValue,
        onRejected: JSValue,
        referrerCache: JSReferrerCache?
    ) throws -> JSObject {
        let target = makePromise()
        try performPromiseThen(
            promise,
            onFulfilled: onFulfilled,
            onRejected: onRejected,
            target: target,
            referrerCache: referrerCache
        )
        return target
    }

    /// Internal observers can omit the result capability. Handler failures then reach the checkpoint.
    func performPromiseThen(
        _ promise: JSObject,
        onFulfilled: JSValue,
        onRejected: JSValue,
        capability: JSPromiseCapability?
    ) throws {
        try performPromiseThen(
            promise,
            onFulfilled: onFulfilled,
            onRejected: onRejected,
            target: capability?.promise,
            referrerCache: nil
        )
    }

    private func performPromiseThen(
        _ promise: JSObject,
        onFulfilled: JSValue,
        onRejected: JSValue,
        target: JSObject?,
        referrerCache: JSReferrerCache?
    ) throws {
        let slots = try requirePromise(.object(promise), "Promise.prototype.then").slots
        let destination: JSPromiseReactionDestination = target.map { .promise($0) } ?? .none
        let referrer =
            referrerCache.map { $0.box(for: activeReferrer) } ?? activeReferrer.map(JSReferrerBox.init)
        switch slots.state {
        case .pending:
            guard slots.pendingReactionCount < limits.maximumQueuedJobs else {
                throw JSError.budgetExceeded("maximumQueuedJobs reached")
            }
            if !promise.isRegistered { promise.registerInRealm() }
            slots.appendReaction(
                fulfill: JSReactionHandler(onFulfilled),
                reject: JSReactionHandler(onRejected),
                destination: destination,
                referrer: referrer
            )
        case .fulfilled:
            try enqueuePromiseReaction(
                JSPromiseReaction(
                    kind: .fulfill,
                    handler: JSReactionHandler(onFulfilled),
                    destination: destination,
                    referrer: referrer
                ),
                argument: slots.result
            )
        case .rejected:
            try enqueuePromiseReaction(
                JSPromiseReaction(
                    kind: .reject,
                    handler: JSReactionHandler(onRejected),
                    destination: destination,
                    referrer: referrer
                ),
                argument: slots.result
            )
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
            guard slots.pendingReactionCount < limits.maximumQueuedJobs else {
                throw JSError.budgetExceeded("maximumQueuedJobs reached")
            }
            if !promise.isRegistered { promise.registerInRealm() }
            slots.appendReaction(fulfill: handler, reject: handler, destination: .none, referrer: nil)
        case .fulfilled: try enqueue(handler, .next, slots.result)
        case .rejected:
            try enqueue(handler, .throw, slots.result)
            if !slots.isHandled { promiseRejectionTracker?(.handled(promise)) }
        }
        slots.isHandled = true
    }

    private func runPromiseReaction(_ reaction: JSPromiseReaction, argument: JSValue) throws {
        let target: JSObject?
        switch reaction.destination {
        case .combinator(let state, let kind, let index):
            try runCombinatorReaction(
                kind,
                state: state,
                index: index,
                fulfilled: reaction.kind == .fulfill,
                value: argument
            )
            return
        case .promise(let promise): target = promise
        case .none: target = nil
        }
        guard case .function(let handler) = reaction.handler else {
            guard let target else { return }
            switch reaction.kind {
            case .fulfill: try resolvePromise(target, with: argument)
            case .reject: try rejectPromise(target, reason: argument)
            }
            return
        }
        let state = executionState
        let needsCodeState =
            reaction.referrer != nil || state.pointee.referrer != nil
            || state.pointee.frame != state.pointee.referrerFrame
        if needsCodeState {
            let saved = beginCode(strict: strict, referrer: reaction.referrer?.value)
            defer { endCode(saved) }
            do {
                let value = try callBack(.object(handler), this: .undefined, count: 1) { _ in argument }
                if let target {
                    if case .object = value {
                        try resolvePromise(target, with: value)
                    } else {
                        try fulfillPromise(target, value: value)
                    }
                }
            } catch {
                guard let target, let reason = catchValue(for: error) else { throw error }
                try rejectPromise(target, reason: reason)
            }
            return
        }
        do {
            let value = try callBack(.object(handler), this: .undefined, count: 1) { _ in argument }
            if let target {
                if case .object = value {
                    try resolvePromise(target, with: value)
                } else {
                    try fulfillPromise(target, value: value)
                }
            }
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
        _ = try callBack(.object(resolver), this: .undefined, count: 1) { _ in value }
    }

    private func resolveCombinator(_ state: JSPromiseCombinatorState, with value: JSValue) throws {
        switch state.target {
        case .promise(let promise): try resolvePromise(promise, with: value)
        case .capability(let capability): try callResolver(capability.resolve, with: value)
        }
    }

    private func rejectCombinator(_ state: JSPromiseCombinatorState, with reason: JSValue) throws {
        switch state.target {
        case .promise(let promise): try rejectPromise(promise, reason: reason)
        case .capability(let capability): try callResolver(capability.reject, with: reason)
        }
    }

    private func settleCombinator(_ state: JSPromiseCombinatorState) throws {
        try resolveCombinator(state, with: .object(makeArray(state.values)))
    }

    private func runCombinatorReaction(
        _ kind: JSPromiseCombinator,
        state: JSPromiseCombinatorState,
        index: Int,
        fulfilled: Bool,
        value: JSValue
    ) throws {
        switch kind {
        case .race:
            if fulfilled {
                try resolveCombinator(state, with: value)
            } else {
                try rejectCombinator(state, with: value)
            }
        case .all:
            guard fulfilled else {
                try rejectCombinator(state, with: value)
                return
            }
            state.values[index] = value
            state.remaining -= 1
            if state.remaining == 0 { try settleCombinator(state) }
        case .allSettled:
            let result = makeObject()
            try createDataProperty(result, "status", .string(fulfilled ? "fulfilled" : "rejected"))
            try createDataProperty(result, fulfilled ? "value" : "reason", value)
            state.values[index] = .object(result)
            state.remaining -= 1
            if state.remaining == 0 { try settleCombinator(state) }
        case .any:
            if fulfilled {
                try resolveCombinator(state, with: value)
                return
            }
            state.values[index] = value
            state.remaining -= 1
            if state.remaining == 0 {
                try rejectCombinator(state, with: .object(makeAggregateError(state.values)))
            }
        }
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
                    try interpreter.resolveCombinator(state, with: value)
                } else {
                    try interpreter.rejectCombinator(state, with: value)
                }
            case .all:
                guard fulfilled else {
                    try interpreter.rejectCombinator(state, with: value)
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
                    try interpreter.resolveCombinator(state, with: value)
                    return .undefined
                }
                guard !element.wasCalled else { return .undefined }
                element.wasCalled = true
                state.values[index] = value
                state.remaining -= 1
                if state.remaining == 0 {
                    try interpreter.rejectCombinator(
                        state,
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
        input: JSValue,
        intrinsicResolve: JSObject?,
        intrinsicThen: JSObject?
    ) throws -> JSObject {
        let isNativeConstructor: Bool
        if case .object(let ctor) = constructor, ctor === promiseConstructor {
            isNativeConstructor = true
        } else {
            isNativeConstructor = false
        }
        let state: JSPromiseCombinatorState
        if isNativeConstructor {
            state = JSPromiseCombinatorState(target: .promise(makePromise()))
        } else {
            state = JSPromiseCombinatorState(target: .capability(try newPromiseCapability(constructor)))
        }
        do {
            let resolveIsIntrinsic: Bool
            let resolve: JSValue
            if isNativeConstructor, let intrinsicResolve,
                case .object(let ctor) = constructor,
                case .data(.object(let fn))? = ctor.ownProperty(.string("resolve"))?.slot,
                fn === intrinsicResolve
            {
                resolveIsIntrinsic = true
                resolve = .object(fn)
            } else {
                resolveIsIntrinsic = false
                resolve = try requireCallable(try getValue(constructor, "resolve"), "Promise.resolve")
            }
            @inline(__always)
            func hasIntrinsicThen() -> Bool {
                guard let intrinsicThen,
                    case .data(.object(let fn))? = promisePrototype.ownProperty(.string("then"))?.slot
                else { return false }
                return fn === intrinsicThen
            }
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
                    let isObjectValue: Bool
                    if case .object = value { isObjectValue = true } else { isObjectValue = false }
                    // Re-check Promise.prototype.then each iteration because a custom iterator
                    // or element getter can mutate or delete it mid-loop.
                    let thenIsIntrinsic = hasIntrinsicThen()
                    if resolveIsIntrinsic, thenIsIntrinsic, !isObjectValue {
                        try enqueuePromiseReaction(
                            JSPromiseReaction(
                                kind: .fulfill,
                                handler: .none,
                                destination: .combinator(state, kind, index),
                                referrer: nil
                            ),
                            argument: value
                        )
                        index += 1
                        return
                    }
                    let nextPromise: JSValue
                    if resolveIsIntrinsic {
                        nextPromise = .object(try promiseResolve(value))
                    } else {
                        nextPromise = try callBack(resolve, this: constructor, count: 1) { _ in value }
                    }
                    if hasIntrinsicThen(), case .object(let object) = nextPromise,
                        object.kind == .promise, object.realm === realm,
                        let slots = object.promise,
                        object.shape.isEmptyRoot, object.prototype === promisePrototype
                    {
                        let destination: JSPromiseReactionDestination = .combinator(state, kind, index)
                        switch slots.state {
                        case .pending:
                            guard slots.pendingReactionCount < limits.maximumQueuedJobs else {
                                throw JSError.budgetExceeded("maximumQueuedJobs reached")
                            }
                            object.registerInRealm()
                            slots.appendReaction(
                                fulfill: .none,
                                reject: .none,
                                destination: destination,
                                referrer: nil
                            )
                        case .fulfilled:
                            try enqueuePromiseReaction(
                                JSPromiseReaction(
                                    kind: .fulfill,
                                    handler: .none,
                                    destination: destination,
                                    referrer: nil
                                ),
                                argument: slots.result
                            )
                        case .rejected:
                            try enqueuePromiseReaction(
                                JSPromiseReaction(
                                    kind: .reject,
                                    handler: .none,
                                    destination: destination,
                                    referrer: nil
                                ),
                                argument: slots.result
                            )
                            if !slots.isHandled { promiseRejectionTracker?(.handled(object)) }
                        }
                        slots.isHandled = true
                        index += 1
                        return
                    }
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
                    try rejectCombinator(state, with: .object(makeAggregateError(state.values)))
                }
            case .race:
                break
            }
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            try rejectCombinator(state, with: reason)
        }
        return state.promise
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

        let directResolve: JSDirectBody = { arguments, count, result, rawInterpreter in
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            let receiver = args - 1
            guard receiver.isObject else { return false }
            let interpreter = Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter).takeUnretainedValue()
            guard let ctor = interpreter.promiseConstructor,
                receiver.knownObject._withUnsafeGuaranteedRef({ $0 === ctor })
            else { return false }
            if count > 0, args.isObject { return false }
            let value = count > 0 ? args.pointee : .undefined
            return JSDirect.store(.object(interpreter.makeFulfilledPromise(value)), in: result)
        }
        let intrinsicResolve = method(promise, "resolve", 1, direct: directResolve) {
            interpreter,
            this,
            arguments,
            _ in
            .object(try interpreter.promiseResolve(this, arguments.at(0)))
        }
        method(promise, "reject", 1) { interpreter, this, arguments, _ in
            if case .object(let object) = this, object === interpreter.promiseConstructor {
                let promise = interpreter.makePromise()
                try interpreter.rejectPromise(promise, reason: arguments.at(0))
                return .object(promise)
            }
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
                if case .object(let object) = this, object === interpreter.promiseConstructor {
                    let promise = interpreter.makePromise()
                    try interpreter.rejectPromise(promise, reason: reason)
                    return .object(promise)
                }
                let capability = try interpreter.newPromiseCapability(this)
                try interpreter.callResolver(capability.reject, with: reason)
                return .object(capability.promise)
            }
            return .object(try interpreter.promiseResolve(this, result))
        }

        defineTag(promisePrototype, "Promise")
        let referrerCache = JSReferrerCache()
        @inline(__always)
        func directPerformThen(
            _ receiver: UnsafePointer<JSValue>,
            onFulfilled: JSValue,
            onRejected: JSValue,
            result: UnsafeMutableRawPointer,
            rawInterpreter: UnsafeRawPointer
        ) -> Bool {
            guard receiver.isObject else { return false }
            let interpreter = Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter).takeUnretainedValue()
            return receiver.knownObject._withUnsafeGuaranteedRef { promise in
                guard promise.kind == .promise, let slots = promise.promise else { return false }
                let referrer =
                    interpreter.activeReferrer.map { JSReferrerCache.current().box(for: $0) } ?? nil
                switch slots.state {
                case .pending:
                    guard slots.pendingReactionCount < interpreter.limits.maximumQueuedJobs else {
                        return false
                    }
                    let target = interpreter.makePromise()
                    if !promise.isRegistered { promise.registerInRealm() }
                    slots.appendReaction(
                        fulfill: JSReactionHandler(onFulfilled),
                        reject: JSReactionHandler(onRejected),
                        destination: .promise(target),
                        referrer: referrer
                    )
                    slots.isHandled = true
                    return JSDirect.store(.object(target), in: result)
                case .fulfilled:
                    guard interpreter.pendingJobCount < interpreter.limits.maximumQueuedJobs else {
                        return false
                    }
                    let target = interpreter.makePromise()
                    try! interpreter.enqueuePromiseReaction(
                        JSPromiseReaction(
                            kind: .fulfill,
                            handler: JSReactionHandler(onFulfilled),
                            destination: .promise(target),
                            referrer: referrer
                        ),
                        argument: slots.result
                    )
                    slots.isHandled = true
                    return JSDirect.store(.object(target), in: result)
                case .rejected:
                    guard interpreter.pendingJobCount < interpreter.limits.maximumQueuedJobs,
                        slots.isHandled || interpreter.promiseRejectionTracker == nil
                    else { return false }
                    let target = interpreter.makePromise()
                    try! interpreter.enqueuePromiseReaction(
                        JSPromiseReaction(
                            kind: .reject,
                            handler: JSReactionHandler(onRejected),
                            destination: .promise(target),
                            referrer: referrer
                        ),
                        argument: slots.result
                    )
                    slots.isHandled = true
                    return JSDirect.store(.object(target), in: result)
                }
            }
        }
        let directThen: JSDirectBody = { arguments, count, result, rawInterpreter in
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            return directPerformThen(
                args - 1,
                onFulfilled: count > 0 ? args[0] : .undefined,
                onRejected: count > 1 ? args[1] : .undefined,
                result: result,
                rawInterpreter: rawInterpreter
            )
        }
        let directCatch: JSDirectBody = { arguments, count, result, rawInterpreter in
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            return directPerformThen(
                args - 1,
                onFulfilled: .undefined,
                onRejected: count > 0 ? args[0] : .undefined,
                result: result,
                rawInterpreter: rawInterpreter
            )
        }
        let intrinsicThen = method(promisePrototype, "then", 2, direct: directThen) {
            interpreter,
            this,
            arguments,
            _ in
            let record = try interpreter.requirePromise(this, "Promise.prototype.then")
            return .object(
                try interpreter.performPromiseThen(
                    record.object,
                    onFulfilled: arguments.at(0),
                    onRejected: arguments.at(1),
                    referrerCache: referrerCache
                )
            )
        }
        method(promise, "all", 1) {
            [weak intrinsicResolve, weak intrinsicThen] interpreter, this, arguments, _ in
            .object(
                try interpreter.performPromiseCombinator(
                    .all,
                    constructor: this,
                    input: arguments.at(0),
                    intrinsicResolve: intrinsicResolve,
                    intrinsicThen: intrinsicThen
                )
            )
        }
        method(promise, "allSettled", 1) {
            [weak intrinsicResolve, weak intrinsicThen] interpreter, this, arguments, _ in
            .object(
                try interpreter.performPromiseCombinator(
                    .allSettled,
                    constructor: this,
                    input: arguments.at(0),
                    intrinsicResolve: intrinsicResolve,
                    intrinsicThen: intrinsicThen
                )
            )
        }
        method(promise, "race", 1) {
            [weak intrinsicResolve, weak intrinsicThen] interpreter, this, arguments, _ in
            .object(
                try interpreter.performPromiseCombinator(
                    .race,
                    constructor: this,
                    input: arguments.at(0),
                    intrinsicResolve: intrinsicResolve,
                    intrinsicThen: intrinsicThen
                )
            )
        }
        method(promise, "any", 1) {
            [weak intrinsicResolve, weak intrinsicThen] interpreter, this, arguments, _ in
            .object(
                try interpreter.performPromiseCombinator(
                    .any,
                    constructor: this,
                    input: arguments.at(0),
                    intrinsicResolve: intrinsicResolve,
                    intrinsicThen: intrinsicThen
                )
            )
        }
        method(promise, "withResolvers", 0) { interpreter, this, _, _ in
            let capability = try interpreter.newPromiseCapability(this)
            let result = interpreter.makeObject()
            try interpreter.createDataProperty(result, "promise", .object(capability.promise))
            try interpreter.createDataProperty(result, "resolve", .object(capability.resolve))
            try interpreter.createDataProperty(result, "reject", .object(capability.reject))
            return .object(result)
        }
        method(promisePrototype, "catch", 1, direct: directCatch) { interpreter, this, arguments, _ in
            let record = try interpreter.requirePromise(this, "Promise.prototype.catch")
            return .object(
                try interpreter.performPromiseThen(
                    record.object,
                    onFulfilled: .undefined,
                    onRejected: arguments.at(0),
                    referrerCache: referrerCache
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
                        onRejected: arguments.at(0),
                        referrerCache: referrerCache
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
                    onRejected: .object(reject),
                    referrerCache: referrerCache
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
        if case .object(let promise) = value {
            if promise.kind == .promise, promise.realm === realm,
                case .object(let constructor) = try constructor(of: promise),
                constructor === promiseConstructor
            {
                return promise
            }
            let wrapped = makePromise()
            try resolvePromise(wrapped, with: value)
            return wrapped
        }
        return makeFulfilledPromise(value)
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
