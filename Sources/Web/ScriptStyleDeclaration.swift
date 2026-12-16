import CSS
import DOM
import JavaScript

final class StyleDeclarationBinding {
    let read: () -> CSSStyleDeclaration
    let write: ((CSSStyleDeclaration) -> Void)?

    init(
        read: @escaping () -> CSSStyleDeclaration,
        write: ((CSSStyleDeclaration) -> Void)? = nil
    ) {
        self.read = read
        self.write = write
    }

    func replace(with source: String) {
        write?(StyleSheet.inlineStyle(source))
    }

    func set(
        property: String,
        value: String,
        priority: String
    ) {
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedValue.isEmpty {
            write?(read().removing(property: property))
            return
        }

        let normalizedPriority = priority.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedPriority.isEmpty || normalizedPriority == "important" else { return }
        let candidate = StyleSheet.inlineStyle(
            property + ": " + trimmedValue + (normalizedPriority.isEmpty ? ";" : " !important;")
        )
        guard let name = candidate.propertyNames.first else { return }
        write?(
            read().setting(
                property: name,
                value: candidate.value(for: name),
                important: candidate.priority(for: name) == "important"
            )
        )
    }

    func remove(property: String) -> String {
        let old = read().value(for: property)
        write?(read().removing(property: property))
        return old
    }
}

extension ScriptBridge {
    func installElementStyle(on object: JSObject, node: Node) {
        let identifier = ObjectIdentifier(node)
        let declaration: JSObject
        if let cached = inlineStyleObjects[identifier] {
            declaration = cached
        } else {
            let binding = StyleDeclarationBinding(
                read: { [weak node] in StyleSheet.inlineStyle(node?["style"] ?? "") },
                write: { [weak self, weak node] value in
                    guard let self, let node else { return }
                    node.setAttribute("style", value: value.cssText)
                    needsLayout = true
                }
            )
            declaration = makeStyleDeclaration(binding)
            inlineStyleObjects[identifier] = declaration
        }
        object.defineAccessor(
            "style",
            getter: { .object(declaration) },
            setter: { [weak self] value in
                guard let self, let style = inlineStyleObjects[identifier] else { return }
                guard let binding = styleDeclarationBindings[ObjectIdentifier(style)] else { return }
                binding.replace(with: value.description)
            }
        )
    }

    func makeStyleDeclaration(_ declaration: CSSStyleDeclaration) -> JSObject {
        makeStyleDeclaration(StyleDeclarationBinding(read: { declaration }))
    }

    private func makeStyleDeclaration(_ binding: StyleDeclarationBinding) -> JSObject {
        let object = JSObject()
        styleDeclarationBindings[ObjectIdentifier(object)] = binding
        object.defineAccessor("length", getter: { .number(Double(binding.read().propertyNames.count)) })
        object.defineAccessor(
            "cssText",
            getter: { .string(binding.read().cssText) },
            setter: binding.write == nil ? nil : { binding.replace(with: $0.description) }
        )
        object.defineHostFunction("getPropertyValue") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            return .string(binding.read().value(for: property.description))
        }
        object.defineHostFunction("getPropertyPriority") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            return .string(binding.read().priority(for: property.description))
        }
        object.defineHostFunction("setProperty") { arguments in
            guard let property = arguments.first else { throw JSError.type("Missing property name") }
            let value = arguments.dropFirst().first?.description ?? ""
            let priority = arguments.dropFirst(2).first?.description ?? ""
            binding.set(property: property.description, value: value, priority: priority)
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
            let property = cssOMPropertyName(name)
            let setter: ((JSValue) -> Void)? =
                binding.write == nil
                ? nil
                : { value in
                    binding.set(property: name, value: value.description, priority: "")
                }
            object.defineAccessor(
                property,
                getter: { .string(binding.read().value(for: name)) },
                setter: setter
            )
            if property != name {
                object.defineAccessor(
                    name,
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
    "background-color", "border-bottom-color", "border-left-color", "border-right-color", "border-top-color",
    "color", "display", "font-family", "font-size", "font-style", "font-weight", "height", "line-height",
    "margin-bottom", "margin-left", "margin-right", "margin-top", "opacity", "padding-bottom", "padding-left",
    "padding-right", "padding-top", "position", "visibility", "width",
]

func cssOMPropertyName(_ name: String) -> String {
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
