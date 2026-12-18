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
    private struct Source {
        weak var signal: ScriptAbortSignal?
    }

    /// The sources share one weak entry. Only an abort listener or a native
    /// abort algorithm keeps an otherwise unreachable dependent alive.
    private final class Dependent: JSReferenceHolder {
        weak var object: JSObject?
        var observed: JSObject?

        func visitReferences(_ graph: inout JSReferenceGraph) {
            if let observed { graph.visit(.object(observed)) }
        }
    }

    private var sources: [Source]?
    private weak var entry: Dependent?
    private var dependents: [Dependent] = []
    private var algorithms: [any AbortAlgorithm] = [] {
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
    }

    private func updateObservation() {
        guard let entry else { return }
        entry.observed = listeners.observes("abort") || !algorithms.isEmpty ? entry.object : nil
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

    /// Follow the original sources directly, in insertion order. Intermediate
    /// signals can disappear without breaking propagation or growing the stack.
    static func dependent(
        on parents: [ScriptAbortSignal],
        in context: JSContext,
        events: EventInterfaces
    ) -> JSValue {
        let object = context.makeHostObject(prototype: events.signalPrototype)
        let signal = ScriptAbortSignal(in: context, events: events)
        object.hostState = signal
        if let aborted = parents.first(where: \.aborted) {
            signal.reason = aborted.reason
            return .object(object)
        }
        let entry = Dependent()
        entry.object = object
        var sources: [Source] = []
        var seen = Set<ObjectIdentifier>()
        func follow(_ source: ScriptAbortSignal) {
            guard seen.insert(ObjectIdentifier(source)).inserted else { return }
            sources.append(Source(signal: source))
            if source.dependents.count == source.dependents.capacity {
                source.dependents.removeAll { $0.object == nil }
            }
            source.dependents.append(entry)
        }
        for parent in parents {
            if let roots = parent.sources {
                for root in roots {
                    if let source = root.signal { follow(source) }
                }
            } else {
                follow(parent)
            }
        }
        signal.sources = sources
        signal.entry = entry
        signal.listeners.didChange = { [weak signal] in signal?.updateObservation() }
        return .object(object)
    }

    private func notify(_ object: JSObject, events: EventInterfaces) throws {
        let pending = algorithms
        algorithms.removeAll()
        for algorithm in pending { try algorithm.abort(reason: reason) }
        try events.dispatch(DOMEvent(type: "abort"), on: object)
    }

    private func abort(_ value: JSValue, object: JSObject, in context: JSContext, events: EventInterfaces)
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
            entry.observed = nil
            targets.append((target, signal))
        }
        dependents.removeAll()
        try notify(object, events: events)
        for (target, signal) in targets { try signal.notify(target, events: events) }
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

        let makeSignal = {
            [weak events, weak context, weak prototype] (reason: JSValue?) throws -> JSObject in
            guard let context, let events, let prototype else { throw JSError.host("Signal realm closed") }
            let object = context.makeHostObject(prototype: prototype)
            let signal = ScriptAbortSignal(in: context, events: events)
            if let reason { try signal.setReason(reason, in: context) }
            object.hostState = signal
            return object
        }
        if case .object(let constructor) = prototype["constructor"] {
            constructor["any"] = .object(
                context.makeHostFunction("any", length: 1) { [weak context, weak events] arguments in
                    guard let context, let events else { throw JSError.host("Signal realm closed") }
                    var parents: [ScriptAbortSignal] = []
                    let iterable = try context.forEachIterable(arguments.first ?? .undefined) {
                        parents.append(try require($0, in: context))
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
        let slot = JSHostSlot("signal")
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
