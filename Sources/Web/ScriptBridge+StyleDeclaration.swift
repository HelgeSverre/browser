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
        guard
            priority.isEmpty || (kind != .fontFace && kind != .keyframe && kind != .positionTry && important),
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
        let current = read()
        let old = current.value(for: property)
        let updated = current.removing(property: property)
        if updated != current {
            write(updated)
        }
        return old
    }
}

/// The resolved values of one element, read again on each access.
struct ComputedStyleReader {
    let names: () -> [String]
    let value: (String) -> String
    /// The size of a length in a relative unit, if it does not need layout.
    var pixels: (Double, String) -> Double? = { _, _ in nil }
}

/// CSSOM §6.6: a declaration block is either specified or computed. Computed blocks are read-only.
final class StyleDeclarationState {
    enum Source {
        case specified(StyleDeclarationBinding)
        case computed(ComputedStyleReader)
    }

    let source: Source

    init(_ source: Source) {
        self.source = source
    }

    static func from(_ receiver: JSValue) throws -> StyleDeclarationState {
        guard case .object(let object) = receiver, let state = object.hostState as? StyleDeclarationState
        else { throw JSError.type("Expected a CSSStyleDeclaration") }
        return state
    }

    /// The block for a change.
    static func writable(_ receiver: JSValue) throws -> StyleDeclarationBinding {
        guard case .specified(let binding) = try from(receiver).source else {
            throw JSHostException("NoModificationAllowedError", "Computed styles are read-only")
        }
        return binding
    }

    var names: [String] {
        switch source {
        case .specified(let binding): binding.read().propertyNames
        case .computed(let reader): reader.names()
        }
    }

    func value(for property: String) -> String {
        switch source {
        case .specified(let binding): binding.read().value(for: property)
        case .computed(let reader):
            reader.value(property.hasPrefix("--") ? property : property.lowercased())
        }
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
        for name in CSSProperty.allCases.map(\.rawValue) + CSSResolvedStyle.longhands {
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

    func installStyleDeclarationPrototype(staged: Bool = false) -> JSObject {
        let context = self.context
        let configure: (JSHostInterface) -> Void = { interface in
            interface.getter("length") {
                .number(Double(try StyleDeclarationState.from($0).names.count))
            }
            interface.accessor(
                "cssText",
                get: { receiver in
                    guard case .specified(let binding) = try StyleDeclarationState.from(receiver).source
                    else { return .string("") }
                    return .string(binding.read().cssText)
                },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let binding = try StyleDeclarationState.writable(receiver)
                    let text = if case .null = value { "" } else { try context.string(value) }
                    binding.replace(with: text)
                }
            )
            interface.method("getPropertyValue", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try StyleDeclarationState.from(receiver)
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                return .string(state.value(for: try context.string(property)))
            }
            interface.method("getPropertyPriority", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try StyleDeclarationState.from(receiver)
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                let name = try context.string(property)
                guard case .specified(let binding) = state.source else { return .string("") }
                return .string(binding.read().priority(for: name))
            }
            interface.method("setProperty", length: 2) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try StyleDeclarationState.writable(receiver)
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
                let binding = try StyleDeclarationState.writable(receiver)
                guard let property = arguments.first else { throw JSError.type("Missing property name") }
                return .string(binding.remove(property: try context.string(property)))
            }
            context.installArrayLikeIterator(on: interface.prototype)
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .null }
                let state = try StyleDeclarationState.from(receiver)
                guard let value = arguments.first else { throw JSError.type("Missing property index") }
                let index = Int(try context.int32(value))
                let names = state.names
                return names.indices.contains(index) ? .string(names[index]) : .null
            }
            interface.lazyAccessors(
                schema: Self.cssOMSchema,
                get: { index, receiver in
                    let name = Self.cssOMProperties[index].css
                    return .string(try StyleDeclarationState.from(receiver).value(for: name))
                },
                set: { [weak context] index, receiver, value in
                    guard let context else { return }
                    let name = Self.cssOMProperties[index].css
                    let binding = try StyleDeclarationState.writable(receiver)
                    let text = if case .null = value { "" } else { try context.string(value) }
                    binding.set(property: name, value: text, priority: "")
                }
            )
        }
        if staged {
            return context.makeLazyHostInterface("CSSStyleDeclaration", configure: configure)
        }
        return context.installHostInterface("CSSStyleDeclaration", configure: configure)
    }

    private static let fontFaceDescriptors: [(idl: JSString, css: String)] = [
        "src", "font-family", "font-style", "font-weight", "font-stretch", "font-width", "unicode-range",
        "font-feature-settings", "font-variation-settings", "font-named-instance", "font-display",
        "ascent-override", "descent-override", "line-gap-override", "size-adjust",
    ].flatMap { name in cssOMPropertyNames(name).map { (JSString($0), name) } }

    private static let fontFaceSchema = JSLazyPropertySchema(fontFaceDescriptors.map(\.idl))

    /// The names that prototypes of a font face's declarations define.
    private static let fontFacePrototypeNames =
        cssOMPrototypeNames
        .union(fontFaceDescriptors.map(\.idl.text))

    /// CSS Fonts 4 §14.1. The declarations of an `@font-face` rule.
    func installFontFaceDescriptors() -> JSObject {
        func binding(_ receiver: JSValue) throws -> StyleDeclarationBinding {
            guard case .specified(let binding) = try StyleDeclarationState.from(receiver).source,
                binding.kind == .fontFace
            else { throw JSError.type("Expected a CSSFontFaceDescriptors") }
            return binding
        }
        return context.makeLazyHostInterface(
            "CSSFontFaceDescriptors",
            inheriting: styleDeclarationPrototype
        ) { interface in
            interface.lazyAccessors(
                schema: Self.fontFaceSchema,
                get: { index, receiver in
                    .string(try binding(receiver).read().value(for: Self.fontFaceDescriptors[index].css))
                },
                set: { [weak context] index, receiver, value in
                    let binding = try binding(receiver)
                    guard let context else { return }
                    let text = if case .null = value { "" } else { try context.string(value) }
                    binding.set(property: Self.fontFaceDescriptors[index].css, value: text, priority: "")
                }
            )
        }
    }

    private static let positionTryDescriptors: [(idl: JSString, css: String)] =
        CSSRule.positionTryDescriptorNames.flatMap { name in
            cssOMPropertyNames(name).map { (JSString($0), name) }
        }

    private static let positionTrySchema = JSLazyPropertySchema(positionTryDescriptors.map(\.idl))

    private static let positionTryPrototypeNames =
        cssOMPrototypeNames
        .union(positionTryDescriptors.map(\.idl.text))

    /// CSS Anchor Positioning 1 §5.4. The declarations of an `@position-try` rule.
    func installPositionTryDescriptors() -> JSObject {
        func binding(_ receiver: JSValue) throws -> StyleDeclarationBinding {
            guard case .specified(let binding) = try StyleDeclarationState.from(receiver).source,
                binding.kind == .positionTry
            else { throw JSError.type("Expected a CSSPositionTryDescriptors") }
            return binding
        }
        return context.makeLazyHostInterface(
            "CSSPositionTryDescriptors",
            inheriting: styleDeclarationPrototype
        ) { interface in
            interface.lazyAccessors(
                schema: Self.positionTrySchema,
                get: { index, receiver in
                    .string(
                        try binding(receiver).read().value(for: Self.positionTryDescriptors[index].css)
                    )
                },
                set: { [weak context] index, receiver, value in
                    let binding = try binding(receiver)
                    guard let context else { return }
                    let text = if case .null = value { "" } else { try context.string(value) }
                    binding.set(property: Self.positionTryDescriptors[index].css, value: text, priority: "")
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
        installStylePropertyMap("attributeStyleMap", on: prototype) { [weak self] receiver in
            guard let self else { throw JSError.host("Context closed") }
            return elementStyle(for: try element(self, receiver))
        }
    }

    func elementStyle(for node: Node) -> StyleDeclarationBinding {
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
                invalidateLayout(
                    rendering: node,
                    reason: "style-attribute",
                    inlineStyleTarget: node
                )
            }
        )
    }

    /// The `style` of a CSS rule. Assignment replaces its declarations.
    func installStyle(
        on interface: JSHostInterface,
        binding: @escaping (JSValue) throws -> StyleDeclarationBinding
    ) {
        let cache = JSHostSlot("style")
        interface.accessor(
            "style",
            get: { [weak self] receiver in
                guard let self, case .object(let object) = receiver else {
                    throw JSError.type("Expected a CSS rule")
                }
                if let value = cache[object] { return value }
                let style = JSValue.object(makeStyleDeclaration(try binding(receiver)))
                cache[object] = style
                return style
            },
            set: { [weak self] receiver, value in
                let binding = try binding(receiver)
                guard let self else { return }
                let text = if case .null = value { "" } else { try context.string(value) }
                binding.replace(with: text)
            }
        )
    }

    private func makeStyleDeclaration(_ binding: StyleDeclarationBinding) -> JSObject {
        let prototype: JSObject
        let inherited: Set<String>
        switch binding.kind {
        case .fontFace:
            prototype = ruleInterfaces.fontFaceDescriptors
            inherited = Self.fontFacePrototypeNames
        case .positionTry:
            prototype = ruleInterfaces.positionTryDescriptors
            inherited = Self.positionTryPrototypeNames
        default:
            prototype = styleDeclarationPrototype
            inherited = Self.cssOMPrototypeNames
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = StyleDeclarationState(.specified(binding))
        object.defineLiveProperties(
            keys: {
                let names = binding.read().propertyNames
                return names.indices.map(String.init)
                    + names.filter { !inherited.contains($0) }
            },
            value: { key in
                let names = binding.read().propertyNames
                if let index = Int(key), index >= 0, String(index) == key, names.indices.contains(index) {
                    return .string(names[index])
                }
                guard !inherited.contains(key), names.contains(key) else { return nil }
                return .string(binding.read().value(for: key))
            }
        )
        return object
    }
}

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
