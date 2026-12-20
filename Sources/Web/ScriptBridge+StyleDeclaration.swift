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
        guard priority.isEmpty || (kind != .fontFace && kind != .keyframe && important),
            let value = StyleSheet.propertyValue(value, for: property, in: kind)
        else { return }
        // CSSOM setProperty updates the style attribute only if a declaration
        // changed. Replacing cssText has its own unconditional update step.
        let current = read()
        if !value.isEmpty, current.value(for: property).utf8.elementsEqual(value.utf8),
            (current.priority(for: property) == "important") == important
        {
            return
        }
        write(current.setting(property: property, value: value, important: important))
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
    private static let cssOMReservedMembers: Set<String> = [
        "length", "cssText", "parentRule",
        "getPropertyValue", "getPropertyPriority", "setProperty", "removeProperty", "item",
    ]

    private static let cssOMProperties: [(idl: JSString, css: String)] = {
        var installed = cssOMReservedMembers
        var properties: [(idl: JSString, css: String)] = []
        for property in CSSProperty.allCases {
            let name = property.rawValue
            for idl in cssOMPropertyNames(name) where installed.insert(idl).inserted {
                properties.append((JSString(idl), name))
            }
        }
        return properties
    }()

    private static let cssOMSchema = JSLazyPropertySchema(cssOMProperties.map(\.idl))

    private static let cssOMPrototypeNames: Set<String> = {
        var names = cssOMReservedMembers
        for entry in cssOMProperties { names.insert(entry.idl.text) }
        return names
    }()

    private static func styleDeclarationState(_ receiver: JSValue) throws -> StyleDeclarationBinding {
        guard case .object(let object) = receiver,
            let state = object.hostState as? StyleDeclarationState
        else { throw JSError.type("Expected a CSSStyleDeclaration") }
        return state.binding
    }

    func installStyleDeclarationPrototype() -> JSObject {
        context.installHostInterface("CSSStyleDeclaration") { interface in
            interface.getter("length") {
                .number(Double(try Self.styleDeclarationState($0).read().propertyNames.count))
            }
            interface.accessor(
                "cssText",
                get: { .string(try Self.styleDeclarationState($0).read().cssText) },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let binding = try Self.styleDeclarationState(receiver)
                    let text = if case .null = value { "" } else { try context.string(value) }
                    binding.replace(with: text)
                }
            )
            interface.method("getPropertyValue", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try Self.styleDeclarationState(receiver)
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                return .string(binding.read().value(for: try context.string(property)))
            }
            interface.method("getPropertyPriority", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try Self.styleDeclarationState(receiver)
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                return .string(binding.read().priority(for: try context.string(property)))
            }
            interface.method("setProperty", length: 2) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try Self.styleDeclarationState(receiver)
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
            interface.method("removeProperty", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try Self.styleDeclarationState(receiver)
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                return .string(binding.remove(property: try context.string(property)))
            }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .null }
                let binding = try Self.styleDeclarationState(receiver)
                guard let value = arguments.first else { throw JSError.type("Missing property index") }
                let index = Int(try context.int32(value))
                let names = binding.read().propertyNames
                return names.indices.contains(index) ? .string(names[index]) : .null
            }
            interface.lazyAccessors(
                schema: Self.cssOMSchema,
                get: { index, receiver in
                    let name = Self.cssOMProperties[index].css
                    return .string(try Self.styleDeclarationState(receiver).read().value(for: name))
                },
                set: { [weak context] index, receiver, value in
                    guard let context else { return }
                    let name = Self.cssOMProperties[index].css
                    let binding = try Self.styleDeclarationState(receiver)
                    let text = if case .null = value { "" } else { try context.string(value) }
                    binding.set(property: name, value: text, priority: "")
                }
            )
        }
    }

    func installElementPresentation(on prototype: JSHostInterface, namespace: NodeNamespace) {
        installElementFocus(on: prototype, namespace: namespace)
        let cache = JSHostSlot("style")
        func element(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.namespace == namespace else { throw JSError.type("Invalid style receiver") }
            return node
        }
        prototype.accessor(
            "style",
            get: { [weak self] receiver in
                guard let self, case .object(let object) = receiver else {
                    throw JSError.type("Invalid style receiver")
                }
                let node = try element(self, receiver)
                if let value = cache[object] { return value }
                let style = JSValue.object(makeStyleDeclaration(elementStyle(for: node)))
                cache[object] = style
                return style
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try element(self, receiver)
                let text = if case .null = value { "" } else { try context.string(value) }
                elementStyle(for: node).replace(with: text)
            }
        )
    }

    private func elementStyle(for node: Node) -> StyleDeclarationBinding {
        var cached: (text: String, value: CSSStyleDeclaration)?
        return StyleDeclarationBinding(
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
                if node.nodeDocument === document { styleAttributesChanged = true }
                invalidateLayout(rendering: node)
            }
        )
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

    private func makeStyleDeclaration(_ binding: StyleDeclarationBinding) -> JSObject {
        let object = context.makeHostObject(prototype: styleDeclarationPrototype)
        object.hostState = StyleDeclarationState(binding)
        if binding.kind == .fontFace {
            for name in ["src", "font-display", "unicode-range"] {
                for property in cssOMPropertyNames(name) {
                    object.defineAccessor(
                        property,
                        getter: { .string(binding.read().value(for: name)) },
                        setter: { [weak context] value in
                            let text: String
                            if case .null = value {
                                text = ""
                            } else {
                                text = (try? context?.string(value)) ?? value.description
                            }
                            binding.set(property: name, value: text, priority: "")
                        }
                    )
                }
            }
        }
        object.defineLiveProperties(
            keys: {
                let names = binding.read().propertyNames
                return names.indices.map(String.init)
                    + names.filter { !Self.cssOMPrototypeNames.contains($0) }
            },
            value: { key in
                let names = binding.read().propertyNames
                if let index = Int(key), index >= 0, String(index) == key, names.indices.contains(index) {
                    return .string(names[index])
                }
                guard !Self.cssOMPrototypeNames.contains(key), names.contains(key) else { return nil }
                return .string(binding.read().value(for: key))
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
    if name.hasPrefix("-webkit-"), let first = result.first {
        let lowercased = String(first).lowercased() + result.dropFirst()
        return [lowercased, result, name]
    }
    return [result, name]
}
