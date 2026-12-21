import Foundation

public enum ICECandidateType: String, Sendable, Hashable {
    case host
    case serverReflexive = "srflx"
    case peerReflexive = "prflx"
    case relay
}

public enum ICETransportProtocol: String, Sendable, Hashable {
    case udp
}

/// Produces an opaque RFC 8445 foundation made exclusively of `ice-char`s.
/// The input is only used to group equivalent local candidate paths; it is
/// never exposed verbatim through SDP or the JavaScript API.
enum ICEFoundation {
    static func make(_ components: [String]) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        func append(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        for component in components {
            for byte in component.utf8 { append(byte) }
            append(0)
        }
        return "f\(String(hash, radix: 16))"
    }

    /// RFC 8445 foundations group candidates with the same base address. The
    /// endpoint port is intentionally excluded: each host candidate gets an
    /// ephemeral socket port during gathering, but that does not identify a
    /// distinct base network path.
    static func hostCandidate(interface: String, endpoint: ICEEndpoint, component: UInt16) -> String {
        make(["host", interface, hostIdentity(endpoint.host), String(component)])
    }

    private static func hostIdentity(_ host: ICEEndpoint.Host) -> String {
        switch host {
        case .ipv4(let address):
            "ipv4:\(address)"
        case .ipv6(let octets, let scopeID):
            "ipv6:\(octets.map { String(format: "%02x", $0) }.joined()):\(scopeID)"
        case .hostname(let hostname):
            "hostname:\(hostname)"
        }
    }
}

/// An RFC 8445 candidate. The foundation deliberately belongs to the agent so
/// that pairs sharing a base transport can be pruned as a unit.
public struct ICECandidate: Sendable, Hashable {
    public let foundation: String
    public let component: UInt16
    public let transport: ICETransportProtocol
    public let priority: UInt32
    public let endpoint: ICEEndpoint
    public let type: ICECandidateType
    public let relatedEndpoint: ICEEndpoint?
    public let tcpType: String?

    public init(
        foundation: String,
        component: UInt16 = 1,
        transport: ICETransportProtocol = .udp,
        priority: UInt32,
        endpoint: ICEEndpoint,
        type: ICECandidateType,
        relatedEndpoint: ICEEndpoint? = nil,
        tcpType: String? = nil
    ) {
        self.foundation = foundation
        self.component = component
        self.transport = transport
        self.priority = priority
        self.endpoint = endpoint
        self.type = type
        self.relatedEndpoint = relatedEndpoint
        self.tcpType = tcpType
    }
}

public struct ICECredentials: Sendable, Hashable {
    public let usernameFragment: String
    public let password: String

    public init(usernameFragment: String, password: String) {
        self.usernameFragment = usernameFragment
        self.password = password
    }
}

public enum ICEAgentRole: Sendable, Hashable {
    case controlling
    case controlled
}

public enum ICEGatheringState: Sendable, Hashable {
    case new
    case gathering
    case complete
}

public enum ICEConnectionState: Sendable, Hashable {
    case new
    case checking
    case connected
    case completed
    case failed
    case disconnected
    case closed
}

public struct ICECandidatePair: Sendable, Hashable {
    public let local: ICECandidate
    public let remote: ICECandidate

    public init(local: ICECandidate, remote: ICECandidate) {
        self.local = local
        self.remote = remote
    }
}
