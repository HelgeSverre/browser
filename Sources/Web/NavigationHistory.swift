import Foundation
import JavaScript
import Networking

/// A provisional page copies the entries but shares the top-level storage map.
/// No JavaScript values cross the boundary between a tab and a document realm.
package struct NavigationHistory: Sendable {
    package enum ScrollRestoration: String, Sendable {
        case auto
        case manual
    }

    package struct Entry: Equatable, Sendable {
        package let url: URL
        let document: UUID
        let state: JSStructuredClone?
        package let key: UUID
        package let id: UUID
        let navigationState: JSStructuredClone?
        fileprivate var scroll: Double?
        fileprivate var scrollRestoration: ScrollRestoration = .auto

        init(
            url: URL,
            document: UUID,
            state: JSStructuredClone?,
            key: UUID = UUID(),
            id: UUID = UUID(),
            navigationState: JSStructuredClone? = nil,
            scroll: Double? = nil,
            scrollRestoration: ScrollRestoration = .auto
        ) {
            self.url = url
            self.document = document
            self.state = state
            self.key = key
            self.id = id
            self.navigationState = navigationState
            self.scroll = scroll
            self.scrollRestoration = scrollRestoration
        }

        package static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    private var entries: [Entry] = []
    private var index = -1
    private(set) var revision: UInt64 = 0

    let sessionStorage: LocalStorage

    package init(opener: NavigationHistory? = nil) {
        sessionStorage = opener?.sessionStorage.copy() ?? LocalStorage()
    }

    /// Automation hosts maintain their own entry list, but every document
    /// in one target shares its map of storage areas partitioned by origin.
    init(sharingStorageWith previous: NavigationHistory?) {
        sessionStorage = previous?.sessionStorage ?? LocalStorage()
    }

    var length: Int { entries.count }
    var currentIndex: Int { index }
    package var current: Entry? { entry(offset: 0) }
    var allEntries: [Entry] { entries }
    /// Presentation updates the current entry without changing its identity or History.state.
    var scroll: Double? {
        get { current?.scroll }
        set {
            guard entries.indices.contains(index), entries[index].scroll != newValue else { return }
            entries[index].scroll = newValue
        }
    }

    var scrollRestoration: ScrollRestoration {
        get { current?.scrollRestoration ?? .auto }
        set {
            guard entries.indices.contains(index) else { return }
            entries[index].scrollRestoration = newValue
        }
    }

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
        let entry = Entry(
            url: url,
            document: current.document,
            state: state,
            key: replace ? current.key : UUID(),
            id: UUID(),
            navigationState: replace ? current.navigationState : nil,
            scroll: current.scroll,
            scrollRestoration: current.scrollRestoration
        )
        if replace {
            entries[index] = entry
        } else {
            append(entry)
        }
        revision &+= 1
    }

    mutating func updateNavigation(_ url: URL, state: JSStructuredClone?, replace: Bool) {
        guard let current else { return }
        let entry = Entry(
            url: url,
            document: current.document,
            state: replace ? current.state : nil,
            key: replace ? current.key : UUID(),
            id: UUID(),
            navigationState: state,
            scroll: current.scroll,
            scrollRestoration: current.scrollRestoration
        )
        if replace {
            entries[index] = entry
        } else {
            append(entry)
        }
        revision &+= 1
    }

    mutating func updateCurrentNavigationState(_ state: JSStructuredClone?) {
        guard entries.indices.contains(index) else { return }
        let current = entries[index]
        entries[index] = Entry(
            url: current.url,
            document: current.document,
            state: current.state,
            key: current.key,
            id: current.id,
            navigationState: state,
            scroll: current.scroll,
            scrollRestoration: current.scrollRestoration
        )
        revision &+= 1
    }

    func index(ofKey key: UUID) -> Int? {
        entries.firstIndex { $0.key == key }
    }

    func entry(at position: Int) -> Entry? {
        entries.indices.contains(position) ? entries[position] : nil
    }

    private mutating func append(_ entry: Entry) {
        entries.removeSubrange((index + 1)...)
        entries.append(entry)
        index = entries.count - 1
    }
}
