import CryptoKit
import Foundation
import Platform
import Synchronization

struct StoragePartition: Codable, Hashable, Sendable {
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

    /// A write replaces a single partition. Ordered entries retain exact key spellings across launches.
    private struct Disk: Sendable {
        let directory: URL

        private struct Entry: Codable {
            let key: String
            let value: String
        }

        private struct Snapshot: Codable {
            var version = 1
            let partition: StoragePartition
            let entries: [Entry]
        }

        init(profileDirectory: URL) {
            directory = profileDirectory.appending(path: "local-storage", directoryHint: .isDirectory)
        }

        private func file(for partition: StoragePartition) -> URL {
            let identity = "\(partition.origin)\n\(partition.topLevel)\n\(partition.crossOriginAncestor)"
            let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            return directory.appending(path: name + ".json", directoryHint: .notDirectory)
        }

        func load(_ partition: StoragePartition) -> Bucket? {
            guard (try? PrivateFile.directoryExists(at: directory)) == true,
                let data = try? PrivateFile.read(at: file(for: partition)),
                let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
                snapshot.version == 1, snapshot.partition == partition, !snapshot.entries.isEmpty
            else { return nil }

            var bucket = Bucket()
            for entry in snapshot.entries {
                let name = Name(text: entry.key)
                let size = (entry.key.utf16.count + entry.value.utf16.count) * 2
                guard bucket.values[name] == nil, size <= bucketBytes - bucket.bytes else { return nil }
                bucket.keys.append(name)
                bucket.values[name] = entry.value
                bucket.bytes += size
            }
            return bucket
        }

        func save(_ bucket: Bucket, for partition: StoragePartition) throws {
            let target = file(for: partition)
            if bucket.keys.isEmpty {
                if try PrivateFile.directoryExists(at: directory) { try PrivateFile.remove(at: target) }
                return
            }
            try PrivateFile.ensurePrivateDirectory(at: directory)
            let entries = bucket.keys.compactMap { key in
                bucket.values[key].map { Entry(key: key.text, value: $0) }
            }
            let data = try JSONEncoder().encode(Snapshot(partition: partition, entries: entries))
            try PrivateFile.write(data, to: target)
        }
    }

    private struct State {
        var buckets: [StoragePartition: Bucket] = [:]
        var listeners: [StoragePartition: [ObjectIdentifier: @Sendable (Change) -> Void]] = [:]
    }

    private let state = Mutex(State())
    private let session = UUID()
    private let disk: Disk?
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
        if let disk {
            state.withLock { state in
                if state.buckets[partition] == nil { state.buckets[partition] = disk.load(partition) }
            }
        }
        return Area(store: self, partition: partition)
    }

    package init(storageDirectory: URL? = nil, isReadOnly: Bool = false, persists: Bool = true) {
        let directory = storageDirectory?.standardizedFileURL
        self.storageDirectory = directory
        self.isReadOnly = isReadOnly
        disk = persists ? directory.map(Disk.init(profileDirectory:)) : nil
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

        private func persistChange(in state: inout State) {
            guard let bucket = state.buckets[partition] else { return }
            if let disk = store.disk {
                // Keep the live value if the profile cannot write. An empty bucket then also
                // prevents a later document from reloading the old contents from disk.
                guard !store.isReadOnly, (try? disk.save(bucket, for: partition)) != nil else { return }
            }
            if bucket.keys.isEmpty { state.buckets[partition] = nil }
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
                persistChange(in: &state)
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
                persistChange(in: &state)
                if let source {
                    broadcast(Change(key: key, oldValue: value, newValue: nil, url: source), in: state)
                }
            }
        }

        package func clear(from source: URL? = nil) {
            store.state.withLock { state in
                guard let bucket = state.buckets[partition], !bucket.keys.isEmpty else { return }
                state.buckets[partition] = Bucket()
                persistChange(in: &state)
                if let source {
                    broadcast(Change(key: nil, oldValue: nil, newValue: nil, url: source), in: state)
                }
            }
        }
    }
}
