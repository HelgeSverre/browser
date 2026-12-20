import AVFoundation
import CoreVideo
import Testing
import VideoToolbox

@testable import Web

@Suite struct SegmentPlaybackTests {
    @Test func hasNoTimelineUntilASourceBufferAppendsSamples() {
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        #expect(playback.duration == nil)
        #expect(playback.currentTime == 0)
        #expect(playback.buffered.isEmpty)
        #expect(!playback.playing)
        #expect(!playback.play())
    }

    @Test func endingAnEmptyStreamDoesNotStartTheClock() {
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        playback.endOfStream()
        #expect(playback.duration == nil)
        #expect(!playback.playing)
    }

    @Test(arguments: [(8_000, 0), (44_100, 19)])
    func playbackStartsAtTheFirstSampleAndWaitsAtTheBufferEnd(rate: Int, offset: Int) throws {
        let sampleCount = 4_000
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        func silence(at start: Int) throws -> CMSampleBuffer {
            let bytes = try CMBlockBuffer(length: sampleCount * MemoryLayout<Float>.size)
            try bytes.fillDataBytes(with: 0)
            let timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: Int32(rate)),
                presentationTimeStamp: CMTime(value: Int64(start), timescale: Int32(rate)),
                decodeTimeStamp: .invalid
            )
            return try CMSampleBuffer(
                dataBuffer: bytes,
                formatDescription: format.formatDescription,
                numSamples: sampleCount,
                sampleTimings: [timing],
                sampleSizes: [MemoryLayout<Float>.size]
            )
        }
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        // Hold the clock still so the assertions test availability at an exact sample boundary.
        playback.playbackRate = 0
        playback.setActiveStreams([.audio, .video])
        try playback.append([silence(at: offset)])
        #expect(playback.buffered.isEmpty)
        #expect(!playback.play())
        playback.setActiveStreams([.audio])
        #expect(playback.play())
        try playback.append([silence(at: offset + sampleCount)])
        #expect(playback.playing)
        let next = offset + 2 * sampleCount
        let end = Double(next) / Double(rate)
        playback.seek(to: end)
        #expect(!playback.playing)
        try playback.append([silence(at: next)])
        #expect(playback.playing)
        #expect(abs(playback.currentTime - end) < 1 / Double(rate))
    }

    @Test func decodesTimestampedAppendsInMediaOrder() throws {
        let samples = try compressedVideoSamples()
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        try playback.append([samples[1]])
        try playback.append([samples[0]])
        #expect(playback.play())
        let deadline = Date().addingTimeInterval(1)
        var frame: CGImage?
        while Date() < deadline, frame == nil {
            frame = playback.copyFrame()
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(frame != nil)
    }

    @Test(arguments: [1, 2])
    func aRateSwitchCanHoldTheLastPictureAcrossASubframeGap(gapTicks: Int) throws {
        let samples = try compressedVideoSamples()
        func retimed(_ sample: CMSampleBuffer, start: Int, duration: Int) throws -> CMSampleBuffer {
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: Int64(duration), timescale: 48),
                presentationTimeStamp: CMTime(value: Int64(start), timescale: 48),
                decodeTimeStamp: .invalid
            )
            var copy: CMSampleBuffer?
            let status = CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sample,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleBufferOut: &copy
            )
            try #require(status == noErr)
            return try #require(copy)
        }
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        playback.playbackRate = 0
        try playback.append([retimed(samples[0], start: 0, duration: 1)])
        #expect(playback.play())
        playback.seek(to: 1.0 / 48)
        #expect(!playback.playing)
        try playback.append([retimed(samples[1], start: 1 + gapTicks, duration: 2)])
        #expect(playback.playing == (gapTicks < 2))
        #expect(playback.buffered.count == (gapTicks < 2 ? 1 : 2))
    }
}

private final class CompressedFrames {
    var samples: [CMSampleBuffer] = []
}

private func receiveCompressedFrame(
    _ outputCallbackRefCon: UnsafeMutableRawPointer?,
    _ sourceFrameRefCon: UnsafeMutableRawPointer?,
    _ status: OSStatus,
    _ infoFlags: VTEncodeInfoFlags,
    _ sampleBuffer: CMSampleBuffer?
) {
    guard status == noErr, let outputCallbackRefCon, let sampleBuffer else { return }
    Unmanaged<CompressedFrames>.fromOpaque(outputCallbackRefCon).takeUnretainedValue().samples.append(
        sampleBuffer
    )
}

private func compressedVideoSamples() throws -> [CMSampleBuffer] {
    let output = CompressedFrames()
    let context = Unmanaged.passRetained(output)
    defer { context.release() }
    var session: VTCompressionSession?
    let result = VTCompressionSessionCreate(
        allocator: nil,
        width: 64,
        height: 48,
        codecType: kCMVideoCodecType_H264,
        encoderSpecification: nil,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: receiveCompressedFrame,
        refcon: context.toOpaque(),
        compressionSessionOut: &session
    )
    guard result == noErr, let session else { throw CocoaError(.coderInvalidValue) }
    defer { VTCompressionSessionInvalidate(session) }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(
        session,
        key: kVTCompressionPropertyKey_ProfileLevel,
        value: kVTProfileLevel_H264_Baseline_AutoLevel
    )
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1 as CFTypeRef)
    guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
        throw CocoaError(.coderInvalidValue)
    }
    for seconds: Int64 in [0, 2] {
        var image: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess,
            let image
        else { throw CocoaError(.coderInvalidValue) }
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: image,
            presentationTimeStamp: CMTime(value: seconds, timescale: 1),
            duration: CMTime(value: 1, timescale: 1),
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
        guard status == noErr else { throw CocoaError(.coderInvalidValue) }
    }
    guard VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr,
        output.samples.count == 2
    else { throw CocoaError(.coderInvalidValue) }
    return output.samples
}
