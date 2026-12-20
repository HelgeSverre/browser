// Concrete weak slots let Swift use native weak loads for both classes.
private protocol RealmReference {
    associatedtype Value: AnyObject
    var value: Value? { get set }
    init(value: Value?)
}

/// One identity and weak registry per context. Objects retain this identity
/// so a stale callback cannot be reused by a later context.
final class JSRealm {
    /// The fewest allocations between two cycle passes.
    static let minimumCollectionInterval = 16_384

    // Host references may be released when a different executor drains its
    // autorelease pool. Only the realm mutates these arrays. ARC clears weak
    // slots, and a successful weak load keeps the value alive during enrollment.
    private struct ObjectReference: RealmReference {
        weak var value: JSObject?
    }

    private struct ScopeReference: RealmReference {
        weak var value: JSScope?
    }

    private struct FinalizationReference {
        weak var value: JSFinalizationRegistry?
    }

    private struct Registry<Reference: RealmReference> {
        typealias Value = Reference.Value
        private(set) var entries: [Reference] = []
        private var compactionThreshold = 4096

        mutating func insert(_ value: Value) {
            entries.append(Reference(value: value))
            // A long activation can allocate many temporaries before the
            // next cycle pass. Amortize scans over the surviving entries.
            if entries.count >= compactionThreshold { compact() }
        }

        mutating func compact() {
            var live = 0
            for index in entries.indices {
                guard let value = entries[index].value else { continue }
                if live != index { entries[live].value = value }
                live += 1
            }
            entries.removeLast(entries.count - live)
            compactionThreshold = max(4096, live * 2)
        }

        func snapshot() -> [Value] {
            var result = [Value]()
            result.reserveCapacity(entries.count)
            for index in entries.indices {
                if let value = entries[index].value { result.append(value) }
            }
            return result
        }
    }

    private var objects = Registry<ObjectReference>()
    private var scopes = Registry<ScopeReference>()
    private var finalizationRegistries: [FinalizationReference] = []
    private var finalizationRegistryCompactionThreshold = 64
    private var allocationsSinceCollection = 0
    private var collectionInterval = JSRealm.minimumCollectionInterval

    /// Whether enough has been allocated since the last cycle pass to justify another.
    var isDueForCollection: Bool { allocationsSinceCollection >= collectionInterval }

    // Keep a short window of fresh script objects so temporaries can die
    // without moving their reference counts into Swift weak side tables.
    // The window bounds the extra lifetimes, never the number of live objects.
    private var recent = [JSObject?](repeating: nil, count: 4)
    private var next = 0

    func register(_ object: JSObject, duringScript: Bool = false) {
        guard object.realm == nil else { return }
        object.realm = self
        allocationsSinceCollection += 1
        if duringScript && (object.kind == .ordinary || object.kind == .array) {
            replaceOldest(with: object)
        } else {
            objects.insert(object)
        }
    }

    private func replaceOldest(with object: JSObject?) {
        var oldest = object
        swap(&recent[next], &oldest)
        next = (next + 1) % recent.count
        // A host release can race this decision. An extra reference only
        // causes a weak registration, and the local keeps the object alive.
        if !isKnownUniquelyReferenced(&oldest), let oldest { objects.insert(oldest) }
    }

    func finishRegistration() {
        for _ in recent.indices { replaceOldest(with: nil) }
    }

    func register(_ scope: JSScope) {
        guard !scope.registeredInRealm else { return }
        scope.registeredInRealm = true
        scopes.insert(scope)
        allocationsSinceCollection += 1
    }

    func registerFinalizationRegistry(_ registry: JSFinalizationRegistry) {
        finalizationRegistries.append(FinalizationReference(value: registry))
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
    func collectCycles(in interpreter: JSInterpreter, cache: (any JSHostObjectCache)?) -> JSCycleCollection {
        objects.compact()
        scopes.compact()
        let roots = interpreter.permanentObjects
        var graph = JSReferenceGraph(
            registeredCount: objects.entries.count + scopes.entries.count + roots.count + 2
        )
        for object in roots { graph.enroll(object) }
        graph.enroll(interpreter.globalObjectScope)
        graph.enroll(interpreter.globalScope)
        for i in objects.entries.indices { graph.enroll(objects.entries[i].value) }
        for i in scopes.entries.indices { graph.enroll(scopes.entries[i].value) }
        let outcome = graph.releaseUnreachable(cache: cache)
        allocationsSinceCollection = 0
        collectionInterval = max(JSRealm.minimumCollectionInterval, outcome.examined - outcome.reclaimed)
        return outcome
    }

    func releaseReferences() {
        let liveObjects = objects.snapshot()
        let liveScopes = scopes.snapshot()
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
