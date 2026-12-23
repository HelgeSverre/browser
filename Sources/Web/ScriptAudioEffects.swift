import Foundation
import JavaScript

/// Script-visible state of one AudioListener.
final class ScriptAudioListener: JSReferenceHolder {
    static let paramNames = ["position", "forward", "up"].flatMap { name in "XYZ".map { "\(name)\($0)" } }

    let node: ScriptAudioNode
    private(set) var params: [JSObject]

    init(node: ScriptAudioNode, params: [JSObject]) {
        self.node = node
        self.params = params
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        params.claimStorage()
        for param in params { graph.visit(.object(param)) }
    }

    func releaseReferences() { params = [] }

    static func require(_ receiver: JSValue) throws -> ScriptAudioListener {
        guard case .object(let object) = receiver, let state = object.hostState as? ScriptAudioListener else {
            throw JSError.type("Expected an AudioListener receiver")
        }
        return state
    }
}

/// The nodes that process audio with an `AudioEffect`.
extension ScriptAudioNodes {
    // MARK: Creation

    static func structure(of kind: Kind, options: ScriptAudioOptions) throws -> Structure {
        switch kind {
        case .merger: return Structure(inputs: try options.unsignedLong("numberOfInputs"))
        case .splitter: return Structure(outputs: try options.unsignedLong("numberOfOutputs"))
        case .delay: return Structure(maximumDelay: try options.double("maxDelayTime"))
        case .iir:
            guard let feedback = try options.member("feedback"),
                let feedforward = try options.member("feedforward")
            else { throw JSError.type("IIRFilterOptions requires feedback and feedforward") }
            return Structure(transfer: try transfer(feedforward, feedback, in: options.context))
        default: return Structure()
        }
    }

    static func structure(
        of kind: Kind,
        arguments: [JSValue],
        in context: JSContext
    ) throws -> Structure {
        switch kind {
        case .merger: return Structure(inputs: try arguments.optional(0).map(context.audioUnsignedLong))
        case .splitter: return Structure(outputs: try arguments.optional(0).map(context.audioUnsignedLong))
        case .delay: return Structure(maximumDelay: try arguments.optional(0).map(context.audioDouble))
        case .iir:
            let feedback = try arguments.required(1)
            return Structure(transfer: try transfer(arguments[0], feedback, in: context))
        default: return Structure()
        }
    }

    private static func transfer(
        _ feedforward: JSValue,
        _ feedback: JSValue,
        in context: JSContext
    ) throws -> AudioTransferFunction {
        let feedforward = try context.iterate(feedforward).map(context.audioDouble)
        let feedback = try context.iterate(feedback).map(context.audioDouble)
        guard (1...20).contains(feedforward.count), (1...20).contains(feedback.count) else {
            throw JSHostException("NotSupportedError", "A filter takes from 1 to 20 coefficients")
        }
        guard feedforward.contains(where: { $0 != 0 }), feedback[0] != 0 else {
            throw JSHostException("InvalidStateError", "These coefficients do not describe a filter")
        }
        return AudioTransferFunction(feedforward: feedforward, feedback: feedback)
    }

    static func makeEffect(
        _ kind: Kind,
        _ structure: Structure,
        in graph: ScriptAudioGraph
    ) throws -> ScriptAudioNode {
        var channels = AudioGraph.Channels()
        if kind.isStereoBound { channels.mode = .clampedMax }
        let effect: any AudioEffect
        var params: [AudioGraph.Param] = []
        switch kind {
        case .compressor:
            effect = AudioCompressor(sampleRate: graph.sampleRate)
            params = [
                .init(default: -24, range: -100...0, isAudioRate: false),
                .init(default: 30, range: 0...40, isAudioRate: false),
                .init(default: 12, range: 1...20, isAudioRate: false),
                .init(default: 0.003, range: 0...1, isAudioRate: false),
                .init(default: 0.25, range: 0...1, isAudioRate: false),
            ]
        case .biquad:
            effect = AudioBiquad()
            let largest = Float.greatestFiniteMagnitude
            params = [
                .init(default: 350, range: 0...Float(graph.sampleRate / 2), isCompound: true),
                .init(default: 0, range: -153_600...153_600, isCompound: true),
                .init(default: 1),
                // The largest gain whose amplitude is still a finite number.
                .init(default: 0, range: -largest...Float(40 * log10(Double(largest)))),
            ]
        case .iir:
            guard let transfer = structure.transfer else {
                throw JSError.type("An IIRFilterNode requires its coefficients")
            }
            effect = AudioIIRFilter(transfer)
        case .analyser: effect = AudioAnalyserTap()
        case .shaper: effect = AudioWaveShaper()
        case .delay:
            let maximum = structure.maximumDelay ?? 1
            guard maximum > 0, maximum < 180 else {
                throw JSHostException("NotSupportedError", "The longest delay is below three minutes")
            }
            effect = AudioDelay(maximum: maximum, sampleRate: graph.sampleRate)
            params = [.init(default: 0, range: 0...Float(maximum))]
        case .stereoPanner:
            effect = AudioStereoPanner()
            params = [.init(default: 0, range: -1...1)]
        case .panner:
            effect = AudioPanner()
            // The position is the origin, and the orientation points along the x axis.
            params = [0, 0, 0, 1, 0, 0].map { .init(default: $0) }
        case .convolver: effect = AudioConvolver()
        case .destination, .stream, .gain, .merger, .splitter, .constant, .oscillator, .bufferSource:
            preconditionFailure("These nodes have processors of their own")
        }
        return ScriptAudioNode(.effect(effect), in: graph, inputs: 1, channels: channels, params: params)
    }

    static func makeListener(in graph: ScriptAudioGraph) -> ScriptAudioNode {
        ScriptAudioNode(
            .effect(AudioListenerPosition()),
            in: graph,
            inputs: 0,
            // At the origin, facing into the screen with the head upright.
            params: [0, 0, 0, 0, 0, -1, 0, 1, 0].map { .init(default: $0) }
        )
    }

    static func applyEffectOptions(
        _ options: ScriptAudioOptions,
        to state: ScriptAudioNodeState,
        in context: JSContext
    ) throws {
        switch state.kind {
        case .biquad:
            guard let shape = try options.enumeration("type", AudioBiquad.Shape.self) else { return }
            state.updateEffect(AudioBiquad.self) { $0.shape = shape }
        case .analyser:
            let spectrum = try state.requireSpectrum()
            let size = try options.unsignedLong("fftSize")
            let maximum = try options.double("maxDecibels")
            let minimum = try options.double("minDecibels")
            let smoothing = try options.double("smoothingTimeConstant")
            if let size { try spectrum.setSize(size) }
            try spectrum.setLevels(
                minimum: minimum ?? spectrum.minDecibels,
                maximum: maximum ?? spectrum.maxDecibels
            )
            if let smoothing { try spectrum.setSmoothing(smoothing) }
        case .shaper:
            if let curve = try options.member("curve"), !curve.isNullish {
                let bytes = try context.iterate(curve).map(context.audioFloat).withUnsafeBytes { Array($0) }
                let array = try context.makeBufferView(
                    .typedArray(.float32),
                    bytes: bytes,
                    byteOffset: 0,
                    byteLength: bytes.count
                )
                try setCurve(array, of: state, in: context)
            }
            if let oversampling = try options.enumeration("oversample", AudioWaveShaper.Oversampling.self) {
                state.updateEffect(AudioWaveShaper.self) { $0.oversampling = oversampling }
            }
        case .panner: try applyPannerOptions(options, to: state)
        case .convolver:
            let buffer = try options.member("buffer")
            state.normalizesResponse = try options.member("disableNormalization")?.isTruthy != true
            if let buffer { try setResponse(buffer, of: state, in: context) }
        default: return
        }
    }

    // MARK: Interfaces

    func installEffects(in context: JSContext, inheriting parent: JSObject) {
        _ = install("ChannelSplitterNode", .splitter, in: context, inheriting: parent)

        let compressor = install("DynamicsCompressorNode", .compressor, in: context, inheriting: parent)
        Self.installParams(of: .compressor, on: compressor)
        compressor.getter("reduction") { receiver in
            let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .compressor }).state
            return .number(Double(state.effect(AudioCompressor.self).reduction))
        }

        let biquad = install("BiquadFilterNode", .biquad, in: context, inheriting: parent)
        Self.installParams(of: .biquad, on: biquad)
        Self.enumeration("type", \AudioBiquad.shape, of: .biquad, on: biquad, in: context)
        Self.installResponse(on: biquad, of: .biquad, in: context) { state in
            let values = state.edit { graph in
                state.params.indices.map { index -> Double in
                    let param = graph[param: .init(node: state.node.id, index: index)]
                    return Double(min(max(param.current, param.range.lowerBound), param.range.upperBound))
                }
            }
            return state.effect(AudioBiquad.self).shape.transfer(
                frequency: values[0],
                detune: values[1],
                quality: values[2],
                gain: values[3],
                sampleRate: state.node.graph.sampleRate
            )
        }

        let iir = install("IIRFilterNode", .iir, in: context, inheriting: parent)
        Self.installResponse(on: iir, of: .iir, in: context) { $0.effect(AudioIIRFilter.self).transfer }

        Self.installAnalyser(
            on: install("AnalyserNode", .analyser, in: context, inheriting: parent),
            in: context
        )

        let shaper = install("WaveShaperNode", .shaper, in: context, inheriting: parent)
        shaper.accessor(
            "curve",
            get: { receiver in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .shaper }).state
                return state.attachment.map(JSValue.object) ?? .null
            },
            set: { [weak context] receiver, value in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .shaper }).state
                guard let context else { throw JSError.host("WaveShaperNode realm closed") }
                try Self.setCurve(value, of: state, in: context)
            }
        )
        Self.enumeration("oversample", \AudioWaveShaper.oversampling, of: .shaper, on: shaper, in: context)

        let delay = install("DelayNode", .delay, in: context, inheriting: parent)
        Self.installParams(of: .delay, on: delay)
        let stereo = install("StereoPannerNode", .stereoPanner, in: context, inheriting: parent)
        Self.installParams(of: .stereoPanner, on: stereo)
        Self.installPanner(on: install("PannerNode", .panner, in: context, inheriting: parent), in: context)
        Self.installConvolver(
            on: install("ConvolverNode", .convolver, in: context, inheriting: parent),
            in: context
        )
    }

    /// An attribute that holds one name of an enumeration and ignores all others.
    private static func enumeration<Effect: AudioEffect, Value: RawRepresentable<String> & Sendable>(
        _ name: String,
        _ keyPath: WritableKeyPath<Effect, Value>,
        of kind: Kind,
        on interface: JSHostInterface,
        in context: JSContext
    ) {
        interface.accessor(
            name,
            get: { receiver in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == kind }).state
                return .string(state.effect(Effect.self)[keyPath: keyPath].rawValue)
            },
            set: { [weak context] receiver, value in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == kind }).state
                guard let context else { throw JSError.host("AudioNode realm closed") }
                guard let value = Value(rawValue: try context.string(value)) else { return }
                state.updateEffect(Effect.self) { $0[keyPath: keyPath] = value }
            }
        )
    }

    private static func installResponse(
        on interface: JSHostInterface,
        of kind: Kind,
        in context: JSContext,
        transfer: @escaping (ScriptAudioNodeState) -> AudioTransferFunction
    ) {
        interface.method("getFrequencyResponse", length: 3) { [weak context] receiver, arguments in
            let state = try ScriptAudioNodeState.require(receiver, where: { $0 == kind }).state
            guard let context else { throw JSError.host("AudioNode realm closed") }
            _ = try arguments.required(2)
            let views = try arguments.prefix(3).map { try context.floatView($0) }
            guard views[1].byteLength == views[0].byteLength, views[2].byteLength == views[0].byteLength
            else { throw JSHostException("InvalidAccessError", "The three arrays differ in length") }
            let response = transfer(state).response(
                at: try views[0].copiedFloats(),
                sampleRate: state.node.graph.sampleRate
            )
            try views[1].write(response.magnitude)
            try views[2].write(response.phase)
            return .undefined
        }
    }

    // MARK: Analyser

    private static func installAnalyser(on interface: JSHostInterface, in context: JSContext) {
        func spectrum(_ receiver: JSValue) throws -> (state: ScriptAudioNodeState, spectrum: AudioSpectrum) {
            let state = try ScriptAudioNodeState.require(receiver).state
            return (state, try state.requireSpectrum())
        }
        func realm(_ context: JSContext?) throws -> JSContext {
            guard let context else { throw JSError.host("AnalyserNode realm closed") }
            return context
        }
        interface.accessor(
            "fftSize",
            get: { .number(Double(try spectrum($0).spectrum.size)) },
            set: { [weak context] receiver, value in
                try spectrum(receiver).spectrum.setSize(try realm(context).audioUnsignedLong(value))
            }
        )
        interface.getter("frequencyBinCount") { .number(Double(try spectrum($0).spectrum.binCount)) }
        interface.accessor(
            "minDecibels",
            get: { .number(try spectrum($0).spectrum.minDecibels) },
            set: { [weak context] receiver, value in
                let spectrum = try spectrum(receiver).spectrum
                let level = try realm(context).audioDouble(value)
                try spectrum.setLevels(minimum: level, maximum: spectrum.maxDecibels)
            }
        )
        interface.accessor(
            "maxDecibels",
            get: { .number(try spectrum($0).spectrum.maxDecibels) },
            set: { [weak context] receiver, value in
                let spectrum = try spectrum(receiver).spectrum
                let level = try realm(context).audioDouble(value)
                try spectrum.setLevels(minimum: spectrum.minDecibels, maximum: level)
            }
        )
        interface.accessor(
            "smoothingTimeConstant",
            get: { .number(try spectrum($0).spectrum.smoothing) },
            set: { [weak context] receiver, value in
                try spectrum(receiver).spectrum.setSmoothing(try realm(context).audioDouble(value))
            }
        )

        /// The latest samples and the frame where they end.
        func latest(_ state: ScriptAudioNodeState, _ count: Int) -> (samples: [Float], frame: Int) {
            state.edit { graph in
                let tap = graph.effect(state.node.id, as: AudioAnalyserTap.self)
                return (tap?.latest(count) ?? [], graph.frame)
            }
        }
        for (name, isFrequency) in [("FrequencyData", true), ("TimeDomainData", false)] {
            interface.method("getFloat\(name)", length: 1) { [weak context] receiver, arguments in
                let (state, spectrum) = try spectrum(receiver)
                let view = try realm(context).floatView(try arguments.required(0))
                let (samples, frame) = latest(state, spectrum.size)
                try view.write(isFrequency ? spectrum.levels(of: samples, endingAt: frame) : samples)
                return .undefined
            }
            interface.method("getByte\(name)", length: 1) { [weak context] receiver, arguments in
                let (state, spectrum) = try spectrum(receiver)
                let value = try arguments.required(0)
                guard value.typedArrayKind == .uint8 else { throw JSError.type("Expected a Uint8Array") }
                let view = try realm(context).bufferView(value)
                let (samples, frame) = latest(state, spectrum.size)
                let bytes =
                    isFrequency
                    ? spectrum.levels(of: samples, endingAt: frame).map(spectrum.byte(forLevel:))
                    : samples.map(AudioSpectrum.byte(forSample:))
                try view.replaceBytes(Array(bytes.prefix(view.byteLength)))
                return .undefined
            }
        }
    }

    // MARK: Wave shaper

    private static func setCurve(
        _ value: JSValue,
        of state: ScriptAudioNodeState,
        in context: JSContext
    ) throws {
        guard !value.isNullish, case .object(let object) = value else {
            guard value.isNullish else { throw JSError.type("Expected a Float32Array") }
            state.attachment = nil
            state.updateEffect(AudioWaveShaper.self) { $0.curve = nil }
            return
        }
        let curve = try context.floatView(value).copiedFloats()
        guard !state.hasSetAttachment else {
            throw JSHostException("InvalidStateError", "The curve has already been set")
        }
        guard curve.count >= 2 else {
            throw JSHostException("InvalidStateError", "A curve needs at least two values")
        }
        state.hasSetAttachment = true
        state.attachment = object
        state.updateEffect(AudioWaveShaper.self) { $0.curve = curve }
    }

    // MARK: Convolver

    private static func installConvolver(on interface: JSHostInterface, in context: JSContext) {
        func require(_ receiver: JSValue) throws -> ScriptAudioNodeState {
            try ScriptAudioNodeState.require(receiver, where: { $0 == .convolver }).state
        }
        interface.accessor(
            "buffer",
            get: { try require($0).attachment.map(JSValue.object) ?? .null },
            set: { [weak context] receiver, value in
                let state = try require(receiver)
                guard let context else { throw JSError.host("ConvolverNode realm closed") }
                try setResponse(value, of: state, in: context)
            }
        )
        // A change applies to the next buffer.
        interface.accessor(
            "normalize",
            get: { .boolean(try require($0).normalizesResponse) },
            set: { try require($0).normalizesResponse = $1.isTruthy }
        )
    }

    private static func setResponse(
        _ value: JSValue,
        of state: ScriptAudioNodeState,
        in context: JSContext
    ) throws {
        guard !value.isNullish else {
            state.attachment = nil
            state.updateEffect(AudioConvolver.self) { $0.setResponse(nil) }
            return
        }
        let buffer = try ScriptAudioBuffer.require(value)
        guard [1, 2, 4].contains(buffer.channelCount),
            Double(buffer.sampleRate) == state.node.graph.sampleRate
        else {
            throw JSHostException(
                "NotSupportedError",
                "An impulse response has 1, 2 or 4 channels at the rate of its context"
            )
        }
        if case .object(let object) = value { state.attachment = object }
        let response = try buffer.acquire(in: context).map {
            AudioImpulseResponse($0, isNormalized: state.normalizesResponse)
        }
        state.updateEffect(AudioConvolver.self) { $0.setResponse(response) }
    }

    // MARK: Panner and listener

    /// The numeric attributes of a PannerNode with the values that they accept.
    private static let pannerNumbers:
        [(name: String, keyPath: WritableKeyPath<AudioPanner, Double> & Sendable, minimum: Double?)] = [
            ("coneInnerAngle", \.coneInnerAngle, nil),
            ("coneOuterAngle", \.coneOuterAngle, nil),
            ("coneOuterGain", \.coneOuterGain, 0),
            ("maxDistance", \.maxDistance, 0),
            ("refDistance", \.refDistance, 0),
            ("rolloffFactor", \.rolloffFactor, 0),
        ]

    private static func setPannerNumber(_ name: String, to value: Double, of state: ScriptAudioNodeState)
        throws
    {
        guard let (_, keyPath, minimum) = pannerNumbers.first(where: { $0.name == name }) else { return }
        if name == "coneOuterGain", !(0...1).contains(value) {
            throw JSHostException("InvalidStateError", "The outer gain must be from 0 to 1")
        }
        if let minimum, value < minimum || name == "maxDistance" && value == 0 {
            throw JSError.range("\(name) is outside its range")
        }
        state.updateEffect(AudioPanner.self) { $0[keyPath: keyPath] = value }
    }

    /// Head-related panning needs measured impulse responses, which the engine
    /// does not have, so a panner knows the equal-power model only.
    private static let panningModel = "equalpower"

    private static func applyPannerOptions(
        _ options: ScriptAudioOptions,
        to state: ScriptAudioNodeState
    ) throws {
        for (name, _, _) in pannerNumbers {
            if let value = try options.double(name) { try setPannerNumber(name, to: value, of: state) }
        }
        if let model = try options.enumeration("distanceModel", AudioPanner.DistanceModel.self) {
            state.updateEffect(AudioPanner.self) { $0.distanceModel = model }
        }
        if let model = try options.member("panningModel").map(options.context.string), model != panningModel {
            throw JSError.type("'\(model)' is not a supported panning model")
        }
    }

    private static func installPanner(on interface: JSHostInterface, in context: JSContext) {
        installParams(of: .panner, on: interface)
        enumeration("distanceModel", \AudioPanner.distanceModel, of: .panner, on: interface, in: context)
        func require(_ receiver: JSValue) throws -> ScriptAudioNodeState {
            try ScriptAudioNodeState.require(receiver, where: { $0 == .panner }).state
        }
        interface.accessor(
            "panningModel",
            get: { receiver in
                _ = try require(receiver)
                return .string(panningModel)
            },
            set: { [weak context] receiver, value in
                _ = try require(receiver)
                _ = try context?.string(value)
            }
        )
        for (name, keyPath, _) in pannerNumbers {
            interface.accessor(
                name,
                get: { .number(try require($0).effect(AudioPanner.self)[keyPath: keyPath]) },
                set: { [weak context] receiver, value in
                    let state = try require(receiver)
                    guard let context else { throw JSError.host("PannerNode realm closed") }
                    try setPannerNumber(name, to: try context.audioDouble(value), of: state)
                }
            )
        }
        for (name, start) in [("setPosition", 0), ("setOrientation", 3)] {
            interface.method(name, length: 3) { [weak context] receiver, arguments in
                let params = try require(receiver).params[start..<start + 3]
                return try setVector(Array(params), to: arguments, in: context)
            }
        }
    }

    static func installListener(in context: JSContext) -> JSObject {
        context.installHostInterface("AudioListener") { [weak context] interface in
            for (index, name) in ScriptAudioListener.paramNames.enumerated() {
                interface.getter(name) { .object(try ScriptAudioListener.require($0).params[index]) }
            }
            interface.method("setPosition", length: 3) { receiver, arguments in
                let params = try ScriptAudioListener.require(receiver).params
                return try setVector(Array(params[..<3]), to: arguments, in: context)
            }
            interface.method("setOrientation", length: 6) { receiver, arguments in
                let params = try ScriptAudioListener.require(receiver).params
                return try setVector(Array(params[3...]), to: arguments, in: context)
            }
        }
    }

    private static func setVector(
        _ params: [JSObject],
        to arguments: [JSValue],
        in context: JSContext?
    ) throws -> JSValue {
        guard let context else { throw JSError.host("AudioParam realm closed") }
        _ = try arguments.required(params.count - 1)
        let values = try arguments.prefix(params.count).map(context.audioFloat)
        for (param, value) in zip(params, values) {
            try ScriptAudioParam.require(.object(param)).setValue(value)
        }
        return .undefined
    }
}

extension ScriptAudioNodeState {
    /// The kind of the node decides the type of its effect.
    fileprivate func effect<Effect: AudioEffect>(_: Effect.Type) -> Effect {
        guard let effect = edit({ $0.effect(node.id, as: Effect.self) }) else {
            preconditionFailure("A held node keeps its effect")
        }
        return effect
    }

    fileprivate func updateEffect<Effect: AudioEffect>(_: Effect.Type, _ update: (inout Effect) -> Void) {
        edit { $0.updateEffect(node.id, as: Effect.self, update) }
    }

    fileprivate func requireSpectrum() throws -> AudioSpectrum {
        guard let spectrum else { throw JSError.type("Expected an AnalyserNode receiver") }
        return spectrum
    }
}

extension AudioSpectrum {
    fileprivate func setSize(_ size: Int) throws {
        guard (32...AudioAnalyserTap.capacity).contains(size), size.nonzeroBitCount == 1 else {
            throw JSHostException("IndexSizeError", "The size must be a power of two from 32 to 32768")
        }
        self.size = size
    }

    fileprivate func setLevels(minimum: Double, maximum: Double) throws {
        guard minimum < maximum else {
            throw JSHostException("IndexSizeError", "minDecibels must be less than maxDecibels")
        }
        minDecibels = minimum
        maxDecibels = maximum
    }

    fileprivate func setSmoothing(_ smoothing: Double) throws {
        guard (0...1).contains(smoothing) else {
            throw JSHostException("IndexSizeError", "The smoothing must be from 0 to 1")
        }
        self.smoothing = smoothing
    }
}

extension JSContext {
    fileprivate func floatView(_ value: JSValue) throws -> JSBufferView {
        guard value.typedArrayKind == .float32 else { throw JSError.type("Expected a Float32Array") }
        return try bufferView(value)
    }
}

extension JSBufferView {
    fileprivate func copiedFloats() throws -> [Float] {
        let bytes = try copiedBytes()
        return [Float](unsafeUninitializedCapacity: bytes.count / MemoryLayout<Float>.size) { floats, count in
            UnsafeMutableRawBufferPointer(floats).copyBytes(from: bytes)
            count = bytes.count / MemoryLayout<Float>.size
        }
    }

    /// Values beyond the end of the view are dropped.
    fileprivate func write(_ values: [Float]) throws {
        try replaceBytes(values.withUnsafeBytes { Array($0.prefix(byteLength)) })
    }
}
