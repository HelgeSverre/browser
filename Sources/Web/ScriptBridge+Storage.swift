import Foundation
import JavaScript
import Networking

enum StorageEndpoint: String, Sendable {
    case local = "localStorage"
    case session = "sessionStorage"
}

struct StorageEventTask: Sendable {
    let endpoint: StorageEndpoint
    let change: LocalStorage.Change
}

extension ScriptBridge {
    func installStorage(local: LocalStorage.Area?, session: LocalStorage.Area?) {
        if let local { events.ports.storageKey = local.storageKey }
        let location = location
        let prototype = context.installHostInterface("Storage") { interface in
            interface.getter("length") { receiver in
                .number(Double(try storageArea(receiver).count))
            }
            interface.method("key", length: 1) { [weak context] receiver, arguments in
                let area = try storageArea(receiver)
                guard let context, let index = arguments.first else { throw JSError.type("Missing index") }
                let offset = UInt32(bitPattern: try context.int32(index))
                return area.key(at: Int(offset)).map(JSValue.string) ?? .null
            }
            interface.method("getItem", length: 1) { [weak context] receiver, arguments in
                let area = try storageArea(receiver)
                guard let context, let key = arguments.first else { throw JSError.type("Missing key") }
                return area.get(try context.string(key)).map(JSValue.string) ?? .null
            }
            interface.method("setItem", length: 2) { [weak context] receiver, arguments in
                let area = try storageArea(receiver)
                guard let context, arguments.count >= 2 else { throw JSError.type("Missing key or value") }
                try area.storeItem(
                    context.string(arguments[0]),
                    value: context.string(arguments[1]),
                    from: location.url
                )
                return .undefined
            }
            interface.method("removeItem", length: 1) { [weak context] receiver, arguments in
                let area = try storageArea(receiver)
                guard let context, let key = arguments.first else { throw JSError.type("Missing key") }
                area.remove(try context.string(key), from: location.url)
                return .undefined
            }
            interface.method("clear", length: 0) { receiver, _ in
                try storageArea(receiver).clear(from: location.url)
                return .undefined
            }
        }

        eventListeners.installHandler("storage", on: window, target: windowTarget)
        install(.local, area: local, prototype: prototype)
        install(.session, area: session, prototype: prototype)
    }

    private func install(_ endpoint: StorageEndpoint, area: LocalStorage.Area?, prototype: JSObject) {
        guard let area else {
            window.defineThrowingAccessor(endpoint.rawValue) {
                throw JSHostException("SecurityError", "Storage is unavailable for this origin")
            }
            return
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = area
        // Storage has a named setter but does not override inherited members.
        object.defineNamedProperties(
            keys: { [weak object] in area.keys.filter { object?.inheritsStoredProperty($0) == false } },
            value: { [weak object] key in
                guard object?.inheritsStoredProperty(key) == false else { return nil }
                return area.get(key).map(JSValue.string)
            },
            set: { [weak context, location] key, value in
                guard let context else { return }
                try area.storeItem(key, value: context.string(value), from: location.url)
            },
            remove: { [location] in area.remove($0, from: location.url) }
        )
        storageObjects[endpoint] = object
        window.defineThrowingAccessor(endpoint.rawValue) { .object(object) }
        area.observe { [weak storageEvents, now = timers.now] change in
            storageEvents?.post(StorageEventTask(endpoint: endpoint, change: change), at: now())
        }
    }

    func deliverStorageEvent(_ task: StorageEventTask) throws {
        guard let object = storageObjects[task.endpoint] else { return }
        let change = task.change
        try events.dispatchStorage(
            on: window,
            area: object,
            key: change.key,
            old: change.oldValue,
            new: change.newValue,
            url: change.url.absoluteString
        )
    }

    func closeStorage() {
        for object in storageObjects.values {
            (object.hostState as? LocalStorage.Area)?.stopObserving()
        }
        storageObjects.removeAll()
        storageEvents.removeAll { _ in true }
    }
}

private func storageArea(_ receiver: JSValue) throws -> LocalStorage.Area {
    guard case .object(let object) = receiver, let area = object.hostState as? LocalStorage.Area else {
        throw JSError.type("Expected a Storage receiver")
    }
    return area
}

extension LocalStorage.Area {
    fileprivate func storeItem(_ key: String, value: String, from source: URL) throws {
        guard set(key, to: value, from: source) else {
            throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
        }
    }
}

struct StorageEventFields {
    private let key = EventAttribute("key")
    private let oldValue = EventAttribute("oldValue")
    private let newValue = EventAttribute("newValue")
    private let url = EventAttribute("url")
    private let area = EventAttribute("storageArea")

    func install(on interface: JSHostInterface) {
        for field in [key, oldValue, newValue, url, area] { field.install(on: interface) }
    }

    func isStorageEvent(_ object: JSObject) -> Bool { key.slot[object] != nil }

    func initialize(
        _ object: JSObject,
        in context: JSContext,
        key: JSValue,
        new: JSValue,
        old: JSValue,
        area: JSValue,
        url: JSValue
    ) throws {
        func nullable(_ value: JSValue) throws -> String? {
            switch value {
            case .undefined, .null: return nil
            default: return try context.string(value)
            }
        }
        let storage: JSValue
        switch area {
        case .undefined, .null: storage = .null
        default:
            _ = try storageArea(area)
            storage = area
        }
        try initialize(
            object,
            area: storage,
            key: nullable(key),
            old: nullable(old),
            new: nullable(new),
            url: context.eventString(url)
        )
    }

    func initialize(
        _ object: JSObject,
        area: JSValue,
        key: String?,
        old: String?,
        new: String?,
        url: String
    ) {
        self.key.slot[object] = key.map(JSValue.string) ?? .null
        oldValue.slot[object] = old.map(JSValue.string) ?? .null
        newValue.slot[object] = new.map(JSValue.string) ?? .null
        self.url.slot[object] = .string(url)
        self.area.slot[object] = area
    }
}
