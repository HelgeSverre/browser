import CSS
import DOM
import JavaScript
import Layout

extension ScriptBridge {
    static let commonComputedNames = cssOMCommonProperties.union(["content", "margin"])
        .union(cssOMInitialValues.keys)
    private static let sortedCommonNames = commonComputedNames.sorted()

    func installComputedStyle() {
        window.defineHostFunction("getComputedStyle", length: 1) { [weak self] arguments in
            guard let self else { return .undefined }
            guard case .object(let object) = arguments.first,
                let node = nodeWrapperTarget(object), !node.tag.hasPrefix("#")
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

    /// The computed values for typed access. Unlike the resolved value, a transform stays a list.
    func computedValues(of node: Node) -> ComputedStyleReader {
        let reader = computedStyleReader(for: node, pseudo: nil)
        return ComputedStyleReader(
            names: reader.names,
            value: { [weak self, weak node] property in
                if property == "transform", let self, let node {
                    return computedStyle(node, nil)[property] ?? reader.value(property)
                }
                return reader.value(property)
            },
            pixels: { [weak self, weak node] value, unit in
                guard let self, let node, !unit.hasPrefix("cq") else { return nil }
                func fontSize(_ element: Node?) -> Double {
                    let size = element.flatMap { computedStyle($0, nil)["font-size"] }
                    return size.flatMap(CSSTypedNumber.init(parsing:))?.converted(to: "px", checkpoint: {})
                        ?? 16
                }
                let lengths = CSSLength(
                    fontSize: fontSize(node),
                    viewport: clientGeometry?.viewport?.size ?? .zero,
                    rootFontSize: fontSize(node.flatTreeElementAncestors.last)
                )
                return lengths.resolve(CSSTypedNumber.unit(value, unit).cssText, basis: 0)
            }
        )
    }

    private func computedStyleReader(for node: Node?, pseudo: String?) -> ComputedStyleReader {
        let read = { [weak self, weak node] (property: String) -> String in
            guard let self, let node else { return "" }
            var style = computedStyle(node, pseudo)
            if property == "transform" || property == "translate",
                pseudo == nil,
                let clientGeometry,
                !clientGeometry.hasCurrentLayout,
                timeline?.activeAnimations(for: node, subtree: false).isEmpty == false
            {
                clientGeometry.ensureLayout()
                style = computedStyle(node, pseudo)
            }
            if let pseudo, pseudo == "before" || pseudo == "after" {
                if property == "content" {
                    guard let content = style[property], content.lowercased() != "normal" else {
                        return "none"
                    }
                    return GeneratedContent.serialized(content) { node[$0] } ?? content
                }
                if property == "width" || property == "height",
                    let size = clientGeometry?.generatedSize(for: node, pseudoElement: pseudo)
                {
                    let length = property == "width" ? size.width : size.height
                    return JSValue.number(length).description + "px"
                }
            }
            return cssOMValue(property, in: style)
        }
        let names = { [weak self, weak node] () -> [String] in
            guard let self, let node else { return [] }
            // Loops over a style read the names once per index, so only the element's own are sorted.
            let others = computedStyle(node, pseudo).keys.filter { !Self.commonComputedNames.contains($0) }
            return Self.sortedCommonNames + others.sorted()
        }
        return ComputedStyleReader(names: names, value: read)
    }

    private func computedStyleDeclaration(for node: Node?, pseudo: String? = nil) -> JSObject {
        let declaration = context.makeHostObject(prototype: styleDeclarationPrototype)
        let reader = computedStyleReader(for: node, pseudo: pseudo)
        let names = reader.names
        declaration.hostState = StyleDeclarationState(.computed(reader))
        declaration.defineLiveProperties(
            indexed: true,
            keys: { names().indices.map(String.init) },
            value: { key in
                guard let index = Int(key), index >= 0, String(index) == key else { return nil }
                let names = names()
                return names.indices.contains(index) ? .string(names[index]) : nil
            }
        )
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
        if property == "-webkit-box-decoration-break" {
            return cssOMValue("box-decoration-break", in: style)
        }
        if property.hasPrefix("-webkit-background-") {
            return cssOMValue(String(property.dropFirst("-webkit-".count)), in: style)
        }
        let value = style[canonicalCSSProperty(property)] ?? cssOMInitialValues[property] ?? ""
        // Simplify math whose result is already absolute without forcing layout.
        // Expressions with percentages or other context-dependent units still
        // need their reference box, and custom properties retain their tokens.
        if !property.hasPrefix("--"), value.contains("("),
            case .length(let pixels) = CSSLength.absoluteValue(value)
        {
            return JSValue.number(pixels).description + "px"
        }
        if property == "transform" {
            // CSSOM resolves a transform list to the matrix it computes to.
            // Lengths that need the reference box keep their specified form.
            guard value != "none", let matrix = try? DOMMatrixValue(css: value) else { return value }
            return (try? matrix.serialized()) ?? value
        }
        guard !property.hasPrefix("--"), property == "color" || property.hasSuffix("color") else {
            return value
        }
        if value.lowercased() == "currentcolor", property != "color" {
            return cssOMValue("color", in: style)
        }
        return serializedCSSColor(value) ?? value
    }
}

/// Initial values from each property's definition table. The pinned Webref
/// snapshot carries syntax only, so properties scripts commonly test are listed here.
private let cssOMInitialValues = [
    "-webkit-text-fill-color": "currentcolor",
    "animation-name": "none",
    "animation-duration": "0s",
    "animation-delay": "0s",
    "animation-iteration-count": "1",
    "animation-direction": "normal",
    "animation-fill-mode": "none",
    "animation-play-state": "running",
    "animation-timing-function": "ease",
    "backdrop-filter": "none",
    "backface-visibility": "visible",
    "background-clip": "border-box",
    "background-image": "none",
    "box-decoration-break": "slice",
    "box-shadow": "none",
    "clip-path": "none",
    "filter": "none",
    "isolation": "auto",
    "mask-image": "none",
    "mix-blend-mode": "normal",
    "perspective": "none",
    "rotate": "none",
    "scale": "none",
    "text-shadow": "none",
    "text-transform": "none",
    "transform-style": "flat",
    "transition-property": "all",
    "transition-duration": "0s",
    "transition-delay": "0s",
    "transition-timing-function": "ease",
    "translate": "none",
    "will-change": "auto",
    "z-index": "auto",
    "content": "normal",
    "content-visibility": "visible",
    "cursor": "auto",
    "display": "inline",
    "height": "auto",
    "position": "static",
    "top": "auto",
    "right": "auto",
    "bottom": "auto",
    "left": "auto",
    "max-height": "none",
    "max-width": "none",
    "box-sizing": "content-box",
    "margin-top": "0px",
    "margin-right": "0px",
    "margin-bottom": "0px",
    "margin-left": "0px",
    "pointer-events": "auto",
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
