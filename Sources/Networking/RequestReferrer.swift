import Foundation

public enum ReferrerPolicy: String, Sendable {
    case noReferrer = "no-referrer"
    case noReferrerWhenDowngrade = "no-referrer-when-downgrade"
    case origin
    case originWhenCrossOrigin = "origin-when-cross-origin"
    case sameOrigin = "same-origin"
    case strictOrigin = "strict-origin"
    case strictOriginWhenCrossOrigin = "strict-origin-when-cross-origin"
    case unsafeURL = "unsafe-url"

    func originHeader(from origin: HTTPOrigin?, to target: HTTPOrigin) -> String {
        guard let origin else { return "null" }
        switch self {
        case .noReferrer: return "null"
        case .sameOrigin where origin != target: return "null"
        case .noReferrerWhenDowngrade, .strictOrigin, .strictOriginWhenCrossOrigin:
            if origin.scheme == "https", target.scheme != "https" { return "null" }
        default: break
        }
        return origin.serialized
    }

    package static func last(in fields: [String]) -> Self? {
        fields.flatMap { $0.split(separator: ",") }
            .compactMap { Self(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) }
            .last
    }
}

/// Each redirect starts from the referrer that actually left on the previous
/// hop. A looser response policy cannot restore a stripped path or query.
package struct RequestReferrer: Sendable {
    private var source: URL?
    var policy: ReferrerPolicy

    package init(_ url: URL, policy: ReferrerPolicy) {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        components?.user = nil
        components?.password = nil
        components?.fragment = nil
        if components?.path == "" { components?.path = "/" }
        source = components?.url
        self.policy = policy
    }

    mutating func header(for target: URL) -> String? {
        guard let source, let origin = HTTPOrigin(source) else { return nil }
        let local = origin == HTTPOrigin(target)
        let downgrade = origin.scheme == "https" && target.scheme?.lowercased() != "https"
        let root = URL(string: origin.serialized + "/")
        // Referrer Policy replaces a serialized referrer longer than 4096 characters with its origin.
        let full = source.absoluteString.utf8.count > 4096 ? root : source
        self.source =
            switch policy {
            case .noReferrer: nil
            case .noReferrerWhenDowngrade: downgrade ? nil : full
            case .origin: root
            case .originWhenCrossOrigin: local ? full : root
            case .sameOrigin: local ? full : nil
            case .strictOrigin: downgrade ? nil : root
            case .strictOriginWhenCrossOrigin: local ? full : (downgrade ? nil : root)
            case .unsafeURL: full
            }
        return self.source?.absoluteString
    }
}
