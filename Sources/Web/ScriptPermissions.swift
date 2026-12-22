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
    private static let hostAnswered: Set<String> = ["geolocation", "notifications", "clipboard-read"]

    private final class StatusState: ScriptEventTarget {
        let name: String
        let state: String
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners

        init(name: String, state: String, events: EventInterfaces) {
            self.name = name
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

    private final class PermissionsMarker {
        var stateOverride: (String) -> String?

        init(stateOverride: @escaping (String) -> String?) {
            self.stateOverride = stateOverride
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
        let marker = PermissionsMarker(stateOverride: stateOverride)
        let statusPrototype = context.installHostInterface(
            "PermissionStatus",
            inheriting: events.targetPrototype
        ) { interface in
            interface.getter("name") { .string(try StatusState.require($0).name) }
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
                        let descriptor = arguments[0]
                        let rawName = try context.property("name", of: descriptor)
                        if case .undefined = rawName {
                            throw JSError.type("PermissionDescriptor.name is required")
                        }
                        let name = try context.string(rawName)
                        guard let defaultState = supportedStates[name] else {
                            throw JSError.type(
                                "'\(name)' is not a valid value for enumeration PermissionName"
                            )
                        }
                        if name == "push" {
                            let userVisibleOnly = try context.property("userVisibleOnly", of: descriptor)
                            if case .undefined = userVisibleOnly {
                                // Omitted userVisibleOnly is accepted without error.
                            } else if !userVisibleOnly.isTruthy {
                                throw JSError.type("Push permission requires userVisibleOnly to be true")
                            }
                        }

                        let permissionState: String
                        if let override = marker.stateOverride(name) {
                            permissionState = override
                        } else if (name == "clipboard-read" || name == "clipboard-write")
                            && !policyAllows(name)
                        {
                            permissionState = "denied"
                        } else if hostAnswered.contains(name), let state = host?.state(for: name) {
                            permissionState = state.rawValue
                        } else {
                            permissionState = defaultState
                        }

                        let statusObject = context.makeHostObject(prototype: statusPrototype)
                        statusObject.hostState = StatusState(
                            name: name,
                            state: permissionState,
                            events: events
                        )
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
