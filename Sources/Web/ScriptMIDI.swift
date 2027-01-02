import DOM
import Foundation
import JavaScript

/// Permission requests and device replies run on the requesting document's executor.
final class ScriptMIDI: ScriptMediaRequestQueue {
    struct Options {
        let software: Bool
        let sysex: Bool

        init(_ value: JSValue, in context: JSContext) throws {
            switch value {
            case .undefined, .null:
                software = false
                sysex = false
            case .object:
                software = try context.property("software", of: value).isTruthy
                sysex = try context.property("sysex", of: value).isTruthy
            default: throw JSError.type("Expected a MIDIOptions dictionary")
            }
        }
    }

    var devices: (any MIDIDeviceProvider)?
    private(set) weak var bridge: ScriptBridge?
    private(set) var interfaces: Interfaces?
    private var observing = false
    private var requests: [UUID: JSHostPromise] = [:]
    private let accesses = WeakObjectSet<Access>()
    /// Discovery, listeners and pending operations can outlive the last script reference.
    private var active: [ObjectIdentifier: JSObject] = [:]
    private var wake: @Sendable () -> Void = {}

    func retain(_ object: JSObject, while needed: Bool) {
        active[ObjectIdentifier(object)] = needed ? object : nil
    }

    func install(on navigator: Navigator.Installed, in bridge: ScriptBridge) {
        self.bridge = bridge
        let context = bridge.context
        context.defineLazyGlobals(schema: LazyWebAPIs.midi) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            ensureInterfaces(in: bridge)
        }
        navigator.interface.method("requestMIDIAccess", length: 0) {
            [weak self, weak context, weak navigator = navigator.object] receiver, arguments in
            guard let context else { throw JSError.host("Context closed") }
            return try Self.promise(in: context) { promise in
                guard case .object(let object) = receiver, object === navigator else {
                    throw JSError.type("Expected a Navigator receiver")
                }
                let options = try Options(arguments.first ?? .undefined, in: context)
                guard let self, let bridge = self.bridge, !bridge.isClosed else { throw Self.aborted }
                self.ensureInterfaces(in: bridge)
                self.request(options, promise: promise, in: bridge)
            }
        }
    }

    private func ensureInterfaces(in bridge: ScriptBridge) {
        if interfaces == nil { interfaces = Interfaces(in: bridge) }
    }

    static var aborted: JSHostException { JSHostException("AbortError", "The document was replaced") }
    static var denied: JSHostException { JSHostException("NotAllowedError", "MIDI access denied") }

    /// Web IDL promise methods reject even for receiver and argument conversion errors.
    static func promise(in context: JSContext, _ body: (JSHostPromise) throws -> Void) throws -> JSValue {
        let promise = try context.makePromise()
        try context.withExceptionCapture { take in
            do {
                try body(promise)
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

    private func request(_ options: Options, promise: JSHostPromise, in bridge: ScriptBridge) {
        let gate = bridge.permissionGate
        if !observing {
            observing = true
            gate.onStateChange { [weak self] in self?.recheckPermissions() }
        }
        let id = UUID()
        requests[id] = promise
        let decide: (ScriptPermissionState) -> Void = { [weak self, weak bridge] answer in
            guard let self, let bridge else { return }
            bridge.timers.queueTask(for: self) { [weak self] context in
                guard let self, let promise = self.requests.removeValue(forKey: id) else { return }
                guard let bridge = self.bridge, self.isCurrent, let interfaces = self.interfaces else {
                    return try context.reject(promise, because: Self.aborted)
                }
                guard answer == .granted, self.allowed(options) else {
                    return try context.reject(promise, because: Self.denied)
                }
                let object = context.makeHostObject(prototype: interfaces.access)
                let access = Access(
                    options: options,
                    midi: self,
                    promise: promise,
                    object: object,
                    interfaces: interfaces,
                    bridge: bridge
                )
                object.hostState = access
                self.accesses.add(access)
                try access.start(wake: self.wake)
            }
        }
        let state = gate.resolve("midi", sysex: options.sysex, whenAsked: decide)
        if state != .prompt { decide(state ?? .denied) }
    }

    var isCurrent: Bool {
        guard let bridge else { return false }
        return !bridge.isClosed && bridge.windowDocument.window.active === bridge.windowDocument
    }

    func allowed(_ options: Options) -> Bool {
        bridge?.permissionGate.state(for: "midi", sysex: options.sysex) == .granted
            && (!options.software || devices?.allowsSoftwareSynthesizers != false)
    }

    private func recheckPermissions() -> ScriptPermissionGate.Notify? {
        let notifications = accesses.allObjects.compactMap { access -> ScriptPermissionGate.Notify? in
            guard !access.ended, !allowed(access.options) else { return nil }
            return access.invalidate(revoked: true)
        }
        guard !notifications.isEmpty else { return nil }
        return { for notify in notifications { notify() } }
    }

    var hasActiveSessions: Bool {
        observing && accesses.allObjects.contains { $0.client != nil }
    }

    var nextDeadline: ContinuousClock.Instant? {
        guard observing else { return nil }
        return accesses.allObjects.compactMap { $0.client?.nextDeadline }.min()
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        self.wake = wake
        guard observing else { return }
        for access in accesses.allObjects { access.client?.observe(wake) }
    }

    func deliver(before deadline: ContinuousClock.Instant?) {
        for access in accesses.allObjects {
            guard let event = access.client?.take(before: deadline) else { continue }
            guard isCurrent, allowed(access.options) else {
                return access.end(revoked: isCurrent)
            }
            do { try access.receive(event) } catch { bridge?.reportException(error) }
            return
        }
    }

    func cancelAll() {
        if let context = bridge?.context {
            for promise in requests.values { try? context.reject(promise, because: Self.aborted) }
        }
        requests.removeAll()
        for access in accesses.allObjects { access.end(revoked: false) }
        accesses.removeAllObjects()
        active.removeAll()
        wake = {}
        interfaces = nil
        bridge = nil
    }
}
