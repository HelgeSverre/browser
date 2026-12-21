import Synchronization
import WebRTC

/// Decoded audio received by one remote track. This is kept beside the track
/// because wire-level RTP statistics alone cannot establish the energy or
/// duration of audio that successfully reached the media pipeline.
final class ScriptRTCAudioReceptionStatistics: Sendable {
    struct Snapshot: Sendable, Equatable {
        let totalAudioEnergy: Double
        let totalSamplesDuration: Double
        let totalSamplesReceived: UInt64
    }

    private struct State: Sendable {
        var totalAudioEnergy = 0.0
        var totalSamplesDuration = 0.0
        var totalSamplesReceived: UInt64 = 0
    }

    private let state = Mutex(State())

    func record(pcm: RTCPCMFrame) {
        let duration = Double(pcm.frameCount) / Double(pcm.sampleRate)
        var energy = 0.0
        for offset in stride(from: 0, to: pcm.samples.count, by: pcm.channelCount) {
            var highestChannelMagnitude = 0.0
            for channel in 0..<pcm.channelCount {
                let normalized = Double(pcm.samples[offset + channel]) / 32_768.0
                highestChannelMagnitude = max(highestChannelMagnitude, normalized * normalized)
            }
            energy += highestChannelMagnitude / Double(pcm.sampleRate)
        }
        state.withLock {
            $0.totalAudioEnergy += energy
            $0.totalSamplesDuration += duration
            $0.totalSamplesReceived &+= UInt64(pcm.frameCount)
        }
    }

    func snapshot() -> Snapshot {
        state.withLock {
            Snapshot(
                totalAudioEnergy: $0.totalAudioEnergy,
                totalSamplesDuration: $0.totalSamplesDuration,
                totalSamplesReceived: $0.totalSamplesReceived
            )
        }
    }
}
