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

    private static let defaults = UserAgentIdentity.current.headers.filter { $0.key.isDefault }

    /// Most requests have no opt-in. Avoid calculating and serializing the
    /// environment for those requests, while still consulting Low Data Mode.
    package func sent(for url: URL, persisted: Set<ClientHint>) -> [ClientHint: String] {
        guard isSecureContext, !isWorkerRequest, let target = HTTPOrigin(url), target.scheme == "https"
        else { return [:] }
        var values: [ClientHint: String]
        if requested.isEmpty && persisted.isEmpty {
            values = Self.defaults
            if network?.savesData == true { values[.saveData] = "on" }
        } else {
            values = fields(for: url).filter { hint, _ in
                hint.isDefault || requested.contains(hint) || persisted.contains(hint)
            }
        }
        guard let policy else { return values }
        return values.filter { policy.allowsFeature($0.key.featureName, for: target) }
    }

    /// Only an eligible, available field can cause a navigation restart.
    func available(for url: URL) -> Set<ClientHint> {
        guard isSecureContext, !isWorkerRequest, let target = HTTPOrigin(url), target.scheme == "https"
        else { return [] }
        return Set(
            fields(for: url).keys.filter { policy?.allowsFeature($0.featureName, for: target) != false }
        )
    }

    private func fields(for url: URL) -> [ClientHint: String] {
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
        return values
    }
}
