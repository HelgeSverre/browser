import AudioToolbox
import Foundation

/// AudioToolbox-backed Opus access-unit conversion for the 48 kHz WebRTC
/// profile. The converter is intentionally one-shot per instance rather than
/// global, because codec configuration and packet history are stream-local.
public final class RTCOpusEncoder {
    private var converter: AudioConverterRef?
    public let channelCount: Int

    public init(channelCount: Int, bitRate: Int = 32_000) throws {
        guard channelCount == 1 || channelCount == 2 else {
            throw WebRTCCodecError.invalidChannelCount(channelCount)
        }
        guard bitRate > 0 else { throw WebRTCCodecError.invalidFrameSize(bitRate) }
        self.channelCount = channelCount

        var created: AudioConverterRef?
        var input = Self.pcmDescription(channelCount: channelCount)
        var output = Self.opusDescription(channelCount: channelCount)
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
        guard pcm.frameCount > 0 else { throw WebRTCCodecError.invalidFrameSize(0) }
        guard let converter else { throw WebRTCCodecError.unavailable(.opus) }

        let input = AudioInput(pcm: pcm)
        let packetCapacity = try maximumPacketSize(converter)
        var output = Data(count: packetCapacity)
        var packetCount: UInt32 = 1
        var resultByteCount = 0
        let status = output.withUnsafeMutableBytes { raw -> OSStatus in
            var buffers = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channelCount),
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            let status = AudioConverterFillComplexBuffer(
                converter,
                Self.input,
                Unmanaged.passUnretained(input).toOpaque(),
                &packetCount,
                &buffers,
                nil
            )
            resultByteCount = Int(buffers.mBuffers.mDataByteSize)
            return status
        }
        guard status == noErr else {
            throw WebRTCCodecError.native(status: status)
        }
        guard packetCount == 1, resultByteCount > 0, resultByteCount <= output.count else {
            throw WebRTCCodecError.noOutput(.opus)
        }
        output.removeSubrange(resultByteCount..<output.count)
        return RTCEncodedAudioFrame(
            codec: .opus,
            timestamp: timestamp,
            sampleCount: pcm.frameCount,
            data: output
        )
    }

    private static let input: AudioConverterComplexInputDataProc = { _, packetCount, buffers, _, refCon in
        guard let refCon else { return kAudio_ParamError }
        let input = Unmanaged<AudioInput>.fromOpaque(refCon).takeUnretainedValue()
        guard !input.didProvide else {
            packetCount.pointee = 0
            return noErr
        }
        input.didProvide = true
        packetCount.pointee = UInt32(input.pcm.frameCount)
        buffers.pointee.mNumberBuffers = 1
        return input.pcm.samples.withUnsafeBytes { raw in
            buffers.pointee.mBuffers.mNumberChannels = UInt32(input.pcm.channelCount)
            buffers.pointee.mBuffers.mDataByteSize = UInt32(raw.count)
            buffers.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: raw.baseAddress)
            return noErr
        }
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

        let input = CompressedInput(data: frame.data, channelCount: channelCount)
        // A WebRTC Opus packet encodes at most 120 ms at 48 kHz. The RFC gives
        // this semantic bound and the output allocation is based on the packet's
        // maximum decoded frame duration, rather than an implementation cap.
        let maximumSamples = 5_760 * channelCount
        var output = [Int16](repeating: 0, count: maximumSamples)
        var packetCount = UInt32(maximumSamples / channelCount)
        var resultByteCount = 0
        let status = output.withUnsafeMutableBytes { raw -> OSStatus in
            var buffers = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channelCount),
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            let status = AudioConverterFillComplexBuffer(
                converter,
                Self.input,
                Unmanaged.passUnretained(input).toOpaque(),
                &packetCount,
                &buffers,
                nil
            )
            resultByteCount = Int(buffers.mBuffers.mDataByteSize)
            return status
        }
        guard status == noErr else {
            throw WebRTCCodecError.native(status: status)
        }
        guard resultByteCount > 0, resultByteCount <= output.count,
            resultByteCount.isMultiple(of: MemoryLayout<Int16>.size)
        else { throw WebRTCCodecError.noOutput(.opus) }
        output.removeSubrange((resultByteCount / MemoryLayout<Int16>.size)..<output.count)
        return try RTCPCMFrame(samples: output, sampleRate: 48_000, channelCount: channelCount)
    }

    private static let input: AudioConverterComplexInputDataProc = {
        _,
        packetCount,
        buffers,
        descriptions,
        refCon in
        guard let refCon else { return kAudio_ParamError }
        let input = Unmanaged<CompressedInput>.fromOpaque(refCon).takeUnretainedValue()
        guard !input.didProvide else {
            packetCount.pointee = 0
            return noErr
        }
        input.didProvide = true
        packetCount.pointee = 1
        buffers.pointee.mNumberBuffers = 1
        return input.data.withUnsafeBytes { raw in
            buffers.pointee.mBuffers.mNumberChannels = UInt32(input.channelCount)
            buffers.pointee.mBuffers.mDataByteSize = UInt32(raw.count)
            buffers.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: raw.baseAddress)
            if let descriptions {
                input.packetDescription.pointee = AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(raw.count)
                )
                descriptions.pointee = input.packetDescription
            }
            return noErr
        }
    }
}

private final class AudioInput {
    let pcm: RTCPCMFrame
    var didProvide = false
    init(pcm: RTCPCMFrame) { self.pcm = pcm }
}

private final class CompressedInput {
    let data: Data
    let channelCount: Int
    var didProvide = false
    let packetDescription = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    init(data: Data, channelCount: Int) {
        self.data = data
        self.channelCount = channelCount
    }

    deinit { packetDescription.deallocate() }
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
