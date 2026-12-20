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
        private var audioDecoder: RTCTrackDecoder?
        private var h264Decoder: RTCTrackDecoder?
        private var h264Assembler: RTCH264AccessUnitAssembler?
        private var previousAudioTimestamp: UInt32?

        init(
            mid: String,
            codec: RTPCodec,
            remoteSSRC: UInt32?,
            transport: PeerTransport,
            inboundSink: ScriptMediaIncomingFrameSink?,
            receives: Bool
        ) {
            self.mid = mid
            self.codec = codec
            self.transport = transport
            self.inboundSink = inboundSink
            guard receives else { return }
            if codec.isH264, let remoteSSRC {
                h264Assembler = try? RTCH264AccessUnitAssembler(mid: mid, ssrc: remoteSSRC)
            } else if codec.isAudio, let kind = Self.codecKind(for: codec) {
                audioDecoder = try? RTCTrackDecoder(
                    audio: kind,
                    channelCount: Int(codec.channels ?? 1)
                )
            }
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
            lock.lock()
            defer { lock.unlock() }
            do {
                if codec.isAudio, let audioDecoder {
                    guard let kind = Self.codecKind(for: codec) else { return }
                    let encoded = RTCEncodedAudioFrame(
                        codec: kind,
                        timestamp: frame.timestamp,
                        sampleCount: audioSampleCount(for: frame),
                        data: frame.payload
                    )
                    try audioDecoder.decode(.audio(encoded)) { [weak sink = inboundSink] result in
                        if case .success(let raw) = result { sink?.deliver(raw) }
                    }
                    return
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
                // A corrupt frame is discarded by the codec boundary; it must
                // never enter the document realm as a JavaScript exception.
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

        private func audioSampleCount(for frame: RTPFrame) -> Int {
            defer { previousAudioTimestamp = frame.timestamp }
            if let duration = frame.duration { return Int(duration) }
            if let previousAudioTimestamp { return Int(frame.timestamp &- previousAudioTimestamp) }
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
            case .audio(let pcm, _):
                guard let kind = codecKind(for: codec) else { throw WebRTCCodecError.unavailable(.opus) }
                return try RTCTrackEncoder(audio: kind, channelCount: pcm.channelCount)
            case .video:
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
        remoteSSRC: UInt32?,
        sender: ScriptRTCRtpSender,
        receiver: ScriptRTCRtpReceiver,
        sends: Bool,
        receives: Bool
    ) {
        guard ["audio/opus", "audio/pcmu", "audio/pcma", "video/h264"].contains(codec.mimeType.lowercased())
        else {
            return
        }
        let receiverTrack = receiver.trackObject?.hostState as? ScriptMediaTrack
        let sink = receives ? receiverTrack.map { $0.makeIncomingFrameSink() } : nil
        if !receives { receiverTrack?.removeIncomingFrameSink() }
        let endpoint = Endpoint(
            mid: mid,
            codec: codec,
            remoteSSRC: remoteSSRC,
            transport: transport,
            inboundSink: sink,
            receives: receives
        )
        endpoints[mid] = endpoint
        if let previous = outgoingTracks.removeValue(forKey: mid) {
            previous.track.removeOutgoingFrameHandler(for: previous.owner)
        }
        if sends, let senderObject = sender.wrapperObject,
            let senderTrack = sender.trackObject?.hostState as? ScriptMediaTrack
        {
            outgoingTracks[mid] = (senderTrack, senderObject)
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

    func remove(mid: String, sender: ScriptRTCRtpSender?, receiver: ScriptRTCRtpReceiver?) {
        activeMids.remove(mid)
        if let outgoing = outgoingTracks.removeValue(forKey: mid) {
            outgoing.track.removeOutgoingFrameHandler(for: outgoing.owner)
        } else if let senderObject = sender?.wrapperObject,
            let senderTrack = sender?.trackObject?.hostState as? ScriptMediaTrack
        {
            senderTrack.removeOutgoingFrameHandler(for: senderObject)
        }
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
