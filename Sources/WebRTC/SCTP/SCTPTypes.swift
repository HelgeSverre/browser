import Foundation

/// A monotonic SCTP clock value expressed in milliseconds.
///
/// The embedding DTLS transport owns the clock. Keeping it explicit makes the
/// association deterministic and avoids an unowned timer retaining a document.
public typealias SCTPInstant = UInt64

/// Application delivery semantics requested for one SCTP user message.
public enum SCTPReliability: Sendable, Equatable {
    /// Keep retransmitting until acknowledgement or association termination.
    case reliable
    /// Abandon the message after this many retransmissions.
    case maxRetransmits(UInt32)
    /// Abandon the message when this interval has elapsed since the first send.
    case maxLifetime(milliseconds: SCTPInstant)
}

/// Values supplied by the DTLS transport when constructing an SCTP association.
///
/// `maximumDatagramPayload` is intentionally optional. If the embedding
/// transport has a path-MTU estimate, it can request fragmentation at that
/// boundary. Leaving it nil uses the largest payload representable by an SCTP
/// DATA chunk and never silently discards an application message.
public struct SCTPConfiguration: Sendable, Equatable {
    public var sourcePort: UInt16
    public var destinationPort: UInt16
    public var initiateTag: UInt32
    public var initialTSN: UInt32
    /// Caller-controlled receive-buffer budget advertised to the peer in INIT
    /// and SACK. It is SCTP's flow-control signal, expressed in bytes, rather
    /// than an implementation limit. Incoming valid DATA is still retained so
    /// that a peer which races a window update cannot cause silent loss.
    public var advertisedReceiverWindow: UInt32
    /// Maximum outbound SCTP streams this endpoint supports in INIT and
    /// INIT_ACK.
    public var outboundStreams: UInt16
    /// Maximum inbound SCTP streams this endpoint supports in INIT and
    /// INIT_ACK.
    public var inboundStreams: UInt16
    public var initialRTO: SCTPInstant
    public var maximumDatagramPayload: Int?

    public init(
        sourcePort: UInt16 = 5_000,
        destinationPort: UInt16 = 5_000,
        initiateTag: UInt32? = nil,
        initialTSN: UInt32? = nil,
        advertisedReceiverWindow: UInt32 = UInt32.max,
        outboundStreams: UInt16 = UInt16.max,
        inboundStreams: UInt16 = UInt16.max,
        initialRTO: SCTPInstant = 3_000,
        maximumDatagramPayload: Int? = nil
    ) {
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.initiateTag = initiateTag ?? Self.randomNonZeroUInt32()
        self.initialTSN = initialTSN ?? Self.randomNonZeroUInt32()
        self.advertisedReceiverWindow = advertisedReceiverWindow
        self.outboundStreams = outboundStreams
        self.inboundStreams = inboundStreams
        self.initialRTO = initialRTO
        self.maximumDatagramPayload = maximumDatagramPayload
    }

    private static func randomNonZeroUInt32() -> UInt32 {
        var generator = SystemRandomNumberGenerator()
        var value = UInt32.random(in: .min ... .max, using: &generator)
        if value == 0 { value = 1 }
        return value
    }
}

/// Data emitted by an SCTP association for its DTLS transport or WebRTC host.
public enum SCTPOutput: Sendable, Equatable {
    /// A complete SCTP packet for the DTLS application-data channel.
    case datagram(Data)
    /// An observable association or message event.
    case event(SCTPEvent)
}

/// Observable SCTP events. The WebRTC layer maps PPIDs to DCEP and data-channel
/// semantics without exposing the association's packet or retransmission state.
public enum SCTPEvent: Sendable, Equatable {
    case established
    case message(streamID: UInt16, ppid: UInt32, payload: Data, unordered: Bool)
    /// A locally requested reset completed successfully.
    case streamReset([UInt16])
    /// The peer reset these incoming streams. The DCEP layer may reply with its
    /// matching reset request before it releases channel state.
    case peerStreamReset([UInt16])
    /// Payload bytes leaving the send queue on first transmission or expiry.
    /// Retransmissions and acknowledgements do not release them again.
    case payloadReleased(streamID: UInt16, ppid: UInt32, bytes: Int)
    case closed
    case failed(SCTPFailure)
}

public enum SCTPFailure: Sendable, Equatable, Error {
    case malformedPacket
    case invalidVerificationTag
    case protocolViolation(String)
    case associationAborted
    case notEstablished
    case associationClosed
}

/// A decoded SCTP packet. This is public so deterministic conformance tests can
/// exercise protocol vectors without opening a network connection.
public struct SCTPPacket: Sendable, Equatable {
    public var sourcePort: UInt16
    public var destinationPort: UInt16
    public var verificationTag: UInt32
    public var chunks: [SCTPChunk]

    public init(sourcePort: UInt16, destinationPort: UInt16, verificationTag: UInt32, chunks: [SCTPChunk]) {
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.verificationTag = verificationTag
        self.chunks = chunks
    }
}

/// SCTP chunk values used by the association. Unknown chunks preserve their raw
/// representation, allowing future extensions to be negotiated without corrupting
/// an enclosing packet.
public enum SCTPChunk: Sendable, Equatable {
    case initChunk(SCTPInit)
    case initAck(SCTPInit)
    case sack(SCTPSack)
    case data(SCTPData)
    case heartbeat(Data)
    case heartbeatAck(Data)
    case abort(Data)
    case shutdown(cumulativeTSN: UInt32)
    case shutdownAck
    case shutdownComplete
    case cookieEcho(Data)
    case cookieAck
    case reconfig(SCTPReconfig)
    case forwardTSN(SCTPForwardTSN)
    case unknown(type: UInt8, flags: UInt8, value: Data)
}

public struct SCTPInit: Sendable, Equatable {
    public var initiateTag: UInt32
    /// Current peer-visible receive capacity in bytes. This is populated from
    /// the association's configured backpressure budget minus SCTP-owned data
    /// waiting for ordered delivery or fragment reassembly.
    public var advertisedReceiverWindow: UInt32
    public var outboundStreams: UInt16
    public var inboundStreams: UInt16
    public var initialTSN: UInt32
    public var supportedExtensions: Data
    public var stateCookie: Data?

    public init(
        initiateTag: UInt32,
        advertisedReceiverWindow: UInt32,
        outboundStreams: UInt16 = UInt16.max,
        inboundStreams: UInt16 = UInt16.max,
        initialTSN: UInt32,
        supportedExtensions: Data = Data(),
        stateCookie: Data? = nil
    ) {
        self.initiateTag = initiateTag
        self.advertisedReceiverWindow = advertisedReceiverWindow
        self.outboundStreams = outboundStreams
        self.inboundStreams = inboundStreams
        self.initialTSN = initialTSN
        self.supportedExtensions = supportedExtensions
        self.stateCookie = stateCookie
    }
}

public struct SCTPSack: Sendable, Equatable {
    public var cumulativeTSNAck: UInt32
    public var advertisedReceiverWindow: UInt32
    /// Inclusive offsets from `cumulativeTSNAck`.
    public var gapAcknowledgements: [ClosedRange<UInt16>]
    public var duplicateTSNs: [UInt32]

    public init(
        cumulativeTSNAck: UInt32,
        advertisedReceiverWindow: UInt32,
        gapAcknowledgements: [ClosedRange<UInt16>] = [],
        duplicateTSNs: [UInt32] = []
    ) {
        self.cumulativeTSNAck = cumulativeTSNAck
        self.advertisedReceiverWindow = advertisedReceiverWindow
        self.gapAcknowledgements = gapAcknowledgements
        self.duplicateTSNs = duplicateTSNs
    }
}

public struct SCTPData: Sendable, Equatable {
    public var tsn: UInt32
    public var streamID: UInt16
    public var sequenceNumber: UInt16
    public var ppid: UInt32
    public var payload: Data
    public var beginning: Bool
    public var ending: Bool
    public var unordered: Bool

    public init(
        tsn: UInt32,
        streamID: UInt16,
        sequenceNumber: UInt16,
        ppid: UInt32,
        payload: Data,
        beginning: Bool,
        ending: Bool,
        unordered: Bool
    ) {
        self.tsn = tsn
        self.streamID = streamID
        self.sequenceNumber = sequenceNumber
        self.ppid = ppid
        self.payload = payload
        self.beginning = beginning
        self.ending = ending
        self.unordered = unordered
    }
}

public struct SCTPReconfig: Sendable, Equatable {
    public var requestSequenceNumber: UInt32?
    /// The last peer reconfiguration request this endpoint has processed.
    public var requestResponseSequenceNumber: UInt32?
    /// Highest outbound DATA TSN assigned before an outgoing SSN reset request.
    public var senderLastAssignedTSN: UInt32?
    public var streams: [UInt16]
    public var responseSequenceNumber: UInt32?
    public var result: UInt32?

    public init(
        requestSequenceNumber: UInt32? = nil,
        requestResponseSequenceNumber: UInt32? = nil,
        senderLastAssignedTSN: UInt32? = nil,
        streams: [UInt16] = [],
        responseSequenceNumber: UInt32? = nil,
        result: UInt32? = nil
    ) {
        self.requestSequenceNumber = requestSequenceNumber
        self.requestResponseSequenceNumber = requestResponseSequenceNumber
        self.senderLastAssignedTSN = senderLastAssignedTSN
        self.streams = streams
        self.responseSequenceNumber = responseSequenceNumber
        self.result = result
    }
}

public struct SCTPForwardTSN: Sendable, Equatable {
    public var newCumulativeTSN: UInt32
    public var streams: [(streamID: UInt16, sequenceNumber: UInt16)]

    public init(newCumulativeTSN: UInt32, streams: [(streamID: UInt16, sequenceNumber: UInt16)] = []) {
        self.newCumulativeTSN = newCumulativeTSN
        self.streams = streams
    }

    public static func == (lhs: SCTPForwardTSN, rhs: SCTPForwardTSN) -> Bool {
        lhs.newCumulativeTSN == rhs.newCumulativeTSN
            && lhs.streams.elementsEqual(
                rhs.streams,
                by: { $0.streamID == $1.streamID && $0.sequenceNumber == $1.sequenceNumber }
            )
    }
}
