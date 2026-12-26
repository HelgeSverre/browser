import DOM
import Foundation
import JavaScript

/// WHATWG Notifications API (`Notification`).
/// Exposed in both Window and DedicatedWorker realms.
/// `Notification.requestPermission` is Window-only per §4.2.
enum ScriptNotifications {
    /// The Notifications permission string for a host answer; without one, or
    /// while the host would still prompt, the permission is "default".
    private static func permission(_ state: ScriptPermissionState?) -> String {
        switch state {
        case .granted: "granted"
        case .denied: "denied"
        case .prompt, nil: "default"
        }
    }

    static let maxActions = 0

    private static let validDirections: Set<String> = ["auto", "ltr", "rtl"]
    private static let eventHandlerTypes = ["click", "show", "error", "close"]

    private final class RealmState {
        var closed = false
    }

    private final class NotificationState: ScriptEventTarget {
        let title: String
        let dir: String
        let lang: String
        let body: String
        let tag: String
        let image: String
        let icon: String
        let badge: String
        let vibrate: [UInt32]
        let timestamp: Double
        let renotify: Bool
        let silent: Bool
        let requireInteraction: Bool
        let data: JSValue
        var cachedActions: JSValue?
        var cachedVibrate: JSValue?
        var closed = false
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners

        init(
            title: String,
            dir: String,
            lang: String,
            body: String,
            tag: String,
            image: String,
            icon: String,
            badge: String,
            vibrate: [UInt32],
            timestamp: Double,
            renotify: Bool,
            silent: Bool,
            requireInteraction: Bool,
            data: JSValue,
            events: EventInterfaces
        ) {
            self.title = title
            self.dir = dir
            self.lang = lang
            self.body = body
            self.tag = tag
            self.image = image
            self.icon = icon
            self.badge = badge
            self.vibrate = vibrate
            self.timestamp = timestamp
            self.renotify = renotify
            self.silent = silent
            self.requireInteraction = requireInteraction
            self.data = data
            self.listeners = events.listeners.forSingleTarget()
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
            graph.visit(data)
            if let cachedActions { graph.visit(cachedActions) }
            if let cachedVibrate { graph.visit(cachedVibrate) }
        }

        static func require(_ receiver: JSValue) throws -> (JSObject, NotificationState) {
            guard case .object(let object) = receiver,
                let state = object.hostState as? NotificationState
            else {
                throw JSError.type("Illegal invocation: expected a Notification receiver")
            }
            return (object, state)
        }
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        fetches: ScriptFetches? = nil,
        timers: ScriptTimers,
        isWindow: Bool,
        permissions gate: ScriptPermissionGate? = nil,
        objectFreeze: Result<JSCallback, Error>? = nil
    ) {
        let gate = isWindow ? gate : nil
        let realm = RealmState()
        timers.onCancelAll { realm.closed = true }
        let freeze = objectFreeze ?? context.objectFreeze()

        let interface = context.installHostInterface(
            "Notification",
            length: 1,
            inheriting: events.targetPrototype
        ) { [weak context, weak events, weak fetches, weak timers] object, arguments in
            guard let context, let events, let timers, !realm.closed else {
                throw JSError.host("Context closed")
            }
            guard let rawTitle = arguments.first else {
                throw JSError.type("Notification requires a title argument")
            }
            let title = try context.string(rawTitle)

            let options: JSValue?
            switch arguments.dropFirst().first {
            case nil, .undefined, .null:
                options = nil
            case .object(let object):
                options = .object(object)
            default:
                throw JSError.type("Notification options must be an object")
            }

            func member(_ key: String) throws -> JSValue? {
                guard let options else { return nil }
                let value = try context.property(key, of: options)
                if case .undefined = value { return nil }
                return value
            }

            // Read NotificationOptions in WebIDL lexicographical member order.
            if let rawActions = try member("actions") {
                try validateActions(rawActions, in: context)
            }

            let base = baseURL(from: fetches)
            let badge = try member("badge").map { try resolveURL($0, base: base, in: context) } ?? ""
            let body = try member("body").map { try context.string($0) } ?? ""
            let data = try cloneData(member("data"), in: context)

            let dir: String
            if let rawDir = try member("dir") {
                let value = try context.string(rawDir)
                guard validDirections.contains(value) else {
                    throw JSError.type(
                        "'\(value)' is not a valid value for enumeration NotificationDirection"
                    )
                }
                dir = value
            } else {
                dir = "auto"
            }

            let icon = try member("icon").map { try resolveURL($0, base: base, in: context) } ?? ""
            let image = try member("image").map { try resolveURL($0, base: base, in: context) } ?? ""
            let lang = try member("lang").map { try context.string($0) } ?? ""
            let renotify = try member("renotify")?.isTruthy ?? false
            let requireInteraction = try member("requireInteraction")?.isTruthy ?? false

            let silentOption: Bool?
            if let rawSilent = try member("silent") {
                if case .null = rawSilent {
                    silentOption = nil
                } else {
                    silentOption = rawSilent.isTruthy
                }
            } else {
                silentOption = nil
            }

            let tag = try member("tag").map { try context.string($0) } ?? ""
            let timestamp: Double
            if let rawTimestamp = try member("timestamp") {
                timestamp = try epochTimeStamp(rawTimestamp, in: context)
            } else {
                timestamp = (Date().timeIntervalSince1970 * 1000).rounded(.down)
            }

            let vibrate: [UInt32]
            let hasVibrate: Bool
            if let rawVibrate = try member("vibrate") {
                vibrate = try vibratePattern(rawVibrate, in: context)
                hasVibrate = true
            } else {
                vibrate = []
                hasVibrate = false
            }

            if silentOption == true && hasVibrate {
                throw JSError.type("Silent notifications cannot specify a vibration pattern")
            }
            if renotify && tag.isEmpty {
                throw JSError.type("Notifications with renotify must specify a non-empty tag")
            }

            let state = NotificationState(
                title: title,
                dir: dir,
                lang: lang,
                body: body,
                tag: tag,
                image: image,
                icon: icon,
                badge: badge,
                vibrate: vibrate,
                timestamp: timestamp,
                renotify: renotify,
                silent: silentOption == true,
                requireInteraction: requireInteraction,
                data: data,
                events: events
            )
            object.hostState = state

            // WHATWG Notifications §4.3 show steps: when permission is not "granted",
            // queue a task to fire an "error" event instead of firing synchronously.
            // Presenting a permitted notification belongs to the host.
            if gate?.state(for: "notifications") != .granted {
                timers.queueTask(for: object) { [weak events] _ in
                    guard let events, !realm.closed else { return }
                    guard let current = object.hostState as? NotificationState, !current.closed else {
                        return
                    }
                    try events.dispatch(DOMEvent(type: "error"), on: object)
                }
            }
        }

        // Readonly instance attributes.
        interface.getter("title") { .string(try NotificationState.require($0).1.title) }
        interface.getter("dir") { .string(try NotificationState.require($0).1.dir) }
        interface.getter("lang") { .string(try NotificationState.require($0).1.lang) }
        interface.getter("body") { .string(try NotificationState.require($0).1.body) }
        interface.getter("tag") { .string(try NotificationState.require($0).1.tag) }
        interface.getter("image") { .string(try NotificationState.require($0).1.image) }
        interface.getter("icon") { .string(try NotificationState.require($0).1.icon) }
        interface.getter("badge") { .string(try NotificationState.require($0).1.badge) }
        interface.getter("timestamp") { .number(try NotificationState.require($0).1.timestamp) }
        interface.getter("renotify") { .boolean(try NotificationState.require($0).1.renotify) }
        interface.getter("silent") { .boolean(try NotificationState.require($0).1.silent) }
        interface.getter("requireInteraction") {
            .boolean(try NotificationState.require($0).1.requireInteraction)
        }
        interface.getter("data") { try NotificationState.require($0).1.data }
        interface.getter("vibrate") { [weak context] receiver in
            let state = try NotificationState.require(receiver).1
            if let cached = state.cachedVibrate { return cached }
            guard let context else { throw JSError.host("Context closed") }
            let array = try context.makeArray(state.vibrate.map { .number(Double($0)) })
            let frozen = try context.invoke(freeze.get(), arguments: [array])
            state.cachedVibrate = frozen
            return frozen
        }
        interface.getter("actions") { [weak context] receiver in
            let state = try NotificationState.require(receiver).1
            if let cached = state.cachedActions { return cached }
            guard let context else { throw JSError.host("Context closed") }
            let array = try context.makeArray([])
            let frozen = try context.invoke(freeze.get(), arguments: [array])
            state.cachedActions = frozen
            return frozen
        }

        // Event handler attributes.
        for type in eventHandlerTypes {
            interface.accessor(
                "on" + type,
                get: { receiver in
                    let state = try NotificationState.require(receiver).1
                    return state.listeners.handler(type, on: state.target)
                },
                set: { receiver, value in
                    let state = try NotificationState.require(receiver).1
                    state.listeners.setHandler(type, on: state.target, to: value)
                }
            )
        }

        // close() method.
        interface.method("close", length: 0) { [weak timers] receiver, _ in
            let (object, state) = try NotificationState.require(receiver)
            guard !state.closed else { return .undefined }
            state.closed = true
            timers?.cancelTasks(for: object)
            return .undefined
        }

        // Static attributes and Window-only requestPermission().
        if case .object(let constructor) = interface.prototype["constructor"] {
            constructor.defineThrowingAccessor("permission") {
                .string(permission(gate?.state(for: "notifications")))
            }
            constructor.defineThrowingAccessor("maxActions") { .number(Double(maxActions)) }
            if isWindow {
                constructor["requestPermission"] = .object(
                    context.makeHostFunction("requestPermission", length: 0) {
                        [weak context, weak events, weak timers, weak constructor] arguments in
                        guard let context else { return .undefined }
                        let promise = try context.makePromise()
                        try context.withExceptionCapture { take in
                            do {
                                let callback: JSCallback?
                                if let arg = arguments.first {
                                    if case .undefined = arg {
                                        callback = nil
                                    } else {
                                        callback = try context.callback(from: arg)
                                    }
                                } else {
                                    callback = nil
                                }
                                guard let timers, let constructor, !realm.closed else {
                                    try context.resolve(promise, with: .string(permission(nil)))
                                    return
                                }
                                // Runs as a task: the legacy callback first, then the promise.
                                let settle = { [weak context, weak events] (state: ScriptPermissionState?) in
                                    guard let context, !realm.closed else { return }
                                    let result = JSValue.string(permission(state))
                                    if let callback {
                                        if let events {
                                            try? events.invoke(callback, arguments: [result])
                                        } else {
                                            _ = try? context.invoke(
                                                callback,
                                                this: .undefined,
                                                arguments: [result]
                                            )
                                        }
                                    }
                                    try? context.resolve(promise, with: result)
                                }
                                // A host that would prompt is asked, and its reply settles the request.
                                let state = gate?.resolve("notifications", whenAsked: settle)
                                if state != .prompt {
                                    timers.queueTask(for: constructor) { _ in settle(state) }
                                }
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
                )
            }
        }
    }

    private static func baseURL(from fetches: ScriptFetches?) -> URLRecord? {
        guard let settings = fetches?.requestSettings?() else { return nil }
        if let base = settings.base() { return base }
        return URLRecord.parse(settings.client.absoluteString)
    }

    private static func resolveURL(_ value: JSValue, base: URLRecord?, in context: JSContext) throws -> String
    {
        let raw = try context.string(value)
        guard !raw.isEmpty, let record = URLRecord.parse(raw, base: base) else { return "" }
        return record.href
    }

    private static func validateActions(_ rawActions: JSValue, in context: JSContext) throws {
        let items = try context.iterate(rawActions)
        for item in items {
            guard case .object = item else {
                throw JSError.type("NotificationAction must be an object")
            }
            // Read NotificationAction members in WebIDL lexicographical order: action, icon, title.
            let action = try context.property("action", of: item)
            if case .undefined = action {
                throw JSError.type("NotificationAction.action is required")
            }
            _ = try context.string(action)

            let icon = try context.property("icon", of: item)
            if case .undefined = icon {
                // optional
            } else {
                _ = try context.string(icon)
            }

            let title = try context.property("title", of: item)
            if case .undefined = title {
                throw JSError.type("NotificationAction.title is required")
            }
            _ = try context.string(title)
        }
    }

    private static func cloneData(_ rawData: JSValue?, in context: JSContext) throws -> JSValue {
        guard let rawData else { return .null }
        do {
            return try context.withStructuredClone(
                rawData,
                transfer: .sequence(.undefined),
                accept: context.reconstructStructuredClone
            )
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "Notification data could not be cloned")
        }
    }

    private static func epochTimeStamp(_ value: JSValue, in context: JSContext) throws -> Double {
        let number = try context.number(value)
        guard number.isFinite, number != 0 else { return 0 }
        let truncated = number.rounded(.towardZero)
        let modulus = 18_446_744_073_709_551_616.0  // 2^64 (WebIDL unsigned long long)
        let remainder = truncated.truncatingRemainder(dividingBy: modulus)
        return remainder < 0 ? remainder + modulus : remainder
    }

    private static func vibratePattern(_ value: JSValue, in context: JSContext) throws -> [UInt32] {
        switch value {
        case .object:
            let items = try context.iterate(value)
            return try items.map { UInt32(bitPattern: try context.int32($0)) }
        default:
            return [UInt32(bitPattern: try context.int32(value))]
        }
    }
}
