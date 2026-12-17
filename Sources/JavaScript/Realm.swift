/// One identity and weak registry per context. Objects retain this identity
/// so a stale callback cannot be reused by a later context.
final class JSRealm {
    /// The fewest allocations between two cycle passes.
    static let minimumCollectionInterval = 16_384

    private struct Reference<Referent: AnyObject> {
        weak var referent: Referent?
    }

    private var objects: [Reference<JSObject>] = []
    private var scopes: [Reference<JSScope>] = []
    private var compactionThreshold = 4096
    private var scopeCompactionThreshold = 4096
    private var allocationsSinceCollection = 0
    private var collectionInterval = JSRealm.minimumCollectionInterval

    /// Whether enough has been allocated since the last cycle pass to justify another.
    var isDueForCollection: Bool { allocationsSinceCollection >= collectionInterval }

    func register(_ object: JSObject) {
        guard object.realm == nil else { return }
        object.realm = self
        objects.append(Reference(referent: object))
        allocationsSinceCollection += 1
        if objects.count > compactionThreshold {
            objects.removeAll { $0.referent == nil }
            compactionThreshold = max(4096, objects.count * 2)
        }
    }

    func register(_ scope: JSScope) {
        scopes.append(Reference(referent: scope))
        allocationsSinceCollection += 1
        if scopes.count > scopeCompactionThreshold {
            scopes.removeAll { $0.referent == nil }
            scopeCompactionThreshold = max(4096, scopes.count * 2)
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

    /// Frees the objects and scopes that only reference cycles keep alive.
    ///
    /// Anything the embedding application, a queued job or a running call still holds stays
    /// intact, together with everything reachable from it. The next pass waits until as many
    /// allocations have been made as survived this one, so the work stays proportional to them.
    @discardableResult
    func collectCycles(cache: (any JSHostObjectCache)?) -> JSCycleCollection {
        var graph = JSReferenceGraph()
        objects.removeAll { $0.referent == nil }
        scopes.removeAll { $0.referent == nil }
        for entry in objects { graph.enroll(entry.referent) }
        for entry in scopes { graph.enroll(entry.referent) }
        let outcome = graph.releaseUnreachable(cache: cache)
        allocationsSinceCollection = 0
        collectionInterval = max(JSRealm.minimumCollectionInterval, outcome.examined - outcome.reclaimed)
        return outcome
    }

    func releaseReferences() {
        for entry in objects { entry.referent?.releaseReferences() }
        for entry in scopes { entry.referent?.releaseReferences() }
        objects.removeAll()
        scopes.removeAll()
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
