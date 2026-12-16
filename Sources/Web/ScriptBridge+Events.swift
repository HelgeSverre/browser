import DOM
import JavaScript

extension ScriptBridge {
    /// Removal and duplicate detection use capture, regardless of once or passive.
    struct Listener: Hashable {
        let target: ObjectIdentifier
        let type: String
        let callback: JSCallback
        let capture: Bool
    }

    func installListeners(on object: JSObject, target: DOMEventTarget) {
        for (name, adding) in [("addEventListener", true), ("removeEventListener", false)] {
            object.defineHostFunction(name) { [weak self, weak target] arguments in
                guard let self, let target else { return .undefined }
                guard arguments.count >= 2 else { throw JSError.type("Missing event type or listener") }
                switch arguments[1] {
                case .null, .undefined: return .undefined
                default: break
                }
                let callback = try context.callback(from: arguments[1])
                let options = DOMEventListenerOptions(arguments.dropFirst(2).first, adding: adding)
                let listener = Listener(
                    target: ObjectIdentifier(target),
                    type: arguments[0].description,
                    callback: callback,
                    capture: options.capture
                )
                if adding {
                    try add(listener, to: target, options: options)
                } else if let removed = listeners.removeValue(forKey: listener) {
                    target.removeEventListener(listener.type, token: removed.token)
                }
                return .undefined
            }
        }
    }

    func add(
        _ listener: Listener,
        to target: DOMEventTarget,
        options: DOMEventListenerOptions
    ) throws {
        guard listeners[listener] == nil else { return }
        guard listeners.count < 4096 else { throw JSError.budgetExceeded("Too many event listeners") }
        let token = target.addEventListener(listener.type, options: options) { [weak self] event in
            guard let self else { return }
            if options.once { listeners.removeValue(forKey: listener) }
            defer { checkpoint() }
            do {
                try context.invoke(
                    listener.callback,
                    this: wrap(event.currentTarget),
                    arguments: [.object(wrap(event))]
                )
            } catch {
                reportException()
            }
        }
        listeners[listener] = (target, token)
    }

    func installEventHandler(_ name: String, on object: JSObject, target: DOMEventTarget, type: String) {
        let handler = EventHandler(object: ObjectIdentifier(object), type: type)
        object.defineAccessor(
            name,
            getter: { [weak self] in self?.eventHandlers[handler]?.value ?? .null },
            setter: { [weak self, weak object, weak target] value in
                guard let self, let object, let target else { return }
                let handler = EventHandler(object: ObjectIdentifier(object), type: type)
                if let existing = eventHandlers.removeValue(forKey: handler) {
                    existing.target.removeEventListener(type, token: existing.token)
                }
                guard case .object = value,
                    let callback = try? context.callback(from: value)
                else { return }
                let token = target.addEventListener(type) { [weak self, weak object] event in
                    guard let self, let object else { return }
                    defer { checkpoint() }
                    do {
                        try context.invoke(callback, this: .object(object), arguments: [.object(wrap(event))])
                    } catch {
                        reportException()
                    }
                }
                eventHandlers[handler] = (target, token, value)
            }
        )
    }

    /// Compiles a body content attribute through the realm's Function constructor,
    /// then assigns it through the matching Window IDL event-handler attribute.
    func installBodyLoadHandler(_ source: String) throws {
        let constructor = try context.callback(from: window["Function"] ?? .undefined)
        let handler = try context.invoke(constructor, arguments: [.string("event"), .string(source)])
        window["onload"] = handler
    }

    /// All listeners see one object. A retained event reads live DOM state,
    /// including a null currentTarget after dispatch completes.
    private func wrap(_ event: DOMEvent) -> JSObject {
        if let cached = eventObjects.object(forKey: event) { return cached }
        let object = JSObject()
        eventObjects.setObject(object, forKey: event)
        object.defineAccessor("type", getter: { .string(event.type) })
        installMessageEventProperties(on: object, for: event)
        if let mouse = event.mouse {
            object.defineAccessor("button", getter: { .number(Double(mouse.button)) })
            object.defineAccessor("buttons", getter: { .number(Double(mouse.buttons)) })
            object.defineAccessor("detail", getter: { .number(Double(mouse.detail)) })
            object.defineAccessor("clientX", getter: { .number(mouse.clientX) })
            object.defineAccessor("clientY", getter: { .number(mouse.clientY) })
        }
        if let keyboard = event.keyboard {
            object.defineAccessor("key", getter: { .string(keyboard.key) })
            object.defineAccessor("code", getter: { .string(keyboard.code) })
            object.defineAccessor("repeat", getter: { .boolean(keyboard.isRepeat) })
        }
        if let media = mediaEvents[ObjectIdentifier(event)] {
            object.defineAccessor("media", getter: { .string(media.media) })
            object.defineAccessor("matches", getter: { .boolean(media.matches) })
        }
        if let modifiers = event.mouse?.modifiers ?? event.keyboard?.modifiers {
            object.defineAccessor("metaKey", getter: { .boolean(modifiers.metaKey) })
            object.defineAccessor("shiftKey", getter: { .boolean(modifiers.shiftKey) })
            object.defineAccessor("ctrlKey", getter: { .boolean(modifiers.ctrlKey) })
            object.defineAccessor("altKey", getter: { .boolean(modifiers.altKey) })
        }
        object.defineAccessor("bubbles", getter: { .boolean(event.bubbles) })
        object.defineAccessor("cancelable", getter: { .boolean(event.cancelable) })
        object.defineAccessor("eventPhase", getter: { .number(Double(event.eventPhase.rawValue)) })
        object.defineAccessor("defaultPrevented", getter: { .boolean(event.defaultPrevented) })
        object.defineAccessor("target", getter: { [weak self] in self?.wrap(event.target) ?? .null })
        object.defineAccessor(
            "relatedTarget",
            getter: { [weak self] in self?.wrap(event.relatedTarget) ?? .null }
        )
        object.defineAccessor(
            "currentTarget",
            getter: { [weak self] in self?.wrap(event.currentTarget) ?? .null }
        )
        object.defineHostFunction("preventDefault") { _ in
            event.preventDefault()
            return .undefined
        }
        object.defineHostFunction("stopPropagation") { _ in
            event.stopPropagation()
            return .undefined
        }
        object.defineHostFunction("stopImmediatePropagation") { _ in
            event.stopImmediatePropagation()
            return .undefined
        }
        return object
    }
}

extension DOMEventListenerOptions {
    fileprivate init(_ value: JSValue?, adding: Bool) {
        if case .object(let dictionary) = value {
            self.init(
                capture: dictionary["capture"]?.isTruthy ?? false,
                once: adding && dictionary["once"]?.isTruthy == true,
                passive: adding && dictionary["passive"]?.isTruthy == true
            )
        } else {
            self.init(capture: value?.isTruthy ?? false)
        }
    }
}
