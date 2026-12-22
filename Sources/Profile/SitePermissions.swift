import Foundation

/// The answers the user asked the browser to remember for sites, and what a site with no answer gets.
///
/// A site is a serialized `http` or `https` origin such as `https://example.org`. Answers that last for
/// one visit only are never stored here.
public struct SitePermissions: Codable, Equatable, Sendable {
    /// A capability a site must be allowed to use and whose answer can be remembered.
    public enum Capability: String, Codable, CaseIterable, Sendable {
        case camera, microphone, location, notifications
        case clipboardRead = "clipboard-read"
    }

    /// A remembered answer.
    public enum Answer: String, Codable, Sendable {
        case allow, block
    }

    /// What happens when a site with no remembered answer asks.
    public enum Fallback: String, Codable, Sendable {
        case ask, block
    }

    /// One remembered answer, as listed in Settings.
    public struct Entry: Equatable, Sendable {
        public let site: String
        public let capability: Capability
        public let answer: Answer
    }

    private var sites: [String: [String: Answer]] = [:]
    private var fallbacks: [String: Fallback] = [:]

    public init() {}

    private enum CodingKeys: CodingKey { case sites, fallbacks }

    /// Unknown capabilities, unreadable answers and sites that are not web origins are dropped, so a file
    /// from another build still loads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let savedSites = try container.decodeIfPresent([String: [String: String]].self, forKey: .sites) ?? [:]
        for (site, answers) in savedSites where Self.canSave(site) {
            let known = answers.reduce(into: [String: Answer]()) { known, pair in
                guard Capability(rawValue: pair.key) != nil, let answer = Answer(rawValue: pair.value) else {
                    return
                }
                known[pair.key] = answer
            }
            if !known.isEmpty { sites[site] = known }
        }
        let savedFallbacks = try container.decodeIfPresent([String: String].self, forKey: .fallbacks) ?? [:]
        for (name, value) in savedFallbacks {
            guard Capability(rawValue: name) != nil, let fallback = Fallback(rawValue: value) else {
                continue
            }
            if fallback != .ask { fallbacks[name] = fallback }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sites, forKey: .sites)
        try container.encode(fallbacks, forKey: .fallbacks)
    }

    /// Whether `site` is a serialized web origin. An opaque origin has no identity to remember.
    public static func canSave(_ site: String) -> Bool {
        guard let url = URL(string: site), let scheme = url.scheme, scheme == "http" || scheme == "https",
            let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
        else { return false }
        return url.path.isEmpty && url.query == nil && url.fragment == nil
    }

    public func answer(for capability: Capability, site: String) -> Answer? {
        sites[site]?[capability.rawValue]
    }

    public func fallback(for capability: Capability) -> Fallback {
        fallbacks[capability.rawValue] ?? .ask
    }

    /// Every remembered answer, ordered by site and then by capability as declared.
    public var entries: [Entry] {
        sites.keys.sorted().flatMap { site in
            Capability.allCases.compactMap { capability in
                sites[site]?[capability.rawValue].map {
                    Entry(site: site, capability: capability, answer: $0)
                }
            }
        }
    }

    mutating func set(_ answer: Answer?, for capability: Capability, site: String) {
        guard Self.canSave(site) else { return }
        sites[site, default: [:]][capability.rawValue] = answer
        if sites[site]?.isEmpty == true { sites[site] = nil }
    }

    mutating func setFallback(_ fallback: Fallback, for capability: Capability) {
        fallbacks[capability.rawValue] = fallback == .ask ? nil : fallback
    }

    mutating func forget(site: String) {
        sites[site] = nil
    }
}

extension Store where Value == SitePermissions {
    /// Remembers `answer` for later visits. An answer for a site that is not a web origin is dropped.
    public func remember(
        _ answer: SitePermissions.Answer,
        for capability: SitePermissions.Capability,
        site: String
    ) {
        guard !isReadOnly else { return }
        update { $0.set(answer, for: capability, site: site) }
    }

    /// Forgets one answer. The file is written at once, so a withdrawn answer cannot return after a crash.
    public func forget(_ capability: SitePermissions.Capability, site: String) {
        guard !isReadOnly else { return }
        update { $0.set(nil, for: capability, site: site) }
        flush()
    }

    /// Forgets every answer for `site`, written at once.
    public func forget(site: String) {
        guard !isReadOnly else { return }
        update { $0.forget(site: site) }
        flush()
    }

    public func setFallback(_ fallback: SitePermissions.Fallback, for capability: SitePermissions.Capability)
    {
        guard !isReadOnly else { return }
        update { $0.setFallback(fallback, for: capability) }
    }
}
