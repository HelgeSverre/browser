import DOM
import JavaScript

extension ScriptBridge {
    func wrap(_ event: DOMEvent) -> JSObject { events.wrap(event) }

    /// Compiles a body content attribute through the realm's Function constructor,
    /// then assigns it through the matching Window IDL event-handler attribute.
    func installBodyLoadHandler(_ source: String) throws {
        let constructor = try context.callback(from: window["Function"] ?? .undefined)
        let handler = try context.invoke(constructor, arguments: [.string("event"), .string(source)])
        window["onload"] = handler
    }

    func installEventProperties(on object: JSObject, for event: DOMEvent) {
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
        object.defineAccessor(
            "relatedTarget",
            getter: { [weak self] in self?.wrap(event.relatedTarget) ?? .null }
        )
    }
}
