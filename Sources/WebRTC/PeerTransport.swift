import Foundation

/// Ordered handoff between a document's event loop and a single peer connection.
/// Neither the transport task nor its event stream has a reference to the document.
public final class PeerTransport: Sendable {
    private final class Lifetime: @unchecked Sendable {
        private let lock = NSLock()
        private var isClosing = false

        func beginClosing() -> Bool {
            lock.withLock {
                guard !isClosing else { return false }
                isClosing = true
                return true
            }
        }

        var closing: Bool { lock.withLock { isClosing } }
    }

    public struct Server: Sendable, Equatable {
        public let urls: [String]
        public let username: String?
        public let credential: String?

        public init(urls: [String], username: String? = nil, credential: String? = nil) {
            self.urls = urls
            self.username = username
            self.credential = credential
        }
    }

    /// A channel has a document-local handle before SCTP assigns its numeric stream ID.
    public struct Channel: Sendable, Equatable {
        public let label: String
        public let ordered: Bool
        public let maxPacketLifeTime: Int?
        public let maxRetransmits: Int?
        public let protocolName: String
        public let negotiated: Bool
        public let id: Int?

        public init(
            label: String,
            ordered: Bool = true,
            maxPacketLifeTime: Int? = nil,
            maxRetransmits: Int? = nil,
            protocolName: String = "",
            negotiated: Bool = false,
            id: Int? = nil
        ) {
            self.label = label
            self.ordered = ordered
            self.maxPacketLifeTime = maxPacketLifeTime
            self.maxRetransmits = maxRetransmits
            self.protocolName = protocolName
            self.negotiated = negotiated
            self.id = id
        }
    }

    /// Encoded media configuration for one negotiated RTP m-line. `RTPFrame`
    /// values supplied to this transport contain codec data (for example an
    /// Opus packet or H.264 NAL unit), never raw PCM samples or image pixels.
    /// Capture and decode ownership stays outside the network transport.
    public struct Media: Sendable, Hashable {
        public let section: NegotiatedMediaSection
        public let codec: RTPCodec
        public let initialSequenceNumber: UInt16
        package var outboundVideo: RTPVideoTraffic?
        package var inboundVideo: RTPVideoTraffic?

        public init(
            section: NegotiatedMediaSection,
            codec: RTPCodec,
            initialSequenceNumber: UInt16
        ) {
            self.section = section
            self.codec = codec
            self.initialSequenceNumber = initialSequenceNumber
        }
    }

    public enum MediaState: Sendable, Equatable {
        case active
        case stopped
    }

    /// SCTP's lifecycle is independent of the aggregate ICE/DTLS connection
    /// state. The established value contains the stream capacity negotiated
    /// by SCTP INIT and INIT_ACK.
    public enum SCTPState: Sendable, Equatable {
        case connecting
        case connected(maxChannels: UInt16)
        case closed
    }

    public enum Command: Sendable {
        case localDescription(sdp: String, isOffer: Bool, servers: [Server], relayOnly: Bool)
        case remoteDescription(sdp: String, isOffer: Bool)
        case rollback(local: Bool)
        /// A candidate's username fragment associates it with a particular
        /// ICE generation. Legacy signaling messages omit it, which selects
        /// the most recent remote generation.
        case addCandidate(String?, usernameFragment: String? = nil)
        case createChannel(UUID, Channel)
        case send(UUID, Data, binary: Bool)
        case closeChannel(UUID)
        case configureMedia([Media])
        case sendMedia(mid: String, frame: RTPFrame)
        case sendRTCP(mid: String, packet: RTCPPacket)
        case stopMedia(mid: String)
    }

    public enum State: String, Sendable {
        case new, connecting, connected, disconnected, failed, closed
    }

    public enum Event: Sendable {
        case gathering
        case candidate(String, mid: String, index: Int, usernameFragment: String)
        case gatheringComplete
        case candidateError(url: String, code: Int, message: String)
        case iceState(ICEConnectionState)
        /// DTLS state is distinct from the aggregate peer-connection state.
        /// Consumers use this to surface the DTLS transport object without
        /// inferring it from ICE or SCTP lifecycle changes.
        case dtlsState(RTCDTLSState)
        case remoteCertificates([Data])
        case connectionState(State)
        case sctpState(SCTPState)
        case selectedPair(ICECandidatePair)
        case incomingChannel(UUID, Channel)
        case channelOpen(UUID, id: Int)
        case message(UUID, Data, binary: Bool)
        case bufferedAmountDrained(UUID, bytes: Int)
        case channelError(UUID, message: String)
        case channelClosed(UUID)
        case mediaFrame(mid: String, frame: RTPFrame)
        case rtcp(mid: String, packets: [RTCPPacket])
        case mediaState(mid: String, state: MediaState)
        case mediaError(mid: String?, message: String)
        case error(String)
    }

    public let events: AsyncStream<Event>
    private let input: AsyncStream<PeerSession.Input>.Continuation
    private let task: Task<Void, Never>
    private let lifetime: Lifetime

    /// `interfacePolicy` defaults to the browser-safe non-loopback policy.
    /// Paired local transports can opt into loopback explicitly for diagnostics
    /// and integration testing without changing the default publication policy.
    public convenience init(
        identity: RTCDTLSIdentity,
        interfacePolicy: ICEInterfacePolicy = .nonLoopback
    ) {
        self.init(
            identity: identity,
            interfacePolicy: interfacePolicy,
            consentTiming: .standard,
            interposition: .none
        )
    }

    package init(
        identity: RTCDTLSIdentity,
        interfacePolicy: ICEInterfacePolicy,
        consentTiming: ICEConsentTiming,
        interposition: PeerSessionInterposition = .none
    ) {
        let (commands, input) = AsyncStream<PeerSession.Input>.makeStream()
        let (events, output) = AsyncStream<Event>.makeStream()
        let lifetime = Lifetime()
        self.events = events
        self.input = input
        self.lifetime = lifetime
        task = Task {
            let session = PeerSession(
                identity: identity,
                interfacePolicy: interfacePolicy,
                consentTiming: consentTiming,
                interposition: interposition,
                isClosing: { lifetime.closing },
                input: input,
                output: output
            )
            await session.run(commands)
        }
    }

    public func submit(_ command: Command) {
        input.yield(.command(command))
    }

    public func close() {
        guard lifetime.beginClosing() else { return }
        input.finish()
        task.cancel()
    }

    deinit { close() }
}
