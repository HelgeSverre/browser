import CSS
import DOM
import JavaScript

extension ScriptBridge {
    /// Installs the document's live, same-document stylesheet list. Linked
    /// sheets and grouped rules are deliberately absent until their origin,
    /// resource policy, and CSSOM grouping interfaces can be represented.
    func installStyleSheets(on documentObject: JSObject) {
        documentObject.defineAccessor(
            "styleSheets",
            getter: { [weak self] in
                guard let self else { return .null }
                let styles = document.descendants.filter { $0.tag == "style" }
                return makeRuleList(styles.map(styleSheet(for:)))
            }
        )
    }

    func installStyleSheet(on object: JSObject, node: Node) {
        object.defineAccessor(
            "sheet",
            getter: { [weak self, weak node] in
                guard let self, let node else { return .null }
                return styleSheet(for: node)
            }
        )
    }

    private func styleSheet(for node: Node) -> JSValue {
        let identifier = ObjectIdentifier(node)
        if let cached = styleSheetObjects[identifier] { return .object(cached) }

        let object = JSObject()
        styleSheetObjects[identifier] = object
        let rules = StyleSheet.cssRules(in: node.textContent, viewportWidth: viewportWidth)
        let ruleObjects = rules.map(makeStyleRule)
        let list = makeRuleList(ruleObjects.map(JSValue.object))
        object.defineAccessor("cssRules", getter: { list })
        object.defineAccessor("rules", getter: { list })
        object.defineAccessor(
            "ownerNode",
            getter: { [weak self, weak node] in
                self?.wrap(node) ?? .null
            }
        )
        object.defineAccessor("href", getter: { .null })
        object.defineAccessor("disabled", getter: { .boolean(false) })
        return .object(object)
    }

    private func makeStyleRule(_ rule: CSSStyleRule) -> JSObject {
        let object = JSObject()
        let declaration = makeStyleDeclaration(rule.style)
        object.defineAccessor("type", getter: { .number(1) })
        object.defineAccessor("selectorText", getter: { .string(rule.selectorText) })
        object.defineAccessor("style", getter: { .object(declaration) })
        return object
    }

    private func makeStyleDeclaration(_ declaration: CSSStyleDeclaration) -> JSObject {
        let object = JSObject()
        let names = declaration.propertyNames
        object.defineAccessor("length", getter: { .number(Double(names.count)) })
        object.defineAccessor(
            "cssText",
            getter: {
                .string(
                    names.map { name in
                        let suffix = declaration.priority(for: name).isEmpty ? "" : " !important"
                        return "\(name): \(declaration.value(for: name))\(suffix);"
                    }.joined(separator: " ")
                )
            }
        )
        object.defineHostFunction("getPropertyValue") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            return .string(declaration.value(for: property.description))
        }
        object.defineHostFunction("getPropertyPriority") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            return .string(declaration.priority(for: property.description))
        }
        object.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing property index") }
            guard let self else { return .null }
            let index = Int(try context.int32(value))
            guard names.indices.contains(index) else { return .null }
            return .string(names[index])
        }
        for name in names {
            let property = cssOMPropertyName(name)
            object.defineAccessor(property, getter: { .string(declaration.value(for: name)) })
            if property != name {
                object.defineAccessor(name, getter: { .string(declaration.value(for: name)) })
            }
        }
        return object
    }

    private func makeRuleList(_ entries: [JSValue]) -> JSValue {
        let list = JSObject()
        list.defineAccessor("length", getter: { .number(Double(entries.count)) })
        for (index, entry) in entries.enumerated() {
            list.defineAccessor(String(index), getter: { entry })
        }
        list.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing index") }
            guard let self else { return .null }
            let index = Int(try context.int32(value))
            return entries.indices.contains(index) ? entries[index] : .null
        }
        return .object(list)
    }
}

private func cssOMPropertyName(_ name: String) -> String {
    guard !name.hasPrefix("--") else { return name }
    var result = ""
    var uppercaseNext = false
    for character in name {
        if character == "-" {
            uppercaseNext = true
        } else if uppercaseNext {
            result.append(String(character).uppercased())
            uppercaseNext = false
        } else {
            result.append(character)
        }
    }
    return result
}
