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
        case midi
        case midiSysex = "midi-sysex"

        var isMIDI: Bool { self == .midi || self == .midiSysex }
    }

    /// A remembered answer.
    public enum Answer: String, Codable, Sendable {
        case allow, block
    }

    /// What happens when a site with no remembered answer asks.
    public enum Fallback: String, Codable, Sendable {
        case ask, block
    }

    /// A delegated MIDI grant belongs to the requesting origin on this top-level site.
    public struct Scope: Hashable, Sendable {
        public let site: String
        public let embeddedOrigin: String?

        public init(_ site: String, embeddedOrigin: String? = nil) {
            self.site = site
            self.embeddedOrigin = embeddedOrigin == site ? nil : embeddedOrigin
        }
    }

    /// One remembered answer, as listed in Settings.
    public struct Entry: Equatable, Sendable {
        public let site: String
        public let capability: Capability
        public let answer: Answer
        public internal(set) var embeddedOrigin: String? = nil
    }

    private var sites: [Scope: [Capability: Answer]] = [:]
    private var fallbacks: [String: Fallback] = [:]

    public init() {}

    private enum CodingKeys: CodingKey { case sites, embedded, fallbacks }

    /// Unknown capabilities, unreadable answers and sites that are not web origins are dropped, so a file
    /// from another build still loads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        typealias Saved = [String: [String: String]]
        let savedSites = try container.decodeIfPresent(Saved.self, forKey: .sites) ?? [:]
        let embedded = try container.decodeIfPresent([String: Saved].self, forKey: .embedded) ?? [:]
        func load(_ answers: [String: String], for scope: Scope) {
            guard Self.canSave(scope.site), scope.embeddedOrigin.map(Self.canSave) ?? true else { return }
            for (key, value) in answers {
                guard let capability = Capability(rawValue: key), let answer = Answer(rawValue: value),
                    scope.embeddedOrigin == nil || capability.isMIDI
                else { continue }
                sites[scope, default: [:]][capability] = answer
            }
        }
        for (site, answers) in savedSites { load(answers, for: Scope(site)) }
        for (site, frames) in embedded {
            for (origin, answers) in frames where site != origin {
                load(answers, for: Scope(site, embeddedOrigin: origin))
            }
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
        var direct: [String: [String: Answer]] = [:]
        var embedded: [String: [String: [String: Answer]]] = [:]
        for (scope, values) in sites {
            let answers = Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) })
            if let origin = scope.embeddedOrigin {
                embedded[scope.site, default: [:]][origin] = answers
            } else {
                direct[scope.site] = answers
            }
        }
        try container.encode(direct, forKey: .sites)
        if !embedded.isEmpty { try container.encode(embedded, forKey: .embedded) }
        try container.encode(fallbacks, forKey: .fallbacks)
    }

    /// Whether `site` is a serialized web origin. An opaque origin has no identity to remember.
    public static func canSave(_ site: String) -> Bool {
        guard let url = URL(string: site), let scheme = url.scheme, scheme == "http" || scheme == "https",
            let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
        else { return false }
        return url.path.isEmpty && url.query == nil && url.fragment == nil
    }

    public func answer(for capability: Capability, site: String, embeddedOrigin: String? = nil) -> Answer? {
        sites[Scope(site, embeddedOrigin: embeddedOrigin)]?[capability]
    }

    public func fallback(for capability: Capability) -> Fallback {
        fallbacks[capability.rawValue] ?? .ask
    }

    /// Every remembered answer, ordered by site and then by capability as declared.
    public var entries: [Entry] {
        let scopes = sites.keys.sorted {
            ($0.site, $0.embeddedOrigin ?? "") < ($1.site, $1.embeddedOrigin ?? "")
        }
        return scopes.flatMap { scope in
            Capability.allCases.compactMap { capability in
                sites[scope]?[capability].map {
                    Entry(
                        site: scope.site,
                        capability: capability,
                        answer: $0,
                        embeddedOrigin: scope.embeddedOrigin
                    )
                }
            }
        }
    }

    mutating func set(_ answer: Answer?, for capability: Capability, site: String, embeddedOrigin: String?) {
        let scope = Scope(site, embeddedOrigin: embeddedOrigin)
        guard Self.canSave(site), scope.embeddedOrigin.map(Self.canSave) ?? true,
            scope.embeddedOrigin == nil || capability.isMIDI
        else { return }
        var values = sites[scope] ?? [:]
        // Forgetting or blocking ordinary access must not leave a stronger grant to restore it.
        if capability == .midi, answer != .allow, values[.midiSysex] == .allow {
            values[.midiSysex] = nil
        }
        if capability == .midiSysex, answer == .allow, values[.midi] == .block {
            values[.midi] = nil
        }
        values[capability] = answer
        sites[scope] = values.isEmpty ? nil : values
    }

    mutating func setFallback(_ fallback: Fallback, for capability: Capability) {
        fallbacks[capability.rawValue] = fallback == .ask ? nil : fallback
    }

    mutating func forget(site: String) {
        sites = sites.filter { $0.key.site != site }
    }
}

extension Store where Value == SitePermissions {
    /// Remembers `answer` for later visits. An answer for a site that is not a web origin is dropped.
    public func remember(
        _ answer: SitePermissions.Answer,
        for capability: SitePermissions.Capability,
        site: String,
        embeddedOrigin: String? = nil
    ) {
        guard !isReadOnly else { return }
        update { $0.set(answer, for: capability, site: site, embeddedOrigin: embeddedOrigin) }
    }

    /// Forgets one answer. The file is written at once, so a withdrawn answer cannot return after a crash.
    public func forget(_ capability: SitePermissions.Capability, site: String, embeddedOrigin: String? = nil)
    {
        guard !isReadOnly else { return }
        update { $0.set(nil, for: capability, site: site, embeddedOrigin: embeddedOrigin) }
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
