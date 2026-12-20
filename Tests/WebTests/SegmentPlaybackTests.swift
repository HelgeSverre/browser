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
}
