import Foundation
import Synchronization

/// Synchronous operations from different document realms share the session's map.
/// No script callbacks, including argument conversions, run under this lock.
package final class LocalStorage: Sendable {
    static let maximumBuckets = 64
    static let maximumEntries = 4096
    private static let maximumHostBytes = 2048
    private static let bucketBytes = 5 * 1024 * 1024
    private static let sessionBytes = 32 * 1024 * 1024

    fileprivate struct Partition: Hashable {
        let origin: String
        let topLevel: String
        let crossOriginAncestor: Bool
    }

    // Swift String equality folds canonically equivalent spellings. Storage
    // keys must distinguish the exact sequence of code units instead.
    private struct Name: Hashable {
        let text: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }

        func hash(into hasher: inout Hasher) {
            var text = text
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    private final class Bucket {
        var keys: [Name] = []
        var values: [Name: String] = [:]
        var bytes = 0
    }

    private struct State {
        var buckets: [Partition: Bucket] = [:]
        var bytes = 0
    }

    private let state = Mutex(State())

    package func area(for url: URL, ancestors: [URL]) -> Area? {
        guard let origin = HTTPOrigin(url), let top = HTTPOrigin(ancestors.last ?? url),
            origin.hostname.utf8.count <= Self.maximumHostBytes,
            top.hostname.utf8.count <= Self.maximumHostBytes
        else { return nil }
        // An intervening third party must not regain first-party access by
        // embedding a document from the outermost origin.
        let partition = Partition(
            origin: origin.serialized,
            topLevel: top.serialized,
            crossOriginAncestor: ancestors.contains { HTTPOrigin($0) != top }
        )
        return Area(store: self, partition: partition)
    }

    /// Handles remain live across clear and removal. Only nonempty maps
    /// occupy a bucket, so visiting an origin never consumes a slot.
    package final class Area: Sendable {
        private let store: LocalStorage
        private let partition: Partition

        fileprivate init(store: LocalStorage, partition: Partition) {
            self.store = store
            self.partition = partition
        }

        package var count: Int {
            store.state.withLock { $0.buckets[partition]?.keys.count ?? 0 }
        }

        package var keys: [String] {
            store.state.withLock { $0.buckets[partition]?.keys.map(\.text) ?? [] }
        }

        package func key(at index: Int) -> String? {
            store.state.withLock {
                guard let keys = $0.buckets[partition]?.keys, keys.indices.contains(index) else { return nil }
                return keys[index].text
            }
        }

        package func get(_ key: String) -> String? {
            store.state.withLock { $0.buckets[partition]?.values[Name(text: key)] }
        }

        package func set(_ key: String, to value: String) -> Bool {
            let valueBytes = value.utf16.count * 2
            let size = key.utf16.count * 2 + valueBytes
            guard size <= bucketBytes else { return false }
            let name = Name(text: key)
            return store.state.withLock { state in
                guard state.buckets[partition] != nil || state.buckets.count < maximumBuckets else {
                    return false
                }
                let bucket = state.buckets[partition] ?? Bucket()
                let old = bucket.values[name]
                let delta = old.map { valueBytes - $0.utf16.count * 2 } ?? size
                guard old != nil || bucket.keys.count < maximumEntries,
                    bucket.bytes + delta <= bucketBytes, state.bytes + delta <= sessionBytes
                else { return false }
                if old == nil { bucket.keys.append(name) }
                bucket.values[name] = value
                bucket.bytes += delta
                state.bytes += delta
                state.buckets[partition] = bucket
                return true
            }
        }

        package func remove(_ key: String) {
            let name = Name(text: key)
            store.state.withLock { state in
                guard let bucket = state.buckets[partition],
                    let value = bucket.values.removeValue(forKey: name)
                else { return }
                let size = (key.utf16.count + value.utf16.count) * 2
                state.bytes -= size
                bucket.bytes -= size
                bucket.keys.removeAll { $0 == name }
                if bucket.keys.isEmpty { state.buckets[partition] = nil }
            }
        }

        package func clear() {
            store.state.withLock { state in
                state.bytes -= state.buckets.removeValue(forKey: partition)?.bytes ?? 0
            }
        }
    }
}
