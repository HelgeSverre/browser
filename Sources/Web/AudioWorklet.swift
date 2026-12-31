import Foundation
import JavaScript
import Networking
import Synchronization

/// One worklet global per BaseAudioContext. Module fetches can suspend, but
/// evaluation, construction and render callbacks enter its realm serially.
/// The page shares only structured clones and entangled queues with this realm.
final class AudioWorkletScope: @unchecked Sendable {
    private let lock = NSLock()
    // The audio thread polls this from JS and from Wasm backedges. Keep the
    // flag independent of the realm so polling needs no weak object loads.
    private final class StopFlag: Sendable {
        let value = Atomic(false)
        var isSet: Bool { value.load(ordering: .relaxed) }
    }
    private let stop = StopFlag()
    private let context: JSContext
    private let events: EventInterfaces
    private let modules: ModuleMap
    private let console: PageConsole
    private let webAssembly: LazyWebAssembly
    // The graph holds only an identity. JS objects stay in the realm and are
    // released on close even if script keeps the context and nodes alive.
    fileprivate final class Identity: Sendable {}
    private let processors = NSMapTable<Identity, JSObject>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private let sampleRate: Double
    private var constructors: [String: JSObject] = [:]
    private var constructing: PortQueue?
    private var frame = 0
    private static let port = JSHostSlot("processor port")

    init(sampleRate: Double, console: PageConsole, policy: ScriptPolicy) throws {
        self.sampleRate = sampleRate
        let context = JSContext(limits: .init(), redactThrownValues: true)
        self.context = context
        self.console = console
        let interrupted: @Sendable () -> Bool = { [stop] in stop.isSet }
        context.setInterruptionCheck(interrupted)
        webAssembly = LazyWebAssembly(
            in: context,
            allowsCompilation: policy.allowsWebAssemblyCompilation,
            interruptionCheck: interrupted
        )
        modules = ModuleMap(context: context)
        events = EventInterfaces(context: context, clock: PerformanceClock(), isWindow: false)
        try console.install(in: context)
        _ = DOMException.install(in: context)
        _ = events.ports
        context.globalObject.defineThrowingAccessor("sampleRate", getter: { .number(sampleRate) })
        context.globalObject.defineThrowingAccessor(
            "currentFrame",
            getter: { [weak self] in .number(Double(self?.frame ?? 0)) }
        )
        context.globalObject.defineThrowingAccessor(
            "currentTime",
            getter: { [weak self] in .number(Double(self?.frame ?? 0) / sampleRate) }
        )
        let processor = context.installHostInterface("AudioWorkletProcessor", length: 0) {
            [weak self] object, _ in
            guard let self, let queue = constructing else { throw JSError.type("Illegal constructor") }
            constructing = nil
            Self.port[object] = .object(events.ports.adopt(queue))
        }
        processor.getter("port") { receiver in
            guard case .object(let object) = receiver, let port = Self.port[object] else {
                throw JSError.type("Expected an AudioWorkletProcessor")
            }
            return port
        }
        context.setHostFunction("registerProcessor") { [weak self] arguments in
            guard let self else { throw JSError.host("Worklet closed") }
            let name = try self.context.string(try arguments.required(0))
            guard !name.isEmpty, self.constructors[name] == nil else {
                throw JSHostException("NotSupportedError", "Expected a new, nonempty processor name")
            }
            guard case .object(let constructor) = try arguments.required(1),
                self.context.isConstructor(constructor),
                case .object = try self.context.property("prototype", of: .object(constructor))
            else { throw JSError.type("Expected a processor constructor with a prototype") }
            self.constructors[name] = constructor
            return .undefined
        }
    }

    func close() {
        guard !stop.value.exchange(true, ordering: .relaxed) else { return }
        lock.withLock {
            events.ports.close()
            constructors.removeAll()
            processors.removeAllObjects()
            webAssembly.host = nil
            context.invalidate()
        }
    }

    deinit { close() }

    func load(_ url: URL, credentials: ScriptCredentials, resources: Resources, policy: ScriptPolicy)
        async throws
    {
        let parent = ModuleMap.Referrer(
            base: resources.base,
            credentials: credentials,
            policy: policy.referrerPolicy,
            options: .default
        )
        let graph = ModuleMap.Graph(url.absoluteString, from: parent)
        var reply: ModuleMap.Reply?
        while true {
            try Task.checkCancellation()
            let request = try lock.withLock { () throws -> ModuleMap.Request? in
                guard !stop.isSet else { throw CancellationError() }
                if let next = try modules.advance(graph, with: reply) { return next }
                try evaluate(graph.entry)
                return nil
            }
            guard let request else { return }
            let response: Response
            if request.url.hasScheme(.blob) {
                guard let blob = policy.blobURLs.resolve(request.url.absoluteString),
                    let local = blob.response(url: request.url, range: nil),
                    policy.allowsResolvedBlobScript(
                        local,
                        options: request.referrer.options,
                        moduleType: request.type
                    )
                else { throw BrowserSessionError.policyRejected }
                response = local
            } else {
                response = try await resources.fetchModule(request, policy: policy)
            }
            reply = ModuleMap.Reply(request: request, response: .success(response))
        }
    }

    private func evaluate(_ entry: JSModuleKey) throws {
        let promise = try context.makePromise()
        var failure: (any Error)?
        try context.observeNativePromise(promise.value) { [weak context] result in
            guard case .failure(let error) = result, let context else { return }
            let reason = try context.rejectionValue(for: error)
            let name = try context.string(context.property("name", of: reason))
            let message = try context.string(context.property("message", of: reason))
            switch name {
            case "TypeError": failure = JSError.type(message)
            case "SyntaxError": failure = JSError.syntax(message)
            default: failure = JSHostException(name, message)
            }
        }
        try modules.moduleGraph().evaluate(entry, resolving: promise)
        try context.performMicrotaskCheckpoint()
        if let failure { throw failure }
    }

    func makeProcessor(
        _ name: String,
        options: JSStructuredClone,
        port: PortQueue,
        outputs: Int,
        channels: [Int]?,
        failed: @escaping @Sendable () -> Void
    ) throws -> AudioWorkletProcessor {
        try lock.withLock {
            guard let constructor = constructors[name], !stop.isSet else {
                throw JSHostException("InvalidStateError", "No processor registered for this name")
            }
            constructing = port
            defer { constructing = nil }
            let argument = try context.reconstructStructuredClone(options)
            let instance = try context.construct(constructor, arguments: [argument])
            guard case .object(let object) = instance, Self.port[object] != nil else {
                throw JSError.type("Expected an AudioWorkletProcessor instance")
            }
            let identity = Identity()
            processors.setObject(object, forKey: identity)
            try context.performMicrotaskCheckpoint()
            observeMessages()
            return AudioWorkletProcessor(
                scope: self,
                identity: identity,
                outputs: outputs,
                channels: channels,
                failed: failed
            )
        }
    }

    /// A processor can request its initialization data before there is a
    /// graph to render. Wake the realm on an empty-to-nonempty transition.
    /// Rendering uses the same lock and can drain the queue first.
    private func observeMessages() {
        events.ports.observe { [weak self] in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                lock.withLock {
                    guard !stop.isSet else { return }
                    do {
                        try deliverMessages()
                    } catch {
                        console.append(.error, .exception, String(describing: error))
                    }
                }
            }
        }
    }

    private func deliverMessages() throws {
        while !stop.isSet, try events.ports.deliverNext() {
            try context.performMicrotaskCheckpoint()
        }
    }

    private func array(_ samples: ArraySlice<Float>) throws -> JSValue {
        let bytes = samples.withUnsafeBytes { Array($0) }
        return try context.makeBufferView(
            .typedArray(.float32),
            bytes: bytes,
            byteOffset: 0,
            byteLength: bytes.count
        )
    }

    fileprivate func process(_ effect: inout AudioWorkletProcessor, inputs: [AudioBus], frame: Int) throws
        -> [AudioBus]
    {
        try lock.withLock {
            guard !stop.isSet,
                let instance = processors.object(forKey: effect.identity)
            else { return [] }
            self.frame = frame
            try deliverMessages()
            let input = try context.makeArray(
                inputs.map { bus in
                    try context.makeArray(
                        bus.isActive ? (0..<bus.channelCount).map { try array(bus.channel($0)) } : []
                    )
                }
            )
            let width = inputs.count == 1 && effect.outputs == 1 ? inputs[0].channelCount : 1
            let buffers = try (0..<effect.outputs).map { index in
                try (0..<(effect.channels?[index] ?? width)).map { _ in try array(AudioBus.silence.channel(0))
                }
            }
            let output = try context.makeArray(buffers.map { try context.makeArray($0) })
            let result = try context.invokeMethod(
                "process",
                on: .object(instance),
                arguments: [input, output, .object(try context.makeObject())]
            )
            effect.active = result.isTruthy
            try context.performMicrotaskCheckpoint()
            return try buffers.map { channels in
                var bus = AudioBus(channelCount: channels.count)
                for (index, channel) in channels.enumerated() {
                    let bytes = try context.bufferView(channel).copiedBytes()
                    guard bytes.count == AudioGraph.quantum * MemoryLayout<Float>.size else { continue }
                    bus.samples.withUnsafeMutableBytes { destination in
                        let offset = index * bytes.count
                        UnsafeMutableRawBufferPointer(rebasing: destination[offset..<(offset + bytes.count)])
                            .copyBytes(from: bytes)
                    }
                }
                return bus
            }
        }
    }
}

/// Only the render graph touches the processor between quanta. A false
/// return ends autonomous processing, but active inputs still drive it.
struct AudioWorkletProcessor: Sendable {
    private let scope: AudioWorkletScope
    fileprivate let identity: AudioWorkletScope.Identity
    fileprivate let outputs: Int
    fileprivate let channels: [Int]?
    private let failed: @Sendable () -> Void
    fileprivate var active = true
    private var errored = false
    private(set) var buses: [AudioBus] = []

    fileprivate init(
        scope: AudioWorkletScope,
        identity: AudioWorkletScope.Identity,
        outputs: Int,
        channels: [Int]?,
        failed: @escaping @Sendable () -> Void
    ) {
        self.scope = scope
        self.identity = identity
        self.outputs = outputs
        self.channels = channels
        self.failed = failed
    }

    var isRinging: Bool { active && !errored }

    mutating func process(_ inputs: [AudioBus], frame: Int) -> AudioBus {
        guard !errored, active || inputs.contains(where: \.isActive) else {
            buses = []
            return .silence
        }
        do {
            let scope = self.scope
            let result = try scope.process(&self, inputs: inputs, frame: frame)
            buses = result
            return buses.first ?? .silence
        } catch {
            buses = []
            errored = true
            failed()
            return .silence
        }
    }
}
