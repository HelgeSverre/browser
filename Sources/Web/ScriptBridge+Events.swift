import DOM
import JavaScript

extension ScriptBridge {
    func wrap(_ event: DOMEvent) -> JSObject { events.wrap(event) }

    static let globalEventHandlerTypes = [
        "play", "playing", "pause", "ended", "error",
        "blur", "focus", "keydown", "keypress", "keyup", "load", "resize",
        "auxclick", "dblclick", "mousedown", "mouseenter", "mouseleave", "mousemove", "mouseout",
        "mouseover", "mouseup",
        "beforeinput", "input", "change", "click", "reset", "select", "selectionchange", "scroll",
        "copy", "cut", "paste",
    ]

    private static let contentHandlerNames = Set(globalEventHandlerTypes.map { "on" + $0 })

    static func hasContentHandler(_ element: Node) -> Bool {
        element.namespace == .html
            && element.attributeList.names.contains(where: contentHandlerNames.contains)
    }

    private func handlerTarget(_ type: String, on element: Node) -> DOMEventTarget? {
        if element.tag == "body" || element.tag == "frameset" {
            switch type {
            case "blur", "error", "focus", "load", "resize", "scroll":
                return element.nodeDocument === document ? windowTarget : nil
            default: break
            }
        }
        return element
    }

    func installContentHandlers(on element: Node) {
        guard element.namespace == .html, element.nodeDocument === document else { return }
        for name in element.attributeList.names where Self.contentHandlerNames.contains(name) {
            updateContentHandler(name, on: element)
        }
    }

    func updateContentHandler(_ name: String, on element: Node) {
        guard element.namespace == .html, Self.contentHandlerNames.contains(name) else { return }
        let type = String(name.dropFirst(2))
        guard let target = handlerTarget(type, on: element) else { return }
        guard let source = element[name] else {
            eventListeners.setHandler(type, on: target, to: .null)
            return
        }
        guard element.nodeDocument === document else { return }
        guard policy.allowsInlineEventHandler else {
            reportHandlerDiagnostic(.scriptPolicyRejected)
            return
        }
        eventListeners.setContentHandler(type, on: target) { [weak self] in
            self?.compileHandler(name, source: source, target: target)
        }
    }

    /// HTML §8.1.8.1. Resolve the form owner at first read or dispatch. A
    /// Window-reflected attribute uses the global environment alone.
    private func compileHandler(_ name: String, source: String, target: DOMEventTarget) -> JSValue? {
        var environments: [JSValue] = []
        if let element = target as? Node {
            guard element.nodeDocument === document else { return nil }
            environments.append(wrap(document))
            switch element.tag {
            case "button", "fieldset", "img", "input", "object", "output", "select", "textarea":
                if let form = element.formOwner { environments.append(wrap(form)) }
            default: break
            }
            environments.append(wrap(element))
        }
        do {
            let parameters =
                target === windowTarget && name == "onerror"
                ? "event, source, lineno, colno, error" : "event"
            return try context.compileFunction(
                name: name,
                parameters: parameters,
                body: source,
                objectEnvironments: environments
            )
        } catch JSError.syntax(let message) {
            reportHandlerSyntaxError(message)
        } catch {
            reportException(error)
        }
        return .null
    }

    private func reportHandlerSyntaxError(_ message: String) {
        guard !reportingHandlerError else { return }
        reportingHandlerError = true
        defer { reportingHandlerError = false }
        let info = ScriptErrorInfo(
            message: "SyntaxError: " + message,
            filename: location.url.absoluteString,
            line: 0,
            column: 0
        )
        do {
            let error = try context.rejectionValue(for: JSError.syntax(message))
            if try events.dispatchError(info, on: window, error: error) {
                reportHandlerDiagnostic(.scriptSyntaxFailure)
            }
        } catch {
            reportException(error)
        }
    }

    func installGlobalEventHandlers(on interface: JSHostInterface, document: Bool = false) {
        func target(_ bridge: ScriptBridge, _ receiver: JSValue, _ type: String) throws -> DOMEventTarget? {
            let node = try bridge.wrappedNode(from: receiver)
            guard document ? node.tag == "#document" : node.isElement && node.namespace == .html else {
                throw JSError.type("Invalid event handler receiver")
            }
            return bridge.handlerTarget(type, on: node)
        }
        for type in Self.globalEventHandlerTypes {
            interface.accessor(
                "on" + type,
                get: { [weak self] receiver in
                    guard let self, let node = try target(self, receiver, type) else { return .null }
                    return eventListeners.handler(type, on: node)
                },
                set: { [weak self] receiver, value in
                    guard let self, let node = try target(self, receiver, type) else { return }
                    eventListeners.setHandler(type, on: node, to: value)
                }
            )
        }
    }

    func installEventProperties(on object: JSObject, for event: DOMEvent) {
        if let keyboard = event.keyboard {
            object.defineAccessor("key", getter: { .string(keyboard.key) })
            object.defineAccessor("code", getter: { .string(keyboard.code) })
            object.defineAccessor("repeat", getter: { .boolean(keyboard.isRepeat) })
            let modifiers = keyboard.modifiers
            object.defineAccessor("metaKey", getter: { .boolean(modifiers.metaKey) })
            object.defineAccessor("shiftKey", getter: { .boolean(modifiers.shiftKey) })
            object.defineAccessor("ctrlKey", getter: { .boolean(modifiers.ctrlKey) })
            object.defineAccessor("altKey", getter: { .boolean(modifiers.altKey) })
        }
        if let media = mediaEvents[ObjectIdentifier(event)] {
            object.defineAccessor("media", getter: { .string(media.media) })
            object.defineAccessor("matches", getter: { .boolean(media.matches) })
        }
        guard event.mouse == nil, event.input == nil else { return }
        object.defineAccessor(
            "relatedTarget",
            getter: { [weak self] in self?.wrap(event.relatedTarget) ?? .null }
        )
    }
}
