import DOM
import Foundation
import JavaScript

/// One event identity per realm. Only the JS wrapper owns the event and the
/// script values it references. In particular, detail can point back to the event.
final class EventInterfaces {
    private let context: JSContext
    private let clock: PerformanceClock
    private let installTrusted: (JSObject) -> Void
    private let detail = JSHostSlot("detail")
    private let timeStamp = JSHostSlot("timeStamp")
    private let target = JSHostSlot("target")
    private let wrappers = NSMapTable<DOMEvent, JSObject>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .weakMemory
    )
    var wrapNode: (DOMEventTarget?) -> JSValue = { _ in .null }
    var installNativeProperties: (JSObject, DOMEvent) -> Void = { _, _ in }
    var afterCallback: () -> Void = {}
    var reportException: (Error) -> Void = { _ in }

    private(set) lazy var eventPrototype = installEvent("Event")
    private lazy var messagePrototype = context.installHostInterface(
        "MessageEvent",
        inheriting: eventPrototype
    )
    private lazy var customPrototype = installEvent("CustomEvent")
    private lazy var progressPrototype = installEvent("ProgressEvent")
    private(set) lazy var targetPrototype = installTarget()
    private(set) lazy var listeners = ScriptEventListeners(context: context) { [weak self] callback, event in
        guard let self else { return }
        defer { afterCallback() }
        let object = wrap(event)
        do {
            try context.invoke(callback, this: currentTarget(event, object), arguments: [.object(object)])
        } catch {
            reportException(error)
        }
    }

    init(context: JSContext, clock: PerformanceClock = PerformanceClock()) {
        self.context = context
        self.clock = clock
        installTrusted = context.unforgeableGetter("isTrusted") { .boolean(try Self.event($0).isTrusted) }
        _ = targetPrototype
        _ = eventPrototype
        _ = customPrototype
        _ = progressPrototype
        _ = messagePrototype
    }

    private func currentTarget(_ event: DOMEvent, _ object: JSObject) -> JSValue {
        guard let current = event.currentTarget else { return .null }
        if current === event.target, let value = target[object] { return value }
        return wrapNode(current)
    }

    private func bind(_ object: JSObject, to event: DOMEvent, created: ContinuousClock.Instant? = nil) {
        wrappers.setObject(object, forKey: event)
        object.hostState = event
        timeStamp[object] = .number(clock.timestamp(at: created ?? clock.now()))
        installTrusted(object)
    }

    func wrap(_ event: DOMEvent, prototype: JSObject? = nil) -> JSObject {
        if let cached = wrappers.object(forKey: event) { return cached }
        let object = context.makeHostObject(prototype: prototype ?? eventPrototype)
        bind(object, to: event, created: event.created)
        event.retainDuringDispatch(object)
        installNativeProperties(object, event)
        return object
    }

    func dispatchMessage(_ event: DOMEvent, on receiver: JSObject, configure: (JSObject) -> Void) throws {
        try dispatch(
            event,
            on: receiver,
            prototype: event.type == "error" ? eventPrototype : messagePrototype,
            configure: configure
        )
    }

    func dispatchProgress(_ type: String, on receiver: JSObject, loaded: Int, total: Int) throws {
        try dispatch(DOMEvent(type: type), on: receiver, prototype: progressPrototype) { object in
            Self.progress(object, computable: total > 0, loaded: Double(loaded), total: Double(total))
        }
    }

    private static func progress(_ object: JSObject, computable: Bool, loaded: Double, total: Double) {
        object.defineAccessor("lengthComputable") { .boolean(computable) }
        object.defineAccessor("loaded") { .number(loaded) }
        object.defineAccessor("total") { .number(total) }
    }

    func dispatch(
        _ event: DOMEvent,
        on receiver: JSObject,
        prototype: JSObject? = nil,
        configure: (JSObject) -> Void = { _ in }
    ) throws {
        let object = wrap(event, prototype: prototype)
        target[object] = .object(receiver)
        configure(object)
        guard let endpoint = receiver.hostState as? DOMEventTarget else { return }
        try withExtendedLifetime(object) { _ = try endpoint.dispatchEvent(event) }
    }

    private static func event(_ value: JSValue) throws -> DOMEvent {
        guard case .object(let object) = value, let event = object.hostState as? DOMEvent else {
            throw JSError.type("Expected an Event")
        }
        return event
    }

    private func receiver(_ value: JSValue) throws -> JSObject {
        switch value {
        case .undefined, .null: return context.globalObject
        case .object(let object): return object
        default: throw JSError.type("Expected an EventTarget")
        }
    }

    private func installTarget() -> JSObject {
        let interface = context.installHostInterface("EventTarget", length: 0) { object, _ in
            object.hostState = DOMEventTarget()
        }
        for (name, adding) in [("addEventListener", true), ("removeEventListener", false)] {
            interface.method(name, length: 2) { [weak self] value, arguments in
                guard let self, let target = try receiver(value).hostState as? DOMEventTarget else {
                    throw JSError.type("Expected an EventTarget")
                }
                try listeners.update(arguments, on: target, adding: adding)
                return .undefined
            }
        }
        interface.method("dispatchEvent", length: 1) { [weak self] value, arguments in
            guard let self else { return .undefined }
            let source = try receiver(value)
            guard let endpoint = source.hostState as? DOMEventTarget,
                case .object(let object) = arguments.first
            else {
                throw JSError.type("Expected an EventTarget and an Event")
            }
            let event = try Self.event(.object(object))
            guard event.initialized, !event.dispatching else {
                throw JSHostException("InvalidStateError", "Event is uninitialized or already dispatching")
            }
            event.isTrusted = false
            target[object] = .object(source)
            return try withExtendedLifetime(object) { .boolean(try endpoint.dispatchEvent(event)) }
        }
        return interface.prototype
    }

    func createEvent(_ name: String) throws -> JSValue {
        let custom: Bool
        switch name.lowercased() {
        case "event", "events", "htmlevents": custom = false
        case "customevent": custom = true
        default: throw JSHostException("NotSupportedError", "Unsupported event interface")
        }
        let event = DOMEvent(type: "")
        event.initialized = false
        event.isTrusted = false
        let object = context.makeHostObject(prototype: custom ? customPrototype : eventPrototype)
        if custom { detail[object] = .null }
        bind(object, to: event)
        return .object(object)
    }

    private func installEvent(_ name: String) -> JSObject {
        let custom = name == "CustomEvent"
        let interface = context.installHostInterface(
            name,
            length: 1,
            inheriting: name == "Event" ? nil : eventPrototype
        ) {
            [weak self] object, arguments in
            guard let self, let first = arguments.first else { throw JSError.type("Missing event type") }
            let type = try context.string(first)
            let options = arguments.dropFirst().first ?? .undefined
            func member(_ key: String) throws -> JSValue {
                switch options {
                case .null, .undefined: return .undefined
                case .object: return try context.property(key, of: options)
                default: throw JSError.type("Expected an event options dictionary")
                }
            }
            let event = try DOMEvent(
                type: type,
                bubbles: member("bubbles").isTruthy,
                cancelable: member("cancelable").isTruthy
            )
            event.composed = try member("composed").isTruthy
            event.isTrusted = false
            if custom { detail[object] = try Self.detailValue(member("detail")) }
            if name == "ProgressEvent" {
                func number(_ key: String) throws -> Double {
                    let value = try member(key)
                    if case .undefined = value { return 0 }
                    let result = try context.number(value)
                    guard result.isFinite else { throw JSError.type("Invalid progress value") }
                    return result
                }
                try Self.progress(
                    object,
                    computable: member("lengthComputable").isTruthy,
                    loaded: number("loaded"),
                    total: number("total")
                )
            }
            bind(object, to: event)
        }
        if name == "ProgressEvent" { return interface.prototype }
        interface.method(custom ? "initCustomEvent" : "initEvent", length: 1) {
            [weak self] receiver, arguments in
            let event = try Self.event(receiver)
            guard let self, case .object(let object) = receiver, !custom || detail[object] != nil,
                let first = arguments.first
            else {
                throw JSError.type("Invalid event initialization")
            }
            let type = try context.string(first)
            guard !event.dispatching else { return .undefined }
            event.initialize(
                type: type,
                bubbles: arguments.dropFirst().first?.isTruthy ?? false,
                cancelable: arguments.dropFirst(2).first?.isTruthy ?? false
            )
            target[object] = nil
            if custom { detail[object] = Self.detailValue(arguments.dropFirst(3).first ?? .undefined) }
            return .undefined
        }
        if custom {
            interface.getter("detail") { [detail] value in
                guard case .object(let object) = value, let result = detail[object] else {
                    throw JSError.type("Expected a CustomEvent")
                }
                return result
            }
        } else {
            installEventMembers(interface)
        }
        return interface.prototype
    }

    private static func detailValue(_ value: JSValue) -> JSValue {
        if case .undefined = value { return .null }
        return value
    }

    private func installEventMembers(_ interface: JSHostInterface) {
        for (index, name) in ["NONE", "CAPTURING_PHASE", "AT_TARGET", "BUBBLING_PHASE"].enumerated() {
            let value = JSValue.number(Double(index))
            interface.prototype.defineConstant(name, value: value)
            if case .object(let constructor) = interface.prototype["constructor"] {
                constructor.defineConstant(name, value: value)
            }
        }
        interface.getter("type") { .string(try Self.event($0).type) }
        interface.getter("timeStamp") { [timeStamp] value in
            guard case .object(let object) = value, let stamp = timeStamp[object] else {
                throw JSError.type("Expected an Event")
            }
            return stamp
        }
        interface.getter("bubbles") { .boolean(try Self.event($0).bubbles) }
        interface.getter("cancelable") { .boolean(try Self.event($0).cancelable) }
        interface.getter("composed") { .boolean(try Self.event($0).composed) }
        interface.getter("eventPhase") { .number(Double(try Self.event($0).eventPhase.rawValue)) }
        interface.getter("defaultPrevented") { .boolean(try Self.event($0).defaultPrevented) }
        for name in ["target", "srcElement"] {
            interface.getter(name) { [weak self] value in
                let event = try Self.event(value)
                guard let self, case .object(let object) = value else { return .null }
                return target[object] ?? wrapNode(event.target)
            }
        }
        interface.getter("currentTarget") { [weak self] value in
            let event = try Self.event(value)
            guard let self, case .object(let object) = value else { return .null }
            return currentTarget(event, object)
        }
        interface.method("composedPath", length: 0) { [weak self] value, _ in
            let event = try Self.event(value)
            guard let self, case .object(let object) = value else { return .undefined }
            return try context.makeArray(
                event.path.map { node in
                    if node === event.target, let value = target[object] { return value }
                    return wrapNode(node)
                }
            )
        }
        interface.accessor(
            "cancelBubble",
            get: { .boolean(try Self.event($0).propagationStopped) },
            set: { receiver, value in
                let event = try Self.event(receiver)
                if value.isTruthy { event.stopPropagation() }
            }
        )
        interface.accessor(
            "returnValue",
            get: { .boolean(try !Self.event($0).defaultPrevented) },
            set: { receiver, value in
                let event = try Self.event(receiver)
                if !value.isTruthy { event.preventDefault() }
            }
        )
        interface.method("preventDefault", length: 0) { receiver, _ in
            try Self.event(receiver).preventDefault()
            return .undefined
        }
        interface.method("stopPropagation", length: 0) { receiver, _ in
            try Self.event(receiver).stopPropagation()
            return .undefined
        }
        interface.method("stopImmediatePropagation", length: 0) { receiver, _ in
            try Self.event(receiver).stopImmediatePropagation()
            return .undefined
        }
    }
}
