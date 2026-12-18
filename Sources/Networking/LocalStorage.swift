import Foundation
import Synchronization

struct StoragePartition: Hashable, Sendable {
    let origin: String
    let topLevel: String
    let crossOriginAncestor: Bool

    init?(_ url: URL, ancestors: [URL]) {
        guard let origin = HTTPOrigin(url), let top = HTTPOrigin(ancestors.last ?? url) else { return nil }
        self.origin = origin.serialized
        topLevel = top.serialized
        // An intervening third party must not regain first-party access by
        // embedding a document from the outermost origin.
        crossOriginAncestor = ancestors.contains { HTTPOrigin($0) != top }
    }
}

/// Synchronous operations from different document realms share the session's map.
/// No script callbacks, including argument conversions, run under this lock.
package final class LocalStorage: Sendable {
    // The Storage Standard recommends 5 MiB per localStorage bottle.
    private static let bucketBytes = 5 * 1024 * 1024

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
        var buckets: [StoragePartition: Bucket] = [:]
    }

    private let state = Mutex(State())
    private let session = UUID()

    /// Non-storage APIs can match the session and partition without granting
    /// access to the storage map. An opaque origin gets a private key.
    package struct Key: Hashable, Sendable {
        private let session: UUID
        private let partition: StoragePartition?

        package init() {
            session = UUID()
            partition = nil
        }

        fileprivate init(session: UUID, partition: StoragePartition) {
            self.session = session
            self.partition = partition
        }

        package var origin: String { partition?.origin ?? "null" }
    }

    package func area(for url: URL, ancestors: [URL]) -> Area? {
        guard let partition = StoragePartition(url, ancestors: ancestors) else { return nil }
        return Area(store: self, partition: partition)
    }

    /// Handles remain live across clear and removal.
    package final class Area: Sendable {
        private let store: LocalStorage
        private let partition: StoragePartition

        fileprivate init(store: LocalStorage, partition: StoragePartition) {
            self.store = store
            self.partition = partition
        }

        package var storageKey: Key { Key(session: store.session, partition: partition) }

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
                let bucket = state.buckets[partition] ?? Bucket()
                let old = bucket.values[name]
                let delta = old.map { valueBytes - $0.utf16.count * 2 } ?? size
                guard bucket.bytes + delta <= bucketBytes else { return false }
                if old == nil { bucket.keys.append(name) }
                bucket.values[name] = value
                bucket.bytes += delta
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
                bucket.bytes -= size
                bucket.keys.removeAll { $0 == name }
                if bucket.keys.isEmpty { state.buckets[partition] = nil }
            }
        }

        package func clear() {
            store.state.withLock { state in
                state.buckets[partition] = nil
            }
        }
    }
}
