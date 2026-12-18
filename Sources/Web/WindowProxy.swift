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
private final class WindowProxy {
    private weak var bridge: ScriptBridge?
    private weak var target: WindowIdentity?
    private weak var object: JSObject?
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
        let destination = self.destination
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
        guard let bridge, let document = destination, document.origin == bridge.windowDocument.origin
        else { return nil }
        return document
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
        let address = try bridge.context.string(value)
        guard let url = try WindowOpenRequest.resolve(address, from: bridge) else { return }
        // String conversion can detach or navigate the window.
        guard accessibleDocument === document else {
            throw JSHostException("SecurityError", "Inactive window location")
        }
        document.window.navigate(to: url, from: bridge, replace: replace)
    }

    private func locationObject(for document: WindowDocument, in context: JSContext) -> JSObject {
        if locationDocument === document, let location { return location }
        let object = JSObject()
        let current: () throws -> LocationComponents = { [weak self, weak document] in
            guard let self, let document, accessibleDocument === document,
                let url = document.currentURL
            else { throw JSHostException("SecurityError", "Inactive window location") }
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
        let wrapper = try context.makeHostProxy(
            keys: {
                let sameOrigin = self.accessibleDocument != nil
                return (self.destination?.frames.indices.map(String.init) ?? [])
                    + [
                        "window", "self", "frames", "length", "parent", "top", "opener", "closed",
                        "postMessage", "close",
                    ]
                    + (sameOrigin ? ["origin", "DOMException", "fetch", "location"] : [])
                    + (sameOrigin && self.object?.hostState is InitialWindowEvents
                        ? ["onload", "addEventListener", "removeEventListener"] : [])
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
                case "postMessage": return .object(send)
                case "then": return nil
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
                    case "location": return .object(self.locationObject(for: document, in: bridge.context))
                    case "onload", "addEventListener", "removeEventListener":
                        guard let events = self.object?.hostState as? InitialWindowEvents else { return nil }
                        if key == "onload" { return events.listeners.handler("load", on: events.target) }
                        return .object(key == "addEventListener" ? add : remove)
                    case "fetch": return .object(self.fetchMethod(for: document, in: bridge))
                    case "DOMException":
                        return self.exceptionType(for: document).map { .object($0.constructor) }
                    case "origin": return .string(document.origin.serialized)
                    default: return nil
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
                case "onload":
                    guard let events = object?.hostState as? InitialWindowEvents else { return false }
                    events.listeners.setHandler("load", on: events.target, to: value)
                default: return false
                }
                return true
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
        let object = try WindowProxy(bridge: self, target: identity).make(in: context)
        windowProxies.setObject(object, forKey: identity)
        return .object(object)
    }

    func installFramePrototype(_ interface: JSHostInterface) {
        reflectString("allow", on: interface, kind: .webHTMLIFrameElement)
        interface.getter("contentWindow") { [weak self] receiver in
            guard let self else { return .null }
            let node = try wrappedElement(receiver, as: .webHTMLIFrameElement)
            guard let identity = frameWindow?(node) else { return .null }
            return try proxy(for: identity)
        }
    }
}
