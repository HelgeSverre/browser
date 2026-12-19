import CSS
import DOM
import JavaScript

struct StyleDeclarationBinding {
    var kind: CSSRule.Kind = .style
    let read: () -> CSSStyleDeclaration
    let write: (CSSStyleDeclaration) -> Void

    func replace(with source: String) {
        write(StyleSheet.inlineStyle(source, in: kind))
    }

    func set(property: String, value: String, priority: String) {
        if value.isEmpty {
            _ = remove(property: property)
            return
        }
        let important = priority.lowercased() == "important"
        guard priority.isEmpty || (kind != .fontFace && important),
            let value = StyleSheet.propertyValue(value, for: property, in: kind)
        else { return }
        write(read().setting(property: property, value: value, important: important))
    }

    func remove(property: String) -> String {
        let old = read().value(for: property)
        if !old.isEmpty || read().propertyNames.contains(property) {
            write(read().removing(property: property))
        }
        return old
    }
}

extension ScriptBridge {
    func installElementStyle(on object: JSObject, node: Node) {
        var cached: (text: String, value: CSSStyleDeclaration)?
        let binding = StyleDeclarationBinding(
            read: { [weak node] in
                let text = node?["style"] ?? ""
                if let cached, cached.text == text { return cached.value }
                let value = StyleSheet.inlineStyle(text)
                cached = (text, value)
                return value
            },
            write: { [weak self, weak node] value in
                guard let self, let node else { return }
                let text = value.cssText
                cached = (text, value)
                node.setAttribute("style", value: text)
                needsLayout = true
            }
        )
        installStyle(on: object, binding: binding)
    }

    func installStyle(on object: JSObject, binding: StyleDeclarationBinding) {
        var declaration: JSObject?
        object.defineAccessor(
            "style",
            getter: { [weak self] in
                if let declaration { return .object(declaration) }
                guard let self else { return .null }
                let result = makeStyleDeclaration(binding)
                declaration = result
                return .object(result)
            },
            setter: { value in binding.replace(with: value.description) }
        )
    }

    private func makeStyleDeclaration(_ binding: StyleDeclarationBinding) -> JSObject {
        let object = JSObject()
        object.defineAccessor("length", getter: { .number(Double(binding.read().propertyNames.count)) })
        object.defineAccessor(
            "cssText",
            getter: { .string(binding.read().cssText) },
            setter: { binding.replace(with: $0.description) }
        )
        object.defineHostFunction("getPropertyValue") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            return .string(binding.read().value(for: property.description))
        }
        object.defineHostFunction("getPropertyPriority") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            return .string(binding.read().priority(for: property.description))
        }
        object.defineHostFunction("setProperty") { [weak self] arguments in
            guard let self else { return .undefined }
            guard arguments.count >= 2 else { throw JSError.type("Missing property name or value") }
            let property = try context.string(arguments[0])
            // CSSOM uses LegacyNullToEmptyString for both strings. Only priority is optional.
            let value = if case .null = arguments[1] { "" } else { try context.string(arguments[1]) }
            let priority: String
            switch arguments.dropFirst(2).first ?? .undefined {
            case .null, .undefined: priority = ""
            case let argument: priority = try context.string(argument)
            }
            binding.set(property: property, value: value, priority: priority)
            return .undefined
        }
        object.defineHostFunction("removeProperty") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            return .string(binding.remove(property: property.description))
        }
        object.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing property index") }
            guard let self else { return .null }
            let index = Int(try context.int32(value))
            let names = binding.read().propertyNames
            return names.indices.contains(index) ? .string(names[index]) : .null
        }

        let properties = cssOMCommonProperties.union(binding.read().propertyNames)
        for name in properties {
            let setter: (JSValue) -> Void = { value in
                binding.set(property: name, value: value.description, priority: "")
            }
            for property in cssOMPropertyNames(name) {
                object.defineAccessor(
                    property,
                    getter: { .string(binding.read().value(for: name)) },
                    setter: setter
                )
            }
        }
        object.defineLiveProperties(
            keys: {
                let names = binding.read().propertyNames
                return names.indices.map(String.init) + names
            },
            value: { key in
                let names = binding.read().propertyNames
                if let index = Int(key), index >= 0, String(index) == key, names.indices.contains(index) {
                    return .string(names[index])
                }
                return names.contains(key) ? .string(binding.read().value(for: key)) : nil
            }
        )
        return object
    }
}

let cssOMCommonProperties: Set<String> = [
    "border", "padding", "box-sizing", "writing-mode", "inline-size", "block-size",
    "background-color", "border-bottom-color", "border-left-color", "border-right-color", "border-top-color",
    "color", "display", "float", "font-family", "font-size", "font-style", "font-weight", "height",
    "font-width", "font-stretch", "line-height",
    "margin-bottom", "margin-left", "margin-right", "margin-top", "opacity", "padding-bottom", "padding-left",
    "padding-right", "padding-top", "position", "text-wrap-mode", "visibility", "white-space",
    "white-space-collapse", "white-space-trim", "width", "z-index", "background-image",
    "image-rendering", "overflow", "overflow-x", "overflow-y", "content-visibility", "transform",
]

func cssOMPropertyNames(_ name: String) -> [String] {
    if name == "float" { return [name, "cssFloat"] }
    guard !name.hasPrefix("--"), name.contains("-") else { return [name] }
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
    return [result, name]
}
