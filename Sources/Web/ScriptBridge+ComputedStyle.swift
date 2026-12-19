import CSS
import DOM
import JavaScript
import Layout

extension ScriptBridge {
    func installComputedStyle() {
        window.defineHostFunction("getComputedStyle") { [weak self] arguments in
            guard let self else { return .undefined }
            guard case .object(let object) = arguments.first,
                let node = nodes[ObjectIdentifier(object)], !node.tag.hasPrefix("#")
            else {
                throw JSError.type("getComputedStyle requires an Element")
            }
            if let argument = arguments.dropFirst().first {
                let selector = try context.string(argument)
                if selector.first == ":" {
                    guard let pseudo = ElementSelector.pseudoElementName(selector) else {
                        return .object(computedStyleDeclaration(for: nil))
                    }
                    return .object(computedStyleDeclaration(for: node, pseudo: pseudo))
                }
            }
            return .object(computedStyleDeclaration(for: node))
        }
    }

    private func computedStyleDeclaration(for node: Node?, pseudo: String? = nil) -> JSObject {
        let declaration = JSObject()
        let read = { [weak self, weak node] (property: String) -> JSValue in
            guard let self, let node else { return .string("") }
            let style = computedStyle(node, pseudo)
            if let pseudo, pseudo == "before" || pseudo == "after" {
                if property == "content" {
                    guard let content = style[property], content.lowercased() != "normal" else {
                        return .string("none")
                    }
                    return .string(GeneratedContent.serialized(content) { node[$0] } ?? content)
                }
                if property == "width" || property == "height",
                    let size = clientGeometry?.generatedSize(for: node, pseudoElement: pseudo)
                {
                    let length = property == "width" ? size.width : size.height
                    return .string(JSValue.number(length).description + "px")
                }
            }
            return .string(cssOMValue(property, in: style))
        }
        let common = cssOMCommonProperties.union(["content", "margin"])
        let names = { [weak self, weak node] () -> Set<String> in
            guard let self, let node else { return [] }
            return common.union(computedStyle(node, pseudo).keys)
        }
        declaration.defineAccessor("length") { .number(Double(names().count)) }
        let properties = node == nil ? common : names()
        for property in properties {
            for name in cssOMPropertyNames(property) {
                declaration.defineThrowingAccessor(
                    name,
                    getter: { read(property) },
                    setter: { _ in
                        throw JSHostException("NoModificationAllowedError", "Computed styles are read-only")
                    }
                )
            }
        }
        declaration.defineHostFunction("getPropertyValue") { [weak self] arguments in
            guard let self else { return .string("") }
            guard let value = arguments.first else { throw JSError.type("Missing property name") }
            let specified = try context.string(value)
            let property = specified.hasPrefix("--") ? specified : specified.lowercased()
            return read(property)
        }
        return declaration
    }

    private func cssOMValue(_ property: String, in style: [String: String]) -> String {
        if property == "overflow" {
            let x = cssOMValue("overflow-x", in: style)
            let y = cssOMValue("overflow-y", in: style)
            return x == y ? x : x + " " + y
        }
        if property == "white-space" {
            return serializedCSSWhiteSpace(
                collapse: cssOMValue("white-space-collapse", in: style),
                wrap: cssOMValue("text-wrap-mode", in: style),
                trim: cssOMValue("white-space-trim", in: style)
            )
        }
        let value = style[canonicalCSSProperty(property)] ?? cssOMInitialValues[property] ?? ""
        guard !property.hasPrefix("--"), property == "color" || property.hasSuffix("color") else {
            return value
        }
        if value.lowercased() == "currentcolor", property != "color" {
            return cssOMValue("color", in: style)
        }
        return serializedCSSColor(value) ?? value
    }
}

private let cssOMInitialValues = [
    "content": "normal",
    "content-visibility": "visible",
    "display": "inline",
    "height": "auto",
    "position": "static",
    "transform": "none",
    "width": "auto",
    "overflow-x": "visible",
    "overflow-y": "visible",
    "background-color": "transparent",
    "image-rendering": "auto",
    "color": "black",
    "float": "none",
    "opacity": "1",
    "padding-top": "0px",
    "padding-right": "0px",
    "padding-bottom": "0px",
    "padding-left": "0px",
    "text-wrap-mode": "wrap",
    "visibility": "visible",
    "white-space-collapse": "collapse",
    "white-space-trim": "none",
]
