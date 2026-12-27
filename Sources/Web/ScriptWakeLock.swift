import DOM
import JavaScript
import Networking

/// W3C Screen Wake Lock API (`WakeLock`, `WakeLockSentinel`, and
/// `Navigator.prototype.wakeLock`). Exposed only in secure Window contexts.
final class ScriptWakeLock: JSReferenceHolder {
    private final class SentinelState: ScriptEventTarget {
        let type: String
        var released = false
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners
        weak var wakeLock: ScriptWakeLock?

        init(type: String, events: EventInterfaces, wakeLock: ScriptWakeLock) {
            self.type = type
            self.listeners = events.listeners.forSingleTarget()
            self.wakeLock = wakeLock
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
        }

        static func require(_ receiver: JSValue) throws -> (JSObject, SentinelState) {
            guard case .object(let object) = receiver,
                let state = object.hostState as? SentinelState
            else {
                throw JSError.type("Illegal invocation: expected a WakeLockSentinel receiver")
            }
            return (object, state)
        }
    }

    private weak var bridge: ScriptBridge?
    private weak var context: JSContext?
    private weak var events: EventInterfaces?
    private weak var timers: ScriptTimers?
    private weak var wakeLockObject: JSObject?
    private weak var sentinelPrototype: JSObject?
    private var activeSentinels: [JSObject] = []
    private var isClosed = false

    private init(bridge: ScriptBridge) {
        self.bridge = bridge
        self.context = bridge.context
        self.events = bridge.events
        self.timers = bridge.timers
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        activeSentinels.claimStorage()
        for sentinel in activeSentinels {
            graph.visit(record: sentinel)
        }
    }

    private func requireWakeLock(_ receiver: JSValue) throws {
        guard case .object(let object) = receiver, object === wakeLockObject else {
            throw JSError.type("Illegal invocation: expected a WakeLock receiver")
        }
    }

    private func requestScreenLock(in context: JSContext) throws -> JSObject {
        guard !isClosed, let bridge, !bridge.isClosed,
            bridge.windowDocument.window.active === bridge.windowDocument
        else {
            throw JSHostException("NotAllowedError", "Document is not fully active")
        }
        if ClientHintPolicy.features.contains("screen-wake-lock"),
            bridge.policy.network?.clientHints.policy?.allowsFeature("screen-wake-lock") == false
        {
            throw JSHostException(
                "NotAllowedError",
                "Screen Wake Lock blocked by Permissions Policy"
            )
        }
        guard !bridge.documentHidden else {
            throw JSHostException("NotAllowedError", "The requesting page is not visible")
        }
        guard let events, let sentinelPrototype else {
            throw JSHostException("NotAllowedError", "Document is not fully active")
        }
        let sentinel = context.makeHostObject(prototype: sentinelPrototype)
        sentinel.hostState = SentinelState(type: "screen", events: events, wakeLock: self)
        activeSentinels.append(sentinel)
        return sentinel
    }

    private func releaseSentinel(_ object: JSObject, state: SentinelState) {
        guard !state.released else { return }
        state.released = true
        activeSentinels.removeAll { $0 === object }
        guard !isClosed, let timers, let owner = wakeLockObject else { return }
        timers.queueTask(for: owner) { [weak self] _ in
            guard let self, !self.isClosed, let events = self.events else { return }
            do {
                try events.dispatch(DOMEvent(type: "release"), on: object)
            } catch {
                self.bridge?.reportException(error)
            }
        }
    }

    func documentDidBecomeHidden() {
        let sentinels = activeSentinels
        for object in sentinels {
            if let state = object.hostState as? SentinelState {
                releaseSentinel(object, state: state)
            }
        }
    }

    func close() {
        isClosed = true
        for object in activeSentinels {
            if let state = object.hostState as? SentinelState {
                state.released = true
                state.listeners.removeAll()
            }
        }
        activeSentinels.removeAll()
    }

    static func installInterfaces(in bridge: ScriptBridge) -> (ScriptWakeLock, JSObject) {
        let context = bridge.context
        let wakeLock = ScriptWakeLock(bridge: bridge)

        let sentinelPrototype = context.installHostInterface(
            "WakeLockSentinel",
            inheriting: bridge.events.targetPrototype
        ) { interface in
            interface.getter("released") { .boolean(try SentinelState.require($0).1.released) }
            interface.getter("type") { .string(try SentinelState.require($0).1.type) }
            interface.accessor(
                "onrelease",
                get: { receiver in
                    let (_, state) = try SentinelState.require(receiver)
                    return state.listeners.handler("release", on: state.target)
                },
                set: { receiver, value in
                    let (_, state) = try SentinelState.require(receiver)
                    state.listeners.setHandler("release", on: state.target, to: value)
                }
            )
            interface.method("release", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        let (object, state) = try SentinelState.require(receiver)
                        state.wakeLock?.releaseSentinel(object, state: state)
                        try context.resolve(promise, with: .undefined)
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(promise, because: error)
                        }
                    }
                }
                return promise.value
            }
        }
        wakeLock.sentinelPrototype = sentinelPrototype

        let wakeLockPrototype = context.installHostInterface("WakeLock") { interface in
            interface.method("request", length: 0) { [weak wakeLock, weak context] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        guard let wakeLock else {
                            throw JSError.type("Illegal invocation: expected a WakeLock receiver")
                        }
                        try wakeLock.requireWakeLock(receiver)
                        let rawType = arguments.first ?? .undefined
                        let type: String
                        if case .undefined = rawType {
                            type = "screen"
                        } else {
                            type = try context.string(rawType)
                        }
                        guard type == "screen" else {
                            throw JSError.type(
                                "Failed to execute 'request' on 'WakeLock': The provided value '\(type)' is not a valid enum value of type WakeLockType."
                            )
                        }
                        let sentinel = try wakeLock.requestScreenLock(in: context)
                        try context.resolve(promise, with: .object(sentinel))
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(promise, because: error)
                        }
                    }
                }
                return promise.value
            }
        }

        let wakeLockObject = context.makeHostObject(prototype: wakeLockPrototype)
        wakeLockObject.hostState = wakeLock
        wakeLock.wakeLockObject = wakeLockObject
        return (wakeLock, wakeLockObject)
    }

    static func install(on navigator: Navigator.Installed, in bridge: ScriptBridge) -> ScriptWakeLock {
        let (wakeLock, wakeLockObject) = installInterfaces(in: bridge)
        JSHostSlot("wakeLock")[navigator.object] = .object(wakeLockObject)
        navigator.defineGetter("wakeLock") { [weak wakeLockObject] in
            wakeLockObject.map(JSValue.object) ?? .undefined
        }
        return wakeLock
    }
}
