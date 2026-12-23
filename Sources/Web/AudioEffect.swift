import Accelerate
import Foundation

/// A processor with a history of its own. Effects are values, so an offline
/// render works on copies while script keeps reading the originals.
protocol AudioEffect: Sendable {
    /// How many frames of past input script can still read.
    var memory: Int { get }
    /// Silent input can still lead to output that is not at rest.
    var isRinging: Bool { get }
    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus
    /// Take over what script can observe of a finished render.
    mutating func adoptProgress(of rendered: Self)
}

extension AudioEffect {
    var memory: Int { 0 }
    var isRinging: Bool { false }
    mutating func adoptProgress(of rendered: Self) {}

    mutating func adopt(_ rendered: any AudioEffect) {
        if let rendered = rendered as? Self { adoptProgress(of: rendered) }
    }
}

/// What an effect sees of one render quantum besides its input.
struct AudioBlock {
    let params: [AudioGraph.Signal]
    let sampleRate: Double
    /// The nine parameters of the AudioListener, one per channel.
    let listener: AudioBus?
}

extension AudioBus {
    /// Holds nothing but zeros, whether or not the source is processing.
    var isSilent: Bool { !isActive || samples.allSatisfy { $0 == 0 } }

    subscript(channel: Int, frame: Int) -> Float {
        get { samples[channel * AudioGraph.quantum + frame] }
        set { samples[channel * AudioGraph.quantum + frame] = newValue }
    }

    func mixed(to channelCount: Int) -> AudioBus {
        guard channelCount != self.channelCount else { return self }
        var output = AudioBus(channelCount: channelCount)
        output.add(self, interpretation: .speakers)
        return output
    }
}

/// Unnormalized complex discrete Fourier transforms of one size. Executing a
/// setup does not change it, so one instance serves every thread.
final class AudioFourierTransform: @unchecked Sendable {
    let count: Int
    private let forward: vDSP_DFT_Setup
    private let inverse: vDSP_DFT_Setup

    /// The count is a power of two from 8 on, for which a setup always exists.
    init(count: Int) {
        self.count = count
        guard let forward = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(count), .FORWARD),
            let inverse = vDSP_DFT_zop_CreateSetup(forward, vDSP_Length(count), .INVERSE)
        else { preconditionFailure("No Fourier transform of size \(count)") }
        self.forward = forward
        self.inverse = inverse
    }

    deinit {
        vDSP_DFT_DestroySetup(inverse)
        vDSP_DFT_DestroySetup(forward)
    }

    func transform(_ samples: [Float]) -> (real: [Float], imaginary: [Float]) {
        execute(forward, samples, [Float](repeating: 0, count: count))
    }

    func invert(real: [Float], imaginary: [Float]) -> [Float] { execute(inverse, real, imaginary).real }

    private func execute(
        _ setup: vDSP_DFT_Setup,
        _ real: [Float],
        _ imaginary: [Float]
    ) -> (real: [Float], imaginary: [Float]) {
        var output = (
            real: [Float](repeating: 0, count: count), imaginary: [Float](repeating: 0, count: count)
        )
        vDSP_DFT_Execute(setup, real, imaginary, &output.real, &output.imaginary)
        return output
    }
}
