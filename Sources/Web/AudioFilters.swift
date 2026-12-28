import Foundation

/// A transfer function in powers of the unit delay, with a leading feedback of one.
struct AudioTransferFunction: Sendable {
    var feedforward: [Double]
    var feedback: [Double]

    init(feedforward: [Double], feedback: [Double]) {
        self.feedforward = feedforward.map { $0 / feedback[0] }
        self.feedback = feedback.map { $0 / feedback[0] }
    }

    /// Magnitudes and phases. Frequencies beyond the Nyquist frequency have none.
    func response(at frequencies: [Float], sampleRate: Double) -> (magnitude: [Float], phase: [Float]) {
        var response = (magnitude: [Float](), phase: [Float]())
        for frequency in frequencies {
            guard frequency >= 0, Double(frequency) <= sampleRate / 2 else {
                response.magnitude.append(.nan)
                response.phase.append(.nan)
                continue
            }
            let angle = 2 * Double.pi * Double(frequency) / sampleRate
            func evaluate(_ coefficients: [Double]) -> (real: Double, imaginary: Double) {
                var sum = (real: 0.0, imaginary: 0.0)
                for (power, coefficient) in coefficients.enumerated() {
                    sum.real += coefficient * cos(Double(power) * angle)
                    sum.imaginary -= coefficient * sin(Double(power) * angle)
                }
                return sum
            }
            let top = evaluate(feedforward)
            let bottom = evaluate(feedback)
            let scale = bottom.real * bottom.real + bottom.imaginary * bottom.imaginary
            let real = (top.real * bottom.real + top.imaginary * bottom.imaginary) / scale
            let imaginary = (top.imaginary * bottom.real - top.real * bottom.imaginary) / scale
            response.magnitude.append(Float(hypot(real, imaginary)))
            response.phase.append(Float(atan2(imaginary, real)))
        }
        return response
    }
}

/// The past inputs and outputs of one channel, newest first.
private struct AudioFilterHistory: Sendable {
    var inputs: [Double]
    var outputs: [Double]

    init(order: Int) {
        inputs = Array(repeating: 0, count: order)
        outputs = Array(repeating: 0, count: order)
    }

    /// More than 240 dB below full scale counts as rest.
    var isAtRest: Bool { !inputs.contains { abs($0) > 1e-12 } && !outputs.contains { abs($0) > 1e-12 } }

    mutating func filter(_ sample: Double, _ transfer: AudioTransferFunction) -> Double {
        var output = transfer.feedforward[0] * sample
        for index in 1..<max(transfer.feedforward.count, 1) {
            output += transfer.feedforward[index] * inputs[index - 1]
        }
        for index in 1..<max(transfer.feedback.count, 1) {
            output -= transfer.feedback[index] * outputs[index - 1]
        }
        for index in inputs.indices.dropFirst().reversed() {
            inputs[index] = inputs[index - 1]
            outputs[index] = outputs[index - 1]
        }
        if !inputs.isEmpty {
            inputs[0] = sample
            outputs[0] = output
        }
        return output
    }
}

/// Filters every channel of its input separately.
private struct AudioFilterBank: Sendable {
    private let order: Int
    private var channels: [AudioFilterHistory] = []
    private(set) var isRinging = false

    init(order: Int) { self.order = order }

    mutating func process(_ input: AudioBus, transfer: (Int) -> AudioTransferFunction) -> AudioBus {
        guard input.isActive || isRinging else { return .silence }
        if input.isActive, channels.count != input.channelCount {
            channels = (0..<input.channelCount).map {
                channels.indices.contains($0) ? channels[$0] : AudioFilterHistory(order: order)
            }
        }
        var output = AudioBus(channelCount: channels.count)
        for frame in 0..<AudioGraph.quantum {
            let transfer = transfer(frame)
            for channel in channels.indices {
                let sample = input.isActive ? Double(input[channel, frame]) : 0
                output[channel, frame] = Float(channels[channel].filter(sample, transfer))
            }
        }
        isRinging = channels.contains { !$0.isAtRest }
        if !isRinging { channels = channels.map { _ in AudioFilterHistory(order: order) } }
        return output
    }
}

/// Normalized second-order coefficients. BiquadFilterNode always has this fixed order,
/// so keeping the coefficients inline avoids allocating coefficient arrays for each frame.
private struct AudioBiquadTransfer: Sendable {
    let b0: Double
    let b1: Double
    let b2: Double
    let a1: Double
    let a2: Double

    init(feedforward: (Double, Double, Double), feedback: (Double, Double, Double)) {
        let scale = feedback.0
        b0 = feedforward.0 / scale
        b1 = feedforward.1 / scale
        b2 = feedforward.2 / scale
        a1 = feedback.1 / scale
        a2 = feedback.2 / scale
    }

    init(constant: Double) {
        b0 = constant
        b1 = 0
        b2 = 0
        a1 = 0
        a2 = 0
    }
}

/// The past two inputs and outputs of one biquad channel, newest first.
private struct AudioBiquadHistory: Sendable {
    private var firstInput = 0.0
    private var secondInput = 0.0
    private var firstOutput = 0.0
    private var secondOutput = 0.0

    /// More than 240 dB below full scale counts as rest.
    var isAtRest: Bool {
        abs(firstInput) <= 1e-12 && abs(secondInput) <= 1e-12
            && abs(firstOutput) <= 1e-12 && abs(secondOutput) <= 1e-12
    }

    mutating func filter(_ sample: Double, _ transfer: AudioBiquadTransfer) -> Double {
        let output =
            transfer.b0 * sample + transfer.b1 * firstInput + transfer.b2 * secondInput
            - transfer.a1 * firstOutput - transfer.a2 * secondOutput
        secondInput = firstInput
        firstInput = sample
        secondOutput = firstOutput
        firstOutput = output
        return output
    }
}

/// Filters every channel of a fixed second-order biquad separately. The generic
/// bank remains for IIR filters, whose caller-provided coefficient count can be twenty.
private struct AudioBiquadFilterBank: Sendable {
    private var channels: [AudioBiquadHistory] = []
    private(set) var isRinging = false

    /// The usual BiquadFilterNode block has unchanged parameters. Keep that
    /// path free of a per-frame closure call.
    mutating func process(_ input: AudioBus, constant transfer: AudioBiquadTransfer) -> AudioBus {
        guard input.isActive || isRinging else { return .silence }
        if input.isActive, channels.count != input.channelCount {
            channels = (0..<input.channelCount).map {
                channels.indices.contains($0) ? channels[$0] : AudioBiquadHistory()
            }
        }
        if channels.count == 1 {
            return processMono(input, constant: transfer)
        }
        var output = AudioBus(channelCount: channels.count)
        for frame in 0..<AudioGraph.quantum {
            for channel in channels.indices {
                let sample = input.isActive ? Double(input[channel, frame]) : 0
                output[channel, frame] = Float(channels[channel].filter(sample, transfer))
            }
        }
        isRinging = channels.contains { !$0.isAtRest }
        if !isRinging { channels = channels.map { _ in AudioBiquadHistory() } }
        return output
    }

    mutating func process(_ input: AudioBus, transfer: (Int) -> AudioBiquadTransfer) -> AudioBus {
        guard input.isActive || isRinging else { return .silence }
        if input.isActive, channels.count != input.channelCount {
            channels = (0..<input.channelCount).map {
                channels.indices.contains($0) ? channels[$0] : AudioBiquadHistory()
            }
        }
        if channels.count == 1 {
            return processMono(input, transfer: transfer)
        }
        var output = AudioBus(channelCount: channels.count)
        for frame in 0..<AudioGraph.quantum {
            let transfer = transfer(frame)
            for channel in channels.indices {
                let sample = input.isActive ? Double(input[channel, frame]) : 0
                output[channel, frame] = Float(channels[channel].filter(sample, transfer))
            }
        }
        isRinging = channels.contains { !$0.isAtRest }
        if !isRinging { channels = channels.map { _ in AudioBiquadHistory() } }
        return output
    }

    /// Mono filters are common. Keep their history local so processing one block
    /// does not write it through the channels array for every frame.
    private mutating func processMono(
        _ input: AudioBus,
        transfer: (Int) -> AudioBiquadTransfer
    ) -> AudioBus {
        var history = channels[0]
        var output = AudioBus(channelCount: 1)
        for frame in 0..<AudioGraph.quantum {
            let sample = input.isActive ? Double(input.samples[frame]) : 0
            output.samples[frame] = Float(history.filter(sample, transfer(frame)))
        }
        isRinging = !history.isAtRest
        channels[0] = isRinging ? history : AudioBiquadHistory()
        return output
    }

    private mutating func processMono(_ input: AudioBus, constant transfer: AudioBiquadTransfer) -> AudioBus {
        var history = channels[0]
        var output = AudioBus(channelCount: 1)
        for frame in 0..<AudioGraph.quantum {
            let sample = input.isActive ? Double(input.samples[frame]) : 0
            output.samples[frame] = Float(history.filter(sample, transfer))
        }
        isRinging = !history.isAtRest
        channels[0] = isRinging ? history : AudioBiquadHistory()
        return output
    }
}

struct AudioBiquad: AudioEffect {
    enum Shape: String, Sendable {
        case lowpass, highpass, bandpass, lowshelf, highshelf, peaking, notch, allpass
    }

    var shape = Shape.lowpass
    private var filters = AudioBiquadFilterBank()

    init() {}

    var isRinging: Bool { filters.isRinging }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        guard input.isActive || isRinging else { return .silence }
        let shape = shape
        let frequency = block.params[0]
        let detune = block.params[1]
        let quality = block.params[2]
        let gain = block.params[3]
        func transfer(_ frame: Int) -> AudioBiquadTransfer {
            shape.coefficients(
                frequency: Double(frequency[frame]),
                detune: Double(detune[frame]),
                quality: Double(quality[frame]),
                gain: Double(gain[frame]),
                sampleRate: block.sampleRate
            )
        }
        if shape == .lowpass, !frequency.isConstant, detune.isConstant, quality.isConstant {
            let detune = Double(detune[0])
            let detuneScale = detune == 0 ? 1 : exp2(detune / 1200)
            let resonanceScale = 1 / (2 * pow(10, Double(quality[0]) / 20))
            let nyquist = block.sampleRate / 2
            func lowpassTransfer(_ value: Float) -> AudioBiquadTransfer {
                let cutoff = min(max(Double(value) * detuneScale, 0), nyquist)
                return Shape.lowpassCoefficients(
                    cutoff: cutoff,
                    sampleRate: block.sampleRate,
                    resonanceScale: resonanceScale
                )
            }
            var previousFrequency = frequency[0]
            var previousTransfer = lowpassTransfer(previousFrequency)
            return filters.process(input) { frame in
                guard frame != 0 else { return previousTransfer }
                let currentFrequency = frequency[frame]
                guard currentFrequency != previousFrequency else { return previousTransfer }
                previousFrequency = currentFrequency
                previousTransfer = lowpassTransfer(currentFrequency)
                return previousTransfer
            }
        }
        let first = transfer(0)
        guard !frequency.isConstant || !detune.isConstant || !quality.isConstant || !gain.isConstant else {
            return filters.process(input, constant: first)
        }
        var previous = (
            frequency: frequency[0], detune: detune[0], quality: quality[0], gain: gain[0], transfer: first
        )
        return filters.process(input) { frame in
            guard frame != 0 else { return first }
            let values = (
                frequency: frequency[frame], detune: detune[frame], quality: quality[frame], gain: gain[frame]
            )
            guard
                values.frequency != previous.frequency || values.detune != previous.detune
                    || values.quality != previous.quality || values.gain != previous.gain
            else { return previous.transfer }
            let next = transfer(frame)
            previous = (
                frequency: values.frequency, detune: values.detune, quality: values.quality,
                gain: values.gain, transfer: next
            )
            return next
        }
    }
}

extension AudioBiquad.Shape {
    /// The standard's coefficients. At both ends of the frequency range, and
    /// without a positive quality, they degenerate to the constants they approach.
    func transfer(
        frequency: Double,
        detune: Double,
        quality: Double,
        gain: Double,
        sampleRate: Double
    ) -> AudioTransferFunction {
        let coefficients = coefficients(
            frequency: frequency,
            detune: detune,
            quality: quality,
            gain: gain,
            sampleRate: sampleRate
        )
        return AudioTransferFunction(
            feedforward: [coefficients.b0, coefficients.b1, coefficients.b2],
            feedback: [1, coefficients.a1, coefficients.a2]
        )
    }

    fileprivate func coefficients(
        frequency: Double,
        detune: Double,
        quality: Double,
        gain: Double,
        sampleRate: Double
    ) -> AudioBiquadTransfer {
        let nyquist = sampleRate / 2
        let detuned = detune == 0 ? frequency : frequency * exp2(detune / 1200)
        let cutoff = min(max(detuned, 0), nyquist)
        let amplitude: Double
        switch self {
        case .peaking, .lowshelf, .highshelf: amplitude = pow(10, gain / 40)
        default: amplitude = 1
        }
        let isLowest = cutoff == 0
        let isHighest = cutoff == nyquist
        var constant: Double?
        switch self {
        case .lowpass: constant = isLowest ? 0 : isHighest ? 1 : nil
        case .highpass: constant = isLowest ? 1 : isHighest ? 0 : nil
        case .bandpass: constant = isLowest || isHighest ? 0 : quality <= 0 ? 1 : nil
        case .notch: constant = isLowest || isHighest ? 1 : quality <= 0 ? 0 : nil
        case .allpass: constant = isLowest || isHighest ? 1 : quality <= 0 ? -1 : nil
        case .peaking:
            constant = isLowest || isHighest ? 1 : quality <= 0 ? amplitude * amplitude : nil
        case .lowshelf: constant = isLowest ? 1 : isHighest ? amplitude * amplitude : nil
        case .highshelf: constant = isLowest ? amplitude * amplitude : isHighest ? 1 : nil
        }
        if let constant { return AudioBiquadTransfer(constant: constant) }

        let angle = 2 * Double.pi * cutoff / sampleRate
        let cosine = cos(angle)
        let sine = sin(angle)
        switch self {
        case .lowpass:
            return Self.lowpassCoefficients(
                cutoff: cutoff,
                sampleRate: sampleRate,
                resonanceScale: 1 / (2 * pow(10, quality / 20))
            )
        case .highpass:
            let resonance = sine / (2 * pow(10, quality / 20))
            return AudioBiquadTransfer(
                feedforward: ((1 + cosine) / 2, -(1 + cosine), (1 + cosine) / 2),
                feedback: (1 + resonance, -2 * cosine, 1 - resonance)
            )
        case .bandpass:
            let alpha = sine / (2 * quality)
            return AudioBiquadTransfer(
                feedforward: (alpha, 0, -alpha),
                feedback: (1 + alpha, -2 * cosine, 1 - alpha)
            )
        case .notch:
            let alpha = sine / (2 * quality)
            return AudioBiquadTransfer(
                feedforward: (1, -2 * cosine, 1),
                feedback: (1 + alpha, -2 * cosine, 1 - alpha)
            )
        case .allpass:
            let alpha = sine / (2 * quality)
            return AudioBiquadTransfer(
                feedforward: (1 - alpha, -2 * cosine, 1 + alpha),
                feedback: (1 + alpha, -2 * cosine, 1 - alpha)
            )
        case .peaking:
            let alpha = sine / (2 * quality)
            return AudioBiquadTransfer(
                feedforward: (1 + alpha * amplitude, -2 * cosine, 1 - alpha * amplitude),
                feedback: (1 + alpha / amplitude, -2 * cosine, 1 - alpha / amplitude)
            )
        case .lowshelf:
            // A shelf has a fixed slope of one, which leaves the root of two.
            let slope = sine * 2.0.squareRoot() * amplitude.squareRoot()
            let (sum, difference) = (amplitude + 1, amplitude - 1)
            return AudioBiquadTransfer(
                feedforward: (
                    amplitude * (sum - difference * cosine + slope),
                    2 * amplitude * (difference - sum * cosine),
                    amplitude * (sum - difference * cosine - slope)
                ),
                feedback: (
                    sum + difference * cosine + slope,
                    -2 * (difference + sum * cosine),
                    sum + difference * cosine - slope
                )
            )
        case .highshelf:
            let slope = sine * 2.0.squareRoot() * amplitude.squareRoot()
            let (sum, difference) = (amplitude + 1, amplitude - 1)
            return AudioBiquadTransfer(
                feedforward: (
                    amplitude * (sum + difference * cosine + slope),
                    -2 * amplitude * (difference + sum * cosine),
                    amplitude * (sum + difference * cosine - slope)
                ),
                feedback: (
                    sum - difference * cosine + slope,
                    2 * (difference - sum * cosine),
                    sum - difference * cosine - slope
                )
            )
        }
    }

    /// A lowpass takes its quality in decibels.
    fileprivate static func lowpassCoefficients(
        cutoff: Double,
        sampleRate: Double,
        resonanceScale: Double
    ) -> AudioBiquadTransfer {
        if cutoff == 0 { return AudioBiquadTransfer(constant: 0) }
        if cutoff == sampleRate / 2 { return AudioBiquadTransfer(constant: 1) }
        let angle = 2 * Double.pi * cutoff / sampleRate
        let cosine = cos(angle)
        let resonance = sin(angle) * resonanceScale
        return AudioBiquadTransfer(
            feedforward: ((1 - cosine) / 2, 1 - cosine, (1 - cosine) / 2),
            feedback: (1 + resonance, -2 * cosine, 1 - resonance)
        )
    }
}

struct AudioIIRFilter: AudioEffect {
    let transfer: AudioTransferFunction
    private var filters: AudioFilterBank

    init(_ transfer: AudioTransferFunction) {
        self.transfer = transfer
        filters = AudioFilterBank(order: max(transfer.feedforward.count, transfer.feedback.count) - 1)
    }

    var isRinging: Bool { filters.isRinging }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        filters.process(input) { [transfer] _ in transfer }
    }
}
