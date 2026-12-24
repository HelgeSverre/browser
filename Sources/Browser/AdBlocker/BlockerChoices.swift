import Foundation

/// What the user chose for the adblocker, saved as `content-blocking.json`.
struct BlockerChoices: Codable, Equatable, Sendable {
    var isEnabled = true
    /// Only the lists that the user switched, by id, so that a changed default reaches everyone else.
    var lists: [String: Bool] = [:]
    /// Lists that the user added by address. They are on unless `lists` says otherwise.
    var addedLists: [URL] = []
    /// Registrable domains where nothing is blocked.
    var allowedSites: Set<String> = []

    init() {}

    /// A missing or unreadable value takes its default and leaves the others alone.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, or fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        isEnabled = value(.isEnabled, or: true)
        lists = value(.lists, or: [:])
        addedLists = value(.addedLists, or: [])
        allowedSites = value(.allowedSites, or: [])
    }
}
