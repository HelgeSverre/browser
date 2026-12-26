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
        guard !table.isEmpty else { return 0 }
        let count = table.count
        let position = phase * Double(count)
        let whole = Int(position)
        let index = whole % count
        let lower = table[index]
        return lower + (table[(index + 1) % count] - lower) * Float(position - Double(whole))
    }
}

/// Custom Fourier-series wavetable for `PeriodicWave` (Web Audio 1.1 §1.28).
/// Index 0 (DC) is always ignored; normalization uses the full-bandwidth peak.
final class AudioPeriodicWave: Sendable {
    private let real: [Float]
    private let imag: [Float]
    private let disableNormalization: Bool
    private let tableSize: Int
    private let scale: Float
    private let tables = Mutex<[Int: [Float]]>([:])

    init(real: [Float], imag: [Float], disableNormalization: Bool) {
        self.real = real
        self.imag = imag
        self.disableNormalization = disableNormalization
        let maxHarmonic = max(real.count - 1, 1)
        var size = 4096
        while size / 2 <= maxHarmonic { size <<= 1 }
        self.tableSize = size
        if disableNormalization {
            self.scale = 1
        } else {
            let full = Self.synthesize(real: real, imag: imag, partials: maxHarmonic, size: size)
            let peak = vDSP.maximumMagnitude(full)
            self.scale = peak > 0 ? 1 / peak : 1
        }
    }

    /// One band-limited period holding only partials strictly below the Nyquist frequency.
    func table(frequency: Double, sampleRate: Double) -> [Float] {
        let maxHarmonic = real.count - 1
        guard maxHarmonic >= 1 else { return [] }
        let cycles = abs(frequency) / sampleRate
        var allowed = maxHarmonic
        if cycles > 0 {
            var candidate = min(maxHarmonic, Int((0.5 / cycles).rounded(.down)))
            while candidate > 0 && Double(candidate) * cycles >= 0.5 {
                candidate -= 1
            }
            allowed = candidate
        }
        guard allowed >= 1 else { return [] }
        var partials = allowed
        if allowed < maxHarmonic && allowed > 32 {
            let step = (log2(Double(maxHarmonic) / Double(allowed)) * 3).rounded(.up)
            partials = max(min(Int(Double(maxHarmonic) / exp2(step / 3)), allowed), 1)
        }
        if let cached = tables.withLock({ $0[partials] }) { return cached }
        let raw = Self.synthesize(real: real, imag: imag, partials: partials, size: tableSize)
        let table = scale == 1 ? raw : vDSP.multiply(scale, raw)
        tables.withLock { $0[partials] = table }
        return table
    }

    private static func synthesize(
        real: [Float],
        imag: [Float],
        partials: Int,
        size: Int
    ) -> [Float] {
        let limit = min(partials, real.count - 1, imag.count - 1, size / 2 - 1)
        guard limit >= 1 else { return [Float](repeating: 0, count: size) }
        var inReal = [Float](repeating: 0, count: size)
        var inImag = [Float](repeating: 0, count: size)
        // Index 0 (DC) is intentionally left 0 per Web Audio 1.1 §1.28.
        // Re(sum (a_n - i*b_n) * exp(+i*2*pi*n*k/N)) = sum (a_n*cos + b_n*sin).
        for index in 1...limit {
            inReal[index] = real[index]
            inImag[index] = -imag[index]
        }
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .INVERSE) else {
            return direct(real: real, imag: imag, partials: limit, size: size)
        }
        defer { vDSP_DFT_DestroySetup(setup) }
        var outReal = [Float](repeating: 0, count: size)
        var outImag = [Float](repeating: 0, count: size)
        vDSP_DFT_Execute(setup, inReal, inImag, &outReal, &outImag)
        return outReal
    }

    private static func direct(
        real: [Float],
        imag: [Float],
        partials: Int,
        size: Int
    ) -> [Float] {
        (0..<size).map { position in
            var sum = 0.0
            for index in 1...partials {
                let angle = 2 * .pi * Double((index * position) % size) / Double(size)
                sum += Double(real[index]) * cos(angle) + Double(imag[index]) * sin(angle)
            }
            return Float(sum)
        }
    }
}

/// Active waveform mode of an `AudioOscillator` (built-in or custom `PeriodicWave`).
enum OscillatorWaveform: Sendable {
    case builtIn(AudioWaveform)
    case custom(AudioPeriodicWave)

    var name: String {
        switch self {
        case .builtIn(let waveform): waveform.rawValue
        case .custom: "custom"
        }
    }
}
