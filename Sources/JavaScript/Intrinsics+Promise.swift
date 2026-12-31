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
    private var payloads: ContiguousArray<Payload> = []
    private let limit: Int
    package private(set) var overflowed = false

    package init(limit: Int = .max) { self.limit = limit }

    @_specialize(exported:true,where Payload == JSValue)
    package mutating func track(_ event: JSPromiseRejectionEvent, snapshot: (JSValue) -> Payload) {
        switch event {
        case .rejected(let promise, let reason):
            guard candidates.count < limit else {
                overflowed = true
                return
            }
            candidates.append(promise)
            payloads.append(snapshot(reason))
        case .handled(let promise):
            if let index = candidates.remove(promise) {
                if index == payloads.count - 1 {
                    payloads.removeLast()
                } else {
                    payloads.remove(at: index)
                }
            }
        }
    }

    @_specialize(exported:true,where Payload == JSValue)
    package mutating func drain() -> [Payload] {
        defer {
            candidates.removeAll()
            payloads.removeAll(keepingCapacity: true)
            overflowed = false
        }
        return Array(payloads)
    }
}

/// A promise is rejected once, so it is here at most once.
///
/// Tracks real promises by monotonic `(realmID, rejectionID)` integers instead of `weak var` so
/// rejected promises never form Swift weak side tables or pay slow-path ARC for their lifetime.
private struct JSRejectedPromises {
    private struct Entry {
        let realmID: UInt64
        let id: UInt64
    }
    private struct FallbackEntry {
        var index: Int
        weak var promise: JSObject?
    }

    private var entries: ContiguousArray<Entry> = []
    private var fallbacks: [FallbackEntry] = []

    @inline(__always)
    var count: Int { entries.count }

    @inline(__always)
    mutating func append(_ promise: JSObject) {
        if let slots = promise.promise, let realm = promise.realm {
            let id = slots.ensureRejectionID(in: realm)
            entries.append(Entry(realmID: realm.id, id: id))
            return
        }
        appendFallback(promise)
    }

    @inline(never)
    private mutating func appendFallback(_ promise: JSObject) {
        let index = entries.count
        entries.append(Entry(realmID: 0, id: 0))
        fallbacks.append(FallbackEntry(index: index, promise: promise))
    }

    /// Removes a promise and returns the place that it had. Most promises are handled right after they
    /// have been rejected, so the search starts with the last one.
    @inline(__always)
    mutating func remove(_ promise: JSObject) -> Int? {
        if let slots = promise.promise, let realm = promise.realm {
            let id = slots.rejectionID
            guard id != 0 else { return nil }
            let realmID = realm.id
            var index = entries.count
            while index > 0 {
                index -= 1
                let entry = entries[index]
                guard entry.id == id && entry.realmID == realmID else { continue }
                if index == entries.count - 1 {
                    entries.removeLast()
                } else {
                    entries.remove(at: index)
                }
                if !fallbacks.isEmpty { adjustFallbacks(afterRemoving: index) }
                return index
            }
            return nil
        }
        return removeFallback(promise)
    }

    @inline(never)
    private mutating func removeFallback(_ promise: JSObject) -> Int? {
        var fallbackIndex = fallbacks.count
        while fallbackIndex > 0 {
            fallbackIndex -= 1
            guard fallbacks[fallbackIndex].promise === promise else { continue }
            let index = fallbacks[fallbackIndex].index
            fallbacks.remove(at: fallbackIndex)
            entries.remove(at: index)
            if !fallbacks.isEmpty { adjustFallbacks(afterRemoving: index) }
            return index
        }
        return nil
    }

    private mutating func adjustFallbacks(afterRemoving removed: Int) {
        for index in fallbacks.indices where fallbacks[index].index > removed {
            fallbacks[index].index -= 1
        }
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: true)
        if !fallbacks.isEmpty { fallbacks.removeAll(keepingCapacity: true) }
    }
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

/// Thread-local 1-entry cache tracking whether a realm's `Object.prototype` has no `"then"`
/// property, so fresh iterator results can fulfill promises without a `"then"` lookup.
private final class JSObjectProtoNoThenCache {
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { raw in
            Unmanaged<JSObjectProtoNoThenCache>.fromOpaque(raw).release()
        }
        return key
    }()

    @inline(__always)
    static func current() -> JSObjectProtoNoThenCache {
        if let raw = pthread_getspecific(key) {
            return Unmanaged<JSObjectProtoNoThenCache>.fromOpaque(raw).takeUnretainedValue()
        }
        let cache = JSObjectProtoNoThenCache()
        pthread_setspecific(key, Unmanaged.passRetained(cache).toOpaque())
        return cache
    }

    var realmID: UInt64 = 0
    var shapeID: UInt32 = 0
    var valid = false
}

/// Thread-local free list of detached `(JSObject, JSPromise)` shells so chained promises avoid
/// per-step heap allocation and deallocation. Every pooled entry has been reset to a detached root
/// shape with `prototype == nil` and empty promise state, retaining zero realm or script references.
private final class JSPromisePool {
    struct Entry {
        let object: Unmanaged<JSObject>
        let promise: Unmanaged<JSPromise>
    }

    private static let maxEntries = 512
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { raw in
            Unmanaged<JSPromisePool>.fromOpaque(raw).release()
        }
        return key
    }()

    private let storage: UnsafeMutablePointer<Entry>
    private var count = 0

    init() {
        storage = .allocate(capacity: Self.maxEntries)
    }

    deinit {
        for index in 0..<count {
            storage[index].object.release()
            storage[index].promise.release()
        }
        storage.deallocate()
    }

    @inline(__always)
    static func current() -> JSPromisePool {
        if let raw = pthread_getspecific(key) {
            return Unmanaged<JSPromisePool>.fromOpaque(raw).takeUnretainedValue()
        }
        let pool = JSPromisePool()
        pthread_setspecific(key, Unmanaged.passRetained(pool).toOpaque())
        return pool
    }

    @inline(__always)
    var isFull: Bool { count >= Self.maxEntries }

    @inline(__always)
    func popUnmanaged() -> Entry? {
        guard count > 0 else { return nil }
        count &-= 1
        return storage[count]
    }

    @inline(__always)
    func pushUnmanaged(object: Unmanaged<JSObject>, promise: Unmanaged<JSPromise>) {
        guard count < Self.maxEntries else {
            object.release()
            promise.release()
            return
        }
        storage[count] = Entry(object: object, promise: promise)
        count &+= 1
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
    /// Set on internal promises created by `JSInterpreter.request` for an async generator step.
    var isGeneratorRequest = false
    private(set) var hasFirst = false
    /// Non-zero monotonic rejection token assigned when reported as unhandled, avoiding weak side tables.
    private(set) var rejectionID: UInt64 = 0
    var result: JSValue = .undefined
    private(set) var firstFulfill: JSReactionHandler = .none
    private(set) var firstReject: JSReactionHandler = .none
    private(set) var firstDestination: JSPromiseReactionDestination = .none
    private var extra: JSPromiseExtraReactions?

    init() {}

    init(fulfilled value: JSValue) {
        state = .fulfilled
        result = value
    }

    init(rejected reason: JSValue) {
        state = .rejected
        result = reason
    }

    @inline(__always)
    var hasExtra: Bool { extra != nil }

    @inline(__always)
    func takeFirstFulfillAndClear() -> (
        handler: JSReactionHandler,
        destination: JSPromiseReactionDestination
    ) {
        let handler = firstFulfill
        let destination = firstDestination
        hasFirst = false
        firstFulfill = .none
        firstReject = .none
        firstDestination = .none
        return (handler, destination)
    }

    @inline(__always)
    func takeFirstFulfillInto(
        _ handler: inout JSReactionHandler,
        _ destination: inout JSPromiseReactionDestination
    ) {
        handler = firstFulfill
        destination = firstDestination
        hasFirst = false
        firstFulfill = .none
        firstReject = .none
        firstDestination = .none
    }

    @inline(__always)
    func ensureRejectionID(in realm: JSRealm) -> UInt64 {
        if rejectionID == 0 { rejectionID = realm.allocateRejectionID() }
        return rejectionID
    }

    @inline(__always)
    func setPlainFulfilledResult(_ words: JSValueWords) {
        isHandled = false
        withUnsafeMutablePointer(to: &result) { pointer in
            if !pointer.isPlain { pointer.end() }
            pointer.words.pointee = words
        }
    }

    @inline(__always)
    func setFirstReaction(
        fulfill: consuming JSReactionHandler,
        reject: consuming JSReactionHandler,
        destination: consuming JSPromiseReactionDestination
    ) {
        hasFirst = true
        firstFulfill = fulfill
        firstReject = reject
        firstDestination = destination
    }

    @inline(__always)
    func setFirstFulfillReaction(
        fulfill: consuming JSReactionHandler,
        destination: consuming JSPromiseReactionDestination
    ) {
        assert(!hasFirst && extra == nil)
        hasFirst = true
        firstFulfill = fulfill
        firstDestination = destination
    }

    @inline(__always)
    func resetForPool() {
        assert(!hasFirst && extra == nil)
        state = .pending
        isHandled = false
        isGeneratorRequest = false
        rejectionID = 0
        withUnsafeMutablePointer(to: &result) { pointer in
            if !pointer.isPlain {
                pointer.end()
            } else {
                pointer.setUndefined()
            }
        }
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
        if !hasFirst, extra == nil, referrer == nil {
            hasFirst = true
            firstFulfill = fulfill
            firstReject = reject
            firstDestination = destination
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
        hasFirst = false
        firstFulfill = .none
        firstReject = .none
        firstDestination = .none
        try body(
            JSPromiseReaction(
                kind: isFulfilled ? .fulfill : .reject,
                handler: handler,
                destination: destination,
                referrer: nil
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
    case capability(JSPromiseCapability)
    case combinator(JSPromiseCombinatorState, Int)

    func visitReferences(_ graph: inout JSReferenceGraph) {
        switch self {
        case .none: break
        case .promise(let promise): graph.visit(promise)
        case .capability(let capability): graph.visit(record: capability)
        case .combinator(let state, _): graph.visit(record: state)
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
    var resolve: JSValue = .undefined
    var reject: JSValue = .undefined

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(resolve)
        graph.visit(reject)
    }
}

/// What a `finally` reaction keeps: the callback, its species constructor, then the settlement it passes on.
private final class JSPromiseFinally: JSReferenceHolder {
    let value: JSValue
    let constructor: JSObject?
    let forwardsRejection: Bool

    init(_ value: JSValue, constructor: JSObject? = nil, forwardsRejection: Bool) {
        self.value = value
        self.constructor = constructor
        self.forwardsRejection = forwardsRejection
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(value)
        graph.visit(constructor)
    }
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

    let kind: JSPromiseCombinator
    var target: Target
    var values: [JSValue] = []
    var remaining = 1

    var promise: JSObject {
        switch target {
        case .promise(let promise): promise
        case .capability(let capability): capability.promise
        }
    }

    init(kind: JSPromiseCombinator, target: Target) {
        self.kind = kind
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

/// Handlers for a single input share a guard, including both branches of allSettled.
private final class JSPromiseCombinatorElement: JSReferenceHolder {
    let state: JSPromiseCombinatorState
    let index: Int
    var wasCalled = false

    init(_ state: JSPromiseCombinatorState, index: Int) {
        self.state = state
        self.index = index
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

    @inline(__always)
    func makePromise(prototype: JSObject? = nil) -> JSObject {
        if prototype == nil { return makeNativePromise() }
        let promise = JSObject(
            prototype: prototype!,
            kind: .promise,
            shapes: realm.shapes
        )
        realm.add(promise)
        promise.promise = JSPromise()
        return promise
    }

    @inline(__always)
    private func makeNativePromise() -> JSObject {
        if let entry = JSPromisePool.current().popUnmanaged() {
            let object = entry.object.takeRetainedValue()
            let slots = entry.promise.takeRetainedValue()
            object.reinitFromPool(
                prototype: promisePrototype,
                shape: realm.shapes.root(JSObject.Kind.promise.shapeClass)
            )
            realm.addUnregisteredObject()
            object.promise = slots
            return object
        }
        let promise = JSObject(prototype: promisePrototype, kind: .promise, shapes: realm.shapes)
        realm.addUnregisteredObject()
        promise.promise = JSPromise()
        return promise
    }

    /// Creates a native Promise already fulfilled with a primitive value, skipping settlement checks.
    @inline(__always)
    func makeFulfilledPromise(_ value: JSValue) -> JSObject {
        if let entry = JSPromisePool.current().popUnmanaged() {
            let object = entry.object.takeRetainedValue()
            let slots = entry.promise.takeRetainedValue()
            object.reinitFromPool(
                prototype: promisePrototype,
                shape: realm.shapes.root(JSObject.Kind.promise.shapeClass)
            )
            realm.addUnregisteredObject()
            slots.state = .fulfilled
            withUnsafePointer(to: value) { ptr in
                if ptr.isPlain {
                    withUnsafeMutablePointer(to: &slots.result) { dest in
                        dest.words.pointee = ptr.words.pointee
                    }
                } else {
                    slots.result = value
                }
            }
            object.promise = slots
            return object
        }
        let promise = JSObject(prototype: promisePrototype, kind: .promise, shapes: realm.shapes)
        realm.addUnregisteredObject()
        promise.promise = JSPromise(fulfilled: value)
        return promise
    }

    /// Whether `object` inherits directly from this realm's intrinsic `Promise.prototype` without ARC traffic.
    @inline(__always)
    func isNativePromisePrototype(_ object: JSObject) -> Bool {
        object.prototypeRef?.toOpaque() == Unmanaged.passUnretained(promisePrototype).toOpaque()
    }

    /// Whether this realm's `Object.prototype` has no own `"then"` property and no prototype, so fresh
    /// `{ value, done }` iterator result objects are guaranteed non-thenable.
    @inline(__always)
    var objectPrototypeHasNoThen: Bool {
        let proto = objectPrototype
        let shapeID = proto.shapeID
        let cache = JSObjectProtoNoThenCache.current()
        if cache.valid, cache.realmID == realm.id, cache.shapeID == shapeID { return true }
        return checkObjectPrototypeHasNoThen(proto, shapeID: shapeID, cache: cache)
    }

    @inline(never)
    private func checkObjectPrototypeHasNoThen(
        _ proto: JSObject,
        shapeID: UInt32,
        cache: JSObjectProtoNoThenCache
    ) -> Bool {
        guard !proto.isProxy, proto.prototypeRef == nil,
            proto.ownProperty(.string("then")) == nil
        else {
            cache.valid = false
            return false
        }
        cache.realmID = realm.id
        cache.shapeID = shapeID
        cache.valid = true
        return true
    }

    /// Creates a native Promise already rejected with `reason`.
    @inline(__always)
    func makeRejectedPromise(_ reason: JSValue) -> JSObject {
        let promise: JSObject
        if let entry = JSPromisePool.current().popUnmanaged() {
            let object = entry.object.takeRetainedValue()
            let slots = entry.promise.takeRetainedValue()
            object.reinitFromPool(
                prototype: promisePrototype,
                shape: realm.shapes.root(JSObject.Kind.promise.shapeClass)
            )
            realm.addUnregisteredObject()
            slots.state = .rejected
            slots.result = reason
            object.promise = slots
            promise = object
        } else {
            promise = JSObject(prototype: promisePrototype, kind: .promise, shapes: realm.shapes)
            realm.addUnregisteredObject()
            promise.promise = JSPromise(rejected: reason)
        }
        promiseRejectionTracker?(.rejected(promise, reason: reason))
        return promise
    }

    @inline(__always)
    func recyclePromiseIfUnique(_ promise: inout JSObject?) {
        recyclePromiseIfUnique(&promise, pool: nil, heap: nil)
    }

    @inline(__always)
    private func recyclePromiseIfUnique(
        _ promise: inout JSObject?,
        pool: JSPromisePool?,
        heap: JSThreadHeap?
    ) {
        guard realm.allowsObjectPooling, var object = promise else {
            promise = nil
            return
        }
        promise = nil
        let targetPool = pool ?? JSPromisePool.current()
        guard !targetPool.isFull,
            isKnownUniquelyReferenced(&object),
            object.kind == .promise,
            object.realm === realm,
            !object.isRegistered,
            !object.holdsObjects,
            object.hasNoStoredValues,
            object.extra == nil,
            object.shape.isEmptyRoot,
            !object.isWeakKey,
            object.allowsPrivateElements,
            isNativePromisePrototype(object),
            var slots = object.promise,
            !slots.hasFirst, !slots.hasExtra,
            slots.rejectionID == 0
        else { return }
        object.clearBuiltinSlots()
        guard isKnownUniquelyReferenced(&slots) else { return }
        slots.resetForPool()
        _ = object.resetEmptyObjectFieldsForPool(heap ?? JSThreadHeap.unretained.takeUnretainedValue())
        targetPool.pushUnmanaged(object: .passRetained(object), promise: .passRetained(slots))
    }

    @inline(__always)
    private func recycleHandlerIfUnique(_ handler: inout JSObject?, in heap: JSThreadHeap) {
        guard realm.allowsObjectPooling, var object = handler else {
            handler = nil
            return
        }
        handler = nil
        guard object.isPoolable, object.realm === realm, isKnownUniquelyReferenced(&object) else {
            return
        }
        let ref = Unmanaged.passRetained(object)
        _ = consume object
        realm.recycleUnmanaged(ref, in: heap)
    }

    /// Takes the value out of `slot` (leaving `.undefined`) and recycles it into the promise pool if
    /// it is a uniquely owned pristine native Promise.
    @inline(__always)
    func recyclePromiseSlotIfUnique(_ slot: UnsafeMutablePointer<JSValue>) {
        guard slot.isObject else {
            slot.end()
            return
        }
        if realm.allowsObjectPooling, slot.knownObject.isOnlyReference {
            var candidate: JSObject?
            if case .object(let object) = slot.take() { candidate = object }
            recyclePromiseIfUnique(&candidate)
            return
        }
        slot.end()
    }

    /// Whether `handler` could observe `activeReferrer` from the call site that attached it.
    /// A compiled script function carrying its own `code.referrer` always shadows `state.referrer`
    /// in `activeReferrer`, so capturing or restoring a reaction referrer is unobservable.
    @inline(__always)
    private static func needsReactionReferrer(_ handler: JSReactionHandler) -> Bool {
        guard case .function(let object) = handler else { return false }
        if object.kind == .function {
            let function = unsafeDowncast(object, to: JSFunction.self)
            if !function.isNative {
                if let code = function.code, code._withUnsafeGuaranteedRef({ $0.referrer != nil }) {
                    return false
                }
                if let nodeRef = function.nodeRef,
                    nodeRef._withUnsafeGuaranteedRef({ $0.compiled?.referrer != nil })
                {
                    return false
                }
            }
        }
        return true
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
            // A call with two undefined arguments leaves both slots available.
            // Validate callability only after the constructor has finished.
            guard case .undefined = functions.resolve, case .undefined = functions.reject else {
                throw JSError.type("Promise capability executor called more than once")
            }
            functions.resolve = arguments.at(0)
            functions.reject = arguments.at(1)
            return .undefined
        }
        guard case .object(let promise) = try construct(object, [.object(executor)]),
            case .object(let resolve) = functions.resolve, resolve.isCallable,
            case .object(let reject) = functions.reject, reject.isCallable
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
            destination: capability.map { .capability($0) } ?? .none,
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
        try performPromiseThen(
            promise,
            onFulfilled: onFulfilled,
            onRejected: onRejected,
            destination: target.map { .promise($0) } ?? .none,
            referrerCache: referrerCache
        )
    }

    private func performPromiseThen(
        _ promise: JSObject,
        onFulfilled: JSValue,
        onRejected: JSValue,
        destination: JSPromiseReactionDestination,
        referrerCache: JSReferrerCache?
    ) throws {
        let slots = try requirePromise(.object(promise), "Promise.prototype.then").slots
        let fulfillHandler = JSReactionHandler(onFulfilled)
        let rejectHandler = JSReactionHandler(onRejected)
        switch slots.state {
        case .pending:
            guard slots.pendingReactionCount < limits.maximumQueuedJobs else {
                throw JSError.budgetExceeded("maximumQueuedJobs reached")
            }
            let needsReferrer =
                Self.needsReactionReferrer(fulfillHandler) || Self.needsReactionReferrer(rejectHandler)
            let referrer =
                needsReferrer
                ? (referrerCache.map { $0.box(for: activeReferrer) }
                    ?? activeReferrer.map(JSReferrerBox.init))
                : nil
            if slots.hasFirst || slots.hasExtra || referrer != nil, !promise.isRegistered {
                promise.registerInRealm()
            }
            slots.appendReaction(
                fulfill: fulfillHandler,
                reject: rejectHandler,
                destination: destination,
                referrer: referrer
            )
        case .fulfilled:
            let referrer =
                Self.needsReactionReferrer(fulfillHandler)
                ? (referrerCache.map { $0.box(for: activeReferrer) }
                    ?? activeReferrer.map(JSReferrerBox.init))
                : nil
            try enqueuePromiseReaction(
                JSPromiseReaction(
                    kind: .fulfill,
                    handler: fulfillHandler,
                    destination: destination,
                    referrer: referrer
                ),
                argument: slots.result
            )
        case .rejected:
            let referrer =
                Self.needsReactionReferrer(rejectHandler)
                ? (referrerCache.map { $0.box(for: activeReferrer) }
                    ?? activeReferrer.map(JSReferrerBox.init))
                : nil
            try enqueuePromiseReaction(
                JSPromiseReaction(
                    kind: .reject,
                    handler: rejectHandler,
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
        guard case .object(let object) = value else { return try enqueue(handler, .next, value) }
        let promise: JSObject
        let slots: JSPromise
        if object.kind == .promise, object.realm === realm,
            object.shape.isEmptyRoot, isNativePromisePrototype(object),
            promiseConstructorGuard?.holds() == true,
            let existingSlots = object.promise
        {
            promise = object
            slots = existingSlots
        } else {
            promise = try promiseResolve(value)
            slots = try requirePromise(.object(promise), "await").slots
        }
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

    /// Stack-allocated reusable frame-stack window for consecutive plain bytecode handlers inside
    /// `runPromiseReaction`, avoiding closure capture boxing and per-link frame reservation.
    private struct ReactionFrameSession {
        var reserved: UnsafeMutablePointer<JSValue>? = nil
        var totalSize = 0
        var regCapacity = 0
        var frame: JSFramePointer? = nil
        var caller: JSFramePointer? = nil
        var callerDepth = 0
        var callerStrict = false
        var sourceDepth = 0

        @inline(__always)
        mutating func invoke(
            _ handler: JSObject,
            argument: JSValue,
            in interpreter: JSInterpreter
        ) throws -> JSValue {
            if let (codeRef, closureRaw) = Self.plainCode(of: handler) {
                let canUseSession = codeRef._withUnsafeGuaranteedRef { code in
                    code.isCalledPlainly && (reserved == nil || code.registerCount <= regCapacity)
                }
                if canUseSession {
                    let state = interpreter.executionState
                    if reserved == nil {
                        try interpreter.checkStack()
                        let regCount = codeRef._withUnsafeGuaranteedRef { max($0.registerCount, 8) }
                        let registersOffset = 1 &- JSBytecode.functionRegister
                        let size = registersOffset &+ regCount
                        let mem = try state.pointee.frameStack.reserve(size)
                        do {
                            let allocatedFrame = try state.pointee.frameStack.push()
                            state.pointee.frameStack.leave(allocatedFrame)
                            frame = allocatedFrame
                        } catch {
                            state.pointee.frameStack.release(mem, count: size)
                            throw error
                        }
                        reserved = mem
                        totalSize = size
                        regCapacity = regCount
                        caller = state.pointee.frame
                        callerDepth = state.pointee.callDepth
                        callerStrict = state.pointee.strict
                        sourceDepth = state.pointee.sourceDepth
                    }
                    guard callerDepth < interpreter.limits.maximumCallDepth else {
                        throw JSError.range("maximumCallDepth reached")
                    }
                    let mem = reserved.unsafelyUnwrapped
                    let resultSlot = mem
                    let window = mem + 1
                    let arguments = window - JSBytecode.functionRegister
                    let callerTop = mem + totalSize
                    let activeFrame = frame.unsafelyUnwrapped
                    let (paramCount, calleeStrict, entrySteps, words) = codeRef._withUnsafeGuaranteedRef {
                        ($0.parameterCount, $0.strict, $0.entrySteps, UnsafePointer($0.words))
                    }
                    window.initialize(to: .object(handler))
                    if paramCount > 0 {
                        withUnsafePointer(to: argument) { ptr in
                            if ptr.isPlain {
                                arguments.words.pointee = ptr.words.pointee
                            } else {
                                arguments.initialize(to: argument)
                            }
                        }
                    }
                    state.pointee.frameStack.enter(activeFrame)
                    activeFrame.start(
                        codeRef,
                        at: words,
                        registers: arguments,
                        scope: closureRaw,
                        flags: .isEntry,
                        callerIsStrict: callerStrict,
                        callerStep: 4,
                        callerTop: callerTop,
                        result: resultSlot,
                        caller: caller,
                        sourceDepth: sourceDepth
                    )
                    state.pointee.callDepth = callerDepth &+ 1
                    state.pointee.strict = calleeStrict
                    state.pointee.frame = activeFrame
                    do {
                        try interpreter.charge(entrySteps)
                        try interpreter.execute(activeFrame)
                    } catch {
                        interpreter.snapshotUnwinding()
                        interpreter.unwind(to: caller)
                        state.pointee.frameStack.top = callerTop
                        if !window.isPlain { window.end() }
                        throw error
                    }
                    if !window.isPlain { window.end() }
                    return resultSlot.take()
                }
            }
            return try interpreter.invokeReactionHandler(handler, argument: argument)
        }

        @inline(__always)
        private static func plainCode(
            of object: JSObject
        ) -> (code: Unmanaged<JSBytecode>, closure: UnsafeMutableRawPointer)? {
            guard object.kind == .function else { return nil }
            let function = unsafeDowncast(object, to: JSFunction.self)
            guard !function.isNative, let closureRef = function.closureRef else { return nil }
            if let code = function.code {
                return (code, closureRef.toOpaque())
            }
            guard let nodeRef = function.nodeRef else { return nil }
            return closureRef._withUnsafeGuaranteedRef { closure in
                guard !closure.hasWith else { return nil }
                return nodeRef._withUnsafeGuaranteedRef { node in
                    guard let compiled = node.compiled else { return nil }
                    let ref = Unmanaged.passUnretained(compiled)
                    function.code = ref
                    return (ref, closureRef.toOpaque())
                }
            }
        }

        @inline(__always)
        func release(in interpreter: JSInterpreter) {
            if let reserved {
                interpreter.executionState.pointee.frameStack.release(reserved, count: totalSize)
            }
        }
    }

    private func runPromiseReaction(_ reaction: JSPromiseReaction, argument: JSValue) throws {
        var currentKind = reaction.kind
        var currentHandler = reaction.handler
        var currentDestination = reaction.destination
        var currentReferrer = reaction.referrer
        var currentArgument = argument
        let state = executionState
        let canChainUnbounded = limits.maximumJobsPerCheckpoint == .max
        let promisePool = JSPromisePool.current()
        let heap = JSThreadHeap.unretained.takeUnretainedValue()
        var session = ReactionFrameSession()
        defer { session.release(in: self) }

        while true {
            var target: JSObject?
            switch currentDestination {
            case .promise(let object):
                target = object
                currentDestination = .none
            case .none:
                target = nil
            case .combinator(let combinatorState, let index):
                currentDestination = .none
                try runCombinatorReaction(
                    state: combinatorState,
                    index: index,
                    fulfilled: currentKind == .fulfill,
                    value: currentArgument
                )
                return
            case .capability(let capability):
                currentDestination = .none
                let value: JSValue
                var handler: JSObject?
                if case .function(let fn) = currentHandler { handler = fn }
                currentHandler = .none
                if let activeHandler = handler {
                    let needsCodeState =
                        currentReferrer != nil || state.pointee.referrer != nil
                        || state.pointee.frame != state.pointee.referrerFrame
                    if needsCodeState {
                        let saved = beginCode(strict: strict, referrer: currentReferrer?.value)
                        defer { endCode(saved) }
                        do {
                            value = try invokeReactionHandler(activeHandler, argument: currentArgument)
                        } catch {
                            guard let reason = catchValue(for: error) else { throw error }
                            try callResolver(capability.reject, with: reason)
                            return
                        }
                    } else {
                        do {
                            value = try invokeReactionHandler(activeHandler, argument: currentArgument)
                        } catch {
                            guard let reason = catchValue(for: error) else { throw error }
                            try callResolver(capability.reject, with: reason)
                            return
                        }
                    }
                    try callResolver(capability.resolve, with: value)
                } else {
                    switch currentKind {
                    case .fulfill: try callResolver(capability.resolve, with: currentArgument)
                    case .reject: try callResolver(capability.reject, with: currentArgument)
                    }
                }
                return
            }

            let value: JSValue
            var handler: JSObject?
            if case .function(let fn) = currentHandler { handler = fn }
            currentHandler = .none
            if handler != nil {
                let needsCodeState =
                    currentReferrer != nil || state.pointee.referrer != nil
                    || state.pointee.frame != state.pointee.referrerFrame
                if needsCodeState {
                    let saved = beginCode(strict: strict, referrer: currentReferrer?.value)
                    defer { endCode(saved) }
                    do {
                        value = try session.invoke(handler!, argument: currentArgument, in: self)
                    } catch {
                        recycleHandlerIfUnique(&handler, in: heap)
                        guard let target, let reason = catchValue(for: error) else { throw error }
                        try rejectPromise(target, reason: reason)
                        return
                    }
                } else {
                    do {
                        value = try session.invoke(handler!, argument: currentArgument, in: self)
                    } catch {
                        recycleHandlerIfUnique(&handler, in: heap)
                        guard let target, let reason = catchValue(for: error) else { throw error }
                        try rejectPromise(target, reason: reason)
                        return
                    }
                }
                recycleHandlerIfUnique(&handler, in: heap)
            } else {
                currentHandler = .none
                guard let target else { return }
                switch currentKind {
                case .fulfill:
                    if case .object = currentArgument {
                        try resolvePromise(target, with: currentArgument)
                        return
                    }
                    value = currentArgument
                case .reject:
                    try rejectPromise(target, reason: currentArgument)
                    return
                }
            }

            guard target != nil else { return }
            if case .object = value {
                try resolvePromise(target!, with: value)
                return
            }
            var shouldChain = false
            do {
                guard var slots = target!.promise, slots.state == .pending else { return }
                // When this reaction settles a promise with a single downstream reaction and the
                // microtask queue is otherwise empty, run that next reaction in place without
                // boxing a JSJob or churning the checkpoint loop.
                if slots.hasFirst, !slots.hasExtra, canChainUnbounded, pendingJobCount == 0,
                    realm.allowsObjectPooling
                {
                    switch slots.firstFulfill {
                    case .function, .none:
                        slots.takeFirstFulfillInto(&currentHandler, &currentDestination)
                        shouldChain = true
                    case .resume, .unwrap:
                        break
                    }
                }
                if shouldChain {
                    // If `target` is uniquely owned and poolable, no JS or host observer can ever
                    // inspect its settled state before we immediately recycle it below.
                    var targetObj = target!
                    target = nil
                    if !promisePool.isFull,
                        isKnownUniquelyReferenced(&targetObj),
                        targetObj.kind == .promise,
                        targetObj.realm === realm,
                        !targetObj.isRegistered,
                        !targetObj.holdsObjects,
                        targetObj.hasNoStoredValues,
                        targetObj.extra == nil,
                        targetObj.shape.isEmptyRoot,
                        !targetObj.isWeakKey,
                        targetObj.allowsPrivateElements,
                        isNativePromisePrototype(targetObj),
                        slots.rejectionID == 0
                    {
                        targetObj.clearBuiltinSlots()
                        if isKnownUniquelyReferenced(&slots) {
                            slots.isHandled = false
                            slots.isGeneratorRequest = false
                            _ = targetObj.resetEmptyObjectFieldsForPool(heap)
                            promisePool.pushUnmanaged(
                                object: .passRetained(targetObj),
                                promise: .passRetained(slots)
                            )
                        }
                    } else {
                        slots.state = .fulfilled
                        slots.result = value
                    }
                } else {
                    slots.state = .fulfilled
                    slots.result = value
                    if slots.hasFirst {
                        try slots.enqueueFirstAndClear(for: .fulfilled, result: value) {
                            nextReaction,
                            settled in
                            try enqueueSettled(nextReaction, isFulfilled: true, result: settled)
                        }
                    }
                    if let extra = slots.takeExtraAndClear(for: .fulfilled) {
                        for nextReaction in extra {
                            try enqueueSettled(nextReaction, isFulfilled: true, result: value)
                        }
                    }
                }
            }
            if !shouldChain {
                recyclePromiseIfUnique(&target, pool: promisePool, heap: heap)
                return
            }
            sourceStack?.unwinding = nil
            currentKind = .fulfill
            currentReferrer = nil
            withUnsafePointer(to: value) { src in
                withUnsafeMutablePointer(to: &currentArgument) { dst in
                    if src.isPlain && dst.isPlain {
                        dst.words.pointee = src.words.pointee
                    } else {
                        dst.store(value)
                    }
                }
            }
        }
    }

    @inline(__always)
    private func invokeReactionHandler(_ handler: JSObject, argument: JSValue) throws -> JSValue {
        if let code = handler.enteredCode {
            return try code._withUnsafeGuaranteedRef { code in
                let count = code.entry.takesEveryArgument ? 1 : min(1, code.parameterCount)
                return try run(code, handler, count: count) { registers in
                    if count > 0 { registers.initialize(to: argument) }
                    return .undefined
                }
            }
        }
        return try callBack(.object(handler), this: .undefined, count: 1) { _ in argument }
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

    private func makeFinallyHandler(
        _ onFinally: JSValue,
        constructor: JSObject,
        forwardsRejection: Bool
    ) -> JSObject {
        let callback = JSPromiseFinally(
            onFinally,
            constructor: constructor,
            forwardsRejection: forwardsRejection
        )
        return makeBuiltin("", 1, capturing: callback) { callback, interpreter, arguments in
            let result = try interpreter.call(callback.value, this: .undefined, [])
            let targetConstructor = callback.constructor ?? interpreter.promiseConstructor!
            let settled = try interpreter.promiseResolve(.object(targetConstructor), result)
            let settlement = JSPromiseFinally(
                arguments.at(0),
                forwardsRejection: callback.forwardsRejection
            )
            let forward = interpreter.makeBuiltin("", 0, capturing: settlement) { settlement, _, _ in
                if settlement.forwardsRejection { throw JSThrow(value: settlement.value) }
                return settlement.value
            }
            let then = try interpreter.getValue(.object(settled), "then")
            return try interpreter.call(then, this: .object(settled), [.object(forward)])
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
        state: JSPromiseCombinatorState,
        index: Int,
        fulfilled: Bool,
        value: JSValue
    ) throws {
        switch state.kind {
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

    /// A user-defined then can observe the identity of the result callbacks.
    /// Materialize the native pair only on this path and share its settlement
    /// guard with any reactions already queued for the same result.
    private func combinatorHandlers(_ state: JSPromiseCombinatorState, index: Int) -> (JSObject, JSObject) {
        func capability() -> JSPromiseCapability {
            switch state.target {
            case .capability(let result): return result
            case .promise(let promise):
                let pair = makePromiseResolvers(for: promise)
                let result = JSPromiseCapability(promise: promise, resolve: pair.resolve, reject: pair.reject)
                state.target = .capability(result)
                return result
            }
        }

        if state.kind == .race {
            let result = capability()
            return (result.resolve, result.reject)
        }
        let element = JSPromiseCombinatorElement(state, index: index)
        func handler(fulfilled: Bool) -> JSObject {
            makeBuiltin("", 1, capturing: element) { element, interpreter, arguments in
                guard !element.wasCalled else { return .undefined }
                element.wasCalled = true
                try interpreter.runCombinatorReaction(
                    state: element.state,
                    index: element.index,
                    fulfilled: fulfilled,
                    value: arguments.at(0)
                )
                return .undefined
            }
        }
        if state.kind == .all { return (handler(fulfilled: true), capability().reject) }
        if state.kind == .any { return (capability().resolve, handler(fulfilled: false)) }
        return (handler(fulfilled: true), handler(fulfilled: false))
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
            state = JSPromiseCombinatorState(kind: kind, target: .promise(makeNativePromise()))
        } else {
            state = JSPromiseCombinatorState(
                kind: kind,
                target: .capability(try newPromiseCapability(constructor))
            )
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
                    if resolveIsIntrinsic, !isObjectValue, hasIntrinsicThen() {
                        try enqueuePromiseReaction(
                            JSPromiseReaction(
                                kind: .fulfill,
                                handler: .none,
                                destination: .combinator(state, index),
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
                        object.shape.isEmptyRoot, isNativePromisePrototype(object)
                    {
                        let destination: JSPromiseReactionDestination = .combinator(state, index)
                        switch slots.state {
                        case .pending:
                            guard slots.pendingReactionCount < limits.maximumQueuedJobs else {
                                throw JSError.budgetExceeded("maximumQueuedJobs reached")
                            }
                            if !object.isRegistered { object.registerInRealm() }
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
                    let (fulfill, reject) = combinatorHandlers(state, index: index)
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

    private static let directPromiseResolve: JSDirectBody = { arguments, count, result, rawInterpreter in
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

    private static let directPromiseReject: JSDirectBody = { arguments, count, result, rawInterpreter in
        let args = arguments.assumingMemoryBound(to: JSValue.self)
        let receiver = args - 1
        guard receiver.isObject else { return false }
        let interpreter = Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter).takeUnretainedValue()
        guard let ctor = interpreter.promiseConstructor,
            receiver.knownObject._withUnsafeGuaranteedRef({ $0 === ctor })
        else { return false }
        let reason = count > 0 ? args.pointee : .undefined
        return JSDirect.store(.object(interpreter.makeRejectedPromise(reason)), in: result)
    }

    @inline(__always)
    private static func handlerFromSlot(_ slot: UnsafePointer<JSValue>) -> JSReactionHandler {
        guard slot.isObject else { return .none }
        return slot.knownObject._withUnsafeGuaranteedRef { object in
            object.isCallable ? .function(object) : .none
        }
    }

    @inline(__always)
    private static func directPerformThen(
        _ receiver: UnsafePointer<JSValue>,
        onFulfilled: UnsafePointer<JSValue>?,
        onRejected: UnsafePointer<JSValue>?,
        result: UnsafeMutableRawPointer,
        rawInterpreter: UnsafeRawPointer
    ) -> Bool {
        guard receiver.isObject else { return false }
        let interpreter = Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter).takeUnretainedValue()
        return receiver.knownObject._withUnsafeGuaranteedRef { promise in
            guard promise.kind == .promise,
                promise.shape.isEmptyRoot,
                interpreter.isNativePromisePrototype(promise),
                interpreter.promiseConstructorGuard?.holds() == true,
                interpreter.promiseSpeciesGuard?.holds() == true,
                let slots = promise.promise
            else { return false }
            switch slots.state {
            case .pending:
                guard slots.pendingReactionCount < interpreter.limits.maximumQueuedJobs else {
                    return false
                }
                let fulfillHandler = onFulfilled.map(handlerFromSlot) ?? .none
                if onRejected == nil {
                    let referrer: JSReferrerBox? =
                        JSInterpreter.needsReactionReferrer(fulfillHandler)
                        ? (interpreter.activeReferrer.map { JSReferrerCache.current().box(for: $0) } ?? nil)
                        : nil
                    let target = interpreter.makeNativePromise()
                    // A single reaction to a fresh target with script/native handlers cannot close a
                    // cycle without crossing an already-registered scope or object (CycleCollection
                    // enrolls unregistered objects reachable from registered holders).
                    if !slots.hasFirst, !slots.hasExtra, referrer == nil {
                        slots.setFirstFulfillReaction(
                            fulfill: fulfillHandler,
                            destination: .promise(target)
                        )
                    } else {
                        if !promise.isRegistered { promise.registerInRealm() }
                        slots.appendReaction(
                            fulfill: fulfillHandler,
                            reject: .none,
                            destination: .promise(target),
                            referrer: referrer
                        )
                    }
                    slots.isHandled = true
                    return JSDirect.store(.object(consume target), in: result)
                }
                let rejectHandler = onRejected.map(handlerFromSlot) ?? .none
                let referrer: JSReferrerBox? =
                    (JSInterpreter.needsReactionReferrer(fulfillHandler)
                        || JSInterpreter.needsReactionReferrer(rejectHandler))
                    ? (interpreter.activeReferrer.map { JSReferrerCache.current().box(for: $0) } ?? nil)
                    : nil
                let target = interpreter.makeNativePromise()
                if !slots.hasFirst, !slots.hasExtra, referrer == nil {
                    slots.setFirstReaction(
                        fulfill: fulfillHandler,
                        reject: rejectHandler,
                        destination: .promise(target)
                    )
                } else {
                    if !promise.isRegistered { promise.registerInRealm() }
                    slots.appendReaction(
                        fulfill: fulfillHandler,
                        reject: rejectHandler,
                        destination: .promise(target),
                        referrer: referrer
                    )
                }
                slots.isHandled = true
                return JSDirect.store(.object(consume target), in: result)
            case .fulfilled:
                guard interpreter.pendingJobCount < interpreter.limits.maximumQueuedJobs else {
                    return false
                }
                let fulfillHandler = onFulfilled.map(handlerFromSlot) ?? .none
                let referrer: JSReferrerBox? =
                    JSInterpreter.needsReactionReferrer(fulfillHandler)
                    ? (interpreter.activeReferrer.map { JSReferrerCache.current().box(for: $0) } ?? nil)
                    : nil
                let target = interpreter.makeNativePromise()
                try! interpreter.enqueuePromiseReaction(
                    JSPromiseReaction(
                        kind: .fulfill,
                        handler: fulfillHandler,
                        destination: .promise(target),
                        referrer: referrer
                    ),
                    argument: slots.result
                )
                slots.isHandled = true
                return JSDirect.store(.object(consume target), in: result)
            case .rejected:
                guard interpreter.pendingJobCount < interpreter.limits.maximumQueuedJobs,
                    slots.isHandled || interpreter.promiseRejectionTracker == nil
                else { return false }
                let rejectHandler = onRejected.map(handlerFromSlot) ?? .none
                let referrer: JSReferrerBox? =
                    JSInterpreter.needsReactionReferrer(rejectHandler)
                    ? (interpreter.activeReferrer.map { JSReferrerCache.current().box(for: $0) } ?? nil)
                    : nil
                let target = interpreter.makeNativePromise()
                try! interpreter.enqueuePromiseReaction(
                    JSPromiseReaction(
                        kind: .reject,
                        handler: rejectHandler,
                        destination: .promise(target),
                        referrer: referrer
                    ),
                    argument: slots.result
                )
                slots.isHandled = true
                return JSDirect.store(.object(consume target), in: result)
            }
        }
    }

    private static let directPromiseThen: JSDirectBody = { arguments, count, result, rawInterpreter in
        let args = arguments.assumingMemoryBound(to: JSValue.self)
        return JSInterpreter.directPerformThen(
            args - 1,
            onFulfilled: count > 0 ? args : nil,
            onRejected: count > 1 ? args + 1 : nil,
            result: result,
            rawInterpreter: rawInterpreter
        )
    }

    private static let directPromiseCatch: JSDirectBody = { arguments, count, result, rawInterpreter in
        let interpreter = Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter).takeUnretainedValue()
        guard interpreter.promiseThenGuard?.holds() == true else { return false }
        let args = arguments.assumingMemoryBound(to: JSValue.self)
        return JSInterpreter.directPerformThen(
            args - 1,
            onFulfilled: nil,
            onRejected: count > 0 ? args : nil,
            result: result,
            rawInterpreter: rawInterpreter
        )
    }

    @inline(__always)
    private static func directCombinator(
        _ kind: JSPromiseCombinator,
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ rawInterpreter: UnsafeRawPointer
    ) -> Bool {
        guard count >= 1 else { return false }
        let args = arguments.assumingMemoryBound(to: JSValue.self)
        let receiver = args - 1
        guard receiver.isObject else { return false }
        let interpreter = Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter).takeUnretainedValue()
        guard let ctor = interpreter.promiseConstructor,
            receiver.knownObject._withUnsafeGuaranteedRef({ $0 === ctor }),
            interpreter.promiseThenGuard?.holds() == true,
            interpreter.promiseConstructorGuard?.holds() == true,
            case .data(.object(let resolveFn))? = ctor.ownProperty(.string("resolve"))?.slot,
            resolveFn.realm === interpreter.realm,
            let resolveDirect = resolveFn.asFunction?.native?.direct,
            unsafeBitCast(resolveDirect, to: UnsafeRawPointer.self)
                == unsafeBitCast(JSInterpreter.directPromiseResolve, to: UnsafeRawPointer.self),
            let array = interpreter.pristineArray(args.pointee, reading: 0),
            array.elements.isComplete,
            array.arrayLength == array.elements.count
        else { return false }
        let elementCount = array.elements.count
        guard elementCount > 0, elementCount <= interpreter.limits.maximumQueuedJobs else {
            return false
        }
        // Pre-validate that every element is a primitive or an unmodified native Promise and
        // that enqueueing reactions cannot hit maximumQueuedJobs.
        var jobsToEnqueue = 0
        for index in 0..<elementCount {
            let value = array.elements[index]
            if case .object(let object) = value {
                guard object.kind == .promise, object.realm === interpreter.realm,
                    let slots = object.promise,
                    object.shape.isEmptyRoot, interpreter.isNativePromisePrototype(object)
                else { return false }
                if slots.state == .pending {
                    guard slots.pendingReactionCount < interpreter.limits.maximumQueuedJobs else {
                        return false
                    }
                } else {
                    jobsToEnqueue &+= 1
                }
            } else {
                jobsToEnqueue &+= 1
            }
        }
        guard interpreter.pendingJobCount &+ jobsToEnqueue <= interpreter.limits.maximumQueuedJobs else {
            return false
        }
        let promiseObj = interpreter.makeNativePromise()
        let state = JSPromiseCombinatorState(kind: kind, target: .promise(promiseObj))
        if kind != .race {
            state.values = Array(repeating: .undefined, count: elementCount)
            state.remaining = elementCount
        }
        for index in 0..<elementCount {
            let value = array.elements[index]
            let destination: JSPromiseReactionDestination = .combinator(state, index)
            if case .object(let object) = value, let slots = object.promise {
                switch slots.state {
                case .pending:
                    if !object.isRegistered { object.registerInRealm() }
                    slots.appendReaction(
                        fulfill: .none,
                        reject: .none,
                        destination: destination,
                        referrer: nil
                    )
                case .fulfilled:
                    try! interpreter.enqueuePromiseReaction(
                        JSPromiseReaction(
                            kind: .fulfill,
                            handler: .none,
                            destination: destination,
                            referrer: nil
                        ),
                        argument: slots.result
                    )
                case .rejected:
                    try! interpreter.enqueuePromiseReaction(
                        JSPromiseReaction(
                            kind: .reject,
                            handler: .none,
                            destination: destination,
                            referrer: nil
                        ),
                        argument: slots.result
                    )
                    if !slots.isHandled { interpreter.promiseRejectionTracker?(.handled(object)) }
                }
                slots.isHandled = true
            } else {
                try! interpreter.enqueuePromiseReaction(
                    JSPromiseReaction(
                        kind: .fulfill,
                        handler: .none,
                        destination: destination,
                        referrer: nil
                    ),
                    argument: value
                )
            }
        }
        return JSDirect.store(.object(promiseObj), in: result)
    }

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
        defineSpeciesGetter(on: promise)
        promiseConstructorGuard = JSPropertyGuard(promisePrototype, ["constructor"])
        promiseSpeciesGuard = JSPropertyGuard(promise, [.symbol(symbols.species)])

        let intrinsicResolve = method(promise, "resolve", 1, direct: Self.directPromiseResolve) {
            interpreter,
            this,
            arguments,
            _ in
            .object(try interpreter.promiseResolve(this, arguments.at(0)))
        }
        method(promise, "reject", 1, direct: Self.directPromiseReject) { interpreter, this, arguments, _ in
            if case .object(let object) = this, object === interpreter.promiseConstructor {
                return .object(interpreter.makeRejectedPromise(arguments.at(0)))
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
        let intrinsicThen = method(promisePrototype, "then", 2, direct: Self.directPromiseThen) {
            interpreter,
            this,
            arguments,
            _ in
            let record = try interpreter.requirePromise(this, "Promise.prototype.then")
            let ctor: JSObject
            if record.object.shape.isEmptyRoot,
                interpreter.isNativePromisePrototype(record.object),
                interpreter.promiseConstructorGuard?.holds() == true,
                interpreter.promiseSpeciesGuard?.holds() == true
            {
                ctor = promise
            } else {
                ctor = try interpreter.speciesConstructor(record.object, default: promise)
            }
            if ctor === promise {
                return .object(
                    try interpreter.performPromiseThen(
                        record.object,
                        onFulfilled: arguments.at(0),
                        onRejected: arguments.at(1),
                        referrerCache: referrerCache
                    )
                )
            }
            let capability = try interpreter.newPromiseCapability(.object(ctor))
            try interpreter.performPromiseThen(
                record.object,
                onFulfilled: arguments.at(0),
                onRejected: arguments.at(1),
                destination: .capability(capability),
                referrerCache: referrerCache
            )
            return .object(capability.promise)
        }
        promiseThenGuard = JSPropertyGuard(promisePrototype, ["then"])
        method(
            promise,
            "all",
            1,
            direct: { arguments, count, result, rawInterpreter in
                JSInterpreter.directCombinator(.all, arguments, count, result, rawInterpreter)
            }
        ) {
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
        method(
            promise,
            "allSettled",
            1,
            direct: { arguments, count, result, rawInterpreter in
                JSInterpreter.directCombinator(.allSettled, arguments, count, result, rawInterpreter)
            }
        ) {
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
        method(
            promise,
            "race",
            1,
            direct: { arguments, count, result, rawInterpreter in
                JSInterpreter.directCombinator(.race, arguments, count, result, rawInterpreter)
            }
        ) {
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
        method(
            promise,
            "any",
            1,
            direct: { arguments, count, result, rawInterpreter in
                JSInterpreter.directCombinator(.any, arguments, count, result, rawInterpreter)
            }
        ) {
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
        method(promisePrototype, "catch", 1, direct: Self.directPromiseCatch) {
            interpreter,
            this,
            arguments,
            _ in
            let then = try interpreter.getValue(this, "then")
            return try interpreter.call(then, this: this, [.undefined, arguments.at(0)])
        }
        method(promisePrototype, "finally", 1) { interpreter, this, arguments, _ in
            let promiseObject = try interpreter.requireObject(this, "Promise.prototype.finally")
            let ctor = try interpreter.speciesConstructor(promiseObject, default: promise)
            let onFinally = arguments.at(0)
            guard JSInterpreter.isCallable(onFinally) else {
                let then = try interpreter.getValue(this, "then")
                return try interpreter.call(then, this: this, [onFinally, onFinally])
            }
            let fulfill = interpreter.makeFinallyHandler(
                onFinally,
                constructor: ctor,
                forwardsRejection: false
            )
            let reject = interpreter.makeFinallyHandler(onFinally, constructor: ctor, forwardsRejection: true)
            let then = try interpreter.getValue(this, "then")
            return try interpreter.call(then, this: this, [.object(fulfill), .object(reject)])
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
        if promise.shape.isEmptyRoot, isNativePromisePrototype(promise),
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
            if promise.kind == .promise, promise.realm === realm {
                if promise.shape.isEmptyRoot, isNativePromisePrototype(promise),
                    promiseConstructorGuard?.holds() == true
                {
                    return promise
                }
                if case .object(let constructor) = try constructor(of: promise),
                    constructor === promiseConstructor
                {
                    return promise
                }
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
