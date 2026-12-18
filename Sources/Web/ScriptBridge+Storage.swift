import JavaScript
import Networking

extension ScriptBridge {
    func installLocalStorage(_ area: LocalStorage.Area?) {
        if let area { events.ports.storageKey = area.storageKey }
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
                try area.storeItem(context.string(arguments[0]), value: context.string(arguments[1]))
                return .undefined
            }
            interface.method("removeItem", length: 1) { [weak context] receiver, arguments in
                let area = try storageArea(receiver)
                guard let context, let key = arguments.first else { throw JSError.type("Missing key") }
                area.remove(try context.string(key))
                return .undefined
            }
            interface.method("clear", length: 0) { receiver, _ in
                try storageArea(receiver).clear()
                return .undefined
            }
        }

        guard let area else {
            window.defineThrowingAccessor("localStorage") {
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
            set: { [weak context] key, value in
                guard let context else { return }
                try area.storeItem(key, value: context.string(value))
            },
            remove: area.remove
        )
        window.defineThrowingAccessor("localStorage") { .object(object) }
    }
}

private func storageArea(_ receiver: JSValue) throws -> LocalStorage.Area {
    guard case .object(let object) = receiver, let area = object.hostState as? LocalStorage.Area else {
        throw JSError.type("Expected a Storage receiver")
    }
    return area
}

extension LocalStorage.Area {
    fileprivate func storeItem(_ key: String, value: String) throws {
        guard set(key, to: value) else {
            throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
        }
    }
}
