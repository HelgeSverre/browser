import Foundation

/// The user's bookmarks: a flat table of nodes under two fixed root folders, the bar and "Other bookmarks".
///
/// A node's position is its index in its parent folder's child list. Every node is reachable from exactly
/// one root, through exactly one parent.
public struct BookmarkTree: Codable, Sendable, Equatable {
    /// Why an edit was refused. The tree is unchanged when one is thrown.
    public enum EditError: Error, Equatable, Sendable {
        case unknown(BookmarkID)
        case notFolder(BookmarkID)
        case notLink(BookmarkID)
        case duplicate(BookmarkID)
        /// A folder can only be added empty; its children are added after it.
        case nonEmptyFolder(BookmarkID)
        case root(BookmarkID)
        /// The destination is the moved folder or lies inside it.
        case cycle
    }

    public let bar: BookmarkID
    public let other: BookmarkID
    private var table: [BookmarkID: Bookmark]
    private var parents: [BookmarkID: BookmarkID]

    /// Every node, roots included, sorted by id. This is the stored form.
    public var nodes: [Bookmark] {
        table.values.sorted { $0.id.raw.uuidString < $1.id.raw.uuidString }
    }

    /// An empty tree. The roots have fixed ids, so two new trees are equal.
    public init() {
        self.init(bar: Self.defaultBar, other: Self.defaultOther, nodes: [])
    }

    static let defaultBar = BookmarkID(raw: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)))
    static let defaultOther = BookmarkID(raw: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2)))

    /// Builds a consistent tree from stored nodes. It keeps what the roots reach, each node under the first
    /// folder found listing it, and drops orphans, dangling child ids, repeated children and cycles. A missing
    /// root becomes an empty folder.
    init(bar: BookmarkID, other: BookmarkID, nodes: [Bookmark]) {
        self.bar = bar
        self.other = other
        var given: [BookmarkID: Bookmark] = [:]
        for node in nodes where given[node.id] == nil {
            given[node.id] = node
        }
        for (root, title) in [(bar, "Bookmarks bar"), (other, "Other bookmarks")]
        where given[root]?.isFolder != true {
            let stored = given[root]
            given[root] = Bookmark(
                id: root,
                title: stored?.title ?? title,
                kind: .folder([]),
                added: stored?.added ?? Date(timeIntervalSince1970: 0)
            )
        }
        var table: [BookmarkID: Bookmark] = [:]
        var parents: [BookmarkID: BookmarkID] = [:]
        var seen: Set<BookmarkID> = [bar, other]
        var pending = [other, bar]
        while let id = pending.popLast() {
            guard var node = given[id] else { continue }
            if node.isFolder {
                let kept = node.children.filter { given[$0] != nil && seen.insert($0).inserted }
                for child in kept {
                    parents[child] = id
                }
                node.kind = .folder(kept)
                pending.append(contentsOf: kept.reversed())
            }
            table[id] = node
        }
        self.table = table
        self.parents = parents
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bar == rhs.bar && lhs.other == rhs.other && lhs.table == rhs.table
    }

    // MARK: Reading

    public func node(_ id: BookmarkID) -> Bookmark? {
        table[id]
    }

    /// The folder's children in order; empty for a link or an unknown id.
    public func children(of id: BookmarkID) -> [Bookmark] {
        table[id]?.children.compactMap { table[$0] } ?? []
    }

    /// The containing folder; `nil` for a root or an unknown id.
    public func parent(of id: BookmarkID) -> BookmarkID? {
        parents[id]
    }

    /// Every link to `url`, in tree order (the bar first, depth first). Empty means the page is not starred.
    public func ids(for url: URL) -> [BookmarkID] {
        var found: [BookmarkID] = []
        var pending = [other, bar]
        while let id = pending.popLast() {
            guard let node = table[id] else { continue }
            if node.url == url {
                found.append(id)
            }
            pending.append(contentsOf: node.children.reversed())
        }
        return found
    }

    // MARK: Editing

    /// Adds a link or an empty folder to `parent` at `index`, clamped to the folder; `nil` appends.
    public mutating func add(_ node: Bookmark, to parent: BookmarkID, at index: Int?) throws {
        try requireFolder(parent)
        guard table[node.id] == nil else { throw EditError.duplicate(node.id) }
        guard node.children.isEmpty else { throw EditError.nonEmptyFolder(node.id) }
        table[node.id] = node
        attach(node.id, to: parent, at: index)
    }

    /// Moves a node with its subtree so that it ends at `index` in `parent`, clamped to the folder.
    public mutating func move(_ id: BookmarkID, to parent: BookmarkID, at index: Int) throws {
        guard id != bar, id != other else { throw EditError.root(id) }
        guard table[id] != nil else { throw EditError.unknown(id) }
        try requireFolder(parent)
        var ancestor: BookmarkID? = parent
        while let current = ancestor {
            guard current != id else { throw EditError.cycle }
            ancestor = parents[current]
        }
        detach(id)
        attach(id, to: parent, at: index)
    }

    /// Moves a node `offset` places among its siblings (Move Up is -1). Returns false, changing nothing,
    /// when that would leave the folder or the node is a root.
    public mutating func moveWithinParent(_ id: BookmarkID, by offset: Int) -> Bool {
        guard let parent = parents[id], var siblings = table[parent]?.children,
            let index = siblings.firstIndex(of: id)
        else { return false }
        guard offset != 0, offset > -siblings.count, offset < siblings.count,
            siblings.indices.contains(index + offset)
        else { return false }
        siblings.remove(at: index)
        siblings.insert(id, at: index + offset)
        table[parent]?.kind = .folder(siblings)
        return true
    }

    /// Removes a node and everything under it. Roots and unknown ids are ignored.
    public mutating func remove(_ id: BookmarkID) {
        guard id != bar, id != other, table[id] != nil else { return }
        detach(id)
        var pending = [id]
        while let current = pending.popLast() {
            pending.append(contentsOf: table.removeValue(forKey: current)?.children ?? [])
            parents[current] = nil
        }
    }

    public mutating func rename(_ id: BookmarkID, _ title: String) {
        table[id]?.title = title
    }

    public mutating func setURL(_ id: BookmarkID, _ url: URL) throws {
        guard let node = table[id] else { throw EditError.unknown(id) }
        guard !node.isFolder else { throw EditError.notLink(id) }
        table[id]?.kind = .link(url)
    }

    /// Adds imported bookmarks to `folder`, dated `now`.
    ///
    /// The first imported bar folder fills the bar when the bar was empty; otherwise it nests like any other
    /// folder. A folder merges into a same-titled subfolder, a link already in its folder is skipped, and
    /// links that are not http or https are dropped, so importing one file twice into one folder adds nothing.
    public mutating func merge(_ imported: [ImportedBookmark], into folder: BookmarkID, now: Date) {
        guard table[folder]?.isFolder == true else { return }
        var fillsBar = table[bar]?.children.isEmpty == true
        insert(imported, into: folder, now: now, fillsBar: &fillsBar)
    }

    // MARK: Helpers

    private mutating func insert(
        _ items: [ImportedBookmark],
        into folder: BookmarkID,
        now: Date,
        fillsBar: inout Bool
    ) {
        for item in items {
            let siblings = children(of: folder)
            if let url = item.url {
                guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                    !siblings.contains(where: { $0.url == url })
                else { continue }
                let link = Bookmark(title: item.title, url: url, added: now)
                table[link.id] = link
                attach(link.id, to: folder, at: nil)
            } else if item.isBar, fillsBar {
                fillsBar = false
                insert(item.children, into: bar, now: now, fillsBar: &fillsBar)
            } else {
                let target: BookmarkID
                if let match = siblings.first(where: { $0.isFolder && $0.title == item.title }) {
                    target = match.id
                } else {
                    let created = Bookmark(folder: item.title, added: now)
                    table[created.id] = created
                    attach(created.id, to: folder, at: nil)
                    target = created.id
                }
                insert(item.children, into: target, now: now, fillsBar: &fillsBar)
            }
        }
    }

    private func requireFolder(_ id: BookmarkID) throws {
        guard let node = table[id] else { throw EditError.unknown(id) }
        guard node.isFolder else { throw EditError.notFolder(id) }
    }

    /// Lists `id` in `parent` at `index`, clamped; `nil` appends.
    private mutating func attach(_ id: BookmarkID, to parent: BookmarkID, at index: Int?) {
        var siblings = table[parent]?.children ?? []
        siblings.insert(id, at: min(max(index ?? siblings.count, 0), siblings.count))
        table[parent]?.kind = .folder(siblings)
        parents[id] = parent
    }

    private mutating func detach(_ id: BookmarkID) {
        guard let parent = parents.removeValue(forKey: id), let siblings = table[parent]?.children else {
            return
        }
        table[parent]?.kind = .folder(siblings.filter { $0 != id })
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case bar, other, nodes
    }

    /// Decodes the stored nodes, then repairs them as ``init(bar:other:nodes:)`` describes.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let bar = try container.decode(BookmarkID.self, forKey: .bar)
        let other = try container.decode(BookmarkID.self, forKey: .other)
        guard bar != other else {
            throw DecodingError.dataCorruptedError(
                forKey: .other,
                in: container,
                debugDescription: "Both roots have the same id."
            )
        }
        self.init(
            bar: bar,
            other: other,
            nodes: try container.decodeIfPresent([Bookmark].self, forKey: .nodes) ?? []
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bar, forKey: .bar)
        try container.encode(other, forKey: .other)
        try container.encode(nodes, forKey: .nodes)
    }
}
