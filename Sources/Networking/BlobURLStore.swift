import Foundation
import Synchronization

/// File API §8. Environments share the session map, but only a matching
/// storage partition can read or revoke a URL. No realm objects cross threads.
package final class BlobURLStore: Sendable {
    private struct Entry {
        let owner: UUID
        let partition: StoragePartition?
        let blob: Blob
    }

    private let entries = Mutex<[String: Entry]>([:])

    package func environment(for url: URL, ancestors: [URL]) -> Environment {
        guard let partition = StoragePartition(url, ancestors: ancestors) else {
            return Environment()
        }
        return Environment(store: self, partition: partition)
    }

    package final class Environment: Sendable {
        private let store: BlobURLStore
        private let partition: StoragePartition?
        private let id = UUID()

        /// Opaque origins never share a map just because both serialize as "null".
        package convenience init() {
            self.init(store: BlobURLStore(), partition: nil)
        }

        fileprivate init(store: BlobURLStore, partition: StoragePartition?) {
            self.store = store
            self.partition = partition
        }

        /// Shares the URLs of the partition. Closing it removes only the URLs it created.
        package func peer() -> Environment {
            Environment(store: store, partition: partition)
        }

        package func create(bytes: Data, type: String) -> String {
            let url = "blob:" + (partition?.origin ?? "null") + "/" + UUID().uuidString.lowercased()
            let entry = Entry(owner: id, partition: partition, blob: Blob(bytes: bytes, type: type))
            store.entries.withLock { $0[url] = entry }
            return url
        }

        package func resolve(_ url: String) -> Blob? {
            let key = String(url.prefix { $0 != "#" })
            return store.entries.withLock { entries in
                guard let entry = entries[key], entry.partition == partition else { return nil }
                return entry.blob
            }
        }

        package func revoke(_ url: String) {
            // Removal uses the complete serialization, unlike lookup.
            store.entries.withLock { entries in
                if entries[url]?.partition == partition { entries[url] = nil }
            }
        }

        package func close() {
            store.entries.withLock { entries in
                entries = entries.filter { $0.value.owner != id }
            }
        }

        deinit { close() }
    }

    /// A parsed request keeps its snapshot alive across revocation.
    package struct Blob: Sendable {
        let bytes: Data
        let type: String

        package func response(url: URL, range: String?) -> Response? {
            var data = bytes
            var headers = ["content-type": [type]]
            if let range {
                guard let (start, end) = AuthorRequestHeaders.singleRange(range, allowWhitespace: true)
                else { return nil }
                let size = bytes.count
                let lower: Int
                let upper: Int
                if let start {
                    guard start < size else { return nil }
                    lower = start
                    upper = min(end ?? size, size - 1) + 1
                } else {
                    guard let end, end > 0, size > 0 else { return nil }
                    lower = max(0, size - end)
                    upper = size
                }
                data = bytes.subdata(in: lower..<upper)
                headers["content-range"] = ["bytes \(lower)-\(upper - 1)/\(size)"]
            }
            headers["content-length"] = [String(data.count)]
            return Response(
                data: data,
                url: url,
                status: range == nil ? 200 : 206,
                mimeType: type,
                headers: headers
            )
        }
    }
}
