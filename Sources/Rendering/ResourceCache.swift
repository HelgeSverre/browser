/// A renderer owns its cache and serializes access. Limits apply to both
/// allocation cost and entry count so small resources cannot grow unbounded.
final class ResourceCache<Key: Hashable, Value> {
    private final class Entry {
        let key: Key
        let value: Value
        let cost: Int
        weak var previous: Entry?
        var next: Entry?

        init(key: Key, value: Value, cost: Int) {
            self.key = key
            self.value = value
            self.cost = cost
        }
    }

    private var entries: [Key: Entry] = [:]
    private var first: Entry?
    private var last: Entry?
    private var cost = 0
    private let countLimit: Int
    private let byteLimit: Int

    init(countLimit: Int, byteLimit: Int = 32 * 1024 * 1024) {
        self.countLimit = countLimit
        self.byteLimit = byteLimit
    }

    func value(for key: Key, make: () throws -> (value: Value, cost: Int)) rethrows -> Value {
        if let hit = entries[key] {
            if hit !== last {
                detach(hit)
                append(hit)
            }
            return hit.value
        }
        let (value, bytes) = try make()
        guard countLimit > 0, bytes > 0, bytes <= byteLimit else { return value }
        while entries.count >= countLimit || cost > byteLimit - bytes {
            guard let oldest = first else { break }
            detach(oldest)
            entries.removeValue(forKey: oldest.key)
            cost -= oldest.cost
        }
        let entry = Entry(key: key, value: value, cost: bytes)
        entries[key] = entry
        append(entry)
        cost += bytes
        return value
    }

    private func detach(_ entry: Entry) {
        if first === entry { first = entry.next }
        if last === entry { last = entry.previous }
        entry.previous?.next = entry.next
        entry.next?.previous = entry.previous
        entry.next = nil
        entry.previous = nil
    }

    private func append(_ entry: Entry) {
        entry.previous = last
        last?.next = entry
        last = entry
        if first == nil { first = entry }
    }
}
