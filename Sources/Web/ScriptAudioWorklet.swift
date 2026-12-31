import DOM
import Foundation
import JavaScript
import Networking

/// Document-side owner of an isolated rendering global.
final class ScriptAudioWorklet {
    weak var owner: ScriptAudioContextState?
    let scope: AudioWorkletScope
    var lastLoad: Task<Void, Never>?
    private struct WeakNode { weak var object: JSObject? }
    private var processors: [UUID: WeakNode] = [:]

    init(_ owner: ScriptAudioContextState, in bridge: ScriptBridge) throws {
        self.owner = owner
        scope = try AudioWorkletScope(
            sampleRate: owner.graph.sampleRate,
            console: PageConsole(parent: bridge.frames?.page?.console),
            policy: bridge.policy
        )
    }

    func close() {
        lastLoad?.cancel()
        scope.close()
        processors.removeAll()
    }

    deinit { close() }

    func takeFailedProcessor(_ id: UUID) -> JSObject? {
        processors.removeValue(forKey: id)?.object
    }

    static func install(in bridge: ScriptBridge, on base: JSHostInterface) {
        guard bridge.policy.isSecureContext else { return }
        let context = bridge.context
        let parent = context.installHostInterface("Worklet") { interface in
            interface.method("addModule", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge, case .object(let object) = receiver,
                    let worklet = object.hostState as? ScriptAudioWorklet,
                    let owner = worklet.owner
                else { throw JSError.type("Expected an AudioWorklet") }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    let address = try context.string(try arguments.required(0))
                    let options = try ScriptAudioOptions(arguments.optional(1), in: context)
                    let credentials =
                        try options.enumeration("credentials", ScriptCredentials.self) ?? .sameOrigin
                    let base =
                        bridge.documentBaseURL.flatMap { URL(string: $0.href) } ?? bridge.policy.documentURL
                    guard let url = Resources.resolve(address, relativeTo: base) else {
                        throw JSHostException("SyntaxError", "Invalid module URL")
                    }
                    guard let session = bridge.frames?.session else {
                        throw JSHostException("InvalidStateError", "The document has no session")
                    }
                    let resources = Resources(
                        base: bridge.policy.documentURL,
                        session: session,
                        network: bridge.policy.network
                    )
                    bridge.webAudio.loadModule(
                        url,
                        credentials: credentials,
                        resources: resources,
                        policy: bridge.policy,
                        worklet: worklet,
                        owner: owner,
                        promise: promise
                    )
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }
        let prototype = context.installHostInterface("AudioWorklet", inheriting: parent)
        base.getter("audioWorklet") { [weak bridge] receiver in
            guard let bridge, case .object(let object) = receiver,
                let state = object.hostState as? ScriptAudioContextState
            else { throw JSError.type("Expected a BaseAudioContext") }
            if let cached = state.worklet { return .object(cached) }
            let worklet = bridge.context.makeHostObject(prototype: prototype)
            worklet.hostState = try ScriptAudioWorklet(state, in: bridge)
            state.worklet = worklet
            return .object(worklet)
        }
    }

    static func installNode(in bridge: ScriptBridge, inheriting parent: JSObject, nodes: ScriptAudioNodes) {
        guard bridge.policy.isSecureContext else { return }
        let node = bridge.context.installHostInterface("AudioWorkletNode", length: 2, inheriting: parent) {
            [weak bridge, nodes] object, arguments in
            guard let bridge,
                case .object(let owner) = try arguments.required(0),
                let audio = owner.hostState as? ScriptAudioContextState
            else { throw JSError.type("Expected a BaseAudioContext") }
            let name = try bridge.context.string(try arguments.required(1))
            guard let worklet = audio.worklet?.hostState as? ScriptAudioWorklet else {
                throw JSHostException("InvalidStateError", "No processor registered for this name")
            }
            let options = try ScriptAudioOptions(arguments.optional(2), in: bridge.context)
            let inputs = try options.unsignedLong("numberOfInputs") ?? 1
            let outputs = try options.unsignedLong("numberOfOutputs") ?? 1
            guard inputs != 0 || outputs != 0 else {
                throw JSHostException("NotSupportedError", "A worklet needs an input or an output")
            }
            let channels = try options.member("outputChannelCount").map {
                try bridge.context.iterate($0).map(bridge.context.audioUnsignedLong)
            }
            if let channels {
                guard channels.count == outputs else {
                    throw JSHostException("IndexSizeError", "Expected a channel count per output")
                }
                guard channels.allSatisfy({ (1...ScriptAudioBuffer.maximumChannelCount).contains($0) }) else {
                    throw JSHostException("NotSupportedError", "Unsupported audio channel count")
                }
            }
            try ScriptAudioBuffer.requireMemory(channelCount: inputs + outputs, length: AudioGraph.quantum)
            let config = try bridge.context.makeObject()
            config["numberOfInputs"] = .number(Double(inputs))
            config["numberOfOutputs"] = .number(Double(outputs))
            for key in ["processorOptions", "parameterData", "outputChannelCount"] {
                if let value = try options.member(key) { config[key] = value }
            }
            let clone: JSStructuredClone
            do { clone = try bridge.context.serializeStructuredClone(.object(config)) } catch {
                throw JSHostException("DataCloneError", "Cannot clone processor options")
            }
            let local = PortQueue(receivesAudioQuanta: true)
            let remote = PortQueue()
            local.entangle(with: remote)
            let id = UUID()
            let effect = try worklet.scope.makeProcessor(
                name,
                options: clone,
                port: remote,
                outputs: outputs,
                channels: channels,
                failed: bridge.webAudio.processorFailure(id, owner: audio)
            )
            let handle = ScriptAudioNode(.worklet(effect), in: audio.graph, inputs: inputs)
            let state = ScriptAudioNodeState(
                .worklet,
                node: handle,
                context: owner,
                inputs: inputs,
                outputs: outputs,
                events: bridge.events
            )
            try nodes.apply(options, to: state, in: bridge.context)
            state.attachment = bridge.events.ports.adopt(local)
            object.hostState = state
            worklet.processors = worklet.processors.filter { $0.value.object != nil }
            worklet.processors[id] = WeakNode(object: object)
        }
        node.getter("port") { receiver in
            try ScriptAudioNodeState.require(receiver, where: { $0 == .worklet }).state.attachment.map(
                JSValue.object
            ) ?? .undefined
        }
        node.accessor(
            "onprocessorerror",
            get: { receiver in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .worklet }).state
                return state.listeners.handler("processorerror", on: state.target)
            },
            set: { receiver, value in
                let state = try ScriptAudioNodeState.require(receiver, where: { $0 == .worklet }).state
                state.listeners.setHandler("processorerror", on: state.target, to: value)
            }
        )
    }
}
