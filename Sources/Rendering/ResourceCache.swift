import Foundation

/// A renderer serializes its own lookups. Let the system discard prepared
/// resources under memory pressure. A miss always rebuilds from the source.
final class ResourceCache<Key: Hashable, Value> {
    private final class CacheKey: NSObject {
        let value: Key

        init(_ value: Key) { self.value = value }

        override var hash: Int { value.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? CacheKey else { return false }
            return value == other.value
        }
    }

    private final class Entry {
        let value: Value

        init(_ value: Value) { self.value = value }
    }

    private let entries = NSCache<CacheKey, Entry>()

    func value(
        for key: Key,
        isValid: (Value) -> Bool = { _ in true },
        make: () throws -> (value: Value, cost: Int)
    ) rethrows -> Value {
        let key = CacheKey(key)
        if let hit = entries.object(forKey: key), isValid(hit.value) {
            return hit.value
        }
        let (value, cost) = try make()
        entries.setObject(Entry(value), forKey: key, cost: cost)
        return value
    }
}
