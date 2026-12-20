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
