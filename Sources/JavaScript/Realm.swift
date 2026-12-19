/// One identity and weak registry per context. Objects retain this identity
/// so a stale callback cannot be reused by a later context.
final class JSRealm {
    /// The fewest allocations between two cycle passes.
    static let minimumCollectionInterval = 16_384

    /// Non-owning registries of every object and scope in the realm. Raw
    /// pointers avoid forming weak references, which would move every
    /// object's reference count into a side table and slow all ARC traffic.
    private struct WeakFinalizationRegistry {
        weak var value: JSFinalizationRegistry?
    }

    private var objects: [UnsafeMutableRawPointer?] = []
    private var scopes: [UnsafeMutableRawPointer?] = []
    private var finalizationRegistries: [WeakFinalizationRegistry] = []
    private var compactionThreshold = 4096
    private var scopeCompactionThreshold = 4096
    private var finalizationRegistryCompactionThreshold = 64
    private var allocationsSinceCollection = 0
    private var collectionInterval = JSRealm.minimumCollectionInterval

    /// Whether enough has been allocated since the last cycle pass to justify another.
    var isDueForCollection: Bool { allocationsSinceCollection >= collectionInterval }

    func register(_ object: JSObject) {
        guard object.realm == nil else { return }
        object.realm = self
        object.realmEntry = objects.count
        objects.append(Unmanaged.passUnretained(object).toOpaque())
        allocationsSinceCollection += 1
        if objects.count > compactionThreshold { compactObjects() }
    }

    func unregister(_ object: JSObject) {
        let index = object.realmEntry
        if index >= 0, index < objects.count { objects[index] = nil }
        object.realmEntry = -1
    }

    func register(_ scope: JSScope) {
        guard !scope.registeredInRealm else { return }
        scope.registeredInRealm = true
        scope.realm = self
        scope.realmEntry = scopes.count
        scopes.append(Unmanaged.passUnretained(scope).toOpaque())
        allocationsSinceCollection += 1
        if scopes.count > scopeCompactionThreshold { compactScopes() }
    }

    func unregister(_ scope: JSScope) {
        let index = scope.realmEntry
        if index >= 0, index < scopes.count { scopes[index] = nil }
        scope.realmEntry = -1
    }

    private func compactObjects() {
        var write = 0
        for read in objects.indices {
            guard let raw = objects[read] else { continue }
            let object = Unmanaged<JSObject>.fromOpaque(raw).takeUnretainedValue()
            object.realmEntry = write
            objects[write] = raw
            write += 1
        }
        if write < objects.count { objects.removeLast(objects.count - write) }
        compactionThreshold = max(4096, write * 2)
    }

    private func compactScopes() {
        var write = 0
        for read in scopes.indices {
            guard let raw = scopes[read] else { continue }
            let scope = Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()
            scope.realmEntry = write
            scopes[write] = raw
            write += 1
        }
        if write < scopes.count { scopes.removeLast(scopes.count - write) }
        scopeCompactionThreshold = max(4096, write * 2)
    }

    func registerFinalizationRegistry(_ registry: JSFinalizationRegistry) {
        finalizationRegistries.append(WeakFinalizationRegistry(value: registry))
        if finalizationRegistries.count > finalizationRegistryCompactionThreshold {
            compactFinalizationRegistries()
        }
    }

    var pendingFinalizationCount: Int {
        guard !finalizationRegistries.isEmpty else { return 0 }
        var count = 0
        for entry in finalizationRegistries {
            if let registry = entry.value, registry.cleanupCallback != nil {
                count += registry.deadCellCount
            }
        }
        return count
    }

    func takeNextFinalizationCleanup() -> (callback: JSObject, heldValue: JSValue)? {
        guard !finalizationRegistries.isEmpty else { return nil }
        var hasDeadEntries = false
        for entry in finalizationRegistries {
            guard let registry = entry.value else {
                hasDeadEntries = true
                continue
            }
            guard let callback = registry.cleanupCallback else { continue }
            if let heldValue = registry.takeDeadCellHeldValue() {
                if hasDeadEntries { compactFinalizationRegistries() }
                return (callback, heldValue)
            }
        }
        if hasDeadEntries { compactFinalizationRegistries() }
        return nil
    }

    private func compactFinalizationRegistries() {
        finalizationRegistries.removeAll { $0.value == nil }
        finalizationRegistryCompactionThreshold = max(64, finalizationRegistries.count * 2)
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
        compactObjects()
        compactScopes()
        var graph = JSReferenceGraph()
        for raw in objects {
            guard let raw else { continue }
            graph.enroll(Unmanaged<JSObject>.fromOpaque(raw).takeUnretainedValue())
        }
        for raw in scopes {
            guard let raw else { continue }
            graph.enroll(Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue())
        }
        let outcome = graph.releaseUnreachable(cache: cache)
        allocationsSinceCollection = 0
        collectionInterval = max(JSRealm.minimumCollectionInterval, outcome.examined - outcome.reclaimed)
        return outcome
    }

    func releaseReferences() {
        var liveObjects: [JSObject] = []
        liveObjects.reserveCapacity(objects.count)
        for raw in objects {
            if let raw { liveObjects.append(Unmanaged<JSObject>.fromOpaque(raw).takeUnretainedValue()) }
        }
        var liveScopes: [JSScope] = []
        liveScopes.reserveCapacity(scopes.count)
        for raw in scopes {
            if let raw { liveScopes.append(Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()) }
        }
        objects.removeAll()
        scopes.removeAll()
        finalizationRegistries.removeAll()
        for object in liveObjects {
            object.realmEntry = -1
            object.releaseReferences()
        }
        for scope in liveScopes {
            scope.realmEntry = -1
            scope.releaseReferences()
        }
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
