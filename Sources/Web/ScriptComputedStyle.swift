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
            return .object(computedStyleDeclaration(for: node))
        }
    }

    private func computedStyleDeclaration(for node: Node) -> JSObject {
        let declaration = JSObject()
        let properties = cssOMCommonProperties.union(computedStyle(node).keys)
        for property in properties {
            declaration.defineAccessor(cssOMIdentifier(for: property)) { [weak self, weak node] in
                guard let self, let node else { return .string("") }
                return .string(cssOMValue(property, in: computedStyle(node)))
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
        let value = style[property] ?? cssOMInitialValues[property] ?? ""
        guard property == "color" || property.hasSuffix("color") else { return value }
        if value.lowercased() == "currentcolor", property != "color" {
            return cssOMValue("color", in: style)
        }
        return serializedCSSColor(value) ?? value
    }
}

private let cssOMCommonProperties: Set<String> = [
    "background-color", "border-bottom-color", "border-left-color", "border-right-color", "border-top-color",
    "color", "display", "font-family", "font-size", "font-style", "font-weight", "height", "line-height",
    "margin-bottom", "margin-left", "margin-right", "margin-top", "opacity", "padding-bottom", "padding-left",
    "padding-right", "padding-top", "position", "visibility", "width",
]

private let cssOMInitialValues = [
    "background-color": "transparent",
    "color": "black",
    "opacity": "1",
    "visibility": "visible",
]

private func cssOMIdentifier(for property: String) -> String {
    var result = ""
    var uppercased = false
    for scalar in property.unicodeScalars {
        if scalar == "-" {
            uppercased = true
        } else if uppercased {
            result.unicodeScalars.append(String(scalar).uppercased().unicodeScalars.first!)
            uppercased = false
        } else {
            result.unicodeScalars.append(scalar)
        }
    }
    return result
}
