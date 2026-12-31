import DOM
import Foundation
import JavaScript
import Security
import WebRTC

/// WebRTC 1.0 `RTCIceServer` validated configuration entry.
struct ScriptRTCIceServer {
    let urls: [String]
    let username: String?
    let credential: String?
}

/// WebRTC 1.0 `RTCConfiguration` validated configuration snapshot.
struct ScriptRTCConfiguration {
    var iceServers: [ScriptRTCIceServer] = []
    var iceTransportPolicy: String = "all"
    var bundlePolicy: String = "balanced"
    var rtcpMuxPolicy: String = "require"
    var iceCandidatePoolSize: Int = 0
}

struct ScriptRTCTrackEventArtifacts {
    let prototype: JSObject
    let receiverSlot: JSHostSlot
    let trackSlot: JSHostSlot
    let streamsSlot: JSHostSlot
    let transceiverSlot: JSHostSlot
}

/// Stable media flow is the intersection of the local m-line and the remote
/// m-line viewed from this peer. SDP direction names are relative to their
/// author, so a remote m-line must be reversed before it is applied locally.
private struct ScriptRTCNegotiatedMediaDirection {
    let sends: Bool
    let receives: Bool

    init(local: RTCSDPDirection, remote: RTCSDPDirection, codecs: [RTPCodec]) {
        sends = local.canSend && remote.canReceive && codecs.contains(where: \.canEncode)
        receives = local.canReceive && remote.canSend && !codecs.isEmpty
    }

    var currentDirection: String {
        switch (sends, receives) {
        case (true, true): "sendrecv"
        case (true, false): "sendonly"
        case (false, true): "recvonly"
        case (false, false): "inactive"
        }
    }
}

/// WebRTC 1.0 `RTCCertificate` host state.
final class ScriptRTCCertificate {
    let identity: RTCDTLSIdentity
    let expires: Double
    let fingerprintAlgorithm: String
    let fingerprintValue: String

    init(identity: RTCDTLSIdentity) {
        self.identity = identity
        self.expires = identity.expiration.timeIntervalSince1970 * 1000
        self.fingerprintAlgorithm = "sha-256"
        self.fingerprintValue = identity.fingerprint
    }
}

/// WebRTC 1.0 `RTCStatsReport` readonly maplike host state.
final class ScriptRTCStatsReport: JSReferenceHolder {
    private(set) var entries: [(key: String, value: JSValue)]

    init(entries: [(key: String, value: JSValue)] = []) {
        self.entries = entries
    }

    func value(for key: String) -> JSValue? {
        entries.first { $0.key == key }?.value
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        entries.claimStorage()
        for entry in entries { graph.visit(entry.value) }
    }

    func releaseReferences() {
        entries.removeAll()
    }
}

/// Keeps a wrapper alive while a queued native task has an active listener
/// that can observe its event; unobserved wrappers remain reclaimable via
/// `ScriptTimers`'s weak owner check.
private final class TaskRetainer {
    weak var object: JSObject?
    private var retained: JSObject?

    init(_ object: JSObject, observed: Bool) {
        self.object = object
        retained = observed ? object : nil
    }

    func setObserved(_ observed: Bool) {
        retained = observed ? object : nil
    }
}

/// WebRTC 1.0 `RTCDataChannel` host state.
final class ScriptRTCDataChannel: ScriptEventTarget {
    enum ReadyState: String {
        case connecting
        case open
        case closing
        case closed
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var timers: ScriptTimers?
    weak var wrapperObject: JSObject?

    let label: String
    let ordered: Bool
    let maxPacketLifeTime: Int?
    let maxRetransmits: Int?
    let protocolName: String
    let negotiated: Bool
    let handle: UUID
    private let transport: PeerTransport
    private(set) var id: Int?
    private(set) var readyState: ReadyState = .connecting {
        didSet { observationDidChange?() }
    }
    var observationDidChange: (() -> Void)? {
        didSet { listeners.didChange = observationDidChange }
    }
    /// Whether an event from the transport can still reach a listener.
    var isObserved: Bool { readyState != .closed && listeners.hasAny }
    private(set) var bufferedAmount: Double = 0
    var bufferedAmountLowThreshold: UInt32 = 0
    var binaryType: String = "arraybuffer"

    init(
        label: String,
        ordered: Bool,
        maxPacketLifeTime: Int?,
        maxRetransmits: Int?,
        protocolName: String,
        negotiated: Bool,
        id: Int?,
        handle: UUID,
        transport: PeerTransport,
        events: EventInterfaces,
        timers: ScriptTimers
    ) {
        self.label = label
        self.ordered = ordered
        self.maxPacketLifeTime = maxPacketLifeTime
        self.maxRetransmits = maxRetransmits
        self.protocolName = protocolName
        self.negotiated = negotiated
        self.id = id
        self.handle = handle
        self.transport = transport
        self.listeners = events.listeners.forSingleTarget()
        self.timers = timers
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func releaseReferences() {
        listeners.removeAll()
        if let wrapperObject { timers?.cancelTasks(for: wrapperObject) }
        if readyState != .closed { transport.submit(.closeChannel(handle)) }
    }

    func closeFromScript() {
        guard readyState == .connecting || readyState == .open else { return }
        readyState = .closing
        transport.submit(.closeChannel(handle))
    }

    /// WebRTC 1.0 §4.4.1 `close()` step 9 transitions owned channels synchronously without firing `close`.
    func closeFromPeerConnection() {
        if let wrapperObject { timers?.cancelTasks(for: wrapperObject) }
        readyState = .closed
    }

    func send(_ arguments: [JSValue], in context: JSContext) throws {
        guard let first = arguments.first else {
            throw JSError.type("RTCDataChannel.send requires data")
        }
        guard readyState == .open else {
            throw JSHostException("InvalidStateError", "RTCDataChannel.readyState is not 'open'")
        }
        let part = try ScriptBlob.Part(first, in: context)
        let payload: Data
        let binary: Bool
        switch part {
        case .text(let text):
            payload = Data(text.utf8)
            binary = false
        case .blob, .buffer:
            payload = try part.snapshot(in: context)
            binary = true
        }
        bufferedAmount += Double(payload.count)
        transport.submit(.send(handle, payload, binary: binary))
    }

    func opened(id: Int, on object: JSObject, events: EventInterfaces) throws {
        guard readyState == .connecting else { return }
        self.id = id
        readyState = .open
        try events.dispatch(DOMEvent(type: "open"), on: object)
    }

    func drain(_ count: Int, on object: JSObject, events: EventInterfaces) throws {
        guard count > 0 else { return }
        let previous = bufferedAmount
        bufferedAmount = max(0, bufferedAmount - Double(count))
        if previous > Double(bufferedAmountLowThreshold), bufferedAmount <= Double(bufferedAmountLowThreshold)
        {
            try events.dispatch(DOMEvent(type: "bufferedamountlow"), on: object)
        }
    }

    func deliverMessage(
        _ payload: Data,
        binary: Bool,
        on object: JSObject,
        in context: JSContext,
        events: EventInterfaces,
        blobPrototype: JSObject
    ) throws {
        guard readyState == .open else { return }
        let data: JSValue
        if binary {
            data =
                binaryType == "blob"
                ? ScriptBlob.value(bytes: payload, type: "", prototype: blobPrototype, in: context)
                : try context.makeArrayBuffer(copying: Array(payload))
        } else {
            guard let string = String(data: payload, encoding: .utf8) else {
                throw JSHostException("OperationError", "Received invalid UTF-8 data channel text")
            }
            data = .string(string)
        }
        try events.dispatchMessage("message", on: object, data: data, origin: "")
    }

    func failed(on object: JSObject, events: EventInterfaces) throws {
        try events.dispatch(DOMEvent(type: "error"), on: object)
    }

    func closed(on object: JSObject, events: EventInterfaces) throws {
        guard readyState != .closed else { return }
        readyState = .closed
        try events.dispatch(DOMEvent(type: "close"), on: object)
    }
}

/// WebRTC 1.0 `RTCPeerConnection` host state.
final class ScriptRTCPeerConnection: ScriptEventTarget {
    enum SignalingState: String {
        case stable
        case haveLocalOffer = "have-local-offer"
        case haveRemoteOffer = "have-remote-offer"
        case haveLocalPranswer = "have-local-pranswer"
        case haveRemotePranswer = "have-remote-pranswer"
        case closed
    }

    enum IceGatheringState: String {
        case new
        case gathering
        case complete
    }

    enum IceConnectionState: String {
        case new
        case checking
        case connected
        case completed
        case failed
        case disconnected
        case closed
    }

    enum ConnectionState: String {
        case new
        case connecting
        case connected
        case disconnected
        case failed
        case closed
    }

    private struct OwnedChannel {
        let handle: UUID
        weak var channel: ScriptRTCDataChannel?
        /// The wrapper, while only its listeners may refer to it.
        var retained: JSObject?
    }

    struct StoredDescription {
        let data: ScriptRTCSessionDescription
        let object: JSObject
    }

    struct StoredSCTPTransport {
        let state: ScriptRTCSCTPTransport
        let object: JSObject
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var timers: ScriptTimers?
    weak var wrapperObject: JSObject?
    private weak var events: EventInterfaces?
    private weak var bridge: ScriptBridge?
    private weak var connections: ScriptRTCConnections?
    private let rtpPrototypes: ScriptRTCRtpBindings.Prototypes
    private let trackEvent: ScriptRTCTrackEventArtifacts
    private let sctpTransportPrototype: JSObject
    private let transportPrototypes: ScriptRTCTransportPrototypes

    private(set) var configuration: ScriptRTCConfiguration
    private(set) var certificateObjects: [JSObject]
    private(set) var signalingState: SignalingState = .stable
    private(set) var iceGatheringState: IceGatheringState = .new
    private(set) var iceConnectionState: IceConnectionState = .new
    private(set) var connectionState: ConnectionState = .new
    private(set) var canTrickleIceCandidates: Bool?

    private(set) var currentLocalDescription: StoredDescription?
    private(set) var pendingLocalDescription: StoredDescription?
    private(set) var currentRemoteDescription: StoredDescription?
    private(set) var pendingRemoteDescription: StoredDescription?
    private(set) var sctpTransport: StoredSCTPTransport?
    private(set) var transportObjects: ScriptRTCTransportObjects?

    private var channels: [OwnedChannel] = []
    private let iceInfo = ScriptICEInfo()
    private var selectedCandidatePair: ICECandidatePair? { iceInfo.selected }
    private var remoteCertificates: [Data] = []
    /// These mirror only native `PeerTransport` indications. They are never
    /// derived from RTCPeerConnection's aggregate states.
    private var nativeICETransportState: ScriptRTCIceTransport.State = .new
    private var nativeICEGatheringState: ScriptRTCIceTransport.GatheringState = .new
    private var nativeDTLSTransportState: ScriptRTCDTLSTransport.State = .new
    private var mediaSequenceNumbers: [String: UInt16] = [:]
    let rtpState = ScriptRTCRtpPeerState()
    private let transport: PeerTransport
    private let mediaBridge: ScriptRTCMediaBridge
    private var transportDelivery: (identifier: Int, task: Task<Void, Never>)?
    private var hasDataChannel = false
    private var negotiationNeeded = false
    private var negotiationGeneration: UInt64 = 0
    private var signalingGeneration: UInt64 = 0
    private var iceRestartPending = false
    private var lastCreatedOffer: String?
    private var lastCreatedAnswer: String?
    private weak var negotiationRetainer: TaskRetainer?

    private let sessionID: String
    private let cname = UUID().uuidString.lowercased()
    private var sessionVersion: UInt64 = 1
    private var iceUfrag: String
    private var icePwd: String
    private let fingerprint: String
    /// RFC 8842 identifier for this connection's current DTLS association.
    /// ICE restarts retain it because they do not, on their own, replace DTLS.
    private var tlsID: RTCDTLSTLSID

    var isClosed: Bool { signalingState == .closed }

    var localDescription: StoredDescription? {
        pendingLocalDescription ?? currentLocalDescription
    }

    var remoteDescription: StoredDescription? {
        pendingRemoteDescription ?? currentRemoteDescription
    }

    init(
        configuration: ScriptRTCConfiguration,
        certificates: [JSObject],
        events: EventInterfaces,
        timers: ScriptTimers,
        bridge: ScriptBridge?,
        connections: ScriptRTCConnections,
        rtpPrototypes: ScriptRTCRtpBindings.Prototypes,
        trackEvent: ScriptRTCTrackEventArtifacts,
        sctpTransportPrototype: JSObject,
        transportPrototypes: ScriptRTCTransportPrototypes
    ) throws {
        self.configuration = configuration
        self.certificateObjects = certificates
        self.listeners = events.listeners.forSingleTarget()
        self.timers = timers
        self.events = events
        self.bridge = bridge
        self.connections = connections
        self.rtpPrototypes = rtpPrototypes
        self.trackEvent = trackEvent
        self.sctpTransportPrototype = sctpTransportPrototype
        self.transportPrototypes = transportPrototypes
        self.sessionID = ScriptRTCSDP.randomSessionID()
        self.iceUfrag = ScriptRTCSDP.randomICEUfrag()
        self.icePwd = ScriptRTCSDP.randomICEPwd()
        self.tlsID = try RTCDTLSTLSID(value: ScriptRTCSDP.randomTLSID())
        let identity: RTCDTLSIdentity
        if let certificate = certificates.first?.hostState as? ScriptRTCCertificate {
            identity = certificate.identity
        } else {
            identity = try RTCDTLSIdentity.makeEphemeral()
        }
        self.fingerprint = identity.fingerprint
        self.transport = PeerTransport(identity: identity)
        self.mediaBridge = ScriptRTCMediaBridge(transport: transport)
        self.listeners.didChange = { [weak self] in
            self?.updateTaskRetention()
            self?.updateRetention()
        }
        self.rtpState.onMutation = { [weak self] in
            self?.refreshMediaAndNegotiation()
        }
        self.rtpState.onTrackChanged = { [weak self] in self?.configureMediaTransportIfReady() }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        graph.visit(currentLocalDescription.map { .object($0.object) })
        graph.visit(pendingLocalDescription.map { .object($0.object) })
        graph.visit(currentRemoteDescription.map { .object($0.object) })
        graph.visit(pendingRemoteDescription.map { .object($0.object) })
        if let sctpTransport {
            graph.visit(.object(sctpTransport.object))
            graph.visit(record: sctpTransport.state)
        }
        transportObjects?.visitReferences(&graph)
        certificateObjects.claimStorage()
        for certificate in certificateObjects { graph.visit(.object(certificate)) }
        channels.claimStorage()
        for box in channels { graph.visit(box.retained.map { .object($0) }) }
        graph.visit(record: rtpState)
    }

    func releaseReferences() {
        negotiationRetainer?.setObserved(false)
        listeners.removeAll()
        if let wrapperObject { timers?.cancelTasks(for: wrapperObject) }
        currentLocalDescription = nil
        pendingLocalDescription = nil
        currentRemoteDescription = nil
        pendingRemoteDescription = nil
        sctpTransport = nil
        transportObjects = nil
        certificateObjects.removeAll()
        channels.removeAll()
        mediaBridge.close(rtpState.transceivers)
        discardTransport()
    }

    func setConfiguration(
        _ next: ScriptRTCConfiguration,
        certificates nextCertificates: [JSObject],
        certificatesProvided: Bool
    ) throws {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        guard next.bundlePolicy == configuration.bundlePolicy else {
            throw JSHostException("InvalidModificationError", "Cannot modify bundlePolicy")
        }
        guard next.rtcpMuxPolicy == configuration.rtcpMuxPolicy else {
            throw JSHostException("InvalidModificationError", "Cannot modify rtcpMuxPolicy")
        }
        if certificatesProvided {
            let sameCertificates =
                nextCertificates.count == certificateObjects.count
                && zip(nextCertificates, certificateObjects).allSatisfy { $0 === $1 }
            guard sameCertificates else {
                throw JSHostException("InvalidModificationError", "Cannot modify certificates")
            }
        }
        if next.iceCandidatePoolSize != configuration.iceCandidatePoolSize, localDescription != nil {
            throw JSHostException(
                "InvalidModificationError",
                "Cannot modify iceCandidatePoolSize after setting a local description"
            )
        }
        configuration = next
    }

    func createDataChannel(
        label: String,
        ordered: Bool,
        maxPacketLifeTime: Int?,
        maxRetransmits: Int?,
        protocolName: String,
        negotiated: Bool,
        id: Int?,
        on peerObject: JSObject,
        channelPrototype: JSObject,
        context: JSContext,
        events: EventInterfaces
    ) throws -> JSObject {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        channels.removeAll { $0.channel == nil }
        if negotiated, let id {
            let duplicate = channels.contains { box in
                guard let existing = box.channel else { return false }
                return existing.readyState != .closed && existing.id == id
            }
            if duplicate {
                throw JSHostException("OperationError", "Data channel id \(id) is already in use")
            }
        }
        guard let timers else { throw JSError.host("Context closed") }
        let handle = UUID()
        let channelState = ScriptRTCDataChannel(
            label: label,
            ordered: ordered,
            maxPacketLifeTime: maxPacketLifeTime,
            maxRetransmits: maxRetransmits,
            protocolName: protocolName,
            negotiated: negotiated,
            id: negotiated ? id : nil,
            handle: handle,
            transport: transport,
            events: events,
            timers: timers
        )
        let channelObject = context.makeHostObject(prototype: channelPrototype)
        channelState.wrapperObject = channelObject
        channelObject.hostState = channelState
        own(channelState)
        transport.submit(
            .createChannel(
                handle,
                .init(
                    label: label,
                    ordered: ordered,
                    maxPacketLifeTime: maxPacketLifeTime,
                    maxRetransmits: maxRetransmits,
                    protocolName: protocolName,
                    negotiated: negotiated,
                    id: id
                )
            )
        )

        let firstDataChannel = !hasDataChannel
        hasDataChannel = true
        if !negotiated, firstDataChannel || !negotiationNeeded {
            scheduleNegotiationNeeded(on: peerObject, events: events)
        }
        return channelObject
    }

    func createOffer(
        iceRestart: Bool,
        offerToReceiveAudio: Bool?,
        offerToReceiveVideo: Bool?,
        context: JSContext,
        events: EventInterfaces
    ) throws -> String {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        try applyOfferToReceive(offerToReceiveAudio, kind: "audio", context: context, events: events)
        try applyOfferToReceive(offerToReceiveVideo, kind: "video", context: context, events: events)
        if iceRestart || iceRestartPending {
            iceUfrag = ScriptRTCSDP.randomICEUfrag()
            icePwd = ScriptRTCSDP.randomICEPwd()
            iceRestartPending = false
        }
        sessionVersion += 1
        let sdp = try RTCSDP.serialize(try RTCJSEPNegotiator.makeOffer(configuration: jsepConfiguration()))
        lastCreatedOffer = sdp
        return sdp
    }

    private func applyOfferToReceive(
        _ option: Bool?,
        kind: String,
        context: JSContext,
        events: EventInterfaces
    ) throws {
        guard let option else { return }
        let matching = rtpState.transceivers.filter { !$0.stopped && $0.kind == kind }
        if !option {
            for transceiver in matching {
                switch transceiver.direction {
                case "sendrecv":
                    try transceiver.setDirection("sendonly", notifyPeer: false)
                case "recvonly":
                    try transceiver.setDirection("inactive", notifyPeer: false)
                default:
                    break
                }
            }
            return
        }
        guard !matching.contains(where: { $0.direction == "sendrecv" || $0.direction == "recvonly" })
        else { return }

        _ = try ScriptRTCRtpBindings.makeTransceiver(
            kind: kind,
            localTrack: nil,
            streams: [],
            direction: "recvonly",
            encodings: [],
            peer: rtpState,
            prototypes: rtpPrototypes,
            context: context,
            makeRemoteTrack: { kind in
                guard let kind = ScriptMediaTrack.Kind(rawValue: kind) else { return nil }
                if let bridge { return try ScriptMedia.makeRemoteTrack(kind: kind, in: bridge) }
                return try ScriptMedia.makeRemoteTrack(kind: kind, in: context, events: events)
            }
        )
    }

    func createAnswer() throws -> String {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        guard signalingState == .haveRemoteOffer || signalingState == .haveLocalPranswer else {
            throw JSHostException(
                "InvalidStateError",
                "Cannot create answer in signaling state '\(signalingState.rawValue)'"
            )
        }
        sessionVersion += 1
        guard let remoteSDP = remoteDescription?.data.sdp else {
            throw JSHostException("InvalidStateError", "Remote description is not set")
        }
        let remote = try RTCSDP.parse(remoteSDP)
        if try remoteDTLSAssociationChanged(to: remote) {
            tlsID = try RTCDTLSTLSID(value: ScriptRTCSDP.randomTLSID())
        }
        let answer = try RTCJSEPNegotiator.makeAnswer(
            to: remote,
            configuration: jsepConfiguration(answering: remote)
        )
        let sdp = try RTCSDP.serialize(answer)
        updateNegotiatedTransceivers(from: answer, setsCurrentDirection: false)
        lastCreatedAnswer = sdp
        return sdp
    }

    func setLocalDescription(
        type explicitType: String?,
        sdp explicitSDP: String?,
        on peerObject: JSObject,
        sessionDescriptionPrototype: JSObject,
        context: JSContext,
        events: EventInterfaces
    ) throws {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }

        let resolvedType: String
        let resolvedSDP: String
        if let explicitType {
            try validateLocalDescriptionType(explicitType)
            resolvedType = explicitType
            if explicitType == "rollback" {
                resolvedSDP = ""
            } else if let explicitSDP, !explicitSDP.isEmpty {
                guard (try? RTCSDP.parse(explicitSDP)) != nil else {
                    throw JSHostException("OperationError", "Invalid session description SDP")
                }
                resolvedSDP = explicitSDP
            } else if explicitType == "offer" {
                resolvedSDP =
                    try lastCreatedOffer
                    ?? createOffer(
                        iceRestart: false,
                        offerToReceiveAudio: nil,
                        offerToReceiveVideo: nil,
                        context: context,
                        events: events
                    )
            } else {
                resolvedSDP = try lastCreatedAnswer ?? createAnswer()
            }
        } else {
            // WebRTC 1.0 §4.4.1.6 implicit description creation.
            switch signalingState {
            case .stable, .haveLocalOffer:
                resolvedType = "offer"
                resolvedSDP = try createOffer(
                    iceRestart: false,
                    offerToReceiveAudio: nil,
                    offerToReceiveVideo: nil,
                    context: context,
                    events: events
                )
            case .haveRemoteOffer, .haveLocalPranswer:
                resolvedType = "answer"
                resolvedSDP = try createAnswer()
            case .haveRemotePranswer, .closed:
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot implicitly set local description in signaling state '\(signalingState.rawValue)'"
                )
            }
        }

        let previousState = signalingState
        switch resolvedType {
        case "offer":
            pendingLocalDescription = makeStoredDescription(
                type: "offer",
                sdp: resolvedSDP,
                prototype: sessionDescriptionPrototype,
                context: context
            )
            signalingState = .haveLocalOffer
        case "pranswer":
            pendingLocalDescription = makeStoredDescription(
                type: "pranswer",
                sdp: resolvedSDP,
                prototype: sessionDescriptionPrototype,
                context: context
            )
            signalingState = .haveLocalPranswer
        case "answer":
            currentLocalDescription = makeStoredDescription(
                type: "answer",
                sdp: resolvedSDP,
                prototype: sessionDescriptionPrototype,
                context: context
            )
            pendingLocalDescription = nil
            if let pendingRemote = pendingRemoteDescription {
                currentRemoteDescription = pendingRemote
                pendingRemoteDescription = nil
            }
            signalingState = .stable
            clearNegotiationNeeded()
        case "rollback":
            pendingLocalDescription = nil
            signalingState = .stable
            clearNegotiationNeeded()
        default:
            throw JSError.type("Invalid RTCSdpType")
        }

        let parsedDescription = resolvedType == "rollback" ? nil : try? RTCSDP.parse(resolvedSDP)
        if let description = parsedDescription {
            updateNegotiatedTransceivers(
                from: description,
                setsCurrentDirection: resolvedType == "answer",
                context: context
            )
            ensureSCTPTransport(
                negotiatedBy: description,
                remoteMaxMessageSize: nil,
                isRemoteDescription: false,
                in: context
            )
        }

        updateICEInfo(parsedDescription, local: true, type: resolvedType)
        updateRetention()
        signalingGeneration &+= 1
        let currentGen = signalingGeneration
        if signalingState != previousState {
            try events.dispatch(DOMEvent(type: "signalingstatechange"), on: peerObject)
        }

        if resolvedType == "rollback" {
            transport.submit(.rollback(local: true))
            return
        }
        guard !isClosed, signalingGeneration == currentGen else {
            return
        }
        transport.submit(
            .localDescription(
                sdp: resolvedSDP,
                isOffer: resolvedType == "offer",
                servers: configuration.iceServers.map {
                    .init(urls: $0.urls, username: $0.username, credential: $0.credential)
                },
                relayOnly: configuration.iceTransportPolicy == "relay"
            )
        )
        configureMediaTransportIfReady()
    }

    func setRemoteDescription(
        type: String,
        sdp: String,
        on peerObject: JSObject,
        sessionDescriptionPrototype: JSObject,
        context: JSContext,
        events: EventInterfaces
    ) throws {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        let parsedDescription: RTCSDPDocument?
        if type != "rollback" {
            guard let description = try? RTCSDP.parse(sdp) else {
                throw JSHostException("OperationError", "Invalid session description SDP")
            }
            parsedDescription = description
        } else {
            parsedDescription = nil
        }

        let previousState = signalingState
        switch type {
        case "offer":
            guard signalingState == .stable || signalingState == .haveRemoteOffer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot set remote offer in signaling state '\(signalingState.rawValue)'"
                )
            }
            pendingRemoteDescription = makeStoredDescription(
                type: "offer",
                sdp: sdp,
                prototype: sessionDescriptionPrototype,
                context: context
            )
            signalingState = .haveRemoteOffer
            canTrickleIceCandidates = ScriptRTCSDP.hasTrickleOption(sdp)
        case "pranswer":
            guard signalingState == .haveLocalOffer || signalingState == .haveRemotePranswer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot set remote pranswer in signaling state '\(signalingState.rawValue)'"
                )
            }
            pendingRemoteDescription = makeStoredDescription(
                type: "pranswer",
                sdp: sdp,
                prototype: sessionDescriptionPrototype,
                context: context
            )
            signalingState = .haveRemotePranswer
            canTrickleIceCandidates = ScriptRTCSDP.hasTrickleOption(sdp)
        case "answer":
            guard signalingState == .haveLocalOffer || signalingState == .haveRemotePranswer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot set remote answer in signaling state '\(signalingState.rawValue)'"
                )
            }
            currentRemoteDescription = makeStoredDescription(
                type: "answer",
                sdp: sdp,
                prototype: sessionDescriptionPrototype,
                context: context
            )
            pendingRemoteDescription = nil
            if let pendingLocal = pendingLocalDescription {
                currentLocalDescription = pendingLocal
                pendingLocalDescription = nil
            }
            signalingState = .stable
            clearNegotiationNeeded()
            canTrickleIceCandidates = ScriptRTCSDP.hasTrickleOption(sdp)
        case "rollback":
            guard signalingState == .haveRemoteOffer || signalingState == .haveRemotePranswer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot rollback remote description in signaling state '\(signalingState.rawValue)'"
                )
            }
            pendingRemoteDescription = nil
            signalingState = .stable
            clearNegotiationNeeded()
            if let current = currentRemoteDescription {
                canTrickleIceCandidates = ScriptRTCSDP.hasTrickleOption(current.data.sdp)
            } else {
                canTrickleIceCandidates = nil
            }
        default:
            throw JSError.type("Invalid RTCSdpType")
        }

        if let description = parsedDescription {
            // A remotely offered SCTP association remains part of subsequent
            // offers even when this peer has not created a local channel yet.
            hasDataChannel = hasDataChannel || description.media.contains { $0.kind == .application }
            if type == "offer" || type == "answer" || type == "pranswer" {
                try materializeRemoteReceivers(
                    from: description,
                    isOffer: type == "offer",
                    on: peerObject,
                    in: context,
                    events: events
                )
            }
            updateNegotiatedTransceivers(
                from: description,
                // Remote directions are relative to the other peer. The
                // negotiated local direction is applied once both SDPs exist.
                setsCurrentDirection: false,
                context: context
            )
            ensureSCTPTransport(
                negotiatedBy: description,
                remoteMaxMessageSize: description.media.first(where: {
                    $0.kind == .application && $0.port != 0 && $0.sctpPort != nil
                })?.maxMessageSize,
                isRemoteDescription: true,
                in: context
            )
        }

        updateICEInfo(parsedDescription, local: false, type: type)
        updateRetention()
        if signalingState != previousState {
            try events.dispatch(DOMEvent(type: "signalingstatechange"), on: peerObject)
        }
        if type == "rollback" {
            transport.submit(.rollback(local: false))
        } else {
            transport.submit(.remoteDescription(sdp: sdp, isOffer: type == "offer"))
            configureMediaTransportIfReady()
        }
    }

    private func updateICEInfo(_ document: RTCSDPDocument?, local: Bool, type: String) {
        if type == "rollback" {
            iceInfo.rollback()
            // Only an association from a completed negotiation survives rollback.
            if let sctpTransport {
                let current = currentRemoteDescription.flatMap { try? RTCSDP.parse($0.data.sdp) }
                if let section = current?.media.first(where: { !$0.isRejected && $0.sctpPort != nil }) {
                    sctpTransport.state.updateRemoteMaxMessageSize(section.maxMessageSize)
                } else {
                    sctpTransport.state.closeWithPeerConnection()
                    self.sctpTransport = nil
                }
            }
            return
        }
        guard let document, let description = try? primaryTransport(in: document) else { return }
        let credentials = description.iceCredentials
        var generation = local ? iceInfo.local : iceInfo.remote
        if generation.credentials != credentials {
            iceInfo.beginChange()
            generation = ScriptICEGeneration(credentials: credentials)
            iceInfo.selected = nil
        }
        if type == "answer" { iceInfo.commit() }
        for candidate in description.candidates {
            generation.add(
                ScriptRTCIceCandidate(
                    candidate: "candidate:" + RTCSDP.serialize(candidate),
                    sdpMid: nil,
                    sdpMLineIndex: nil,
                    usernameFragment: credentials?.usernameFragment,
                    relayProtocol: nil,
                    url: nil
                )
            )
        }
        if local { iceInfo.local = generation } else { iceInfo.remote = generation }
        if iceInfo.role == "unknown", type == "answer" || type == "pranswer" {
            iceInfo.role = local ? "controlled" : "controlling"
        }
    }

    func addIceCandidate(
        candidateString: String?,
        sdpMid: String?,
        sdpMLineIndex: Int?,
        usernameFragment: String? = nil
    ) throws {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        guard remoteDescription != nil else {
            throw JSHostException("InvalidStateError", "Remote description is not set")
        }
        guard let candidateString, !candidateString.isEmpty else {
            // Null, omitted, or empty candidate signals end-of-candidates.
            try validateRemoteICEGeneration(usernameFragment)
            transport.submit(.addCandidate(nil, usernameFragment: usernameFragment))
            return
        }
        guard sdpMid != nil || sdpMLineIndex != nil else {
            throw JSError.type("RTCIceCandidateInit requires sdpMid or sdpMLineIndex")
        }
        guard let parsed = ParsedICECandidate.parse(candidateString) else {
            throw JSHostException("OperationError", "Invalid ICE candidate string")
        }
        // Trickle signaling may tag the generation in the candidate line.
        // Keep this transport check separate from the public dictionary fields.
        let effectiveUsernameFragment = parsed.usernameFragment ?? usernameFragment
        try validateRemoteICEGeneration(effectiveUsernameFragment)
        iceInfo.remote.add(
            ScriptRTCIceCandidate(
                candidate: candidateString,
                sdpMid: sdpMid,
                sdpMLineIndex: sdpMLineIndex,
                usernameFragment: effectiveUsernameFragment ?? iceInfo.remote.credentials?.usernameFragment,
                relayProtocol: nil,
                url: nil
            )
        )
        transport.submit(.addCandidate(candidateString, usernameFragment: effectiveUsernameFragment))
    }

    private func validateRemoteICEGeneration(_ usernameFragment: String?) throws {
        guard let usernameFragment else { return }
        guard remoteICECredentials().contains(where: { $0.usernameFragment == usernameFragment }) else {
            throw JSHostException(
                "OperationError",
                "ICE candidate username fragment does not match a remote ICE generation"
            )
        }
    }

    /// Both pending and current descriptions can represent live remote ICE
    /// generations while an offer is being negotiated. A trickle candidate
    /// carrying a ufrag must identify one of them; untagged legacy candidates
    /// use the most recent generation in `PeerSession`.
    private func remoteICECredentials() -> [ICECredentials] {
        [pendingRemoteDescription, currentRemoteDescription].compactMap { stored in
            guard let stored, let document = try? RTCSDP.parse(stored.data.sdp) else { return nil }
            guard let transport = try? primaryTransport(in: document) else { return nil }
            return transport.iceCredentials
        }
    }

    func restartIce(on peerObject: JSObject, events: EventInterfaces) {
        guard !isClosed else { return }
        iceRestartPending = true
        scheduleNegotiationNeeded(on: peerObject, events: events)
    }

    func requestNegotiation(on peerObject: JSObject, events: EventInterfaces) {
        guard !isClosed else { return }
        scheduleNegotiationNeeded(on: peerObject, events: events)
    }

    private func scheduleNegotiationAfterRTPMutation() {
        guard let wrapperObject, let events else { return }
        requestNegotiation(on: wrapperObject, events: events)
    }

    private func refreshMediaAndNegotiation() {
        configureMediaTransportIfReady()
        scheduleNegotiationAfterRTPMutation()
    }

    func close() {
        guard !isClosed else { return }
        signalingGeneration &+= 1
        signalingState = .closed
        iceConnectionState = .closed
        connectionState = .closed
        clearNegotiationNeeded()
        iceRestartPending = false
        if let wrapperObject { timers?.cancelTasks(for: wrapperObject) }
        let owned = channels
        channels.removeAll()
        mediaBridge.close(rtpState.transceivers)
        // Closing a peer connection stops every still-live transceiver. The
        // wrappers remain observable through getTransceivers(), but their
        // direction and current direction are inactive from this point.
        for transceiver in rtpState.transceivers { transceiver.stop() }
        for box in owned { box.channel?.closeFromPeerConnection() }
        sctpTransport?.state.closeWithPeerConnection()
        transportObjects?.closeWithPeerConnection()
        discardTransport()
    }

    /// The event task captures the transport stream, decoder routing and
    /// inbox closure. It never captures a JavaScript object or this peer.
    func attachTransportDelivery(
        identifier: Int,
        _ deliver: @escaping @Sendable (PeerTransport.Event) -> Void
    ) {
        guard transportDelivery == nil else { return }
        let stream = transport.events
        let receiveFrame = mediaBridge.receiveFrame
        let requestKeyFrame = mediaBridge.requestKeyFrame
        let task = Task {
            for await event in stream {
                guard !Task.isCancelled else { return }
                // Do not schedule a document task for each packet or
                // diagnostic. Only picture loss needs action on RTCP here.
                switch event {
                case .mediaFrame(let mid, let frame):
                    receiveFrame(mid, frame)
                case .rtcp(let mid, let packets):
                    if packets.contains(where: { if case .pictureLossIndication = $0 { true } else { false } }
                    ) {
                        requestKeyFrame(mid)
                    }
                case .mediaError, .error:
                    // Typed state events carry the observable changes.
                    break
                default:
                    deliver(event)
                }
            }
        }
        transportDelivery = (identifier, task)
    }

    func discardTransport() {
        if let delivery = transportDelivery {
            delivery.task.cancel()
            transportDelivery = nil
            connections?.unregister(identifier: delivery.identifier)
        }
        transport.close()
    }

    func deliverTransportEvent(
        _ event: PeerTransport.Event,
        on peerObject: JSObject,
        in context: JSContext,
        events: EventInterfaces,
        artifacts: ScriptRTCConnections.Artifacts
    ) throws {
        guard !isClosed else { return }
        switch event {
        case .gathering:
            nativeICEGatheringState = .gathering
            if let transportObjects {
                try transportObjects.iceState.update(
                    gatheringState: .gathering,
                    on: transportObjects.iceObject,
                    events: events
                )
            }
            guard iceGatheringState != .gathering else { return }
            iceGatheringState = .gathering
            try events.dispatch(DOMEvent(type: "icegatheringstatechange"), on: peerObject)

        case .candidate(let value, let mid, let index, let usernameFragment):
            let candidate = context.makeHostObject(prototype: artifacts.iceCandidatePrototype)
            let signaled = ScriptRTCIceCandidate(
                candidate: value,
                sdpMid: mid,
                sdpMLineIndex: index,
                usernameFragment: usernameFragment,
                relayProtocol: nil,
                url: nil
            )
            iceInfo.local.add(signaled)
            candidate.hostState = signaled
            try events.dispatch(
                DOMEvent(type: "icecandidate"),
                on: peerObject,
                prototype: artifacts.iceEventPrototype
            ) { eventObject in
                artifacts.iceCandidateSlot[eventObject] = .object(candidate)
                artifacts.iceURLSlot[eventObject] = .null
            }

        case .gatheringComplete:
            nativeICEGatheringState = .complete
            if let transportObjects {
                try transportObjects.iceState.update(
                    gatheringState: .complete,
                    on: transportObjects.iceObject,
                    events: events
                )
            }
            guard iceGatheringState != .complete else { return }
            iceGatheringState = .complete
            try events.dispatch(DOMEvent(type: "icegatheringstatechange"), on: peerObject)
            try events.dispatch(
                DOMEvent(type: "icecandidate"),
                on: peerObject,
                prototype: artifacts.iceEventPrototype
            ) { eventObject in
                artifacts.iceCandidateSlot[eventObject] = .null
                artifacts.iceURLSlot[eventObject] = .null
            }

        case .candidateError(let url, let code, let message):
            try events.dispatch(
                DOMEvent(type: "icecandidateerror"),
                on: peerObject,
                prototype: artifacts.iceErrorEventPrototype
            ) { eventObject in
                artifacts.iceErrorAddressSlot[eventObject] = .null
                artifacts.iceErrorPortSlot[eventObject] = .null
                artifacts.iceErrorURLSlot[eventObject] = .string(url)
                artifacts.iceErrorCodeSlot[eventObject] = .number(Double(code))
                artifacts.iceErrorTextSlot[eventObject] = .string(message)
            }

        case .iceState(let state):
            let transportState = ScriptRTCIceTransport.State(state)
            nativeICETransportState = transportState
            if let transportObjects {
                try transportObjects.iceState.update(
                    state: transportState,
                    on: transportObjects.iceObject,
                    events: events
                )
            }
            let next = Self.iceState(from: state)
            guard iceConnectionState != next else { return }
            iceConnectionState = next
            try events.dispatch(DOMEvent(type: "iceconnectionstatechange"), on: peerObject)

        case .remoteCertificates(let certificates):
            remoteCertificates = certificates
            transportObjects?.dtlsState.certificates = certificates

        case .dtlsState(let state):
            let transportState = ScriptRTCDTLSTransport.State(state)
            nativeDTLSTransportState = transportState
            if let transportObjects {
                try transportObjects.dtlsState.update(
                    state: transportState,
                    on: transportObjects.dtlsObject,
                    events: events
                )
            }

        case .connectionState(let state):
            let next = Self.connectionState(from: state)
            guard connectionState != next else { return }
            connectionState = next
            try events.dispatch(DOMEvent(type: "connectionstatechange"), on: peerObject)

        case .sctpState(let state):
            guard let sctpTransport else { return }
            switch state {
            case .connecting:
                // `RTCSctpTransport` is created with this initial state.
                break
            case .connected(let maxChannels):
                // This comes from SCTP's negotiated INIT/INIT_ACK stream
                // capacities, not the aggregate peer connection state.
                try sctpTransport.state.connected(
                    maxChannels: maxChannels,
                    on: sctpTransport.object,
                    events: events
                )
            case .closed:
                try sctpTransport.state.closed(on: sctpTransport.object, events: events)
            }

        case .selectedPair(let pair):
            guard iceInfo.selected != pair else { return }
            iceInfo.selected = pair
            if let transportObjects {
                try events.dispatch(
                    DOMEvent(type: "selectedcandidatepairchange"),
                    on: transportObjects.iceObject
                )
            }

        case .incomingChannel(let handle, let definition):
            guard channel(for: handle) == nil, let timers else { return }
            let state = ScriptRTCDataChannel(
                label: definition.label,
                ordered: definition.ordered,
                maxPacketLifeTime: definition.maxPacketLifeTime,
                maxRetransmits: definition.maxRetransmits,
                protocolName: definition.protocolName,
                negotiated: definition.negotiated,
                id: definition.id,
                handle: handle,
                transport: transport,
                events: events,
                timers: timers
            )
            let channel = context.makeHostObject(prototype: artifacts.dataChannelPrototype)
            state.wrapperObject = channel
            channel.hostState = state
            own(state)
            try events.dispatch(
                DOMEvent(type: "datachannel"),
                on: peerObject,
                prototype: artifacts.dataChannelEventPrototype
            ) { eventObject in
                artifacts.dataChannelEventSlot[eventObject] = .object(channel)
            }

        case .channelOpen(let handle, let id):
            if let channel = channel(for: handle), let object = channel.wrapperObject {
                try channel.opened(id: id, on: object, events: events)
            }

        case .message(let handle, let data, let binary):
            if let channel = channel(for: handle), let object = channel.wrapperObject {
                try channel.deliverMessage(
                    data,
                    binary: binary,
                    on: object,
                    in: context,
                    events: events,
                    blobPrototype: artifacts.blobPrototype
                )
            }

        case .bufferedAmountDrained(let handle, let bytes):
            if let channel = channel(for: handle), let object = channel.wrapperObject {
                try channel.drain(bytes, on: object, events: events)
            }

        case .channelError(let handle, _):
            if let channel = channel(for: handle), let object = channel.wrapperObject {
                try channel.failed(on: object, events: events)
            }

        case .channelClosed(let handle):
            if let channel = channel(for: handle), let object = channel.wrapperObject {
                try channel.closed(on: object, events: events)
            }

        case .mediaState(let mid, let state):
            mediaBridge.transportStateChanged(mid: mid, state: state)

        case .mediaFrame, .rtcp, .mediaError, .error:
            break  // Handled by the transport task.
        }
    }

    private func own(_ channel: ScriptRTCDataChannel) {
        channels.append(OwnedChannel(handle: channel.handle, channel: channel))
        channel.observationDidChange = { [weak self] in self?.updateRetention() }
    }

    /// Keeps this connection and its observed channels reachable while the
    /// transport can deliver an event that one of their listeners receives.
    private func updateRetention() {
        for index in channels.indices {
            let channel = channels[index].channel
            channels[index].retained = channel?.isObserved == true ? channel?.wrapperObject : nil
        }
        guard let transportDelivery else { return }
        let isObserved =
            listeners.hasAny || channels.contains { $0.retained != nil }
            || sctpTransport?.state.listeners.hasAny == true || transportObjects?.isObserved == true
        // The transport starts with the first description.
        let isActive = !isClosed && (localDescription != nil || remoteDescription != nil)
        connections?.setRetained(isActive && isObserved, identifier: transportDelivery.identifier)
    }

    private func channel(for handle: UUID) -> ScriptRTCDataChannel? {
        channels.removeAll { $0.channel == nil }
        return channels.first { $0.handle == handle }?.channel
    }

    func statsReport(in context: JSContext) throws -> ScriptRTCStatsReport {
        // A newly constructed peer has no underlying transport yet. Match the
        // empty report WebRTC exposes before a description creates one.
        guard localDescription != nil || remoteDescription != nil || selectedCandidatePair != nil else {
            return ScriptRTCStatsReport()
        }
        var entries: [(key: String, value: JSValue)] = []
        let transport = try context.makeObject()
        transport["id"] = .string("transport")
        transport["type"] = .string("transport")
        transport["iceState"] = .string(iceConnectionState.rawValue)
        transport["dtlsState"] = .string(connectionState.rawValue)
        if let selectedCandidatePair {
            transport["selectedCandidatePairId"] = .string("candidate-pair")
            let pair = try context.makeObject()
            pair["id"] = .string("candidate-pair")
            pair["type"] = .string("candidate-pair")
            pair["state"] = .string(connectionState == .connected ? "succeeded" : "in-progress")
            pair["localCandidateId"] = .string("local-candidate")
            pair["remoteCandidateId"] = .string("remote-candidate")
            entries.append(("candidate-pair", .object(pair)))

            let local = try context.makeObject()
            local["id"] = .string("local-candidate")
            local["type"] = .string("local-candidate")
            local["candidateType"] = .string(selectedCandidatePair.local.type.rawValue)
            local["protocol"] = .string(selectedCandidatePair.local.transport.rawValue)
            local["port"] = .number(Double(selectedCandidatePair.local.endpoint.port))
            entries.append(("local-candidate", .object(local)))

            let remote = try context.makeObject()
            remote["id"] = .string("remote-candidate")
            remote["type"] = .string("remote-candidate")
            remote["candidateType"] = .string(selectedCandidatePair.remote.type.rawValue)
            remote["protocol"] = .string(selectedCandidatePair.remote.transport.rawValue)
            remote["port"] = .number(Double(selectedCandidatePair.remote.endpoint.port))
            entries.append(("remote-candidate", .object(remote)))
        }
        entries.append(("transport", .object(transport)))
        for (index, channel) in channels.enumerated() {
            guard let channel = channel.channel else { continue }
            let entry = try context.makeObject()
            let identifier = "data-channel-\(index)"
            entry["id"] = .string(identifier)
            entry["type"] = .string("data-channel")
            entry["label"] = .string(channel.label)
            entry["protocol"] = .string(channel.protocolName)
            entry["state"] = .string(channel.readyState.rawValue)
            entry["dataChannelIdentifier"] = channel.id.map { .number(Double($0)) } ?? .null
            entry["bufferedAmount"] = .number(channel.bufferedAmount)
            entries.append((identifier, .object(entry)))
        }
        entries.append(contentsOf: try audioInboundStatistics(in: context))
        entries.append(contentsOf: try videoStatistics(in: context))
        return ScriptRTCStatsReport(entries: entries)
    }

    private static func iceState(from state: ICEConnectionState) -> IceConnectionState {
        switch state {
        case .new: .new
        case .checking: .checking
        case .connected: .connected
        case .completed: .completed
        case .failed: .failed
        case .disconnected: .disconnected
        case .closed: .closed
        }
    }

    private static func connectionState(from state: PeerTransport.State) -> ConnectionState {
        switch state {
        case .new: .new
        case .connecting: .connecting
        case .connected: .connected
        case .disconnected: .disconnected
        case .failed: .failed
        case .closed: .closed
        }
    }

    private func jsepConfiguration(answering offer: RTCSDPDocument? = nil) throws -> RTCJSEPConfiguration {
        guard let numericSessionID = UInt64(sessionID) else {
            throw JSHostException("OperationError", "Invalid WebRTC session identifier")
        }
        let fingerprint = try RTCDTLSFingerprint(value: fingerprint)
        // SCTP shares the m-line index and MID namespace with RTP, but has no
        // transceiver. Keep its negotiated position when new tracks are added.
        let previous = offer ?? localDescription.flatMap { try? RTCSDP.parse($0.data.sdp) }
        let sections = previous?.media ?? []
        let data = sections.first { $0.kind == .application }
        var reserved = Set(sections.compactMap(\.mid))
        reserved.formUnion(rtpState.transceivers.compactMap(\.mid))
        var next = 0
        func allocateMID() -> String {
            while !reserved.insert(String(next)).inserted { next += 1 }
            defer { next += 1 }
            return String(next)
        }
        var media: [RTCJSEPMedia] = []
        for transceiver in rtpState.transceivers {
            let kind: RTCSDPMediaKind = transceiver.kind == "audio" ? .audio : .video
            let direction = RTCSDPDirection(rawValue: transceiver.direction) ?? .inactive
            let codecs = rtpCodecs(for: kind, preferences: transceiver.preferredCodecs)
            let streamIDs = transceiver.sender.streamObjects.compactMap { stream -> RTCSDPStreamID? in
                guard let state = stream.hostState as? ScriptMediaStream else { return nil }
                let trackID = (transceiver.sender.trackObject?.hostState as? ScriptMediaTrack)?.id
                return RTCSDPStreamID(streamID: state.id, trackID: trackID)
            }
            media.append(
                RTCJSEPMedia(
                    kind: kind,
                    mid: transceiver.mid ?? allocateMID(),
                    direction: direction,
                    codecs: codecs,
                    streamIDs: streamIDs,
                    localSSRC: transceiver.localSSRC == 0 ? nil : transceiver.localSSRC,
                    cname: cname
                )
            )
        }
        if hasDataChannel {
            media.append(.dataChannel(mid: data?.mid ?? allocateMID()))
        }
        if offer == nil, !sections.isEmpty {
            var order: [String: Int] = [:]
            for (index, section) in sections.enumerated() {
                if let mid = section.mid { order[mid] = index }
            }
            // Stable sorting keeps newly created transceivers in creation order.
            media.sort { (order[$0.mid] ?? sections.count) < (order[$1.mid] ?? sections.count) }
        }
        return RTCJSEPConfiguration(
            origin: RTCSDPOrigin(sessionID: numericSessionID, sessionVersion: sessionVersion),
            iceCredentials: ICECredentials(usernameFragment: iceUfrag, password: icePwd),
            fingerprint: fingerprint,
            tlsID: tlsID,
            media: media,
            bundle: configuration.bundlePolicy != "max-compat"
        )
    }

    /// A new remote certificate or tls-id cannot describe the association
    /// authenticated by the stable remote description. Rotate before creating
    /// the answer so its SDP accurately commits to a new local association.
    private func remoteDTLSAssociationChanged(to next: RTCSDPDocument) throws -> Bool {
        guard let previousSDP = currentRemoteDescription?.data.sdp else { return false }
        let previous = try RTCSDP.parse(previousSDP)
        let previousTransport = try primaryTransport(in: previous)
        let nextTransport = try primaryTransport(in: next)
        return previousTransport.tlsID != nextTransport.tlsID
            || previousTransport.fingerprints != nextTransport.fingerprints
    }

    private func primaryTransport(in document: RTCSDPDocument) throws -> RTCSDPTransportDescription {
        if let section = document.media.first(where: { !$0.isRejected }) {
            return try RTCSDP.effectiveTransport(for: section, in: document)
        }
        return document.transport
    }

    private func rtpCodecs(
        for kind: RTCSDPMediaKind,
        preferences: [ScriptRTCRtpCodecCapability]?
    ) -> [RTCSDPCodec] {
        let implemented = RTPCodec.supported(for: kind)
        guard let supported = ScriptRTCRtpCodecCapability.capabilities(for: kind.token) else {
            return []
        }
        return (preferences ?? supported).compactMap { preference in
            // Use the registered encoding name on the wire. The transport's
            // normalized MIME type is only a case-insensitive lookup key.
            guard
                let capability = supported.first(where: {
                    $0.matches(
                        mimeType: preference.mimeType,
                        clockRate: preference.clockRate,
                        channels: preference.channels,
                        sdpFmtpLine: preference.sdpFmtpLine
                    )
                }),
                let codec = implemented.first(where: {
                    $0.mimeType == capability.mimeType.lowercased() && $0.clockRate == capability.clockRate
                        && $0.channels == capability.channels
                }), let name = capability.mimeType.split(separator: "/", maxSplits: 1).last
            else { return nil }
            return RTCSDPCodec(
                payloadType: codec.payloadType,
                name: String(name),
                clockRate: codec.clockRate,
                channels: codec.channels,
                formatParameters: capability.sdpFmtpLine,
                feedback: kind == .video
                    ? [.init(type: "nack", parameter: "pli")] : []
            )
        }
    }

    private func configureMediaTransportIfReady() {
        guard signalingState == .stable,
            let localSDP = currentLocalDescription?.data.sdp,
            let remoteSDP = currentRemoteDescription?.data.sdp,
            let local = try? RTCSDP.parse(localSDP),
            let remote = try? RTCSDP.parse(remoteSDP)
        else { return }

        var media: [PeerTransport.Media] = []
        for transceiver in rtpState.transceivers {
            guard !transceiver.stopped else {
                if let mid = transceiver.mid {
                    mediaBridge.remove(mid: mid, sender: transceiver.sender, receiver: transceiver.receiver)
                }
                continue
            }
            guard let mid = transceiver.mid else { continue }
            guard let localSection = local.media.first(where: { $0.mid == mid }),
                let remoteSection = remote.media.first(where: { $0.mid == mid })
            else {
                mediaBridge.remove(mid: mid, sender: transceiver.sender, receiver: transceiver.receiver)
                continue
            }
            guard localSection.port != 0, remoteSection.port != 0 else {
                transceiver.updateNegotiated(mid: mid, currentDirection: "inactive")
                mediaBridge.remove(mid: mid, sender: transceiver.sender, receiver: transceiver.receiver)
                continue
            }
            let formats = RTCJSEPNegotiator.rtpCodecs(
                local: localSection,
                remote: remoteSection,
                localIsAnswer: currentLocalDescription?.data.type == "answer"
            )
            let codecs = formats.negotiated
            let direction = ScriptRTCNegotiatedMediaDirection(
                local: localSection.direction,
                remote: remoteSection.direction,
                codecs: codecs
            )
            transceiver.updateNegotiated(mid: mid, currentDirection: direction.currentDirection)
            guard
                direction.sends || direction.receives,
                let codec = codecs.first(where: \.canEncode) ?? codecs.first
            else {
                mediaBridge.remove(mid: mid, sender: transceiver.sender, receiver: transceiver.receiver)
                continue
            }
            let remoteSSRC = remoteSection.ssrcAttributes.first?.ssrc
            transceiver.configureVideoStatistics(sending: direction.sends, remoteSSRC: remoteSSRC)
            let sequence = mediaSequenceNumbers[mid] ?? UInt16.random(in: .min ... .max)
            mediaSequenceNumbers[mid] = sequence
            var configuration = PeerTransport.Media(
                section: .init(
                    mid: mid,
                    mediaType: transceiver.kind == "audio" ? .audio : .video,
                    codecs: formats.payloads,
                    rtcpMux: localSection.rtcpMux && remoteSection.rtcpMux,
                    localSSRC: transceiver.localSSRC,
                    remoteSSRC: remoteSSRC
                ),
                codec: codec,
                initialSequenceNumber: sequence
            )
            configuration.outboundVideo = direction.sends ? transceiver.outboundVideo?.traffic : nil
            configuration.inboundVideo = direction.receives ? transceiver.inboundVideo?.traffic : nil
            media.append(configuration)
            mediaBridge.configure(
                mid: mid,
                codec: codec,
                localSSRC: transceiver.localSSRC,
                remoteSSRC: remoteSSRC,
                sender: transceiver.sender,
                receiver: transceiver.receiver,
                sends: direction.sends,
                receives: direction.receives
            )
        }
        transport.submit(.configureMedia(media))
    }

    private func updateNegotiatedTransceivers(
        from document: RTCSDPDocument,
        setsCurrentDirection: Bool,
        context: JSContext? = nil
    ) {
        var available = rtpState.transceivers
        for section in document.media where section.kind == .audio || section.kind == .video {
            let kind = section.kind == .audio ? "audio" : "video"
            let index =
                section.mid.flatMap { mid in
                    available.firstIndex { $0.mid == mid }
                } ?? available.firstIndex { $0.kind == kind }
            guard let index else { continue }
            let transceiver = available.remove(at: index)
            if let context, let events, !section.isRejected {
                let dtls = ensureTransportObjects(in: context, events: events).dtlsObject
                transceiver.sender.dtlsTransport = dtls
                transceiver.receiver.dtlsTransport = dtls
            }
            transceiver.updateNegotiated(
                mid: section.mid,
                currentDirection: setsCurrentDirection
                    ? section.direction.rawValue
                    : transceiver.currentDirection
            )
        }
    }

    private func ensureSCTPTransport(
        negotiatedBy description: RTCSDPDocument,
        remoteMaxMessageSize: UInt64?,
        isRemoteDescription: Bool,
        in context: JSContext
    ) {
        guard
            description.media.contains(where: {
                $0.kind == .application && $0.port != 0 && $0.sctpPort != nil
            }), let events
        else { return }
        if let sctpTransport {
            if isRemoteDescription {
                sctpTransport.state.updateRemoteMaxMessageSize(remoteMaxMessageSize)
            }
            return
        }
        let transportObjects = ensureTransportObjects(in: context, events: events)
        let state = ScriptRTCSCTPTransport(
            remoteMaxMessageSize: remoteMaxMessageSize,
            dtlsTransportObject: transportObjects.dtlsObject,
            events: events
        )
        let object = context.makeHostObject(prototype: sctpTransportPrototype)
        state.wrapperObject = object
        object.hostState = state
        state.listeners.didChange = { [weak self] in self?.updateRetention() }
        sctpTransport = .init(state: state, object: object)
    }

    private func ensureTransportObjects(
        in context: JSContext,
        events: EventInterfaces
    ) -> ScriptRTCTransportObjects {
        if let transportObjects { return transportObjects }
        let created = ScriptRTCTransportBindings.makeObjects(
            info: iceInfo,
            prototypes: transportPrototypes,
            iceState: nativeICETransportState,
            gatheringState: nativeICEGatheringState,
            dtlsState: nativeDTLSTransportState,
            in: context,
            events: events
        )
        created.dtlsState.certificates = remoteCertificates
        created.iceState.listeners.didChange = { [weak self] in self?.updateRetention() }
        created.dtlsState.listeners.didChange = { [weak self] in self?.updateRetention() }
        transportObjects = created
        return created
    }

    /// Applies the receiver side of a remote offer before answer generation.
    /// These objects are realm-local, while the later media pipeline exchanges
    /// only Sendable encoded frames with `PeerTransport`.
    private func materializeRemoteReceivers(
        from description: RTCSDPDocument,
        isOffer: Bool,
        on peerObject: JSObject,
        in context: JSContext,
        events: EventInterfaces
    ) throws {
        var streamsByID: [String: JSObject] = [:]
        for transceiver in rtpState.transceivers {
            for object in transceiver.receiver.streamObjects {
                if let stream = object.hostState as? ScriptMediaStream { streamsByID[stream.id] = object }
            }
        }
        // Associate every track first. The first track event must already
        // expose all tracks from this description with the same MSID.
        typealias StreamMutation = (stream: JSObject, track: JSObject)
        var additions: [StreamMutation] = []
        var removals: [StreamMutation] = []
        var pending: [(receiver: JSObject, track: JSObject, streams: [JSObject], transceiver: JSObject)] = []

        func updateStreams(
            for receiver: ScriptRTCRtpReceiver,
            track: JSObject,
            desired: [JSObject]
        ) {
            let previous = receiver.streamObjects
            for object in previous where !desired.contains(where: { $0 === object }) {
                guard let stream = object.hostState as? ScriptMediaStream, stream.contains(track) else {
                    continue
                }
                stream.remove(track)
                removals.append((object, track))
            }
            for object in desired where !previous.contains(where: { $0 === object }) {
                guard let stream = object.hostState as? ScriptMediaStream, !stream.contains(track) else {
                    continue
                }
                stream.add(track)
                additions.append((object, track))
            }
            receiver.setStreams(desired)
        }
        for section in description.media {
            let kind: String
            switch section.kind {
            case .audio: kind = "audio"
            case .video: kind = "video"
            case .application, .unknown: continue
            }
            guard let mid = section.mid else { continue }
            let associated = rtpState.transceivers.first { $0.mid == mid }
            guard section.port != 0,
                section.direction == .sendOnly || section.direction == .sendRecv
            else {
                if let associated, let track = associated.receiver.trackObject {
                    updateStreams(for: associated.receiver, track: track, desired: [])
                }
                associated?.receiver.receivingRemoteTrack = false
                continue
            }

            let transceiver: ScriptRTCRtpTransceiver
            let transceiverObject: JSObject
            if let existing = associated
                ?? rtpState.transceivers.first(where: {
                    isOffer && $0.mid == nil && $0.kind == kind && !$0.stopped
                }), let object = existing.wrapperObject
            {
                guard !existing.stopped, existing.kind == kind else { continue }
                transceiver = existing
                transceiverObject = object
            } else {
                guard isOffer else { continue }
                transceiverObject = try ScriptRTCRtpBindings.makeTransceiver(
                    kind: kind,
                    localTrack: nil,
                    streams: [],
                    direction: "recvonly",
                    encodings: [],
                    peer: rtpState,
                    prototypes: rtpPrototypes,
                    context: context,
                    makeRemoteTrack: { kind in
                        guard let kind = ScriptMediaTrack.Kind(rawValue: kind) else { return nil }
                        guard let bridge else { return nil }
                        return try ScriptMedia.makeRemoteTrack(kind: kind, in: bridge)
                    }
                )
                guard let state = transceiverObject.hostState as? ScriptRTCRtpTransceiver else {
                    throw JSError.host("Remote RTCRtpTransceiver was not installed")
                }
                transceiver = state
            }
            transceiver.updateNegotiated(mid: mid, currentDirection: transceiver.currentDirection)
            guard let track = transceiver.receiver.trackObject,
                let receiver = transceiver.receiver.wrapperObject
            else { continue }
            var streams: [JSObject] = []
            for id in section.streamIDs.map(\.streamID) where id != "-" {
                if let object = streamsByID[id] {
                    if !streams.contains(where: { $0 === object }) { streams.append(object) }
                } else {
                    let object = try ScriptMedia.makeStream(
                        id: id,
                        tracks: [],
                        in: context,
                        events: events
                    )
                    streamsByID[id] = object
                    streams.append(object)
                }
            }
            let previousAdditions = additions.count
            updateStreams(for: transceiver.receiver, track: track, desired: streams)
            // A new stream association also fires track on an active receiver.
            guard !transceiver.receiver.receivingRemoteTrack || additions.count > previousAdditions else {
                continue
            }
            transceiver.receiver.receivingRemoteTrack = true
            pending.append((receiver, track, streams, transceiverObject))
        }
        for (type, changes) in [("removetrack", removals), ("addtrack", additions)] {
            for (stream, track) in changes {
                try ScriptMedia.dispatchStreamTrackEvent(
                    type,
                    track: track,
                    on: stream,
                    events: events,
                    in: context
                )
            }
        }
        for (receiver, track, streams, transceiverObject) in pending {
            try events.dispatch(
                DOMEvent(type: "track"),
                on: peerObject,
                prototype: trackEvent.prototype
            ) { eventObject in
                trackEvent.receiverSlot[eventObject] = .object(receiver)
                trackEvent.trackSlot[eventObject] = .object(track)
                trackEvent.streamsSlot[eventObject] = try context.makeArray(streams.map(JSValue.object))
                trackEvent.transceiverSlot[eventObject] = .object(transceiverObject)
            }
        }
    }

    private func validateLocalDescriptionType(_ type: String) throws {
        switch type {
        case "offer":
            guard signalingState == .stable || signalingState == .haveLocalOffer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot set local offer in signaling state '\(signalingState.rawValue)'"
                )
            }
        case "pranswer":
            guard signalingState == .haveRemoteOffer || signalingState == .haveLocalPranswer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot set local pranswer in signaling state '\(signalingState.rawValue)'"
                )
            }
        case "answer":
            guard signalingState == .haveRemoteOffer || signalingState == .haveLocalPranswer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot set local answer in signaling state '\(signalingState.rawValue)'"
                )
            }
        case "rollback":
            guard signalingState == .haveLocalOffer || signalingState == .haveLocalPranswer else {
                throw JSHostException(
                    "InvalidStateError",
                    "Cannot rollback local description in signaling state '\(signalingState.rawValue)'"
                )
            }
        default:
            throw JSError.type("Invalid RTCSdpType")
        }
    }

    private func updateTaskRetention() {
        negotiationRetainer?.setObserved(listeners.observes("negotiationneeded"))
    }

    private func clearNegotiationNeeded() {
        negotiationNeeded = false
        negotiationGeneration &+= 1
        negotiationRetainer?.setObserved(false)
    }

    private func makeStoredDescription(
        type: String,
        sdp: String,
        prototype: JSObject,
        context: JSContext
    ) -> StoredDescription {
        let data = ScriptRTCSessionDescription(type: type, sdp: sdp)
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = data
        return StoredDescription(data: data, object: object)
    }

    private func scheduleNegotiationNeeded(on peerObject: JSObject, events: EventInterfaces) {
        guard !isClosed, signalingState == .stable, !negotiationNeeded, let timers else { return }
        negotiationNeeded = true
        negotiationGeneration &+= 1
        let generation = negotiationGeneration
        negotiationRetainer?.setObserved(false)
        let retainer = TaskRetainer(peerObject, observed: listeners.observes("negotiationneeded"))
        negotiationRetainer = retainer
        timers.queueTask(for: peerObject) { [weak self, weak events, weak peerObject] _ in
            withExtendedLifetime(retainer) {}
            guard let self, let events, let peerObject, !self.isClosed,
                self.negotiationGeneration == generation, self.negotiationNeeded
            else { return }
            guard self.signalingState == .stable else {
                self.clearNegotiationNeeded()
                return
            }
            try events.dispatch(DOMEvent(type: "negotiationneeded"), on: peerObject)
        }
    }

}

/// RFC 7064 / RFC 7065 ICE server URL validation for `RTCIceServer.urls`.
enum ScriptRTCIceURLValidator {
    enum Scheme: String {
        case stun
        case stuns
        case turn
        case turns

        var requiresCredentials: Bool { self == .turn || self == .turns }
    }

    static func validate(_ raw: String) throws -> Scheme {
        guard !raw.isEmpty,
            !raw.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7F }),
            !raw.contains("#"),
            let colon = raw.firstIndex(of: ":")
        else {
            throw JSHostException("SyntaxError", "Invalid ICE server URL")
        }
        let schemeString = raw[..<colon].lowercased()
        guard let scheme = Scheme(rawValue: schemeString) else {
            throw JSHostException("SyntaxError", "Unsupported ICE server URL scheme")
        }
        let remainder = raw[raw.index(after: colon)...]
        guard !remainder.isEmpty, !remainder.hasPrefix("/") else {
            throw JSHostException("SyntaxError", "Invalid ICE server URL")
        }

        let authority: Substring
        if let queryIndex = remainder.firstIndex(of: "?") {
            guard scheme.requiresCredentials else {
                throw JSHostException("SyntaxError", "STUN URL must not include a query component")
            }
            let query = remainder[remainder.index(after: queryIndex)...]
            guard validateTURNQuery(query) else {
                throw JSHostException("SyntaxError", "Invalid TURN URL query")
            }
            authority = remainder[..<queryIndex]
        } else {
            authority = remainder
        }

        guard validateHostPort(authority) else {
            throw JSHostException("SyntaxError", "Invalid ICE server host or port")
        }
        return scheme
    }

    private static func validateTURNQuery(_ query: Substring) -> Bool {
        guard !query.isEmpty else { return false }
        let parts = query.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].lowercased() == "transport" else { return false }
        let transport = parts[1].lowercased()
        return transport == "udp" || transport == "tcp"
    }

    private static func validateHostPort(_ authority: Substring) -> Bool {
        guard !authority.isEmpty, !authority.contains("/"), !authority.contains("@") else { return false }
        let host: Substring
        let port: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return false }
            host = authority[authority.index(after: authority.startIndex)..<close]
            guard !host.isEmpty, host.allSatisfy(isIPv6Char) else { return false }
            let afterBracket = authority.index(after: close)
            if afterBracket == authority.endIndex {
                port = nil
            } else {
                guard authority[afterBracket] == ":" else { return false }
                port = authority[authority.index(after: afterBracket)...]
            }
        } else if let colon = authority.lastIndex(of: ":") {
            host = authority[..<colon]
            port = authority[authority.index(after: colon)...]
            // Reject unbracketed IPv6 literals.
            guard !host.contains(":") else { return false }
        } else {
            host = authority
            port = nil
        }

        if !authority.hasPrefix("[") {
            guard !host.isEmpty, host.allSatisfy(isHostChar) else { return false }
        }
        if let port {
            guard !port.isEmpty, port.count <= 5, port.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                let value = Int(port), (0...65535).contains(value)
            else { return false }
        }
        return true
    }

    private static func isHostChar(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (0x30...0x39).contains(ascii) || (0x41...0x5A).contains(ascii)
            || (0x61...0x7A).contains(ascii) || ascii == 0x2D || ascii == 0x2E
            || ascii == 0x5F || ascii == 0x7E
    }

    private static func isIPv6Char(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (0x30...0x39).contains(ascii) || (0x41...0x46).contains(ascii)
            || (0x61...0x66).contains(ascii) || ascii == 0x3A || ascii == 0x2E
    }
}

/// Web-facing helpers for SDP-adjacent values. SDP itself is parsed and
/// serialized by the structured WebRTC SDP model.
enum ScriptRTCSDP {
    enum MediaSection {
        case application(mid: String, setup: String)
        case audio(mid: String, setup: String)
        case video(mid: String, setup: String)

        var mid: String {
            switch self {
            case .application(let mid, _), .audio(let mid, _), .video(let mid, _): mid
            }
        }
    }

    struct ParsedMediaSection {
        let kind: String
        let mid: String?
    }

    static func build(
        sessionID: String,
        sessionVersion: UInt64,
        iceUfrag: String,
        icePwd: String,
        fingerprint: String,
        sections: [MediaSection]
    ) -> String {
        var lines = [
            "v=0",
            "o=- \(sessionID) \(sessionVersion) IN IP4 127.0.0.1",
            "s=-",
            "t=0 0",
        ]
        if !sections.isEmpty {
            let mids = sections.map(\.mid).joined(separator: " ")
            lines.append("a=group:BUNDLE \(mids)")
        }
        lines.append("a=msid-semantic: WMS")
        lines.append("a=ice-options:trickle")
        for section in sections {
            switch section {
            case .application(let mid, let setup):
                lines += [
                    "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
                    "c=IN IP4 0.0.0.0",
                    "a=ice-ufrag:\(iceUfrag)",
                    "a=ice-pwd:\(icePwd)",
                    "a=ice-options:trickle",
                    "a=fingerprint:sha-256 \(fingerprint)",
                    "a=setup:\(setup)",
                    "a=mid:\(mid)",
                    "a=sctp-port:5000",
                    "a=max-message-size:262144",
                ]
            case .audio(let mid, let setup):
                lines += [
                    "m=audio 9 UDP/TLS/RTP/SAVPF 111",
                    "c=IN IP4 0.0.0.0",
                    "a=rtcp:9 IN IP4 0.0.0.0",
                    "a=ice-ufrag:\(iceUfrag)",
                    "a=ice-pwd:\(icePwd)",
                    "a=ice-options:trickle",
                    "a=fingerprint:sha-256 \(fingerprint)",
                    "a=setup:\(setup)",
                    "a=mid:\(mid)",
                    "a=recvonly",
                    "a=rtcp-mux",
                    "a=rtpmap:111 opus/48000/2",
                ]
            case .video(let mid, let setup):
                lines += [
                    "m=video 9 UDP/TLS/RTP/SAVPF 96",
                    "c=IN IP4 0.0.0.0",
                    "a=rtcp:9 IN IP4 0.0.0.0",
                    "a=ice-ufrag:\(iceUfrag)",
                    "a=ice-pwd:\(icePwd)",
                    "a=ice-options:trickle",
                    "a=fingerprint:sha-256 \(fingerprint)",
                    "a=setup:\(setup)",
                    "a=mid:\(mid)",
                    "a=recvonly",
                    "a=rtcp-mux",
                    "a=rtpmap:96 VP8/90000",
                ]
            }
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func isValid(_ sdp: String) -> Bool {
        let lines = splitLines(sdp)
        guard lines.first == "v=0" else { return false }
        for line in lines {
            guard line.count >= 2 else { return false }
            let index = line.index(after: line.startIndex)
            guard line[index] == "=", let first = line.first?.asciiValue,
                (0x61...0x7A).contains(first)
            else { return false }
        }
        return true
    }

    static func hasTrickleOption(_ sdp: String) -> Bool {
        for line in splitLines(sdp) where line.hasPrefix("a=ice-options:") {
            let options = line.dropFirst("a=ice-options:".count).split(separator: " ")
            if options.contains("trickle") { return true }
        }
        return false
    }

    static func extractICEUfrag(from sdp: String) -> String? {
        for line in splitLines(sdp) where line.hasPrefix("a=ice-ufrag:") {
            return String(line.dropFirst("a=ice-ufrag:".count))
        }
        return nil
    }

    static func parseMediaSections(from sdp: String) -> [ParsedMediaSection] {
        var result: [ParsedMediaSection] = []
        var currentKind: String?
        var currentMid: String?
        for line in splitLines(sdp) {
            if line.hasPrefix("m=") {
                if let kind = currentKind {
                    result.append(ParsedMediaSection(kind: kind, mid: currentMid))
                }
                let body = line.dropFirst(2)
                currentKind = body.split(separator: " ", maxSplits: 1).first.map(String.init)
                currentMid = nil
            } else if currentKind != nil, line.hasPrefix("a=mid:") {
                currentMid = String(line.dropFirst("a=mid:".count))
            }
        }
        if let kind = currentKind {
            result.append(ParsedMediaSection(kind: kind, mid: currentMid))
        }
        return result
    }

    private static func splitLines(_ sdp: String) -> [Substring] {
        sdp.split(whereSeparator: { $0 == "\r\n" || $0 == "\r" || $0 == "\n" })
    }

    static func randomSessionID() -> String {
        var value: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &value) { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        // RFC 4566 recommends a 63-bit positive integer.
        return String(value & 0x7FFF_FFFF_FFFF_FFFF)
    }

    static func randomICEUfrag() -> String { randomICEChars(count: 8) }

    static func randomICEPwd() -> String { randomICEChars(count: 24) }

    /// RFC 8842 requires at least 120 bits of randomness. Each character is
    /// selected from a 64-character alphabet, yielding 192 random bits.
    static func randomTLSID() -> String { randomICEChars(count: 32) }

    private static func randomICEChars(count: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return String(decoding: bytes.map { alphabet[Int($0) & 63] }, as: UTF8.self)
    }
}
