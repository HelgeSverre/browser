import JavaScript
import Networking

/// WHATWG Storage Standard §6.1 (`StorageManager`).
/// `[SecureContext]`, exposed in Window and DedicatedWorker (`persist()` is Window-only).
enum ScriptStorageManager {
    // Matches LocalStorage's per-origin 5 MiB bucket budget.
    static let defaultQuotaBytes = 5 * 1024 * 1024

    private final class State {
        weak var events: EventInterfaces?

        init(events: EventInterfaces) {
            self.events = events
        }

        func requireNonOpaqueOrigin() throws {
            guard let events else { throw JSError.host("Context closed") }
            guard events.ports.storageKey.origin != "null" else {
                throw JSHostException(
                    "SecurityError",
                    "StorageManager is unavailable in an opaque origin"
                )
            }
        }

        static func require(_ receiver: JSValue) throws -> State {
            guard case .object(let object) = receiver,
                let state = object.hostState as? State
            else {
                throw JSError.type("Illegal invocation: expected a StorageManager receiver")
            }
            return state
        }
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        isWindow: Bool
    ) -> JSObject {
        ScriptFileSystem.install(in: context, isWindow: isWindow)
        let prototype = context.installHostInterface("StorageManager") { interface in
            interface.method("estimate", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let state = try State.require(receiver)
                    try state.requireNonOpaqueOrigin()
                    let estimate = try context.makeObject()
                    guard let events = state.events else { throw JSError.host("Context closed") }
                    // Other storage backends do not yet expose their byte counts.
                    estimate["usage"] = .number(Double(ScriptFileSystem.usage(for: events.ports.storageKey)))
                    estimate["quota"] = .number(Double(defaultQuotaBytes))
                    try context.resolve(promise, with: .object(estimate))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("persisted", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let state = try State.require(receiver)
                    try state.requireNonOpaqueOrigin()
                    try context.resolve(promise, with: .boolean(false))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("getDirectory", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let state = try State.require(receiver)
                    try state.requireNonOpaqueOrigin()
                    guard let events = state.events else {
                        throw JSError.host("Context closed")
                    }
                    try context.resolve(
                        promise,
                        with: try ScriptFileSystem.makeRootHandle(
                            key: events.ports.storageKey,
                            in: context
                        )
                    )
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            if isWindow {
                interface.method("persist", length: 0) { [weak context] receiver, _ in
                    guard let context else { return .undefined }
                    let promise = try context.makePromise()
                    do {
                        let state = try State.require(receiver)
                        try state.requireNonOpaqueOrigin()
                        try context.resolve(promise, with: .boolean(false))
                    } catch {
                        try context.reject(promise, because: error)
                    }
                    return promise.value
                }
            }
        }

        let storageObject = context.makeHostObject(prototype: prototype)
        storageObject.hostState = State(events: events)
        return storageObject
    }
}
