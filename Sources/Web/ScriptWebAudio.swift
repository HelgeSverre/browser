import DOM
import Foundation
import JavaScript
import Networking

/// Script-visible state of an AudioContext or OfflineAudioContext.
final class ScriptAudioContextState: ScriptEventTarget {
    let graph: ScriptAudioGraph
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    fileprivate(set) weak var object: JSObject?
    fileprivate var destination: JSObject?
    var listener: JSObject?
    /// A connected input must continue pulling its track when the page drops its wrapper.
    var connectedInputs: [AudioGraph.NodeID: JSObject] = [:]
    var worklet: JSObject?
    var workletHost: ScriptAudioWorklet? { worklet?.hostState as? ScriptAudioWorklet }
    /// Started sources stay alive until they finish, so that `ended` can fire.
    fileprivate var playing: [(id: AudioGraph.NodeID, node: JSObject)] = []
    /// The state script sees. Changes made by rendering arrive in a document task.
    fileprivate var state = "suspended"
    /// Promises that settle once the context reaches the given state.
    fileprivate var transitions: [(state: String, promise: JSHostPromise)] = []
    /// Pending `OfflineAudioContext.suspend(time)` promises keyed by quantized frame.
    fileprivate var suspends: [Int: JSHostPromise] = [:]
    /// Pending `AudioContext.setSinkId()` promises.
    fileprivate var sinkTransitions: [UUID: JSHostPromise] = [:]
    /// Cached `AudioSinkInfo` object while `sink` is `.none`.
    fileprivate var sinkInfo: JSObject?
    fileprivate var hasStartedRendering = false
    /// Pending `decodeAudioData()` calls.
    fileprivate var decodes: [UUID: PendingDecode] = [:]
    fileprivate var onStart: (() -> Void)?

    fileprivate init(graph: ScriptAudioGraph, object: JSObject, events: EventInterfaces) {
        self.graph = graph
        self.object = object
        listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        for decode in decodes.values {
            graph.visit(decode.promise)
            graph.visit(decode.success)
            graph.visit(decode.failure)
        }
        graph.visit(destination.map(JSValue.object))
        graph.visit(listener.map(JSValue.object))
        graph.visit(worklet.map(JSValue.object))
        for source in connectedInputs.values { graph.visit(.object(source)) }
        graph.visit(sinkInfo.map(JSValue.object))
        playing.claimStorage()
        for (_, node) in playing { graph.visit(.object(node)) }
        transitions.claimStorage()
        for (_, promise) in transitions { graph.visit(promise) }
        for promise in suspends.values { graph.visit(promise) }
        for promise in sinkTransitions.values { graph.visit(promise) }
    }

    func releaseReferences() {
        listeners.removeAll()
        destination = nil
        workletHost?.close()
        connectedInputs = [:]
        worklet = nil
        listener = nil
        sinkInfo = nil
        playing = []
        transitions = []
        suspends = [:]
        sinkTransitions = [:]
        decodes = [:]
    }
}

/// A `decodeAudioData()` call whose result has not arrived yet.
private struct PendingDecode {
    var promise: JSHostPromise
    var success: JSValue?
    var failure: JSValue?
}

/// Brings results of the rendering threads back to the document thread.
final class ScriptWebAudioTasks: ScriptMediaRequestQueue {
    fileprivate enum Message: Sendable {
        case change(ScriptWebAudioContext.Change)
        case offline(ScriptOfflineAudioGraph.Outcome)
        case decoded(UUID, Result<DecodedAudio, AudioDecodingError>)
        /// A context waiting to start may now be allowed to.
        case permission
        case processorError(UUID)
        case module(UUID, Result<Void, any Error>)
    }

    private struct WeakState { weak var state: ScriptAudioContextState? }

    private let inbox = DocumentInbox<(context: UUID?, message: Message)>()
    private var contexts: [UUID: WeakState] = [:]
    /// Contexts that must reach script even if it dropped them: offline ones
    /// being rendered, and live ones that still play, feed a stream or wait to start.
    private var active: [UUID: JSObject] = [:]
    private var rendering = Set<UUID>()
    private var decoding = Set<UUID>()
    fileprivate var loading: [UUID: (owner: JSObject, promise: JSHostPromise, task: Task<Void, Never>)] = [:]
    private var isClosed = false
    private var observesActivation = false
    fileprivate var handle: ((ScriptAudioContextState, Message) -> Void)?

    /// A document is not settled while it waits for an offline result.
    var hasPending: Bool { !rendering.isEmpty || !decoding.isEmpty || !loading.isEmpty }
    var nextDeadline: ContinuousClock.Instant? { inbox.nextDeadline }

    func observe(_ wake: @escaping @Sendable () -> Void) { inbox.observe(wake) }

    func deliver(before deadline: ContinuousClock.Instant?) {
        guard let (context, message) = inbox.take(before: deadline)?.message else { return }
        if case .decoded(let id, _) = message { decoding.remove(id) }
        guard let context else {
            for state in contexts.values.compactMap(\.state) { handle?(state, message) }
            return
        }
        guard let state = contexts[context]?.state else { return }
        // Finishing gives up the only reference to a context that script dropped.
        withExtendedLifetime(state.object) {
            if case .offline(.completed) = message {
                rendering.remove(context)
                active[context] = nil
            }
            handle?(state, message)
        }
    }

    fileprivate func register(_ state: ScriptAudioContextState) {
        guard !isClosed else {
            state.graph.close()
            return
        }
        contexts = contexts.filter { $0.value.state != nil }
        contexts[state.graph.identifier] = WeakState(state: state)
        guard let live = state.graph as? ScriptWebAudioContext else { return }
        let context = live.identifier
        live.observe { [inbox] in inbox.post((context, .change($0)), at: .now) }
    }

    /// Look again at the contexts waiting to start.
    func permissionChanged() {
        guard contexts.values.contains(where: { $0.state?.transitions.isEmpty == false }) else { return }
        inbox.post((nil, .permission), at: .now)
    }

    fileprivate func observeActivation(of windows: [WindowActivation]) {
        guard !observesActivation else { return }
        observesActivation = true
        for window in windows {
            window.observeFirst { [weak inbox] in inbox?.post((nil, .permission), at: .now) }
        }
    }

    fileprivate func setActive(_ isActive: Bool, _ state: ScriptAudioContextState) {
        active[state.graph.identifier] = isActive ? state.object : nil
    }

    fileprivate func render(_ graph: ScriptOfflineAudioGraph, for state: ScriptAudioContextState) {
        guard !isClosed, let destination = state.destination?.hostState as? ScriptAudioNodeState else {
            return
        }
        let context = graph.identifier
        rendering.insert(context)
        setActive(true, state)
        graph.render(destination.node.id) { [inbox] in inbox.post((context, .offline($0)), at: .now) }
    }

    fileprivate func isRendering(_ state: ScriptAudioContextState) -> Bool {
        rendering.contains(state.graph.identifier)
    }

    /// Decodes away from the document thread. The result arrives as a message for `state`.
    fileprivate func decode(
        _ bytes: [UInt8],
        sampleRate: Float,
        id: UUID,
        for state: ScriptAudioContextState
    ) {
        guard !isClosed else { return }
        decoding.insert(id)
        setActive(true, state)
        let context = state.graph.identifier
        DispatchQueue.global(qos: .userInitiated).async { [inbox] in
            let result: Result<DecodedAudio, AudioDecodingError>
            do {
                result = .success(try AudioDecoder.decode(bytes, sampleRate: sampleRate))
            } catch let error as AudioDecodingError {
                result = .failure(error)
            } catch {
                result = .failure(AudioDecodingError(message: "The audio data could not be decoded"))
            }
            inbox.post((context, .decoded(id, result)), at: .now)
        }
    }

    func processorFailure(_ id: UUID, owner: ScriptAudioContextState) -> @Sendable () -> Void {
        let context = owner.graph.identifier
        return { [inbox] in inbox.post((context, .processorError(id)), at: .now) }
    }

    func loadModule(
        _ url: URL,
        credentials: ScriptCredentials,
        resources: Resources,
        policy: ScriptPolicy,
        worklet: ScriptAudioWorklet,
        owner: ScriptAudioContextState,
        promise: JSHostPromise
    ) {
        guard let object = owner.object else { return }
        let context = owner.graph.identifier
        let id = UUID()
        let previous = worklet.lastLoad
        let task = Task { [inbox, scope = worklet.scope] in
            await previous?.value
            let result: Result<Void, any Error>
            do {
                try await scope.load(url, credentials: credentials, resources: resources, policy: policy)
                result = .success(())
            } catch let failure as JSSyntaxDiagnostic {
                result = .failure(JSError.syntax(failure.message))
            } catch let failure as JSHostException {
                result = .failure(failure)
            } catch let failure as JSError {
                result = .failure(failure)
            } catch {
                result = .failure(JSHostException("AbortError", "Unable to load the worklet module"))
            }
            inbox.post((context, .module(id, result)), at: .now)
        }
        worklet.lastLoad = task
        loading[id] = (object, promise, task)
    }

    func cancelAll() {
        isClosed = true
        decoding = []
        for load in loading.values { load.task.cancel() }
        loading = [:]
        for context in contexts.values {
            context.state?.workletHost?.close()
            context.state?.graph.close()
        }
        contexts = [:]
        active = [:]
        rendering = []
        handle = nil
        inbox.removeAll { _ in true }
    }
}

/// Script-visible `PeriodicWave` wrapper holding an immutable `AudioPeriodicWave`.
final class ScriptPeriodicWave {
    let wave: AudioPeriodicWave

    init(real: [Float], imag: [Float], disableNormalization: Bool) throws {
        guard real.count == imag.count else {
            throw JSHostException("IndexSizeError", "The real and imag arrays must have the same length")
        }
        guard real.count >= 2 else {
            throw JSHostException("IndexSizeError", "PeriodicWave requires at least 2 coefficients")
        }
        self.wave = AudioPeriodicWave(
            real: real,
            imag: imag,
            disableNormalization: disableNormalization
        )
    }

    static func require(_ value: JSValue) throws -> ScriptPeriodicWave {
        guard case .object(let object) = value, let wave = object.hostState as? ScriptPeriodicWave else {
            throw JSError.type("Expected a PeriodicWave")
        }
        return wave
    }
}

/// Script-visible `AudioSinkInfo` wrapper (Web Audio 1.1 §1.3).
private final class ScriptAudioSinkInfo {
    let type: AudioSinkType
    init(type: AudioSinkType) { self.type = type }

    static func require(_ value: JSValue) throws -> ScriptAudioSinkInfo {
        guard case .object(let object) = value, let info = object.hostState as? ScriptAudioSinkInfo else {
            throw JSError.type("Expected an AudioSinkInfo")
        }
        return info
    }
}

/// Web Audio bindings for one realm. A running AudioContext feeds its default
/// destination through the document's native speaker output after activation.
final class ScriptWebAudio {
    private weak var bridge: ScriptBridge?
    private weak var realm: JSContext?
    private weak var events: EventInterfaces?
    private let tasks: ScriptWebAudioTasks
    private let bufferPrototype: JSObject
    private let periodicWavePrototype: JSObject
    private let completionPrototype: JSObject
    private let sinkInfoPrototype: JSObject
    private let destinationPrototype: JSObject
    private let nodes: ScriptAudioNodes
    private static let renderedBuffer = JSHostSlot("renderedBuffer")

    static func install(in bridge: ScriptBridge) {
        let audio = ScriptWebAudio(bridge)
        let base = audio.installBaseContext()
        audio.installContext(inheriting: base)
        audio.installOfflineContext(inheriting: base)
        bridge.webAudio.handle = { [audio] in audio.deliver($1, to: $0) }
    }

    private init(_ bridge: ScriptBridge) {
        self.bridge = bridge
        realm = bridge.context
        events = bridge.events
        tasks = bridge.webAudio
        bufferPrototype = Self.installBuffer(in: bridge.context)
        periodicWavePrototype = Self.installPeriodicWave(in: bridge.context)
        completionPrototype = Self.installCompletionEvent(in: bridge.context, events: bridge.events)
        sinkInfoPrototype = Self.installSinkInfo(in: bridge.context)
        nodes = ScriptAudioNodes(in: bridge)
        destinationPrototype = nodes.destinationPrototype
    }

    private func context() throws -> JSContext {
        guard let realm else { throw JSError.host("AudioContext realm closed") }
        return realm
    }

    // MARK: AudioBuffer

    private static func installBuffer(in context: JSContext) -> JSObject {
        let interface = context.installHostInterface("AudioBuffer", length: 1) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("AudioBuffer realm closed") }
            let options = try ScriptAudioOptions(arguments.first, in: context)
            guard let length = try options.unsignedLong("length") else {
                throw JSError.type("AudioBufferOptions.length is required")
            }
            let channelCount = try options.unsignedLong("numberOfChannels") ?? 1
            guard let sampleRate = try options.float("sampleRate") else {
                throw JSError.type("AudioBufferOptions.sampleRate is required")
            }
            object.hostState = try ScriptAudioBuffer(
                channelCount: channelCount,
                length: length,
                sampleRate: sampleRate
            )
        }
        interface.getter("sampleRate") { .number(Double(try ScriptAudioBuffer.require($0).sampleRate)) }
        interface.getter("length") { .number(Double(try ScriptAudioBuffer.require($0).length)) }
        interface.getter("duration") { .number(try ScriptAudioBuffer.require($0).duration) }
        interface.getter("numberOfChannels") {
            .number(Double(try ScriptAudioBuffer.require($0).channelCount))
        }
        interface.method("getChannelData", length: 1) { [weak context] receiver, arguments in
            let buffer = try ScriptAudioBuffer.require(receiver)
            guard let context else { throw JSError.host("AudioBuffer realm closed") }
            let channel = try context.audioUnsignedLong(try arguments.required(0))
            return try buffer.channelData(channel, in: context)
        }
        for (name, copiesOut) in [("copyFromChannel", true), ("copyToChannel", false)] {
            interface.method(name, length: 2) { [weak context] receiver, arguments in
                let buffer = try ScriptAudioBuffer.require(receiver)
                guard let context else { throw JSError.host("AudioBuffer realm closed") }
                let samples = try arguments.required(0)
                let channel = try context.audioUnsignedLong(try arguments.required(1))
                let offset = try arguments.optional(2).map(context.audioUnsignedLong) ?? 0
                if copiesOut {
                    try buffer.copy(from: channel, offset: offset, to: samples, in: context)
                } else {
                    try buffer.copy(samples, to: channel, offset: offset, in: context)
                }
                return .undefined
            }
        }
        return interface.prototype
    }

    private func wrap(_ buffer: ScriptAudioBuffer, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: bufferPrototype)
        object.hostState = buffer
        return object
    }

    private static func installPeriodicWave(in context: JSContext) -> JSObject {
        let interface = context.installHostInterface("PeriodicWave", length: 1) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("PeriodicWave realm closed") }
            _ = try Self.require(try arguments.required(0))
            let options = try ScriptAudioOptions(arguments.optional(1), in: context)
            let disableNormalization = try options.member("disableNormalization")?.isTruthy ?? false
            let rawReal = try options.member("real").map { try context.iterate($0).map(context.audioFloat) }
            let rawImag = try options.member("imag").map { try context.iterate($0).map(context.audioFloat) }
            let real: [Float]
            let imag: [Float]
            switch (rawReal, rawImag) {
            case (nil, nil):
                real = [0, 0]
                imag = [0, 1]
            case (let r?, nil):
                real = r
                imag = [Float](repeating: 0, count: r.count)
            case (nil, let i?):
                real = [Float](repeating: 0, count: i.count)
                imag = i
            case (let r?, let i?):
                real = r
                imag = i
            }
            object.hostState = try ScriptPeriodicWave(
                real: real,
                imag: imag,
                disableNormalization: disableNormalization
            )
        }
        return interface.prototype
    }

    private func wrap(_ wave: ScriptPeriodicWave, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: periodicWavePrototype)
        object.hostState = wave
        return object
    }

    private static func installCompletionEvent(in context: JSContext, events: EventInterfaces) -> JSObject {
        let interface = context.installHostInterface(
            "OfflineAudioCompletionEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Event realm closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard case .object = options else {
                throw JSError.type("OfflineAudioCompletionEventInit.renderedBuffer is required")
            }
            let buffer = try context.property("renderedBuffer", of: options)
            _ = try ScriptAudioBuffer.require(buffer)
            renderedBuffer[object] = buffer
        }
        interface.getter("renderedBuffer") { receiver in
            guard case .object(let object) = receiver, let buffer = renderedBuffer[object] else {
                throw JSError.type("Expected an OfflineAudioCompletionEvent")
            }
            return buffer
        }
        return interface.prototype
    }

    // MARK: Contexts

    private static func require(_ receiver: JSValue) throws -> (JSObject, ScriptAudioContextState) {
        guard case .object(let object) = receiver,
            let state = object.hostState as? ScriptAudioContextState
        else { throw JSError.type("Expected a BaseAudioContext receiver") }
        return (object, state)
    }

    private static func requireLive(
        _ receiver: JSValue
    ) throws -> (object: JSObject, state: ScriptAudioContextState, live: ScriptWebAudioContext) {
        let (object, state) = try require(receiver)
        guard let live = state.graph as? ScriptWebAudioContext else {
            throw JSError.type("Expected an AudioContext receiver")
        }
        return (object, state, live)
    }

    private static func requireOffline(
        _ receiver: JSValue
    ) throws -> (state: ScriptAudioContextState, graph: ScriptOfflineAudioGraph) {
        let (_, state) = try require(receiver)
        guard let graph = state.graph as? ScriptOfflineAudioGraph else {
            throw JSError.type("Expected an OfflineAudioContext receiver")
        }
        return (state, graph)
    }

    private func installBaseContext() -> JSObject {
        guard let bridge else { preconditionFailure("The bridge outlives its installation") }
        return bridge.context.installHostInterface(
            "BaseAudioContext",
            inheriting: bridge.events.targetPrototype
        ) { interface in
            ScriptAudioWorklet.install(in: bridge, on: interface)
            interface.getter("destination") { receiver in
                try Self.require(receiver).1.destination.map(JSValue.object) ?? .undefined
            }
            interface.getter("sampleRate") { .number(try Self.require($0).1.graph.sampleRate) }
            interface.getter("currentTime") { .number(try Self.require($0).1.graph.currentTime) }
            interface.getter("state") { .string(try Self.require($0).1.state) }
            interface.getter("renderQuantumSize") { receiver in
                _ = try Self.require(receiver)
                return .number(Double(AudioGraph.quantum))
            }
            Self.installHandler("statechange", on: interface)
            interface.method("createBuffer", length: 3) { [self] receiver, arguments in
                _ = try Self.require(receiver)
                let context = try context()
                let channelCount = try context.audioUnsignedLong(try arguments.required(0))
                let length = try context.audioUnsignedLong(try arguments.required(1))
                let sampleRate = try context.audioFloat(try arguments.required(2))
                let buffer = try ScriptAudioBuffer(
                    channelCount: channelCount,
                    length: length,
                    sampleRate: sampleRate
                )
                return .object(wrap(buffer, in: context))
            }
            interface.method("createPeriodicWave", length: 2) { [self] receiver, arguments in
                _ = try Self.require(receiver)
                let context = try context()
                let real = try context.iterate(try arguments.required(0)).map(context.audioFloat)
                let imag = try context.iterate(try arguments.required(1)).map(context.audioFloat)
                let constraints = try ScriptAudioOptions(arguments.optional(2), in: context)
                let disableNormalization =
                    try constraints.member("disableNormalization")?.isTruthy ?? false
                let wave = try ScriptPeriodicWave(
                    real: real,
                    imag: imag,
                    disableNormalization: disableNormalization
                )
                return .object(wrap(wave, in: context))
            }
            interface.method("decodeAudioData", length: 1) { [self] receiver, arguments in
                try promise { context, promise in
                    let (_, state) = try Self.require(receiver)
                    let data = try arguments.required(0)
                    let success = try callback(arguments.optional(1), in: context)
                    let failure = try callback(arguments.optional(2), in: context)
                    let bytes: [UInt8]
                    do {
                        bytes = try context.copiedArrayBufferBytes(data)
                    } catch JSError.type("ArrayBuffer is detached") {
                        // Reject directly so the TypeError captured by `copiedArrayBufferBytes` does not mask DataCloneError.
                        try context.reject(
                            promise,
                            because: JSHostException("DataCloneError", "The audio data is detached")
                        )
                        return
                    }
                    do {
                        try context.detachArrayBuffer(data)
                    } catch {
                        try context.reject(
                            promise,
                            because: JSHostException("DataCloneError", "The audio data cannot be transferred")
                        )
                        return
                    }
                    let id = UUID()
                    state.decodes[id] = PendingDecode(promise: promise, success: success, failure: failure)
                    tasks.decode(bytes, sampleRate: Float(state.graph.sampleRate), id: id, for: state)
                }
            }
            interface.getter("listener") { [nodes] in .object(try nodes.listener(of: Self.require($0).1)) }
            for (name, length, kind) in ScriptAudioNodes.factories {
                interface.method(name, length: length) { [nodes] receiver, arguments in
                    .object(try nodes.make(kind, in: Self.require(receiver).0, arguments: arguments))
                }
            }
        }
    }

    private static func installSinkInfo(in context: JSContext) -> JSObject {
        context.installHostInterface("AudioSinkInfo") { interface in
            interface.getter("type") { .string(try ScriptAudioSinkInfo.require($0).type.rawValue) }
        }
    }

    private func makeSinkInfo(type: AudioSinkType, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: sinkInfoPrototype)
        object.hostState = ScriptAudioSinkInfo(type: type)
        return object
    }

    private enum RequestedAudioSink {
        case defaultOutput
        case device(String)
        case none
    }

    private static func parseSinkID(
        _ value: JSValue,
        in context: JSContext
    ) throws -> RequestedAudioSink {
        switch value {
        case .null, .undefined:
            throw JSError.type("AudioSinkOptions.type is required")
        case .object:
            let rawType = try context.property("type", of: value)
            if case .undefined = rawType {
                throw JSError.type("AudioSinkOptions.type is required")
            }
            let typeName = try context.string(rawType)
            guard let sinkType = AudioSinkType(rawValue: typeName), sinkType == .none else {
                throw JSError.type("'\(typeName)' is not a valid AudioSinkType")
            }
            return .none
        default:
            let deviceID = try context.string(value)
            return deviceID.isEmpty ? .defaultOutput : .device(deviceID)
        }
    }

    private func resolveSink(_ requested: RequestedAudioSink) throws -> AudioContextSink {
        switch requested {
        case .defaultOutput:
            return .defaultOutput
        case .none:
            return .none
        case .device(let deviceID):
            guard let bridge, !bridge.isClosed else {
                throw JSHostException("InvalidStateError", "Document is not active")
            }
            let route = try ScriptAudioOutput.resolveAudioOutputRoute(deviceID: deviceID, in: bridge)
            return .device(id: deviceID, routingID: route)
        }
    }

    private static func installLiveHandler(_ type: String, on interface: JSHostInterface) {
        interface.accessor(
            "on" + type,
            get: { receiver in
                let (_, state, _) = try requireLive(receiver)
                return state.listeners.handler(type, on: state.target)
            },
            set: { receiver, value in
                let (_, state, _) = try requireLive(receiver)
                state.listeners.setHandler(type, on: state.target, to: value)
            }
        )
    }

    private static func installHandler(_ type: String, on interface: JSHostInterface) {
        interface.accessor(
            "on" + type,
            get: { receiver in
                let (_, state) = try require(receiver)
                return state.listeners.handler(type, on: state.target)
            },
            set: { receiver, value in
                let (_, state) = try require(receiver)
                state.listeners.setHandler(type, on: state.target, to: value)
            }
        )
    }

    private func initialize(
        _ object: JSObject,
        graph: ScriptAudioGraph,
        channelCount: Int,
        isOffline: Bool
    ) throws {
        guard let events else { throw JSError.host("AudioContext realm closed") }
        let state = ScriptAudioContextState(graph: graph, object: object, events: events)
        object.hostState = state
        let destination = try context().makeHostObject(prototype: destinationPrototype)
        let destinationNode = ScriptAudioNode(
            .destination,
            in: graph,
            inputs: 1,
            channels: .init(count: channelCount, mode: .explicit)
        )
        destination.hostState = ScriptAudioNodeState(
            .destination(limit: channelCount, isFixed: isOffline),
            node: destinationNode,
            context: object,
            inputs: 1,
            outputs: 1,
            events: events
        )
        state.destination = destination
        if let live = graph as? ScriptWebAudioContext, let bridge {
            live.setDefaultDestination(destinationNode, documentAudio: bridge.audio)
        }
        state.onStart = { [weak self, weak state] in
            if let self, let state { sourceStarted(in: state) }
        }
        tasks.register(state)
    }

    private static func parseLatencyHint(
        _ value: JSValue?,
        in context: JSContext
    ) throws -> AudioLatencyHint {
        guard let value else { return .interactive }
        if case .number(let seconds) = value {
            guard seconds.isFinite else {
                throw JSError.type("AudioContextOptions.latencyHint must be a finite number")
            }
            guard seconds >= 0 else {
                throw JSError.range("AudioContextOptions.latencyHint must not be negative")
            }
            return .seconds(seconds)
        }
        let category = try context.string(value)
        switch category {
        case "interactive": return .interactive
        case "balanced": return .balanced
        case "playback": return .playback
        default:
            throw JSError.type("'\(category)' is not a valid value for latencyHint")
        }
    }

    private func installContext(inheriting base: JSObject) {
        guard let context = realm else { return }
        let interface = context.installHostInterface("AudioContext", length: 0, inheriting: base) {
            [self] object, arguments in
            let realm = try self.context()
            let options = try ScriptAudioOptions(arguments.first, in: realm)
            let latencyHint = try Self.parseLatencyHint(try options.member("latencyHint"), in: realm)
            let sampleRate = try options.float("sampleRate") ?? Float(ScriptWebAudioContext.sampleRate)
            guard ScriptAudioBuffer.sampleRates.contains(sampleRate) else {
                throw JSHostException("NotSupportedError", "The sample rate is outside the supported range")
            }
            let requestedSink: RequestedAudioSink
            if let sinkValue = try options.member("sinkId") {
                requestedSink = try Self.parseSinkID(sinkValue, in: realm)
            } else {
                requestedSink = .defaultOutput
            }
            let sink = try resolveSink(requestedSink)
            let live = ScriptWebAudioContext(
                sampleRate: Double(sampleRate),
                latencyHint: latencyHint,
                sink: sink,
                performanceClock: bridge?.performance.clock ?? PerformanceClock()
            )
            try initialize(
                object,
                graph: live,
                channelCount: 2,
                isOffline: false
            )
            let (_, state, _) = try Self.requireLive(.object(object))
            if sink.isNone {
                state.sinkInfo = makeSinkInfo(type: .none, in: realm)
            }
            if isAllowedToStart(for: live) { live.start(allowsSpeakerOutput: isAllowedToStart) }
        }
        interface.getter("baseLatency") { .number(try Self.requireLive($0).live.baseLatency) }
        interface.getter("outputLatency") { .number(try Self.requireLive($0).live.outputLatency) }
        if bridge?.policy.isSecureContext == true { installSinkSelection(on: interface) }
        Self.installLiveHandler("sinkchange", on: interface)
        interface.method("getOutputTimestamp", length: 0) { [self] receiver, _ in
            let (_, _, live) = try Self.requireLive(receiver)
            let context = try self.context()
            let timestamp = live.outputTimestamp()
            let result = try context.makeObject()
            result["contextTime"] = .number(timestamp.contextTime)
            result["performanceTime"] = .number(timestamp.performanceTime)
            return .object(result)
        }
        interface.method("createMediaStreamDestination", length: 0) { [nodes] receiver, arguments in
            .object(try nodes.make(.stream, in: Self.requireLive(receiver).object, arguments: arguments))
        }
        interface.method("createMediaElementSource", length: 1) { [nodes] receiver, arguments in
            .object(
                try nodes.make(
                    .mediaElementSource,
                    in: Self.requireLive(receiver).object,
                    arguments: arguments
                )
            )
        }
        interface.method("createMediaStreamSource", length: 1) { [nodes] receiver, arguments in
            .object(
                try nodes.make(
                    .mediaStreamSource,
                    in: Self.requireLive(receiver).object,
                    arguments: arguments
                )
            )
        }
        for (name, state) in [("resume", "running"), ("suspend", "suspended"), ("close", "closed")] {
            interface.method(name, length: 0) { [self] receiver, _ in
                try promise { context, promise in
                    let (_, audio, live) = try Self.requireLive(receiver)
                    // Interrupt the processor before waiting for the render lock.
                    if state == "closed" { audio.workletHost?.close() }
                    guard live.currentState != "closed" else {
                        throw JSHostException("InvalidStateError", "The AudioContext is closed")
                    }
                    if state == "closed" {
                        live.close()
                        audio.connectedInputs = [:]
                    } else {
                        live.setSuspended(state == "suspended")
                    }
                    // Until the context is allowed to start, resume() stays pending.
                    audio.transitions.append((state, promise))
                    if state == "running" { startOrWait(live) }
                    try settle(audio, as: live.currentState)
                }
            }
        }
    }

    private func installSinkSelection(on interface: JSHostInterface) {
        interface.getter("sinkId") { [self] receiver in
            let (_, state, live) = try Self.requireLive(receiver)
            switch live.sink {
            case .defaultOutput:
                return .string("")
            case .device(let id, _):
                return .string(id)
            case .none:
                if let info = state.sinkInfo { return .object(info) }
                let info = makeSinkInfo(type: .none, in: try self.context())
                state.sinkInfo = info
                return .object(info)
            }
        }
        interface.method("setSinkId", length: 1) { [self] receiver, arguments in
            try promise { context, promise in
                let (object, state, live) = try Self.requireLive(receiver)
                let requested = try Self.parseSinkID(try arguments.required(0), in: context)
                guard let bridge, !bridge.isClosed else {
                    throw JSHostException("InvalidStateError", "Document is not active")
                }
                guard live.currentState != "closed" else {
                    throw JSHostException("InvalidStateError", "The AudioContext is closed")
                }
                let resolved = try resolveSink(requested)
                if resolved == live.sink {
                    try context.resolve(promise, with: .undefined)
                    return
                }
                let id = UUID()
                state.sinkTransitions[id] = promise
                updateHold(on: state)
                bridge.timers.queueTask(for: object) { [weak self, weak state, weak object] _ in
                    guard let self, let state, let object,
                        let pending = state.sinkTransitions.removeValue(forKey: id)
                    else { return }
                    let context = try self.context()
                    guard live.currentState != "closed" else {
                        updateHold(on: state)
                        try context.reject(
                            pending,
                            because: JSHostException("InvalidStateError", "The AudioContext is closed")
                        )
                        return
                    }
                    do {
                        try live.setSink(resolved)
                    } catch {
                        updateHold(on: state)
                        try context.reject(pending, because: error)
                        return
                    }
                    state.sinkInfo = resolved.isNone ? makeSinkInfo(type: .none, in: context) : nil
                    if resolved.isNone, state.transitions.contains(where: { $0.state == "running" }) {
                        live.start(allowsSpeakerOutput: false)
                        try settle(state, as: live.currentState)
                    }
                    updateHold(on: state)
                    try events?.dispatch(DOMEvent(type: "sinkchange"), on: object)
                    try context.resolve(pending, with: .undefined)
                }
            }
        }
    }

    /// The standard leaves the condition to the user agent. It is the one for
    /// audible media: sticky activation, or a capture that is in progress.
    /// A context whose output sink is `"none"` produces no audible sound.
    private var isAllowedToStart: Bool {
        guard let bridge else { return false }
        return bridge.video.hasPlaybackActivation(in: bridge)
            || !bridge.activeInputLeases.allObjects.isEmpty && bridge.video.allowsSilentAutoplay(in: bridge)
    }

    private func isAllowedToStart(for live: ScriptWebAudioContext) -> Bool {
        live.sink.isNone || isAllowedToStart
    }

    private func startOrWait(_ live: ScriptWebAudioContext) {
        if isAllowedToStart(for: live) {
            live.start(allowsSpeakerOutput: isAllowedToStart)
        } else if let bridge {
            // An embedding document can delegate its own activation.
            let windows = [bridge.windowDocument, bridge.windowDocument.window.embedder]
            tasks.observeActivation(of: windows.compactMap { $0?.activation })
        }
    }

    /// A started source also starts a context that script has not suspended.
    private func sourceStarted(in state: ScriptAudioContextState) {
        guard let live = state.graph as? ScriptWebAudioContext else { return }
        if isAllowedToStart(for: live) {
            live.start(allowsSpeakerOutput: isAllowedToStart)
        } else {
            live.updateRendering()
        }
        updateHold(on: state)
    }

    /// Keep a live context that script dropped for as long as it can still
    /// reach script: through a stream, a promise or a source yet to end.
    private func updateHold(on state: ScriptAudioContextState) {
        guard let live = state.graph as? ScriptWebAudioContext else { return }
        let awaitsEnd = live.currentState == "running" && !state.playing.isEmpty
        tasks.setActive(
            live.isBusy || awaitsEnd || !state.transitions.isEmpty || !state.sinkTransitions.isEmpty
                || !state.decodes.isEmpty,
            state
        )
    }

    private func installOfflineContext(inheriting base: JSObject) {
        guard let context = realm else { return }
        let interface = context.installHostInterface("OfflineAudioContext", length: 1, inheriting: base) {
            [self] object, arguments in
            let context = try self.context()
            let channelCount: Int
            let length: Int
            let sampleRate: Float
            if arguments.count > 1 {
                channelCount = try context.audioUnsignedLong(arguments[0])
                length = try context.audioUnsignedLong(arguments[1])
                sampleRate = try context.audioFloat(try arguments.required(2))
            } else {
                let options = try ScriptAudioOptions(try arguments.required(0), in: context)
                guard let requested = try options.unsignedLong("length") else {
                    throw JSError.type("OfflineAudioContextOptions.length is required")
                }
                length = requested
                channelCount = try options.unsignedLong("numberOfChannels") ?? 1
                guard let rate = try options.float("sampleRate") else {
                    throw JSError.type("OfflineAudioContextOptions.sampleRate is required")
                }
                sampleRate = rate
            }
            try ScriptAudioBuffer.validate(channelCount: channelCount, length: length, sampleRate: sampleRate)
            try initialize(
                object,
                graph: ScriptOfflineAudioGraph(
                    channelCount: channelCount,
                    length: length,
                    sampleRate: Double(sampleRate)
                ),
                channelCount: channelCount,
                isOffline: true
            )
        }
        interface.getter("length") { .number(Double(try Self.requireOffline($0).graph.length)) }
        Self.installHandler("complete", on: interface)
        interface.method("startRendering", length: 0) { [self] receiver, _ in
            try promise { _, promise in
                let (state, graph) = try Self.requireOffline(receiver)
                guard !state.hasStartedRendering, state.state == "suspended", state.transitions.isEmpty else {
                    throw JSHostException("InvalidStateError", "Rendering has already started")
                }
                try ScriptAudioBuffer.requireMemory(channelCount: graph.channelCount, length: graph.length)
                state.hasStartedRendering = true
                state.transitions.append(("closed", promise))
                setState("running", of: state)
                tasks.render(graph, for: state)
            }
        }
        interface.method("suspend", length: 1) { [self] receiver, arguments in
            try promise { context, promise in
                let (state, graph) = try Self.requireOffline(receiver)
                let suspendTime = try context.audioDouble(try arguments.required(0))
                guard state.state != "closed" else {
                    throw JSHostException("InvalidStateError", "The OfflineAudioContext is closed")
                }
                guard suspendTime >= 0 else {
                    throw JSHostException("InvalidStateError", "suspendTime must be non-negative")
                }
                let quantum = Double(AudioGraph.quantum)
                let quantized = (suspendTime * graph.sampleRate / quantum).rounded(.down) * quantum
                guard quantized >= 0, quantized < Double(graph.length) else {
                    throw JSHostException(
                        "InvalidStateError",
                        "suspendTime must be less than the context duration"
                    )
                }
                let frame = Int(quantized)
                let currentFrame = graph.withGraph { $0.frame }
                if state.hasStartedRendering && frame <= currentFrame {
                    throw JSHostException(
                        "InvalidStateError",
                        "suspendTime must be greater than currentTime"
                    )
                }
                guard graph.scheduleSuspend(frame: frame) else {
                    throw JSHostException(
                        "InvalidStateError",
                        "A suspend is already scheduled at this render quantum"
                    )
                }
                state.suspends[frame] = promise
            }
        }
        interface.method("resume", length: 0) { [self] receiver, _ in
            try promise { context, promise in
                let (state, graph) = try Self.requireOffline(receiver)
                guard state.state != "closed" else {
                    throw JSHostException("InvalidStateError", "The OfflineAudioContext is closed")
                }
                guard state.hasStartedRendering else {
                    throw JSHostException(
                        "InvalidStateError",
                        "Cannot resume an OfflineAudioContext before startRendering()"
                    )
                }
                if state.state == "running" {
                    try context.resolve(promise, with: .undefined)
                    return
                }
                setState("running", of: state)
                tasks.render(graph, for: state)
                try context.resolve(promise, with: .undefined)
            }
        }
    }

    /// Runs a promise-returning operation, whose failures become rejections.
    private func promise(_ body: (JSContext, JSHostPromise) throws -> Void) throws -> JSValue {
        let context = try context()
        let promise = try context.makePromise()
        try context.withExceptionCapture { take in
            do {
                try body(context, promise)
            } catch {
                let reason = try take().map(context.rejectionReason) ?? error
                try context.reject(promise, because: reason)
            }
        }
        return promise.value
    }

    /// A nullable callback argument. A value that is not callable is a TypeError.
    private func callback(_ value: JSValue?, in context: JSContext) throws -> JSValue? {
        switch value {
        case nil, .undefined?, .null?: return nil
        case let value?:
            _ = try context.callback(from: value)
            return value
        }
    }

    // MARK: Delivery

    private func deliver(_ message: ScriptWebAudioTasks.Message, to state: ScriptAudioContextState) {
        do {
            switch message {
            case .processorError(let id):
                if let object = state.workletHost?.takeFailedProcessor(id) {
                    try events?.dispatch(DOMEvent(type: "processorerror"), on: object)
                }
            case .module(let id, let result):
                guard let promise = tasks.loading.removeValue(forKey: id)?.promise else { return }
                let context = try context()
                switch result {
                case .success: try context.resolve(promise, with: .undefined)
                case .failure(let error): try context.reject(promise, because: error)
                }
            case .change(.ended(let sources)):
                try end(sources, in: state)
                updateHold(on: state)
            case .permission:
                guard isAllowedToStart, state.transitions.contains(where: { $0.state == "running" }),
                    let live = state.graph as? ScriptWebAudioContext
                else { return }
                live.start(allowsSpeakerOutput: true)
                try settle(state, as: live.currentState)
            case .change(.state):
                if let live = state.graph as? ScriptWebAudioContext {
                    try settle(state, as: live.currentState)
                    updateHold(on: state)
                }
            case .decoded(let id, let result): try finishDecoding(id, result, for: state)
            case .offline(.completed(let result)): try finish(result, for: state)
            case .offline(.suspended(let frame, let ended, let rendered)):
                try pause(at: frame, ended: ended, graph: rendered, for: state)
            }
        } catch {
            bridge?.reportException(error)
        }
    }

    private func finishDecoding(
        _ id: UUID,
        _ result: Result<DecodedAudio, AudioDecodingError>,
        for state: ScriptAudioContextState
    ) throws {
        guard let pending = state.decodes.removeValue(forKey: id) else { return }
        let context = try context()
        if state.graph is ScriptWebAudioContext {
            updateHold(on: state)
        } else {
            tasks.setActive(tasks.isRendering(state) || !state.decodes.isEmpty, state)
        }
        let outcome: JSValue
        let handler: JSValue?
        switch result {
        case .success(let audio):
            let buffer = ScriptAudioBuffer(channels: audio.channels, sampleRate: audio.sampleRate)
            outcome = .object(wrap(buffer, in: context))
            handler = pending.success
            try context.resolve(pending.promise, with: outcome)
        case .failure(let failure):
            let error = JSHostException("EncodingError", failure.message)
            outcome = try context.rejectionValue(for: error)
            handler = pending.failure
            try context.reject(pending.promise, because: error)
        }
        guard let handler else { return }
        do {
            _ = try context.invoke(try context.callback(from: handler), arguments: [outcome])
        } catch {
            bridge?.reportException(error)
        }
    }

    private func end(_ sources: [AudioGraph.NodeID], in state: ScriptAudioContextState) throws {
        for id in sources {
            guard let index = state.playing.firstIndex(where: { $0.id == id }) else { continue }
            let node = state.playing.remove(at: index).node
            try events?.dispatch(DOMEvent(type: "ended"), on: node)
        }
    }

    /// Match a live context to the state that its graph reached.
    private func settle(_ state: ScriptAudioContextState, as current: String) throws {
        let context = try context()
        if current == "closed" { state.playing = [] }
        let settled = state.transitions.filter { $0.state == current }
        state.transitions.removeAll { $0.state == current }
        // Nothing can settle a resume() that still waits once the context is
        // closed. Reject it as resume() on a closed context is rejected.
        let abandoned = current == "closed" ? state.transitions : []
        if current == "closed" { state.transitions = [] }
        let abandonedSinks = current == "closed" ? Array(state.sinkTransitions.values) : []
        if current == "closed" { state.sinkTransitions = [:] }
        updateHold(on: state)
        for (_, promise) in abandoned {
            try context.reject(
                promise,
                because: JSHostException("InvalidStateError", "The AudioContext was closed")
            )
        }
        for promise in abandonedSinks {
            try context.reject(
                promise,
                because: JSHostException("InvalidStateError", "The AudioContext was closed")
            )
        }
        for (_, promise) in settled { try context.resolve(promise, with: .undefined) }
        setState(current, of: state)
    }

    private func setState(_ value: String, of state: ScriptAudioContextState) {
        guard state.state != value, let object = state.object else { return }
        state.state = value
        bridge?.timers.queueTask(for: object) { [weak events] _ in
            try events?.dispatch(DOMEvent(type: "statechange"), on: object)
        }
    }

    private func pause(
        at frame: Int,
        ended: [AudioGraph.NodeID],
        graph rendered: AudioGraph,
        for state: ScriptAudioContextState
    ) throws {
        guard let graph = state.graph as? ScriptOfflineAudioGraph else { return }
        let context = try context()
        graph.adopt(progressFrom: rendered)
        try end(ended, in: state)
        setState("suspended", of: state)
        // Reject any scheduled suspends that the render loop already passed.
        let missed = state.suspends.keys.filter { $0 < frame }
        for key in missed {
            if let promise = state.suspends.removeValue(forKey: key) {
                try context.reject(
                    promise,
                    because: JSHostException(
                        "InvalidStateError",
                        "suspendTime was already passed during rendering"
                    )
                )
            }
        }
        if let promise = state.suspends.removeValue(forKey: frame) {
            try context.resolve(promise, with: .undefined)
        }
    }

    private func finish(_ result: ScriptOfflineAudioGraph.Result, for state: ScriptAudioContextState) throws {
        guard let object = state.object, let graph = state.graph as? ScriptOfflineAudioGraph else { return }
        let context = try context()
        graph.adopt(result)
        try end(result.ended, in: state)
        state.playing = []
        let leftover = Array(state.suspends.values)
        state.suspends = [:]
        for promise in leftover {
            try context.reject(
                promise,
                because: JSHostException(
                    "InvalidStateError",
                    "The OfflineAudioContext finished rendering before this suspend"
                )
            )
        }
        let buffer = ScriptAudioBuffer(channels: result.channels, sampleRate: Float(graph.sampleRate))
        let rendered = JSValue.object(wrap(buffer, in: context))
        for (_, promise) in state.transitions { try context.resolve(promise, with: rendered) }
        state.transitions = []
        setState("closed", of: state)
        bridge?.timers.queueTask(for: object) { [weak self] _ in
            guard let self else { return }
            try events?.dispatch(DOMEvent(type: "complete"), on: object, prototype: completionPrototype) {
                Self.renderedBuffer[$0] = rendered
            }
        }
    }
}

extension ScriptAudioContextState {
    func didStart(_ id: AudioGraph.NodeID, _ node: JSObject) {
        playing.append((id, node))
        onStart?()
    }
}

extension [JSValue] {
    func required(_ index: Int) throws -> JSValue {
        guard indices.contains(index) else {
            throw JSError.type("\(index + 1) arguments required, but only \(count) present")
        }
        return self[index]
    }

    func optional(_ index: Int) -> JSValue? {
        guard indices.contains(index) else { return nil }
        if case .undefined = self[index] { return nil }
        return self[index]
    }
}
