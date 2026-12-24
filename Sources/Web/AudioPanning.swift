import Foundation
import simd

/// Equal-power panning between two speakers, shared by both panner nodes.
private struct AudioPanGains {
    let left: Float
    let right: Float
    /// A stereo source keeps the side it is panned to and folds the other onto it.
    let isLeftward: Bool

    /// The position runs from -1 on the left to 1 on the right.
    init(position: Double, isMono: Bool) {
        isLeftward = position <= 0
        let share = isMono ? (position + 1) / 2 : isLeftward ? position + 1 : position
        left = Float(cos(share * .pi / 2))
        right = Float(sin(share * .pi / 2))
    }

    func apply(to input: AudioBus, at frame: Int, gain: Float = 1, output: inout AudioBus) {
        let first = input[0, frame] * gain
        guard input.channelCount > 1 else {
            output[0, frame] = first * left
            output[1, frame] = first * right
            return
        }
        let second = input[1, frame] * gain
        output[0, frame] = isLeftward ? first + second * left : first * left
        output[1, frame] = isLeftward ? second * right : second + first * right
    }
}

struct AudioStereoPanner: AudioEffect {
    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        guard input.isActive else { return .silence }
        let pan = block.params[0]
        let isMono = input.channelCount == 1
        var output = AudioBus(channelCount: 2)
        var gains = AudioPanGains(position: Double(pan[0]), isMono: isMono)
        for frame in 0..<AudioGraph.quantum {
            if !pan.isConstant { gains = AudioPanGains(position: Double(pan[frame]), isMono: isMono) }
            gains.apply(to: input, at: frame, output: &output)
        }
        return output
    }
}

/// Offers the parameters of an AudioListener to the panners that it hears.
struct AudioListenerPosition: AudioEffect {
    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        var output = AudioBus(channelCount: block.params.count)
        for channel in block.params.indices {
            for frame in 0..<AudioGraph.quantum { output[channel, frame] = block.params[channel][frame] }
        }
        return output
    }
}

/// Places a source in space. Panning always uses the equal-power model, because the
/// engine has no measured impulse responses for the head-related one.
struct AudioPanner: AudioEffect {
    enum DistanceModel: String, Sendable { case linear, inverse, exponential }
    enum PanningModel: String, Sendable {
        case equalPower = "equalpower"
        case headRelated = "HRTF"
    }

    /// The model that script asked for, which it can read back.
    var panningModel = PanningModel.equalPower
    var distanceModel = DistanceModel.inverse
    var refDistance = 1.0
    var maxDistance = 10_000.0
    var rolloffFactor = 1.0
    var coneInnerAngle = 360.0
    var coneOuterAngle = 360.0
    var coneOuterGain = 0.0

    init() {}

    private struct Placement {
        let pan: AudioPanGains
        let gain: Float
    }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        guard input.isActive, let listener = block.listener, listener.channelCount == 9 else {
            return .silence
        }
        func vector(_ first: Int, _ frame: Int) -> SIMD3<Double> {
            SIMD3(
                Double(block.params[first][frame]),
                Double(block.params[first + 1][frame]),
                Double(block.params[first + 2][frame])
            )
        }
        func listenerVector(_ first: Int, _ frame: Int) -> SIMD3<Double> {
            SIMD3(
                Double(listener[first, frame]),
                Double(listener[first + 1, frame]),
                Double(listener[first + 2, frame])
            )
        }
        func placement(_ frame: Int) -> Placement {
            let offset = vector(0, frame) - listenerVector(0, frame)
            let azimuth = Self.azimuth(
                of: offset,
                forward: listenerVector(3, frame),
                up: listenerVector(6, frame)
            )
            return Placement(
                // Sources behind the listener sound as if mirrored to the front.
                pan: AudioPanGains(
                    position: (azimuth < -90 ? -180 - azimuth : azimuth > 90 ? 180 - azimuth : azimuth) / 90,
                    isMono: input.channelCount == 1
                ),
                gain: Float(distanceGain(simd_length(offset)) * coneGain(-offset, facing: vector(3, frame)))
            )
        }
        let isConstant =
            block.params.allSatisfy(\.isConstant)
            && (0..<9).allSatisfy { channel in
                let samples = listener.channel(channel)
                return samples.allSatisfy { $0 == samples.first }
            }
        var output = AudioBus(channelCount: 2)
        var current = placement(0)
        for frame in 0..<AudioGraph.quantum {
            if !isConstant { current = placement(frame) }
            current.pan.apply(to: input, at: frame, gain: current.gain, output: &output)
        }
        return output
    }

    /// Degrees from straight ahead to the source, from -180 to 180 and positive on the right.
    private static func azimuth(
        of offset: SIMD3<Double>,
        forward: SIMD3<Double>,
        up: SIMD3<Double>
    ) -> Double {
        let right = simd_cross(forward, up)
        guard simd_length(offset) > 0, simd_length(right) > 0 else { return 0 }
        let side = simd_normalize(right)
        let ahead = simd_normalize(forward)
        // The angle from the axes that lie in the listener's horizontal plane.
        return atan2(simd_dot(offset, side), simd_dot(offset, ahead)) * 180 / .pi
    }

    private func distanceGain(_ distance: Double) -> Double {
        switch distanceModel {
        case .linear:
            let nearest = min(refDistance, maxDistance)
            let farthest = max(refDistance, maxDistance)
            let rolloff = min(max(rolloffFactor, 0), 1)
            guard farthest > nearest else { return 1 - rolloff }
            let clamped = min(max(distance, nearest), farthest)
            return 1 - rolloff * (clamped - nearest) / (farthest - nearest)
        case .inverse:
            guard refDistance > 0 else { return 0 }
            return refDistance / (refDistance + rolloffFactor * (max(distance, refDistance) - refDistance))
        case .exponential:
            guard refDistance > 0 else { return 0 }
            return pow(max(distance, refDistance) / refDistance, -rolloffFactor)
        }
    }

    /// The gain for a listener in the given direction of a source that faces another.
    private func coneGain(_ direction: SIMD3<Double>, facing orientation: SIMD3<Double>) -> Double {
        guard simd_length(orientation) > 0, coneInnerAngle != 360 || coneOuterAngle != 360,
            simd_length(direction) > 0
        else { return 1 }
        let cosine = simd_dot(simd_normalize(direction), simd_normalize(orientation))
        let angle = acos(min(max(cosine, -1), 1)) * 180 / .pi
        let inner = abs(coneInnerAngle) / 2
        let outer = abs(coneOuterAngle) / 2
        if angle <= inner { return 1 }
        if angle >= outer { return coneOuterGain }
        let progress = (angle - inner) / (outer - inner)
        return 1 - progress + coneOuterGain * progress
    }
}
