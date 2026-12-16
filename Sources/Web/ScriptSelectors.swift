import CSS
import DOM
import JavaScript

extension ScriptBridge {
    func installSelectors(on object: JSObject, scope: Node) {
        defineMethod("querySelector", on: object) { [weak self, weak scope] arguments in
            guard let self, let scope else { return .null }
            let selector = try selector(from: arguments)
            return scope.descendants.first { selector.matches($0, scope: scope) }.map(wrap) ?? .null
        }
        defineMethod("querySelectorAll", on: object) { [weak self, weak scope] arguments in
            guard let self, let scope else { return .object(JSObject()) }
            let selector = try selector(from: arguments)
            return makeStaticNodeList(scope.descendants.filter { selector.matches($0, scope: scope) })
        }
        guard scope.tag != "#document" else { return }
        defineMethod("matches", on: object) { [weak self, weak scope] arguments in
            guard let self, let scope else { return .boolean(false) }
            return .boolean(try selector(from: arguments).matches(scope, scope: scope))
        }
        defineMethod("closest", on: object) { [weak self, weak scope] arguments in
            guard let self, let scope else { return .null }
            let selector = try selector(from: arguments)
            var candidate: Node? = scope
            while let node = candidate {
                if selector.matches(node, scope: scope) { return self.wrap(node) }
                candidate = node.parent
            }
            return .null
        }
    }

    private func selector(from arguments: [JSValue]) throws -> ElementSelector {
        guard let source = arguments.first?.description else { throw JSError.type("Missing selector") }
        guard let selector = ElementSelector(validating: source) else {
            throw JSError.syntax("invalid selector")
        }
        return selector
    }

    private func makeStaticNodeList(_ nodes: [Node]) -> JSValue {
        let list = JSObject()
        list.defineAccessor("length", getter: { .number(Double(nodes.count)) })
        for (index, node) in nodes.enumerated() {
            list.defineAccessor(String(index), getter: { [weak self] in self?.wrap(node) ?? .undefined })
        }
        list.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing index") }
            guard let self else { return .null }
            let index = Int(try context.int32(value))
            guard nodes.indices.contains(index) else { return .null }
            return wrap(nodes[index])
        }
        return .object(list)
    }
}
