import Foundation

/// Codecs currently negotiated by the WebRTC media transport.
///
/// Payload packetization is deliberately kept in the RTP layer. Values here
/// represent complete codec access units only.
public enum WebRTCCodec: String, CaseIterable, Sendable, Hashable {
    case opus
    case pcmu
    case pcma
    case h264
    case vp8

    /// The static RTP payload type when one is assigned by RFC 3551.
    public var staticPayloadType: UInt8? {
        switch self {
        case .pcmu: 0
        case .pcma: 8
        case .opus, .h264, .vp8: nil
        }
    }
}

public enum WebRTCCodecError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidSampleRate(Int)
    case invalidChannelCount(Int)
    case invalidFrameSize(Int)
    case invalidMediaTime
    case unconfiguredVideoDimensions
    case frameDimensionsMismatch(expectedWidth: Int, expectedHeight: Int, actualWidth: Int, actualHeight: Int)
    case unavailable(WebRTCCodec)
    case incompatibleFrame(WebRTCCodec)
    case malformedAccessUnit
    case noOutput(WebRTCCodec)
    case native(status: Int32)

    public var description: String {
        switch self {
        case .invalidSampleRate(let value): "Unsupported sample rate \(value)"
        case .invalidChannelCount(let value): "Unsupported channel count \(value)"
        case .invalidFrameSize(let value): "Invalid audio frame size \(value)"
        case .invalidMediaTime: "Invalid media timestamp"
        case .unconfiguredVideoDimensions: "Video dimensions have not been configured"
        case .frameDimensionsMismatch(
            let expectedWidth,
            let expectedHeight,
            let actualWidth,
            let actualHeight
        ):
            "Video dimensions changed from \(expectedWidth)x\(expectedHeight) to \(actualWidth)x\(actualHeight)"
        case .unavailable(let codec): "\(codec.rawValue) is unavailable on this system"
        case .incompatibleFrame(let codec): "Frame is incompatible with \(codec.rawValue)"
        case .malformedAccessUnit: "Malformed codec access unit"
        case .noOutput(let codec): "\(codec.rawValue) produced no access unit"
        case .native(let status): "Native codec error \(status)"
        }
    }
}

/// A complete encoded audio access unit. Its timestamp is in the codec clock
/// rate, as required by RTP, while `sampleCount` remains useful for playout.
public struct RTCEncodedAudioFrame: Sendable, Equatable {
    public let codec: WebRTCCodec
    public let timestamp: UInt32
    public let sampleCount: Int
    public let data: Data

    public init(codec: WebRTCCodec, timestamp: UInt32, sampleCount: Int, data: Data) {
        self.codec = codec
        self.timestamp = timestamp
        self.sampleCount = sampleCount
        self.data = data
    }
}

/// Signed interleaved PCM suitable for the AudioToolbox adapter.
public struct RTCPCMFrame: Sendable, Equatable {
    public let samples: [Int16]
    public let sampleRate: Int
    public let channelCount: Int

    public init(samples: [Int16], sampleRate: Int, channelCount: Int) throws {
        guard sampleRate > 0 else { throw WebRTCCodecError.invalidSampleRate(sampleRate) }
        guard channelCount > 0 else { throw WebRTCCodecError.invalidChannelCount(channelCount) }
        guard samples.count.isMultiple(of: channelCount) else {
            throw WebRTCCodecError.invalidFrameSize(samples.count)
        }
        self.samples = samples
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }

    public var frameCount: Int { samples.count / channelCount }
}
