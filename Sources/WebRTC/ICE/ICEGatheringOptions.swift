/// Candidate exposure and checklist policy for one ICE gathering generation.
/// Socket bindings can still exist for relay allocation when `.relayOnly` is
/// selected, but host and server-reflexive candidates are not exposed or used
/// to form direct pairs.
public enum ICECandidatePolicy: Sendable, Hashable {
    case all
    case relayOnly
}

public struct ICEGatheringOptions: Sendable, Hashable {
    public var interfacePolicy: ICEInterfacePolicy
    public var candidatePolicy: ICECandidatePolicy

    public init(
        interfacePolicy: ICEInterfacePolicy = .nonLoopback,
        candidatePolicy: ICECandidatePolicy = .all
    ) {
        self.interfacePolicy = interfacePolicy
        self.candidatePolicy = candidatePolicy
    }
}
