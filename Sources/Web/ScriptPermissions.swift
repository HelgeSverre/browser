import DOM
import JavaScript

/// W3C Permissions API (`Permissions` and `PermissionStatus`).
/// Exposed in both Window and DedicatedWorker realms.
enum ScriptPermissions {
    private static let supportedStates: [String: String] = [
        "geolocation": "prompt",
        "notifications": "prompt",
        "push": "denied",
        "midi": "prompt",
        "camera": "denied",
        "microphone": "denied",
        "background-fetch": "denied",
        "background-sync": "denied",
        "persistent-storage": "prompt",
        "ambient-light-sensor": "denied",
        "accelerometer": "denied",
        "gyroscope": "denied",
        "magnetometer": "denied",
        "screen-wake-lock": "granted",
        "nfc": "denied",
        "display-capture": "denied",
        "clipboard-read": "prompt",
        "clipboard-write": "prompt",
        "storage-access": "prompt",
        "window-management": "denied",
        "local-fonts": "denied",
    ]

    /// Capabilities whose state the host permission provider answers in a Window.
    private static let hostAnswered: Set<String> = ["geolocation", "notifications", "clipboard-read", "midi"]

    private struct Descriptor {
        let name: String
        let sysex: Bool

        init(_ value: JSValue, in context: JSContext) throws {
            func permissionName() throws -> String {
                let raw = try context.property("name", of: value)
                if case .undefined = raw { throw JSError.type("PermissionDescriptor.name is required") }
                let name = try context.string(raw)
                guard supportedStates[name] != nil else {
                    throw JSError.type("'\(name)' is not a valid value for enumeration PermissionName")
                }
                return name
            }

            let root = try permissionName()
            if root == "midi" {
                // Permissions.query converts the original object again as a MidiPermissionDescriptor.
                name = try permissionName()
                sysex = try context.property("sysex", of: value).isTruthy
            } else {
                name = root
                sysex = false
            }
            if name == "push" {
                let visible = try context.property("userVisibleOnly", of: value)
                if case .undefined = visible { return }
                guard visible.isTruthy else {
                    throw JSError.type("Push permission requires userVisibleOnly to be true")
                }
            }
        }
    }

    private final class StatusState: ScriptEventTarget {
        let descriptor: Descriptor
        var state: String
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners

        init(descriptor: Descriptor, state: String, events: EventInterfaces) {
            self.descriptor = descriptor
            self.state = state
            self.listeners = events.listeners.forSingleTarget()
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
        }

        static func require(_ receiver: JSValue) throws -> StatusState {
            guard case .object(let object) = receiver,
                let status = object.hostState as? StatusState
            else {
                throw JSError.type("Illegal invocation: expected a PermissionStatus receiver")
            }
            return status
        }
    }

    private final class WeakStatus {
        weak var object: JSObject?
        weak var state: StatusState?

        init(_ object: JSObject, state: StatusState) {
            self.object = object
            self.state = state
        }
    }

    private final class PermissionsMarker: JSReferenceHolder {
        var stateOverride: (String) -> String?
        private let policyAllows: (String) -> Bool
        private var statuses: [WeakStatus] = []
        /// Retains status objects with active `change` listeners so GC cannot
        /// drop them while their permission state may still change.
        private var observed: [ObjectIdentifier: JSObject] = [:]

        init(
            stateOverride: @escaping (String) -> String?,
            policyAllows: @escaping (String) -> Bool
        ) {
            self.stateOverride = stateOverride
            self.policyAllows = policyAllows
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            for object in observed.values {
                graph.visit(record: object)
            }
        }

        func resolveState(for descriptor: Descriptor, host: ScriptPermissionGate?) -> String? {
            let name = descriptor.name
            guard let defaultState = supportedStates[name] else { return nil }
            if let override = stateOverride(name) {
                return override
            } else if name == "clipboard-write", !policyAllows(name) {
                return "denied"
            } else if hostAnswered.contains(name), let state = host?.state(for: name, sysex: descriptor.sysex)
            {
                return state.rawValue
            } else {
                return defaultState
            }
        }

        func track(_ object: JSObject, state: StatusState) {
            statuses.removeAll { $0.object == nil || $0.state == nil }
            statuses.append(WeakStatus(object, state: state))
            let id = ObjectIdentifier(object)
            state.listeners.didChange = { [weak self, weak object, weak state] in
                guard let self, let object, let state else { return }
                if state.listeners.observes("change") {
                    self.observed[id] = object
                } else {
                    self.observed.removeValue(forKey: id)
                }
            }
        }

        func refresh(host: ScriptPermissionGate?, events: EventInterfaces) -> ScriptPermissionGate.Notify? {
            statuses.removeAll { $0.object == nil || $0.state == nil }
            // A single decision can affect several descriptors. Handlers can read all of them.
            let changed = statuses.compactMap { entry -> JSObject? in
                guard let object = entry.object, let state = entry.state,
                    let next = resolveState(for: state.descriptor, host: host), next != state.state
                else { return nil }
                state.state = next
                return object
            }
            guard !changed.isEmpty else { return nil }
            return {
                for object in changed {
                    try? events.dispatch(DOMEvent(type: "change"), on: object)
                }
            }
        }

        func close() {
            for entry in statuses {
                entry.state?.listeners.didChange = nil
                entry.state?.listeners.removeAll()
            }
            statuses.removeAll()
            observed.removeAll()
        }
    }

    private static func requirePermissions(_ receiver: JSValue) throws {
        guard case .object(let object) = receiver,
            object.hostState is PermissionsMarker
        else {
            throw JSError.type("Illegal invocation: expected a Permissions receiver")
        }
    }

    static func setStateOverride(
        on permissionsObject: JSObject,
        _ stateOverride: @escaping (String) -> String?
    ) {
        (permissionsObject.hostState as? PermissionsMarker)?.stateOverride = stateOverride
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        policyAllows: @escaping (String) -> Bool = { _ in true },
        stateOverride: @escaping (String) -> String? = { _ in nil },
        host: ScriptPermissionGate? = nil
    ) -> JSObject {
        let marker = PermissionsMarker(stateOverride: stateOverride, policyAllows: policyAllows)
        host?.onStateChange(
            { [weak marker, weak host, weak events] in
                guard let marker, let events else { return nil }
                return marker.refresh(host: host, events: events)
            },
            onClose: { [weak marker] in
                marker?.close()
            }
        )
        let statusPrototype = context.installHostInterface(
            "PermissionStatus",
            inheriting: events.targetPrototype
        ) { interface in
            interface.getter("name") { .string(try StatusState.require($0).descriptor.name) }
            interface.getter("state") { .string(try StatusState.require($0).state) }
            interface.accessor(
                "onchange",
                get: { receiver in
                    let status = try StatusState.require(receiver)
                    return status.listeners.handler("change", on: status.target)
                },
                set: { receiver, value in
                    let status = try StatusState.require(receiver)
                    status.listeners.setHandler("change", on: status.target, to: value)
                }
            )
        }

        let permissionsPrototype = context.installHostInterface("Permissions") { interface in
            interface.method("query", length: 1) {
                [weak context, weak events, weak statusPrototype] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        try requirePermissions(receiver)
                        guard let events, let statusPrototype else {
                            throw JSError.host("Context closed")
                        }
                        guard case .object = arguments.first else {
                            throw JSError.type("Permissions.query requires a permission descriptor object")
                        }
                        let descriptor = try Descriptor(arguments[0], in: context)
                        guard let permissionState = marker.resolveState(for: descriptor, host: host) else {
                            throw JSError.type("Unsupported permission")
                        }

                        let statusObject = context.makeHostObject(prototype: statusPrototype)
                        let statusState = StatusState(
                            descriptor: descriptor,
                            state: permissionState,
                            events: events
                        )
                        statusObject.hostState = statusState
                        marker.track(statusObject, state: statusState)
                        try context.resolve(promise, with: .object(statusObject))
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

        let permissionsObject = context.makeHostObject(prototype: permissionsPrototype)
        permissionsObject.hostState = marker
        return permissionsObject
    }
}
