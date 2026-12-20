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
        try playback.append([silence(at: offset)])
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
}
