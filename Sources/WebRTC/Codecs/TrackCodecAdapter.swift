import CoreVideo
import Foundation

/// A captured video frame before encoding. This value remains on its capture
/// or media queue. `CVPixelBuffer` is deliberately not `Sendable`.
public struct RTCVideoFrame {
    public let pixelBuffer: CVPixelBuffer
    public let timestamp: RTCMediaTime
    public let duration: RTCMediaTime?

    public init(pixelBuffer: CVPixelBuffer, timestamp: RTCMediaTime, duration: RTCMediaTime? = nil) {
        self.pixelBuffer = pixelBuffer
        self.timestamp = timestamp
        self.duration = duration
    }
}

/// A raw capture or decoded output frame. It is restricted to the media queue.
public enum RTCTrackRawFrame {
    case audio(RTCPCMFrame, timestamp: UInt32)
    case video(RTCVideoFrame)
}

/// A complete encoded frame before packetization. It is safe to hand from a
/// media queue to the transport coordinator. H.264 NAL packet framing remains
/// the RTP layer's responsibility.
public enum RTCEncodedTrackFrame: Sendable, Equatable {
    case audio(RTCEncodedAudioFrame)
    case h264(RTCH264AccessUnit)
    case vp8(RTPFrame)

    public var codec: WebRTCCodec {
        switch self {
        case .audio(let frame): frame.codec
        case .h264: .h264
        case .vp8: .vp8
        }
    }
}

/// Converts raw captured samples to access units for the transport. Instances
/// are intentionally non-Sendable and must be used from one media queue.
public final class RTCTrackEncoder {
    public typealias Completion = (Result<RTCEncodedTrackFrame, WebRTCCodecError>) -> Void

    private enum Encoder {
        case opus(RTCOpusEncoder)
        case g711(G711Codec.Law)
        case vp8(RTCVP8Encoder)
        case h264(RTCH264Encoder)
        case unconfiguredH264(RTCH264EncoderConfiguration)
    }

    private var encoder: Encoder
    private var pendingSamples: [Int16] = []
    private var pendingTimestamp: UInt32 = 0
    private let audioFormat: (sampleRate: Int, channelCount: Int)?

    public var codec: WebRTCCodec {
        switch encoder {
        case .opus: .opus
        case .g711(let law): law.codec
        case .h264, .unconfiguredH264: .h264
        case .vp8: .vp8
        }
    }

    public init(audio codec: WebRTCCodec, channelCount: Int = 1, opusBitRate: Int = 32_000) throws {
        switch codec {
        case .opus:
            encoder = .opus(try RTCOpusEncoder(channelCount: channelCount, bitRate: opusBitRate))
            audioFormat = (sampleRate: 48_000, channelCount: channelCount)
        case .pcmu:
            guard channelCount == 1 else { throw WebRTCCodecError.invalidChannelCount(channelCount) }
            encoder = .g711(.muLaw)
            audioFormat = (sampleRate: 8_000, channelCount: 1)
        case .pcma:
            guard channelCount == 1 else { throw WebRTCCodecError.invalidChannelCount(channelCount) }
            encoder = .g711(.aLaw)
            audioFormat = (sampleRate: 8_000, channelCount: 1)
        case .h264, .vp8:
            throw WebRTCCodecError.incompatibleFrame(codec)
        }
    }

    public init(vp8: RTCVP8Encoder) {
        audioFormat = nil
        encoder = .vp8(vp8)
    }

    public init(h264 configuration: RTCH264EncoderConfiguration) throws {
        audioFormat = nil
        if configuration.width != nil {
            encoder = .h264(try RTCH264Encoder(configuration: configuration))
        } else {
            encoder = .unconfiguredH264(configuration)
        }
    }

    public func encode(
        _ frame: RTCTrackRawFrame,
        forceKeyFrame: Bool = false,
        completion: @escaping Completion
    ) throws {
        switch (encoder, frame) {
        case (.opus(let encoder), .audio(let pcm, let timestamp)):
            let input = try normalizedAudio(pcm)
            let channels = input.channelCount
            let packetSize = RTCOpusEncoder.framesPerPacket * channels
            if pendingSamples.isEmpty {
                pendingTimestamp = Self.scale(timestamp, from: pcm.sampleRate, to: input.sampleRate)
            }
            // Capture callbacks and Opus access units have independent boundaries.
            // Keep partial audio and the time of its first sample for the next pull.
            var remaining = input.samples[...]
            while !remaining.isEmpty {
                let chunk = remaining.prefix(packetSize - pendingSamples.count)
                pendingSamples.append(contentsOf: chunk)
                remaining = remaining.dropFirst(chunk.count)
                if pendingSamples.count == packetSize {
                    let packet = try RTCPCMFrame(
                        samples: pendingSamples,
                        sampleRate: input.sampleRate,
                        channelCount: channels
                    )
                    let start = pendingTimestamp
                    pendingSamples.removeAll(keepingCapacity: true)
                    pendingTimestamp &+= UInt32(packet.frameCount)
                    completion(.success(.audio(try encoder.encode(packet, timestamp: start))))
                }
            }
        case (.g711(let law), .audio(let pcm, let timestamp)):
            let input = try normalizedAudio(pcm)
            let start = Self.scale(timestamp, from: pcm.sampleRate, to: input.sampleRate)
            completion(.success(.audio(try G711Codec.encode(input, using: law, timestamp: start))))
        case (.vp8(let encoder), .video(let frame)):
            completion(.success(.vp8(try encoder.encode(frame, forceKeyFrame: forceKeyFrame))))
        case (.h264, .video(let frame)), (.unconfiguredH264, .video(let frame)):
            let encoder = try h264Encoder(for: frame)
            try encoder.encode(
                pixelBuffer: frame.pixelBuffer,
                timestamp: frame.timestamp,
                duration: frame.duration,
                forceKeyFrame: forceKeyFrame
            ) { result in
                completion(result.map(RTCEncodedTrackFrame.h264))
            }
        default:
            throw WebRTCCodecError.incompatibleFrame(codec)
        }
    }

    public func finish() throws {
        if case .h264(let encoder) = encoder { try encoder.finish() }
    }

    public func close() {
        if case .h264(let encoder) = encoder { encoder.close() }
    }

    private func h264Encoder(for frame: RTCVideoFrame) throws -> RTCH264Encoder {
        switch encoder {
        case .h264(let encoder):
            return encoder
        case .unconfiguredH264(let configuration):
            let resolution = try configuration.resolved(
                width: CVPixelBufferGetWidth(frame.pixelBuffer),
                height: CVPixelBufferGetHeight(frame.pixelBuffer)
            )
            let created = try RTCH264Encoder(configuration: configuration, resolution: resolution)
            encoder = .h264(created)
            return created
        case .opus, .g711, .vp8:
            throw WebRTCCodecError.incompatibleFrame(codec)
        }
    }

    private static func scale(_ timestamp: UInt32, from source: Int, to target: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: UInt64(timestamp) * UInt64(target) / UInt64(source))
    }

    private func normalizedAudio(_ pcm: RTCPCMFrame) throws -> RTCPCMFrame {
        guard let audioFormat else { throw WebRTCCodecError.incompatibleFrame(codec) }
        return try pcm.converting(
            sampleRate: audioFormat.sampleRate,
            channelCount: audioFormat.channelCount
        )
    }
}

extension RTCPCMFrame {
    /// Converts an interleaved capture frame to a codec's required PCM format.
    /// The timestamp remains outside this type because RTP timestamps belong to
    /// the negotiated media clock, rather than the capture device clock.
    func converting(sampleRate targetRate: Int, channelCount targetChannels: Int) throws -> RTCPCMFrame {
        guard targetRate > 0 else { throw WebRTCCodecError.invalidSampleRate(targetRate) }
        guard targetChannels > 0 else { throw WebRTCCodecError.invalidChannelCount(targetChannels) }
        guard frameCount > 0 else { throw WebRTCCodecError.invalidFrameSize(0) }
        if sampleRate == targetRate, channelCount == targetChannels { return self }

        let targetFrames = Int(
            (Double(frameCount) * Double(targetRate) / Double(sampleRate)).rounded(.toNearestOrAwayFromZero)
        )
        guard targetFrames > 0 else { throw WebRTCCodecError.invalidFrameSize(targetFrames) }

        var converted = [Int16]()
        converted.reserveCapacity(targetFrames * targetChannels)
        for targetIndex in 0..<targetFrames {
            let sourcePosition = Double(targetIndex) * Double(sampleRate) / Double(targetRate)
            let lower = min(Int(sourcePosition), frameCount - 1)
            let upper = min(lower + 1, frameCount - 1)
            let fraction = sourcePosition - Double(lower)
            for channel in 0..<targetChannels {
                let before = sample(at: lower, channel: channel, mixToMono: targetChannels == 1)
                let after = sample(at: upper, channel: channel, mixToMono: targetChannels == 1)
                converted.append(Int16((before + (after - before) * fraction).rounded()))
            }
        }
        return try RTCPCMFrame(samples: converted, sampleRate: targetRate, channelCount: targetChannels)
    }

    private func sample(at frame: Int, channel: Int, mixToMono: Bool) -> Double {
        let offset = frame * channelCount
        if mixToMono && channelCount > 1 {
            return samples[offset..<(offset + channelCount)].reduce(0.0) { $0 + Double($1) }
                / Double(channelCount)
        }
        return Double(samples[offset + min(channel, channelCount - 1)])
    }
}

/// Converts complete encoded access units into raw frames for the receiver's
/// media sink. A video decoder requires its negotiated or in-band SPS/PPS.
public final class RTCTrackDecoder {
    public typealias Completion = (Result<RTCTrackRawFrame, WebRTCCodecError>) -> Void

    private enum Decoder {
        case opus(RTCOpusDecoder)
        case g711(WebRTCCodec)
        case h264(RTCH264Decoder, parameterSets: [Data])
        case closedH264
        case vp8(RTCVP8Decoder)
    }

    private var decoder: Decoder

    public init(audio codec: WebRTCCodec, channelCount: Int = 1) throws {
        switch codec {
        case .opus:
            decoder = .opus(try RTCOpusDecoder(channelCount: channelCount))
        case .pcmu, .pcma:
            guard channelCount == 1 else { throw WebRTCCodecError.invalidChannelCount(channelCount) }
            decoder = .g711(codec)
        case .h264, .vp8:
            throw WebRTCCodecError.incompatibleFrame(codec)
        }
    }

    public init(vp8: RTCVP8Decoder) {
        decoder = .vp8(vp8)
    }

    public init(h264ParameterSets: [Data]) throws {
        decoder = .h264(
            try RTCH264Decoder(parameterSets: h264ParameterSets),
            parameterSets: h264ParameterSets
        )
    }

    public func decode(_ frame: RTCEncodedTrackFrame, completion: @escaping Completion) throws {
        switch (decoder, frame) {
        case (.opus(let decoder), .audio(let encoded)):
            completion(.success(.audio(try decoder.decode(encoded), timestamp: encoded.timestamp)))
        case (.g711(let codec), .audio(let encoded)):
            guard encoded.codec == codec else { throw WebRTCCodecError.incompatibleFrame(codec) }
            completion(.success(.audio(try G711Codec.decode(encoded), timestamp: encoded.timestamp)))
        case (.vp8(let decoder), .vp8(let encoded)):
            if let decoded = try decoder.decode(encoded) {
                completion(.success(.video(decoded)))
            }
        case (.closedH264, .h264):
            throw WebRTCCodecError.unavailable(.h264)
        case (.h264(let current, let parameterSets), .h264(let encoded)):
            // Resolution changes can arrive on the same negotiated stream.
            // Drain the old session before presenting the new keyframe.
            let active: RTCH264Decoder
            if encoded.isKeyFrame, !encoded.parameterSets.isEmpty, encoded.parameterSets != parameterSets {
                active = try RTCH264Decoder(parameterSets: encoded.parameterSets)
                current.close()
                decoder = .h264(active, parameterSets: encoded.parameterSets)
            } else {
                active = current
            }
            try active.decode(encoded) { result in
                completion(
                    result.map {
                        RTCTrackRawFrame.video(
                            RTCVideoFrame(
                                pixelBuffer: $0,
                                timestamp: encoded.timestamp,
                                duration: encoded.duration
                            )
                        )
                    }
                )
            }
        default:
            throw WebRTCCodecError.incompatibleFrame(frame.codec)
        }
    }

    public func finish() throws {
        if case .h264(let decoder, _) = decoder { try decoder.finish() }
    }

    public func close() {
        if case .h264(let current, _) = decoder {
            decoder = .closedH264
            current.close()
        }
    }
}
