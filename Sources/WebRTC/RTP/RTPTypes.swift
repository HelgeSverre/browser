import Foundation

/// A media format negotiated for one RTP m-line.
public struct RTPCodec: Sendable, Hashable {
    public let mimeType: String
    public let clockRate: UInt32
    public let channels: UInt16?
    public let payloadType: UInt8
    public let formatParameters: [String: String]
    public let supportsPictureLossIndication: Bool

    public init(
        mimeType: String,
        clockRate: UInt32,
        channels: UInt16? = nil,
        payloadType: UInt8,
        formatParameters: [String: String] = [:],
        supportsPictureLossIndication: Bool = false
    ) {
        self.mimeType = mimeType.lowercased()
        self.clockRate = clockRate
        self.channels = channels
        self.payloadType = payloadType
        self.formatParameters = formatParameters
        self.supportsPictureLossIndication = supportsPictureLossIndication
    }

    public static let opus = RTPCodec(
        mimeType: "audio/opus",
        clockRate: 48_000,
        channels: 2,
        payloadType: 111
    )
    public static let pcmu = RTPCodec(mimeType: "audio/PCMU", clockRate: 8_000, channels: 1, payloadType: 0)
    public static let pcma = RTPCodec(mimeType: "audio/PCMA", clockRate: 8_000, channels: 1, payloadType: 8)
    public static let h264 = RTPCodec(
        mimeType: "video/H264",
        clockRate: 90_000,
        payloadType: 96,
        formatParameters: ["packetization-mode": "1", "profile-level-id": "42e01f"]
    )

    public static let vp8 = RTPCodec(mimeType: "video/VP8", clockRate: 90_000, payloadType: 97)

    package static func supported(for kind: RTCSDPMediaKind) -> [Self] {
        switch kind {
        case .audio: [.opus, .pcmu, .pcma]
        case .video: [.h264, .vp8]
        case .application, .unknown: []
        }
    }

    public var isVP8: Bool { mimeType == "video/vp8" }
    public var isH264: Bool { mimeType == "video/h264" }
    public var isAudio: Bool { mimeType.hasPrefix("audio/") }
    public var canEncode: Bool {
        isH264 || isVP8 || mimeType == "audio/opus" || mimeType == "audio/pcmu" || mimeType == "audio/pcma"
    }
}

/// Codec descriptions and transport identifiers from one negotiated SDP media section.
public struct NegotiatedMediaSection: Sendable, Hashable {
    public let mid: String
    public let mediaType: MediaType
    public let codecs: [RTPCodec]
    public let rtcpMux: Bool
    public let localSSRC: UInt32
    public let remoteSSRC: UInt32?

    public enum MediaType: String, Sendable, Hashable { case audio, video }

    public init(
        mid: String,
        mediaType: MediaType,
        codecs: [RTPCodec],
        rtcpMux: Bool = true,
        localSSRC: UInt32,
        remoteSSRC: UInt32? = nil
    ) {
        self.mid = mid
        self.mediaType = mediaType
        self.codecs = codecs
        self.rtcpMux = rtcpMux
        self.localSSRC = localSSRC
        self.remoteSSRC = remoteSSRC
    }
}

/// Media supplied by a capture or decoder without any JavaScript or socket dependency.
public struct RTPFrame: Sendable, Equatable {
    public let timestamp: UInt32
    public let duration: UInt32?
    public let payload: Data
    public let marker: Bool
    /// Set on arrival. A peer may send any payload negotiated for this section.
    public internal(set) var receivedCodec: RTPCodec?

    public init(timestamp: UInt32, duration: UInt32? = nil, payload: Data, marker: Bool = true) {
        self.timestamp = timestamp
        self.duration = duration
        self.payload = payload
        self.marker = marker
    }
}

public enum RTPError: Error, Sendable, Equatable {
    case truncated
    case invalidVersion
    case invalidPadding
    case invalidExtension
    case unsupportedCodec
    case invalidH264Payload
    case invalidVP8Payload
    case mtuTooSmall
    case frameTooLarge
    case unsupportedRTCP
}
