import AVFoundation
import Testing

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

    @Test(arguments: [4_000, 4_001])
    func seekingToTheBufferEndWaitsUntilMoreSamplesArrive(sampleCount: Int) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        func silence(at start: Int64) throws -> CMSampleBuffer {
            let bytes = try CMBlockBuffer(length: sampleCount * MemoryLayout<Float>.size)
            try bytes.fillDataBytes(with: 0)
            let timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 8_000),
                presentationTimeStamp: CMTime(value: start, timescale: 8_000),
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
        try playback.append([silence(at: 0)])
        let end = Double(sampleCount) / 8_000
        playback.seek(to: end)
        #expect(playback.play())
        #expect(!playback.playing)
        try playback.append([silence(at: Int64(sampleCount))])
        #expect(playback.playing)
        #expect(abs(playback.currentTime - end) < 1 / 8_000)
    }
}
