import DOM
import JavaScript

/// Realm-local callback identities and IDL handlers for a set of DOM event targets.
/// The target owns dispatch order, capture, removal and once-only listeners.
final class ScriptEventListeners {
    private struct Listener: Hashable {
        let target: ObjectIdentifier
        let type: String
        let callback: ObjectIdentifier
        let capture: Bool
    }

    private struct Handler: Hashable {
        let target: ObjectIdentifier
        let type: String
    }

    private struct Registration {
        let target: DOMEventTarget
        let token: DOMEventListenerToken
        var value: JSValue
        var compile: (() -> JSValue?)?
    }

    private unowned let context: JSContext
    private let invoke: (JSCallback, DOMEvent, _ isHandler: Bool) -> Void
    private var listeners: [Listener: Registration] = [:]
    private var handlers: [Handler: Registration] = [:]

    init(context: JSContext, invoke: @escaping (JSCallback, DOMEvent, Bool) -> Void) {
        self.context = context
        self.invoke = invoke
    }

    func forSingleTarget() -> ScriptEventListeners {
        ScriptEventListeners(context: context, invoke: invoke)
    }

    func observes(_ type: String) -> Bool {
        listeners.keys.contains { $0.type == type } || handlers.keys.contains { $0.type == type }
    }

    /// A wrapper-owned target must report callbacks, including closures that
    /// capture the wrapper. DOM dispatch closures hold only the lookup key.
    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.reserveCapacity(listeners.count)
        handlers.reserveCapacity(handlers.count)
        for listener in listeners.values { graph.visit(listener.value) }
        for handler in handlers.values { graph.visit(handler.value) }
    }

    func update(_ arguments: [JSValue], on target: DOMEventTarget, adding: Bool) throws {
        guard arguments.count >= 2 else { throw JSError.type("Missing event type or listener") }
        try update(
            arguments[1],
            for: try context.string(arguments[0]),
            on: target,
            adding: adding,
            options: try DOMEventListenerOptions(
                arguments.dropFirst(2).first,
                adding: adding,
                context: context
            )
        )
    }

    func update(
        _ value: JSValue,
        for type: String,
        on target: DOMEventTarget,
        adding: Bool,
        options: DOMEventListenerOptions = .init()
    ) throws {
        switch value {
        case .null, .undefined: return
        default: break
        }
        guard case .object(let function) = value else { throw JSError.type("Expected a listener") }
        _ = try context.callback(from: value)
        let listener = Listener(
            target: ObjectIdentifier(target),
            type: type,
            callback: ObjectIdentifier(function),
            capture: options.capture
        )
        guard adding else {
            if let removed = listeners.removeValue(forKey: listener) {
                target.removeEventListener(type, token: removed.token)
            }
            return
        }
        guard listeners[listener] == nil else { return }
        guard listeners.count < 4096 else { throw JSError.budgetExceeded("Too many event listeners") }
        let token = target.addEventListener(type, options: options) { [weak self] event in
            guard let self, let registration = listeners[listener],
                let callback = try? context.callback(from: registration.value)
            else { return }
            if options.once { listeners.removeValue(forKey: listener) }
            invoke(callback, event, false)
        }
        listeners[listener] = Registration(target: target, token: token, value: value)
    }

    func installHandler(_ type: String, on object: JSObject, target: DOMEventTarget) {
        object.defineAccessor(
            "on" + type,
            getter: { [weak self, weak target] in
                guard let self, let target else { return .null }
                return handler(type, on: target)
            },
            setter: { [weak self, weak target] value in
                guard let self, let target else { return }
                setHandler(type, on: target, to: value)
            }
        )
    }

    func handler(_ type: String, on target: DOMEventTarget) -> JSValue {
        let key = Handler(target: ObjectIdentifier(target), type: type)
        guard var registration = handlers[key] else { return .null }
        if let compile = registration.compile {
            // Report a syntax error only once. Its error event can reenter
            // this getter or replace the handler before compilation returns.
            registration.compile = nil
            handlers[key] = registration
            guard let value = compile() else {
                // A windowless document keeps the source pending.
                handlers[key]?.compile = compile
                return .null
            }
            if case .object = value { handlers[key]?.value = value }
            return value
        }
        return registration.value
    }

    func setHandler(_ type: String, on target: DOMEventTarget, to value: JSValue) {
        guard case .object = value else {
            let key = Handler(target: ObjectIdentifier(target), type: type)
            if let old = handlers.removeValue(forKey: key) {
                target.removeEventListener(type, token: old.token)
            }
            return
        }
        activate(type, on: target, value: value)
    }

    func setContentHandler(_ type: String, on target: DOMEventTarget, compile: @escaping () -> JSValue?) {
        activate(type, on: target, value: .null, compile: compile)
    }

    private func activate(
        _ type: String,
        on target: DOMEventTarget,
        value: JSValue,
        compile: (() -> JSValue?)? = nil
    ) {
        // Replacing a handler keeps its position among registered listeners.
        let key = Handler(target: ObjectIdentifier(target), type: type)
        let token =
            handlers[key]?.token
            ?? target.addEventListener(type) { [weak self, weak target] event in
                guard let self, let target,
                    let callback = try? context.callback(from: handler(type, on: target))
                else { return }
                invoke(callback, event, true)
            }
        handlers[key] = Registration(target: target, token: token, value: value, compile: compile)
    }

    func removeAll() {
        for (listener, registration) in listeners {
            registration.target.removeEventListener(listener.type, token: registration.token)
        }
        listeners.removeAll()
        for (handler, registration) in handlers {
            registration.target.removeEventListener(handler.type, token: registration.token)
        }
        handlers.removeAll()
    }
}

extension DOMEventListenerOptions {
    fileprivate init(_ value: JSValue?, adding: Bool, context: JSContext) throws {
        if let value, case .object = value {
            try self.init(
                capture: context.property("capture", of: value).isTruthy,
                once: adding && context.property("once", of: value).isTruthy,
                passive: adding && context.property("passive", of: value).isTruthy
            )
        } else {
            self.init(capture: value?.isTruthy ?? false)
        }
    }
}
