import DOM
import JavaScript

/// A view belongs to one document, even when its WindowProxy survives a navigation.
private final class FrameObject {
    weak var owner: ScriptBridge?
    let value: JSObject

    init(_ value: JSObject, in owner: ScriptBridge) {
        self.owner = owner
        self.value = value
    }
}

extension ScriptBridge {
    func readGlobal(_ key: String, from source: ScriptBridge) throws -> JSValue? {
        let context = source.context
        let global = JSValue.object(source.window)
        return try context.withRealmAccess(
            translatingErrors: { try importValue($0, from: source) },
            {
                guard try context.hasProperty(key, of: global) else { return nil }
                return try importValue(context.property(key, of: global), from: source)
            }
        )
    }

    func writeGlobal(_ key: String, to target: ScriptBridge, value: JSValue) throws -> Bool {
        let converted = try target.importValue(value, from: self)
        return try target.context.withRealmAccess(
            translatingErrors: { try importValue($0, from: target) },
            { try target.context.setProperty(key, of: target.window, to: converted) }
        )
    }

    /// Primitives can cross directly. Reuse each realm's DOM and WindowProxy
    /// wrappers, and forward ordinary objects without copying or moving them.
    private func importValue(_ value: JSValue, from source: ScriptBridge) throws -> JSValue {
        guard case .object(let object) = value, source !== self else { return value }
        guard frames?.resolve(source.windowDocument)?.scripts === source else {
            throw JSHostException("SecurityError", "Inactive frame document")
        }
        if object === source.window { return try proxy(for: source.windowDocument.window) }
        for case let window as WindowIdentity in source.windowProxies.keyEnumerator()
        where source.windowProxies.object(forKey: window) === object {
            return try proxy(for: window)
        }
        if let view = object.hostState as? FrameObject, let owner = view.owner {
            return try importValue(.object(view.value), from: owner)
        }
        if let node = object.hostState as? Node {
            if node === source.document, let page = source.frames?.page {
                return wrapFrameDocument(page)
            }
            return wrap(node)
        }
        if let cached = frameObjects.object(forKey: object) { return .object(cached) }
        let view = FrameObject(object, in: source)
        let realms: () throws -> (local: ScriptBridge, owner: ScriptBridge) = { [weak self] in
            guard let local = self, let owner = view.owner,
                local.frames?.resolve(owner.windowDocument)?.scripts === owner
            else { throw JSHostException("SecurityError", "Inactive frame document") }
            return (local, owner)
        }
        let proxy = try context.makeRealmProxy(
            for: object,
            access: { try realms().owner.context },
            toLocal: { value in
                let (local, owner) = try realms()
                return try local.importValue(value, from: owner)
            },
            toOwner: { value in
                let (local, owner) = try realms()
                return try owner.importValue(value, from: local)
            }
        )
        proxy.hostState = view
        frameObjects.setObject(proxy, forKey: object)
        return .object(proxy)
    }
}
