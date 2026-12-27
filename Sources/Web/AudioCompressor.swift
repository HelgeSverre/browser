import Foundation

/// The standard's dynamics compressor. The input passes a fixed look-ahead delay
/// while an envelope follower computes the gain for it from the input as it is now.
struct AudioCompressor: AudioEffect {
    /// Sound pressure in decibels to decibels. The knee is a parabola whose slope
    /// falls from one at the threshold to the inverse ratio where the knee ends.
    struct Curve {
        let threshold: Double
        let knee: Double
        let ratio: Double

        func callAsFunction(_ level: Double) -> Double {
            let excess = level - threshold
            guard excess > 0 else { return level }
            let slope = 1 / ratio - 1
            return level + slope * (excess < knee ? excess * excess / (2 * knee) : excess - knee / 2)
        }

        /// A fixed gain that brings the output back towards the level of the input.
        var makeupGain: Double { pow(decibels: -0.6 * self(0)) }
    }

    private static let lookAhead: Float = 0.006
    private var delay: AudioDelay
    /// The gain of the envelope follower, without the makeup gain.
    private var gain = 1.0

    init(sampleRate: Double) { delay = AudioDelay(maximum: Double(Self.lookAhead), sampleRate: sampleRate) }

    /// In decibels. Zero when no signal is compressed.
    var reduction: Float { Float(20 * log10(gain)) }
    var isRinging: Bool { delay.isRinging || gain < 1 }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        guard input.isActive || isRinging else { return .silence }
        let params = block.params.map { Double($0[0]) }
        let curve = Curve(threshold: params[0], knee: params[1], ratio: params[2])
        // The two times are how long a change by 10 dB takes: the attack closes
        // the distance to its target by that much, the release raises the gain.
        let attack = params[3] <= 0 ? 1.0 : 1 - pow(decibels: -10 / (params[3] * block.sampleRate))
        let instantRelease = params[4] <= 0
        let release = instantRelease ? 1.0 : pow(decibels: 10 / (params[4] * block.sampleRate))
        let makeup = curve.makeupGain
        var gains = [Float](repeating: 0, count: AudioGraph.quantum)
        for frame in gains.indices {
            var level: Float = 0
            if input.isActive {
                for channel in 0..<input.channelCount { level = max(level, abs(input[channel, frame])) }
            }
            var attenuation = 1.0
            if level >= 0.0001, level.isFinite {
                let decibels = 20 * log10(Double(level))
                attenuation = pow(decibels: curve(decibels) - decibels)
            }
            // The detector curve is constantly one, so the detector average that
            // the standard keeps always equals the latest attenuation.
            if attenuation > gain {
                gain = instantRelease ? 1.0 : min(gain * release, 1)
            } else {
                gain += (attenuation - gain) * attack
            }
            gains[frame] = Float(gain * makeup)
        }
        var output = delay.process(
            input,
            delay: AudioGraph.Signal(Self.lookAhead),
            sampleRate: block.sampleRate
        )
        guard output.isActive else { return output }
        for index in output.samples.indices { output.samples[index] *= gains[index % AudioGraph.quantum] }
        return output
    }

    mutating func adoptProgress(of rendered: AudioCompressor) { gain = rendered.gain }
}

private func pow(decibels: Double) -> Double { pow(10, decibels / 20) }
