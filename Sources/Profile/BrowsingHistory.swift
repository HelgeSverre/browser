import Foundation

/// The last web navigations committed in this profile, newest first. A revisit is another visit.
public struct BrowsingHistory: Codable, Equatable, Sendable {
    public struct Visit: Codable, Equatable, Sendable {
        public let time: Date
        public let title: String
        public let url: URL

        // Internal pages and addresses containing credentials never belong in history.
        fileprivate var canSave: Bool {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                return false
            }
            return url.host?.isEmpty == false && url.user == nil && url.password == nil
        }
    }

    public static let limit = 1_000
    public private(set) var visits: [Visit] = []

    public init() {}

    private enum CodingKeys: CodingKey { case visits }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try container.decode([Visit].self, forKey: .visits)
        visits = Array(saved.lazy.filter(\.canSave).prefix(Self.limit))
    }

    mutating func record(_ visit: Visit) {
        guard visit.canSave else { return }
        visits.insert(visit, at: 0)
        if visits.count > Self.limit { visits.removeLast() }
    }
}

extension Store where Value == BrowsingHistory {
    public func record(url: URL, title: String, at time: Date = Date()) {
        guard !isReadOnly else { return }
        update { $0.record(.init(time: time, title: title, url: url)) }
    }

    public func clearHistory() {
        guard !isReadOnly else { return }
        update { $0 = BrowsingHistory() }
        flush()
    }
}
