/// One identity and weak object registry per context. Objects retain this
/// identity so a stale callback cannot be reused by a later context.
final class JSRealm {
    private struct Reference { weak var object: JSObject? }
    private var objects: [Reference] = []
    private var compactionThreshold = 4096

    func register(_ object: JSObject) {
        guard object.realm == nil else { return }
        object.realm = self
        objects.append(Reference(object: object))
        if objects.count > compactionThreshold {
            objects.removeAll { $0.object == nil }
            compactionThreshold = max(4096, objects.count * 2)
        }
    }

    /// Claim only previously unowned host values. Mark before descending
    /// to handle cyclic graphs without recursion or evaluating getters.
    @discardableResult
    func adopt(_ value: JSValue) -> JSValue {
        guard case .object(let root) = value, root.realm == nil else { return value }
        var pending = [root]
        while let object = pending.popLast() {
            guard object.realm == nil else { continue }
            register(object)
            for case .object(let element) in object.elements { pending.append(element) }
            for property in object.storage.values { property.enqueueReferences(in: &pending) }
            for property in object.symbolStorage.values { property.enqueueReferences(in: &pending) }
        }
        return value
    }

    func releaseReferences() {
        for entry in objects { entry.object?.releaseReferences() }
        objects.removeAll()
    }
}

extension JSProperty {
    fileprivate func enqueueReferences(in pending: inout [JSObject]) {
        switch slot {
        case .data(.object(let child)):
            pending.append(child)
        case .accessor(let getter, let setter):
            if let getter { pending.append(getter) }
            if let setter { pending.append(setter) }
        default: break
        }
    }
}
