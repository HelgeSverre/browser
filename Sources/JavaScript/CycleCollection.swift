import Foundation
import Synchronization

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

/// An engine type whose stored references the cycle pass can enumerate.
package protocol JSReferenceHolder: AnyObject {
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
    private static let passes = Atomic<UInt64>(0)

    private var holders: [any JSReferenceHolder] = []
    /// Objects and scopes keep the position this pass gives them, marked with the number of
    /// the pass, so that reporting a reference to one reads a field. A mark from another
    /// pass, on any thread, never equals this number.
    private let pass = JSReferenceGraph.passes.add(1, ordering: .relaxed).newValue
    /// The positions of the internal records, which have no field for one.
    private var positions: [ObjectIdentifier: Int] = [:]
    /// The reported targets of every holder, concatenated in holder order.
    private var targets: [Int] = []
    /// Where each holder's targets start. One trailing entry closes the last range.
    private var firstTarget: [Int] = []
    /// Weak entries grouped by collection. Even a value outside the graph (such as a primitive)
    /// must be dropped when its key dies.
    private var weakEntries: [Int: [(key: Int, value: Int?)]] = [:]

    // The graph already gives each holder a dense index. Store host edges
    // together instead of allocating a separate array per host wrapper.
    private struct HostEntry {
        var cached = false
        var firstLink: Int?
    }
    private var hostEntries: [HostEntry] = []
    private var hostLinks: [(target: Int, next: Int?)] = []

    @inline(__always)
    private func position(of object: JSObject) -> Int? {
        object.graphPass == pass ? Int(object.graphPosition) : nil
    }

    @inline(__always)
    private func position(of scope: JSScope) -> Int? {
        scope.graphPass == pass ? Int(scope.graphPosition) : nil
    }

    /// The position of a holder of any type.
    private func position(ofAny holder: AnyObject) -> Int? {
        if let object = holder as? JSObject { return position(of: object) }
        if let scope = holder as? JSScope { return position(of: scope) }
        return positions[ObjectIdentifier(holder)]
    }

    private mutating func hostIndex(_ holder: some JSReferenceHolder) -> Int? {
        guard let index = position(ofAny: holder) else { return nil }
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
        guard let source = hostIndex(source), let destination = position(of: target) else { return }
        hostLinks.append((destination, hostEntries[source].firstLink))
        hostEntries[source].firstLink = hostLinks.count - 1
    }

    init(registeredCount: Int) {
        // The compact registries give a lower bound on the graph size.
        // Reserve space for their entries and the calibration holder.
        holders.reserveCapacity(registeredCount + 1)
        firstTarget.reserveCapacity(registeredCount + 2)
        targets.reserveCapacity(registeredCount)
        // A holder nothing else references measures the retains the pass itself adds.
        enroll(JSScope(parent: nil))
    }

    /// Adds a holder to the graph. Registered objects and scopes are enrolled before the pass runs.
    mutating func enroll(_ holder: (some JSReferenceHolder)?) {
        guard let holder else { return }
        if let object = holder as? JSObject { return enroll(object) }
        if let scope = holder as? JSScope { return enroll(scope) }
        guard positions[ObjectIdentifier(holder)] == nil else { return }
        positions[ObjectIdentifier(holder)] = holders.count
        holders.append(holder)
    }

    mutating func enroll(_ object: JSObject) {
        // A position takes the 32 bits that are free in an object. A graph that large does not
        // fit in memory, and a holder left out of one is only kept alive.
        guard object.graphPass != pass, let position = Int32(exactly: holders.count) else { return }
        object.graphPass = pass
        object.graphPosition = position
        holders.append(object)
    }

    mutating func enroll(_ scope: JSScope) {
        // As for an object.
        guard scope.graphPass != pass, let position = Int32(exactly: holders.count) else { return }
        scope.graphPass = pass
        scope.graphPosition = position
        holders.append(scope)
    }

    /// Reports a reference to an object. One that no realm registry enrolled is skipped, which
    /// leaves everything it references pinned.
    mutating func visit(_ object: JSObject?) {
        guard let object, let position = position(of: object) else { return }
        targets.append(position)
    }

    mutating func visit(_ scope: JSScope?) {
        guard let scope, let position = position(of: scope) else { return }
        targets.append(position)
    }

    private func position(of value: JSValue?) -> Int? {
        guard case .object(let object) = value else { return nil }
        return position(of: object)
    }

    package mutating func visit(_ value: JSValue?) {
        if let position = position(of: value) { targets.append(position) }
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
        guard let key, let keyPosition = position(ofAny: key) else {
            visit(value)
            return
        }
        weakEntries[firstTarget.count - 1, default: []].append((keyPosition, position(of: value)))
    }

    /// Reports a reference to an internal record, enrolling it the first time it is seen.
    package mutating func visit(record: (some JSReferenceHolder)?) {
        guard let record else { return }
        enroll(record)
        if let position = position(ofAny: record) { targets.append(position) }
    }

    var holderCount: Int { holders.count }

    /// The registered holders of one realm.
    struct Region {
        let holders: Range<Int>
        let cache: (any JSHostObjectCache)?
        /// The position of the hold that this realm depends on.
        var hold: Int?
    }

    /// Enrolls the hold of a realm and returns its position.
    mutating func enroll(hold: any JSReferenceHolder) -> Int? {
        enroll(hold)
        return position(ofAny: hold)
    }

    /// The holders of one type in a range that the pass reached. Without a result, all of them.
    func survivors<Holder>(in range: Range<Int>, reachable: [Bool]?, into result: inout [Holder]) {
        for position in range where reachable?[position] ?? true {
            if let holder = holders[position] as? Holder { result.append(holder) }
        }
    }

    /// Releases the references of every holder no root reaches. A realm whose hold is unreachable
    /// stays whole for its host to close.
    mutating func releaseUnreachable(in regions: [Region]) -> (outcome: JSCycleCollection, reachable: [Bool]?)
    {
        for region in regions { region.cache?.visitCachedObjects(&self) }
        // The hold that decides whether an outside reference to a holder counts. An internal record
        // belongs to the realm of the first holder that reports it.
        var holds = [Int?](repeating: nil, count: holders.count)
        for region in regions where region.hold != nil {
            for position in region.holders { holds[position] = region.hold }
        }
        var position = 0
        while position < holders.count {
            firstTarget.append(targets.count)
            let holder = holders[position]
            holder.visitReferences(&self)
            holds.append(contentsOf: repeatElement(holds[position], count: holders.count - holds.count))
            position += 1
        }
        firstTarget.append(targets.count)

        // Every holder is read the same way, so the unreferenced first holder gives the count that
        // this array and this loop contribute.
        let retainCounts = holders.map { CFGetRetainCount($0) }
        let examined = holders.count - 1
        var incoming = [Int](repeating: 0, count: holders.count)
        for target in targets { incoming[target] += 1 }
        for target in hostEntries.indices where hostEntries[target].cached { incoming[target] += 1 }
        for entries in weakEntries.values {
            for case (_, let value?) in entries { incoming[value] += 1 }
        }

        var reachable = [Bool](repeating: false, count: holders.count)
        reachable[0] = true
        var pending: [Int] = []
        func mark(_ target: Int) {
            guard !reachable[target] else { return }
            reachable[target] = true
            pending.append(target)
        }
        // Positions that become roots once a hold is reachable.
        var heldRoots: [Int: [Int]] = [:]
        for position in holders.indices.dropFirst() {
            let outside = retainCounts[position] - retainCounts[0] - incoming[position]
            guard outside >= 0 else {
                assertionFailure("a holder reported more references than its target retains")
                return (JSCycleCollection(examined: examined, reclaimed: 0), nil)
            }
            guard outside > 0 else { continue }
            if let hold = holds[position] {
                heldRoots[hold, default: []].append(position)
            } else {
                mark(position)
            }
        }
        // Visit each collection once. If a key is still missing, only that key needs to revisit
        // its values, even when those values lead to more collections or keys.
        var waitingForKey: [Int: [Int]] = [:]
        while let position = pending.popLast() {
            for target in targets[firstTarget[position]..<firstTarget[position + 1]] { mark(target) }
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
            for entry in weakEntries[position] ?? [] {
                guard let value = entry.value, !reachable[value] else { continue }
                if reachable[entry.key] {
                    mark(value)
                } else {
                    waitingForKey[entry.key, default: []].append(value)
                }
            }
        }

        func isOpen(_ position: Int) -> Bool { holds[position].map { reachable[$0] } ?? true }
        for region in regions where region.hold.map({ reachable[$0] }) ?? true {
            for position in region.holders.clamped(to: hostEntries.indices)
            where hostEntries[position].cached && !reachable[position] {
                if let object = holders[position] as? JSObject { region.cache?.removeCachedObject(object) }
            }
        }
        var reclaimed = 0
        for (position, holder) in holders.enumerated() where !reachable[position] && isOpen(position) {
            holder.releaseReferences()
            reclaimed += 1
        }
        // An entry whose key is being freed would otherwise retain its value until a later pass.
        for (owner, entries) in weakEntries {
            let collection = holders[owner] as? JSWeakCollection
            for entry in entries where !reachable[entry.key] {
                collection?.removeEntry(for: holders[entry.key])
            }
        }
        return (JSCycleCollection(examined: examined, reclaimed: reclaimed), reachable)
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
    package func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(prototype)
        graph.visit(homeObject)
        graph.visit(lazyPrototypeBase)
        graph.visit(parameterScope)
        graph.visit(primitive)
        if !elements.isEmpty {
            elements.claimStorage()
            for element in elements { graph.visit(element) }
        }
        if !storage.isEmpty {
            storage.claimStorage()
            storage.forEachValue { graph.visit($0) }
        }
        if !symbolStorage.isEmpty {
            symbolStorage.claimStorage()
            for property in symbolStorage.values { graph.visit(property) }
        }
        if !privateElements.isEmpty {
            privateElements.claimStorage()
            for property in privateElements.values { graph.visit(property) }
        }
        switch callable {
        case .user(_, let scope): graph.visit(scope)
        case .bound(let target, let thisValue, var arguments):
            // The array is claimed while the payload does not share it, then stored back.
            callable = nil
            arguments.claimStorage()
            graph.visit(target)
            graph.visit(thisValue)
            for argument in arguments { graph.visit(argument) }
            callable = .bound(target: target, thisValue: thisValue, arguments: arguments)
        case .host, .builtin, .proxy, nil: break
        }
        if let hostState, let record = hostState as? any JSReferenceHolder { graph.visit(record: record) }
        if let captures { graph.visit(record: captures) }
        switch builtinSlots {
        case .numberFormat(let state): graph.visit(state.boundFormat)
        case .intl(let record): graph.visit(record.bound)
        case .disposableStack(let stack): graph.visit(record: stack)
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
        case .arrayBuffer, .dateTimeFormat, .weakRef, nil: break
        }
        graph.visit(record: typedArray)
        graph.visit(record: proxy)
    }
}

extension JSTypedArray: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(bufferObject) }
}

extension JSDataView: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(bufferObject) }
}

extension JSScope: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        bindings.claimStorage()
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
        bindings.forEachValue { binding in
            graph.visit(binding.value)
            graph.visit(binding.imported?.scope)
        }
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
