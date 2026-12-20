/// A shadow root owns both directions of assignment. The ordinary parent
/// links and child lists still define tree scope and document queries.
final class SlotAssignments {
    var slots: [Node] = []
    var bySlot: [ObjectIdentifier: [Node]] = [:]
    var byChild: [ObjectIdentifier: Node] = [:]
}

extension Node {
    private var isSlot: Bool { namespace == .html && tag == "slot" }
    private var isSlottable: Bool { isElement || isText }

    /// DOM §4.2.2. A name selects the first matching slot in tree order.
    /// Nested shadow roots have their own distribution, even when a light
    /// child is itself a slot that forwards content into another component.
    func assignSlots() {
        guard shadowOptions?.slotAssignment == .named, let host = documentFragmentHost else { return }
        let previous = slotAssignments
        let next = SlotAssignments()
        next.slots = descendants.filter(\.isSlot)
        var first: [String: Node] = [:]
        for slot in next.slots {
            let name = slot["name"] ?? ""
            if first[name] == nil { first[name] = slot }
        }
        for child in host.children where child.isSlottable {
            guard let slot = first[child["slot"] ?? ""] else { continue }
            let id = ObjectIdentifier(slot)
            next.bySlot[id, default: []].append(child)
            next.byChild[ObjectIdentifier(child)] = slot
        }
        slotAssignments = next
        guard let signal = nodeDocument?.signalSlotChange else { return }
        for slot in next.slots {
            let id = ObjectIdentifier(slot)
            let old = previous?.bySlot.removeValue(forKey: id) ?? []
            if !old.elementsEqual(next.bySlot[id] ?? [], by: { $0 === $1 }) {
                signal(slot)
            }
        }
        // Slots that lost their last child may now be detached.
        for slot in previous?.slots ?? [] where previous?.bySlot[ObjectIdentifier(slot)] != nil {
            signal(slot)
        }
    }

    func slotChildrenChanged() {
        guard nodeDocument?.mayHaveShadowTrees != false else { return }
        shadowRoot?.assignSlots()
        let root = root(composed: false)
        guard root.shadowOptions != nil else { return }
        if isSlot && assignedNodes().isEmpty { nodeDocument?.signalSlotChange?(self) }
        root.assignSlots()
    }

    package var assignedSlot: Node? {
        parent?.shadowRoot?.slotAssignments?.byChild[ObjectIdentifier(self)]
    }

    package func assignedNodes(flatten: Bool = false) -> [Node] {
        guard isSlot else { return [] }
        let tree = root(composed: false)
        guard tree.shadowOptions != nil else { return [] }
        let direct = tree.slotAssignments?.bySlot[ObjectIdentifier(self)] ?? []
        guard flatten else { return direct }
        let candidates = direct.isEmpty ? children.filter(\.isSlottable) : direct
        return candidates.flatMap { child -> [Node] in
            if child.isSlot && child.root(composed: false).shadowOptions != nil {
                return child.assignedNodes(flatten: true)
            }
            return [child]
        }
    }

    package var flatTreeChildren: [Node] {
        if let shadowRoot { return shadowRoot.children }
        if isSlot {
            let projected = assignedNodes()
            if !projected.isEmpty { return projected }
        }
        return children
    }

    package var flatTreeParent: Node? {
        guard let parent else { return nil }
        if parent.shadowOptions != nil { return parent.documentFragmentHost }
        if parent.shadowRoot != nil && isSlottable { return assignedSlot }
        if parent.isSlot && !parent.assignedNodes().isEmpty { return nil }
        return parent
    }
}
