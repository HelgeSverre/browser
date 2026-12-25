import Foundation

/// The outcome of one cycle pass over a realm.
package struct JSCycleCollection: Equatable, Sendable {
    /// The objects, scopes and internal records inspected.
    package let examined: Int
    /// How many of them were unreachable and had their references released.
    package let reclaimed: Int
}

/// A host may keep one strong cache entry per object for identity. Report only
/// entries that can be evicted. Any unreported reference remains a root.
package protocol JSHostObjectCache: AnyObject {
    func visitCachedObjects(_ graph: inout JSReferenceGraph)
    func removeCachedObject(_ object: JSObject)
    /// The realms without a document that scripts of this one may still refer to.
    func heldRealms() -> [JSHeldRealm]
}

/// A realm that lives only as long as scripts elsewhere keep `hold`.
package struct JSHeldRealm {
    let context: JSContext
    /// Weak, so that this value does not count as a holder.
    weak var hold: (any JSReferenceHolder)?
    /// Ends the realm. The pass calls this when nothing can reach it.
    let close: () -> Void

    package init(context: JSContext, hold: any JSReferenceHolder, close: @escaping () -> Void) {
        self.context = context
        self.hold = hold
        self.close = close
    }
}

/// How a cycle pass treats a holder. An object and a scope have a field for the position that a pass
/// gives them, and any other holder is a record.
package enum JSReferenceKind: UInt8 { case object, scope, record }

/// An engine type whose stored references the cycle pass can enumerate.
package protocol JSReferenceHolder: AnyObject {
    /// Every other type keeps the default.
    var referenceKind: JSReferenceKind { get }

    /// Reports each strong reference stored in this instance, once per stored copy.
    ///
    /// The pass compares these reports with retain counts, so an array or dictionary must be
    /// uniquely referenced before its contents are reported. Leaving a reference out only keeps
    /// its target alive. Reporting one twice, or from shared storage, can release a live target.
    func visitReferences(_ graph: inout JSReferenceGraph)

    /// Drops the stored references. Records that die with their owner keep the default.
    func releaseReferences()
}

extension JSReferenceHolder {
    package var referenceKind: JSReferenceKind { .record }
    package func releaseReferences() {}
}

/// Finds the holders that only other unreachable holders retain.
///
/// Swift has no tracing collector and the engine cannot see into the closures, host tables and
/// call frames that hold script values. The pass therefore works backwards from retain counts:
/// a holder with more retains than the references reported to it is held from outside the graph
/// and is a root. Whatever no root reaches is garbage that only a reference cycle keeps alive.
///
/// One pass can cover several realms, because a cycle can run through the views they have of each
/// other. What the host holds in a realm without a document is a root only while the hold of that
/// realm is reachable.
package struct JSReferenceGraph {
    /// An object, a scope or a record that the pass has found.
    ///
    /// Objects and scopes keep the position that a pass gives them, so that reporting a reference to one
    /// reads a field. The field can be from another pass, on any thread. Whoever has it is a holder of
    /// this pass only if it is the one at that position.
    private struct Holder {
        let reference: Unmanaged<AnyObject>
        let region: Int32
        let kind: JSReferenceKind
        /// Whether the reference is gone from the graph, because a registry has it.
        var isMoved = false

        @inline(__always)
        var object: Unmanaged<JSObject> { .fromOpaque(reference.toOpaque()) }
        @inline(__always)
        var scope: Unmanaged<JSScope> { .fromOpaque(reference.toOpaque()) }
    }

    /// The graph has one reference to each of these until `releaseHolders`. It counts them all in the
    /// same way, because the pass compares their retain counts.
    private var holders = ContiguousArray<Holder>()

    /// An internal record, which the entry in `holders` keeps alive.
    private struct Record {
        let position: Int
        unowned(unsafe) let holder: any JSReferenceHolder
    }
    /// In the order of their positions.
    private var records = ContiguousArray<Record>()
    /// The positions of the records, which have no field for one.
    private var positions: [ObjectIdentifier: Int] = [:]
    /// The reported targets of every holder, concatenated in holder order.
    private var targets = ContiguousArray<Int32>()
    /// Where each holder's targets start. One trailing entry closes the last range.
    private var firstTarget = ContiguousArray<Int>()
    /// Weak entries by the index of the record of their collection. Even a value outside the graph (such
    /// as a primitive) must be dropped when its key dies.
    private var weakEntries: [Int: [(key: Int, value: Int?)]] = [:]

    /// One of the realms that the pass covers.
    private struct Region {
        let realm: ObjectIdentifier
        let cache: (any JSHostObjectCache)?
        /// The position of the hold that this realm depends on.
        var hold: Int?
    }
    private var regions: [Region] = []
    /// For what belongs to no realm, or stays whatever happens to one.
    private static let noRegion: Int32 = -1
    /// The region of the holder being visited.
    private var visitedRegion = Self.noRegion
    /// The index of the record visited last.
    private var visitedRecord: Int?

    // The graph already gives each holder a dense index. Store host edges
    // together instead of allocating a separate array per host wrapper.
    private struct HostEntry {
        var cached = false
        var firstLink: Int?
    }
    private var hostEntries: [HostEntry] = []
    private var hostLinks: [(target: Int, next: Int?)] = []

    /// Which holders a root reaches, by position. Nil before `releaseUnreachable`, and after a pass that
    /// could not tell.
    private var reachable: ContiguousArray<Bool>?

    // MARK: Positions

    @inline(__always)
    private func position(of object: JSObject) -> Int? {
        checked(object.graphPosition, of: Unmanaged.passUnretained(object).toOpaque())
    }

    @inline(__always)
    private func position(of scope: JSScope) -> Int? {
        checked(scope.graphPosition, of: Unmanaged.passUnretained(scope).toOpaque())
    }

    @inline(__always)
    private func checked(_ position: Int32, of holder: UnsafeMutableRawPointer) -> Int? {
        let position = Int(position)
        guard position < holders.count, holders[position].reference.toOpaque() == holder else { return nil }
        return position
    }

    /// The position of a holder of any type.
    private func position(ofAny holder: some JSReferenceHolder) -> Int? {
        switch holder.referenceKind {
        case .object: position(of: unsafeDowncast(holder, to: JSObject.self))
        case .scope: position(of: unsafeDowncast(holder, to: JSScope.self))
        case .record: positions[ObjectIdentifier(holder)]
        }
    }

    /// The position of an object, which joins the graph if the pass covers its realm. Not every object
    /// of a realm is registered, and one that is not can still lead to others through its prototype,
    /// its closure or the host.
    @inline(__always)
    private mutating func enrolledPosition(of object: JSObject) -> Int? {
        position(of: object) ?? enrollUnregistered(object)
    }

    @inline(never)
    private mutating func enrollUnregistered(_ object: JSObject) -> Int? {
        guard let region = region(of: object) else { return nil }
        enroll(.passRetained(object), in: region)
        return position(of: object)
    }

    /// The number of the realm that an object belongs to. Nil if the pass does not cover it.
    private func region(of object: JSObject) -> Int32? {
        guard let realm = object.realm.map({ ObjectIdentifier($0) }) else { return nil }
        // Most references stay in one realm.
        if visitedRegion != Self.noRegion, regions[Int(visitedRegion)].realm == realm { return visitedRegion }
        return regions.firstIndex { $0.realm == realm }.map { Int32($0) }
    }

    private mutating func hostIndex(_ holder: some JSReferenceHolder) -> Int? {
        let found =
            switch holder.referenceKind {
            case .object: enrolledPosition(of: unsafeDowncast(holder, to: JSObject.self))
            case .scope, .record: position(ofAny: holder)
            }
        guard let index = found else { return nil }
        // Internal records can be enrolled while visiting the graph.
        if index >= hostEntries.count {
            hostEntries.append(
                contentsOf: repeatElement(HostEntry(), count: holders.count - hostEntries.count)
            )
        }
        return index
    }

    /// Account for one cache retain, just once even when several paths reach it.
    package mutating func visitCached(_ object: JSObject) {
        if let index = hostIndex(object) { hostEntries[index].cached = true }
    }

    /// A host may expose another object without holding a Swift reference to
    /// its wrapper. These links propagate reachability without counting retains.
    package mutating func link(_ source: some JSReferenceHolder, to target: JSObject) {
        guard let source = hostIndex(source), let destination = enrolledPosition(of: target) else { return }
        hostLinks.append((destination, hostEntries[source].firstLink))
        hostEntries[source].firstLink = hostLinks.count - 1
    }

    // MARK: Enrolling

    init(registeredCount: Int) {
        // The compact registries give a lower bound on the graph size.
        // Reserve space for their entries and the calibration holder.
        holders.reserveCapacity(registeredCount + 1)
        firstTarget.reserveCapacity(registeredCount + 2)
        targets.reserveCapacity(registeredCount)
        // A holder nothing else references measures the retains the pass itself adds.
        enroll(.passRetained(JSScope(parent: nil)), in: Self.noRegion)
    }

    /// Adds a realm and returns its number.
    mutating func addRegion(_ realm: JSRealm, cache: (any JSHostObjectCache)?) -> Int32 {
        regions.append(Region(realm: ObjectIdentifier(realm), cache: cache))
        return Int32(regions.count - 1)
    }

    /// Makes what the host holds in a realm depend on `hold`. The hold itself belongs to no realm.
    mutating func setHold(_ hold: any JSReferenceHolder, of region: Int32) {
        visitedRegion = Self.noRegion
        enroll(record: hold)
        regions[Int(region)].hold = position(ofAny: hold)
    }

    /// Adds an object to the graph, which takes over the reference of the caller.
    mutating func enroll(_ object: Unmanaged<JSObject>, in region: Int32) {
        let isAdded = object._withUnsafeGuaranteedRef { object in
            // A position takes the 32 bits that are free in an object. A graph that large does not
            // fit in memory, and a holder left out of one is only kept alive.
            guard position(of: object) == nil, let position = Int32(exactly: holders.count) else {
                return false
            }
            object.graphPosition = position
            return true
        }
        guard isAdded else { return object.release() }
        holders.append(Holder(reference: .fromOpaque(object.toOpaque()), region: region, kind: .object))
    }

    mutating func enroll(_ scope: Unmanaged<JSScope>, in region: Int32) {
        let isAdded = scope._withUnsafeGuaranteedRef { scope in
            // As for an object.
            guard position(of: scope) == nil, let position = Int32(exactly: holders.count) else {
                return false
            }
            scope.graphPosition = position
            return true
        }
        guard isAdded else { return scope.release() }
        holders.append(Holder(reference: .fromOpaque(scope.toOpaque()), region: region, kind: .scope))
    }

    /// Adds a holder unless it is there already. One that does not know its realm belongs to that of the
    /// holder which reports it.
    private mutating func enroll(record: some JSReferenceHolder) {
        switch record.referenceKind {
        case .object:
            let object = unsafeDowncast(record, to: JSObject.self)
            enroll(.passRetained(object), in: region(of: object) ?? visitedRegion)
        case .scope: enroll(.passRetained(unsafeDowncast(record, to: JSScope.self)), in: visitedRegion)
        case .record:
            guard positions[ObjectIdentifier(record)] == nil, Int32(exactly: holders.count) != nil else {
                return
            }
            positions[ObjectIdentifier(record)] = holders.count
            records.append(Record(position: holders.count, holder: record))
            let reference = Unmanaged.passRetained(record as AnyObject)
            holders.append(Holder(reference: reference, region: visitedRegion, kind: .record))
        }
    }

    // MARK: Reporting

    @inline(__always)
    private mutating func report(_ position: Int?) {
        if let position { targets.append(Int32(truncatingIfNeeded: position)) }
    }

    /// Reports a reference to an object. One of a realm that the pass does not cover is skipped, which
    /// leaves everything it references pinned.
    @inline(__always)
    mutating func visit(_ object: JSObject?) {
        if let object { report(enrolledPosition(of: object)) }
    }

    mutating func visit(_ scope: JSScope?) {
        if let scope { report(position(of: scope)) }
    }

    @inline(__always)
    package mutating func visit(_ value: JSValue) {
        if case .object(let object) = value { report(enrolledPosition(of: object)) }
    }

    package mutating func visit(_ value: JSValue?) {
        if let value { visit(value) }
    }

    mutating func visit(_ property: JSProperty) {
        switch property.slot {
        case .data(let value): visit(value)
        case .accessor(let getter, let setter):
            visit(getter)
            visit(setter)
        case .host: break
        }
    }

    /// Reports a value the holder being visited stores for a key it does not retain.
    mutating func visit(_ value: JSValue, heldFor key: AnyObject?) {
        // A key outside the graph can never be shown unreachable, so the value is held outright.
        guard let object = key as? JSObject, let keyPosition = enrolledPosition(of: object) else {
            visit(value)
            return
        }
        guard let record = visitedRecord else { preconditionFailure("only a record has weak entries") }
        var valuePosition: Int?
        if case .object(let object) = value { valuePosition = enrolledPosition(of: object) }
        weakEntries[record, default: []].append((keyPosition, valuePosition))
    }

    /// Reports a reference to an internal record, enrolling it the first time it is seen.
    package mutating func visit(record: (some JSReferenceHolder)?) {
        guard let record else { return }
        enroll(record: record)
        report(position(ofAny: record))
    }

    // MARK: The pass

    var holderCount: Int { holders.count }

    /// Whether the pass covers what a holder of a region holds. A realm whose hold is unreachable stays
    /// whole for its host to close.
    func isOpen(_ region: Int32) -> Bool {
        guard region != Self.noRegion, let hold = regions[Int(region)].hold else { return true }
        return reachable?[hold] ?? true
    }

    /// Releases the references of every holder no root reaches.
    mutating func releaseUnreachable() -> JSCycleCollection {
        for region in regions { region.cache?.visitCachedObjects(&self) }
        visitHolders()
        let examined = holders.count - 1
        guard let reachable = findReachable() else {
            assertionFailure("a holder reported more references than its target retains")
            return JSCycleCollection(examined: examined, reclaimed: 0)
        }
        self.reachable = reachable

        for (position, entry) in hostEntries.enumerated() where entry.cached && !reachable[position] {
            let holder = holders[position]
            guard holder.region != Self.noRegion, holder.kind == .object, isOpen(holder.region) else {
                continue
            }
            regions[Int(holder.region)].cache?.removeCachedObject(holder.object.takeUnretainedValue())
        }
        var reclaimed = 0
        var record = 0
        for (position, holder) in holders.enumerated() {
            let isRecord = holder.kind == .record
            if isRecord { record += 1 }
            guard !reachable[position], isOpen(holder.region) else { continue }
            reclaimed += 1
            switch holder.kind {
            case .object: holder.object._withUnsafeGuaranteedRef { $0.releaseReferences() }
            case .scope: holder.scope._withUnsafeGuaranteedRef { $0.releaseReferences() }
            case .record: records[record - 1].holder.releaseReferences()
            }
        }
        // An entry whose key is being freed would otherwise retain its value until a later pass.
        for (owner, entries) in weakEntries {
            let collection = records[owner].holder as? JSWeakCollection
            for entry in entries where !reachable[entry.key] {
                collection?.removeEntry(for: holders[entry.key].reference.takeUnretainedValue())
            }
        }
        return JSCycleCollection(examined: examined, reclaimed: reclaimed)
    }

    /// Collects the references that every holder reports, those found on the way included.
    private mutating func visitHolders() {
        var position = 0
        while position < holders.count {
            firstTarget.append(targets.count)
            let holder = holders[position]
            visitedRegion = holder.region
            switch holder.kind {
            case .object: holder.object._withUnsafeGuaranteedRef { $0.visitReferences(&self) }
            case .scope: holder.scope._withUnsafeGuaranteedRef { $0.visitReferences(&self) }
            case .record:
                let record = visitedRecord.map { $0 + 1 } ?? 0
                assert(records[record].position == position)
                visitedRecord = record
                records[record].holder.visitReferences(&self)
            }
            position += 1
        }
        firstTarget.append(targets.count)
    }

    /// Marks what a reference from outside the graph leads to. Nil when the reports do not add up.
    private func findReachable() -> ContiguousArray<Bool>? {
        // Every holder is read the same way, so the unreferenced first holder gives the count that
        // this array and this loop contribute.
        var outside = ContiguousArray(
            holders.lazy.map { $0.reference._withUnsafeGuaranteedRef { CFGetRetainCount($0) } }
        )
        let base = outside[0]
        for target in targets { outside[Int(target)] -= 1 }
        for target in hostEntries.indices where hostEntries[target].cached { outside[target] -= 1 }
        for entries in weakEntries.values {
            for case (_, let value?) in entries { outside[value] -= 1 }
        }

        var reachable = ContiguousArray(repeating: false, count: holders.count)
        reachable[0] = true
        var pending = ContiguousArray<Int>()
        func mark(_ target: Int) {
            guard !reachable[target] else { return }
            reachable[target] = true
            pending.append(target)
        }
        // Positions that become roots once a hold is reachable.
        var heldRoots: [Int: [Int]] = [:]
        for position in holders.indices.dropFirst() where outside[position] != base {
            guard outside[position] > base else { return nil }
            let region = holders[position].region
            if region != Self.noRegion, let hold = regions[Int(region)].hold {
                heldRoots[hold, default: []].append(position)
            } else {
                mark(position)
            }
        }
        let weakOwners = Dictionary(uniqueKeysWithValues: weakEntries.keys.map { (records[$0].position, $0) })
        // Visit each collection once. If a key is still missing, only that key needs to revisit
        // its values, even when those values lead to more collections or keys.
        var waitingForKey: [Int: [Int]] = [:]
        while let position = pending.popLast() {
            for index in firstTarget[position]..<firstTarget[position + 1] { mark(Int(targets[index])) }
            if position < hostEntries.count {
                var link = hostEntries[position].firstLink
                while let index = link {
                    mark(hostLinks[index].target)
                    link = hostLinks[index].next
                }
            }
            if !heldRoots.isEmpty {
                for root in heldRoots.removeValue(forKey: position) ?? [] { mark(root) }
            }
            guard !weakEntries.isEmpty else { continue }
            for value in waitingForKey.removeValue(forKey: position) ?? [] { mark(value) }
            for entry in weakOwners[position].flatMap({ weakEntries[$0] }) ?? [] {
                guard let value = entry.value, !reachable[value] else { continue }
                if reachable[entry.key] {
                    mark(value)
                } else {
                    waitingForKey[entry.key, default: []].append(value)
                }
            }
        }
        return reachable
    }

    // MARK: Giving the holders back

    /// Passes on the reference to each object in a range of positions that stays registered: one that a
    /// root reaches, or any one of a realm that the pass left whole.
    mutating func moveObjects(in range: Range<Int>, to registry: (Unmanaged<JSObject>) -> Void) {
        for position in range where stays(position) {
            assert(holders[position].kind == .object)
            holders[position].isMoved = true
            registry(holders[position].object)
        }
    }

    mutating func moveScopes(in range: Range<Int>, to registry: (Unmanaged<JSScope>) -> Void) {
        for position in range where stays(position) {
            assert(holders[position].kind == .scope)
            holders[position].isMoved = true
            registry(holders[position].scope)
        }
    }

    private func stays(_ position: Int) -> Bool {
        guard let reachable, isOpen(holders[position].region) else { return true }
        return reachable[position]
    }

    /// Gives up the remaining references, which frees what the pass has emptied. The graph is of no use
    /// afterwards.
    mutating func releaseHolders() {
        for holder in holders where !holder.isMoved { holder.reference.release() }
        holders = []
    }
}

extension Array {
    /// Gives this array storage that no other value shares.
    package mutating func claimStorage() {
        if !isEmpty { withUnsafeMutableBufferPointer { _ in } }
    }
}

extension Dictionary {
    /// Reserving the current count guarantees unique storage without rewriting an entry.
    mutating func claimStorage() {
        if !isEmpty { reserveCapacity(count) }
    }
}

extension JSObject: JSReferenceHolder {
    package var referenceKind: JSReferenceKind { .object }

    package func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(prototype)
        extra?.visitReferences(&graph)
        if holdsObjects { forEachStoredValue { graph.visit($0) } }
        asFunction?.visitTarget(&graph)
        switch builtinSlots {
        case .numberFormat(let state): graph.visit(state.boundFormat)
        case .intl(let record): graph.visit(record.bound)
        case .classElements(let state): graph.visit(record: state)
        case .iteration(let state): graph.visit(record: state)
        case .generator(let state): graph.visit(record: state)
        case .regExpIteration(let state): graph.visit(record: state)
        case .collection(let state): graph.visit(record: state)
        case .weakCollection(let state): graph.visit(record: state)
        case .finalizationRegistry(let state): graph.visit(record: state)
        case .promise(let state): graph.visit(record: state)
        case .dataView(let state): graph.visit(record: state)
        case .iteratorHelper(let state): graph.visit(record: state)
        case .wrappedIterator(let state): graph.visit(record: state)
        case .typedArray(let state): graph.visit(record: state)
        case .proxy(let state): graph.visit(record: state)
        case .arrayBuffer, .dateTimeFormat, .weakRef, .regExp, nil: break
        }
    }
}

extension JSTypedArray: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(bufferObject) }
}

extension JSDataView: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(bufferObject) }
}

extension JSScope: JSReferenceHolder {
    package var referenceKind: JSReferenceKind { .scope }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        bindings.claimStorage()
        imports.claimStorage()
        resources.claimStorage()
        for resource in resources {
            graph.visit(resource.value)
            graph.visit(resource.method)
        }
        graph.visit(parent)
        graph.visit(object)
        graph.visit(thisValue)
        graph.visit(importMeta)
        graph.visit(function)
        graph.visit(newTarget)
        bindings.forEachValue { graph.visit($0.value) }
        for target in imports.values { graph.visit(target.scope) }
    }
}

extension JSClassElements: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        privateMethods.claimStorage()
        fields.claimStorage()
        for (_, property) in privateMethods { graph.visit(property) }
        for field in fields { graph.visit(field.initializer) }
    }
}

extension JSIterationState: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(target)
        graph.visit(record: collection)
    }
}

extension JSRegExpIteration: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(matcher) }
}

extension JSProxy: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(target)
        graph.visit(handler)
        if let foreign {
            graph.visit(foreign.object)
            graph.visit(record: foreign.hold)
        }
    }
}

extension JSPromise: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        fulfillReactions.claimStorage()
        rejectReactions.claimStorage()
        graph.visit(result)
        for reaction in fulfillReactions { graph.visit(record: reaction) }
        for reaction in rejectReactions { graph.visit(record: reaction) }
    }
}

extension JSPromiseReaction: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(handler)
        graph.visit(record: capability)
    }
}

extension JSPromiseCapability: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(promise)
        graph.visit(resolve)
        graph.visit(reject)
    }
}

extension JSIteratorRecord: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(iterator)
        graph.visit(next)
    }
}
