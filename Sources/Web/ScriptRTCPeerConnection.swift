import DOM
import Foundation
import JavaScript
import Security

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

/// WebRTC 1.0 `RTCCertificate` host state.
final class ScriptRTCCertificate {
    let expires: Double
    let fingerprintAlgorithm: String
    let fingerprintValue: String

    init(expires: Double, fingerprintAlgorithm: String = "sha-256", fingerprintValue: String) {
        self.expires = expires
        self.fingerprintAlgorithm = fingerprintAlgorithm
        self.fingerprintValue = fingerprintValue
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
    private weak var closeRetainer: TaskRetainer?

    let label: String
    let ordered: Bool
    let maxPacketLifeTime: Int?
    let maxRetransmits: Int?
    let protocolName: String
    let negotiated: Bool
    let id: Int?
    private(set) var readyState: ReadyState = .connecting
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
        self.listeners = events.listeners.forSingleTarget()
        self.timers = timers
        self.listeners.didChange = { [weak self] in
            guard let self else { return }
            self.closeRetainer?.setObserved(self.listeners.observes("close"))
        }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func releaseReferences() {
        closeRetainer?.setObserved(false)
        listeners.removeAll()
        if let wrapperObject { timers?.cancelTasks(for: wrapperObject) }
    }

    func closeFromScript(on object: JSObject, events: EventInterfaces) {
        guard readyState == .connecting || readyState == .open else { return }
        readyState = .closing
        guard let timers else {
            readyState = .closed
            return
        }
        closeRetainer?.setObserved(false)
        let retainer = TaskRetainer(object, observed: listeners.observes("close"))
        closeRetainer = retainer
        timers.queueTask(for: object) { [weak self, weak events, weak object] _ in
            withExtendedLifetime(retainer) {}
            guard let self, let events, let object, self.readyState == .closing else { return }
            self.readyState = .closed
            try events.dispatch(DOMEvent(type: "close"), on: object)
        }
    }

    /// WebRTC 1.0 §4.4.1 `close()` step 9 transitions owned channels synchronously without firing `close`.
    func closeFromPeerConnection() {
        closeRetainer?.setObserved(false)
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
        _ = try ScriptBlob.Part(first, in: context)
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

    private struct WeakChannel {
        weak var channel: ScriptRTCDataChannel?
    }

    struct StoredDescription {
        let data: ScriptRTCSessionDescription
        let object: JSObject
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var timers: ScriptTimers?
    weak var wrapperObject: JSObject?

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

    private var channels: [WeakChannel] = []
    private var hasDataChannel = false
    private var negotiationNeeded = false
    private var negotiationGeneration: UInt64 = 0
    private var signalingGeneration: UInt64 = 0
    private var iceRestartPending = false
    private var gatheringGeneration: UInt64 = 0
    private var lastGatheredUfrag: String?
    private var lastCreatedOffer: String?
    private var lastCreatedAnswer: String?
    private weak var negotiationRetainer: TaskRetainer?
    private weak var gatheringRetainer: TaskRetainer?

    private let sessionID: String
    private var sessionVersion: UInt64 = 1
    private var iceUfrag: String
    private var icePwd: String
    private let fingerprint: String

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
        timers: ScriptTimers
    ) {
        self.configuration = configuration
        self.certificateObjects = certificates
        self.listeners = events.listeners.forSingleTarget()
        self.timers = timers
        self.sessionID = ScriptRTCSDP.randomSessionID()
        self.iceUfrag = ScriptRTCSDP.randomICEUfrag()
        self.icePwd = ScriptRTCSDP.randomICEPwd()
        if let firstCert = certificates.first?.hostState as? ScriptRTCCertificate {
            self.fingerprint = firstCert.fingerprintValue
        } else {
            self.fingerprint = ScriptRTCSDP.randomFingerprint()
        }
        self.listeners.didChange = { [weak self] in self?.updateTaskRetention() }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        graph.visit(currentLocalDescription.map { .object($0.object) })
        graph.visit(pendingLocalDescription.map { .object($0.object) })
        graph.visit(currentRemoteDescription.map { .object($0.object) })
        graph.visit(pendingRemoteDescription.map { .object($0.object) })
        certificateObjects.claimStorage()
        for certificate in certificateObjects { graph.visit(.object(certificate)) }
    }

    func releaseReferences() {
        negotiationRetainer?.setObserved(false)
        gatheringRetainer?.setObserved(false)
        listeners.removeAll()
        if let wrapperObject { timers?.cancelTasks(for: wrapperObject) }
        currentLocalDescription = nil
        pendingLocalDescription = nil
        currentRemoteDescription = nil
        pendingRemoteDescription = nil
        certificateObjects.removeAll()
        channels.removeAll()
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
        let channelState = ScriptRTCDataChannel(
            label: label,
            ordered: ordered,
            maxPacketLifeTime: maxPacketLifeTime,
            maxRetransmits: maxRetransmits,
            protocolName: protocolName,
            negotiated: negotiated,
            id: negotiated ? id : nil,
            events: events,
            timers: timers
        )
        let channelObject = context.makeHostObject(prototype: channelPrototype)
        channelState.wrapperObject = channelObject
        channelObject.hostState = channelState
        channels.append(WeakChannel(channel: channelState))

        let firstDataChannel = !hasDataChannel
        hasDataChannel = true
        if !negotiated, firstDataChannel || !negotiationNeeded {
            scheduleNegotiationNeeded(on: peerObject, events: events)
        }
        return channelObject
    }

    func createOffer(iceRestart: Bool, offerToReceiveAudio: Bool, offerToReceiveVideo: Bool) throws -> String
    {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        if iceRestart || iceRestartPending {
            iceUfrag = ScriptRTCSDP.randomICEUfrag()
            icePwd = ScriptRTCSDP.randomICEPwd()
            iceRestartPending = false
        }
        sessionVersion += 1
        var sections: [ScriptRTCSDP.MediaSection] = []
        var nextMid = 0
        if offerToReceiveAudio {
            sections.append(.audio(mid: String(nextMid), setup: "actpass"))
            nextMid += 1
        }
        if offerToReceiveVideo {
            sections.append(.video(mid: String(nextMid), setup: "actpass"))
            nextMid += 1
        }
        if hasDataChannel {
            sections.append(.application(mid: String(nextMid), setup: "actpass"))
            nextMid += 1
        }
        let sdp = ScriptRTCSDP.build(
            sessionID: sessionID,
            sessionVersion: sessionVersion,
            iceUfrag: iceUfrag,
            icePwd: icePwd,
            fingerprint: fingerprint,
            sections: sections
        )
        lastCreatedOffer = sdp
        return sdp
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
        let remoteSDP = remoteDescription?.data.sdp ?? ""
        let remoteSections = ScriptRTCSDP.parseMediaSections(from: remoteSDP)
        let sections: [ScriptRTCSDP.MediaSection] = remoteSections.enumerated().map { index, section in
            let mid = section.mid ?? String(index)
            switch section.kind {
            case "audio": return .audio(mid: mid, setup: "active")
            case "video": return .video(mid: mid, setup: "active")
            default: return .application(mid: mid, setup: "active")
            }
        }
        let sdp = ScriptRTCSDP.build(
            sessionID: sessionID,
            sessionVersion: sessionVersion,
            iceUfrag: iceUfrag,
            icePwd: icePwd,
            fingerprint: fingerprint,
            sections: sections
        )
        lastCreatedAnswer = sdp
        return sdp
    }

    func setLocalDescription(
        type explicitType: String?,
        sdp explicitSDP: String?,
        on peerObject: JSObject,
        sessionDescriptionPrototype: JSObject,
        iceEventPrototype: JSObject,
        iceCandidateSlot: JSHostSlot,
        iceURLSlot: JSHostSlot,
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
                guard ScriptRTCSDP.isValid(explicitSDP) else {
                    throw JSHostException("OperationError", "Invalid session description SDP")
                }
                resolvedSDP = explicitSDP
            } else if explicitType == "offer" {
                resolvedSDP =
                    try lastCreatedOffer
                    ?? createOffer(
                        iceRestart: false,
                        offerToReceiveAudio: false,
                        offerToReceiveVideo: false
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
                    offerToReceiveAudio: false,
                    offerToReceiveVideo: false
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

        signalingGeneration &+= 1
        let currentGen = signalingGeneration
        if signalingState != previousState {
            try events.dispatch(DOMEvent(type: "signalingstatechange"), on: peerObject)
        }

        guard resolvedType != "rollback", !isClosed, signalingGeneration == currentGen else {
            return
        }
        let sdpUfrag = ScriptRTCSDP.extractICEUfrag(from: resolvedSDP)
        let needsGathering =
            iceGatheringState == .new || (sdpUfrag != nil && sdpUfrag != lastGatheredUfrag)
        if needsGathering {
            lastGatheredUfrag = sdpUfrag ?? iceUfrag
            scheduleICEGathering(
                on: peerObject,
                iceEventPrototype: iceEventPrototype,
                iceCandidateSlot: iceCandidateSlot,
                iceURLSlot: iceURLSlot,
                events: events
            )
        }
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
        if type != "rollback" {
            guard ScriptRTCSDP.isValid(sdp) else {
                throw JSHostException("OperationError", "Invalid session description SDP")
            }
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

        signalingGeneration &+= 1
        if signalingState != previousState {
            try events.dispatch(DOMEvent(type: "signalingstatechange"), on: peerObject)
        }
    }

    func addIceCandidate(
        candidateString: String?,
        sdpMid: String?,
        sdpMLineIndex: Int?
    ) throws {
        guard !isClosed else {
            throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
        }
        guard remoteDescription != nil else {
            throw JSHostException("InvalidStateError", "Remote description is not set")
        }
        guard let candidateString, !candidateString.isEmpty else {
            // Null, omitted, or empty candidate signals end-of-candidates.
            return
        }
        guard sdpMid != nil || sdpMLineIndex != nil else {
            throw JSError.type("RTCIceCandidateInit requires sdpMid or sdpMLineIndex")
        }
        guard ParsedICECandidate.parse(candidateString) != nil else {
            throw JSHostException("OperationError", "Invalid ICE candidate string")
        }
    }

    func restartIce(on peerObject: JSObject, events: EventInterfaces) {
        guard !isClosed else { return }
        iceRestartPending = true
        scheduleNegotiationNeeded(on: peerObject, events: events)
    }

    func close() {
        guard !isClosed else { return }
        signalingGeneration &+= 1
        gatheringGeneration &+= 1
        gatheringRetainer?.setObserved(false)
        signalingState = .closed
        iceConnectionState = .closed
        connectionState = .closed
        clearNegotiationNeeded()
        iceRestartPending = false
        if let wrapperObject { timers?.cancelTasks(for: wrapperObject) }
        let owned = channels
        channels.removeAll()
        for box in owned { box.channel?.closeFromPeerConnection() }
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
        gatheringRetainer?.setObserved(
            listeners.observes("icegatheringstatechange") || listeners.observes("icecandidate")
        )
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

    private func scheduleICEGathering(
        on peerObject: JSObject,
        iceEventPrototype: JSObject,
        iceCandidateSlot: JSHostSlot,
        iceURLSlot: JSHostSlot,
        events: EventInterfaces
    ) {
        guard let timers else { return }
        gatheringGeneration &+= 1
        let generation = gatheringGeneration
        gatheringRetainer?.setObserved(false)
        let retainer = TaskRetainer(
            peerObject,
            observed: listeners.observes("icegatheringstatechange") || listeners.observes("icecandidate")
        )
        gatheringRetainer = retainer
        timers.queueTask(for: peerObject) {
            [weak self, weak events, weak peerObject, weak iceEventPrototype] _ in
            withExtendedLifetime(retainer) {}
            guard let self, let events, let peerObject, !self.isClosed,
                self.gatheringGeneration == generation
            else {
                return
            }
            if self.iceGatheringState != .gathering {
                self.iceGatheringState = .gathering
                try events.dispatch(DOMEvent(type: "icegatheringstatechange"), on: peerObject)
            }
            guard !self.isClosed, self.gatheringGeneration == generation, let timers = self.timers else {
                return
            }
            timers.queueTask(for: peerObject) {
                [weak self, weak events, weak peerObject, weak iceEventPrototype] _ in
                withExtendedLifetime(retainer) {}
                guard let self, let events, let peerObject, !self.isClosed,
                    self.gatheringGeneration == generation
                else {
                    return
                }
                self.iceGatheringState = .complete
                try events.dispatch(DOMEvent(type: "icegatheringstatechange"), on: peerObject)
                guard !self.isClosed, self.gatheringGeneration == generation, let iceEventPrototype else {
                    return
                }
                try events.dispatch(
                    DOMEvent(type: "icecandidate"),
                    on: peerObject,
                    prototype: iceEventPrototype
                ) { eventObject in
                    iceCandidateSlot[eventObject] = .null
                    iceURLSlot[eventObject] = .null
                }
            }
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

/// Minimal RFC 4566 / RFC 8829 (JSEP) SDP builder and structural validator.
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

    static func randomFingerprint() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let hex = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(95)
        for (index, byte) in bytes.enumerated() {
            if index > 0 { output.append(0x3A) }
            output.append(hex[Int(byte >> 4)])
            output.append(hex[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func randomICEChars(count: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return String(decoding: bytes.map { alphabet[Int($0) & 63] }, as: UTF8.self)
    }
}
