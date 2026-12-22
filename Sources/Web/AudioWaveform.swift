import Accelerate
import Synchronization

/// The periodic waveforms every OscillatorNode provides without a custom wave.
enum AudioWaveform: String, Sendable {
    case sine, square, sawtooth, triangle

    private static let size = 4096
    private static let tables = Mutex<[Key: [Float]]>([:])
    private static let peaks = Mutex<[AudioWaveform: Float]>([:])

    private struct Key: Hashable {
        let waveform: AudioWaveform
        let partials: Int
    }

    /// Fourier sine coefficients from the standard. Every waveform is odd.
    private func coefficient(_ index: Int) -> Double {
        let n = Double(index)
        switch self {
        case .sine: return index == 1 ? 1 : 0
        case .square: return index.isMultiple(of: 2) ? 0 : 4 / (n * .pi)
        case .sawtooth: return (index.isMultiple(of: 2) ? -2 : 2) / (n * .pi)
        case .triangle:
            guard !index.isMultiple(of: 2) else { return 0 }
            return (index % 4 == 1 ? 8 : -8) / (n * n * .pi * .pi)
        }
    }

    /// One period holding only the partials below the Nyquist frequency.
    /// The partial count is rounded down to a third of an octave so that
    /// a sweeping frequency reuses a small set of tables.
    func table(frequency: Double, sampleRate: Double) -> [Float] {
        let limit = Self.size / 2 - 1
        let cycles = abs(frequency) / sampleRate
        let allowed = cycles * Double(limit) * 2 > 1 ? max(Int(0.5 / cycles), 1) : limit
        var partials = limit
        if allowed < limit {
            let step = (log2(Double(limit) / Double(allowed)) * 3).rounded(.up)
            partials = max(min(Int(Double(limit) / exp2(step / 3)), allowed), 1)
        }
        let key = Key(waveform: self, partials: partials)
        if let table = Self.tables.withLock({ $0[key] }) { return table }
        let table = vDSP.divide(synthesize(partials: partials), peak)
        Self.tables.withLock { $0[key] = table }
        return table
    }

    /// The standard normalizes by the peak of the wave with every partial present
    /// and applies that one factor to all band-limited versions.
    private var peak: Float {
        if let peak = Self.peaks.withLock({ $0[self] }) { return peak }
        let peak = vDSP.maximumMagnitude(synthesize(partials: Self.size / 2 - 1))
        Self.peaks.withLock { $0[self] = peak }
        return peak
    }

    private func synthesize(partials: Int) -> [Float] {
        let zeros = [Float](repeating: 0, count: Self.size)
        var spectrum = zeros
        for index in 1...partials { spectrum[index] = Float(coefficient(index)) }
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(Self.size), .INVERSE) else {
            return direct(partials: partials)
        }
        defer { vDSP_DFT_DestroySetup(setup) }
        var real = zeros
        var imaginary = zeros
        // The imaginary part of a sum of complex exponentials is the sine series.
        vDSP_DFT_Execute(setup, spectrum, zeros, &real, &imaginary)
        return imaginary
    }

    private func direct(partials: Int) -> [Float] {
        (0..<Self.size).map { position in
            var sum = 0.0
            for index in 1...partials {
                sum +=
                    coefficient(index)
                    * sin(2 * .pi * Double(index * position % Self.size) / Double(Self.size))
            }
            return Float(sum)
        }
    }

    static func sample(_ table: [Float], at phase: Double) -> Float {
        let position = phase * Double(size)
        let index = Int(position)
        let lower = table[index % size]
        return lower + (table[(index + 1) % size] - lower) * Float(position - Double(index))
    }
}
