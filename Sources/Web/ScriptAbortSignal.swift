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
            guard !signal.aborted else { return .undefined }
            try signal.setReason(arguments.first ?? .undefined, in: context)
            let pending = signal.algorithms
            signal.algorithms.removeAll()
            for algorithm in pending { try algorithm.abort(reason: signal.reason) }
            try events.dispatch(DOMEvent(type: "abort"), on: object)
            return .undefined
        }
        return prototype
    }
}
