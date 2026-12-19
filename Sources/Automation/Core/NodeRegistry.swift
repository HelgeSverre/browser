import DOM
import Foundation

/// Bidirectional mapping between live `DOM.Node` instances and stable positive integer
/// IDs (`backendNodeId` / `nodeId`) scoped to a document or target.
///
/// Entries hold weak references to `DOM.Node` so discarded documents and removed subtrees
/// are never retained.
public final class NodeRegistry {
    private struct WeakBox {
        weak var node: Node?
    }

    private var nextID: Int = 1
    private var idByObject: [ObjectIdentifier: Int] = [:]
    private var nodeByID: [Int: WeakBox] = [:]

    public init() {}

    /// Returns the existing ID for `node`, or assigns and records a fresh one.
    @discardableResult
    public func id(for node: Node) -> Int {
        let key = ObjectIdentifier(node)
        if let existing = idByObject[key], nodeByID[existing]?.node === node {
            return existing
        }
        let assigned = nextID
        nextID += 1
        idByObject[key] = assigned
        nodeByID[assigned] = WeakBox(node: node)
        return assigned
    }

    /// Returns the existing ID for `node` without allocating one.
    public func existingID(for node: Node) -> Int? {
        let key = ObjectIdentifier(node)
        guard let existing = idByObject[key], nodeByID[existing]?.node === node else { return nil }
        return existing
    }

    /// Resolves a previously assigned ID back to its live `DOM.Node`, if still alive.
    public func node(for id: Int) -> Node? {
        guard let box = nodeByID[id] else { return nil }
        guard let node = box.node else {
            nodeByID.removeValue(forKey: id)
            return nil
        }
        return node
    }

    /// Drops entries whose nodes have been deallocated.
    public func prune() {
        var deadIDs: [Int] = []
        var liveObjects = Set<ObjectIdentifier>()
        for (id, box) in nodeByID {
            if let node = box.node {
                liveObjects.insert(ObjectIdentifier(node))
            } else {
                deadIDs.append(id)
            }
        }
        for id in deadIDs { nodeByID.removeValue(forKey: id) }
        idByObject = idByObject.filter { liveObjects.contains($0.key) }
    }

    /// Resets all mappings (for example on top-level navigation).
    public func reset() {
        idByObject.removeAll()
        nodeByID.removeAll()
    }
}
