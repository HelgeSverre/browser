import Foundation

/// Fetch §2.2.5: what a request's response is for.
public enum RequestDestination: String, Sendable {
    /// `fetch()`, XHR and other requests with no destination of their own.
    case empty
    case document, iframe, object, script, style, image, font, audio, video, worker

    var isNavigation: Bool { self == .document || self == .iframe || self == .object }

    /// Fetch §4.1: the `Accept` value of a request whose author did not choose one.
    var accept: String {
        switch self {
        case .document, .iframe: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        case .image: "image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5"
        case .style: "text/css,*/*;q=0.1"
        default: "*/*"
        }
    }
}

/// Fetch Metadata §2: how a request relates to the page that made it.
struct FetchMetadata {
    let destination: RequestDestination
    let mode: String
    let site: Site
    let isUserActivated: Bool

    /// From the closest relationship to the most distant.
    enum Site: String, Comparable {
        /// The user made the request, for example by typing an address.
        case none
        case sameOrigin = "same-origin"
        case sameSite = "same-site"
        case crossSite = "cross-site"

        /// - Parameter initiator: The document that made the request.
        init(from initiator: URL, to target: URL) {
            if let origin = HTTPOrigin(initiator), origin == HTTPOrigin(target) {
                self = .sameOrigin
            } else if let site = schemefulSite(initiator), site == schemefulSite(target) {
                self = .sameSite
            } else {
                self = .crossSite
            }
        }

        private var distance: Int {
            switch self {
            case .none: 0
            case .sameOrigin: 1
            case .sameSite: 2
            case .crossSite: 3
            }
        }

        static func < (left: Site, right: Site) -> Bool { left.distance < right.distance }
    }

    func apply(to request: inout URLRequest) {
        request.setValue(destination.rawValue, forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue(mode, forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue(site.rawValue, forHTTPHeaderField: "Sec-Fetch-Site")
        if isUserActivated { request.setValue("?1", forHTTPHeaderField: "Sec-Fetch-User") }
    }
}

/// The user's languages, as `navigator.languages` and `Accept-Language` both give them.
package enum PreferredLanguages {
    package static var current: [String] {
        let preferred = Locale.preferredLanguages
        return expanded(preferred.isEmpty ? [Locale.current.identifier(.bcp47)] : preferred)
    }

    /// Adds each plain language after its last regional form, for servers that match tags exactly.
    static func expanded(_ tags: [String]) -> [String] {
        func language(_ tag: String) -> String { String(tag.prefix { $0 != "-" }) }
        var result: [String] = []
        for (index, tag) in tags.enumerated() where !result.contains(tag) {
            result.append(tag)
            let base = language(tag)
            if !tags[(index + 1)...].contains(where: { language($0) == base }), !result.contains(base) {
                result.append(base)
            }
        }
        return result
    }

    static func header(for languages: [String]) -> String {
        languages.enumerated().map { index, tag in
            index == 0 ? tag : "\(tag);q=0.\(max(1, 10 - index))"
        }.joined(separator: ",")
    }
}
