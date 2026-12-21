import Foundation

/// ITU-T G.711 A-law and µ-law conversion. This is kept in Swift because it is
/// deterministic, has no process-global converter state and is supported by
/// every WebRTC implementation through the static RTP payload types.
public enum G711Codec {
    public enum Law: Sendable, Hashable {
        case muLaw
        case aLaw

        public var codec: WebRTCCodec { self == .muLaw ? .pcmu : .pcma }
        public var sampleRate: Int { 8_000 }
    }

    public static func encode(_ pcm: RTCPCMFrame, using law: Law, timestamp: UInt32) throws
        -> RTCEncodedAudioFrame
    {
        guard pcm.sampleRate == law.sampleRate else {
            throw WebRTCCodecError.invalidSampleRate(pcm.sampleRate)
        }
        guard pcm.channelCount == 1 else { throw WebRTCCodecError.invalidChannelCount(pcm.channelCount) }

        let bytes = Data(
            pcm.samples.map { sample in
                switch law {
                case .muLaw: encodeMuLaw(sample)
                case .aLaw: encodeALaw(sample)
                }
            }
        )
        return RTCEncodedAudioFrame(
            codec: law.codec,
            timestamp: timestamp,
            sampleCount: pcm.frameCount,
            data: bytes
        )
    }

    public static func decode(_ frame: RTCEncodedAudioFrame) throws -> RTCPCMFrame {
        let law: Law
        switch frame.codec {
        case .pcmu: law = .muLaw
        case .pcma: law = .aLaw
        default: throw WebRTCCodecError.unavailable(frame.codec)
        }
        let samples = frame.data.map { byte in
            switch law {
            case .muLaw: decodeMuLaw(byte)
            case .aLaw: decodeALaw(byte)
            }
        }
        return try RTCPCMFrame(samples: samples, sampleRate: law.sampleRate, channelCount: 1)
    }

    /// ITU-T G.711 µ-law companding with the mandatory bias and clipping.
    public static func encodeMuLaw(_ input: Int16) -> UInt8 {
        let sample = Int(input)
        let sign = sample < 0 ? 0x80 : 0
        let magnitude = min((sample < 0 ? -sample : sample) + 132, 32_767)
        let exponent = segment(for: magnitude, limits: muLawSegmentEnds)
        let mantissa = (magnitude >> (exponent + 3)) & 0x0F
        return UInt8(truncatingIfNeeded: ~(sign | (exponent << 4) | mantissa))
    }

    public static func decodeMuLaw(_ byte: UInt8) -> Int16 {
        let value = Int(~byte)
        let magnitude = ((value & 0x0F) << 3) + 132
        let sample = (magnitude << ((value & 0x70) >> 4)) - 132
        return Int16((value & 0x80) == 0 ? sample : -sample)
    }

    /// ITU-T G.711 A-law companding. The XOR mask is part of the wire format.
    public static func encodeALaw(_ input: Int16) -> UInt8 {
        let sample = Int(input)
        let signMask = sample >= 0 ? 0xD5 : 0x55
        let magnitude = min(sample >= 0 ? sample : -sample - 1, 32_767)
        let exponent = segment(for: magnitude, limits: aLawSegmentEnds)
        let mantissa: Int
        if exponent == 0 {
            mantissa = (magnitude >> 4) & 0x0F
        } else {
            mantissa = (magnitude >> (exponent + 3)) & 0x0F
        }
        return UInt8((exponent << 4 | mantissa) ^ signMask)
    }

    public static func decodeALaw(_ byte: UInt8) -> Int16 {
        let value = Int(byte ^ 0x55)
        var sample = (value & 0x0F) << 4
        let exponent = (value & 0x70) >> 4
        switch exponent {
        case 0: sample += 8
        case 1: sample += 0x108
        default:
            sample += 0x108
            sample <<= exponent - 1
        }
        return Int16((value & 0x80) == 0 ? -sample : sample)
    }

    private static let muLawSegmentEnds = [0xFF, 0x1FF, 0x3FF, 0x7FF, 0xFFF, 0x1FFF, 0x3FFF, 0x7FFF]
    private static let aLawSegmentEnds = [0x1F, 0x3F, 0x7F, 0xFF, 0x1FF, 0x3FF, 0x7FF, 0xFFF]

    private static func segment(for value: Int, limits: [Int]) -> Int {
        limits.firstIndex(where: { value <= $0 }) ?? 7
    }
}
