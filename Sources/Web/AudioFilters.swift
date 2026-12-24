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

struct AudioBiquad: AudioEffect {
    enum Shape: String, Sendable {
        case lowpass, highpass, bandpass, lowshelf, highshelf, peaking, notch, allpass
    }

    var shape = Shape.lowpass
    private var filters = AudioFilterBank(order: 2)

    init() {}

    var isRinging: Bool { filters.isRinging }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        guard input.isActive || isRinging else { return .silence }
        let shape = shape
        func transfer(_ frame: Int) -> AudioTransferFunction {
            let values = block.params.map { Double($0[frame]) }
            return shape.transfer(
                frequency: values[0],
                detune: values[1],
                quality: values[2],
                gain: values[3],
                sampleRate: block.sampleRate
            )
        }
        let first = transfer(0)
        let isConstant = block.params.allSatisfy(\.isConstant)
        return filters.process(input) { isConstant || $0 == 0 ? first : transfer($0) }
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
        let nyquist = sampleRate / 2
        let cutoff = min(max(frequency * exp2(detune / 1200), 0), nyquist)
        let amplitude = pow(10, gain / 40)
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
        if let constant { return AudioTransferFunction(feedforward: [constant], feedback: [1]) }

        let angle = 2 * Double.pi * cutoff / sampleRate
        let cosine = cos(angle)
        let alpha = sin(angle) / (2 * quality)
        // A lowpass or highpass takes its quality in decibels.
        let resonance = sin(angle) / (2 * pow(10, quality / 20))
        // A shelf has a fixed slope of one, which leaves the root of two.
        let slope = sin(angle) * 2.0.squareRoot() * amplitude.squareRoot()
        let (sum, difference) = (amplitude + 1, amplitude - 1)
        switch self {
        case .lowpass:
            return AudioTransferFunction(
                feedforward: [(1 - cosine) / 2, 1 - cosine, (1 - cosine) / 2],
                feedback: [1 + resonance, -2 * cosine, 1 - resonance]
            )
        case .highpass:
            return AudioTransferFunction(
                feedforward: [(1 + cosine) / 2, -(1 + cosine), (1 + cosine) / 2],
                feedback: [1 + resonance, -2 * cosine, 1 - resonance]
            )
        case .bandpass:
            return AudioTransferFunction(
                feedforward: [alpha, 0, -alpha],
                feedback: [1 + alpha, -2 * cosine, 1 - alpha]
            )
        case .notch:
            return AudioTransferFunction(
                feedforward: [1, -2 * cosine, 1],
                feedback: [1 + alpha, -2 * cosine, 1 - alpha]
            )
        case .allpass:
            return AudioTransferFunction(
                feedforward: [1 - alpha, -2 * cosine, 1 + alpha],
                feedback: [1 + alpha, -2 * cosine, 1 - alpha]
            )
        case .peaking:
            return AudioTransferFunction(
                feedforward: [1 + alpha * amplitude, -2 * cosine, 1 - alpha * amplitude],
                feedback: [1 + alpha / amplitude, -2 * cosine, 1 - alpha / amplitude]
            )
        case .lowshelf:
            return AudioTransferFunction(
                feedforward: [
                    amplitude * (sum - difference * cosine + slope),
                    2 * amplitude * (difference - sum * cosine),
                    amplitude * (sum - difference * cosine - slope),
                ],
                feedback: [
                    sum + difference * cosine + slope,
                    -2 * (difference + sum * cosine),
                    sum + difference * cosine - slope,
                ]
            )
        case .highshelf:
            return AudioTransferFunction(
                feedforward: [
                    amplitude * (sum + difference * cosine + slope),
                    -2 * amplitude * (difference + sum * cosine),
                    amplitude * (sum + difference * cosine - slope),
                ],
                feedback: [
                    sum - difference * cosine + slope,
                    2 * (difference - sum * cosine),
                    sum - difference * cosine - slope,
                ]
            )
        }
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
