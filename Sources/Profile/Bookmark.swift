import Foundation

/// Identifies one bookmark or folder across launches.
public struct BookmarkID: Hashable, Codable, Sendable {
    public let raw: UUID

    public init(raw: UUID = UUID()) {
        self.raw = raw
    }

    /// Reads a bare UUID string, so folder child lists stay readable in the file.
    public init(from decoder: any Decoder) throws {
        raw = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}

/// A link or a folder in a ``BookmarkTree``. A folder lists its children in display order.
public struct Bookmark: Identifiable, Codable, Sendable, Equatable {
    public enum Kind: Codable, Sendable, Equatable {
        case link(URL)
        case folder([BookmarkID])
    }

    public let id: BookmarkID
    public var title: String
    public var kind: Kind
    public var added: Date

    public init(id: BookmarkID = BookmarkID(), title: String, kind: Kind, added: Date = Date()) {
        self.id = id
        self.title = title
        self.kind = kind
        self.added = added
    }

    /// A link to `url`.
    public init(id: BookmarkID = BookmarkID(), title: String, url: URL, added: Date = Date()) {
        self.init(id: id, title: title, kind: .link(url), added: added)
    }

    /// An empty folder.
    public init(id: BookmarkID = BookmarkID(), folder title: String, added: Date = Date()) {
        self.init(id: id, title: title, kind: .folder([]), added: added)
    }

    /// The link's address; `nil` for a folder.
    public var url: URL? {
        if case .link(let url) = kind { url } else { nil }
    }

    public var isFolder: Bool {
        if case .folder = kind { true } else { false }
    }

    /// The folder's child ids; empty for a link.
    var children: [BookmarkID] {
        if case .folder(let children) = kind { children } else { [] }
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, url, children, added
    }

    /// A node with `url` is a link; any other node is a folder. Only `id` is required.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(BookmarkID.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        added = try container.decodeIfPresent(Date.self, forKey: .added) ?? Date(timeIntervalSince1970: 0)
        if let url = try container.decodeIfPresent(URL.self, forKey: .url) {
            kind = .link(url)
        } else {
            kind = .folder(try container.decodeIfPresent([BookmarkID].self, forKey: .children) ?? [])
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(added, forKey: .added)
        switch kind {
        case .link(let url): try container.encode(url, forKey: .url)
        case .folder(let children): try container.encode(children, forKey: .children)
        }
    }
}

/// A link (with `url`) or folder (without) read from an exported bookmarks file, before it joins a tree.
public struct ImportedBookmark: Sendable, Equatable {
    public var title: String
    public var url: URL?
    public var children: [ImportedBookmark]
    /// Marks the exporting browser's bookmarks bar folder.
    public var isBar: Bool

    public init(title: String, url: URL? = nil, children: [ImportedBookmark] = [], isBar: Bool = false) {
        self.title = title
        self.url = url
        self.children = children
        self.isBar = isBar
    }
}
