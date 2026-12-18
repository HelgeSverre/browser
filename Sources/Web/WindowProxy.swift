import DOM
import Foundation
import JavaScript
import Networking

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

    private var sameOrigin: Bool {
        guard let bridge else { return false }
        return destination?.origin == bridge.windowDocument.origin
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
        guard sameOrigin else { throw JSHostException("SecurityError", "Cross-origin window access") }
    }

    func make(in context: JSContext) throws -> JSObject {
        let send = context.makeHostFunction("postMessage", length: 1, postMessage)
        let wrapper = try context.makeReadOnlyHostProxy(
            keys: {
                (self.destination?.frames.indices.map(String.init) ?? [])
                    + [
                        "window", "self", "frames", "length", "parent", "top", "opener", "closed",
                        "postMessage",
                    ]
                    + (self.sameOrigin ? ["origin", "DOMException", "fetch"] : [])
            },
            read: { key in
                guard let bridge = self.bridge else { return nil }
                switch key {
                case "window", "self", "frames": return self.object.map(JSValue.object)
                case "parent", "top":
                    guard let target = self.target, self.destination != nil else { return .null }
                    return try bridge.proxy(for: key == "top" ? target.top : target.parent ?? target)
                case "length": return .number(Double(self.destination?.frames.count ?? 0))
                case "opener": return .null
                case "closed": return .boolean(self.destination == nil)
                case "postMessage": return .object(send)
                case "then": return nil
                default:
                    if let index = JSObject.arrayIndex(key), let frames = self.destination?.frames,
                        frames.indices.contains(index)
                    {
                        return try bridge.proxy(for: frames[index])
                    }
                    guard let document = self.destination, document.origin == bridge.windowDocument.origin
                    else {
                        throw JSHostException("SecurityError", "Cross-origin window access")
                    }
                    switch key {
                    case "fetch": return .object(self.fetchMethod(for: document, in: bridge))
                    case "DOMException":
                        return self.exceptionType(for: document).map { .object($0.constructor) }
                    case "origin": return .string(document.origin.serialized)
                    default: return nil
                    }
                }
            },
            checkWrite: checkAccess
        )
        object = wrapper
        return wrapper
    }
}

extension ScriptBridge {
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
