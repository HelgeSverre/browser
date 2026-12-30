import DOM
import Foundation
import JavaScript

/// Pure-Swift weak collections that avoid Objective-C `NSHashTable` / `NSMapTable`
/// autoreleasing retrieved objects onto Swift Concurrency worker-thread pools.
final class WeakObjectSet<Element: AnyObject> {
    private struct Entry {
        weak var value: Element?
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var nextPrune = 16

    var allObjects: [Element] {
        var live: [Element] = []
        var dead: [ObjectIdentifier] = []
        live.reserveCapacity(entries.count)
        for (id, entry) in entries {
            if let value = entry.value {
                live.append(value)
            } else {
                dead.append(id)
            }
        }
        for id in dead { entries.removeValue(forKey: id) }
        nextPrune = max(16, entries.count * 2)
        return live
    }

    func add(_ object: Element) {
        if entries.count >= nextPrune { prune() }
        entries[ObjectIdentifier(object)] = Entry(value: object)
    }

    func union(_ other: WeakObjectSet<Element>) {
        guard other !== self else { return }
        if entries.count >= nextPrune { prune() }
        for (id, entry) in other.entries {
            if let value = entry.value { entries[id] = Entry(value: value) }
        }
    }

    func removeAllObjects() {
        entries.removeAll()
        nextPrune = 16
    }

    private func prune() {
        entries = entries.filter { $0.value.value != nil }
        nextPrune = max(16, entries.count * 2)
    }
}

final class WeakKeyMap<Key: AnyObject, Value> {
    private struct Entry {
        weak var key: Key?
        var value: Value
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var nextPrune = 16

    func object(forKey key: Key) -> Value? {
        let id = ObjectIdentifier(key)
        guard let entry = entries[id] else { return nil }
        guard entry.key === key else {
            entries.removeValue(forKey: id)
            return nil
        }
        return entry.value
    }

    func setObject(_ value: Value, forKey key: Key) {
        if entries.count >= nextPrune { prune() }
        entries[ObjectIdentifier(key)] = Entry(key: key, value: value)
    }

    func removeObject(forKey key: Key) {
        let id = ObjectIdentifier(key)
        if let entry = entries[id], entry.key === key || entry.key == nil {
            entries.removeValue(forKey: id)
        }
    }

    func removeAllObjects() {
        entries.removeAll()
        nextPrune = 16
    }

    func prune() {
        entries = entries.filter { $0.value.key != nil }
        nextPrune = max(16, entries.count * 2)
    }
}

final class WeakMap<Key: AnyObject, Value: AnyObject> {
    private struct Entry {
        weak var key: Key?
        weak var value: Value?
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var nextPrune = 16

    func object(forKey key: Key) -> Value? {
        let id = ObjectIdentifier(key)
        guard let entry = entries[id] else { return nil }
        guard entry.key === key, let value = entry.value else {
            entries.removeValue(forKey: id)
            return nil
        }
        return value
    }

    func setObject(_ value: Value, forKey key: Key) {
        if entries.count >= nextPrune { prune() }
        entries[ObjectIdentifier(key)] = Entry(key: key, value: value)
    }

    func firstKey(where predicate: (Value) -> Bool) -> Key? {
        var dead: [ObjectIdentifier] = []
        var found: Key?
        for (id, entry) in entries {
            guard let key = entry.key, let value = entry.value else {
                dead.append(id)
                continue
            }
            if predicate(value) {
                found = key
                break
            }
        }
        for id in dead { entries.removeValue(forKey: id) }
        if found == nil { nextPrune = max(16, entries.count * 2) }
        return found
    }

    func removeAllObjects() {
        entries.removeAll()
        nextPrune = 16
    }

    private func prune() {
        entries = entries.filter { $0.value.key != nil && $0.value.value != nil }
        nextPrune = max(16, entries.count * 2)
    }
}

/// Keeps the document of a removed frame alive for the scripts that still refer to it.
/// Every view of a realm shares one hold, so losing the last view releases the document.
final class RealmHold: JSReferenceHolder {
    var page: Page?

    func visitReferences(_ graph: inout JSReferenceGraph) {}
}

/// A view belongs to one document, even when its WindowProxy survives a navigation.
private final class FrameObject {
    weak var owner: ScriptBridge?
    weak var local: ScriptBridge?
    let reference: JSForeignReference
    var value: JSObject? { reference.object }

    init(_ value: JSObject, in owner: ScriptBridge, viewedBy local: ScriptBridge) {
        self.owner = owner
        self.local = local
        reference = JSForeignReference(object: value, hold: owner.shareHold())
    }

    func realms() throws -> (local: ScriptBridge, owner: ScriptBridge) {
        guard let local, let owner, local.canReach(owner)
        else { throw JSHostException("SecurityError", "Inactive frame document") }
        return (local, owner)
    }
}

extension ScriptTrustedTypes {
    /// Only the browser’s same-origin forwarding wrapper can carry a foreign
    /// brand. Recheck the owning document just as a property read would.
    static func unwrapFrameValue(_ object: JSObject, as kind: Kind) -> String? {
        guard let view = object.hostState as? FrameObject, let value = view.value,
            let realms = try? view.realms()
        else { return nil }
        return realms.owner.trustedTypes.unwrap(.object(value), as: kind)
    }
}

extension ScriptBridge {
    func shareHold() -> RealmHold {
        if let hold { return hold }
        let hold = RealmHold()
        self.hold = hold
        return hold
    }

    func heldRealms() -> [JSHeldRealm] {
        guard let page = frames?.page, page.windowRealm === self else { return [] }
        return page.detachedFrames.allObjects.compactMap { frame in
            guard let realm = frame.windowRealm, realm.isDetached, let hold = realm.hold else {
                return nil
            }
            return JSHeldRealm(context: realm.context, hold: hold) { frame.close() }
        }
    }

    /// Whether scripts here can use the objects of another realm. The two belong to one frame
    /// tree, or a removed frame separated them after they had access to each other.
    fileprivate func canReach(_ other: ScriptBridge) -> Bool {
        guard isDetached || other.isDetached else {
            return frames?.resolve(other.windowDocument)?.windowRealm === other
        }
        return windowDocument.origin == other.windowDocument.origin
            && [self, other].allSatisfy { $0.isDetached || !$0.isClosed }
    }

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
    /// A borrowed Web IDL operation still operates on the receiver's internal slots.
    /// Only same-origin frame views may cross here. Ordinary script proxies keep
    /// their own identity and must pass the usual brand check.
    static func withFrameReceiver(
        _ receiver: JSValue,
        argument: JSValue = .undefined,
        _ operation: (JSValue, JSValue) throws -> JSValue
    ) throws -> JSValue {
        guard case .object(let object) = receiver, let view = object.hostState as? FrameObject else {
            return try operation(receiver, argument)
        }
        let (local, owner) = try view.realms()
        guard let target = view.value else { throw JSError.type("Inactive receiver") }
        let input = try owner.importValue(argument, from: local)
        return try owner.context.withRealmAccess(
            translatingErrors: { try local.importValue($0, from: owner) }
        ) {
            try local.importValue(operation(.object(target), input), from: owner)
        }
    }

    private func importValue(_ value: JSValue, from source: ScriptBridge) throws -> JSValue {
        guard case .object(let object) = value, source !== self else { return value }
        guard canReach(source) else {
            throw JSHostException("SecurityError", "Inactive frame document")
        }
        if object === source.window { return try proxy(for: source.windowDocument.window) }
        if let window = source.windowViews.firstKey(where: { $0.object === object }) {
            return try proxy(for: window)
        }
        if let view = object.hostState as? FrameObject, let owner = view.owner, let value = view.value {
            return try importValue(.object(value), from: owner)
        }
        if let node = object.hostState as? Node {
            if node === source.document, let page = source.frames?.page {
                return wrapFrameDocument(page)
            }
            return wrap(node)
        }
        return .object(try view(of: object, in: source))
    }

    /// The global object itself. Scripts see its WindowProxy instead.
    func globalView(of source: ScriptBridge) throws -> JSObject {
        try view(of: source.window, in: source)
    }

    private func view(of object: JSObject, in source: ScriptBridge) throws -> JSObject {
        if let cached = frameObjects.object(forKey: object) { return cached }
        let view = FrameObject(object, in: source, viewedBy: self)
        let proxy = try context.makeRealmProxy(
            for: view.reference,
            access: { try view.realms().owner.context },
            toLocal: { value in
                let (local, owner) = try view.realms()
                return try local.importValue(value, from: owner)
            },
            toOwner: { value in
                let (local, owner) = try view.realms()
                return try owner.importValue(value, from: local)
            }
        )
        proxy.hostState = view
        frameObjects.setObject(proxy, forKey: object)
        return proxy
    }
}
