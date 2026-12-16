import DOM
import JavaScript

extension ScriptBridge {
    /// Compiles a body content attribute through the realm's Function constructor,
    /// then assigns it through the matching Window IDL event-handler attribute.
    func installBodyLoadHandler(_ source: String) throws {
        let constructor = try context.callback(from: window["Function"] ?? .undefined)
        let handler = try context.invoke(constructor, arguments: [.string("event"), .string(source)])
        window["onload"] = handler
    }

    /// All listeners see one object. A retained event reads live DOM state,
    /// including a null currentTarget after dispatch completes.
    func wrap(_ event: DOMEvent) -> JSObject {
        if let cached = eventObjects.object(forKey: event) { return cached }
        let object =
            event.type == "message" || event.type == "messageerror"
            ? context.makeHostObject(prototype: messages.prototype) : JSObject()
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
