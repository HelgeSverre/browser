import Foundation
import JavaScript

/// The value copied into a provisional Page. Only immutable, serialized state
/// crosses the boundary between a tab and a document realm.
package struct NavigationHistory: Sendable {
    package struct Entry: Equatable, Sendable {
        package let url: URL
        let document: UUID
        let state: JSStructuredClone?
        private let id = UUID()

        package static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    private var entries: [Entry] = []
    private var index = -1
    private(set) var revision: UInt64 = 0

    package init() {}

    var length: Int { entries.count }
    package var current: Entry? { entry(offset: 0) }
    package var previous: Entry? { entry(offset: -1) }
    package var next: Entry? { entry(offset: 1) }

    func entry(offset: Int) -> Entry? {
        let position = index + offset
        return entries.indices.contains(position) ? entries[position] : nil
    }

    package func contains(_ target: Entry) -> Bool { entries.contains(target) }

    /// Reloads and traversal may restore an entry. A redirect or a new
    /// document replacing the current one must not inherit the old state.
    package mutating func commit(
        _ finalURL: URL,
        replacing target: Entry? = nil,
        restoring: Bool = false
    ) {
        if let target {
            guard let position = entries.firstIndex(of: target) else { return }
            index = position
            if !restoring || finalURL != target.url {
                entries[index] = Entry(url: finalURL, document: UUID(), state: nil)
            }
        } else {
            append(Entry(url: finalURL, document: UUID(), state: nil))
        }
        revision &+= 1
    }

    mutating func update(_ url: URL, state: JSStructuredClone?, replace: Bool) {
        guard let current else { return }
        let entry = Entry(url: url, document: current.document, state: state)
        if replace {
            entries[index] = entry
        } else {
            append(entry)
        }
        revision &+= 1
    }

    private mutating func append(_ entry: Entry) {
        entries.removeSubrange((index + 1)...)
        entries.append(entry)
        // HTML permits FIFO eviction after the first entry for this document.
        // With 256 KiB per clone, a tab retains at most 16 MiB of state.
        if entries.count > 64 {
            entries.remove(at: entries.first?.document == entry.document ? 1 : 0)
        }
        index = entries.count - 1
    }
}
