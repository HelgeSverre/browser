import Foundation
import JavaScript
import WebRTC

/// A small, document-owned Web Audio graph. Its destination source is kept
/// independent of JavaScript so it can be consumed by the WebRTC media queue.
/// The render cadence is ten milliseconds, which is the native frame duration
/// accepted by the RTP audio packetizer at the context sample rate.
final class ScriptWebAudioContext: @unchecked Sendable {
    static let sampleRate = 48_000
    static let framesPerRender = 480

    private let lock = NSLock()
    private var oscillators: [ObjectIdentifier: ScriptWebAudioOscillator] = [:]
    private var destinations: [ObjectIdentifier: ScriptWebAudioDestinationSource] = [:]
    private var timer: DispatchSourceTimer?
    private var timestamp: UInt32 = 0
    private var state = "running"
    private let automaticallyRenders: Bool

    init(automaticallyRenders: Bool = true) {
        self.automaticallyRenders = automaticallyRenders
    }

    deinit { timer?.cancel() }

    var currentState: String { lock.withLock { state } }

    func makeDestination() -> ScriptWebAudioDestinationSource {
        let destination = ScriptWebAudioDestinationSource(context: self)
        lock.withLock { destinations[ObjectIdentifier(destination)] = destination }
        return destination
    }

    func add(_ oscillator: ScriptWebAudioOscillator) {
        lock.withLock { oscillators[ObjectIdentifier(oscillator)] = oscillator }
    }

    func remove(_ oscillator: ScriptWebAudioOscillator) {
        _ = lock.withLock { oscillators.removeValue(forKey: ObjectIdentifier(oscillator)) }
    }

    func updateRendering() {
        guard automaticallyRenders else { return }
        let shouldRender = lock.withLock {
            state == "running" && destinations.values.contains(where: \.hasHandlers)
        }
        if shouldRender {
            startTimerIfNeeded()
        } else {
            stopTimer()
        }
    }

    func close() {
        let destinations = lock.withLock { () -> [ScriptWebAudioDestinationSource] in
            guard state != "closed" else { return [] }
            state = "closed"
            let output = Array(self.destinations.values)
            self.destinations.removeAll()
            self.oscillators.removeAll()
            return output
        }
        stopTimer()
        destinations.forEach { $0.suspendOutput() }
    }

    private func startTimerIfNeeded() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            guard state == "running", self.timer == nil else { return nil }
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            self.timer = timer
            return timer
        }
        guard let timer else { return }
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.render() }
        timer.resume()
    }

    private func stopTimer() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            defer { self.timer = nil }
            return self.timer
        }
        timer?.setEventHandler {}
        timer?.cancel()
    }

    func render() {
        let state = lock.withLock {
            () -> (UInt32, [ScriptWebAudioOscillator], [ScriptWebAudioDestinationSource])? in
            guard self.state == "running" else { return nil }
            let oscillators = oscillators.values.filter(\.started)
            let destinations = destinations.values.filter(\.hasHandlers)
            guard !destinations.isEmpty else { return nil }
            let timestamp = self.timestamp
            self.timestamp &+= UInt32(Self.framesPerRender)
            return (timestamp, oscillators, destinations)
        }
        guard let state else {
            updateRendering()
            return
        }
        var mixed = Dictionary(
            uniqueKeysWithValues: state.2.map {
                (ObjectIdentifier($0), Array(repeating: Double.zero, count: Self.framesPerRender))
            }
        )
        for oscillator in state.1 {
            let rendered = oscillator.render(sampleCount: Self.framesPerRender, sampleRate: Self.sampleRate)
            for destination in state.2 where rendered.destinations.contains(ObjectIdentifier(destination)) {
                guard var output = mixed[ObjectIdentifier(destination)] else { continue }
                for index in output.indices { output[index] += rendered.samples[index] }
                mixed[ObjectIdentifier(destination)] = output
            }
        }
        for destination in state.2 {
            guard let output = mixed[ObjectIdentifier(destination)] else { continue }
            let samples = output.map {
                Int16((min(max($0, -1), 1) * Double(Int16.max)).rounded())
            }
            guard let pcm = try? RTCPCMFrame(samples: samples, sampleRate: Self.sampleRate, channelCount: 1)
            else { continue }
            destination.deliver(.audio(pcm, timestamp: state.0))
        }
    }
}

final class ScriptWebAudioDestinationSource: ScriptMediaRawFrameSource, @unchecked Sendable {
    private weak var context: ScriptWebAudioContext?
    private let lock = NSLock()
    private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
    private var outputSuspended = false
    private var stopped = false

    init(context: ScriptWebAudioContext) { self.context = context }

    var audioSettings: ScriptAudioSettings? {
        .init(
            sampleRate: Double(ScriptWebAudioContext.sampleRate),
            sampleSize: Int(MemoryLayout<Int16>.size * 8),
            channelCount: 1,
            latency: Double(ScriptWebAudioContext.framesPerRender) / Double(ScriptWebAudioContext.sampleRate)
        )
    }

    var hasHandlers: Bool { lock.withLock { !handlers.isEmpty && !outputSuspended && !stopped } }

    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
        let identifier = UUID()
        lock.withLock { handlers[identifier] = handler }
        context?.updateRendering()
        return identifier
    }

    func removeRawFrameHandler(_ identifier: UUID) {
        _ = lock.withLock { handlers.removeValue(forKey: identifier) }
        context?.updateRendering()
    }

    func deliver(_ frame: RTCTrackRawFrame) {
        let handlers = lock.withLock { stopped || outputSuspended ? [] : Array(handlers.values) }
        handlers.forEach { $0(frame) }
    }

    func suspendOutput() {
        lock.withLock { outputSuspended = true }
        context?.updateRendering()
    }

    func stop() {
        let didStop = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            handlers.removeAll()
            return true
        }
        if didStop { context?.updateRendering() }
    }
}

final class ScriptWebAudioOscillator: @unchecked Sendable {
    private let lock = NSLock()
    private weak var context: ScriptWebAudioContext?
    private var phase = 0.0
    private var frequency = 440.0
    private var isStarted = false
    private var hasStarted = false
    private var destinations = Set<ObjectIdentifier>()

    init(context: ScriptWebAudioContext) {
        self.context = context
        context.add(self)
    }

    func setFrequency(_ frequency: Double) {
        lock.withLock { self.frequency = frequency.isFinite && frequency >= 0 ? frequency : 440 }
    }

    var currentFrequency: Double { lock.withLock { frequency } }
    var started: Bool { lock.withLock { isStarted } }

    func connect(to destination: ScriptWebAudioDestinationSource) {
        _ = lock.withLock { destinations.insert(ObjectIdentifier(destination)) }
    }

    func start() throws {
        try lock.withLock {
            guard !hasStarted else {
                throw JSHostException("InvalidStateError", "Oscillator already started")
            }
            isStarted = true
            hasStarted = true
        }
    }

    func stop() throws {
        try lock.withLock {
            guard hasStarted else { throw JSHostException("InvalidStateError", "Oscillator has not started") }
            isStarted = false
        }
        context?.remove(self)
    }

    func render(sampleCount: Int, sampleRate: Int) -> (samples: [Double], destinations: Set<ObjectIdentifier>)
    {
        let parameters = lock.withLock { (phase, frequency, isStarted, destinations) }
        guard parameters.2, !parameters.3.isEmpty else { return ([], []) }
        var phase = parameters.0
        let frequency = min(parameters.1, Double(sampleRate) / 2)
        let step = 2 * Double.pi * (frequency / Double(sampleRate))
        var samples: [Double] = []
        samples.reserveCapacity(sampleCount)
        for _ in 0..<sampleCount {
            samples.append(sin(phase))
            phase += step
            if phase >= 2 * Double.pi { phase.formTruncatingRemainder(dividingBy: 2 * Double.pi) }
        }
        lock.withLock { self.phase = phase }
        return (samples, parameters.3)
    }
}

private final class ScriptWebAudioDestinationNode {
    let source: ScriptWebAudioDestinationSource

    init(source: ScriptWebAudioDestinationSource) { self.source = source }
}

private final class ScriptWebAudioOscillatorNode {
    let oscillator: ScriptWebAudioOscillator
    let frequency: ScriptWebAudioParam

    init(_ oscillator: ScriptWebAudioOscillator) {
        self.oscillator = oscillator
        frequency = ScriptWebAudioParam(
            get: { oscillator.currentFrequency },
            set: { oscillator.setFrequency($0) }
        )
    }
}

private final class ScriptWebAudioParam {
    private let setter: (Double) -> Void
    private let getter: () -> Double

    init(get: @escaping () -> Double, set: @escaping (Double) -> Void) {
        getter = get
        setter = set
    }

    var value: Double { getter() }
    func update(_ value: Double) { setter(value) }
}

enum ScriptWebAudio {
    private static let destinationStreamSlot = JSHostSlot("webAudioDestinationStream")
    private static let oscillatorFrequencySlot = JSHostSlot("webAudioOscillatorFrequency")
    private static let ownerContextSlot = JSHostSlot("webAudioOwnerContext")

    static func install(in bridge: ScriptBridge) {
        let context = bridge.context
        let destination = context.installHostInterface("MediaStreamAudioDestinationNode") { interface in
            interface.getter("stream") { receiver in
                guard case .object(let object) = receiver,
                    object.hostState is ScriptWebAudioDestinationNode
                else {
                    throw JSError.type(
                        "MediaStreamAudioDestinationNode stream requires a destination receiver"
                    )
                }
                guard let stream = destinationStreamSlot[object] else {
                    throw JSError.host("MediaStreamAudioDestinationNode stream is unavailable")
                }
                return stream
            }
        }

        let parameter = context.installHostInterface("AudioParam") { interface in
            interface.accessor(
                "value",
                get: { receiver in
                    guard case .object(let object) = receiver,
                        let parameter = object.hostState as? ScriptWebAudioParam
                    else { throw JSError.type("AudioParam value requires an AudioParam receiver") }
                    return .number(parameter.value)
                },
                set: { [weak context] receiver, value in
                    guard case .object(let object) = receiver,
                        let parameter = object.hostState as? ScriptWebAudioParam
                    else { throw JSError.type("AudioParam value requires an AudioParam receiver") }
                    guard let context else { throw JSError.host("AudioParam realm closed") }
                    parameter.update(try context.number(value))
                }
            )
        }

        let oscillator = context.installHostInterface("OscillatorNode") { interface in
            interface.getter("frequency") { [weak context] receiver in
                guard case .object(let object) = receiver,
                    let node = object.hostState as? ScriptWebAudioOscillatorNode
                else { throw JSError.type("OscillatorNode frequency requires an OscillatorNode receiver") }
                if let parameterObject = oscillatorFrequencySlot[object] { return parameterObject }
                guard let context else { throw JSError.host("OscillatorNode realm closed") }
                let parameterObject = context.makeHostObject(prototype: parameter)
                parameterObject.hostState = node.frequency
                oscillatorFrequencySlot[object] = .object(parameterObject)
                return .object(parameterObject)
            }
            interface.method("connect", length: 1) { receiver, arguments in
                guard case .object(let object) = receiver,
                    let node = object.hostState as? ScriptWebAudioOscillatorNode,
                    case .object(let target) = arguments.first,
                    let destinationNode = target.hostState as? ScriptWebAudioDestinationNode
                else {
                    throw JSError.type("OscillatorNode connect requires a MediaStreamAudioDestinationNode")
                }
                guard case .object(let from)? = ownerContextSlot[object],
                    case .object(let to)? = ownerContextSlot[target], from === to
                else {
                    throw JSHostException("InvalidAccessError", "Audio nodes belong to different contexts")
                }
                node.oscillator.connect(to: destinationNode.source)
                return .object(target)
            }
            interface.method("start", length: 0) { receiver, _ in
                guard case .object(let object) = receiver,
                    let node = object.hostState as? ScriptWebAudioOscillatorNode
                else { throw JSError.type("OscillatorNode start requires an OscillatorNode receiver") }
                try node.oscillator.start()
                return .undefined
            }
            interface.method("stop", length: 0) { receiver, _ in
                guard case .object(let object) = receiver,
                    let node = object.hostState as? ScriptWebAudioOscillatorNode
                else { throw JSError.type("OscillatorNode stop requires an OscillatorNode receiver") }
                try node.oscillator.stop()
                return .undefined
            }
        }

        let audioContext = context.installHostInterface("AudioContext", length: 0) { object, _ in
            object.hostState = ScriptWebAudioContext()
        }
        audioContext.getter("sampleRate") { receiver in
            _ = try requireAudioContext(receiver)
            return .number(Double(ScriptWebAudioContext.sampleRate))
        }
        audioContext.getter("state") { receiver in .string(try requireAudioContext(receiver).currentState) }
        audioContext.method("createMediaStreamDestination", length: 0) {
            [weak bridge, weak context] receiver, _ in
            guard let bridge, let context else { throw JSError.host("AudioContext realm closed") }
            let audioContext = try requireAudioContext(receiver)
            guard audioContext.currentState != "closed" else {
                throw JSHostException("InvalidStateError", "AudioContext is closed")
            }
            let source = audioContext.makeDestination()
            let stream = try ScriptMedia.makeLocalStream(kind: .audio, source: source, in: bridge)
            let object = context.makeHostObject(prototype: destination)
            object.hostState = ScriptWebAudioDestinationNode(source: source)
            destinationStreamSlot[object] = .object(stream)
            if case .object(let owner) = receiver { ownerContextSlot[object] = .object(owner) }
            return .object(object)
        }
        audioContext.method("createOscillator", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("AudioContext realm closed") }
            let state = try requireAudioContext(receiver)
            guard state.currentState != "closed" else {
                throw JSHostException("InvalidStateError", "AudioContext is closed")
            }
            let object = context.makeHostObject(prototype: oscillator)
            object.hostState = ScriptWebAudioOscillatorNode(.init(context: state))
            if case .object(let owner) = receiver { ownerContextSlot[object] = .object(owner) }
            return .object(object)
        }
        audioContext.method("close", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("AudioContext realm closed") }
            let audioContext = try requireAudioContext(receiver)
            audioContext.close()
            let promise = try context.makePromise()
            try context.resolve(promise, with: .undefined)
            return promise.value
        }
    }
}

private func requireAudioContext(_ receiver: JSValue) throws -> ScriptWebAudioContext {
    guard case .object(let object) = receiver, let context = object.hostState as? ScriptWebAudioContext else {
        throw JSError.type("AudioContext operation requires an AudioContext receiver")
    }
    return context
}
