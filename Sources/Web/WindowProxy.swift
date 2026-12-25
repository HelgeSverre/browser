import DOM
import Foundation
import JavaScript
import Networking

/// The initial about:blank document's listeners are local to the opener.
/// The browser delivers only the first same-origin load to this target.
private final class InitialWindowEvents: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners

    init(in bridge: ScriptBridge) {
        listeners = bridge.eventListeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }
}

/// A local view is never a reference to the other interpreter's global. Recheck
/// access on every operation, including calls through a previously saved method.
final class WindowProxy {
    private weak var bridge: ScriptBridge?
    private weak var target: WindowIdentity?
    private(set) weak var object: JSObject?
    /// Set once the frame is gone, when its last same-origin document stays readable.
    var hold: RealmHold? {
        get { object?.foreignReference?.hold as? RealmHold }
        set { object?.foreignReference = newValue.map { JSForeignReference(hold: $0) } }
    }
    private weak var lastDocument: WindowDocument?
    private var exceptions: JSHostExceptionType?
    private weak var fetchDocument: WindowDocument?
    private var fetch: JSObject?
    private weak var locationDocument: WindowDocument?
    private var location: JSObject?

    private var destination: WindowDocument? {
        guard let target else { return nil }
        return bridge?.windowDocument.window.resolve(target)
    }

    private func postMessage(_ arguments: [JSValue]) throws -> JSValue {
        guard let bridge else { return .undefined }
        let destination = target.flatMap { bridge.frames?.parsingChild($0) } ?? self.destination
        let type = exceptionType(for: destination)
        do {
            try bridge.postMessage(arguments, to: destination)
        } catch let error as JSHostException {
            throw type?.error(error) ?? error
        }
        return .undefined
    }

    init(bridge: ScriptBridge, target: WindowIdentity) {
        self.bridge = bridge
        self.target = target
    }

    private func exceptionType(for document: WindowDocument?) -> JSHostExceptionType? {
        guard let bridge, let document, document.origin == bridge.windowDocument.origin else { return nil }
        if lastDocument !== document {
            lastDocument = document
            exceptions = DOMException.install(in: bridge.context, publish: false)
        }
        return exceptions
    }

    private var accessibleDocument: WindowDocument? {
        guard let bridge, let document = destination ?? hold?.page?.windowDocument,
            document.origin == bridge.windowDocument.origin
        else { return nil }
        return document
    }

    private func page(showing document: WindowDocument) -> Page? {
        if let page = hold?.page, page.windowDocument === document { return page }
        return bridge?.frames?.resolve(document)
    }

    private func realm(of document: WindowDocument) throws -> ScriptBridge? {
        if let page = hold?.page, page.windowDocument === document { return page.windowRealm }
        return try bridge?.frames?.realm(for: document)
    }

    private func fetchMethod(for document: WindowDocument, in bridge: ScriptBridge) -> JSObject {
        if fetchDocument === document, let fetch { return fetch }
        let method = bridge.fetches.makeFetch(in: bridge.context, client: document.fetchClient) {
            [weak bridge, weak document] in
            // Argument conversion can execute script and remove the frame.
            guard let bridge, let document,
                bridge.windowDocument.window.resolve(document.window) === document,
                document.origin == bridge.windowDocument.origin
            else { throw JSError.type("The document is no longer active") }
            return try document.fetchClient.settings()
        }
        fetchDocument = document
        fetch = method
        return method
    }

    private func checkAccess() throws {
        guard accessibleDocument != nil else {
            throw JSHostException("SecurityError", "Cross-origin window access")
        }
    }

    private func navigate(_ value: JSValue, in document: WindowDocument, replace: Bool) throws {
        guard let bridge, accessibleDocument === document else {
            throw JSHostException("SecurityError", "Inactive window location")
        }
        // HTML §7.2.4. The location of a removed frame has no document to navigate.
        guard destination != nil else { return }
        let address = try bridge.context.string(value)
        guard let url = try WindowOpenRequest.resolve(address, from: bridge) else { return }
        // String conversion can detach or navigate the window.
        guard accessibleDocument === document else {
            throw JSHostException("SecurityError", "Inactive window location")
        }
        document.window.navigate(to: url, from: bridge, replace: replace)
    }

    private func locationObject(for document: WindowDocument, in bridge: ScriptBridge) -> JSObject {
        if locationDocument === document, let location { return location }
        let context = bridge.context
        let object = context.makeHostObject(prototype: bridge.locationPrototype)
        let current: () throws -> LocationComponents = { [weak self, weak document] in
            guard let self, let document, accessibleDocument === document else {
                throw JSHostException("SecurityError", "Inactive window location")
            }
            guard destination != nil else {
                return LocationComponents(URL(string: "about:blank")!, initialHref: "about:blank")
            }
            guard let url = document.currentURL else {
                throw JSHostException("SecurityError", "Inactive window location")
            }
            return LocationComponents(url, initialHref: document.initialHref)
        }
        let change: (JSValue, Bool) throws -> Void = { [weak self, weak document] value, replace in
            guard let self, let document else {
                throw JSHostException("SecurityError", "Inactive window location")
            }
            try navigate(value, in: document, replace: replace)
        }
        object.defineThrowingAccessor(
            "href",
            getter: { .string(try current().href) },
            setter: { try change($0, false) }
        )
        for (name, field) in LocationComponents.readOnlyFields + [("hash", \.hash)] {
            object.defineThrowingAccessor(name) { .string(try current()[keyPath: field]) }
        }
        let ancestors = bridge.stringLists.make(
            { [weak self, weak document] in self?.destination == nil ? [] : document?.ancestorOrigins ?? [] },
            in: context
        )
        object.defineThrowingAccessor("ancestorOrigins") {
            _ = try current()
            return .object(ancestors)
        }
        object["toString"] = .object(
            context.makeHostFunction("toString", length: 0) { _ in
                .string(try current().href)
            }
        )
        for name in ["assign", "replace"] {
            object[name] = .object(
                context.makeHostFunction(name, length: 1) { arguments in
                    guard let input = arguments.first else { throw JSError.type("Missing URL argument") }
                    try change(input, name == "replace")
                    return .undefined
                }
            )
        }
        object["reload"] = .object(
            context.makeHostFunction("reload", length: 0) { [weak self, weak document] _ in
                guard let self, let document, accessibleDocument === document else {
                    throw JSHostException("SecurityError", "Inactive window location")
                }
                guard destination != nil else { return .undefined }
                if let targetPage = page(showing: document) {
                    targetPage.location.pending = .reload
                }
                return .undefined
            }
        )
        locationDocument = document
        location = object
        return object
    }

    func make(in context: JSContext) throws -> JSObject {
        let send = context.makeHostFunction("postMessage", length: 1, postMessage)
        let close = context.makeHostFunction("close", length: 0) { [self] _ in
            if let bridge { target?.requestClose(from: bridge.windowDocument) }
            return .undefined
        }
        let focus = context.makeHostFunction("focus", length: 0) { _ in .undefined }
        let blur = context.makeHostFunction("blur", length: 0) { _ in .undefined }
        func listener(_ name: String, adding: Bool) -> JSObject {
            context.makeHostFunction(name, length: 2) { [self] arguments in
                try checkAccess()
                guard let events = object?.hostState as? InitialWindowEvents else { return .undefined }
                try events.listeners.update(arguments, on: events.target, adding: adding)
                return .undefined
            }
        }
        let add = listener("addEventListener", adding: true)
        let remove = listener("removeEventListener", adding: false)
        let shared = [
            "window", "self", "frames", "length", "parent", "top", "opener", "closed", "postMessage",
            "close", "focus", "blur",
        ]
        let local = ["origin", "DOMException", "fetch", "location"]
        let initial = ["onload", "addEventListener", "removeEventListener"]
        let wrapper = try context.makeHostProxy(
            keys: {
                var keys = (self.destination?.frames.indices.map(String.init) ?? []) + shared
                guard let document = self.accessibleDocument else { return keys }
                keys += local
                if self.object?.hostState is InitialWindowEvents { keys += initial }
                if self.page(showing: document) != nil {
                    keys += ["document", "frameElement"]
                    if let source = try self.realm(of: document) {
                        keys += source.context.globalPropertyNames
                    }
                }
                var seen = Set<JSString>()
                return keys.filter { seen.insert(JSString($0)).inserted }
            },
            has: { key in
                if shared.contains(key) { return true }
                if let index = JSObject.arrayIndex(key),
                    self.destination?.frames.indices.contains(index) == true
                {
                    return true
                }
                guard let document = self.accessibleDocument else {
                    if key == "then" { return false }
                    throw JSHostException("SecurityError", "Cross-origin window access")
                }
                if local.contains(key)
                    || (self.object?.hostState is InitialWindowEvents && initial.contains(key))
                {
                    return true
                }
                guard self.page(showing: document) != nil else { return false }
                if key == "document" || key == "frameElement" { return true }
                guard let source = try self.realm(of: document) else { return false }
                return try source.context.hasProperty(key, of: .object(source.window))
            },
            read: { key in
                guard let bridge = self.bridge else { return nil }
                switch key {
                case "window", "self", "frames": return self.object.map(JSValue.object)
                case "parent", "top":
                    guard let target = self.target, self.destination != nil else { return .null }
                    return try bridge.proxy(for: key == "top" ? target.top : target.parent ?? target)
                case "length": return .number(Double(self.destination?.frames.count ?? 0))
                case "opener":
                    guard let document = self.destination,
                        let opener = bridge.windowDocument.opener(of: document)
                    else { return .null }
                    return try bridge.proxy(for: opener)
                case "closed":
                    return .boolean(
                        self.destination == nil || bridge.windowDocument.hasRequestedClose(of: self.target)
                    )
                case "close": return .object(close)
                case "focus": return .object(focus)
                case "blur": return .object(blur)
                case "postMessage": return .object(send)
                case "then" where self.accessibleDocument == nil: return nil
                default:
                    if let index = JSObject.arrayIndex(key), let frames = self.destination?.frames,
                        frames.indices.contains(index)
                    {
                        return try bridge.proxy(for: frames[index])
                    }
                    guard let document = self.accessibleDocument else {
                        throw JSHostException("SecurityError", "Cross-origin window access")
                    }
                    switch key {
                    case "location": return .object(self.locationObject(for: document, in: bridge))
                    case "document":
                        guard let page = self.page(showing: document) else { return nil }
                        return bridge.wrapFrameDocument(page)
                    case "frameElement": return bridge.wrap(self.page(showing: document)?.frameElement)
                    case _ where self.object?.hostState is InitialWindowEvents && initial.contains(key):
                        guard let events = self.object?.hostState as? InitialWindowEvents else { return nil }
                        if key == "onload" { return events.listeners.handler("load", on: events.target) }
                        return .object(key == "addEventListener" ? add : remove)
                    case "fetch": return .object(self.fetchMethod(for: document, in: bridge))
                    case "DOMException":
                        return self.exceptionType(for: document).map { .object($0.constructor) }
                    case "origin": return .string(document.origin.serialized)
                    default:
                        guard let source = try self.realm(of: document) else { return nil }
                        return try bridge.readGlobal(key, from: source)
                    }
                }
            },
            checkWrite: checkAccess,
            write: { [self] key, value in
                guard let document = accessibleDocument else { return false }
                switch key {
                case "location":
                    try navigate(value, in: document, replace: false)
                case "opener":
                    guard case .null = value, let bridge else { return false }
                    bridge.windowDocument.disownOpener(of: document)
                case "onload" where object?.hostState is InitialWindowEvents:
                    guard let events = object?.hostState as? InitialWindowEvents else { return false }
                    events.listeners.setHandler("load", on: events.target, to: value)
                case "window", "self", "frames", "parent", "top", "length", "closed", "document",
                    "frameElement":
                    return false
                default:
                    guard let bridge, let source = try realm(of: document) else {
                        return false
                    }
                    return try bridge.writeGlobal(key, to: source, value: value)
                }
                return true
            },
            base: { [self] key in
                if let key,
                    shared.contains(key) || local.contains(key) || JSObject.arrayIndex(key) != nil
                        || ["document", "frameElement"].contains(key)
                        || (object?.hostState is InitialWindowEvents && initial.contains(key))
                {
                    return nil
                }
                guard let bridge, let document = accessibleDocument, let source = try realm(of: document)
                else { return nil }
                return try bridge.globalView(of: source)
            }
        )
        if let bridge, accessibleDocument?.initialHref != nil {
            wrapper.hostState = InitialWindowEvents(in: bridge)
        }
        object = wrapper
        return wrapper
    }
}

extension ScriptBridge {
    private static let windowProxyMarker = JSHostSlot("windowProxy")

    func discardAuxiliaryListeners(_ identity: WindowIdentity) {
        guard let wrapper = windowProxies.object(forKey: identity),
            let events = wrapper.hostState as? InitialWindowEvents
        else { return }
        events.listeners.removeAll()
        wrapper.hostState = nil
    }

    func deliverAuxiliaryLoad(_ identity: WindowIdentity) throws {
        guard let wrapper = windowProxies.object(forKey: identity),
            wrapper.hostState is InitialWindowEvents
        else { return }
        defer { discardAuxiliaryListeners(identity) }
        guard identity.active?.origin == windowDocument.origin else { return }
        try events.dispatch(DOMEvent(type: "load"), on: wrapper)
    }

    func proxy(for identity: WindowIdentity) throws -> JSValue {
        if identity === windowDocument.window { return .object(window) }
        if let cached = windowProxies.object(forKey: identity) { return .object(cached) }
        if let object = windowViews.object(forKey: identity)?.object { return .object(object) }
        let view = WindowProxy(bridge: self, target: identity)
        let object = try view.make(in: context)
        windowViews.setObject(view, forKey: identity)
        Self.windowProxyMarker[object] = .boolean(true)
        windowProxies.setObject(object, forKey: identity)
        return .object(object)
    }

    /// Forgets the window of a removed frame, and returns its proxy if a script still has it.
    func releaseProxy(for identity: WindowIdentity) -> WindowProxy? {
        windowProxies.removeObject(forKey: identity)
        return windowViews.object(forKey: identity)
    }

    static func isWindowProxy(_ object: JSObject) -> Bool {
        windowProxyMarker[object] != nil
    }

    func installFramePrototype(_ interface: JSHostInterface, kind: WebInterface) {
        if kind == .webHTMLIFrameElement {
            reflectString("allow", on: interface, kind: kind)
            installFrameContent(on: interface)
        }
        interface.getter("contentWindow") { [weak self] receiver in
            guard let self else { return .null }
            let node = try wrappedElement(receiver, as: kind)
            guard let identity = frames?.window(of: node) else { return .null }
            return try proxy(for: identity)
        }
        interface.getter("contentDocument") { [weak self] receiver in
            guard let self else { return .null }
            let node = try wrappedElement(receiver, as: kind)
            guard let identity = frames?.window(of: node), let document = identity.active,
                let page = frames?.resolve(document)
            else { return .null }
            return wrapFrameDocument(page)
        }
    }

    private func installFrameContent(on interface: JSHostInterface) {
        interface.accessor(
            "srcdoc",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try wrappedElement(receiver, as: .webHTMLIFrameElement)["srcdoc"] ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLIFrameElement)
                let text = try trustedTypes.enforce(.html, sink: "HTMLIFrameElement srcdoc", value: value)
                guard node["srcdoc"] != text else { return }
                node.setAttribute("srcdoc", value: text)
                needsLayout = true
            }
        )
        installTokenList(
            "sandbox",
            attribute: "sandbox",
            supported: FrameSandbox.supportedTokens,
            on: interface
        ) { [weak self] in try self?.wrappedElement($0, as: .webHTMLIFrameElement) }
    }
}
