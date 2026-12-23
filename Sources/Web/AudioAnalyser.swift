import Accelerate
import Foundation

/// Passes its input on unchanged and keeps the latest samples for script.
struct AudioAnalyserTap: AudioEffect {
    /// The largest transform that script can ask for.
    static let capacity = 32_768

    private var samples = [Float](repeating: 0, count: capacity)
    private var cursor = 0

    var memory: Int { Self.capacity }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        let range = cursor..<cursor + AudioGraph.quantum
        samples.replaceSubrange(range, with: input.mixed(to: 1).samples)
        cursor = range.upperBound % Self.capacity
        return input
    }

    /// The latest samples, oldest first.
    func latest(_ count: Int) -> [Float] {
        let start = cursor - count
        guard start < 0 else { return Array(samples[start..<cursor]) }
        return Array(samples[(start + Self.capacity)...] + samples[..<cursor])
    }

    mutating func adoptProgress(of rendered: AudioAnalyserTap) { self = rendered }
}

/// The frequency analysis of one AnalyserNode, with its smoothing over time.
final class AudioSpectrum {
    var minDecibels = -100.0
    var maxDecibels = -30.0
    var smoothing = 0.8
    var size = 2048 {
        didSet { if size != oldValue { smoothed = [] } }
    }
    private var smoothed: [Double] = []
    private var transform: AudioFourierTransform?
    private var window: [Float] = []
    /// Reads within one render quantum share an analysis.
    private var analyzedFrame: Int?

    var binCount: Int { size / 2 }

    /// The levels of the frequency bins in decibels, for samples that end at a frame.
    func levels(of samples: [Float], endingAt frame: Int) -> [Float] {
        if analyzedFrame != frame || smoothed.isEmpty {
            analyzedFrame = frame
            analyze(samples)
        }
        return smoothed.map { Float(20 * log10($0)) }
    }

    private func analyze(_ samples: [Float]) {
        if transform?.count != size {
            transform = AudioFourierTransform(count: size)
            // The Blackman window with the parameter 0.16.
            window = (0..<size).map { index in
                let angle = 2 * Double.pi * Double(index) / Double(size)
                return Float(0.42 - 0.5 * cos(angle) + 0.08 * cos(2 * angle))
            }
        }
        guard let transform else { return }
        let bins = transform.transform(vDSP.multiply(samples, window))
        if smoothed.isEmpty { smoothed = Array(repeating: 0, count: binCount) }
        for index in smoothed.indices {
            let magnitude = Double(hypot(bins.real[index], bins.imaginary[index])) / Double(size)
            let value = smoothing * smoothed[index] + (1 - smoothing) * magnitude
            smoothed[index] = value.isFinite ? value : 0
        }
    }

    func byte(forLevel level: Float) -> UInt8 {
        let level = Double(level)
        guard level > minDecibels else { return 0 }
        guard level < maxDecibels else { return 255 }
        // Script can choose finite limits whose distance exceeds the largest number.
        let unit = (maxDecibels - minDecibels).isFinite ? 1 : 0.5
        let range = maxDecibels * unit - minDecibels * unit
        let scaled = 255 / range * (level * unit - minDecibels * unit)
        return UInt8(min(max(scaled.rounded(.down), 0), 255))
    }

    static func byte(forSample sample: Float) -> UInt8 {
        guard !sample.isNaN else { return 0 }
        return UInt8(min(max((128 * (1 + Double(sample))).rounded(.down), 0), 255))
    }
}
