import Foundation

/// A pure-Swift, cost-bounded LRU cache for a single-threaded renderer.
/// Uses an array-backed doubly-linked list so lookups and updates avoid
/// Objective-C bridging, per-entry heap allocations, and mutex locks.
final class ResourceCache<Key: Hashable, Value> {
    private struct Node {
        var key: Key?
        var value: Value?
        var cost: Int = 0
        var prev: Int = -1
        var next: Int = -1
    }

    let totalCostLimit: Int
    let countLimit: Int

    private var nodes: ContiguousArray<Node> = []
    private var freeIndices: [Int] = []
    private var indexByKey: [Key: Int] = [:]
    private var head: Int = -1
    private var tail: Int = -1
    private(set) var totalCost: Int = 0

    var count: Int { indexByKey.count }

    init(totalCostLimit: Int = 64 * 1024 * 1024, countLimit: Int = 4096) {
        self.totalCostLimit = totalCostLimit
        self.countLimit = countLimit
    }

    func existingValue(for key: Key, isValid: (Value) -> Bool = { _ in true }) -> Value? {
        guard let index = indexByKey[key] else { return nil }
        if let existing = nodes[index].value, isValid(existing) {
            moveToHead(index)
            return existing
        }
        removeNode(at: index, for: key)
        return nil
    }

    func setValue(_ value: Value, cost rawCost: Int, for key: Key) {
        if let index = indexByKey[key] {
            removeNode(at: index, for: key)
        }
        insert(value, cost: max(0, rawCost), for: key)
    }

    func value(
        for key: Key,
        isValid: (Value) -> Bool = { _ in true },
        make: () throws -> (value: Value, cost: Int)
    ) rethrows -> Value {
        if let hit = existingValue(for: key, isValid: isValid) {
            return hit
        }
        let (value, rawCost) = try make()
        insert(value, cost: max(0, rawCost), for: key)
        return value
    }

    func removeAll() {
        indexByKey.removeAll(keepingCapacity: true)
        nodes.removeAll(keepingCapacity: true)
        freeIndices.removeAll(keepingCapacity: true)
        head = -1
        tail = -1
        totalCost = 0
    }

    private func insert(_ value: Value, cost: Int, for key: Key) {
        if countLimit <= 0 || (totalCostLimit > 0 && cost > totalCostLimit) {
            return
        }
        let index: Int
        if let recycled = freeIndices.popLast() {
            index = recycled
            nodes[index] = Node(key: key, value: value, cost: cost, prev: -1, next: head)
        } else {
            index = nodes.count
            nodes.append(Node(key: key, value: value, cost: cost, prev: -1, next: head))
        }
        if head != -1 {
            nodes[head].prev = index
        } else {
            tail = index
        }
        head = index
        indexByKey[key] = index
        totalCost += cost
        evictIfNeeded()
    }

    private func moveToHead(_ index: Int) {
        guard index != head else { return }
        unlink(index)
        nodes[index].prev = -1
        nodes[index].next = head
        if head != -1 {
            nodes[head].prev = index
        } else {
            tail = index
        }
        head = index
    }

    private func unlink(_ index: Int) {
        let prev = nodes[index].prev
        let next = nodes[index].next
        if prev != -1 {
            nodes[prev].next = next
        } else {
            head = next
        }
        if next != -1 {
            nodes[next].prev = prev
        } else {
            tail = prev
        }
        nodes[index].prev = -1
        nodes[index].next = -1
    }

    private func removeNode(at index: Int, for key: Key) {
        indexByKey.removeValue(forKey: key)
        unlink(index)
        totalCost -= nodes[index].cost
        nodes[index].key = nil
        nodes[index].value = nil
        nodes[index].cost = 0
        freeIndices.append(index)
    }

    private func evictIfNeeded() {
        while tail != -1,
            indexByKey.count > countLimit || (totalCostLimit > 0 && totalCost > totalCostLimit)
        {
            let victim = tail
            guard let key = nodes[victim].key else { break }
            removeNode(at: victim, for: key)
        }
    }
}
