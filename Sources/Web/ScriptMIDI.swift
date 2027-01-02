import DOM
import Foundation
import JavaScript

/// Windows authorize requests. Device replies follow the current owner's executor.
final class ScriptMIDI: ScriptMediaRequestQueue {
    struct Realm {
        let events: EventInterfaces
        let timers: ScriptTimers
        var context: JSContext { events.context }
    }
    private(set) var realm: Realm?
    private(set) var scope = UUID()
    let issued = WeakObjectSet<Grant>()

    struct Options: Sendable {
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
        install(events: bridge.events, timers: bridge.timers)
        navigator.interface.method("requestMIDIAccess", length: 0) {
            [weak self, weak context, weak navigator = navigator.object] receiver, arguments in
            guard let context else { throw JSError.host("Context closed") }
            return try Self.promise(in: context) { promise in
                guard case .object(let object) = receiver, object === navigator else {
                    throw JSError.type("Expected a Navigator receiver")
                }
                let options = try Options(arguments.first ?? .undefined, in: context)
                guard let self, let bridge = self.bridge, !bridge.isClosed else { throw Self.aborted }
                self.ensureInterfaces()
                self.request(options, promise: promise, in: bridge)
            }
        }
    }

    func install(events: EventInterfaces, timers: ScriptTimers, scope: UUID = UUID()) {
        self.scope = scope
        realm = Realm(events: events, timers: timers)
        events.ports.midi = self
        events.context.defineLazyGlobals(schema: LazyWebAPIs.midi) { [weak self] _ in self?.ensureInterfaces()
        }
    }

    private func ensureInterfaces() {
        if interfaces == nil, let realm { interfaces = Interfaces(in: realm) }
    }

    func receive(_ transfer: Transfer) throws -> JSObject {
        ensureInterfaces()
        guard let realm, let interfaces, isCurrent else { throw JSStructuredCloneError.unsupportedValue }
        let contents = try transfer.take(in: scope)
        guard bridge == nil || allowed(contents.grant.options) else {
            throw JSStructuredCloneError.unsupportedValue
        }
        let object = realm.context.makeHostObject(prototype: interfaces.access)
        let access = Access(
            options: contents.grant.options,
            midi: self,
            promise: nil,
            object: object,
            interfaces: interfaces,
            realm: realm
        )
        object.hostState = access
        accesses.add(access)
        access.restore(contents, realm: realm, interfaces: interfaces)
        contents.grant.observe(wake)
        return object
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
                guard let realm = self.realm, self.isCurrent, let interfaces = self.interfaces else {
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
                    realm: realm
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
        guard let bridge else { return realm != nil }
        return !bridge.isClosed && bridge.windowDocument.window.active === bridge.windowDocument
    }

    func allowed(_ options: Options) -> Bool {
        bridge?.permissionGate.state(for: "midi", sysex: options.sysex) == .granted
            && (!options.software || devices?.allowsSoftwareSynthesizers != false)
    }

    private func recheckPermissions() -> ScriptPermissionGate.Notify? {
        for grant in issued.allObjects where !allowed(grant.options) { grant.revoke() }
        let notifications = accesses.allObjects.compactMap { access -> ScriptPermissionGate.Notify? in
            guard !access.ended, !access.allowed else { return nil }
            return access.invalidate(revoked: true)
        }
        guard !notifications.isEmpty else { return nil }
        return { for notify in notifications { notify() } }
    }

    var hasActiveSessions: Bool {
        accesses.allObjects.contains { $0.client != nil }
    }

    var nextDeadline: ContinuousClock.Instant? {
        accesses.allObjects.compactMap { $0.grant?.revoked ?? $0.remainder?.ready ?? $0.client?.nextDeadline }
            .min()
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        self.wake = wake
        for access in accesses.allObjects { access.grant?.observe(wake) }
    }

    func deliver(before deadline: ContinuousClock.Instant?) {
        for access in accesses.allObjects {
            if access.grant?.revoked != nil { return access.end(revoked: true) }
            guard let event = access.take(before: deadline) else { continue }
            guard isCurrent, access.allowed else {
                return access.end(revoked: isCurrent)
            }
            do { try access.receive(event) } catch { realm?.events.reportException(error) }
            return
        }
    }

    func cancelAll() {
        if let context = bridge?.context {
            for promise in requests.values { try? context.reject(promise, because: Self.aborted) }
        }
        requests.removeAll()
        for grant in issued.allObjects { grant.revoke() }
        issued.removeAllObjects()
        for access in accesses.allObjects { access.end(revoked: false) }
        accesses.removeAllObjects()
        active.removeAll()
        wake = {}
        interfaces = nil
        realm = nil
        bridge = nil
    }
}
