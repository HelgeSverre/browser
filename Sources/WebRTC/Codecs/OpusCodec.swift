import AudioToolbox
import Foundation

/// AudioToolbox-backed Opus access-unit conversion for the 48 kHz WebRTC
/// profile, using one continuous converter per stream.
public final class RTCOpusEncoder {
    private var converter: AudioConverterRef?
    public let channelCount: Int
    /// RFC 7587 §6.1 defaults to 20 ms at the 48 kHz RTP clock.
    public static let framesPerPacket = 960

    public init(channelCount: Int, bitRate: Int = 32_000) throws {
        guard channelCount == 1 || channelCount == 2 else {
            throw WebRTCCodecError.invalidChannelCount(channelCount)
        }
        guard bitRate > 0 else { throw WebRTCCodecError.invalidFrameSize(bitRate) }
        self.channelCount = channelCount

        var created: AudioConverterRef?
        var input = Self.pcmDescription(channelCount: channelCount)
        var output = Self.opusDescription(channelCount: channelCount)
        output.mFramesPerPacket = UInt32(Self.framesPerPacket)
        let status = AudioConverterNew(&input, &output, &created)
        guard status == noErr, let created else { throw WebRTCCodecError.unavailable(.opus) }
        converter = created
        var configuredRate = UInt32(bitRate)
        let rateStatus = AudioConverterSetProperty(
            created,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &configuredRate
        )
        guard rateStatus == noErr else {
            AudioConverterDispose(created)
            converter = nil
            throw WebRTCCodecError.native(status: rateStatus)
        }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    public func encode(_ pcm: RTCPCMFrame, timestamp: UInt32) throws -> RTCEncodedAudioFrame {
        guard pcm.sampleRate == 48_000 else { throw WebRTCCodecError.invalidSampleRate(pcm.sampleRate) }
        guard pcm.channelCount == channelCount else {
            throw WebRTCCodecError.invalidChannelCount(pcm.channelCount)
        }
        guard pcm.frameCount == Self.framesPerPacket else {
            throw WebRTCCodecError.invalidFrameSize(pcm.frameCount)
        }
        guard let converter else { throw WebRTCCodecError.unavailable(.opus) }

        let packetCapacity = try maximumPacketSize(converter)
        var output = Data(count: packetCapacity)
        let resultByteCount = try pcm.samples.withUnsafeBytes { source in
            try output.withUnsafeMutableBytes { destination in
                try convert(
                    converter,
                    channels: channelCount,
                    input: source,
                    pcmFrames: pcm.frameCount,
                    output: destination,
                    requestedPackets: 1
                )
            }
        }
        output.removeSubrange(resultByteCount..<output.count)
        return RTCEncodedAudioFrame(
            codec: .opus,
            timestamp: timestamp,
            sampleCount: pcm.frameCount,
            data: output
        )
    }

    fileprivate static func pcmDescription(channelCount: Int) -> AudioStreamBasicDescription {
        let bytesPerFrame = UInt32(MemoryLayout<Int16>.size * channelCount)
        return AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    fileprivate static func opusDescription(channelCount: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 0,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 0,
            mReserved: 0
        )
    }
}

public final class RTCOpusDecoder {
    private var converter: AudioConverterRef?
    public let channelCount: Int

    public init(channelCount: Int) throws {
        guard channelCount == 1 || channelCount == 2 else {
            throw WebRTCCodecError.invalidChannelCount(channelCount)
        }
        self.channelCount = channelCount
        var created: AudioConverterRef?
        var input = RTCOpusEncoder.opusDescription(channelCount: channelCount)
        var output = RTCOpusEncoder.pcmDescription(channelCount: channelCount)
        let status = AudioConverterNew(&input, &output, &created)
        guard status == noErr, let created else { throw WebRTCCodecError.unavailable(.opus) }
        converter = created
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    public func decode(_ frame: RTCEncodedAudioFrame) throws -> RTCPCMFrame {
        guard frame.codec == .opus else { throw WebRTCCodecError.unavailable(frame.codec) }
        guard !frame.data.isEmpty else { throw WebRTCCodecError.malformedAccessUnit }
        guard let converter else { throw WebRTCCodecError.unavailable(.opus) }

        // A WebRTC Opus packet encodes at most 120 ms at 48 kHz. The RFC gives
        // this semantic bound and the output allocation is based on the packet's
        // maximum decoded frame duration, rather than an implementation cap.
        let maximumSamples = 5_760 * channelCount
        var output = [Int16](repeating: 0, count: maximumSamples)
        let resultByteCount = try frame.data.withUnsafeBytes { source in
            try output.withUnsafeMutableBytes { destination in
                try convert(
                    converter,
                    channels: channelCount,
                    input: source,
                    pcmFrames: nil,
                    output: destination,
                    requestedPackets: UInt32(maximumSamples / channelCount)
                )
            }
        }
        guard resultByteCount.isMultiple(of: channelCount * MemoryLayout<Int16>.size)
        else { throw WebRTCCodecError.noOutput(.opus) }
        output.removeSubrange((resultByteCount / MemoryLayout<Int16>.size)..<output.count)
        return try RTCPCMFrame(samples: output, sampleRate: 48_000, channelCount: channelCount)
    }

}

// AudioConverter treats zero packets with noErr as permanent EOF. Use a
// distinct, transient status when it pulls again before the next RTP packet.
private let awaitingInput: OSStatus = 0x7761_6974  // 'wait'

private struct ConverterInput {
    let buffer: AudioBuffer
    var packets: UInt32
    let description: UnsafeMutablePointer<AudioStreamPacketDescription>?
}

private let supplyInput: AudioConverterComplexInputDataProc = { _, count, buffers, descriptions, context in
    guard let context else { return kAudio_ParamError }
    let source = context.assumingMemoryBound(to: ConverterInput.self)
    count.pointee = source.pointee.packets
    guard count.pointee != 0 else { return awaitingInput }
    source.pointee.packets = 0
    buffers.pointee = AudioBufferList(mNumberBuffers: 1, mBuffers: source.pointee.buffer)
    descriptions?.pointee = source.pointee.description
    return noErr
}

private func convert(
    _ converter: AudioConverterRef,
    channels: Int,
    input: UnsafeRawBufferPointer,
    pcmFrames: Int?,
    output: UnsafeMutableRawBufferPointer,
    requestedPackets: UInt32
) throws -> Int {
    let buffer = AudioBuffer(
        mNumberChannels: UInt32(channels),
        mDataByteSize: UInt32(input.count),
        mData: UnsafeMutableRawPointer(mutating: input.baseAddress)
    )
    var description = AudioStreamPacketDescription(
        mStartOffset: 0,
        mVariableFramesInPacket: 0,
        mDataByteSize: buffer.mDataByteSize
    )
    var buffers = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
            mNumberChannels: UInt32(channels),
            mDataByteSize: UInt32(output.count),
            mData: output.baseAddress
        )
    )
    var packets = requestedPackets
    let status = withUnsafeMutablePointer(to: &description) { pointer in
        var source = ConverterInput(
            buffer: buffer,
            packets: UInt32(pcmFrames ?? 1),
            description: pcmFrames == nil ? pointer : nil
        )
        return AudioConverterFillComplexBuffer(converter, supplyInput, &source, &packets, &buffers, nil)
    }
    guard status == noErr || status == awaitingInput else { throw WebRTCCodecError.native(status: status) }
    let byteCount = Int(buffers.mBuffers.mDataByteSize)
    guard packets > 0, byteCount > 0, byteCount <= output.count else {
        throw WebRTCCodecError.noOutput(.opus)
    }
    return byteCount
}

private func maximumPacketSize(_ converter: AudioConverterRef) throws -> Int {
    var size = UInt32(MemoryLayout<UInt32>.size)
    var maximum: UInt32 = 0
    let status = AudioConverterGetProperty(
        converter,
        kAudioConverterPropertyMaximumOutputPacketSize,
        &size,
        &maximum
    )
    guard status == noErr, maximum > 0 else { throw WebRTCCodecError.native(status: status) }
    return Int(maximum)
}
