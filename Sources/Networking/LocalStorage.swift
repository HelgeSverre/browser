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

/// A storage map belongs to either a browsing session or one top-level history.
/// No script callbacks, including argument conversions, run under this lock.
package final class LocalStorage: Sendable {
    // The Storage Standard recommends 5 MiB for both web storage endpoints.
    private static let bucketBytes = 5 * 1024 * 1024

    package struct Change: Sendable {
        package let key: String?
        package let oldValue: String?
        package let newValue: String?
        package let url: URL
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

    private struct Bucket: Sendable {
        var keys: [Name] = []
        var values: [Name: String] = [:]
        var bytes = 0
    }

    private struct State {
        var buckets: [StoragePartition: Bucket] = [:]
        var listeners: [StoragePartition: [ObjectIdentifier: @Sendable (Change) -> Void]] = [:]
    }

    private let state = Mutex(State())
    private let session = UUID()
    package let storageDirectory: URL?
    package let isReadOnly: Bool
    private static let sessionCleanups = Mutex<[@Sendable (UUID) -> Void]>([])

    package static func registerSessionCleanup(_ handler: @escaping @Sendable (UUID) -> Void) {
        sessionCleanups.withLock { $0.append(handler) }
    }

    deinit {
        let id = session
        let handlers = Self.sessionCleanups.withLock { $0 }
        for handler in handlers { handler(id) }
    }

    /// Non-storage APIs can match the session and partition without granting
    /// access to the storage map. An opaque origin gets a private key.
    package struct Key: Hashable, Sendable {
        private let session: UUID
        private let partition: StoragePartition?
        package let storageDirectory: URL?
        package let isReadOnly: Bool

        package init() {
            session = UUID()
            partition = nil
            storageDirectory = nil
            isReadOnly = false
        }

        fileprivate init(
            session: UUID,
            partition: StoragePartition,
            storageDirectory: URL?,
            isReadOnly: Bool
        ) {
            self.session = session
            self.partition = partition
            self.storageDirectory = storageDirectory
            self.isReadOnly = isReadOnly
        }

        package var origin: String { partition?.origin ?? "null" }
        package var sessionID: UUID { session }
    }

    package func area(for url: URL, ancestors: [URL]) -> Area? {
        guard let partition = StoragePartition(url, ancestors: ancestors) else { return nil }
        return Area(store: self, partition: partition)
    }

    package init(storageDirectory: URL? = nil, isReadOnly: Bool = false) {
        self.storageDirectory = storageDirectory?.standardizedFileURL
        self.isReadOnly = isReadOnly
    }

    /// An auxiliary top-level context starts with a snapshot, without sharing
    /// subsequent mutations or registrations with its opener.
    package func copy() -> LocalStorage {
        let result = LocalStorage()
        let buckets = state.withLock { $0.buckets }
        result.state.withLock { $0.buckets = buckets }
        return result
    }

    /// Handles remain live across clear and removal.
    package final class Area: Sendable {
        private let store: LocalStorage
        private let partition: StoragePartition

        fileprivate init(store: LocalStorage, partition: StoragePartition) {
            self.store = store
            self.partition = partition
        }

        package var storageKey: Key {
            Key(
                session: store.session,
                partition: partition,
                storageDirectory: store.storageDirectory,
                isReadOnly: store.isReadOnly
            )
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

        deinit { stopObserving() }

        /// The sink may only enqueue a task. Posting under the store lock
        /// preserves mutation order even for writers on different executors.
        package func observe(_ enqueue: @escaping @Sendable (Change) -> Void) {
            store.state.withLock { $0.listeners[partition, default: [:]][ObjectIdentifier(self)] = enqueue }
        }

        package func stopObserving() {
            store.state.withLock { state in
                state.listeners[partition]?[ObjectIdentifier(self)] = nil
                if state.listeners[partition]?.isEmpty == true { state.listeners[partition] = nil }
            }
        }

        private func broadcast(_ change: Change, in state: State) {
            guard let sinks = state.listeners[partition] else { return }
            for (id, enqueue) in sinks where id != ObjectIdentifier(self) { enqueue(change) }
        }

        package func set(_ key: String, to value: String, from source: URL? = nil) -> Bool {
            let valueBytes = value.utf16.count * 2
            let size = key.utf16.count * 2 + valueBytes
            guard size <= bucketBytes else { return false }
            let name = Name(text: key)
            return store.state.withLock { state in
                let old = state.buckets[partition]?.values[name]
                if let old, old.utf8.elementsEqual(value.utf8) { return true }
                let delta = old.map { valueBytes - $0.utf16.count * 2 } ?? size
                guard (state.buckets[partition]?.bytes ?? 0) + delta <= bucketBytes else { return false }
                if old == nil { state.buckets[partition, default: Bucket()].keys.append(name) }
                state.buckets[partition]?.values[name] = value
                state.buckets[partition]?.bytes += delta
                if let source {
                    broadcast(Change(key: key, oldValue: old, newValue: value, url: source), in: state)
                }
                return true
            }
        }

        package func remove(_ key: String, from source: URL? = nil) {
            let name = Name(text: key)
            store.state.withLock { state in
                guard let value = state.buckets[partition]?.values.removeValue(forKey: name)
                else { return }
                let size = (key.utf16.count + value.utf16.count) * 2
                state.buckets[partition]?.bytes -= size
                state.buckets[partition]?.keys.removeAll { $0 == name }
                if state.buckets[partition]?.keys.isEmpty == true { state.buckets[partition] = nil }
                if let source {
                    broadcast(Change(key: key, oldValue: value, newValue: nil, url: source), in: state)
                }
            }
        }

        package func clear(from source: URL? = nil) {
            store.state.withLock { state in
                guard state.buckets.removeValue(forKey: partition) != nil, let source else { return }
                broadcast(Change(key: nil, oldValue: nil, newValue: nil, url: source), in: state)
            }
        }
    }
}
