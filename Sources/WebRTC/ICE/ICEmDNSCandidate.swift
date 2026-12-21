import Foundation

/// Browser-facing host-candidate policy. Host addresses are represented by a
/// fresh mDNS hostname or withheld. Numeric host addresses are never serialized.
public enum ICEHostCandidatePublicationPolicy: Sendable, Hashable {
    case mdns
    case suppressHostCandidates
}

public enum ICEMDNSError: Error, Sendable, Equatable {
    case hostCandidateRequired
    case numericEndpointRequired
    case invalidHostname
    case resolverUnavailable(Int32)
    case registrationFailed(Int32)
    case resolutionFailed(Int32)
    case noAddresses
}

/// Separates the address used by the local UDP binding from the hostname exposed
/// to SDP and JavaScript. The numeric candidate remains module-internal.
public struct ICECandidateAdvertisement: Sendable, Hashable {
    public let endpoint: ICEEndpoint
    public let foundation: String
    public let component: UInt16
    public let transport: ICETransportProtocol
    public let priority: UInt32
    public let type: ICECandidateType
    public let relatedEndpoint: ICEEndpoint?

    private let transportCandidate: ICECandidate

    init(transportCandidate: ICECandidate, hostname: String) throws {
        guard transportCandidate.type == .host else { throw ICEMDNSError.hostCandidateRequired }
        guard Self.isNumeric(transportCandidate.endpoint) else { throw ICEMDNSError.numericEndpointRequired }
        guard let normalizedHostname = Self.canonicalLocalHostname(hostname) else {
            throw ICEMDNSError.invalidHostname
        }
        let endpoint = ICEEndpoint(
            // ICE signals "label.local" with exactly one dot. DNS-SD uses
            // the absolute presentation form with a trailing root label.
            host: .hostname(String(normalizedHostname.dropLast())),
            port: transportCandidate.endpoint.port
        )
        self.endpoint = endpoint
        foundation = transportCandidate.foundation
        component = transportCandidate.component
        transport = transportCandidate.transport
        priority = transportCandidate.priority
        type = transportCandidate.type
        relatedEndpoint = transportCandidate.relatedEndpoint
        self.transportCandidate = transportCandidate
    }

    /// Candidate form suitable for SDP, script-visible ICE events and signaling.
    public var candidateForSignaling: ICECandidate {
        ICECandidate(
            foundation: foundation,
            component: component,
            transport: transport,
            priority: priority,
            endpoint: endpoint,
            type: type,
            relatedEndpoint: relatedEndpoint
        )
    }

    var localTransportCandidate: ICECandidate { transportCandidate }

    static func isNumeric(_ endpoint: ICEEndpoint) -> Bool {
        switch endpoint.host {
        case .ipv4, .ipv6: true
        case .hostname: false
        }
    }

    /// DNS presentation permits an absolute name to have a terminal dot, while
    /// ICE peers commonly serialize the same mDNS name without one. Keep the
    /// representation passed to DNS-SD canonical so both forms resolve as the
    /// same local hostname.
    static func canonicalLocalHostname(_ hostname: String) -> String? {
        let normalized = hostname.lowercased()
        let name = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        guard name.hasSuffix(".local"), name.count > ".local".count else { return nil }
        let label = name.dropLast(".local".count)
        guard label.count <= 63, label.first != "-", label.last != "-" else { return nil }
        guard label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            return nil
        }
        return "\(label).local."
    }

    static func isLocalHostname(_ hostname: String) -> Bool {
        canonicalLocalHostname(hostname) != nil
    }
}

public enum ICEMDNSCandidatePolicy {
    /// Creates a publishable view of one numeric host candidate.
    public static func advertise(_ candidate: ICECandidate, hostname: String) throws
        -> ICECandidateAdvertisement
    {
        try ICECandidateAdvertisement(transportCandidate: candidate, hostname: hostname)
    }

    /// Converts a remotely-signaled hostname candidate back to a numeric endpoint
    /// only inside the transport subsystem after authenticated mDNS resolution.
    static func resolve(_ candidate: ICECandidate, endpoint: ICEEndpoint) throws -> ICECandidate {
        guard ICECandidateAdvertisement.isNumeric(endpoint) else {
            throw ICEMDNSError.numericEndpointRequired
        }
        return ICECandidate(
            foundation: candidate.foundation,
            component: candidate.component,
            transport: candidate.transport,
            priority: candidate.priority,
            endpoint: ICEEndpoint(host: endpoint.host, port: candidate.endpoint.port),
            type: candidate.type,
            relatedEndpoint: candidate.relatedEndpoint,
            tcpType: candidate.tcpType
        )
    }
}
