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

/// Places a source in space using either equal-power panning or a physically
/// modelled spherical-head HRTF (Woodworth–Schlosberg ITD and Brown–Duda
/// head-shadow filtering with front/back and elevation spectral cues).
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

    private var hrtf = HRTFProcessor()

    init() {}

    var isRinging: Bool { panningModel == .headRelated && hrtf.isRinging }

    private struct Direction {
        /// Listener-space unit direction: +x right, +y up, +z forward.
        let local: SIMD3<Double>
        let azimuth: Double
        let gain: Float
    }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        guard input.isActive || isRinging, let listener = block.listener, listener.channelCount == 9 else {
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
        func direction(_ frame: Int) -> Direction {
            let offset = vector(0, frame) - listenerVector(0, frame)
            let local = Self.localDirection(
                of: offset,
                forward: listenerVector(3, frame),
                up: listenerVector(6, frame)
            )
            let azimuth = atan2(local.x, local.z) * 180 / .pi
            let gain = Float(distanceGain(simd_length(offset)) * coneGain(-offset, facing: vector(3, frame)))
            return Direction(local: local, azimuth: azimuth, gain: gain)
        }
        let isConstant =
            block.params.allSatisfy(\.isConstant)
            && (0..<9).allSatisfy { channel in
                let samples = listener.channel(channel)
                return samples.allSatisfy { $0 == samples.first }
            }
        var output = AudioBus(channelCount: 2)
        if panningModel == .headRelated {
            hrtf.prepare(sampleRate: block.sampleRate)
            if input.isActive {
                hrtf.resetRing(sampleRate: block.sampleRate)
            } else {
                hrtf.consumeRingQuantum()
            }
            var current = direction(0)
            var leftEar = HRTFEarParameters(
                cosAngle: -current.local.x,
                front: current.local.z,
                elevation: current.local.y,
                sampleRate: block.sampleRate
            )
            var rightEar = HRTFEarParameters(
                cosAngle: current.local.x,
                front: current.local.z,
                elevation: current.local.y,
                sampleRate: block.sampleRate
            )
            for frame in 0..<AudioGraph.quantum {
                if !isConstant {
                    current = direction(frame)
                    leftEar = HRTFEarParameters(
                        cosAngle: -current.local.x,
                        front: current.local.z,
                        elevation: current.local.y,
                        sampleRate: block.sampleRate
                    )
                    rightEar = HRTFEarParameters(
                        cosAngle: current.local.x,
                        front: current.local.z,
                        elevation: current.local.y,
                        sampleRate: block.sampleRate
                    )
                }
                let leftInput: Float
                let rightInput: Float
                if !input.isActive {
                    leftInput = 0
                    rightInput = 0
                } else if input.channelCount > 1 {
                    let l = input[0, frame]
                    let r = input[1, frame]
                    leftInput = (0.75 * l + 0.25 * r) * current.gain
                    rightInput = (0.25 * l + 0.75 * r) * current.gain
                } else {
                    let mono = input[0, frame] * current.gain
                    leftInput = mono
                    rightInput = mono
                }
                output[0, frame] = hrtf.left.process(sample: leftInput, parameters: leftEar)
                output[1, frame] = hrtf.right.process(sample: rightInput, parameters: rightEar)
            }
            return output
        }

        guard input.isActive else { return .silence }
        var current = direction(0)
        var pan = Self.equalPowerPan(azimuth: current.azimuth, isMono: input.channelCount == 1)
        for frame in 0..<AudioGraph.quantum {
            if !isConstant {
                current = direction(frame)
                pan = Self.equalPowerPan(azimuth: current.azimuth, isMono: input.channelCount == 1)
            }
            pan.apply(to: input, at: frame, gain: current.gain, output: &output)
        }
        return output
    }

    private static func equalPowerPan(azimuth: Double, isMono: Bool) -> AudioPanGains {
        // Sources behind the listener sound as if mirrored to the front.
        let folded = azimuth < -90 ? -180 - azimuth : azimuth > 90 ? 180 - azimuth : azimuth
        return AudioPanGains(position: folded / 90, isMono: isMono)
    }

    /// Unit direction vector in listener coordinates (+x right, +y up, +z forward).
    private static func localDirection(
        of offset: SIMD3<Double>,
        forward: SIMD3<Double>,
        up: SIMD3<Double>
    ) -> SIMD3<Double> {
        let right = simd_cross(forward, up)
        guard simd_length(offset) > 0, simd_length(right) > 0, simd_length(forward) > 0 else {
            return SIMD3(0, 0, 1)
        }
        let side = simd_normalize(right)
        let ahead = simd_normalize(forward)
        let trueUp = simd_cross(side, ahead)
        let unit = simd_normalize(offset)
        return SIMD3(simd_dot(unit, side), simd_dot(unit, trueUp), simd_dot(unit, ahead))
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

/// Per-ear Woodworth–Schlosberg ITD and Brown–Duda spherical-head shadow filter
/// parameters derived from the angle to the ear axis and listener-space orientation.
private struct HRTFEarParameters {
    private static let headRadius = 0.0875
    private static let speedOfSound = 343.0
    private static let omega0 = speedOfSound / headRadius
    private static let alphaMin = 0.1
    private static let thetaMin = 150.0 * .pi / 180.0

    let delaySamples: Double
    let b0: Double
    let b1: Double
    let a1: Double
    let levelGain: Double

    init(cosAngle: Double, front: Double, elevation: Double, sampleRate: Double) {
        let clampedCos = min(max(cosAngle, -1), 1)
        let theta = acos(clampedCos)
        // Woodworth–Schlosberg ITD around a rigid sphere of radius a.
        let tau =
            theta <= .pi / 2
            ? (Self.headRadius / Self.speedOfSound) * (1 - cos(theta))
            : (Self.headRadius / Self.speedOfSound) * (1 + theta - .pi / 2)
        delaySamples = max(0, tau * sampleRate)

        // Brown–Duda (1998) spherical head-shadow filter with subtle front/back
        // and elevation pinna tilt, bilinearly transformed to the target sample rate.
        let clampedTheta = min(theta, Self.thetaMin)
        let shadowAlpha =
            (1 + Self.alphaMin / 2) + (1 - Self.alphaMin / 2) * cos(clampedTheta * .pi / Self.thetaMin)
        let pinnaTilt = max(0.5, 1.0 + 0.15 * front + 0.12 * elevation)
        let alpha = shadowAlpha * pinnaTilt
        let k = (2 * sampleRate) / Self.omega0
        let denom = 1 + k
        b0 = (1 + k * alpha) / denom
        b1 = (1 - k * alpha) / denom
        a1 = (1 - k) / denom

        // Broadband interaural level attenuation across the head shadow.
        levelGain = 0.65 + 0.35 * clampedCos
    }
}

private struct HRTFEarChannel: Sendable {
    private var ring: [Float] = []
    private var writeIndex = 0
    private var previousInput = 0.0
    private var previousOutput = 0.0

    mutating func configure(capacity: Int) {
        guard ring.count != capacity else { return }
        ring = [Float](repeating: 0, count: capacity)
        writeIndex = 0
        previousInput = 0
        previousOutput = 0
    }

    mutating func process(sample: Float, parameters: HRTFEarParameters) -> Float {
        let capacity = ring.count
        guard capacity > 2 else { return sample }
        ring[writeIndex] = sample
        let delay = min(parameters.delaySamples, Double(capacity - 2))
        let whole = Int(delay.rounded(.down))
        let fraction = Float(delay - Double(whole))
        var i0 = writeIndex - whole
        if i0 < 0 { i0 += capacity }
        var i1 = i0 - 1
        if i1 < 0 { i1 += capacity }
        let delayed = Double(ring[i0] * (1 - fraction) + ring[i1] * fraction)
        writeIndex += 1
        if writeIndex == capacity { writeIndex = 0 }

        var filtered =
            parameters.b0 * delayed + parameters.b1 * previousInput - parameters.a1 * previousOutput
        if !filtered.isFinite || abs(filtered) < 1e-12 { filtered = 0 }
        previousInput = delayed
        previousOutput = filtered
        return Float(filtered * parameters.levelGain)
    }
}

private struct HRTFProcessor: Sendable {
    var left = HRTFEarChannel()
    var right = HRTFEarChannel()
    private var configuredRate = 0.0
    private var remainingRingFrames = 0

    var isRinging: Bool { remainingRingFrames > 0 }

    mutating func prepare(sampleRate: Double) {
        guard sampleRate > 0, configuredRate != sampleRate else { return }
        configuredRate = sampleRate
        // 1.5 ms comfortably covers the maximum Woodworth–Schlosberg ITD (~0.66 ms) at any sample rate.
        let capacity = max(64, Int((0.0015 * sampleRate).rounded(.up)) + 4)
        left.configure(capacity: capacity)
        right.configure(capacity: capacity)
    }

    mutating func resetRing(sampleRate: Double) {
        // Retain enough tail for maximum ITD (~0.66 ms) plus Brown–Duda filter decay (~4 ms).
        remainingRingFrames = max(AudioGraph.quantum, Int((0.005 * sampleRate).rounded(.up)))
    }

    mutating func consumeRingQuantum() {
        remainingRingFrames = max(0, remainingRingFrames - AudioGraph.quantum)
    }
}
