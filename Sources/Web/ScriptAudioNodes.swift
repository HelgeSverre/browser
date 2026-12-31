import DOM
import Foundation
import JavaScript

/// Script-visible state of one AudioNode.
final class ScriptAudioNodeState: ScriptEventTarget {
    enum Kind: Equatable {
        /// An offline destination cannot change its channel configuration.
        case destination(limit: Int, isFixed: Bool)
        case stream
        case mediaElementSource
        case mediaStreamSource
        case worklet
        case gain
        case merger
        case constant
        case oscillator
        case bufferSource
        case splitter
        case compressor
        case biquad
        case iir
        case analyser
        case shaper
        case delay
        case stereoPanner
        case panner
        case convolver

        /// The processing of these nodes is defined for mono and stereo only.
        var isStereoBound: Bool {
            self == .compressor || self == .stereoPanner || self == .panner || self == .convolver
        }

        var isSource: Bool { self == .constant || self == .oscillator || self == .bufferSource }

        var isLiveOnly: Bool {
            self == .stream || self == .mediaElementSource || self == .mediaStreamSource
        }
    }

    let kind: Kind
    let node: ScriptAudioNode
    let context: JSObject
    let inputs: Int
    let outputs: Int
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    fileprivate(set) var params: [JSObject] = []
    /// The stream of a MediaStream destination, the buffer of a buffer source or
    /// convolver, or the curve of a wave shaper.
    var attachment: JSObject?
    /// Buffer sources and wave shapers accept one attachment only.
    var hasSetAttachment = false
    /// Whether a convolver scales the next impulse response to an even loudness.
    var normalizesResponse = true
    /// The analysis that script reads from an AnalyserNode.
    let spectrum: AudioSpectrum?

    init(
        _ kind: Kind,
        node: ScriptAudioNode,
        context: JSObject,
        inputs: Int,
        outputs: Int,
        events: EventInterfaces
    ) {
        self.kind = kind
        self.node = node
        self.context = context
        self.inputs = inputs
        self.outputs = outputs
        spectrum = kind == .analyser ? AudioSpectrum() : nil
        listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        graph.visit(.object(context))
        params.claimStorage()
        for param in params { graph.visit(.object(param)) }
        graph.visit(attachment.map(JSValue.object))
    }

    func releaseReferences() {
        listeners.removeAll()
        params = []
        attachment = nil
        (node as? ScriptWebAudioMediaSource)?.detach()
    }

    static func require(
        _ receiver: JSValue,
        where matches: (Kind) -> Bool = { _ in true }
    ) throws -> (object: JSObject, state: ScriptAudioNodeState) {
        guard case .object(let object) = receiver,
            let state = object.hostState as? ScriptAudioNodeState, matches(state.kind)
        else { throw JSError.type("The receiver is not the expected kind of AudioNode") }
        return (object, state)
    }

    func edit<Result>(_ body: (inout AudioGraph) throws -> Result) rethrows -> Result {
        node.graph.synchronize()
        return try node.graph.withGraph(body)
    }

    // MARK: Channel configuration

    fileprivate func setChannelCount(_ count: Int) throws {
        switch kind {
        case .splitter:
            guard count == outputs else {
                throw JSHostException("InvalidStateError", "A splitter has one channel for each output")
            }
        case let kind where kind.isStereoBound:
            guard (1...2).contains(count) else {
                throw JSHostException("NotSupportedError", "The channel count must be 1 or 2")
            }
        case .merger:
            guard count == 1 else {
                throw JSHostException("InvalidStateError", "A merger input always has one channel")
            }
        case .destination(let limit, let isFixed):
            guard !isFixed || count == limit else {
                throw JSHostException("InvalidStateError", "The channel count of this destination is fixed")
            }
            guard (1...limit).contains(count) else {
                throw JSHostException("IndexSizeError", "The channel count exceeds maxChannelCount")
            }
        default:
            guard (1...ScriptAudioBuffer.maximumChannelCount).contains(count) else {
                throw JSHostException("NotSupportedError", "The channel count must be from 1 to 32")
            }
        }
        edit { $0[channels: node.id].count = count }
    }

    fileprivate func setChannelCountMode(_ mode: AudioGraph.ChannelCountMode) throws {
        let isFixed =
            switch kind {
            case .merger, .splitter, .destination(_, isFixed: true): true
            default: false
            }
        guard !isFixed || mode == .explicit else {
            throw JSHostException("InvalidStateError", "The channel count mode of this node is fixed")
        }
        guard !kind.isStereoBound || mode != .max else {
            throw JSHostException("NotSupportedError", "This node has at most two channels")
        }
        edit { $0[channels: node.id].mode = mode }
    }

    fileprivate func setChannelInterpretation(_ interpretation: AudioGraph.ChannelInterpretation) throws {
        guard kind != .splitter || interpretation == .discrete else {
            throw JSHostException("InvalidStateError", "A splitter always keeps its channels apart")
        }
        edit { $0[channels: node.id].interpretation = interpretation }
    }
}

/// Script-visible state of one AudioParam. It keeps the owning graph node.
final class ScriptAudioParam {
    let node: ScriptAudioNode
    let id: AudioGraph.ParamID
    /// Some nodes read their parameters once per quantum.
    let hasFixedRate: Bool

    init(node: ScriptAudioNode, index: Int, hasFixedRate: Bool) {
        self.node = node
        id = AudioGraph.ParamID(node: node.id, index: index)
        self.hasFixedRate = hasFixedRate
    }

    static func require(_ receiver: JSValue) throws -> ScriptAudioParam {
        guard case .object(let object) = receiver, let param = object.hostState as? ScriptAudioParam else {
            throw JSError.type("Expected an AudioParam receiver")
        }
        return param
    }

    var param: AudioGraph.Param {
        node.graph.synchronize()
        return node.graph.withGraph { $0[param: id] }
    }

    /// The body receives the parameter and the current time of the context.
    func update(_ body: (inout AudioGraph.Param, Double) throws -> Void) throws {
        node.graph.synchronize()
        do {
            try node.graph.withGraph { graph in
                let now = graph.currentTime
                try body(&graph[param: id], now)
            }
        } catch AudioParamTimeline.Failure.overlapsCurve {
            throw JSHostException("NotSupportedError", "The event overlaps a value curve")
        }
    }

    func setValue(_ value: Float) throws {
        try update { param, now in
            param.current = value
            try param.timeline.setValue(value, at: now)
        }
    }
}

/// Creates the AudioNode interfaces of a realm and the nodes themselves.
final class ScriptAudioNodes {
    typealias Kind = ScriptAudioNodeState.Kind

    static let factories: [(name: String, length: Int, kind: Kind)] = [
        ("createGain", 0, .gain),
        ("createChannelMerger", 0, .merger),
        ("createChannelSplitter", 0, .splitter),
        ("createConstantSource", 0, .constant),
        ("createOscillator", 0, .oscillator),
        ("createBufferSource", 0, .bufferSource),
        ("createDynamicsCompressor", 0, .compressor),
        ("createBiquadFilter", 0, .biquad),
        ("createIIRFilter", 2, .iir),
        ("createAnalyser", 0, .analyser),
        ("createWaveShaper", 0, .shaper),
        ("createDelay", 0, .delay),
        ("createStereoPanner", 0, .stereoPanner),
        ("createPanner", 0, .panner),
        ("createConvolver", 0, .convolver),
    ]

    /// The arguments that decide the structure of a node. A factory method takes
    /// them directly, and a constructor from its options.
    struct Structure {
        var inputs: Int?
        var outputs: Int?
        var maximumDelay: Double?
        var transfer: AudioTransferFunction?
        var attachment: JSValue?
    }

    private(set) weak var bridge: ScriptBridge?
    private let paramPrototype: JSObject
    private let listenerPrototype: JSObject
    let destinationPrototype: JSObject
    private var prototypes: [(kind: Kind, prototype: JSObject)] = []

    init(in bridge: ScriptBridge) {
        self.bridge = bridge
        let context = bridge.context
        paramPrototype = Self.installParam(in: context)
        listenerPrototype = Self.installListener(in: context)
        let node = Self.installNode(in: context, inheriting: bridge.events.targetPrototype)
        let source = Self.installScheduledSource(in: context, inheriting: node)
        destinationPrototype = context.installHostInterface("AudioDestinationNode", inheriting: node) {
            $0.getter("maxChannelCount") { receiver in
                guard case .destination(let limit, _) = try ScriptAudioNodeState.require(receiver).state.kind
                else { throw JSError.type("Expected an AudioDestinationNode receiver") }
                return .number(Double(limit))
            }
        }
        let stream = install("MediaStreamAudioDestinationNode", .stream, in: context, inheriting: node)
        stream.getter("stream") { receiver in
            let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .stream }).state
            return state.attachment.map(JSValue.object) ?? .undefined
        }
        let mediaElementSource = install(
            "MediaElementAudioSourceNode",
            .mediaElementSource,
            in: context,
            inheriting: node
        )
        mediaElementSource.getter("mediaElement") { receiver in
            let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .mediaElementSource }).state
            return state.attachment.map(JSValue.object) ?? .undefined
        }
        let mediaStreamSource = install(
            "MediaStreamAudioSourceNode",
            .mediaStreamSource,
            in: context,
            inheriting: node
        )
        mediaStreamSource.getter("mediaStream") { receiver in
            let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .mediaStreamSource }).state
            return state.attachment.map(JSValue.object) ?? .undefined
        }
        let gain = install("GainNode", .gain, in: context, inheriting: node)
        Self.installParams(of: .gain, on: gain)
        _ = install("ChannelMergerNode", .merger, in: context, inheriting: node)
        let constant = install("ConstantSourceNode", .constant, in: context, inheriting: source)
        Self.installParams(of: .constant, on: constant)
        let oscillator = install("OscillatorNode", .oscillator, in: context, inheriting: source)
        Self.installParams(of: .oscillator, on: oscillator)
        Self.installOscillatorType(on: oscillator, in: context)
        let buffer = install("AudioBufferSourceNode", .bufferSource, in: context, inheriting: source)
        Self.installParams(of: .bufferSource, on: buffer)
        Self.installBufferSource(on: buffer, in: context)
        installEffects(in: context, inheriting: node)
        ScriptAudioWorklet.installNode(in: bridge, inheriting: node, nodes: self)
    }

    // MARK: Creation

    func install(
        _ name: String,
        _ kind: Kind,
        in context: JSContext,
        inheriting parent: JSObject
    ) -> JSHostInterface {
        let length =
            kind == .iir || kind == .mediaElementSource || kind == .mediaStreamSource ? 2 : 1
        let interface = context.installHostInterface(name, length: length, inheriting: parent) {
            [weak self] object, arguments in
            guard let self, let bridge else { throw JSError.host("\(name) realm closed") }
            guard case .object(let owner) = try arguments.required(0),
                let audio = owner.hostState as? ScriptAudioContextState,
                !kind.isLiveOnly || audio.graph is ScriptWebAudioContext
            else { throw JSError.type("\(name) requires an audio context") }
            let options = try ScriptAudioOptions(arguments.optional(1), in: bridge.context)
            var structure = try Self.structure(of: kind, options: options)
            if kind == .mediaElementSource {
                guard let mediaElement = try options.member("mediaElement") else {
                    throw JSError.type("MediaElementAudioSourceOptions.mediaElement is required")
                }
                structure.attachment = mediaElement
            } else if kind == .mediaStreamSource {
                guard let mediaStream = try options.member("mediaStream") else {
                    throw JSError.type("MediaStreamAudioSourceOptions.mediaStream is required")
                }
                structure.attachment = mediaStream
            }
            try initialize(object, kind, in: owner, audio, options: options, structure, bridge)
        }
        prototypes.append((kind, interface.prototype))
        return interface
    }

    /// Create a node for a factory method of the given context.
    func make(_ kind: Kind, in owner: JSObject, arguments: [JSValue]) throws -> JSObject {
        guard let bridge, let audio = owner.hostState as? ScriptAudioContextState,
            let prototype = prototypes.first(where: { $0.kind == kind })?.prototype
        else { throw JSError.host("AudioContext realm closed") }
        let object = bridge.context.makeHostObject(prototype: prototype)
        var structure = try Self.structure(of: kind, arguments: arguments, in: bridge.context)
        if kind == .mediaElementSource || kind == .mediaStreamSource {
            structure.attachment = try arguments.required(0)
        }
        let options = try ScriptAudioOptions(nil, in: bridge.context)
        try initialize(object, kind, in: owner, audio, options: options, structure, bridge)
        return object
    }

    private func initialize(
        _ object: JSObject,
        _ kind: Kind,
        in owner: JSObject,
        _ audio: ScriptAudioContextState,
        options: ScriptAudioOptions,
        _ structure: Structure,
        _ bridge: ScriptBridge
    ) throws {
        let graph = audio.graph
        var inputCount =
            kind.isSource || kind == .mediaElementSource || kind == .mediaStreamSource ? 0 : 1
        var outputCount = kind == .stream ? 0 : 1
        var attachmentObject: JSObject?
        var claimedElement: (live: ScriptWebAudioContext, node: Node)?
        let node: ScriptAudioNode
        switch kind {
        case .destination, .worklet: throw JSError.type("Illegal constructor")
        case .stream:
            guard let live = graph as? ScriptWebAudioContext else {
                throw JSError.type("Expected an AudioContext")
            }
            node = live.makeDestination()
        case .mediaElementSource:
            guard let live = graph as? ScriptWebAudioContext else {
                throw JSError.type("Expected an AudioContext")
            }
            guard let value = structure.attachment, case .object(let elementObject) = value else {
                throw JSError.type("Expected an HTMLMediaElement")
            }
            let element = try bridge.wrappedElement(value, as: .webHTMLMediaElement)
            guard !live.hasMediaElement(element) else {
                throw JSHostException(
                    "InvalidStateError",
                    "The HTMLMediaElement is already associated with a MediaElementAudioSourceNode"
                )
            }
            attachmentObject = elementObject
            claimedElement = (live, element)
            // With zero inputs, a gain node outputs silence cleanly until decoded media taps exist.
            node = ScriptAudioNode(.gain, in: graph, inputs: 0)
        case .mediaStreamSource:
            guard let live = graph as? ScriptWebAudioContext else {
                throw JSError.type("Expected an AudioContext")
            }
            guard let value = structure.attachment else {
                throw JSError.type("Expected a MediaStream")
            }
            let (streamObject, stream) = try ScriptMediaStream.require(value)
            let audioTracks = stream.tracks.compactMap { $0.hostState as? ScriptMediaTrack }
                .filter { $0.kind == .audio }
            guard
                let selected = audioTracks.min(by: {
                    Array($0.id.utf16).lexicographicallyPrecedes($1.id.utf16)
                })
            else {
                throw JSHostException("InvalidStateError", "MediaStream has no audio track")
            }
            attachmentObject = streamObject
            node = ScriptWebAudioMediaSource(track: selected, in: live)
        case .gain: node = ScriptAudioNode(.gain, in: graph, inputs: 1, params: [.init(default: 1)])
        case .merger:
            inputCount = structure.inputs ?? 6
            guard (1...ScriptAudioBuffer.maximumChannelCount).contains(inputCount) else {
                throw JSHostException("IndexSizeError", "The number of inputs must be from 1 to 32")
            }
            node = ScriptAudioNode(
                .merger,
                in: graph,
                inputs: inputCount,
                channels: .init(count: 1, mode: .explicit)
            )
        case .constant:
            node = ScriptAudioNode(.constant(.init()), in: graph, inputs: 0, params: [.init(default: 1)])
        case .oscillator: node = ScriptWebAudioOscillator(context: graph)
        case .bufferSource:
            node = ScriptAudioNode(
                .buffer(.init()),
                in: graph,
                inputs: 0,
                params: [
                    .init(default: 1, isCompound: true, isAudioRate: false),
                    .init(default: 0, isCompound: true, isAudioRate: false),
                ]
            )
        case .splitter:
            outputCount = structure.outputs ?? 6
            guard (1...ScriptAudioBuffer.maximumChannelCount).contains(outputCount) else {
                throw JSHostException("IndexSizeError", "The number of outputs must be from 1 to 32")
            }
            node = ScriptAudioNode(
                .splitter,
                in: graph,
                inputs: 1,
                channels: .init(count: outputCount, mode: .explicit, interpretation: .discrete)
            )
        case .compressor, .biquad, .iir, .analyser, .shaper, .delay, .stereoPanner, .panner, .convolver:
            node = try Self.makeEffect(kind, structure, in: graph)
        }
        let state = ScriptAudioNodeState(
            kind,
            node: node,
            context: owner,
            inputs: inputCount,
            outputs: outputCount,
            events: bridge.events
        )
        try apply(options, to: state, in: bridge.context)
        if let (live, element) = claimedElement, !live.claimMediaElement(element) {
            throw JSHostException(
                "InvalidStateError",
                "The HTMLMediaElement is already associated with a MediaElementAudioSourceNode"
            )
        }
        if let attachmentObject { state.attachment = attachmentObject }
        if let source = node as? ScriptWebAudioDestinationSource {
            state.attachment = try ScriptMedia.makeLocalStream(kind: .audio, source: source, in: bridge)
        }
        if kind == .panner, let listener = try listener(of: audio).hostState as? ScriptAudioListener {
            state.edit { $0.setListener(listener.node.id, of: node.id) }
        }
        state.params = makeParams(
            Self.paramNames(of: kind).count,
            of: node,
            hasFixedRate: kind == .bufferSource || kind == .compressor,
            in: bridge.context
        )
        object.hostState = state
    }

    private func makeParams(
        _ count: Int,
        of node: ScriptAudioNode,
        hasFixedRate: Bool = false,
        in context: JSContext
    ) -> [JSObject] {
        (0..<count).map { index in
            let param = context.makeHostObject(prototype: paramPrototype)
            param.hostState = ScriptAudioParam(node: node, index: index, hasFixedRate: hasFixedRate)
            return param
        }
    }

    /// The listener of a context, created when script or a panner first needs it.
    func listener(of audio: ScriptAudioContextState) throws -> JSObject {
        if let listener = audio.listener { return listener }
        guard let bridge else { throw JSError.host("AudioContext realm closed") }
        let node = Self.makeListener(in: audio.graph)
        let listener = bridge.context.makeHostObject(prototype: listenerPrototype)
        listener.hostState = ScriptAudioListener(
            node: node,
            params: makeParams(ScriptAudioListener.paramNames.count, of: node, in: bridge.context)
        )
        audio.listener = listener
        return listener
    }

    static func paramNames(of kind: Kind) -> [String] {
        switch kind {
        case .gain: ["gain"]
        case .constant: ["offset"]
        case .oscillator: ["frequency", "detune"]
        case .bufferSource: ["playbackRate", "detune"]
        case .compressor: ["threshold", "knee", "ratio", "attack", "release"]
        case .biquad: ["frequency", "detune", "Q", "gain"]
        case .delay: ["delayTime"]
        case .stereoPanner: ["pan"]
        case .panner:
            ["positionX", "positionY", "positionZ", "orientationX", "orientationY", "orientationZ"]
        case .destination, .stream, .mediaElementSource, .mediaStreamSource, .worklet,
            .merger, .splitter, .iir, .analyser, .shaper, .convolver:
            []
        }
    }

    func apply(
        _ options: ScriptAudioOptions,
        to state: ScriptAudioNodeState,
        in context: JSContext
    ) throws {
        // Web IDL reads inherited dictionary members first, in lexical order.
        let count = try options.unsignedLong("channelCount")
        let mode = try options.enumeration("channelCountMode", AudioGraph.ChannelCountMode.self)
        let interpretation = try options.enumeration(
            "channelInterpretation",
            AudioGraph.ChannelInterpretation.self
        )
        if let count { try state.setChannelCount(count) }
        if let mode { try state.setChannelCountMode(mode) }
        if let interpretation { try state.setChannelInterpretation(interpretation) }
        for (index, name) in Self.paramNames(of: state.kind).enumerated() {
            guard let value = try options.float(name) else { continue }
            let id = AudioGraph.ParamID(node: state.node.id, index: index)
            state.edit { graph in
                graph[param: id].current = value
                graph[param: id].timeline = AudioParamTimeline(value: value)
            }
        }
        if state.kind == .oscillator {
            let periodicWave: ScriptPeriodicWave? =
                if let member = try options.member("periodicWave") {
                    try ScriptPeriodicWave.require(member)
                } else {
                    nil
                }
            if let type = try options.member("type").map(context.string) {
                if type == "custom" {
                    guard periodicWave != nil else {
                        throw JSHostException("InvalidStateError", "A custom type requires a PeriodicWave")
                    }
                } else if let waveform = AudioWaveform(rawValue: type) {
                    if periodicWave == nil {
                        state.edit { $0.setWaveform(.builtIn(waveform), of: state.node.id) }
                    }
                } else {
                    throw JSError.type("'\(type)' is not a valid oscillator type")
                }
            }
            if let periodicWave {
                state.edit { $0.setWaveform(.custom(periodicWave.wave), of: state.node.id) }
            }
        }
        if state.kind == .bufferSource {
            if let buffer = try options.member("buffer") {
                try Self.setBuffer(buffer, of: state, in: context)
            }
            let loops = try options.member("loop")?.isTruthy ?? false
            let end = try options.double("loopEnd") ?? 0
            let start = try options.double("loopStart") ?? 0
            state.edit { graph in
                graph.updatePlayer(state.node.id) { player in
                    player.loops = loops
                    player.loopEnd = end
                    player.loopStart = start
                }
            }
        }
        try Self.applyEffectOptions(options, to: state, in: context)
    }

    // MARK: AudioParam

    static func installParams(of kind: Kind, on interface: JSHostInterface) {
        for (index, name) in paramNames(of: kind).enumerated() {
            interface.getter(name) { receiver in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == kind }).state
                return .object(state.params[index])
            }
        }
    }

    private static func installParam(in context: JSContext) -> JSObject {
        context.installHostInterface("AudioParam") { [weak context] interface in
            func realm() throws -> JSContext {
                guard let context else { throw JSError.host("AudioParam realm closed") }
                return context
            }
            interface.accessor(
                "value",
                get: { .number(Double(try ScriptAudioParam.require($0).param.current)) },
                set: { receiver, value in
                    let param = try ScriptAudioParam.require(receiver)
                    try param.setValue(try realm().audioFloat(value))
                }
            )
            interface.accessor(
                "automationRate",
                get: { .string(try ScriptAudioParam.require($0).param.isAudioRate ? "a-rate" : "k-rate") },
                set: { receiver, value in
                    let param = try ScriptAudioParam.require(receiver)
                    let rate = try realm().string(value)
                    guard ["a-rate", "k-rate"].contains(rate) else { return }
                    guard !param.hasFixedRate || rate == "k-rate" else {
                        throw JSHostException("InvalidStateError", "This parameter is always k-rate")
                    }
                    try param.update { param, _ in param.isAudioRate = rate == "a-rate" }
                }
            )
            interface.getter("defaultValue") {
                .number(Double(try ScriptAudioParam.require($0).param.defaultValue))
            }
            interface.getter("minValue") {
                .number(Double(try ScriptAudioParam.require($0).param.range.lowerBound))
            }
            interface.getter("maxValue") {
                .number(Double(try ScriptAudioParam.require($0).param.range.upperBound))
            }
            /// Every method validates its arguments, changes the timeline and returns the parameter.
            func automation(
                _ name: String,
                length: Int,
                _ body:
                    @escaping (JSContext, [JSValue]) throws -> (inout AudioGraph.Param, Double) throws -> Void
            ) {
                interface.method(name, length: length) { receiver, arguments in
                    let param = try ScriptAudioParam.require(receiver)
                    _ = try arguments.required(length - 1)
                    try param.update(try body(try realm(), arguments))
                    return receiver
                }
            }
            automation("setValueAtTime", length: 2) { context, arguments in
                let value = try context.audioFloat(arguments[0])
                let time = try context.audioTime(arguments[1])
                return { param, now in try param.timeline.setValue(value, at: max(time, now)) }
            }
            automation("linearRampToValueAtTime", length: 2) { context, arguments in
                let value = try context.audioFloat(arguments[0])
                let time = try context.audioTime(arguments[1])
                return { param, now in try param.timeline.linearRamp(to: value, at: max(time, now), now: now)
                }
            }
            automation("exponentialRampToValueAtTime", length: 2) { context, arguments in
                let value = try context.audioFloat(arguments[0])
                let time = try context.audioTime(arguments[1])
                guard value != 0 else { throw JSError.range("An exponential ramp cannot end at zero") }
                return { param, now in
                    try param.timeline.exponentialRamp(to: value, at: max(time, now), now: now)
                }
            }
            automation("setTargetAtTime", length: 3) { context, arguments in
                let value = try context.audioFloat(arguments[0])
                let time = try context.audioTime(arguments[1])
                let timeConstant = Double(try context.audioFloat(arguments[2]))
                guard timeConstant >= 0 else { throw JSError.range("The time constant must not be negative") }
                return { param, now in
                    try param.timeline.setTarget(value, at: max(time, now), timeConstant: timeConstant)
                }
            }
            automation("setValueCurveAtTime", length: 3) { context, arguments in
                let values = try context.iterate(arguments[0]).map(context.audioFloat)
                let time = try context.audioTime(arguments[1])
                let duration = try context.audioDouble(arguments[2])
                guard values.count >= 2 else {
                    throw JSHostException("InvalidStateError", "A curve needs at least two values")
                }
                guard duration > 0 else { throw JSError.range("The curve duration must be positive") }
                return { param, now in
                    try param.timeline.setCurve(values, at: max(time, now), duration: duration)
                }
            }
            automation("cancelScheduledValues", length: 1) { context, arguments in
                let time = try context.audioTime(arguments[0])
                return { param, now in param.timeline.cancel(from: max(time, now)) }
            }
            automation("cancelAndHoldAtTime", length: 1) { context, arguments in
                let time = try context.audioTime(arguments[0])
                return { param, now in param.timeline.cancelAndHold(at: max(time, now)) }
            }
        }
    }

    // MARK: AudioNode

    private static func installNode(in context: JSContext, inheriting parent: JSObject) -> JSObject {
        context.installHostInterface("AudioNode", inheriting: parent) { [weak context] interface in
            func realm() throws -> JSContext {
                guard let context else { throw JSError.host("AudioNode realm closed") }
                return context
            }
            interface.getter("context") { .object(try ScriptAudioNodeState.require($0).state.context) }
            interface.getter("numberOfInputs") {
                .number(Double(try ScriptAudioNodeState.require($0).state.inputs))
            }
            interface.getter("numberOfOutputs") {
                .number(Double(try ScriptAudioNodeState.require($0).state.outputs))
            }
            func channels(_ receiver: JSValue) throws -> AudioGraph.Channels {
                let state = try ScriptAudioNodeState.require(receiver).state
                return state.edit { $0[channels: state.node.id] }
            }
            interface.accessor(
                "channelCount",
                get: { .number(Double(try channels($0).count)) },
                set: { receiver, value in
                    let state = try ScriptAudioNodeState.require(receiver).state
                    try state.setChannelCount(try realm().audioUnsignedLong(value))
                }
            )
            interface.accessor(
                "channelCountMode",
                get: { .string(try channels($0).mode.rawValue) },
                set: { receiver, value in
                    let state = try ScriptAudioNodeState.require(receiver).state
                    guard let mode = AudioGraph.ChannelCountMode(rawValue: try realm().string(value)) else {
                        return
                    }
                    try state.setChannelCountMode(mode)
                }
            )
            interface.accessor(
                "channelInterpretation",
                get: { .string(try channels($0).interpretation.rawValue) },
                set: { receiver, value in
                    let state = try ScriptAudioNodeState.require(receiver).state
                    guard let value = AudioGraph.ChannelInterpretation(rawValue: try realm().string(value))
                    else { return }
                    try state.setChannelInterpretation(value)
                }
            )
            interface.method("connect", length: 1) { receiver, arguments in
                let (object, source) = try ScriptAudioNodeState.require(receiver)
                let result = try connect(source, arguments, in: try realm())
                if source.kind == .mediaStreamSource,
                    let audio = source.context.hostState as? ScriptAudioContextState
                {
                    audio.connectedInputs[source.node.id] = object
                }
                return result
            }
            interface.method("disconnect", length: 0) { receiver, arguments in
                let source = try ScriptAudioNodeState.require(receiver).state
                try disconnect(source, arguments, in: try realm())
                if source.kind == .mediaStreamSource,
                    let audio = source.context.hostState as? ScriptAudioContextState,
                    !source.edit({ $0.hasConnections(from: source.node.id) })
                {
                    audio.connectedInputs[source.node.id] = nil
                }
                return .undefined
            }
        }
    }

    private static func requireIndex(_ index: Int, below count: Int, _ name: String) throws {
        guard index < count else {
            throw JSHostException("IndexSizeError", "The \(name) index is out of range")
        }
    }

    private static func connect(
        _ source: ScriptAudioNodeState,
        _ arguments: [JSValue],
        in context: JSContext
    ) throws -> JSValue {
        let destination = try arguments.required(0)
        guard case .object(let object) = destination else {
            throw JSError.type("connect requires an AudioNode or AudioParam")
        }
        let output = try arguments.optional(1).map(context.audioUnsignedLong) ?? 0
        func requireSameContext(_ node: ScriptAudioNode) throws {
            guard node.graph === source.node.graph else {
                throw JSHostException("InvalidAccessError", "The nodes belong to different contexts")
            }
        }
        if let param = object.hostState as? ScriptAudioParam {
            try requireSameContext(param.node)
            try requireIndex(output, below: source.outputs, "output")
            source.edit { $0.connect(.init(node: source.node.id, index: output), to: param.id) }
            return .undefined
        }
        guard let state = object.hostState as? ScriptAudioNodeState else {
            throw JSError.type("connect requires an AudioNode or AudioParam")
        }
        let input = try arguments.optional(2).map(context.audioUnsignedLong) ?? 0
        try requireSameContext(state.node)
        try requireIndex(output, below: source.outputs, "output")
        try requireIndex(input, below: state.inputs, "input")
        source.node.connect(to: state.node, output: output, input: input)
        if source.kind == .worklet || state.kind == .worklet {
            (source.node.graph as? ScriptWebAudioContext)?.updateRendering()
        }
        return destination
    }

    private static func disconnect(
        _ source: ScriptAudioNodeState,
        _ arguments: [JSValue],
        in context: JSContext
    ) throws {
        guard let target = arguments.first else {
            source.edit { $0.disconnect(source.node.id) }
            return
        }
        let found: Bool
        if case .object(let object) = target, let param = object.hostState as? ScriptAudioParam {
            let output = try arguments.optional(1).map(context.audioUnsignedLong)
            if let output { try requireIndex(output, below: source.outputs, "output") }
            found =
                param.node.graph === source.node.graph
                && source.edit { $0.disconnect(source.node.id, output: output, from: param.id) }
        } else if case .object(let object) = target, let state = object.hostState as? ScriptAudioNodeState {
            let output = try arguments.optional(1).map(context.audioUnsignedLong)
            let input = try arguments.optional(2).map(context.audioUnsignedLong)
            if let output { try requireIndex(output, below: source.outputs, "output") }
            if let input { try requireIndex(input, below: state.inputs, "input") }
            found =
                state.node.graph === source.node.graph
                && source.edit {
                    $0.disconnect(source.node.id, output: output, from: state.node.id, input: input)
                }
        } else {
            guard arguments.count == 1 else {
                throw JSError.type("disconnect requires an AudioNode or AudioParam")
            }
            let output = try context.audioUnsignedLong(target)
            try requireIndex(output, below: source.outputs, "output")
            source.edit { $0.disconnect(source.node.id, output: output) }
            return
        }
        guard found else {
            throw JSHostException("InvalidAccessError", "The nodes are not connected")
        }
    }

    // MARK: Sources

    private static func installScheduledSource(in context: JSContext, inheriting parent: JSObject) -> JSObject
    {
        context.installHostInterface("AudioScheduledSourceNode", inheriting: parent) {
            [weak context] interface in
            interface.accessor(
                "onended",
                get: { receiver in
                    let state = try ScriptAudioNodeState.require(receiver, where: \.isSource).state
                    return state.listeners.handler("ended", on: state.target)
                },
                set: { receiver, value in
                    let state = try ScriptAudioNodeState.require(receiver, where: \.isSource).state
                    state.listeners.setHandler("ended", on: state.target, to: value)
                }
            )
            interface.method("start", length: 0) { receiver, arguments in
                let source = try ScriptAudioNodeState.require(receiver, where: \.isSource)
                guard let context else { throw JSError.host("AudioNode realm closed") }
                let time = try arguments.optional(0).map(context.audioDouble) ?? 0
                try start(source.object, source.state, at: time)
                return .undefined
            }
            interface.method("stop", length: 0) { receiver, arguments in
                let state = try ScriptAudioNodeState.require(receiver, where: \.isSource).state
                guard let context else { throw JSError.host("AudioNode realm closed") }
                let time = try arguments.optional(0).map(context.audioDouble) ?? 0
                guard state.edit({ $0.isStarted(state.node.id) }) else {
                    throw JSHostException("InvalidStateError", "The source has not started")
                }
                guard time >= 0 else { throw JSError.range("The stop time must not be negative") }
                state.edit { $0.stop(state.node.id, at: time) }
                return .undefined
            }
        }
    }

    private static func start(
        _ object: JSObject,
        _ state: ScriptAudioNodeState,
        at time: Double,
        offset: Double = 0,
        duration: Double = .infinity,
        prepare: () throws -> Void = {}
    ) throws {
        guard !state.edit({ $0.isStarted(state.node.id) }) else {
            throw JSHostException("InvalidStateError", "The source has already started")
        }
        guard time >= 0, offset >= 0, duration >= 0 else {
            throw JSError.range("The start time, offset and duration must not be negative")
        }
        try prepare()
        state.edit { $0.start(state.node.id, at: time, offset: offset, duration: duration) }
        (state.context.hostState as? ScriptAudioContextState)?.didStart(state.node.id, object)
    }

    private static func installOscillatorType(on interface: JSHostInterface, in context: JSContext) {
        interface.accessor(
            "type",
            get: { receiver in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .oscillator }).state
                return .string(state.edit { $0.waveform(of: state.node.id) }?.name ?? "")
            },
            set: { [weak context] receiver, value in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .oscillator }).state
                guard let context else { throw JSError.host("OscillatorNode realm closed") }
                let type = try context.string(value)
                guard type != "custom" else {
                    throw JSHostException("InvalidStateError", "A custom type requires a PeriodicWave")
                }
                guard let waveform = AudioWaveform(rawValue: type) else { return }
                state.edit { $0.setWaveform(.builtIn(waveform), of: state.node.id) }
            }
        )
        interface.method("setPeriodicWave", length: 1) { receiver, arguments in
            let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .oscillator }).state
            let wave = try ScriptPeriodicWave.require(try arguments.required(0))
            state.edit { $0.setWaveform(.custom(wave.wave), of: state.node.id) }
            return .undefined
        }
    }

    private static func setBuffer(
        _ value: JSValue,
        of state: ScriptAudioNodeState,
        in context: JSContext
    ) throws {
        if value.isNullish {
            state.attachment = nil
            state.edit { graph in graph.updatePlayer(state.node.id) { $0.data = nil } }
            return
        }
        let buffer = try ScriptAudioBuffer.require(value)
        guard !state.hasSetAttachment else {
            throw JSHostException("InvalidStateError", "The buffer has already been set")
        }
        state.hasSetAttachment = true
        if case .object(let object) = value { state.attachment = object }
        guard state.edit({ $0.isStarted(state.node.id) }) else { return }
        try acquire(buffer, for: state, in: context)
    }

    private static func acquire(
        _ buffer: ScriptAudioBuffer,
        for state: ScriptAudioNodeState,
        in context: JSContext
    ) throws {
        let data = try buffer.acquire(in: context)
        state.edit { graph in graph.updatePlayer(state.node.id) { $0.data = data } }
    }

    private static func installBufferSource(on interface: JSHostInterface, in context: JSContext) {
        func require(_ receiver: JSValue) throws -> (object: JSObject, state: ScriptAudioNodeState) {
            try ScriptAudioNodeState.require(receiver, where: { $0 == .bufferSource })
        }
        interface.accessor(
            "buffer",
            get: { try require($0).state.attachment.map(JSValue.object) ?? .null },
            set: { [weak context] receiver, value in
                let state = try require(receiver).state
                guard let context else { throw JSError.host("AudioBufferSourceNode realm closed") }
                try setBuffer(value, of: state, in: context)
            }
        )
        func attribute(
            _ name: String,
            get: @escaping (AudioBufferPlayer) -> JSValue,
            set: @escaping (JSContext, JSValue) throws -> (inout AudioBufferPlayer) -> Void
        ) {
            interface.accessor(
                name,
                get: { receiver in
                    let state = try require(receiver).state
                    return state.edit { $0.player(state.node.id) }.map(get) ?? .undefined
                },
                set: { [weak context] receiver, value in
                    let state = try require(receiver).state
                    guard let context else { throw JSError.host("AudioBufferSourceNode realm closed") }
                    let update = try set(context, value)
                    state.edit { $0.updatePlayer(state.node.id, update) }
                }
            )
        }
        attribute("loop", get: { .boolean($0.loops) }) { _, value in { $0.loops = value.isTruthy } }
        attribute("loopStart", get: { .number($0.loopStart) }) { context, value in
            let time = try context.audioDouble(value)
            return { $0.loopStart = time }
        }
        attribute("loopEnd", get: { .number($0.loopEnd) }) { context, value in
            let time = try context.audioDouble(value)
            return { $0.loopEnd = time }
        }
        interface.method("start", length: 0) { [weak context] receiver, arguments in
            let source = try require(receiver)
            guard let context else { throw JSError.host("AudioBufferSourceNode realm closed") }
            let time = try arguments.optional(0).map(context.audioDouble) ?? 0
            let offset = try arguments.optional(1).map(context.audioDouble) ?? 0
            let duration = try arguments.optional(2).map(context.audioDouble) ?? .infinity
            try start(source.object, source.state, at: time, offset: offset, duration: duration) {
                if let object = source.state.attachment, let buffer = object.hostState as? ScriptAudioBuffer {
                    try acquire(buffer, for: source.state, in: context)
                }
            }
            return .undefined
        }
    }
}

extension JSValue {
    var isNullish: Bool {
        switch self {
        case .null, .undefined: true
        default: false
        }
    }
}

extension JSContext {
    /// A time on a context's clock.
    fileprivate func audioTime(_ value: JSValue) throws -> Double {
        let time = try audioDouble(value)
        guard time >= 0 else { throw JSError.range("The time must not be negative") }
        return time
    }
}
