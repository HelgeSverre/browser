import Foundation

/// A page the user pinned to the start page.
public struct Favorite: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var url: URL

    public init(id: UUID = UUID(), title: String, url: URL) {
        self.id = id
        self.title = title
        self.url = url
    }
}

/// The start page's tiles. Only pinned favorites exist; ranking by visits would need a visit log on disk.
public struct Favorites: Codable, Sendable, Equatable {
    /// Ordered by the user.
    public var pinned: [Favorite]

    public init(pinned: [Favorite] = []) {
        self.pinned = pinned
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pinned = try container.decodeIfPresent([Favorite].self, forKey: .pinned) ?? []
    }

    /// The tiles to show, in order, at most `limit`.
    public func tiles(limit: Int) -> [Favorite] {
        Array(pinned.prefix(max(limit, 0)))
    }
}
