import Foundation
import JavaScript
import WebRTC

/// Connects document-owned media tracks to the encoded WebRTC transport without
/// allowing JavaScript objects to escape onto capture or codec queues.
final class ScriptRTCMediaBridge {
    private final class Endpoint: @unchecked Sendable {
        let mid: String
        let codec: RTPCodec
        let transport: PeerTransport
        let inboundSink: ScriptMediaIncomingFrameSink?
        private let lock = NSLock()
        private var encoder: RTCTrackEncoder?
        private var needsKeyFrame = true
        let localSSRC: UInt32
        let remoteSSRC: UInt32?
        let receiverID: ObjectIdentifier?

        // Each stream has its own serial decoder. Video reconstruction must
        // never block the document thread, the encoder, or audio playback.
        private let decodeQueue = DispatchQueue(label: "WebRTC.receive", qos: .userInitiated)
        private var receivedCodec: RTPCodec?
        private var audioDecoder: RTCTrackDecoder?
        private var vp8Decoder: RTCVP8Decoder?
        private var waitingForKeyFrame = false
        private var h264Decoder: RTCTrackDecoder?
        private var h264Assembler: RTCH264AccessUnitAssembler?

        init(
            mid: String,
            codec: RTPCodec,
            localSSRC: UInt32,
            remoteSSRC: UInt32?,
            transport: PeerTransport,
            inboundSink: ScriptMediaIncomingFrameSink?,
            receiverID: ObjectIdentifier?
        ) {
            self.mid = mid
            self.codec = codec
            self.transport = transport
            self.inboundSink = inboundSink
            self.receiverID = receiverID
            self.localSSRC = localSSRC
            self.remoteSSRC = remoteSSRC
        }

        func requestKeyFrame() {
            lock.withLock { needsKeyFrame = true }
        }

        func encode(_ raw: RTCTrackRawFrame) {
            lock.lock()
            defer { lock.unlock() }
            do {
                if encoder == nil { encoder = try Self.makeEncoder(for: raw, codec: codec) }
                try encoder?.encode(raw, forceKeyFrame: needsKeyFrame) { [weak self] result in
                    guard let self, case .success(let encoded) = result else { return }
                    self.send(encoded)
                }
                needsKeyFrame = false
            } catch {
                // Codec errors are local media failures. The transport remains
                // valid for later frames (for example after a capture format change).
            }
        }

        func receive(_ frame: RTPFrame) {
            guard inboundSink != nil else { return }
            decodeQueue.async { [weak self] in self?.decode(frame) }
        }

        private func decode(_ frame: RTPFrame) {
            let format = frame.receivedCodec ?? codec
            if receivedCodec != format {
                receivedCodec = format
                audioDecoder = nil
                h264Decoder = nil
                h264Assembler = nil
                vp8Decoder = nil
                waitingForKeyFrame = false
            }
            do {
                if format.isVP8 {
                    if waitingForKeyFrame, frame.payload.first.map({ $0 & 1 == 0 }) != true { return }
                    if vp8Decoder == nil { vp8Decoder = RTCVP8Decoder() }
                    if let decoded = try vp8Decoder?.decode(frame) {
                        inboundSink?.deliver(.video(decoded))
                    }
                    waitingForKeyFrame = false
                    return
                }
                if format.isAudio, let kind = Self.codecKind(for: format) {
                    if audioDecoder == nil {
                        audioDecoder = try RTCTrackDecoder(
                            audio: kind,
                            channelCount: Int(format.channels ?? 1)
                        )
                    }
                    let encoded = RTCEncodedAudioFrame(
                        codec: kind,
                        timestamp: frame.timestamp,
                        sampleCount: audioSampleCount(for: frame, codec: format),
                        data: frame.payload
                    )
                    try audioDecoder?.decode(.audio(encoded)) { [weak sink = inboundSink] result in
                        if case .success(let raw) = result { sink?.deliver(raw) }
                    }
                    return
                }
                if h264Assembler == nil, format.isH264, let remoteSSRC {
                    h264Assembler = try RTCH264AccessUnitAssembler(mid: mid, ssrc: remoteSSRC)
                }
                guard var assembler = h264Assembler else { return }
                let events = try assembler.append(frame)
                h264Assembler = assembler
                for event in events {
                    guard case .accessUnit(let accessUnit) = event else { continue }
                    if h264Decoder == nil, let parameters = assembler.parameterSets {
                        h264Decoder = try RTCTrackDecoder(h264ParameterSets: parameters)
                    }
                    try h264Decoder?.decode(.video(accessUnit)) { [weak sink = inboundSink] result in
                        if case .success(let raw) = result { sink?.deliver(raw) }
                    }
                }
            } catch {
                guard format.isVP8 else { return }
                vp8Decoder = nil
                guard !waitingForKeyFrame, format.supportsPictureLossIndication, let remoteSSRC else {
                    return
                }
                waitingForKeyFrame = true
                transport.submit(
                    .sendRTCP(
                        mid: mid,
                        packet: .pictureLossIndication(
                            senderSSRC: localSSRC,
                            mediaSSRC: remoteSSRC
                        )
                    )
                )
            }
        }

        private func send(_ encoded: RTCEncodedTrackFrame) {
            switch encoded {
            case .audio(let frame):
                transport.submit(
                    .sendMedia(
                        mid: mid,
                        frame: .init(
                            timestamp: frame.timestamp,
                            duration: UInt32(clamping: frame.sampleCount),
                            payload: frame.data
                        )
                    )
                )
            case .video(let accessUnit):
                let timestamp = Self.videoTimestamp(accessUnit.timestamp)
                let duration = accessUnit.duration.map(Self.videoTimestamp)
                // VideoToolbox returns the SPS/PPS separately. Send them in-band
                // before the picture so the receiver can initialize its decoder.
                let units = accessUnit.parameterSets + accessUnit.nalUnits
                for (index, nalUnit) in units.enumerated() {
                    transport.submit(
                        .sendMedia(
                            mid: mid,
                            frame: .init(
                                timestamp: timestamp,
                                duration: duration,
                                payload: nalUnit,
                                marker: index == units.count - 1
                            )
                        )
                    )
                }
            }
        }

        private func audioSampleCount(for frame: RTPFrame, codec: RTPCodec) -> Int {
            switch codec.mimeType.lowercased() {
            case "audio/pcmu", "audio/pcma": return frame.payload.count / Int(codec.channels ?? 1)
            case "audio/opus": return Self.opusSampleCount(frame.payload)
            default: return 0
            }
        }

        private static func opusSampleCount(_ payload: Data) -> Int {
            guard let toc = payload.first else { return 0 }
            let configuration = Int(toc >> 3)
            let samples =
                configuration < 12
                ? [480, 960, 1_920, 2_880][configuration & 3]
                : configuration < 16
                    ? [480, 960][configuration & 1]
                    : [120, 240, 480, 960][configuration & 3]
            let frames: Int
            switch toc & 3 {
            case 0: frames = 1
            case 1, 2: frames = 2
            default: frames = payload.count > 1 ? Int(payload[1] & 0x3F) : 0
            }
            return samples * frames
        }

        private static func makeEncoder(for frame: RTCTrackRawFrame, codec: RTPCodec) throws
            -> RTCTrackEncoder
        {
            switch frame {
            case .audio:
                guard let kind = codecKind(for: codec) else { throw WebRTCCodecError.unavailable(.opus) }
                return try RTCTrackEncoder(audio: kind, channelCount: Int(codec.channels ?? 1))
            case .video:
                guard codec.isH264 else { throw RTPError.unsupportedCodec }
                return try RTCTrackEncoder(h264: .init())
            }
        }

        private static func codecKind(for codec: RTPCodec) -> WebRTCCodec? {
            switch codec.mimeType.lowercased() {
            case "audio/opus": .opus
            case "audio/pcmu": .pcmu
            case "audio/pcma": .pcma
            case "video/h264": .h264
            default: nil
            }
        }

        private static func videoTimestamp(_ time: RTCMediaTime) -> UInt32 {
            UInt32(
                truncatingIfNeeded: time.value.multipliedReportingOverflow(by: 90_000).partialValue
                    / Int64(time.timescale)
            )
        }
    }

    private let transport: PeerTransport
    private var endpoints: [String: Endpoint] = [:]
    private var activeMids: Set<String> = []
    private var outgoingTracks: [String: (track: ScriptMediaTrack, owner: JSObject)] = [:]

    init(transport: PeerTransport) { self.transport = transport }

    func configure(
        mid: String,
        codec: RTPCodec,
        localSSRC: UInt32 = 0,
        remoteSSRC: UInt32?,
        sender: ScriptRTCRtpSender,
        receiver: ScriptRTCRtpReceiver,
        sends: Bool,
        receives: Bool
    ) {
        let receiverTrack = receiver.trackObject?.hostState as? ScriptMediaTrack
        let receiverID = receives ? receiverTrack.map(ObjectIdentifier.init) : nil
        let sendingTrack = sends && codec.canEncode ? sender.trackObject?.hostState as? ScriptMediaTrack : nil
        // Adding another MID should not discard an existing stream's reference
        // pictures or interrupt capture on an unchanged transceiver.
        if let current = endpoints[mid], current.codec == codec, current.localSSRC == localSSRC,
            current.remoteSSRC == remoteSSRC, current.receiverID == receiverID,
            outgoingTracks[mid]?.track === sendingTrack,
            sendingTrack == nil || outgoingTracks[mid]?.owner === sender.wrapperObject
        {
            return
        }
        receiver.setAudioSource(receives ? remoteSSRC : nil)
        let sink =
            receives
            ? receiverTrack?.makeIncomingFrameSink(audioStatistics: receiver.audioStatistics?.counters) : nil
        if !receives { receiverTrack?.removeIncomingFrameSink() }
        let endpoint = Endpoint(
            mid: mid,
            codec: codec,
            localSSRC: localSSRC,
            remoteSSRC: remoteSSRC,
            transport: transport,
            inboundSink: sink,
            receiverID: receiverID
        )
        endpoints[mid] = endpoint
        if let previous = outgoingTracks.removeValue(forKey: mid) {
            previous.track.removeOutgoingFrameHandler(for: previous.owner)
        }
        if let senderObject = sender.wrapperObject, let sendingTrack {
            outgoingTracks[mid] = (sendingTrack, senderObject)
            if activeMids.contains(mid) { startSending(mid: mid) }
        }
    }

    // Starting the encoder before the transport is active loses the first
    // random-access picture. Retain the track across transport restarts.
    func transportStateChanged(mid: String, state: PeerTransport.MediaState) {
        switch state {
        case .active:
            guard endpoints[mid] != nil, activeMids.insert(mid).inserted else { return }
            startSending(mid: mid)
        case .stopped:
            activeMids.remove(mid)
            if let outgoing = outgoingTracks[mid] {
                outgoing.track.removeOutgoingFrameHandler(for: outgoing.owner)
            }
        }
    }

    private func startSending(mid: String) {
        guard let outgoing = outgoingTracks[mid], let endpoint = endpoints[mid] else { return }
        endpoint.requestKeyFrame()
        outgoing.track.setOutgoingFrameHandler(for: outgoing.owner) { [weak endpoint] raw in
            endpoint?.encode(raw)
        }
    }

    func receive(_ frame: RTPFrame, mid: String) { endpoints[mid]?.receive(frame) }

    func requestKeyFrame(mid: String) { endpoints[mid]?.requestKeyFrame() }

    func remove(mid: String, sender: ScriptRTCRtpSender?, receiver: ScriptRTCRtpReceiver?) {
        activeMids.remove(mid)
        if let outgoing = outgoingTracks.removeValue(forKey: mid) {
            outgoing.track.removeOutgoingFrameHandler(for: outgoing.owner)
        } else if let senderObject = sender?.wrapperObject,
            let senderTrack = sender?.trackObject?.hostState as? ScriptMediaTrack
        {
            senderTrack.removeOutgoingFrameHandler(for: senderObject)
        }
        receiver?.setAudioSource(nil)
        (receiver?.trackObject?.hostState as? ScriptMediaTrack)?.removeIncomingFrameSink()
        endpoints[mid] = nil
        transport.submit(.stopMedia(mid: mid))
    }

    func close(_ transceivers: [ScriptRTCRtpTransceiver]) {
        for transceiver in transceivers {
            if let mid = transceiver.mid {
                remove(mid: mid, sender: transceiver.sender, receiver: transceiver.receiver)
            }
        }
        endpoints.removeAll()
    }
}
