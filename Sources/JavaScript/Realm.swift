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

    // Reuse slots as ARC releases temporaries. This keeps registration O(1)
    // even when most of the realm is long lived. Indices remain stable until
    // the next cycle pass, when the registry is compacted for traversal.
    private struct Registry {
        var entries: [UnsafeMutableRawPointer?] = []
        private var holes: [Int] = []

        mutating func insert(_ pointer: UnsafeMutableRawPointer) -> Int {
            if let index = holes.popLast() {
                entries[index] = pointer
                return index
            }
            entries.append(pointer)
            return entries.count - 1
        }

        mutating func remove(_ index: Int) {
            guard entries.indices.contains(index) else { return }
            if index == entries.count - 1 {
                entries.removeLast()
            } else {
                entries[index] = nil
                holes.append(index)
            }
        }

        mutating func compact(_ moved: (UnsafeMutableRawPointer, Int) -> Void) {
            guard let first = holes.min() else { return }
            var write = first
            for read in (first + 1)..<entries.count {
                guard let raw = entries[read] else { continue }
                moved(raw, write)
                entries[write] = raw
                write += 1
            }
            entries.removeLast(entries.count - write)
            holes.removeAll(keepingCapacity: true)
        }
    }

    private var objects = Registry()
    private var scopes = Registry()
    private var finalizationRegistries: [WeakFinalizationRegistry] = []
    private var finalizationRegistryCompactionThreshold = 64
    private var allocationsSinceCollection = 0
    private var collectionInterval = JSRealm.minimumCollectionInterval

    /// Whether enough has been allocated since the last cycle pass to justify another.
    var isDueForCollection: Bool { allocationsSinceCollection >= collectionInterval }

    func register(_ object: JSObject) {
        guard object.realm == nil else { return }
        object.realm = self
        object.realmEntry = objects.insert(Unmanaged.passUnretained(object).toOpaque())
        allocationsSinceCollection += 1
    }

    func unregister(_ object: JSObject) {
        objects.remove(object.realmEntry)
        object.realmEntry = -1
    }

    func register(_ scope: JSScope) {
        guard !scope.registeredInRealm else { return }
        scope.registeredInRealm = true
        scope.realm = self
        scope.realmEntry = scopes.insert(Unmanaged.passUnretained(scope).toOpaque())
        allocationsSinceCollection += 1
    }

    func unregister(_ scope: JSScope) {
        scopes.remove(scope.realmEntry)
        scope.realmEntry = -1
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
        objects.compact { Unmanaged<JSObject>.fromOpaque($0).takeUnretainedValue().realmEntry = $1 }
        scopes.compact { Unmanaged<JSScope>.fromOpaque($0).takeUnretainedValue().realmEntry = $1 }
        var graph = JSReferenceGraph(registeredCount: objects.entries.count + scopes.entries.count)
        for raw in objects.entries {
            guard let raw else { continue }
            graph.enroll(Unmanaged<JSObject>.fromOpaque(raw).takeUnretainedValue())
        }
        for raw in scopes.entries {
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
        liveObjects.reserveCapacity(objects.entries.count)
        for raw in objects.entries {
            if let raw { liveObjects.append(Unmanaged<JSObject>.fromOpaque(raw).takeUnretainedValue()) }
        }
        var liveScopes: [JSScope] = []
        liveScopes.reserveCapacity(scopes.entries.count)
        for raw in scopes.entries {
            if let raw { liveScopes.append(Unmanaged<JSScope>.fromOpaque(raw).takeUnretainedValue()) }
        }
        objects = Registry()
        scopes = Registry()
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
