import DOM
import JavaScript

/// Realm-local callback identities and IDL handlers for a set of DOM event targets.
/// The target owns dispatch order, capture, removal and once-only listeners.
final class ScriptEventListeners {
    private struct Listener: Hashable {
        let target: ObjectIdentifier
        let type: String
        let callback: JSCallback
        let capture: Bool
    }

    private struct Handler: Hashable {
        let target: ObjectIdentifier
        let type: String
    }

    private let context: JSContext
    private let invoke: (JSCallback, DOMEvent, _ isHandler: Bool) -> Void
    private var listeners: [Listener: (target: DOMEventTarget, token: DOMEventListenerToken)] = [:]
    private var handlers:
        [Handler: (
            target: DOMEventTarget, token: DOMEventListenerToken, value: JSValue, callback: JSCallback
        )] = [:]

    init(context: JSContext, invoke: @escaping (JSCallback, DOMEvent, Bool) -> Void) {
        self.context = context
        self.invoke = invoke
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
        let listener = Listener(
            target: ObjectIdentifier(target),
            type: type,
            callback: try context.callback(from: value),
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
            guard let self else { return }
            if options.once { listeners.removeValue(forKey: listener) }
            invoke(listener.callback, event, false)
        }
        listeners[listener] = (target, token)
    }

    func installHandler(_ type: String, on object: JSObject, target: DOMEventTarget) {
        let handler = Handler(target: ObjectIdentifier(target), type: type)
        object.defineAccessor(
            "on" + type,
            getter: { [weak self] in self?.handlers[handler]?.value ?? .null },
            setter: { [weak self, weak target] value in
                guard let self, let target else { return }
                guard let callback = try? context.callback(from: value) else {
                    if let old = handlers.removeValue(forKey: handler) {
                        target.removeEventListener(type, token: old.token)
                    }
                    return
                }
                // Replacing a handler keeps its position among registered listeners.
                let token =
                    handlers[handler]?.token
                    ?? target.addEventListener(type) { [weak self] event in
                        guard let self, let current = handlers[handler] else { return }
                        invoke(current.callback, event, true)
                    }
                handlers[handler] = (target, token, value, callback)
            }
        )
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
