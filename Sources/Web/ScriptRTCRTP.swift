import Foundation
import JavaScript

/// Immutable capability advertised by the browser for an RTP media type.
/// These values are also the only values accepted by
/// `RTCRtpTransceiver.setCodecPreferences`.
struct ScriptRTCRtpCodecCapability: Equatable {
    let mimeType: String
    let clockRate: UInt32
    let channels: UInt16?
    let sdpFmtpLine: String?

    static func capabilities(for kind: String) -> [Self]? {
        switch kind {
        case "audio":
            return [
                .init(mimeType: "audio/opus", clockRate: 48_000, channels: 2, sdpFmtpLine: nil),
                .init(mimeType: "audio/PCMU", clockRate: 8_000, channels: 1, sdpFmtpLine: nil),
                .init(mimeType: "audio/PCMA", clockRate: 8_000, channels: 1, sdpFmtpLine: nil),
            ]
        case "video":
            let h264 = Self(
                mimeType: "video/H264",
                clockRate: 90_000,
                channels: nil,
                sdpFmtpLine: "packetization-mode=1;profile-level-id=42e01f"
            )
            let vp8 = Self(mimeType: "video/VP8", clockRate: 90_000, channels: nil, sdpFmtpLine: nil)
            return [h264, vp8]
        default:
            return nil
        }
    }

    func matches(
        mimeType: String,
        clockRate: UInt32,
        channels: UInt16?,
        sdpFmtpLine: String?
    ) -> Bool {
        self.mimeType.caseInsensitiveCompare(mimeType) == .orderedSame
            && self.clockRate == clockRate
            && self.channels == channels
            && formatParametersMatch(self.sdpFmtpLine, sdpFmtpLine)
    }

    /// Applies the WebRTC codec dictionary matching rule for `sdpFmtpLine`.
    /// Key-value FMTP parameters are a map, so their source order is not
    /// significant. Other format strings retain their literal comparison.
    private func formatParametersMatch(_ first: String?, _ second: String?) -> Bool {
        switch (first, second) {
        case (.none, .none):
            return true
        case (.some(let first), .some(let second)):
            guard let firstParameters = formatParameters(first),
                let secondParameters = formatParameters(second)
            else {
                return first == second
            }
            return firstParameters == secondParameters
        default:
            return false
        }
    }

    private func formatParameters(_ value: String) -> [String: String]? {
        var result: [String: String] = [:]
        for pair in value.split(separator: ";", omittingEmptySubsequences: false) {
            let components = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard components.count == 2 else { return nil }
            let key = components[0].trimmingCharacters(in: .whitespaces)
            let parameter = components[1].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, result[key] == nil else { return nil }
            result[key] = parameter
        }
        return result
    }
}

/// Browser-facing state for a single RTP encoding. Transport code receives a
/// value model instead of JavaScript objects, while this type preserves Web IDL
/// object identity and lifetime in the document realm.
final class ScriptRTCRtpSender: JSReferenceHolder {
    struct Encoding: Sendable, Equatable {
        var rid: String?
        var active = true
        var maxBitrate: Int?
        var maxFramerate: Double?
        var scaleResolutionDownBy: Double?
    }

    let kind: String
    private(set) var trackObject: JSObject?
    private(set) var streamObjects: [JSObject]
    private(set) var encodings: [Encoding]
    let transactionID = UUID().uuidString
    // Each RTP record owns its wrapper. A script can keep it independently of
    // the peer connection, so only the record itself traces and drops this edge.
    var wrapperObject: JSObject?
    var dtlsTransport: JSObject?
    var dtmfSender: ScriptRTCDTMFSender?
    weak var transceiver: ScriptRTCRtpTransceiver?
    weak var peerState: ScriptRTCRtpPeerState?
    var onTrackChanged: (() -> Void)?

    init(kind: String, trackObject: JSObject?, streamObjects: [JSObject], encodings: [Encoding] = []) {
        self.kind = kind
        self.trackObject = trackObject
        self.streamObjects = streamObjects
        self.encodings = encodings.isEmpty ? [Encoding()] : encodings
    }

    func replaceTrack(_ trackObject: JSObject?, kind: String?) throws {
        if let kind, kind != self.kind {
            throw JSError.type("MediaStreamTrack kind does not match RTCRtpSender kind")
        }
        guard self.trackObject !== trackObject else { return }
        if let wrapperObject, let previous = self.trackObject?.hostState as? ScriptMediaTrack {
            previous.detach(from: wrapperObject)
        }
        self.trackObject = trackObject
        if let wrapperObject, let next = trackObject?.hostState as? ScriptMediaTrack {
            next.attach(to: wrapperObject)
        }
        onTrackChanged?()
    }

    func setEncodings(_ encodings: [Encoding], transactionID: String) throws {
        guard transactionID == self.transactionID else {
            throw JSHostException("InvalidModificationError", "RTCRtpSendParameters transactionId is stale")
        }
        guard !encodings.isEmpty else {
            throw JSHostException(
                "InvalidModificationError",
                "RTCRtpSendParameters.encodings must not be empty"
            )
        }
        self.encodings = encodings
    }

    func setStreams(_ streamObjects: [JSObject]) {
        guard
            self.streamObjects.count != streamObjects.count
                || !zip(self.streamObjects, streamObjects).allSatisfy({ $0 === $1 })
        else { return }
        self.streamObjects = streamObjects
        peerState?.didMutate()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let wrapperObject { graph.visit(.object(wrapperObject)) }
        if let dtlsTransport { graph.visit(.object(dtlsTransport)) }
        if let trackObject { graph.visit(.object(trackObject)) }
        if let dtmfSender { graph.visit(record: dtmfSender) }
        streamObjects.claimStorage()
        for stream in streamObjects { graph.visit(.object(stream)) }
    }

    func releaseReferences() {
        if let wrapperObject, let track = trackObject?.hostState as? ScriptMediaTrack {
            track.detach(from: wrapperObject)
        }
        dtmfSender?.releaseReferences()
        dtmfSender = nil
        trackObject = nil
        streamObjects.removeAll()
        dtlsTransport = nil
        wrapperObject = nil
        onTrackChanged = nil
    }
}

final class ScriptRTCRtpReceiver: JSReferenceHolder {
    // A locally created receiver may have a negotiated MID before the
    // remote description first supplies a track, even for streamless media.
    var receivingRemoteTrack = false
    let kind: String
    private(set) var trackObject: JSObject?
    private(set) var streamObjects: [JSObject]
    // Receivers remain observable through `getReceivers()` even when script
    // has not yet retained the receiver wrapper itself.
    var wrapperObject: JSObject?
    var dtlsTransport: JSObject?

    private(set) var audioStatistics: (ssrc: UInt32, counters: ScriptRTCAudioReceptionStatistics)?

    func setAudioSource(_ ssrc: UInt32?) {
        guard kind == "audio", audioStatistics?.ssrc != ssrc else { return }
        audioStatistics = ssrc.map { ($0, ScriptRTCAudioReceptionStatistics()) }
    }

    init(kind: String, trackObject: JSObject?, streamObjects: [JSObject] = []) {
        self.kind = kind
        self.trackObject = trackObject
        self.streamObjects = streamObjects
    }

    func setTrack(_ object: JSObject?, streams: [JSObject]) {
        if let wrapperObject, let previous = trackObject?.hostState as? ScriptMediaTrack {
            previous.detach(from: wrapperObject)
        }
        trackObject = object
        streamObjects = streams
        if let wrapperObject, let track = object?.hostState as? ScriptMediaTrack {
            track.attach(to: wrapperObject)
        }
    }

    func setStreams(_ streams: [JSObject]) { streamObjects = streams }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let wrapperObject { graph.visit(.object(wrapperObject)) }
        if let dtlsTransport { graph.visit(.object(dtlsTransport)) }
        if let trackObject { graph.visit(.object(trackObject)) }
        streamObjects.claimStorage()
        for stream in streamObjects { graph.visit(.object(stream)) }
    }

    func releaseReferences() {
        if let wrapperObject, let track = trackObject?.hostState as? ScriptMediaTrack {
            track.detach(from: wrapperObject)
        }
        trackObject = nil
        streamObjects.removeAll()
        dtlsTransport = nil
        wrapperObject = nil
    }
}

final class ScriptRTCRtpTransceiver: JSReferenceHolder {
    static let directions: Set<String> = ["sendrecv", "sendonly", "recvonly", "inactive"]

    let kind: String
    /// Stable for the peer connection lifetime. SDP and the packetizer must
    /// describe the same local synchronization source.
    let localSSRC: UInt32
    let sender: ScriptRTCRtpSender
    let receiver: ScriptRTCRtpReceiver
    private(set) var mid: String?
    private(set) var direction: String
    private(set) var currentDirection: String?
    private(set) var hasSent = false
    private(set) var stopped = false
    private(set) var preferredCodecs: [ScriptRTCRtpCodecCapability]?
    // `getTransceivers()` must return the same wrapper for the connection's
    // entire lifetime, independently of temporary JavaScript references.
    var wrapperObject: JSObject?
    weak var peerState: ScriptRTCRtpPeerState?

    init(
        kind: String,
        sender: ScriptRTCRtpSender,
        receiver: ScriptRTCRtpReceiver,
        direction: String = "sendrecv",
        localSSRC: UInt32 = 0
    ) {
        self.kind = kind
        self.localSSRC = localSSRC
        self.sender = sender
        self.receiver = receiver
        self.direction = direction
        sender.transceiver = self
    }

    func setDirection(_ direction: String, notifyPeer: Bool = true) throws {
        guard !stopped else {
            throw JSHostException("InvalidStateError", "RTCRtpTransceiver is stopped")
        }
        guard Self.directions.contains(direction) else {
            throw JSError.type("Invalid RTCRtpTransceiverDirection")
        }
        guard self.direction != direction else { return }
        self.direction = direction
        if notifyPeer { peerState?.didMutate() }
    }

    private(set) var outboundVideo: ScriptRTCVideoStatistics?
    private(set) var inboundVideo: ScriptRTCVideoStatistics?

    /// Stats survive a temporary inactive direction and follow the source
    /// across track replacement. A new SSRC starts a separate report.
    func configureVideoStatistics(sending: Bool, remoteSSRC: UInt32?) {
        guard kind == "video", !stopped else { return }
        if sending && outboundVideo == nil {
            outboundVideo = ScriptRTCVideoStatistics(ssrc: localSSRC)
        }
        if let remoteSSRC, inboundVideo?.ssrc != remoteSSRC {
            inboundVideo = ScriptRTCVideoStatistics(ssrc: remoteSSRC)
        }
    }

    func updateNegotiated(mid: String?, currentDirection: String?) {
        self.mid = mid
        self.currentDirection = currentDirection
        if currentDirection == "sendrecv" || currentDirection == "sendonly" { hasSent = true }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        direction = "inactive"
        currentDirection = "inactive"
        peerState?.didMutate()
    }

    func setCodecPreferences(_ codecs: [ScriptRTCRtpCodecCapability]) throws {
        guard let supported = ScriptRTCRtpCodecCapability.capabilities(for: kind) else {
            throw JSError.type("RTCRtpTransceiver kind is invalid")
        }
        var unique: [ScriptRTCRtpCodecCapability] = []
        for codec in codecs where !unique.contains(codec) { unique.append(codec) }
        guard
            unique.allSatisfy({ candidate in
                supported.contains {
                    $0.matches(
                        mimeType: candidate.mimeType,
                        clockRate: candidate.clockRate,
                        channels: candidate.channels,
                        sdpFmtpLine: candidate.sdpFmtpLine
                    )
                }
            })
        else {
            throw JSHostException(
                "InvalidModificationError",
                "Codec preferences must be implemented codecs for this transceiver kind"
            )
        }
        // An empty list restores the user agent's default ordering.
        preferredCodecs = unique.isEmpty ? nil : unique
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let wrapperObject { graph.visit(.object(wrapperObject)) }
        graph.visit(record: sender)
        graph.visit(record: receiver)
    }

    func releaseReferences() {
        wrapperObject = nil
    }
}

/// Owned by `ScriptRTCPeerConnection`. It intentionally contains no JavaScript
/// evaluator or transport code. The peer connection translates this state into
/// SDP and transport operations after validation by the page realm.
final class ScriptRTCRtpPeerState: JSReferenceHolder {
    private(set) var transceivers: [ScriptRTCRtpTransceiver] = []
    private var allocatedSSRCs = Set<UInt32>()
    var onMutation: (() -> Void)?
    var onTrackChanged: (() -> Void)?

    func addTransceiver(_ transceiver: ScriptRTCRtpTransceiver) {
        transceiver.peerState = self
        transceiver.sender.peerState = self
        transceiver.sender.onTrackChanged = { [weak self] in self?.onTrackChanged?() }
        transceivers.append(transceiver)
    }

    func didMutate() {
        onMutation?()
    }

    func allocateLocalSSRC() -> UInt32 {
        var ssrc: UInt32 = 0
        repeat {
            ssrc = UInt32.random(in: 1...UInt32.max)
        } while allocatedSSRCs.contains(ssrc)
        allocatedSSRCs.insert(ssrc)
        return ssrc
    }

    func sender(for track: JSObject) -> ScriptRTCRtpSender? {
        transceivers.first { $0.sender.trackObject === track }?.sender
    }

    /// A receiver negotiated before local media was available can become
    /// bidirectional. A previously sending transceiver cannot be recycled.
    func reuseSender(for track: JSObject, kind: String, streams: [JSObject]) throws -> JSObject? {
        guard
            let transceiver = transceivers.first(where: {
                !$0.stopped && !$0.hasSent && $0.kind == kind && $0.sender.trackObject == nil
            }), let object = transceiver.sender.wrapperObject
        else { return nil }
        try transceiver.sender.replaceTrack(track, kind: kind)
        transceiver.sender.setStreams(streams)
        switch transceiver.direction {
        case "recvonly": try transceiver.setDirection("sendrecv")
        case "inactive": try transceiver.setDirection("sendonly")
        default: break
        }
        return object
    }

    func receivers() -> [ScriptRTCRtpReceiver] { transceivers.map(\.receiver) }
    func senders() -> [ScriptRTCRtpSender] { transceivers.map(\.sender) }

    @discardableResult
    func removeSender(_ sender: ScriptRTCRtpSender) throws -> Bool {
        guard sender.peerState === self, sender.trackObject != nil,
            let transceiver = sender.transceiver, !transceiver.stopped
        else { return false }
        // Unlike replaceTrack(null), removeTrack must stop advertising an
        // outgoing track on this MID in the next offer.
        switch transceiver.direction {
        case "sendrecv": try transceiver.setDirection("recvonly", notifyPeer: false)
        case "sendonly": try transceiver.setDirection("inactive", notifyPeer: false)
        default: break
        }
        try sender.replaceTrack(nil, kind: nil)
        sender.setStreams([])
        return true
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        transceivers.claimStorage()
        for transceiver in transceivers { graph.visit(record: transceiver) }
    }

    func releaseReferences() {
        transceivers.removeAll()
        allocatedSSRCs.removeAll()
        onMutation = nil
        onTrackChanged = nil
    }
}

/// Installs the Web IDL surfaces. The WebRTC coordinator supplies the track
/// validator and remote-track factory so this file remains independent of the
/// capture implementation and of transport codecs.
enum ScriptRTCRtpBindings {
    typealias TrackValidator = (JSValue) throws -> (object: JSObject, kind: String)
    typealias RemoteTrackFactory = (String) throws -> JSObject?

    struct Prototypes {
        let sender: JSObject
        let receiver: JSObject
        let transceiver: JSObject
        let dtmf: ScriptRTCDTMFBindings.Artifacts?
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces? = nil,
        timers: ScriptTimers? = nil,
        validateTrack: @escaping TrackValidator,
        validateStream: @escaping (JSValue) throws -> JSObject,
        makeRemoteTrack: @escaping RemoteTrackFactory
    ) -> Prototypes {
        let dtmf = events.map { ScriptRTCDTMFBindings.install(in: context, events: $0) }
        let sender = installSender(
            in: context,
            events: events,
            timers: timers,
            dtmf: dtmf,
            validateTrack: validateTrack,
            validateStream: validateStream
        )
        let receiver = installReceiver(in: context)
        let transceiver = installTransceiver(in: context)
        return Prototypes(sender: sender, receiver: receiver, transceiver: transceiver, dtmf: dtmf)
    }

    static func makeTransceiver(
        kind: String,
        localTrack: JSObject?,
        streams: [JSObject],
        direction: String,
        encodings: [ScriptRTCRtpSender.Encoding],
        peer: ScriptRTCRtpPeerState,
        prototypes: Prototypes,
        context: JSContext,
        makeRemoteTrack: RemoteTrackFactory
    ) throws -> JSObject {
        guard kind == "audio" || kind == "video" else {
            throw JSError.type("RTCRtpTransceiver kind must be audio or video")
        }
        guard ScriptRTCRtpTransceiver.directions.contains(direction) else {
            throw JSError.type("Invalid RTCRtpTransceiverDirection")
        }
        let senderState = ScriptRTCRtpSender(
            kind: kind,
            trackObject: nil,
            streamObjects: streams,
            encodings: encodings
        )
        let senderObject = context.makeHostObject(prototype: prototypes.sender)
        senderState.wrapperObject = senderObject
        senderObject.hostState = senderState
        try senderState.replaceTrack(localTrack, kind: localTrack.map { _ in kind })

        let receiverState = ScriptRTCRtpReceiver(kind: kind, trackObject: nil)
        let receiverObject = context.makeHostObject(prototype: prototypes.receiver)
        receiverState.wrapperObject = receiverObject
        receiverObject.hostState = receiverState
        receiverState.setTrack(try makeRemoteTrack(kind), streams: [])

        let transceiverState = ScriptRTCRtpTransceiver(
            kind: kind,
            sender: senderState,
            receiver: receiverState,
            direction: direction,
            localSSRC: peer.allocateLocalSSRC()
        )
        let transceiverObject = context.makeHostObject(prototype: prototypes.transceiver)
        transceiverState.wrapperObject = transceiverObject
        transceiverObject.hostState = transceiverState
        peer.addTransceiver(transceiverState)
        return transceiverObject
    }

    private static func installSender(
        in context: JSContext,
        events: EventInterfaces?,
        timers: ScriptTimers?,
        dtmf: ScriptRTCDTMFBindings.Artifacts?,
        validateTrack: @escaping TrackValidator,
        validateStream: @escaping (JSValue) throws -> JSObject
    ) -> JSObject {
        let prototype = context.installHostInterface("RTCRtpSender") { interface in
            interface.getter("track") { receiver in
                let sender: ScriptRTCRtpSender = try require(receiver, expected: "RTCRtpSender")
                return sender.trackObject.map(JSValue.object) ?? .null
            }
            interface.getter("transport") { receiver in
                let state: ScriptRTCRtpSender = try require(receiver, expected: "RTCRtpSender")
                return state.dtlsTransport.map(JSValue.object) ?? .null
            }
            interface.getter("dtmf") { [weak context, weak events, weak timers] receiver in
                let sender: ScriptRTCRtpSender = try require(receiver, expected: "RTCRtpSender")
                guard sender.kind == "audio" else { return .null }
                if let existing = sender.dtmfSender?.wrapperObject { return .object(existing) }
                guard let context, let events, let timers, let dtmf else { return .null }
                let dtmfState = ScriptRTCDTMFSender(
                    sender: sender,
                    context: context,
                    events: events,
                    timers: timers,
                    toneEventPrototype: dtmf.toneEventPrototype,
                    toneSlot: dtmf.toneSlot
                )
                let dtmfObject = context.makeHostObject(prototype: dtmf.senderPrototype)
                dtmfObject.hostState = dtmfState
                dtmfState.wrapperObject = dtmfObject
                sender.dtmfSender = dtmfState
                return .object(dtmfObject)
            }
            interface.method("getParameters", length: 0) { receiver, _ in
                let sender: ScriptRTCRtpSender = try require(receiver, expected: "RTCRtpSender")
                return try parametersObject(for: sender, in: context)
            }
            interface.method("setParameters", length: 1) { receiver, arguments in
                let sender: ScriptRTCRtpSender = try require(receiver, expected: "RTCRtpSender")
                return try promise(in: context) { promise in
                    guard let input = arguments.first, case .object = input else {
                        throw JSError.type("RTCRtpSendParameters is required")
                    }
                    let transactionID = try context.string(try context.property("transactionId", of: input))
                    try sender.setEncodings(
                        try parseEncodings(from: input, in: context),
                        transactionID: transactionID
                    )
                    try context.resolve(promise, with: .undefined)
                }
            }
            interface.method("replaceTrack", length: 1) { receiver, arguments in
                let sender: ScriptRTCRtpSender = try require(receiver, expected: "RTCRtpSender")
                return try promise(in: context) { promise in
                    let next: (object: JSObject, kind: String)?
                    switch arguments.first ?? .undefined {
                    case .null, .undefined: next = nil
                    case let value: next = try validateTrack(value)
                    }
                    try sender.replaceTrack(next?.object, kind: next?.kind)
                    try context.resolve(promise, with: .undefined)
                }
            }
            interface.method("setStreams", length: 0) { receiver, arguments in
                let sender: ScriptRTCRtpSender = try require(receiver, expected: "RTCRtpSender")
                sender.setStreams(try arguments.map(validateStream))
                return .undefined
            }
        }
        installCapabilities(on: prototype, in: context)
        return prototype
    }

    private static func installReceiver(in context: JSContext) -> JSObject {
        let prototype = context.installHostInterface("RTCRtpReceiver") { interface in
            interface.getter("track") { receiver in
                let state: ScriptRTCRtpReceiver = try require(receiver, expected: "RTCRtpReceiver")
                return state.trackObject.map(JSValue.object) ?? .null
            }
            interface.getter("transport") { receiver in
                let state: ScriptRTCRtpReceiver = try require(receiver, expected: "RTCRtpReceiver")
                return state.dtlsTransport.map(JSValue.object) ?? .null
            }
            interface.method("getParameters", length: 0) { _, _ in try emptyParametersObject(in: context) }
            interface.method("getContributingSources", length: 0) { _, _ in try context.makeArray([]) }
            interface.method("getSynchronizationSources", length: 0) { _, _ in try context.makeArray([]) }
        }
        installCapabilities(on: prototype, in: context)
        return prototype
    }

    private static func installTransceiver(in context: JSContext) -> JSObject {
        context.installHostInterface("RTCRtpTransceiver") { interface in
            interface.getter("mid") { receiver in
                let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                return state.mid.map(JSValue.string) ?? .null
            }
            interface.getter("sender") { receiver in
                let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                guard let object = state.sender.wrapperObject else {
                    throw JSError.host("Sender was released")
                }
                return .object(object)
            }
            interface.getter("receiver") { receiver in
                let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                guard let object = state.receiver.wrapperObject else {
                    throw JSError.host("Receiver was released")
                }
                return .object(object)
            }
            interface.accessor(
                "direction",
                get: { receiver in
                    let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                    return .string(state.direction)
                },
                set: { receiver, value in
                    let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                    try state.setDirection(context.string(value))
                }
            )
            interface.getter("currentDirection") { receiver in
                let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                return state.currentDirection.map(JSValue.string) ?? .null
            }
            interface.getter("stopped") { receiver in
                let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                return .boolean(state.stopped)
            }
            interface.method("stop", length: 0) { receiver, _ in
                let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                state.stop()
                return .undefined
            }
            interface.method("setCodecPreferences", length: 1) { receiver, arguments in
                let state: ScriptRTCRtpTransceiver = try require(receiver, expected: "RTCRtpTransceiver")
                guard let value = arguments.first else {
                    throw JSError.type("RTCRtpTransceiver.setCodecPreferences requires codecs")
                }
                try state.setCodecPreferences(try parseCodecPreferences(value, in: context))
                return .undefined
            }
        }
    }

    private static func parametersObject(for sender: ScriptRTCRtpSender, in context: JSContext) throws
        -> JSValue
    {
        let result = try context.makeObject()
        result["transactionId"] = .string(sender.transactionID)
        let encodings = try sender.encodings.map { encoding -> JSValue in
            let object = try context.makeObject()
            object["active"] = .boolean(encoding.active)
            if let rid = encoding.rid { object["rid"] = .string(rid) }
            if let maxBitrate = encoding.maxBitrate { object["maxBitrate"] = .number(Double(maxBitrate)) }
            if let maxFramerate = encoding.maxFramerate { object["maxFramerate"] = .number(maxFramerate) }
            if let scale = encoding.scaleResolutionDownBy { object["scaleResolutionDownBy"] = .number(scale) }
            return .object(object)
        }
        result["encodings"] = try context.makeArray(encodings)
        result["codecs"] = try context.makeArray([])
        result["headerExtensions"] = try context.makeArray([])
        result["rtcp"] = .object(try context.makeObject())
        return .object(result)
    }

    private static func emptyParametersObject(in context: JSContext) throws -> JSValue {
        let result = try context.makeObject()
        result["codecs"] = try context.makeArray([])
        result["headerExtensions"] = try context.makeArray([])
        result["encodings"] = try context.makeArray([])
        result["rtcp"] = .object(try context.makeObject())
        return .object(result)
    }

    private static func capabilitiesObject(
        for kind: String,
        in context: JSContext
    ) throws -> JSValue {
        guard let capabilities = ScriptRTCRtpCodecCapability.capabilities(for: kind) else {
            return .null
        }
        let result = try context.makeObject()
        result["codecs"] = try context.makeArray(
            capabilities.map { capability in
                .object(try codecObject(for: capability, in: context))
            }
        )
        result["headerExtensions"] = try context.makeArray([])
        return .object(result)
    }

    private static func installCapabilities(
        on prototype: JSObject,
        in context: JSContext
    ) {
        guard case .object(let constructor) = prototype["constructor"] else { return }
        constructor["getCapabilities"] = .object(
            context.makeHostFunction("getCapabilities", length: 1) { arguments in
                guard let value = arguments.first else { throw JSError.type("kind is required") }
                let kind = try context.string(value)
                return try capabilitiesObject(for: kind, in: context)
            }
        )
    }

    private static func codecObject(
        for capability: ScriptRTCRtpCodecCapability,
        in context: JSContext
    ) throws -> JSObject {
        let codec = try context.makeObject()
        codec["mimeType"] = .string(capability.mimeType)
        codec["clockRate"] = .number(Double(capability.clockRate))
        if let channels = capability.channels { codec["channels"] = .number(Double(channels)) }
        if let sdpFmtpLine = capability.sdpFmtpLine { codec["sdpFmtpLine"] = .string(sdpFmtpLine) }
        return codec
    }

    private static func parseCodecPreferences(
        _ value: JSValue,
        in context: JSContext
    ) throws -> [ScriptRTCRtpCodecCapability] {
        try context.iterate(value).map { value in
            guard case .object = value else {
                throw JSError.type("RTCRtpCodecCapability must be a dictionary")
            }
            let mimeType = try context.string(try context.property("mimeType", of: value))
            let clockRate = try unsignedInteger("clockRate", in: value, context: context, maximum: UInt32.max)
            let channelsValue = try context.property("channels", of: value)
            let channels: UInt16?
            switch channelsValue {
            case .undefined: channels = nil
            default:
                channels = UInt16(
                    try unsignedInteger(
                        "channels",
                        in: value,
                        context: context,
                        maximum: UInt32(UInt16.max)
                    )
                )
            }
            let formatValue = try context.property("sdpFmtpLine", of: value)
            let sdpFmtpLine: String?
            switch formatValue {
            case .undefined: sdpFmtpLine = nil
            default: sdpFmtpLine = try context.string(formatValue)
            }
            return .init(
                mimeType: mimeType,
                clockRate: UInt32(clockRate),
                channels: channels,
                sdpFmtpLine: sdpFmtpLine
            )
        }
    }

    private static func unsignedInteger(
        _ key: String,
        in value: JSValue,
        context: JSContext,
        maximum: UInt32
    ) throws -> UInt32 {
        let number = try context.number(try context.property(key, of: value))
        guard number.isFinite, number >= 0, number.rounded(.towardZero) == number,
            number <= Double(maximum)
        else { throw JSError.type("\(key) must be an unsigned integer") }
        return UInt32(number)
    }

    private static func parseEncodings(
        from parameters: JSValue,
        in context: JSContext
    ) throws -> [ScriptRTCRtpSender.Encoding] {
        let value = try context.property("encodings", of: parameters)
        guard case .undefined = value else {
            let entries = try context.iterate(value)
            guard !entries.isEmpty else {
                throw JSHostException(
                    "InvalidModificationError",
                    "RTCRtpSendParameters.encodings must not be empty"
                )
            }
            var seenRids = Set<String>()
            return try entries.map { entry in
                guard case .object = entry else {
                    throw JSError.type("RTCRtpEncodingParameters must be a dictionary")
                }
                let rid = try optionalString("rid", in: entry, context: context)
                if let rid, !seenRids.insert(rid).inserted {
                    throw JSHostException(
                        "InvalidModificationError",
                        "RTCRtpEncodingParameters.rid must be unique"
                    )
                }
                let active = try optionalBoolean("active", in: entry, context: context) ?? true
                let maxBitrate = try optionalNonNegativeInteger("maxBitrate", in: entry, context: context)
                let maxFramerate = try optionalNonNegativeNumber("maxFramerate", in: entry, context: context)
                let scale = try optionalNonNegativeNumber(
                    "scaleResolutionDownBy",
                    in: entry,
                    context: context
                )
                if let scale, scale < 1 {
                    throw JSHostException(
                        "RangeError",
                        "scaleResolutionDownBy must be greater than or equal to 1"
                    )
                }
                return ScriptRTCRtpSender.Encoding(
                    rid: rid,
                    active: active,
                    maxBitrate: maxBitrate,
                    maxFramerate: maxFramerate,
                    scaleResolutionDownBy: scale
                )
            }
        }
        return [ScriptRTCRtpSender.Encoding()]
    }

    private static func optionalString(_ key: String, in value: JSValue, context: JSContext) throws -> String?
    {
        let result = try context.property(key, of: value)
        switch result {
        case .undefined, .null: return nil
        default: return try context.string(result)
        }
    }

    private static func optionalBoolean(_ key: String, in value: JSValue, context: JSContext) throws -> Bool?
    {
        let result = try context.property(key, of: value)
        switch result {
        case .undefined: return nil
        default: return result.isTruthy
        }
    }

    private static func optionalNonNegativeInteger(
        _ key: String,
        in value: JSValue,
        context: JSContext
    ) throws -> Int? {
        let result = try context.property(key, of: value)
        guard case .undefined = result else {
            let number = try context.number(result)
            guard number.isFinite, number >= 0, number.rounded(.towardZero) == number,
                number <= Double(Int.max)
            else { throw JSError.type("\(key) must be a non-negative integer") }
            return Int(number)
        }
        return nil
    }

    private static func optionalNonNegativeNumber(
        _ key: String,
        in value: JSValue,
        context: JSContext
    ) throws -> Double? {
        let result = try context.property(key, of: value)
        guard case .undefined = result else {
            let number = try context.number(result)
            guard number.isFinite, number >= 0 else {
                throw JSError.type("\(key) must be a finite non-negative number")
            }
            return number
        }
        return nil
    }

    private static func promise(in context: JSContext, body: (JSHostPromise) throws -> Void) throws -> JSValue
    {
        let promise = try context.makePromise()
        do {
            try body(promise)
        } catch {
            try context.reject(promise, because: error)
        }
        return promise.value
    }

    private static func require<T: AnyObject>(_ value: JSValue, expected: String) throws -> T {
        guard case .object(let object) = value, let state = object.hostState as? T else {
            throw JSError.type("Expected an \\(expected)")
        }
        return state
    }
}
