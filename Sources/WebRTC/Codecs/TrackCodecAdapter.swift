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
    case video(RTCH264AccessUnit)

    public var codec: WebRTCCodec {
        switch self {
        case .audio(let frame): frame.codec
        case .video: .h264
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
        case h264(RTCH264Encoder)
        case unconfiguredH264(RTCH264EncoderConfiguration)
    }

    private var encoder: Encoder

    public var codec: WebRTCCodec {
        switch encoder {
        case .opus: .opus
        case .g711(let law): law.codec
        case .h264: .h264
        case .unconfiguredH264: .h264
        }
    }

    public init(audio codec: WebRTCCodec, channelCount: Int = 1, opusBitRate: Int = 32_000) throws {
        switch codec {
        case .opus:
            encoder = .opus(try RTCOpusEncoder(channelCount: channelCount, bitRate: opusBitRate))
        case .pcmu:
            guard channelCount == 1 else { throw WebRTCCodecError.invalidChannelCount(channelCount) }
            encoder = .g711(.muLaw)
        case .pcma:
            guard channelCount == 1 else { throw WebRTCCodecError.invalidChannelCount(channelCount) }
            encoder = .g711(.aLaw)
        case .h264:
            throw WebRTCCodecError.incompatibleFrame(codec)
        }
    }

    public init(h264 configuration: RTCH264EncoderConfiguration) throws {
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
            completion(.success(.audio(try encoder.encode(pcm, timestamp: timestamp))))
        case (.g711(let law), .audio(let pcm, let timestamp)):
            completion(.success(.audio(try G711Codec.encode(pcm, using: law, timestamp: timestamp))))
        case (.h264, .video(let frame)), (.unconfiguredH264, .video(let frame)):
            let encoder = try h264Encoder(for: frame)
            try encoder.encode(
                pixelBuffer: frame.pixelBuffer,
                timestamp: frame.timestamp,
                duration: frame.duration,
                forceKeyFrame: forceKeyFrame
            ) { result in
                completion(result.map(RTCEncodedTrackFrame.video))
            }
        case (.opus, .video), (.g711, .video), (.h264, .audio):
            throw WebRTCCodecError.incompatibleFrame(codec)
        case (.unconfiguredH264, .audio):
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
        case .opus, .g711:
            throw WebRTCCodecError.incompatibleFrame(codec)
        }
    }
}

/// Converts complete encoded access units into raw frames for the receiver's
/// media sink. A video decoder requires its negotiated or in-band SPS/PPS.
public final class RTCTrackDecoder {
    public typealias Completion = (Result<RTCTrackRawFrame, WebRTCCodecError>) -> Void

    private enum Decoder {
        case opus(RTCOpusDecoder)
        case g711(WebRTCCodec)
        case h264(RTCH264Decoder)
    }

    private let decoder: Decoder

    public init(audio codec: WebRTCCodec, channelCount: Int = 1) throws {
        switch codec {
        case .opus:
            decoder = .opus(try RTCOpusDecoder(channelCount: channelCount))
        case .pcmu, .pcma:
            guard channelCount == 1 else { throw WebRTCCodecError.invalidChannelCount(channelCount) }
            decoder = .g711(codec)
        case .h264:
            throw WebRTCCodecError.incompatibleFrame(codec)
        }
    }

    public init(h264ParameterSets: [Data]) throws {
        decoder = .h264(try RTCH264Decoder(parameterSets: h264ParameterSets))
    }

    public func decode(_ frame: RTCEncodedTrackFrame, completion: @escaping Completion) throws {
        switch (decoder, frame) {
        case (.opus(let decoder), .audio(let encoded)):
            completion(.success(.audio(try decoder.decode(encoded), timestamp: encoded.timestamp)))
        case (.g711(let codec), .audio(let encoded)):
            guard encoded.codec == codec else { throw WebRTCCodecError.incompatibleFrame(codec) }
            completion(.success(.audio(try G711Codec.decode(encoded), timestamp: encoded.timestamp)))
        case (.h264(let decoder), .video(let encoded)):
            try decoder.decode(encoded) { result in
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
        case (.opus, .video), (.g711, .video), (.h264, .audio):
            throw WebRTCCodecError.incompatibleFrame(frame.codec)
        }
    }

    public func finish() throws {
        if case .h264(let decoder) = decoder { try decoder.finish() }
    }

    public func close() {
        if case .h264(let decoder) = decoder { decoder.close() }
    }
}
