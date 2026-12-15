import DOM
import JavaScript

/// Installs the browser host objects in a fresh realm per document.
final class ScriptBridge {
    private let context = JSContext()
    private var objects: [ObjectIdentifier:JSObject] = [:]
    var cookie = ""
    var writes: [String] = []

    init(document: Node) {
        let host = JSObject()
        context.setGlobal("document",value:.object(host))
        let title = document.descendants.first { $0.tag == "title" }
        host.defineAccessor("title",getter:{ .string(title?.textContent ?? "") },
                            setter:{ title?.textContent = $0.description })
        host.defineAccessor("cookie",getter:{ [weak self] in .string(self?.cookie ?? "") },
                            setter:{ [weak self] value in
            guard let self else { return }
            writes.append(value.description)
            if let pair = value.description.split(separator:";").first, let key = pair.split(separator:"=").first {
                var pairs = cookie.split(separator:";").map { $0.drop(while: { $0 == " " }) }
                pairs.removeAll { $0.hasPrefix(key + "=") }
                pairs.append(pair)
                cookie = pairs.joined(separator:"; ")
            }
        })
        if let body = document.descendants.first(where: { $0.tag == "body" }) {
            host["body"] = wrap(body)
        }
        context.setHostFunction("getElementById") { [weak self] args in
            guard let id = args.first?.description, let node = document.descendants.first(where:{ $0["id"] == id })
            else { return .null }
            return self?.wrap(node) ?? .null
        }
        host["getElementById"] = try? context.evaluate("getElementById")
    }

    func evaluate(_ source:String) throws { try context.evaluate(source) }

    private func wrap(_ node: Node) -> JSValue {
        let id = ObjectIdentifier(node)
        if let cached = objects[id] { return .object(cached) }
        let object = JSObject()
        objects[id] = object
        object.defineAccessor("textContent", getter:{ .string(node.textContent) },setter:{ node.textContent = $0.description })
        for (key,attribute) in [("id","id"),("className","class")] {
            object.defineAccessor(key,getter:{ .string(node[attribute] ?? "") },setter:{ node.attributes[attribute] = $0.description })
        }
        return .object(object)
    }
}
