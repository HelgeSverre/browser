import Testing
import WebRTC

@testable import Web

@Suite("Decoded WebRTC audio reception statistics")
struct ScriptRTCAudioReceptionStatisticsTests {
    @Test func countsFramesAndUsesTheHighestEnergyChannel() throws {
        let statistics = ScriptRTCAudioReceptionStatistics()
        try statistics.record(
            pcm: RTCPCMFrame(
                samples: [16_384, 0, 0, -32_768, 16_384, 16_384],
                sampleRate: 48_000,
                channelCount: 2
            )
        )

        let snapshot = statistics.snapshot()
        #expect(snapshot.totalSamplesReceived == 3)
        #expect(snapshot.totalSamplesDuration == 3.0 / 48_000.0)
        #expect(snapshot.totalAudioEnergy == 1.5 / 48_000.0)
    }

    @Test func includesSilentDecodedFramesInDurationAndCount() throws {
        let statistics = ScriptRTCAudioReceptionStatistics()
        try statistics.record(
            pcm: RTCPCMFrame(samples: [0, 0, 0, 0], sampleRate: 8_000, channelCount: 1)
        )

        let snapshot = statistics.snapshot()
        #expect(snapshot.totalSamplesReceived == 4)
        #expect(snapshot.totalSamplesDuration == 4.0 / 8_000.0)
        #expect(snapshot.totalAudioEnergy == 0)
    }
}
