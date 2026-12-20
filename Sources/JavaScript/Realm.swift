/// One identity and weak registry per context. Objects retain this identity
/// so a stale callback cannot be reused by a later context.
final class JSRealm {
    /// The fewest allocations between two cycle passes.
    static let minimumCollectionInterval = 16_384

    // Host references may be released when a different executor drains its
    // autorelease pool. Only the realm mutates these arrays. ARC clears weak
    // slots, and a successful weak load keeps the value alive during enrollment.
    private struct Reference<Value: AnyObject> {
        weak var value: Value?
    }

    private struct Registry<Value: AnyObject> {
        private(set) var entries: [Reference<Value>] = []
        private var compactionThreshold = 4096

        mutating func insert(_ value: Value) {
            if !entries.isEmpty, entries[entries.count - 1].value == nil {
                entries[entries.count - 1].value = value
                return
            }
            entries.append(Reference(value: value))
            // A long activation can allocate many temporaries before the
            // next cycle pass. Amortize scans over the surviving entries.
            if entries.count >= compactionThreshold { compact() }
        }

        mutating func compact() {
            entries.removeAll { $0.value == nil }
            compactionThreshold = max(4096, entries.count * 2)
        }
    }

    private var objects = Registry<JSObject>()
    private var scopes = Registry<JSScope>()
    private var finalizationRegistries: [Reference<JSFinalizationRegistry>] = []
    private var finalizationRegistryCompactionThreshold = 64
    private var allocationsSinceCollection = 0
    private var collectionInterval = JSRealm.minimumCollectionInterval

    /// Whether enough has been allocated since the last cycle pass to justify another.
    var isDueForCollection: Bool { allocationsSinceCollection >= collectionInterval }

    func register(_ object: JSObject) {
        guard object.realm == nil else { return }
        object.realm = self
        objects.insert(object)
        allocationsSinceCollection += 1
    }

    func register(_ scope: JSScope) {
        guard !scope.registeredInRealm else { return }
        scope.registeredInRealm = true
        scopes.insert(scope)
        allocationsSinceCollection += 1
    }

    func registerFinalizationRegistry(_ registry: JSFinalizationRegistry) {
        finalizationRegistries.append(Reference(value: registry))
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
        objects.compact()
        scopes.compact()
        var graph = JSReferenceGraph(registeredCount: objects.entries.count + scopes.entries.count)
        for entry in objects.entries { graph.enroll(entry.value) }
        for entry in scopes.entries { graph.enroll(entry.value) }
        let outcome = graph.releaseUnreachable(cache: cache)
        allocationsSinceCollection = 0
        collectionInterval = max(JSRealm.minimumCollectionInterval, outcome.examined - outcome.reclaimed)
        return outcome
    }

    func releaseReferences() {
        let liveObjects = objects.entries.compactMap(\.value)
        let liveScopes = scopes.entries.compactMap(\.value)
        objects = Registry()
        scopes = Registry()
        finalizationRegistries.removeAll()
        for object in liveObjects { object.releaseReferences() }
        for scope in liveScopes { scope.releaseReferences() }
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
