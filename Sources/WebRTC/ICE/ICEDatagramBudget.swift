/// The address family of the IP packet whose MTU was measured.
public enum ICEPathAddressFamily: Sendable, Hashable {
    case ipv4
    case ipv6
}

/// The authority for a selected-tuple datagram budget.
public enum ICEDatagramBudgetSource: Sendable, Hashable {
    /// A route-specific value supplied by the operating system.
    case kernelPathMTU
    /// RFC 8085 section 3.2's effective-MTU guidance, used only when the
    /// operating system cannot expose a path MTU for the selected UDP route.
    case rfc8085EffectiveMTU
}

/// A route-specific IP MTU and the resulting maximum UDP payload.
///
/// `maximumUDPPayload` includes all bytes above UDP. For media this is the
/// entire SRTP-protected RTP datagram, including RTP and SRTP framing, before
/// the UDP and IP headers are added.
public struct ICEMeasuredDatagramBudget: Sendable, Hashable {
    public let pathMTU: Int
    public let addressFamily: ICEPathAddressFamily
    public let maximumUDPPayload: Int
    public let source: ICEDatagramBudgetSource

    /// A forwarder may relay a video packet on a path with a smaller MTU.
    /// Until larger packets are confirmed end-to-end, start fragmentation
    /// at the RFC 8899 §5.1.2 IPv4 base or the IPv6 minimum minus IP and UDP
    /// headers (RFC 8200 §5). A smaller selected path always takes precedence.
    var initialVideoDatagramSize: Int {
        let base = addressFamily == .ipv4 ? 1_200 : 1_280 - 40 - 8
        return min(maximumUDPPayload, base)
    }

    public init(
        pathMTU: Int,
        addressFamily: ICEPathAddressFamily,
        source: ICEDatagramBudgetSource = .kernelPathMTU
    ) throws {
        let ipHeaderBytes: Int
        switch addressFamily {
        case .ipv4: ipHeaderBytes = 20
        case .ipv6: ipHeaderBytes = 40
        }
        let payload = pathMTU - ipHeaderBytes - 8
        guard payload >= 0 else { throw ICEDatagramBudgetFailure.reportedMTUBelowHeaders(pathMTU) }
        self.pathMTU = pathMTU
        self.addressFamily = addressFamily
        maximumUDPPayload = payload
        self.source = source
    }
}

public enum ICEDatagramBudgetUnknownReason: Sendable, Hashable {
    case noSelectedPair
    case transportDoesNotExposePathMTU
    case relayServerUnavailable
    case localTransportUnavailable
    case unresolvedEndpoint
    case noKernelMeasurement
}

public enum ICEDatagramBudgetFailure: Error, Sendable, Hashable {
    case closed
    case socket(Int32)
    case reportedMTUBelowHeaders(Int)
    case addressFamilyMismatch
}

/// A selected-tuple UDP budget. `.measured` identifies whether its value came
/// from the kernel or RFC 8085's specified effective-MTU guidance. Callers
/// must not infer a packet size from `.unknown` or `.failed`.
public enum ICEDatagramBudget: Sendable, Hashable {
    case measured(ICEMeasuredDatagramBudget)
    case unknown(ICEDatagramBudgetUnknownReason)
    case failed(ICEDatagramBudgetFailure)
}
