import Foundation

/// A snapshot of the client's settings for one load. The target URL is
/// deliberately separate, since redirects can change which hints are permitted.
public struct ClientHintContext: Sendable {
    package static let navigation = ClientHintContext()
    package var policy: ClientHintPolicy?
    package var requested: Set<ClientHint>
    package var preferences: ClientHintPreferences?
    package var viewportWidth: Int?
    package var viewportHeight: Int?
    package var scale: Double?
    package var imageWidth: Int?
    package var isWorkerRequest = false
    package var isSecureContext = true
    var network: NetworkHints?

    package init(policy: ClientHintPolicy? = nil, requested: Set<ClientHint> = []) {
        self.policy = policy
        self.requested = requested
    }

    /// A hint is critical only if another request could actually supply it.
    func available(for url: URL) -> [ClientHint: String] {
        guard isSecureContext, !isWorkerRequest, HTTPOrigin(url)?.scheme == "https" else { return [:] }
        var values = UserAgentIdentity.current.headers
        if let network {
            values.merge(network.headers(for: url)) { _, value in value }
        }
        if let preferences {
            values.merge(preferences.headers) { _, value in value }
        }
        let memory = StructuredField.decimal(ClientHintPreferences.deviceMemory)
        values[.deviceMemory] = memory
        values[.legacyDeviceMemory] = memory
        if let scale, scale > 0, let value = StructuredField.decimal(scale), value != "0.0" {
            values[.dpr] = value
            values[.legacyDPR] = value
        }
        if let viewportWidth, viewportWidth >= 0 {
            let width = StructuredField.integer(viewportWidth)
            values[.viewportWidth] = width
            values[.legacyViewportWidth] = width
        }
        if let viewportHeight, viewportHeight >= 0 {
            values[.viewportHeight] = StructuredField.integer(viewportHeight)
        }
        if let imageWidth, imageWidth >= 0 {
            let width = StructuredField.integer(imageWidth)
            values[.width] = width
            values[.legacyWidth] = width
        }
        guard let policy else { return values }
        return values.filter { policy.allows($0.key, for: url) }
    }

    package func sent(for url: URL, persisted: Set<ClientHint>) -> [ClientHint: String] {
        available(for: url).filter { hint, _ in
            hint.isDefault || requested.contains(hint) || persisted.contains(hint)
        }
    }
}
