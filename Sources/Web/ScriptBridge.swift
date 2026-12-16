import DOM
import Foundation
import HTML
import JavaScript
import Networking

/// Installs the browser host objects in a fresh realm per document.
final class ScriptBridge {
    enum ReadyState: String { case loading, interactive, complete }

    let context = JSContext()
    let document: Node
    let windowTarget = DOMEventTarget()
    private let window = JSObject()
    var readyState: ReadyState = .loading
    var listeners: [Listener: (target: DOMEventTarget, token: DOMEventListenerToken)] = [:]
    var reportException: () -> Void = {}
    let eventObjects = NSMapTable<DOMEvent, JSObject>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory)
    private var objects: [ObjectIdentifier: JSObject] = [:]
    let location: DocumentLocation
    var cookies: CookieView?
    var writes: [String] = []

    init(document: Node, url: URL) {
        self.document = document
        location = DocumentLocation(url: url)
        let host = JSObject()
        document.documentWindow = windowTarget
        objects[ObjectIdentifier(document)] = host
        objects[ObjectIdentifier(windowTarget)] = window
        context.setGlobal("document", value: .object(host))
        location.install(in: context, document: host, window: window)
        installListeners(on: host, target: document)
        installListeners(on: window, target: windowTarget)
        host.defineAccessor("defaultView", getter: { [weak window] in window.map(JSValue.object) ?? .null })
        host.defineAccessor("readyState", getter: { [weak self] in .string(self?.readyState.rawValue ?? "") })
        host.defineAccessor(
            "title", getter: { .string(document.documentTitle ?? "") },
            setter: { document.setDocumentTitle($0.description) })
        host.defineAccessor(
            "cookie", getter: { [weak self] in .string(self?.cookies?.value ?? "") },
            setter: { [weak self] value in
                guard let self else { return }
                writes.append(value.description)
                cookies?.set(value.description)
            })
        if let body = document.descendants.first(where: { $0.tag == "body" }) {
            host["body"] = wrap(body)
        }
        host.defineHostFunction("getElementById") { [weak self] args in
            guard let id = args.first?.description,
                let node = document.descendants.first(where: { $0["id"] == id })
            else { return .null }
            return self?.wrap(node) ?? .null
        }
    }

    func evaluate(_ source: String) throws { try context.evaluate(source) }

    func close() {
        for (listener, registration) in listeners {
            registration.target.removeEventListener(listener.type, token: registration.token)
        }
        listeners.removeAll()
        if document.documentWindow === windowTarget { document.documentWindow = nil }
        context.invalidate()
        eventObjects.removeAllObjects()
        objects.removeAll()
    }

    func wrap(_ target: DOMEventTarget?) -> JSValue {
        guard let target else { return .null }
        let id = ObjectIdentifier(target)
        if let cached = objects[id] { return .object(cached) }
        guard let node = target as? Node else { return .null }
        let object = JSObject()
        objects[id] = object
        installListeners(on: object, target: node)
        object.defineAccessor(
            "textContent", getter: { .string(node.textContent) },
            setter: { node.textContent = $0.description })
        for (key, attribute) in [("id", "id"), ("className", "class")] {
            object.defineAccessor(
                key, getter: { .string(node[attribute] ?? "") },
                setter: { node.attributes[attribute] = $0.description })
        }
        return .object(object)
    }
}
