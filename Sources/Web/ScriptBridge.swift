import DOM
import Foundation
import JavaScript
import Networking

/// Installs the browser host objects in a fresh realm per document.
final class ScriptBridge {
    private let context = JSContext()
    private var objects: [ObjectIdentifier: JSObject] = [:]
    let location: DocumentLocation
    var cookies: CookieView?
    var writes: [String] = []

    init(document: Node, url: URL) {
        location = DocumentLocation(url: url)
        let host = JSObject()
        context.setGlobal("document", value: .object(host))
        location.install(in: context, document: host)
        let title = document.descendants.first { $0.tag == "title" }
        host.defineAccessor(
            "title", getter: { .string(title?.textContent ?? "") },
            setter: { title?.textContent = $0.description })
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

    private func wrap(_ node: Node) -> JSValue {
        let id = ObjectIdentifier(node)
        if let cached = objects[id] { return .object(cached) }
        let object = JSObject()
        objects[id] = object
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
