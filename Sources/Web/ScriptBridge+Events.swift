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

    static let globalEventHandlerTypes = [
        "beforeinput", "input", "change", "click", "reset", "select", "selectionchange", "scroll",
        "copy", "cut", "paste",
        "compositionstart", "compositionupdate", "compositionend",
    ]

    func installGlobalEventHandlers(on interface: JSHostInterface, document: Bool = false) {
        func target(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedNode(from: receiver)
            guard document ? node.tag == "#document" : node.isElement && node.namespace == .html else {
                throw JSError.type("Invalid event handler receiver")
            }
            return node
        }
        for type in Self.globalEventHandlerTypes {
            interface.accessor(
                "on" + type,
                get: { [weak self] receiver in
                    guard let self else { return .null }
                    return try eventListeners.handler(type, on: target(self, receiver))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    try eventListeners.setHandler(type, on: target(self, receiver), to: value)
                }
            )
        }
    }

    func installEventProperties(on object: JSObject, for event: DOMEvent) {
        if let media = mediaEvents[ObjectIdentifier(event)] {
            object.defineAccessor("media", getter: { .string(media.media) })
            object.defineAccessor("matches", getter: { .boolean(media.matches) })
        }
        object.defineAccessor(
            "relatedTarget",
            getter: { [weak self] in self?.wrap(event.relatedTarget) ?? .null }
        )
    }
}
