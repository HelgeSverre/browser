import Accelerate
import Foundation

/// An impulse response cut into blocks and transformed, ready to convolve with.
final class AudioImpulseResponse: Sendable {
    fileprivate static let transform = AudioFourierTransform(count: 2 * AudioGraph.quantum)
    /// The bins of a real signal's spectrum that its others mirror.
    fileprivate static let bins = AudioGraph.quantum + 1

    /// The spectra of each channel's blocks, one after another.
    fileprivate let channels: [[Float]]
    fileprivate let blockCount: Int

    init(_ data: AudioSampleData, isNormalized: Bool) {
        let quantum = AudioGraph.quantum
        let scale = isNormalized ? Self.normalization(of: data) : 1
        blockCount = max((data.length + quantum - 1) / quantum, 1)
        channels = data.channels.map { samples in
            var channel: [Float] = []
            for start in stride(from: 0, to: max(samples.count, 1), by: quantum) {
                var block = samples[min(start, samples.count)...].prefix(quantum).map { $0 * scale }
                block += [Float](repeating: 0, count: 2 * quantum - block.count)
                channel += Self.spectrum(of: block)
            }
            return channel
        }
    }

    /// The real parts of the bins, then their imaginary parts.
    fileprivate static func spectrum(of samples: [Float]) -> [Float] {
        let spectrum = transform.transform(samples)
        return Array(spectrum.real[..<bins] + spectrum.imaginary[..<bins])
    }

    /// The standard's equal-power scale, which evens out the loudness of responses.
    static func normalization(of data: AudioSampleData) -> Float {
        var power = 0.0
        for channel in data.channels {
            for sample in channel { power += Double(sample) * Double(sample) }
        }
        power = (power / Double(data.channels.count * data.length)).squareRoot()
        if !power.isFinite || power < 0.000125 { power = 0.000125 }
        let scale = 0.00125 / power * 44_100 / data.sampleRate
        return Float(data.channels.count == 4 ? scale / 2 : scale)
    }
}

/// Convolves without latency: every block of input is transformed once, and one
/// block of output sums its products with the matching blocks of the response.
struct AudioConvolver: AudioEffect {
    /// The spectra of one input channel's latest blocks, newest at `head`.
    private struct Line: Sendable {
        var spectra: [Float]
        var previous = [Float](repeating: 0, count: AudioGraph.quantum)

        init(blockCount: Int) {
            spectra = Array(repeating: 0, count: blockCount * 2 * AudioImpulseResponse.bins)
        }
    }

    private var response: AudioImpulseResponse?
    private var lines: [Line] = []
    private var head = 0
    /// Blocks until the last audible input has left the response.
    private var remaining = 0

    init() {}

    var isRinging: Bool { remaining > 0 }

    mutating func setResponse(_ response: AudioImpulseResponse?) {
        self.response = response
        lines = []
        head = 0
        remaining = 0
    }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        let isSilent = input.isSilent
        guard let response, !isSilent || isRinging else { return .silence }
        remaining = isSilent ? remaining - 1 : response.blockCount + 1
        if lines.isEmpty || !isSilent && lines.count != input.channelCount {
            lines = (0..<input.channelCount).map {
                // A mono input that turns stereo was the same on both sides.
                lines.isEmpty ? Line(blockCount: response.blockCount) : lines[min($0, lines.count - 1)]
            }
        }
        head = (head + response.blockCount - 1) % response.blockCount
        for channel in lines.indices {
            let samples =
                isSilent ? [Float](repeating: 0, count: AudioGraph.quantum) : Array(input.channel(channel))
            append(samples, to: channel)
        }
        let left = 0
        let right = lines.count - 1
        switch response.channels.count {
        case 1:
            var output = AudioBus(channelCount: lines.count)
            for channel in lines.indices { convolve([(channel, 0)], with: response, into: &output, channel) }
            return output
        case 2:
            var output = AudioBus(channelCount: 2)
            convolve([(left, 0)], with: response, into: &output, 0)
            convolve([(right, 1)], with: response, into: &output, 1)
            return output
        default:
            // A matrix response: its first pair answers the left input, its second the right.
            var output = AudioBus(channelCount: 2)
            convolve([(left, 0), (right, 2)], with: response, into: &output, 0)
            convolve([(left, 1), (right, 3)], with: response, into: &output, 1)
            return output
        }
    }

    private mutating func append(_ samples: [Float], to channel: Int) {
        let spectrum = AudioImpulseResponse.spectrum(of: lines[channel].previous + samples)
        let start = head * spectrum.count
        lines[channel].spectra.replaceSubrange(start..<start + spectrum.count, with: spectrum)
        lines[channel].previous = samples
    }

    /// Sum the products of input lines and response channels into one output channel.
    private func convolve(
        _ routes: [(line: Int, response: Int)],
        with response: AudioImpulseResponse,
        into output: inout AudioBus,
        _ channel: Int
    ) {
        let bins = AudioImpulseResponse.bins
        var sum = [Float](repeating: 0, count: 2 * bins)
        for route in routes {
            accumulate(lines[route.line].spectra, response.channels[route.response], into: &sum)
        }
        var real = Array(sum[..<bins])
        var imaginary = Array(sum[bins...])
        for bin in (1..<bins - 1).reversed() {
            real.append(real[bin])
            imaginary.append(-imaginary[bin])
        }
        let samples = AudioImpulseResponse.transform.invert(real: real, imaginary: imaginary)
        let scale = 1 / Float(samples.count)
        // The first half wraps around with the block before this one.
        for frame in 0..<AudioGraph.quantum {
            output[channel, frame] = samples[AudioGraph.quantum + frame] * scale
        }
    }

    /// Multiply each block of the line with the block of the response as old as it.
    private func accumulate(_ line: [Float], _ response: [Float], into sum: inout [Float]) {
        let bins = AudioImpulseResponse.bins
        let blockCount = response.count / (2 * bins)
        line.withUnsafeBufferPointer { line in
            response.withUnsafeBufferPointer { response in
                sum.withUnsafeMutableBufferPointer { sum in
                    var total = DSPSplitComplex(realp: sum.baseAddress!, imagp: sum.baseAddress! + bins)
                    var previous = total
                    for block in 0..<blockCount {
                        // vDSP only reads its operands, but takes them as mutable pointers.
                        let first = UnsafeMutablePointer(
                            mutating: line.baseAddress! + (head + block) % blockCount * 2 * bins
                        )
                        let second = UnsafeMutablePointer(mutating: response.baseAddress! + block * 2 * bins)
                        var input = DSPSplitComplex(realp: first, imagp: first + bins)
                        var filter = DSPSplitComplex(realp: second, imagp: second + bins)
                        vDSP_zvma(&input, 1, &filter, 1, &previous, 1, &total, 1, vDSP_Length(bins))
                    }
                }
            }
        }
    }
}
