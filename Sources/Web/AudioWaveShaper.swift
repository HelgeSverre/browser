import Accelerate
import Foundation

struct AudioWaveShaper: AudioEffect {
    enum Oversampling: String, Sendable {
        case none
        case double = "2x"
        case quadruple = "4x"

        var factor: Int { self == .none ? 1 : self == .double ? 2 : 4 }
    }

    /// Without a curve the input passes unchanged.
    var curve: [Float]?
    var oversampling = Oversampling.none {
        didSet { if oversampling != oldValue { channels = [] } }
    }
    private var channels: [Oversampler] = []

    init() {}

    var isRinging: Bool { channels.contains { !$0.isAtRest } }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        guard let curve else { return input }
        // A curve that maps silence to another value plays it without any input.
        guard input.isActive || isRinging || Self.shape(0, with: curve) != 0 else { return .silence }
        let factor = oversampling.factor
        let count = input.isActive || channels.isEmpty ? input.channelCount : channels.count
        var output = AudioBus(channelCount: count)
        guard factor > 1 else {
            for index in output.samples.indices {
                output.samples[index] = Self.shape(input.samples[index], with: curve)
            }
            return output
        }
        channels = (0..<count).map { channels.indices.contains($0) ? channels[$0] : Oversampler(factor) }
        for channel in channels.indices {
            let samples =
                input.isActive
                ? Array(input.channel(channel)) : Array(repeating: 0, count: AudioGraph.quantum)
            let start = channel * AudioGraph.quantum
            output.samples.replaceSubrange(
                start..<start + AudioGraph.quantum,
                with: channels[channel].process(samples) { Self.shape($0, with: curve) }
            )
        }
        return output
    }

    /// The curve spans inputs from -1 to 1 and is interpolated linearly.
    private static func shape(_ sample: Float, with curve: [Float]) -> Float {
        guard !sample.isNaN else { return curve[(curve.count - 1) / 2] }
        let position = Double(curve.count - 1) / 2 * (Double(sample) + 1)
        guard position > 0 else { return curve[0] }
        guard position < Double(curve.count - 1) else { return curve[curve.count - 1] }
        let index = Int(position)
        let fraction = Float(position - Double(index))
        return (1 - fraction) * curve[index] + fraction * curve[index + 1]
    }
}

/// Runs a function on one channel at a multiple of its sample rate, so that the
/// harmonics it adds above the Nyquist frequency are removed instead of folded back.
private struct Oversampler: Sendable {
    /// Filter taps on each side of its center, in frames of the original rate.
    /// Raising and lowering the rate together delay the signal by twice this.
    private static let reach = 16
    private static let filters = [2: filter(2), 4: filter(4)]

    private let factor: Int
    private let filter: [Float]
    private var raising: [Float]
    private var lowering: [Float]

    init(_ factor: Int) {
        self.factor = factor
        filter = Self.filters[factor]!
        raising = [Float](repeating: 0, count: filter.count - 1)
        lowering = raising
    }

    var isAtRest: Bool { !raising.contains { $0 != 0 } && Set(lowering).count <= 1 }

    /// A lowpass at the original Nyquist frequency: a sinc function under a Blackman window.
    private static func filter(_ factor: Int) -> [Float] {
        let center = reach * factor
        let taps = (0...2 * center).map { index -> Double in
            let distance = Double(index - center) * .pi / Double(factor)
            let angle = Double.pi * Double(index) / Double(center)
            let window = 0.42 - 0.5 * cos(angle) + 0.08 * cos(2 * angle)
            return (distance == 0 ? 1 : sin(distance) / distance) * window
        }
        let sum = taps.reduce(0, +)
        return taps.map { Float($0 / sum) }
    }

    mutating func process(_ samples: [Float], _ shape: (Float) -> Float) -> [Float] {
        var raised = [Float](repeating: 0, count: samples.count * factor)
        for index in samples.indices { raised[index * factor] = samples[index] * Float(factor) }
        let shaped = Self.convolve(raised, filter, &raising).map(shape)
        let lowered = Self.convolve(shaped, filter, &lowering)
        return samples.indices.map { lowered[$0 * factor] }
    }

    /// The filter is symmetric, so correlating with it also convolves.
    private static func convolve(_ samples: [Float], _ filter: [Float], _ history: inout [Float]) -> [Float] {
        let line = history + samples
        history = Array(line.suffix(filter.count - 1))
        var output = samples
        vDSP_conv(line, 1, filter, 1, &output, 1, vDSP_Length(output.count), vDSP_Length(filter.count))
        return output
    }
}
