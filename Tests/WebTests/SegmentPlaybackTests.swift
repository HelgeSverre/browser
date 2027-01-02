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
        func silence(at start: Int) throws -> CMSampleBuffer {
            try silentSamples(rate: rate, start: start, count: sampleCount)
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

    @Test func returningToTheDefaultOutputKeepsSettingsAndPlayback() async throws {
        let rate = 44_100
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        try playback.setOutputDevice(nil)
        playback.muted = true
        playback.volume = 0.25
        playback.setActiveStreams([.audio])
        try playback.append((0..<20).map { try silentSamples(rate: rate, start: $0 * rate, count: rate) })
        #expect(playback.play())
        try playback.setOutputDevice("another-output")
        try playback.setOutputDevice(nil)

        #expect(playback.playing && playback.muted && playback.volume == 0.25)
        let start = playback.currentTime
        let deadline = ContinuousClock.now + .seconds(10)
        while playback.currentTime < start + 0.1, .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(playback.playing && playback.currentTime >= start + 0.1)

        playback.pause()
        try playback.setOutputDevice("another-output")
        let paused = playback.currentTime
        try playback.setOutputDevice(nil)
        #expect(!playback.playing && playback.currentTime == paused)
        playback.stop()
        try playback.setOutputDevice(nil)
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
            frame = playback.copyFrame()?.renderedImage()
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(frame != nil)
    }

    @Test(arguments: [0, 6])
    func appendingTheSameCodedFramesReplacesTheirBufferedIntervals(start: Int) throws {
        let frames = try compressedVideoSamples()
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        playback.playbackRate = 0
        try playback.append([
            retimed(frames[0], start: start, duration: 2),
            retimed(frames[1], start: start + 2, duration: 2),
        ])
        try playback.append([
            retimed(frames[0], start: start, duration: 2),
            retimed(frames[1], start: start + 2, duration: 1),
        ])
        #expect(playback.buffered == [Double(start) / 60...Double(start + 3) / 60])
        playback.seek(to: Double(start) / 60)
        _ = playback.copyFrame()
        #expect(playback.frameCountsSource()?.coalesced == 0)
    }

    @Test func decodedPicturesOnlyMissFullPresentationIntervals() throws {
        var pixel: CVPixelBuffer?
        try #require(
            CVPixelBufferCreate(nil, 1, 1, kCVPixelFormatType_32BGRA, nil, &pixel) == kCVReturnSuccess
        )
        let buffer = try #require(pixel)
        var frames = SegmentPlayback.DecodedFrames()
        let tick = 1.0 / 120
        for i in 0...7 {
            frames.pending.append(.init(time: Double(i) * tick, buffer: buffer, countsAsDrop: true))
        }

        // A 60 Hz poll consumes every other picture. Feed callbacks can prune
        // the queue between polls without creating presentation opportunities.
        #expect(frames.latestDue(at: tick, consume: true)?.time == tick)
        _ = frames.latestDue(at: tick * 3, consume: false)
        #expect(frames.latestDue(at: tick * 3, consume: true)?.time == tick * 3)
        #expect(frames.counts.dropped == 0)
        #expect(frames.counts.coalesced == 2)

        // No poll at tick 5. Only one of the three replaced pictures could have appeared.
        _ = frames.latestDue(at: tick * 5, consume: false)
        #expect(frames.latestDue(at: tick * 7, consume: true)?.time == tick * 7)
        #expect(frames.counts.dropped == 1)
        #expect(frames.counts.coalesced == 4)
    }

    @Test(arguments: [1.0, 2.0, 30.0])
    func countsMissedDeadlinesAtTheCurrentPlaybackRate(rate: Double) throws {
        let samples = try compressedVideoSamples()
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        playback.playbackRate = rate
        try playback.append([
            retimed(samples[0], start: 0, duration: 1),
            retimed(samples[1], start: 1, duration: 1),
            retimed(samples[0], start: 2, duration: 1),
        ])
        playback.endOfStream()
        #expect(playback.play())

        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline, let counts = playback.frameCountsSource(),
            counts.coalesced + counts.dropped < 2
        {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let counts = try #require(playback.frameCountsSource())
        #expect(counts.dropped == UInt64(2 / rate))
        #expect(counts.dropped + counts.coalesced == 2)
    }

    @Test func seekingDoesNotCountDecoderPrerollAsDropped() throws {
        let samples = try compressedVideoSamples()
        let playback = SegmentPlayback { _ in }
        defer { playback.stop() }
        try playback.append([
            retimed(samples[0], start: 0, duration: 1),
            retimed(samples[1], start: 1, duration: 1, nonSync: true),
        ])
        playback.seek(to: 1.0 / 60)

        let deadline = Date().addingTimeInterval(1)
        var frame: VideoPlaybackFrame?
        while frame == nil, Date() < deadline {
            frame = playback.copyFrame()
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(abs((frame?.presentationTime ?? 0) - 1.0 / 60) < 0.000_001)
        #expect(playback.frameCountsSource()?.dropped == 0)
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

private func retimed(
    _ sample: CMSampleBuffer,
    start: Int,
    duration: Int,
    nonSync: Bool = false
) throws -> CMSampleBuffer {
    var timing = CMSampleTimingInfo(
        duration: CMTime(value: Int64(duration), timescale: 60),
        presentationTimeStamp: CMTime(value: Int64(start), timescale: 60),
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
    let result = try #require(copy)
    if nonSync,
        let attachments = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true)
            as? [NSMutableDictionary],
        let attachment = attachments.first
    {
        attachment[kCMSampleAttachmentKey_NotSync] = true
    }
    return result
}

private func silentSamples(rate: Int, start: Int, count: Int) throws -> CMSampleBuffer {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
    let bytes = try CMBlockBuffer(length: count * MemoryLayout<Float>.size)
    try bytes.fillDataBytes(with: 0)
    let timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: Int32(rate)),
        presentationTimeStamp: CMTime(value: Int64(start), timescale: Int32(rate)),
        decodeTimeStamp: .invalid
    )
    return try CMSampleBuffer(
        dataBuffer: bytes,
        formatDescription: format.formatDescription,
        numSamples: count,
        sampleTimings: [timing],
        sampleSizes: [MemoryLayout<Float>.size]
    )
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
