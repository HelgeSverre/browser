import DOM
import JavaScript

/// A native consumer runs before the abort event, even if script stops propagation.
protocol AbortAlgorithm: JSReferenceHolder {
    func abort(reason: JSValue) throws
}

final class ScriptAbortSignal: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    private weak var realm: JSContext?
    private final class Source {
        weak var signal: ScriptAbortSignal?

        // A timeout can still abort a live dependent even if the caller
        // discarded the source. A controller owns its own signal instead.
        init(_ signal: ScriptAbortSignal) {
            self.signal = signal
            signal.entry?.followers += 1
        }

        deinit { signal?.entry?.followers -= 1 }
    }

    /// The timer or the set of sources owns a single weak entry, retaining
    /// the signal while it has observers, abort algorithms or live followers.
    private final class Entry: JSReferenceHolder {
        weak var object: JSObject?
        private var retained: JSObject?
        var observed = false {
            didSet { update() }
        }
        var followers = 0 {
            didSet { update() }
        }

        private func update() {
            retained = observed || followers > 0 ? object : nil
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            if let retained { graph.visit(.object(retained)) }
        }
    }

    private var sources: [Source]?
    private weak var entry: Entry?
    private var dependents: [Entry] = []
    private var algorithms: [any AbortAlgorithm] = [] {
        didSet { updateObservation() }
    }
    var taskState: ScriptTaskSignal? {
        didSet { updateObservation() }
    }
    private(set) var reason: JSValue = .undefined
    var aborted: Bool {
        if case .undefined = reason { return false }
        return true
    }

    private init(in context: JSContext, events: EventInterfaces) {
        realm = context
        listeners = events.listeners.forSingleTarget()
    }

    private static func make(
        in context: JSContext,
        events: EventInterfaces,
        prototype: JSObject? = nil
    ) -> (JSObject, ScriptAbortSignal) {
        let object = context.makeHostObject(prototype: prototype ?? events.signalPrototype)
        let signal = ScriptAbortSignal(in: context, events: events)
        object.hostState = signal
        return (object, signal)
    }

    static func require(_ value: JSValue, in context: JSContext) throws -> ScriptAbortSignal {
        guard case .object(let object) = value, let signal = object.hostState as? ScriptAbortSignal,
            signal.realm === context
        else { throw JSError.type("Expected an AbortSignal") }
        return signal
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(reason)
        listeners.visitReferences(&graph)
        dependents.claimStorage()
        for dependent in dependents { graph.visit(record: dependent) }
        algorithms.claimStorage()
        for algorithm in algorithms { graph.visit(record: algorithm) }
        if let taskState { graph.visit(record: taskState) }
    }

    private func updateObservation() {
        let taskObserved = taskState?.isObserved ?? false
        entry?.observed = listeners.observes("abort") || !algorithms.isEmpty || taskObserved
        taskState?.updateRetention(observed: taskObserved || listeners.observes("prioritychange"))
    }

    func ensureListenerObservation() {
        listeners.didChange = { [weak self] in self?.updateObservation() }
    }

    private func observe(_ object: JSObject) -> Entry {
        let entry = Entry()
        entry.object = object
        self.entry = entry
        listeners.didChange = { [weak self] in self?.updateObservation() }
        return entry
    }

    /// Subscribe or synchronously observe the existing reason. An already
    /// aborted signal never retains a new algorithm.
    func add(_ algorithm: any AbortAlgorithm) throws {
        if aborted { return try algorithm.abort(reason: reason) }
        guard !algorithms.contains(where: { $0 === algorithm }) else { return }
        algorithms.append(algorithm)
    }

    func remove(_ algorithm: any AbortAlgorithm) {
        algorithms.removeAll { $0 === algorithm }
    }

    private func setReason(_ value: JSValue, in context: JSContext) throws {
        if case .undefined = value {
            reason = try context.rejectionValue(
                for: JSHostException("AbortError", "The operation was aborted")
            )
        } else {
            reason = value
        }
    }

    /// A getter or iterator may yield a fresh timeout. The timer holds the
    /// wrapper weakly until the first follower is registered.
    struct Parent {
        private let wrapper: JSValue
        let signal: ScriptAbortSignal

        init(_ value: JSValue, in context: JSContext) throws {
            signal = try ScriptAbortSignal.require(value, in: context)
            wrapper = value
        }
    }

    /// Follow the original sources directly, in insertion order. Intermediate
    /// signals can disappear without breaking propagation or growing the stack.
    static func dependent(
        on parents: [Parent],
        in context: JSContext,
        events: EventInterfaces,
        prototype: JSObject? = nil
    ) -> JSValue {
        let (object, signal) = make(in: context, events: events, prototype: prototype)
        if let aborted = parents.first(where: \.signal.aborted) {
            signal.reason = aborted.signal.reason
            return .object(object)
        }
        let entry = signal.observe(object)
        var sources: [Source] = []
        var seen = Set<ObjectIdentifier>()
        func follow(_ source: ScriptAbortSignal) {
            guard seen.insert(ObjectIdentifier(source)).inserted else { return }
            sources.append(Source(source))
            if source.dependents.count == source.dependents.capacity {
                source.dependents.removeAll { $0.object == nil }
            }
            source.dependents.append(entry)
        }
        for parent in parents {
            withExtendedLifetime(parent) {
                if let roots = parent.signal.sources {
                    for root in roots {
                        if let source = root.signal { follow(source) }
                    }
                } else {
                    follow(parent.signal)
                }
            }
        }
        signal.sources = sources
        return .object(object)
    }

    private func notify(_ object: JSObject, events: EventInterfaces) throws {
        let pending = algorithms
        algorithms.removeAll()
        for algorithm in pending { try algorithm.abort(reason: reason) }
        try events.dispatch(DOMEvent(type: "abort"), on: object)
    }

    static func makeTaskSignal(
        in context: JSContext,
        events: EventInterfaces,
        prototype: JSObject
    ) -> (JSObject, ScriptAbortSignal) {
        make(in: context, events: events, prototype: prototype)
    }

    func abort(_ value: JSValue, object: JSObject, in context: JSContext, events: EventInterfaces)
        throws
    {
        guard !aborted else { return }
        try setReason(value, in: context)
        // Mark and unlink all dependents before any handler can abort another source.
        var targets: [(JSObject, ScriptAbortSignal)] = []
        for entry in dependents {
            guard let target = entry.object else { continue }
            let signal = try Self.require(.object(target), in: context)
            signal.reason = reason
            signal.sources = nil
            entry.object = nil
            entry.observed = false
            targets.append((target, signal))
        }
        dependents.removeAll()
        try notify(object, events: events)
        for (target, signal) in targets { try signal.notify(target, events: events) }
    }

    static func installTimeout(in context: JSContext, events: EventInterfaces, timers: ScriptTimers) {
        guard case .object(let constructor) = events.signalPrototype["constructor"] else { return }
        constructor["timeout"] = .object(
            context.makeHostFunction("timeout", length: 1) { [weak context, weak events, weak timers] args in
                guard let context, let events, let timers else { throw JSError.host("Signal realm closed") }
                // Web IDL [EnforceRange] unsigned long long uses the safe integer range.
                let delay = try context.number(args.first ?? .undefined).rounded(.towardZero)
                guard delay >= 0, delay < 0x1p53 else { throw JSError.type("Invalid timeout") }
                let (object, signal) = make(in: context, events: events)
                let entry = signal.observe(object)
                timers.queueTask(for: object, after: .milliseconds(Int(delay))) { [weak events] context in
                    guard let events, let object = entry.object else { return }
                    let signal = try require(.object(object), in: context)
                    let reason = try context.rejectionValue(
                        for: JSHostException("TimeoutError", "The operation timed out")
                    )
                    try signal.abort(reason, object: object, in: context, events: events)
                }
                return .object(object)
            }
        )
    }

    static func install(in context: JSContext, events: EventInterfaces) -> JSObject {
        let prototype = context.installHostInterface("AbortSignal", inheriting: events.targetPrototype) {
            interface in
            let signal = { [weak context] (receiver: JSValue) throws -> ScriptAbortSignal in
                guard let context else { throw JSError.host("Signal realm closed") }
                return try require(receiver, in: context)
            }
            interface.getter("aborted") { .boolean(try signal($0).aborted) }
            interface.getter("reason") { try signal($0).reason }
            interface.accessor(
                "onabort",
                get: { receiver in
                    let state = try signal(receiver)
                    return state.listeners.handler("abort", on: state.target)
                },
                set: { receiver, value in
                    let state = try signal(receiver)
                    state.listeners.setHandler("abort", on: state.target, to: value)
                }
            )
            interface.method("throwIfAborted", length: 0) { receiver, _ in
                let state = try signal(receiver)
                if state.aborted { throw JSStoredError.thrown(state.reason).error }
                return .undefined
            }
        }

        let makeSignal = { [weak events, weak context] (reason: JSValue?) throws -> JSObject in
            guard let context, let events else { throw JSError.host("Signal realm closed") }
            let (object, signal) = make(in: context, events: events)
            if let reason { try signal.setReason(reason, in: context) }
            return object
        }
        if case .object(let constructor) = prototype["constructor"] {
            constructor["any"] = .object(
                context.makeHostFunction("any", length: 1) { [weak context, weak events] arguments in
                    guard let context, let events else { throw JSError.host("Signal realm closed") }
                    var parents: [Parent] = []
                    let iterable = try context.forEachIterable(arguments.first ?? .undefined) {
                        parents.append(try Parent($0, in: context))
                    }
                    guard iterable else { throw JSError.type("Expected a sequence of AbortSignals") }
                    return dependent(on: parents, in: context, events: events)
                }
            )
            constructor["abort"] = .object(
                context.makeHostFunction("abort", length: 0) { arguments in
                    .object(try makeSignal(arguments.first ?? .undefined))
                }
            )
        }
        let slot = events.controllerSignalSlot
        let controller = context.installHostInterface("AbortController", length: 0) { object, _ in
            slot[object] = .object(try makeSignal(nil))
        }
        func ownedSignal(_ receiver: JSValue) throws -> JSObject {
            guard case .object(let object) = receiver, case .object(let signal) = slot[object] else {
                throw JSError.type("Expected an AbortController")
            }
            return signal
        }
        controller.getter("signal") { .object(try ownedSignal($0)) }
        controller.method("abort", length: 0) { [weak context, weak events] receiver, arguments in
            guard let context, let events else { throw JSError.host("Signal realm closed") }
            let object = try ownedSignal(receiver)
            let signal = try require(.object(object), in: context)
            try signal.abort(arguments.first ?? .undefined, object: object, in: context, events: events)
            return .undefined
        }
        return prototype
    }
}
