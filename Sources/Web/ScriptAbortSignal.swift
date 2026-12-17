import DOM
import JavaScript

/// A native consumer runs before the abort event, even if script stops propagation.
protocol AbortAlgorithm: JSReferenceHolder {
    func abort(reason: JSValue) throws
}

final class ScriptAbortSignal: JSReferenceHolder {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    private weak var realm: JSContext?
    private struct Dependent {
        weak var object: JSObject?
    }

    private weak var source: ScriptAbortSignal?
    private var dependents: [Dependent] = []
    private var algorithms: [any AbortAlgorithm] = []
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
        algorithms.claimStorage()
        for algorithm in algorithms { graph.visit(record: algorithm) }
    }

    /// Subscribe or synchronously observe the existing reason. An already
    /// aborted signal never retains a new algorithm.
    func add(_ algorithm: any AbortAlgorithm) throws {
        if aborted { return try algorithm.abort(reason: reason) }
        guard !algorithms.contains(where: { $0 === algorithm }) else { return }
        guard algorithms.count < 4096 else { throw JSError.budgetExceeded("Too many abort algorithms") }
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

    /// Follow the original controller directly so dropping or cloning an
    /// intermediate request cannot interrupt propagation or grow the call stack.
    static func dependent(
        on parent: ScriptAbortSignal?,
        in context: JSContext,
        events: EventInterfaces
    ) throws -> JSValue {
        let object = context.makeHostObject(prototype: events.signalPrototype)
        let signal = ScriptAbortSignal(in: context, events: events)
        object.hostState = signal
        if let parent {
            if parent.aborted {
                signal.reason = parent.reason
            } else {
                let source = parent.source ?? parent
                if source.dependents.count >= 4096 {
                    source.dependents.removeAll { $0.object == nil }
                    guard source.dependents.count < 4096 else {
                        throw JSError.budgetExceeded("Too many dependent abort signals")
                    }
                }
                source.dependents.append(Dependent(object: object))
                signal.source = source
            }
        }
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
        // Set all reasons before any abort handler can inspect a dependent.
        let targets = dependents.compactMap(\.object)
        dependents.removeAll()
        for target in targets { try Self.require(.object(target), in: context).reason = reason }
        try notify(object, events: events)
        for target in targets {
            try Self.require(.object(target), in: context).notify(target, events: events)
        }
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
