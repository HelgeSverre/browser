import CSS
import DOM
import JavaScript

extension ScriptBridge {
    func installComputedStyle() {
        window.defineHostFunction("getComputedStyle") { [weak self] arguments in
            guard let self else { return .undefined }
            guard case .object(let object) = arguments.first,
                let node = nodes[ObjectIdentifier(object)], !node.tag.hasPrefix("#")
            else {
                throw JSError.type("getComputedStyle requires an Element")
            }
            return .object(computedStyleDeclaration(for: node))
        }
    }

    private func computedStyleDeclaration(for node: Node) -> JSObject {
        let declaration = JSObject()
        let properties = cssOMCommonProperties.union(computedStyle(node).keys)
        for property in properties {
            for name in cssOMPropertyNames(property) {
                declaration.defineAccessor(name) { [weak self, weak node] in
                    guard let self, let node else { return .string("") }
                    return .string(cssOMValue(property, in: computedStyle(node)))
                }
            }
        }
        declaration.defineHostFunction("getPropertyValue") { [weak self, weak node] arguments in
            guard let self, let node else { return .string("") }
            guard let value = arguments.first else { throw JSError.type("Missing property name") }
            let specified = value.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let property = specified.hasPrefix("--") ? specified : specified.lowercased()
            return .string(cssOMValue(property, in: computedStyle(node)))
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
