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

private final class StyleDeclarationState {
    let binding: StyleDeclarationBinding

    init(_ binding: StyleDeclarationBinding) {
        self.binding = binding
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
                styleAttributesChanged = true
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
            setter: { [weak self] value in
                let text: String
                if case .null = value {
                    text = ""
                } else {
                    text = (try? self?.context.string(value)) ?? value.description
                }
                binding.replace(with: text)
            }
        )
    }

    func sharedStyleDeclarationPrototype() -> JSObject {
        if let styleDeclarationPrototype { return styleDeclarationPrototype }
        func binding(from receiver: JSValue) throws -> StyleDeclarationBinding {
            guard case .object(let object) = receiver,
                let state = object.hostState as? StyleDeclarationState
            else {
                throw JSError.type("Expected a CSSStyleDeclaration")
            }
            return state.binding
        }
        func legacyNullToEmptyString(_ value: JSValue, in context: JSContext) throws -> String {
            if case .null = value { return "" }
            return try context.string(value)
        }
        let prototype = context.installHostInterface("CSSStyleDeclaration") { [weak self] interface in
            interface.getter("length") { receiver in
                .number(Double(try binding(from: receiver).read().propertyNames.count))
            }
            interface.accessor(
                "cssText",
                get: { receiver in
                    .string(try binding(from: receiver).read().cssText)
                },
                set: { receiver, value in
                    guard let self else { return }
                    let target = try binding(from: receiver)
                    let text = try legacyNullToEmptyString(value, in: self.context)
                    target.replace(with: text)
                }
            )
            interface.method("getPropertyValue", length: 1) { receiver, arguments in
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                let name = try self?.context.string(property) ?? property.description
                return .string(try binding(from: receiver).read().value(for: name))
            }
            interface.method("getPropertyPriority", length: 1) { receiver, arguments in
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                let name = try self?.context.string(property) ?? property.description
                return .string(try binding(from: receiver).read().priority(for: name))
            }
            interface.method("setProperty", length: 2) { receiver, arguments in
                guard let self else { return .undefined }
                guard arguments.count >= 2 else { throw JSError.type("Missing property name or value") }
                let target = try binding(from: receiver)
                let property = try self.context.string(arguments[0])
                // CSSOM uses LegacyNullToEmptyString for both strings. Only priority is optional.
                let value = try legacyNullToEmptyString(arguments[1], in: self.context)
                let priority: String
                switch arguments.dropFirst(2).first ?? .undefined {
                case .null, .undefined: priority = ""
                case let argument: priority = try self.context.string(argument)
                }
                target.set(property: property, value: value, priority: priority)
                return .undefined
            }
            interface.method("removeProperty", length: 1) { receiver, arguments in
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                let name = try self?.context.string(property) ?? property.description
                return .string(try binding(from: receiver).remove(property: name))
            }
            interface.method("item", length: 1) { receiver, arguments in
                guard let self else { return .null }
                guard let value = arguments.first else { throw JSError.type("Missing property index") }
                let target = try binding(from: receiver)
                let index = Int(try self.context.int32(value))
                let names = target.read().propertyNames
                return names.indices.contains(index) ? .string(names[index]) : .null
            }
            for cssProperty in CSSProperty.allCases {
                let name = cssProperty.rawValue
                for property in cssOMPropertyNames(name) {
                    interface.accessor(
                        property,
                        get: { receiver in
                            .string(try binding(from: receiver).read().value(for: name))
                        },
                        set: { receiver, value in
                            guard let self else { return }
                            let target = try binding(from: receiver)
                            let text = try legacyNullToEmptyString(value, in: self.context)
                            target.set(property: name, value: text, priority: "")
                        }
                    )
                }
            }
        }
        styleDeclarationPrototype = prototype
        return prototype
    }

    private func makeStyleDeclaration(_ binding: StyleDeclarationBinding) -> JSObject {
        let object = context.makeHostObject(prototype: sharedStyleDeclarationPrototype())
        object.hostState = StyleDeclarationState(binding)
        if binding.kind == .fontFace {
            for name in ["src", "font-display", "unicode-range"] {
                for property in cssOMPropertyNames(name) {
                    object.defineAccessor(
                        property,
                        getter: { .string(binding.read().value(for: name)) },
                        setter: { value in
                            binding.set(property: name, value: value.description, priority: "")
                        }
                    )
                }
            }
        }
        object.defineLiveProperties(
            keys: {
                let names = binding.read().propertyNames
                return names.indices.map(String.init)
            },
            value: { key in
                let names = binding.read().propertyNames
                if let index = Int(key), index >= 0, String(index) == key, names.indices.contains(index) {
                    return .string(names[index])
                }
                return key.hasPrefix("--") && names.contains(key)
                    ? .string(binding.read().value(for: key)) : nil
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
