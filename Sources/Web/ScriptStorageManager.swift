import Foundation
import JavaScript
import Networking
import Synchronization

/// WHATWG Storage Standard §6.1 (`StorageManager`).
/// `[SecureContext]`, exposed in Window and DedicatedWorker (`persist()` is Window-only).
enum ScriptStorageManager {
    // Fallback when disk capacity cannot be queried (distinct from localStorage's 5 MiB limit).
    static let defaultQuotaBytes = 5 * 1024 * 1024

    // Per-origin quota overrides used by isolated tests to verify enforcement without filling the disk.
    private static let quotaOverrides = Mutex<[String: Int]>([:])

    static func setQuotaOverride(_ bytes: Int?, forOrigin origin: String) {
        quotaOverrides.withLock { $0[origin] = bytes }
    }

    static func quota(for key: LocalStorage.Key) -> Int {
        if let override = quotaOverrides.withLock({ $0[key.origin] }) { return override }
        let probeURL =
            key.storageDirectory ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        if let values = try? probeURL.resourceValues(
            forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
            ]
        ) {
            let available =
                values.volumeAvailableCapacityForImportantUsage
                ?? values.volumeAvailableCapacity.map(Int64.init)
            if let available, available > 0 {
                // Report 60% of available volume space, clamped safely below Int.max/2 and JS safe integers.
                let fraction = Int64(Double(available) * 0.6)
                let maxSafe = min(Int64(Int.max / 2), 0x1F_FFFF_FFFF_FFFF)
                let clamped = min(fraction, maxSafe)
                if clamped > 0 { return Int(clamped) }
            }
        }
        return defaultQuotaBytes
    }

    static func usage(for key: LocalStorage.Key) -> Int {
        ScriptFileSystem.usage(for: key)
            + IDBStorageRegistry.shared.usage(for: key)
            + ScriptCacheStorage.usage(for: key)
    }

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
                    let key = events.ports.storageKey
                    estimate["usage"] = .number(Double(usage(for: key)))
                    estimate["quota"] = .number(Double(quota(for: key)))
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
