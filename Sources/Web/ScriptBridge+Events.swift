import DOM
import JavaScript

extension ScriptBridge {
    func wrap(_ event: DOMEvent) -> JSObject { events.wrap(event) }

    static let globalEventHandlerTypes = [
        "play", "playing", "pause", "ended", "error", "fullscreenchange", "fullscreenerror", "abort",
        "canplay", "canplaythrough",
        "durationchange", "emptied", "loadeddata", "loadedmetadata", "loadstart", "progress",
        "ratechange", "seeked", "seeking", "stalled", "suspend", "timeupdate", "volumechange", "waiting",
        "blur", "focus", "keydown", "keypress", "keyup", "load", "resize",
        "auxclick", "contextmenu", "dblclick", "mousedown", "mouseenter", "mouseleave", "mousemove",
        "mouseout",
        "mouseover", "mouseup", "wheel", "mousewheel",
        "gotpointercapture", "lostpointercapture", "pointercancel", "pointerdown", "pointerenter",
        "pointerleave", "pointermove", "pointerout", "pointerover", "pointerup",
        "beforeinput", "input", "change", "click", "reset", "invalid", "submit", "formdata", "select",
        "cancel", "close", "beforetoggle", "toggle", "command",
        "selectionchange", "selectstart", "scroll", "scrollend", "securitypolicyviolation",
        "copy", "cut", "paste", "slotchange",
        "drag", "dragend", "dragenter", "dragleave", "dragover", "dragstart", "drop",
        "compositionstart", "compositionupdate", "compositionend",
        "animationstart", "animationiteration", "animationend", "animationcancel",
        "transitionrun", "transitionstart", "transitionend", "transitioncancel",
    ]

    /// HTML §8.1.8.2.1, WindowEventHandlers. `body` and `frameset` reflect them onto their window.
    /// The pagereveal and pageswap events have no source here.
    static let windowEventHandlerTypes = [
        "afterprint", "beforeprint", "beforeunload", "hashchange", "languagechange", "message",
        "messageerror", "offline", "online", "pagehide", "pageshow", "popstate", "rejectionhandled",
        "storage", "unhandledrejection", "unload",
    ]

    private static let documentEventHandlerTypes =
        globalEventHandlerTypes + ["readystatechange", "visibilitychange"]
    private static let elementEventHandlerSchema = JSLazyPropertySchema(
        globalEventHandlerTypes.map { JSString("on" + $0) }
    )
    private static let documentEventHandlerSchema = JSLazyPropertySchema(
        documentEventHandlerTypes.map { JSString("on" + $0) }
    )
    static let contentHandlerNames = Set(globalEventHandlerTypes.map { "on" + $0 })
    private static let windowContentHandlerNames = Set(windowEventHandlerTypes.map { "on" + $0 })

    private static func reflectsWindowHandlers(_ element: Node) -> Bool {
        element.namespace == .html && (element.tag == "body" || element.tag == "frameset")
    }

    private static func isContentHandler(_ name: String, on element: Node) -> Bool {
        name.utf8.starts(with: "on".utf8)
            && (contentHandlerNames.contains(name)
                || reflectsWindowHandlers(element) && windowContentHandlerNames.contains(name))
    }

    static func hasContentHandler(_ element: Node) -> Bool {
        guard element.namespace == .html || element.namespace == .svg else { return false }
        for entry in element.attributeList.entries where entry.name.prefix == nil {
            if isContentHandler(entry.name.localName, on: element) { return true }
        }
        return false
    }

    private func handlerTarget(_ type: String, on element: Node) -> DOMEventTarget? {
        guard Self.reflectsWindowHandlers(element) else { return element }
        switch type {
        case "blur", "error", "focus", "load", "resize", "scroll": break
        default: guard Self.windowEventHandlerTypes.contains(type) else { return element }
        }
        return element.nodeDocument === document ? windowTarget : nil
    }

    func installContentHandlers(on element: Node) {
        guard element.namespace == .html || element.namespace == .svg, element.nodeDocument === document
        else { return }
        for entry in element.attributeList.entries where entry.name.prefix == nil {
            let name = entry.name.localName
            if Self.isContentHandler(name, on: element) {
                updateContentHandler(name, on: element)
            }
        }
    }

    func updateContentHandler(_ name: String, on element: Node) {
        guard permitsDocumentScripts, element.namespace == .html || element.namespace == .svg,
            Self.isContentHandler(name, on: element)
        else { return }
        let type = String(name.dropFirst(2))
        guard let target = handlerTarget(type, on: element) else { return }
        guard let source = element[name] else {
            eventListeners.setHandler(type, on: target, to: .null)
            return
        }
        guard element.nodeDocument === document else { return }
        guard policy.allowsInlineEventHandler else {
            reportHandlerDiagnostic(.scriptPolicyRejected)
            reportInlineViolation(of: "script-src-attr", source: source, element: element)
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
            if element.namespace == .html {
                switch element.tag {
                case "button", "fieldset", "img", "input", "object", "output", "select", "textarea":
                    if let form = element.formOwner { environments.append(wrap(form)) }
                default: break
                }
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
        let info = ScriptErrorInfo(
            message: "SyntaxError: " + message,
            filename: location.url.absoluteString,
            line: 0,
            column: 0
        )
        do {
            let error = try context.rejectionValue(for: JSError.syntax(message))
            if try dispatchWindowError(info, error: error) {
                reportHandlerDiagnostic(.scriptSyntaxFailure)
            }
        } catch {
            reportException(error)
        }
    }

    func installGlobalEventHandlers(
        on interface: JSHostInterface,
        document: Bool = false,
        namespace: NodeNamespace = .html
    ) {
        func target(_ bridge: ScriptBridge, _ receiver: JSValue, _ type: String) throws -> DOMEventTarget? {
            let node = try bridge.wrappedNode(from: receiver)
            guard document ? node.tag == "#document" : node.isElement && node.namespace == namespace else {
                throw JSError.type("Invalid event handler receiver")
            }
            return bridge.handlerTarget(type, on: node)
        }
        let types = document ? Self.documentEventHandlerTypes : Self.globalEventHandlerTypes
        let schema = document ? Self.documentEventHandlerSchema : Self.elementEventHandlerSchema
        interface.lazyAccessors(
            schema: schema,
            get: { [weak self] index, receiver in
                let type = types[index]
                guard let self, let node = try target(self, receiver, type) else { return .null }
                return eventListeners.handler(type, on: node)
            },
            set: { [weak self] index, receiver, value in
                let type = types[index]
                guard let self, let node = try target(self, receiver, type) else { return }
                eventListeners.setHandler(type, on: node, to: value)
            }
        )
    }

    func installWindowEventHandlers(on interface: JSHostInterface, kind: WebInterface) {
        for type in Self.windowEventHandlerTypes {
            interface.accessor(
                "on" + type,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let element = try wrappedElement(receiver, as: kind)
                    guard let target = handlerTarget(type, on: element) else { return .null }
                    return eventListeners.handler(type, on: target)
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let element = try wrappedElement(receiver, as: kind)
                    guard let target = handlerTarget(type, on: element) else { return }
                    eventListeners.setHandler(type, on: target, to: value)
                }
            )
        }
    }
}
