/// One identity and strong registry per context. Objects retain this identity
/// so a stale callback cannot be reused by a later context.
final class JSRealm {
    /// The fewest allocations between two cycle passes.
    static let minimumCollectionInterval = 16_384

    // Only the script executor mutates these arrays. Holding strong references
    // avoids allocating Swift weak side tables for ordinary objects and scopes.
    // A host on another thread can safely release its own strong reference
    // concurrently; the next compaction on the script thread observes uniqueness
    // and drops the last reference.
    private struct FinalizationReference {
        weak var value: JSFinalizationRegistry?
    }

    private struct Registry<Value: AnyObject> {
        private static var minimumCompactionThreshold: Int { 4096 }
        var entries: [Value] = []
        private var compactionThreshold = Registry.minimumCompactionThreshold

        var isDueForCompaction: Bool { entries.count >= compactionThreshold }

        mutating func insert(_ value: Value) {
            entries.append(value)
            // A long activation can allocate many temporaries before the
            // next cycle pass. Amortize scans over the surviving entries.
            if entries.count >= compactionThreshold { compact() }
        }

        mutating func compact() {
            guard !entries.isEmpty else {
                compactionThreshold = Registry.minimumCompactionThreshold
                return
            }
            var pass = 0
            while pass < 3 {
                let before = entries.count
                var index = before
                while index > 0 {
                    index -= 1
                    if isKnownUniquelyReferenced(&entries[index]) {
                        let last = entries.count - 1
                        if index != last {
                            entries[index] = entries[last]
                        }
                        entries.removeLast()
                    }
                }
                pass += 1
                if entries.count == before || entries.isEmpty { break }
            }
            updateCompactionThreshold()
        }

        mutating func updateCompactionThreshold() {
            compactionThreshold = max(Registry.minimumCompactionThreshold, entries.count * 2)
        }
    }

    /// The shapes that the objects of this realm share.
    let shapes = JSShapeTable()

    /// What the `prototype` object of a function inherits from, by the kind of function.
    struct PrototypeBases {
        unowned(unsafe) let ordinary: JSObject
        unowned(unsafe) let generator: JSObject
        unowned(unsafe) let asyncGenerator: JSObject
    }

    /// Set while the interpreter, which owns these objects, keeps them alive. Without them, a
    /// `prototype` that has not been created reads as absent.
    var prototypeBases: PrototypeBases?

    func prototypeBase(of node: JSFunctionNode) -> JSObject? {
        guard let prototypeBases else { return nil }
        guard node.isGenerator else { return prototypeBases.ordinary }
        return node.isAsync ? prototypeBases.asyncGenerator : prototypeBases.generator
    }

    private var objects = Registry<JSObject>()
    private var scopes = Registry<JSScope>()
    private var finalizationRegistries: [FinalizationReference] = []
    private var finalizationRegistryCompactionThreshold = 64
    private var allocationsSinceCollection = 0
    private var collectionInterval = JSRealm.minimumCollectionInterval
    private(set) var collecting = false
    fileprivate(set) var needsIdleCollection = false

    /// Whether enough has been allocated since the last cycle pass to justify another.
    var isDueForCollection: Bool { allocationsSinceCollection >= collectionInterval }

    // Keep a short window of fresh ordinary objects and arrays so temporaries
    // die without entering the main registry. Draining newest-to-oldest lets
    // a newly constructed container drop before the child it holds.
    private static let recentCapacity = 64
    private var recent: [JSObject] = {
        var buffer: [JSObject] = []
        buffer.reserveCapacity(JSRealm.recentCapacity)
        return buffer
    }()

    init() { shapes.enter(self) }

    func register(_ object: JSObject, duringScript: Bool = false) {
        guard !object.isRegistered else { return }
        object.enter(self)
        allocationsSinceCollection += 1
        if duringScript && (object.kind == .ordinary || object.kind == .array) {
            if recent.count == JSRealm.recentCapacity { flushRecent() }
            recent.append(object)
        } else {
            objects.insert(object)
        }
    }

    private func flushRecent() {
        while var candidate = recent.popLast() {
            // A host release on another thread can race this decision. Seeing
            // an extra reference only promotes the object into the registry.
            if !isKnownUniquelyReferenced(&candidate) {
                objects.insert(candidate)
            }
        }
    }

    func finishRegistration() {
        flushRecent()
        if !finalizationRegistries.isEmpty {
            compactFinalizationRegistries()
            if !finalizationRegistries.isEmpty {
                objects.compact()
                scopes.compact()
                return
            }
        }
        if objects.isDueForCompaction { objects.compact() }
        if scopes.isDueForCompaction { scopes.compact() }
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
            for case .object(let child) in object.storedValues { pending.append(child) }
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
        guard !collecting else { return JSCycleCollection(examined: 0, reclaimed: 0) }
        var parts = [CollectedRealm(interpreter: interpreter, cache: cache)]
        for held in cache?.heldRealms() ?? [] where held.context.canCollectCycles {
            parts.append(
                CollectedRealm(
                    interpreter: held.context.interpreter,
                    cache: held.context.hostObjectCache,
                    held: held
                )
            )
        }
        for part in parts { part.realm.collecting = true }
        defer { for part in parts { part.realm.collecting = false } }
        for index in parts.indices { parts[index].takeRegistered() }
        var graph = JSReferenceGraph(registeredCount: parts.reduce(0) { $0 + $1.count })
        for index in parts.indices { parts[index].enroll(in: &graph) }
        let regions = parts.map { part in
            JSReferenceGraph.Region(
                holders: part.range,
                cache: part.cache,
                hold: part.held?.hold.flatMap { graph.enroll(hold: $0) }
            )
        }
        let (outcome, reachable) = graph.releaseUnreachable(in: regions)
        for (index, region) in regions.enumerated() {
            let isOpen = region.hold.map { reachable?[$0] ?? true } ?? true
            parts[index].restore(from: graph, reachable: isOpen ? reachable : nil)
            parts[index].realm.shapes.prune()
            if !isOpen { parts[index].held?.close() }
        }
        collectionInterval = max(JSRealm.minimumCollectionInterval, outcome.examined - outcome.reclaimed)
        return outcome
    }

    /// Counts the objects of a realm that this one now keeps alive as its own allocations.
    func countAllocations(of other: JSRealm) {
        allocationsSinceCollection += other.objects.entries.count + other.scopes.entries.count
    }

    /// One realm's share of a cycle pass.
    private struct CollectedRealm {
        let interpreter: JSInterpreter
        let cache: (any JSHostObjectCache)?
        var held: JSHeldRealm?
        private var objects: [JSObject] = []
        private var scopes: [JSScope] = []
        private var objectRange = 0..<0
        private(set) var range = 0..<0

        init(interpreter: JSInterpreter, cache: (any JSHostObjectCache)?, held: JSHeldRealm? = nil) {
            self.interpreter = interpreter
            self.cache = cache
            self.held = held
        }

        var realm: JSRealm { interpreter.realm }
        /// The registered holders and the roots of the interpreter.
        var count: Int { objects.count + scopes.count + 32 }

        mutating func takeRegistered() {
            // An in-script pass preserves the host's caches and the turn's kept
            // objects. Revisit those roots at the usual outermost boundary.
            realm.needsIdleCollection = interpreter.activations > 0
            // A string that is still indexed is transcoded again, and any other one is let go.
            interpreter.codeUnits.removeAll()
            realm.flushRecent()
            realm.objects.compact()
            realm.scopes.compact()
            swap(&realm.objects.entries, &objects)
            swap(&realm.scopes.entries, &scopes)
        }

        mutating func enroll(in graph: inout JSReferenceGraph) {
            let start = graph.holderCount
            for object in interpreter.permanentObjects { graph.enroll(object) }
            graph.enroll(interpreter.globalObjectScope)
            graph.enroll(interpreter.globalScope)
            let firstObject = graph.holderCount
            for object in objects { graph.enroll(object) }
            objectRange = firstObject..<graph.holderCount
            for scope in scopes { graph.enroll(scope) }
            range = start..<graph.holderCount
            // Drop local strong references so `graph.holders` holds the sole tracked
            // retain matching the calibration holder during reachability analysis.
            objects.removeAll(keepingCapacity: true)
            scopes.removeAll(keepingCapacity: true)
        }

        mutating func restore(from graph: JSReferenceGraph, reachable: [Bool]?) {
            graph.survivors(in: objectRange, reachable: reachable, into: &objects)
            graph.survivors(
                in: objectRange.upperBound..<range.upperBound,
                reachable: reachable,
                into: &scopes
            )
            swap(&realm.objects.entries, &objects)
            swap(&realm.scopes.entries, &scopes)
            realm.objects.updateCompactionThreshold()
            realm.scopes.updateCompactionThreshold()
            realm.allocationsSinceCollection = 0
        }
    }

    func releaseReferences() {
        var liveObjects: [JSObject] = []
        var liveScopes: [JSScope] = []
        swap(&objects.entries, &liveObjects)
        swap(&scopes.entries, &liveScopes)
        liveObjects.append(contentsOf: recent)
        recent.removeAll(keepingCapacity: false)
        objects.updateCompactionThreshold()
        scopes.updateCompactionThreshold()
        finalizationRegistries.removeAll()
        for object in liveObjects { object.releaseReferences() }
        for scope in liveScopes { scope.releaseReferences() }
    }
}
